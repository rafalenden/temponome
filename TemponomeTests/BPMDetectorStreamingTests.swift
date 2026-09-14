import XCTest
import AVFoundation
@testable import Temponome

final class BPMDetectorStreamingTests: XCTestCase {
    private func buffer(_ samples: ArraySlice<Float>, sampleRate: Double) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = buffer.frameCapacity
        samples.withUnsafeBufferPointer { pointer in
            buffer.floatChannelData![0].update(from: pointer.baseAddress!, count: samples.count)
        }
        return buffer
    }

    func test_silent_stream_is_bounded_before_any_beat() {
        for sampleRate in [44100.0, 48000.0] {
            let detector = BPMDetector()
            let silence = buffer(Array(repeating: Float(0), count: Int(sampleRate))[...], sampleRate: sampleRate)
            for _ in 0..<30 { detector.processAudioBuffer(silence) }
            XCTAssertEqual(detector.bufferedSampleCount, Int(sampleRate * 12))
            XCTAssertTrue(detector.shouldContinueListeningOnTimeout())
            XCTAssertFalse(detector.finalizeBestEffort())
            detector.reset()
            detector.processAudioBuffer(silence)
            XCTAssertEqual(detector.bufferedSampleCount, 0, "Stopped sessions must reject late audio")
        }
    }

    func test_stream_detects_once_with_non_hop_aligned_buffers() {
        let delivered = expectation(description: "Live tempo delivered")
        let spy = DetectorSpy { _, bpm in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(bpm, 120, accuracy: 2)
            delivered.fulfill()
        }
        let detector = feedSession(delegate: spy)
        XCTAssertTrue(detector.finalizeBestEffort(), "Timeout must preserve the queued result")
        wait(for: [delivered], timeout: 2)
        XCTAssertEqual(spy.count, 1)
        XCTAssertEqual(BPMConfidence(score: spy.confidence), .high,
                       "Repeated BPM observations should be high confidence")
        XCTAssertLessThanOrEqual(spy.confidence, 1)
        XCTAssertEqual(detector.bufferedSampleCount, 0)
        XCTAssertFalse(detector.finalizeBestEffort())
    }

    func test_reset_discards_queued_result_before_next_session() {
        let delivered = expectation(description: "Only replacement session delivered")
        var replacement: BPMDetector?
        let spy = DetectorSpy { detector, _ in
            XCTAssertTrue(detector === replacement)
            delivered.fulfill()
        }
        let old = feedSession(delegate: spy)
        old.reset() // The main queue has not run the old completion yet.
        replacement = feedSession(delegate: spy)
        wait(for: [delivered], timeout: 2)
        XCTAssertEqual(spy.count, 1)
    }

    func test_reset_and_timeout_can_race_with_input_safely() {
        let silence = buffer(Array(repeating: Float(0), count: 512)[...], sampleRate: 48000)
        for _ in 0..<20 {
            let detector = BPMDetector()
            DispatchQueue.concurrentPerform(iterations: 30) { index in
                switch index % 3 {
                case 0: detector.processAudioBuffer(silence)
                case 1: _ = detector.finalizeBestEffort()
                default: detector.reset()
                }
            }
            XCTAssertEqual(detector.bufferedSampleCount, 0)
            XCTAssertFalse(detector.shouldContinueListeningOnTimeout())
        }
    }

    private func feedSession(delegate: BPMDetectorDelegate) -> BPMDetector {
        var time = Date(timeIntervalSince1970: 0)
        let detector = BPMDetector(now: { time })
        detector.delegate = delegate
        let sampleRate = 48000.0
        let samples = Synth.clickTrack(bpm: 120, seconds: 12, sampleRate: sampleRate)
        // 511 verifies that aubio's 64-sample hop carries leftovers between callbacks.
        for offset in stride(from: 0, to: samples.count, by: 511) {
            let end = min(samples.count, offset + 511)
            time = Date(timeIntervalSince1970: Double(offset) / sampleRate)
            detector.processAudioBuffer(buffer(samples[offset..<end], sampleRate: sampleRate))
        }
        return detector
    }
}

private final class DetectorSpy: BPMDetectorDelegate {
    private let received: (BPMDetector, Int) -> Void
    private(set) var count = 0
    private(set) var confidence: Double = 0
    init(received: @escaping (BPMDetector, Int) -> Void) { self.received = received }
    func bpmDetector(_ detector: BPMDetector, didDetectBPM bpm: Int, confidence: Double) {
        count += 1
        self.confidence = confidence
        received(detector, bpm)
    }
}
