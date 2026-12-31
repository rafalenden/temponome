import XCTest
import AVFoundation
import CoreAudio
@testable import Temponome

final class AudioCaptureLifecycleTests: XCTestCase {
    func test_each_setup_failure_reports_original_error_and_cleans_up() {
        for failingStage in 0...5 {
            let failed = expectation(description: "Setup stage \(failingStage) fails")
            let failure = AudioCaptureError.operationFailed("Injected stage \(failingStage)", -1234)
            var events: [String] = []
            let check: (Int) throws -> Void = { stage in
                if stage == failingStage { throw failure }
            }
            let recorder = FakeRecording()
            recorder.start = { try check(5) }
            recorder.stop = { events.append("stop") }
            let hardware = CaptureHardware(
                createTap: { try check(0); return 1 },
                tapFormat: { _ in try check(1); return Self.format },
                tapUID: { _ in try check(2); return "tap" },
                createAggregate: { try check(3); return 2 },
                attachTap: { _, _ in try check(4) },
                destroyAggregate: { _ in events.append("aggregate") },
                destroyTap: { _ in events.append("tap") },
                requestMicrophoneAccess: { _ in XCTFail("System audio must not request the microphone") },
                defaultInputDevice: { XCTFail("System audio must not open the microphone"); return 0 },
                inputFormat: { _ in Self.format },
                makeRecorder: { _, _, _, _, _ in recorder }
            )
            let spy = CaptureSpy { error in
                XCTAssertTrue(Thread.isMainThread)
                XCTAssertEqual(error as? AudioCaptureError, failure)
                let expected = failingStage == 0 ? [] : failingStage < 4 ? ["tap"] : failingStage == 4 ? ["aggregate", "tap"] : ["stop", "aggregate", "tap"]
                XCTAssertEqual(events, expected)
                failed.fulfill()
            }
            let capture = AudioCapture(hardware: hardware)
            capture.delegate = spy
            capture.startCapture()
            wait(for: [failed], timeout: 2)
        }
    }

    func test_stop_is_idempotent_and_discards_queued_buffers() {
        let stopped = expectation(description: "Queued audio discarded after stop")
        var events: [String] = []
        var received = 0
        let recorder = FakeRecording()
        recorder.stop = { events.append("stop") }
        let hardware = CaptureHardware(
            createTap: { 1 }, tapFormat: { _ in Self.format }, tapUID: { _ in "tap" },
            createAggregate: { 2 }, attachTap: { _, _ in },
            destroyAggregate: { _ in events.append("aggregate") },
            destroyTap: { _ in events.append("tap") },
            requestMicrophoneAccess: { _ in XCTFail("System audio must not request the microphone") },
            defaultInputDevice: { XCTFail("System audio must not open the microphone"); return 0 },
            inputFormat: { _ in Self.format },
            makeRecorder: { _, _, queue, onInput, _ in
                recorder.start = {
                    queue.async {
                        var sample: Float = 0
                        onInput(&sample, 1, 48000)
                        XCTAssertEqual(received, 0)
                        XCTAssertEqual(events, ["stop", "aggregate", "tap"])
                        stopped.fulfill()
                    }
                }
                return recorder
            }
        )
        // Suspend setup until both stop requests are queued, without sleeping.
        let gate = DispatchSemaphore(value: 0)
        var gatedHardware = hardware
        gatedHardware.createTap = { gate.wait(); return 1 }
        let gated = AudioCapture(hardware: gatedHardware, onBuffer: { _ in received += 1 })
        gated.startCapture()
        gated.stopCapture()
        gated.stopCapture()
        gate.signal()
        wait(for: [stopped], timeout: 2)
    }

    func test_microphone_records_default_input_without_creating_a_tap() {
        let received = expectation(description: "Microphone audio delivered")
        let stopped = expectation(description: "Microphone IO stopped")
        let recorder = FakeRecording()
        recorder.stop = { stopped.fulfill() }
        var hardware = Self.microphoneHardware(granted: true)
        hardware.makeRecorder = { deviceID, sampleRate, queue, onInput, _ in
            XCTAssertEqual(deviceID, 7)
            XCTAssertEqual(sampleRate, 24000)
            recorder.start = {
                queue.async {
                    var sample: Float = 0.5
                    onInput(&sample, 1, sampleRate)
                }
            }
            return recorder
        }
        let capture = AudioCapture(source: .microphone, hardware: hardware) { buffer in
            XCTAssertEqual(buffer.format.sampleRate, 24000)
            XCTAssertEqual(buffer.floatChannelData?[0][0], 0.5)
            received.fulfill()
        }
        capture.startCapture()
        wait(for: [received], timeout: 2)
        capture.stopCapture()
        wait(for: [stopped], timeout: 2)
    }

    func test_unavailable_microphone_reports_why() {
        var noDevice = Self.microphoneHardware(granted: true)
        noDevice.defaultInputDevice = { 0 }
        var denied = Self.microphoneHardware(granted: false)
        denied.defaultInputDevice = { XCTFail("Denied access must not open the microphone"); return 7 }
        var integerFormat = Self.microphoneHardware(granted: true)
        integerFormat.inputFormat = { _ in
            var format = Self.inputFormat
            format.mFormatFlags = kAudioFormatFlagIsSignedInteger
            return format
        }
        for (hardware, expected) in [(noDevice, AudioCaptureError.noInputDevice),
                                     (denied, .microphoneAccessDenied),
                                     (integerFormat, .unsupportedFormat)] {
            let failed = expectation(description: "Fails with \(expected)")
            let spy = CaptureSpy { error in
                XCTAssertTrue(Thread.isMainThread)
                XCTAssertEqual(error as? AudioCaptureError, expected)
                failed.fulfill()
            }
            let capture = AudioCapture(source: .microphone, hardware: hardware)
            capture.delegate = spy
            capture.startCapture()
            wait(for: [failed], timeout: 2)
        }
    }

    func test_stop_during_microphone_prompt_never_opens_the_device() {
        for granted in [true, false] {
            var answerPrompt: ((Bool) -> Void)?
            var hardware = Self.microphoneHardware(granted: granted)
            hardware.requestMicrophoneAccess = { answerPrompt = $0 }
            hardware.defaultInputDevice = { XCTFail("A stopped session must not open the microphone"); return 7 }
            let spy = CaptureSpy { _ in XCTFail("A stopped session must not report errors") }
            let capture = AudioCapture(source: .microphone, hardware: hardware)
            capture.delegate = spy
            capture.startCapture()
            capture.stopCapture()
            answerPrompt?(granted)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
    }

    func test_core_audio_status_is_preserved() {
        XCTAssertNoThrow(try AudioCaptureError.check(noErr, operation: "Attach tap"))
        XCTAssertThrowsError(try AudioCaptureError.check(-50, operation: "Attach tap")) {
            XCTAssertEqual($0 as? AudioCaptureError, .operationFailed("Attach tap", -50))
        }
    }

    private static func microphoneHardware(granted: Bool) -> CaptureHardware {
        CaptureHardware(
            createTap: { XCTFail("The microphone must not create a tap"); return 0 },
            tapFormat: { _ in format }, tapUID: { _ in "" },
            createAggregate: { XCTFail("The microphone must not create an aggregate"); return 0 },
            attachTap: { _, _ in },
            destroyAggregate: { _ in XCTFail("The microphone owns no aggregate") },
            destroyTap: { _ in XCTFail("The microphone owns no tap") },
            requestMicrophoneAccess: { $0(granted) },
            defaultInputDevice: { 7 },
            inputFormat: { _ in inputFormat },
            makeRecorder: { _, _, _, _, _ in FakeRecording() }
        )
    }

    /// Interleaved stereo at a Bluetooth headset's rate, unlike the mono system audio tap.
    private static var inputFormat: AudioStreamBasicDescription {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24000, channels: 2, interleaved: true)!
        return withExtendedLifetime(format) { format.streamDescription.pointee }
    }

    private static var format: AudioStreamBasicDescription {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false)!
        return withExtendedLifetime(format) { format.streamDescription.pointee }
    }
}

private final class FakeRecording: AudioRecording {
    var start: () throws -> Void = {}
    var stop: () -> Void = {}
    func beginIO() throws { try start() }
    func endIO() { stop() }
}

private final class CaptureSpy: AudioCaptureDelegate {
    let failed: (Error) -> Void
    init(failed: @escaping (Error) -> Void) { self.failed = failed }
    func audioCapture(_ capture: AudioCapture, didFail error: Error) { failed(error) }
}
