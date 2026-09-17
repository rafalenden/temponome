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

    func test_fast_eighth_note_stream_reports_174_instead_of_116_or_87() {
        for sampleRate in [44_100.0, 48_000] {
            let delivered = expectation(description: "Fast groove at \(sampleRate) Hz")
            let spy = DetectorSpy { _, bpm in
                XCTAssertEqual(bpm, 174, accuracy: 1)
                delivered.fulfill()
            }
            let clock = SimulatedClock()
            let detector = BPMDetector(now: { clock.now })
            detector.delegate = spy
            let samples = Synth.eighthNotePercussion(bpm: 174, seconds: 12, sampleRate: sampleRate)
            feed(samples, into: detector, sampleRate: sampleRate, startingAt: 0, clock: clock)
            wait(for: [delivered], timeout: 2)
            XCTAssertEqual(spy.count, 1)
            XCTAssertGreaterThanOrEqual(spy.confidence, 0.4)
        }
    }

    func test_swung_stream_reports_129_instead_of_194() {
        for sampleRate in [44_100.0, 48_000] {
            let delivered = expectation(description: "Swung groove at \(sampleRate) Hz")
            let spy = DetectorSpy { _, bpm in
                XCTAssertEqual(bpm, 129, accuracy: 1)
                delivered.fulfill()
            }
            let clock = SimulatedClock()
            let detector = BPMDetector(now: { clock.now })
            detector.delegate = spy
            let samples = Synth.swungPercussion(bpm: 129, seconds: 12, sampleRate: sampleRate)
            feed(samples, into: detector, sampleRate: sampleRate, startingAt: 0, clock: clock)
            wait(for: [delivered], timeout: 2)
            XCTAssertEqual(spy.count, 1)
        }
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

    // Regression: aubio guesses a tempo for an intro without a real beat and keeps
    // re-reporting it, which used to reach consensus and display as high confidence.
    func test_arhythmic_intro_is_not_reported_and_groove_wins() {
        let delivered = expectation(description: "Groove tempo delivered")
        let spy = DetectorSpy { _, bpm in
            XCTAssertEqual(bpm, 140, accuracy: 2, "Only the real groove tempo may be reported")
            delivered.fulfill()
        }
        let sampleRate = 48000.0
        let intro = Self.buriedClickIntro(sampleRate: sampleRate)
        let clock = SimulatedClock()
        let detector = BPMDetector(now: { clock.now })
        detector.delegate = spy

        feed(intro, into: detector, sampleRate: sampleRate, startingAt: 0, clock: clock)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(spy.count, 0, "A tempo without rhythmic support must not be finished as stable")
        XCTAssertFalse(detector.finalizeBestEffort(), "Timeout must not settle on an uncorroborated tempo early")
        XCTAssertTrue(detector.shouldContinueListeningOnTimeout())

        let groove = Synth.clickTrack(bpm: 140, seconds: 12, sampleRate: sampleRate)
        feed(groove, into: detector, sampleRate: sampleRate, startingAt: intro.count, clock: clock)
        wait(for: [delivered], timeout: 2)
        XCTAssertEqual(spy.count, 1)
        XCTAssertGreaterThanOrEqual(spy.confidence, 0.4, "A corroborated groove should not be reported as low confidence")
    }

    func test_uncorroborated_candidate_is_low_confidence_once_listening_budget_is_spent() {
        let spy = DetectorSpy { _, _ in }
        let sampleRate = 48000.0
        let clock = SimulatedClock()
        let detector = BPMDetector(now: { clock.now })
        detector.delegate = spy

        // The detector must neither trust the buried tempo nor wait for a better one forever.
        let samples = Self.buriedClickIntro(sampleRate: sampleRate)
        XCTAssertLessThan(TempoPeriodicity.strength(samples: samples, sampleRate: sampleRate, bpm: 120),
                          TempoPeriodicity.corroborationThreshold)

        feed(samples, into: detector, sampleRate: sampleRate, startingAt: 0, clock: clock)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(spy.count, 0)
        XCTAssertFalse(detector.finalizeBestEffort(), "Uncorroborated candidate must not be finalized early")
        XCTAssertTrue(detector.shouldContinueListeningOnTimeout())

        clock.now = Date(timeIntervalSince1970: 21)
        XCTAssertTrue(detector.finalizeBestEffort(), "Once the budget is spent, the candidate is reported")
        XCTAssertFalse(detector.shouldContinueListeningOnTimeout())
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(spy.count, 1)
        XCTAssertEqual(BPMConfidence(score: spy.confidence), .low)
    }

    // Loud irregular hits bury a quiet 120 BPM click: aubio keeps repeating a tempo
    // that the energy envelope barely supports.
    private static func buriedClickIntro(sampleRate: Double) -> [Float] {
        let irregular = Synth.irregularClicks(seconds: 12, sampleRate: sampleRate, seed: 2)
        let quietClicks = Synth.clickTrack(bpm: 120, seconds: 12, sampleRate: sampleRate, clickAmplitude: 0.3)
        return zip(irregular, quietClicks).map { min(1, $0 + $1) }
    }

    // 511 verifies that aubio's 64-sample hop carries leftovers between callbacks.
    private func feed(_ samples: [Float], into detector: BPMDetector, sampleRate: Double, startingAt sampleOffset: Int, clock: SimulatedClock) {
        for offset in stride(from: 0, to: samples.count, by: 511) {
            let end = min(samples.count, offset + 511)
            clock.now = Date(timeIntervalSince1970: Double(sampleOffset + offset) / sampleRate)
            detector.processAudioBuffer(buffer(samples[offset..<end], sampleRate: sampleRate))
        }
    }

    private func feedSession(delegate: BPMDetectorDelegate) -> BPMDetector {
        let clock = SimulatedClock()
        let detector = BPMDetector(now: { clock.now })
        detector.delegate = delegate
        let sampleRate = 48000.0
        let samples = Synth.clickTrack(bpm: 120, seconds: 12, sampleRate: sampleRate)
        feed(samples, into: detector, sampleRate: sampleRate, startingAt: 0, clock: clock)
        return detector
    }
}

private final class SimulatedClock {
    var now = Date(timeIntervalSince1970: 0)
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
