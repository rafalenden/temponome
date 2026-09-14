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

    func test_core_audio_status_is_preserved() {
        XCTAssertNoThrow(try AudioCaptureError.check(noErr, operation: "Attach tap"))
        XCTAssertThrowsError(try AudioCaptureError.check(-50, operation: "Attach tap")) {
            XCTAssertEqual($0 as? AudioCaptureError, .operationFailed("Attach tap", -50))
        }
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
