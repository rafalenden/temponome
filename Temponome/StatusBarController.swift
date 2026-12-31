import Cocoa
import AVFoundation
import OSLog

enum AppState {
    case idle
    case detecting
    case displaying(bpm: Int, confidence: BPMConfidence)
}

enum BPMConfidence {
    case low, medium, high

    init(score: Double) {
        switch score {
        case 0.75...1: self = .high
        case 0.4..<0.75: self = .medium
        default: self = .low
        }
    }

    var color: NSColor {
        // Resolve against the menu bar's drawing appearance, which can differ
        // from the app's theme. Dynamic colors also follow appearance changes.
        NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [.aqua, .darkAqua, .vibrantLight, .vibrantDark])
            let isDark = match == .darkAqua || match == .vibrantDark

            // Pale colors on dark backgrounds; deeper colors on light backgrounds
            // keep the small BPM digits legible while preserving each confidence hue.
            switch (self, isDark) {
            case (.low, true):
                return NSColor(srgbRed: 1.00, green: 0.60, blue: 0.60, alpha: 1)
            case (.medium, true):
                return NSColor(srgbRed: 1.00, green: 0.82, blue: 0.50, alpha: 1)
            case (.high, true):
                return NSColor(srgbRed: 0.55, green: 0.90, blue: 0.68, alpha: 1)
            case (.low, false):
                return NSColor(srgbRed: 0.66, green: 0.09, blue: 0.14, alpha: 1)
            case (.medium, false):
                return NSColor(srgbRed: 0.53, green: 0.33, blue: 0.00, alpha: 1)
            case (.high, false):
                return NSColor(srgbRed: 0.03, green: 0.42, blue: 0.22, alpha: 1)
            }
        }
    }

    var label: String {
        switch self {
        case .low: return "Low confidence"
        case .medium: return "Medium confidence"
        case .high: return "High confidence"
        }
    }
}

class StatusBarController: NSObject {

    private var statusItem: NSStatusItem?
    private var audioCapture: AudioCapture?
    private var bpmDetector: BPMDetector?
    private var menu: NSMenu?
    let audioSourceMenu = NSMenu() // Exposed for tests.
    private let autoHideMenu = NSMenu()
    private var state: AppState = .idle {
        didSet {
            updateStatusItem()
        }
    }
    private var detectionTimeoutItem: DispatchWorkItem?
    private var displayHideItem: DispatchWorkItem?
    private var clickDebounceUntil: Date = .distantPast
    private var permissionRetryCount = 0

    // Reusable timeout scheduler to avoid recursive DispatchWorkItem.perform loops.
    private func scheduleDetectionTimeoutCheck(after seconds: TimeInterval) {
        detectionTimeoutItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if case .detecting = self.state {
                if self.bpmDetector?.finalizeBestEffort() == true {
                    Logger.ui.notice("timeout: finalized best effort")
                    return
                }
                if self.bpmDetector?.shouldContinueListeningOnTimeout() == true {
                    Logger.ui.notice("timeout: no signal/viable candidate – extending listening")
                    self.scheduleDetectionTimeoutCheck(after: 5)
                } else {
                    Logger.ui.notice("detection timeout – stopping detection")
                    self.stopDetection()
                }
            }
        }
        detectionTimeoutItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    override init() {
        super.init()
        setupStatusItem()
    }

    private let fixedIconWidth: CGFloat = 18

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: fixedIconWidth)

        if let button = statusItem?.button {
            button.action = #selector(statusItemClicked)
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }

        setupMenu()
        updateStatusItem()
    }

    private func setupMenu() {
        menu = NSMenu()

        // Audio source submenu
        let audioSourceItem = NSMenuItem(title: "Audio Source", action: nil, keyEquivalent: "")
        audioSourceItem.submenu = audioSourceMenu
        for source in AudioSource.allCases {
            let item = NSMenuItem(title: source.title, action: #selector(setAudioSourcePreference(_:)), keyEquivalent: "")
            item.representedObject = source
            item.target = self
            audioSourceMenu.addItem(item)
        }

        // Auto-hide submenu
        let autoHideItem = NSMenuItem(title: "Auto-hide Result", action: nil, keyEquivalent: "")
        autoHideItem.submenu = autoHideMenu

        let options: [(title: String, seconds: Int)] = [
            ("Never", 0),
            ("10 seconds", 10),
            ("30 seconds", 30),
            ("60 seconds", 60)
        ]

        for opt in options {
            let item = NSMenuItem(title: opt.title, action: #selector(setAutoHidePreference(_:)), keyEquivalent: "")
            item.tag = opt.seconds // store seconds directly
            item.target = self
            autoHideMenu.addItem(item)
        }

        let sep = NSMenuItem.separator()
        let quitItem = NSMenuItem(title: "Quit Temponome", action: #selector(quitApplication), keyEquivalent: "q")
        quitItem.target = self

        menu?.addItem(audioSourceItem)
        menu?.addItem(autoHideItem)
        menu?.addItem(sep)
        menu?.addItem(quitItem)

        updateAudioSourceMenuChecks()
        updateAutoHideMenuChecks()
    }

    @objc private func statusItemClicked() {
        guard let event = NSApp.currentEvent else { return }

        if event.type == .rightMouseUp {
            // Right click - show menu
            guard let menu = menu, let button = statusItem?.button else { return }
            // The menu bar button can be dark even when the system appearance is light.
            // Refresh on each opening so the menu follows system appearance changes.
            menu.appearance = NSApp.effectiveAppearance
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height), in: button)
        } else {
            // Left click - handle BPM detection
            // Ignore double-clicks to prevent accidental immediate toggle
            if event.clickCount > 1 { return }
            permissionRetryCount = 0
            switch state {
            case .idle:
                startDetection()
                // Debounce subsequent clicks briefly so we don't immediately stop
                clickDebounceUntil = Date().addingTimeInterval(0.8)
            case .detecting:
                // If user clicks very quickly after starting, ignore to avoid race
                if Date() < clickDebounceUntil { return }
                stopDetection()
            case .displaying:
                startDetection()
                clickDebounceUntil = Date().addingTimeInterval(0.8)
            }
        }
    }

    @objc private func quitApplication() {
        NSApplication.shared.terminate(nil)
    }

    private func startDetection() {
        Logger.ui.info("startDetection: entering")
        bpmDetector?.reset()
        audioCapture?.stopCapture()
        let detector = BPMDetector()
        detector.delegate = self
        let capture = AudioCapture(source: Preferences.audioSource) { [weak detector] buffer in
            detector?.processAudioBuffer(buffer)
        }
        capture.delegate = self
        bpmDetector = detector
        audioCapture = capture
        state = .detecting
        capture.startCapture()
        Logger.ui.info("startDetection: started capture")

        // Cancel any pending auto-hide from prior result display
        displayHideItem?.cancel()
        displayHideItem = nil

        // Auto-timeout the detection after a base duration, but extend if no signal.
        scheduleDetectionTimeoutCheck(after: 8)
    }

    private func stopDetection() {
        Logger.ui.info("stopDetection: entering")
        detectionTimeoutItem?.cancel()
        displayHideItem?.cancel()
        audioCapture?.stopCapture()
        bpmDetector?.reset()
        audioCapture = nil
        bpmDetector = nil
        state = .idle
        Logger.ui.info("stopDetection: completed")
    }

    private func updateStatusItem() {
        guard let button = statusItem?.button else { return }

        DispatchQueue.main.async {
            switch self.state {
            case .idle:
                self.statusItem?.length = self.fixedIconWidth
                button.attributedTitle = NSAttributedString()
                let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
                button.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Temponome")?.withSymbolConfiguration(config)
                button.toolTip = "Temponome - Click to detect BPM"
                button.setAccessibilityLabel("Temponome - Click to detect BPM")
            case .detecting:
                self.statusItem?.length = self.fixedIconWidth
                button.attributedTitle = NSAttributedString()
                self.animateDetecting()
                let source = Preferences.audioSource.title
                button.toolTip = "Temponome - Detecting BPM from \(source)... Click to stop"
                button.setAccessibilityLabel("Temponome - Detecting BPM from \(source)")
            case .displaying(let bpm, let confidence):
                self.statusItem?.length = NSStatusItem.variableLength
                button.image = nil
                button.title = ""
                button.attributedTitle = self.createBPMAttributedString(bpm: bpm, confidence: confidence)
                button.toolTip = "Temponome - Current BPM: \(bpm) - \(confidence.label) - Click to detect again"
                button.setAccessibilityLabel("Temponome - \(bpm) BPM - \(confidence.label)")
            }
        }
    }

    private func createBPMAttributedString(bpm: Int, confidence: BPMConfidence) -> NSAttributedString {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = .center
        paragraphStyle.lineHeightMultiple = 0.55

        let labelAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 7, weight: .light),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraphStyle,
            .baselineOffset: 2
        ]

        let valueAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: confidence.color,
            .paragraphStyle: paragraphStyle,
            .baselineOffset: -4
        ]

        let result = NSMutableAttributedString()
        result.append(NSAttributedString(string: "BPM\n", attributes: labelAttributes))
        result.append(NSAttributedString(string: "\(bpm)", attributes: valueAttributes))

        return result
    }

    private var detectingAnimationAngle: CGFloat = 0
    private var detectingAnimationItem: DispatchWorkItem?

    private func animateDetecting() {
        // Restarting while detecting must replace the running animation, not add a second one.
        detectingAnimationItem?.cancel()
        guard case .detecting = state else { return }
        guard let button = statusItem?.button else { return }

        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        if let symbolImage = NSImage(systemSymbolName: "progress.indicator", accessibilityDescription: "Detecting")?.withSymbolConfiguration(config) {
            let rotatedImage = rotateImage(symbolImage, byDegrees: detectingAnimationAngle)
            rotatedImage.isTemplate = true
            button.image = rotatedImage
        }
        detectingAnimationAngle += 30

        let nextFrame = DispatchWorkItem { [weak self] in self?.animateDetecting() }
        detectingAnimationItem = nextFrame
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: nextFrame)
    }

    private func rotateImage(_ image: NSImage, byDegrees degrees: CGFloat) -> NSImage {
        let size = image.size
        let newImage = NSImage(size: size)
        newImage.lockFocus()
        let transform = NSAffineTransform()
        transform.translateX(by: size.width / 2, yBy: size.height / 2)
        transform.rotate(byDegrees: degrees)
        transform.translateX(by: -size.width / 2, yBy: -size.height / 2)
        transform.concat()
        image.draw(in: NSRect(origin: .zero, size: size))
        newImage.unlockFocus()
        return newImage
    }
}

extension StatusBarController: AudioCaptureDelegate {
    func audioCapture(_ capture: AudioCapture, didFail error: Error) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard capture === audioCapture else { return }
        Logger.ui.error("Audio capture failed: \(error.localizedDescription, privacy: .public)")

        let isNopeError = (error as? AudioCaptureError) == .operationFailed("Start audio device", 1852797029)
        if isNopeError && permissionRetryCount < 120 { // 60 seconds
            permissionRetryCount += 1
            Logger.ui.notice("Retrying startDetection due to pending permission... (\(self.permissionRetryCount))")
            
            audioCapture?.stopCapture()
            audioCapture = nil
            detectionTimeoutItem?.cancel() // Suspend timeout while waiting
            
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self = self else { return }
                // Switching the audio source may already have started a new session.
                if case .detecting = self.state, self.audioCapture == nil {
                    self.startDetection()
                }
            }
            return
        }

        stopDetection()
        // Update after the queued idle redraw; keep the error until the next click.
        DispatchQueue.main.async { [weak self] in
            guard let self, case .idle = self.state else { return }
            self.statusItem?.button?.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "Temponome Error")
            let hint = (error as? AudioCaptureError) == .noInputDevice
                ? "Connect a microphone"
                : "Check \(capture.source.title) permission in Privacy & Security"
            self.statusItem?.button?.toolTip = "\(error.localizedDescription) \(hint), then click to retry."
        }
    }
}

extension StatusBarController: BPMDetectorDelegate {
    func bpmDetector(_ detector: BPMDetector, didDetectBPM bpm: Int, confidence: Double) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard detector === bpmDetector, case .detecting = state else { return }
        Logger.ui.info("bpmDetectorDidDetectBPM: bpm=\(bpm, privacy: .public)")
        audioCapture?.stopCapture()
        detectionTimeoutItem?.cancel()
        state = .displaying(bpm: bpm, confidence: BPMConfidence(score: confidence))

        // Schedule optional auto-hide based on preference
        displayHideItem?.cancel()
        let seconds = Preferences.autoHideSeconds
        updateAutoHideMenuChecks()
        if seconds > 0 {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if case .displaying = self.state {
                    self.state = .idle
                }
            }
            displayHideItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds), execute: work)
        }
    }
}

// MARK: - Preferences integration
extension StatusBarController {
    @objc private func setAudioSourcePreference(_ sender: NSMenuItem) {
        guard let source = sender.representedObject as? AudioSource, source != Preferences.audioSource else { return }
        Preferences.audioSource = source
        updateAudioSourceMenuChecks()
        // A running session is listening to the wrong source; start over with the new one.
        if case .detecting = state {
            permissionRetryCount = 0
            startDetection()
        }
    }

    private func updateAudioSourceMenuChecks() {
        for item in audioSourceMenu.items {
            item.state = (item.representedObject as? AudioSource) == Preferences.audioSource ? .on : .off
        }
    }

    @objc private func setAutoHidePreference(_ sender: NSMenuItem) {
        let seconds = sender.tag
        Preferences.autoHideSeconds = seconds
        updateAutoHideMenuChecks()
    }

    private func updateAutoHideMenuChecks() {
        let seconds = Preferences.autoHideSeconds
        for item in autoHideMenu.items {
            item.state = (item.tag == seconds) ? .on : .off
        }
    }
}
