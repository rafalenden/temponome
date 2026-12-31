import Foundation
import AVFoundation
import CoreAudio
import OSLog

protocol AudioCaptureDelegate: AnyObject {
    // Errors are delivered on main. Buffers go directly to the session's detector.
    func audioCapture(_ capture: AudioCapture, didFail error: Error)
}

/// One capture session. Setup, callbacks and teardown share a serial queue.
final class AudioCapture {
    weak var delegate: AudioCaptureDelegate?

    private let queue = DispatchQueue(label: "temponome.capture", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Bool>()
    let source: AudioSource
    private let hardware: CaptureHardware
    private let onBuffer: (AVAudioPCMBuffer) -> Void
    private var tapID: AudioObjectID = 0
    private var aggregateID: AudioObjectID = 0
    private var recorder: AudioRecording?
    private var isCapturing = false
    private var stopped = false

    init(source: AudioSource = .systemAudio,
         hardware: CaptureHardware = .live,
         onBuffer: @escaping (AVAudioPCMBuffer) -> Void = { _ in }) {
        self.source = source
        self.hardware = hardware
        self.onBuffer = onBuffer
        queue.setSpecific(key: queueKey, value: true)
    }

    func startCapture() {
        switch source {
        case .systemAudio:
            queue.async { [self] in begin(openTap) }
        case .microphone:
            // Without explicit access, Core Audio delivers silence instead of an error.
            hardware.requestMicrophoneAccess { [weak self] granted in
                guard let self else { return }
                self.queue.async {
                    self.begin {
                        guard granted else { throw AudioCaptureError.microphoneAccessDenied }
                        return try self.openMicrophone()
                    }
                }
            }
        }
    }

    // Called on queue.
    private func begin(_ openDevice: () throws -> (id: AudioObjectID, sampleRate: Double)) {
        guard !stopped, !isCapturing else { return }
        do {
            let device = try openDevice()
            guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                             sampleRate: device.sampleRate,
                                             channels: 1, interleaved: false) else {
                throw AudioCaptureError.unsupportedFormat
            }
            let recording = hardware.makeRecorder(device.id, device.sampleRate, queue, { [weak self] samples, frames, _ in
                guard let self, self.isCapturing,
                      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
                      let dst = buffer.floatChannelData?[0] else { return }
                buffer.frameLength = frames
                dst.update(from: samples, count: Int(frames))
                self.onBuffer(buffer)
            }, { [weak self] error in
                self?.fail(error)
            })
            recorder = recording
            try recording.beginIO()
            isCapturing = true
            Logger.capture.info("capture started: source=\(self.source.rawValue, privacy: .public) sampleRate=\(device.sampleRate)")
        } catch {
            fail(error)
        }
    }

    private func openTap() throws -> (id: AudioObjectID, sampleRate: Double) {
        tapID = try hardware.createTap()
        guard tapID != 0 else { throw AudioCaptureError.internalState }
        let format = try hardware.tapFormat(tapID)
        guard format.mChannelsPerFrame == 1 else { throw AudioCaptureError.unsupportedFormat }
        let sampleRate = try Self.validatedSampleRate(of: format)
        let uid = try hardware.tapUID(tapID)
        guard !uid.isEmpty else { throw AudioCaptureError.internalState }
        aggregateID = try hardware.createAggregate()
        guard aggregateID != 0 else { throw AudioCaptureError.internalState }
        try hardware.attachTap(aggregateID, uid)
        return (aggregateID, sampleRate)
    }

    // The input device belongs to the system, so teardown only stops its IO.
    private func openMicrophone() throws -> (id: AudioObjectID, sampleRate: Double) {
        let deviceID = try hardware.defaultInputDevice()
        guard deviceID != 0 else { throw AudioCaptureError.noInputDevice }
        return (deviceID, try Self.validatedSampleRate(of: hardware.inputFormat(deviceID)))
    }

    /// The recorder reads interleaved native Float32 with any number of channels.
    private static func validatedSampleRate(of format: AudioStreamBasicDescription) throws -> Double {
        guard format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
              format.mBitsPerChannel == 32, format.mChannelsPerFrame > 0,
              format.mBytesPerFrame == 4 * format.mChannelsPerFrame,
              format.mSampleRate.isFinite, format.mSampleRate > 0 else {
            throw AudioCaptureError.unsupportedFormat
        }
        return format.mSampleRate
    }

    func stopCapture() {
        queue.async { [self] in
            stopped = true
            teardown()
        }
    }

    private func fail(_ error: Error) {
        stopped = true
        teardown()
        Logger.capture.error("capture failed: \(error.localizedDescription, privacy: .public)")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.audioCapture(self, didFail: error)
        }
    }

    private func teardown() {
        isCapturing = false
        recorder?.endIO()
        recorder = nil
        if aggregateID != 0 {
            hardware.destroyAggregate(aggregateID)
            aggregateID = 0
        }
        if tapID != 0 {
            hardware.destroyTap(tapID)
            tapID = 0
        }
    }

    deinit {
        if DispatchQueue.getSpecific(key: queueKey) == true {
            teardown()
        } else {
            queue.sync { teardown() }
        }
    }

    // MARK: - Utilities

    /// Downmix interleaved Float32 data with N channels to mono by averaging channels.
    /// Exposed for tests.
    static func downmixInterleavedToMono(src: UnsafePointer<Float>, channels: Int, frames: Int) -> [Float] {
        guard channels > 1 else {
            return Array(UnsafeBufferPointer(start: src, count: frames))
        }
        var mono = [Float](repeating: 0, count: frames)
        let total = channels
        for f in 0..<frames {
            var sum: Float = 0
            let base = f * total
            for c in 0..<total { sum += src[base + c] }
            mono[f] = sum / Float(total)
        }
        return mono
    }

    /// Average every channel of a device's input streams. Inputs can expose several
    /// channels per stream and several streams; disabled streams carry no data.
    static func downmixToMono(_ streams: UnsafeMutableAudioBufferListPointer) -> [Float] {
        var mono: [Float] = []
        var mixedChannels: Float = 0
        for stream in streams {
            let channels = Int(stream.mNumberChannels)
            guard channels > 0, let src = stream.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let frames = Int(stream.mDataByteSize) / (MemoryLayout<Float>.size * channels)
            let mix = downmixInterleavedToMono(src: src, channels: channels, frames: frames)
            guard mixedChannels > 0 else {
                mono = mix
                mixedChannels = Float(channels)
                continue
            }
            let total = mixedChannels + Float(channels)
            for frame in 0..<min(mono.count, mix.count) {
                mono[frame] = (mono[frame] * mixedChannels + mix[frame] * Float(channels)) / total
            }
            mixedChannels = total
        }
        return mono
    }
}

enum AudioCaptureError: LocalizedError, Equatable {
    case operationFailed(String, OSStatus)
    case unsupportedFormat
    case internalState
    case microphoneAccessDenied
    case noInputDevice

    var errorDescription: String? {
        switch self {
        case .operationFailed(let operation, let status):
            return "\(operation) failed (Core Audio error \(status))."
        case .unsupportedFormat: return "The audio source did not provide a supported Float32 format."
        case .internalState: return "Core Audio returned an invalid capture resource."
        case .microphoneAccessDenied: return "Temponome is not allowed to use the microphone."
        case .noInputDevice: return "No microphone is available."
        }
    }

    static func check(_ status: OSStatus, operation: String) throws {
        guard status == noErr else { throw Self.operationFailed(operation, status) }
    }
}

/// Typed Core Audio operations keep error handling and partial-setup cleanup testable.
struct CaptureHardware {
    var createTap: () throws -> AudioObjectID
    var tapFormat: (AudioObjectID) throws -> AudioStreamBasicDescription
    var tapUID: (AudioObjectID) throws -> String
    var createAggregate: () throws -> AudioObjectID
    var attachTap: (AudioObjectID, String) throws -> Void
    var destroyAggregate: (AudioObjectID) -> Void
    var destroyTap: (AudioObjectID) -> Void
    /// Prompts on first use; the handler can run on any queue.
    var requestMicrophoneAccess: (@escaping (Bool) -> Void) -> Void
    /// Returns 0 when no input device is connected.
    var defaultInputDevice: () throws -> AudioObjectID
    var inputFormat: (AudioObjectID) throws -> AudioStreamBasicDescription
    var makeRecorder: (AudioObjectID, Double, DispatchQueue,
                       @escaping AudioRecorder.InputHandler,
                       @escaping (Error) -> Void) -> AudioRecording

    static let live = CaptureHardware(
        createTap: {
            let description = CATapDescription()
            description.name = "Temponome System Audio Tap"
            description.isMixdown = true
            description.isMono = true
            description.isExclusive = true
            description.muteBehavior = .unmuted
            description.processes = []
            var id: AudioObjectID = 0
            try AudioCaptureError.check(AudioHardwareCreateProcessTap(description, &id), operation: "Create audio tap")
            return id
        },
        tapFormat: { id in
            var address = capturePropertyAddress(kAudioTapPropertyFormat)
            var format = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try AudioCaptureError.check(AudioObjectGetPropertyData(id, &address, 0, nil, &size, &format), operation: "Read tap format")
            return format
        },
        tapUID: { id in
            var address = capturePropertyAddress(kAudioTapPropertyUID)
            var uid: CFString = "" as CFString
            var size = UInt32(MemoryLayout<CFString>.size)
            let status = withUnsafeMutablePointer(to: &uid) {
                AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0)
            }
            try AudioCaptureError.check(status, operation: "Read tap UID")
            return uid as String
        },
        createAggregate: {
            let description: [String: Any] = [
                kAudioAggregateDeviceNameKey as String: "Temponome Aggregate Device",
                kAudioAggregateDeviceUIDKey as String: "com.enden.temponome.aggregate.\(UUID().uuidString)",
                kAudioAggregateDeviceIsPrivateKey as String: true
            ]
            var id: AudioObjectID = 0
            try AudioCaptureError.check(AudioHardwareCreateAggregateDevice(description as CFDictionary, &id), operation: "Create aggregate device")
            return id
        },
        attachTap: { id, uid in
            // The aggregate is new and private: set its complete tap list directly.
            var address = capturePropertyAddress(kAudioAggregateDevicePropertyTapList)
            var taps: CFArray = [uid] as CFArray
            let status = withUnsafeMutablePointer(to: &taps) {
                AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<CFArray>.size), $0)
            }
            try AudioCaptureError.check(status, operation: "Attach tap to aggregate device")
        },
        destroyAggregate: { id in
            let status = AudioHardwareDestroyAggregateDevice(id)
            if status != noErr { Logger.capture.error("Destroy aggregate failed: \(status)") }
        },
        destroyTap: { id in
            let status = AudioHardwareDestroyProcessTap(id)
            if status != noErr { Logger.capture.error("Destroy tap failed: \(status)") }
        },
        requestMicrophoneAccess: { AVCaptureDevice.requestAccess(for: .audio, completionHandler: $0) },
        defaultInputDevice: {
            var address = capturePropertyAddress(kAudioHardwarePropertyDefaultInputDevice)
            var id: AudioObjectID = 0
            var size = UInt32(MemoryLayout<AudioObjectID>.size)
            try AudioCaptureError.check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id), operation: "Find default microphone")
            return id
        },
        inputFormat: { id in
            // A device's streams share one sample rate, so the first describes them all.
            var address = capturePropertyAddress(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
            var size: UInt32 = 0
            try AudioCaptureError.check(AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size), operation: "Count microphone streams")
            var streams = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
            try AudioCaptureError.check(AudioObjectGetPropertyData(id, &address, 0, nil, &size, &streams), operation: "Read microphone streams")
            guard let stream = streams.first, stream != 0 else { throw AudioCaptureError.noInputDevice }
            address = capturePropertyAddress(kAudioStreamPropertyVirtualFormat)
            var format = AudioStreamBasicDescription()
            size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try AudioCaptureError.check(AudioObjectGetPropertyData(stream, &address, 0, nil, &size, &format), operation: "Read microphone format")
            return format
        },
        makeRecorder: { AudioRecorder(deviceID: $0, sampleRate: $1, callbackQueue: $2, onInput: $3, onFailure: $4) }
    )
}

func capturePropertyAddress(_ selector: AudioObjectPropertySelector,
                            scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}
