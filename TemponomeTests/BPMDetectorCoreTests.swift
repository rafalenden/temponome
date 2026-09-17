import XCTest
@testable import Temponome

final class BPMDetectorAnalysisTests: XCTestCase {
    func assertBPM(_ expected: Double, actual: Double, tol: Double = 1.0, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(expected, actual, accuracy: tol, file: file, line: line)
    }

    func test_120_bpm_clean() throws {
        let sr = 44100.0
        let samples = Synth.clickTrack(bpm: 120, seconds: 8, sampleRate: sr)
        let result = try BPMDetector.analyze(samples: samples, sampleRate: sr)
        assertBPM(120, actual: result.bpm, tol: 2.0)
        XCTAssertGreaterThan(result.confidence, 0.1)
    }

    func test_90_bpm_clean_48k() throws {
        let sr = 48000.0
        let samples = Synth.clickTrack(bpm: 90, seconds: 10, sampleRate: sr)
        let result = try BPMDetector.analyze(samples: samples, sampleRate: sr)
        assertBPM(90, actual: result.bpm)
        XCTAssertGreaterThan(result.confidence, 0.1)
    }

    func test_128_bpm_with_noise() throws {
        let sr = 44100.0
        let samples = Synth.clickTrack(bpm: 128, seconds: 10, sampleRate: sr, noise: 0.05)
        let result = try BPMDetector.analyze(samples: samples, sampleRate: sr)
        assertBPM(128, actual: result.bpm, tol: 2.5)
    }

    func test_double_half_time_bias() throws {
        let sr = 44100.0
        // A 60 BPM click track can be misread as 120 BPM; ensure normalization.
        let samples = Synth.clickTrack(bpm: 60, seconds: 12, sampleRate: sr)
        let result = try BPMDetector.analyze(samples: samples, sampleRate: sr, minBPM: 60, maxBPM: 200)
        // Accept base tempo or common double-time equivalent.
        let is60 = abs(result.bpm - 60) <= 1.0
        let is120 = abs(result.bpm - 120) <= 1.5
        XCTAssertTrue(is60 || is120, "Expected ~60 BPM (or ~120 double-time), got \(result.bpm)")
    }

    func test_fast_eighth_note_pulse_is_not_halved_or_reported_as_three_to_two_alias() throws {
        for sampleRate in [44_100.0, 48_000] {
            for bpm in [174.0, 190] {
                let samples = Synth.eighthNotePercussion(bpm: bpm, seconds: 12, sampleRate: sampleRate)
                let result = try BPMDetector.analyze(samples: samples, sampleRate: sampleRate)
                XCTAssertEqual(result.bpm, bpm, accuracy: 1)
            }
        }
    }

    func test_swing_grid_does_not_override_stronger_beat_period() throws {
        for sampleRate in [44_100.0, 48_000] {
            for bpm in [100.0, 120, 129] {
                let samples = Synth.swungPercussion(bpm: bpm, seconds: 8, sampleRate: sampleRate)
                let result = try BPMDetector.analyze(samples: samples, sampleRate: sampleRate)
                XCTAssertEqual(result.bpm, bpm, accuracy: 1,
                               "Swung subdivisions must not report the 3:2 alias at \(bpm * 1.5) BPM")
            }
        }
    }

    func test_not_enough_data() {
        let sr = 44100.0
        let samples = Synth.clickTrack(bpm: 120, seconds: 0.5, sampleRate: sr)
        XCTAssertThrowsError(try BPMDetector.analyze(samples: samples, sampleRate: sr)) { error in
            guard case BeatDetectionError.notEnoughData = error else { return XCTFail("Unexpected error") }
        }
    }

    func test_silence_yields_low_confidence() throws {
        let sr = 44100.0
        let seconds = 8.0
        let samples = [Float](repeating: 0, count: Int(seconds * sr))
        let result = try BPMDetector.analyze(samples: samples, sampleRate: sr)
        XCTAssertLessThan(result.confidence, 0.05, "Silence should lead to near-zero confidence")
    }
}

final class RhythmGridEstimatorTests: XCTestCase {
    func test_resolves_three_to_two_tempo_alias_from_syncopated_onsets() throws {
        // Original mathematical rhythm: mixed sixteenth-note intervals, not measured audio.
        let sixteenth = 60.0 / 148 / 4
        let steps = [3, 3, 4, 2, 4, 3, 3, 4, 3, 3, 3, 3, 4, 2, 4, 3, 3, 2, 2, 2, 4, 3, 3, 4, 2]
        let onsetTimes = steps.reduce(into: [0.0]) { times, step in
            times.append(times[times.count - 1] + Double(step) * sixteenth)
        }

        let estimate = try XCTUnwrap(RhythmGridEstimator.estimate(onsetTimes: onsetTimes))

        XCTAssertEqual(estimate.bpm, 148, accuracy: 0.25)
        XCTAssertGreaterThan(estimate.score, 0.9)
        XCTAssertGreaterThan(estimate.margin, 0.3)
    }

    func test_eighth_note_pulse_resolves_fast_tempo_despite_timing_jitter() throws {
        // A fast eighth-note pulse also fits a half-time sixteenth grid.
        // Small timing errors must not favor the coarser half-time alias.
        for bpm in [148.0, 174, 190] {
            let interval = 30.0 / bpm
            let onsetTimes: [Double] = (0..<64).map { index in
                let jitter = sin(Double(index) * 1.7) * 0.003
                return Double(index) * interval + jitter
            }
            let estimate = try XCTUnwrap(RhythmGridEstimator.estimate(onsetTimes: onsetTimes))
            XCTAssertEqual(estimate.bpm, bpm, accuracy: 0.25)
        }
    }

    func test_rejects_grid_when_regular_clicks_have_multiple_valid_tempos() {
        let onsetTimes = stride(from: 0.0, through: 8.0, by: 0.5).map { $0 }

        XCTAssertNil(RhythmGridEstimator.estimate(onsetTimes: onsetTimes))
    }
}

final class AubioOnsetDetectorTests: XCTestCase {
    func test_quiet_attacks_preserve_the_same_rhythmic_grid() throws {
        for sampleRate in [44_100.0, 48_000] {
            for gain: Float in [1, 0.1, 0.05] {
                let samples = Synth.eighthNotePercussion(bpm: 120, seconds: 8, sampleRate: sampleRate)
                    .map { $0 * gain }
                let detector = AubioOnsetDetector(sampleRate: UInt32(sampleRate))
                let hopSize = Int(detector.hopSizeValue)
                var onsets: [Double] = []
                for offset in stride(from: 0, to: samples.count, by: hopSize) {
                    let end = min(samples.count, offset + hopSize)
                    if let time = detector.process(samples: samples[offset..<end]) {
                        onsets.append(time)
                    }
                }
                let estimate = try XCTUnwrap(RhythmGridEstimator.estimate(onsetTimes: onsets),
                                            "Quiet attacks must still define the grid at gain \(gain)")
                XCTAssertEqual(estimate.bpm, 120, accuracy: 0.25)
            }
        }
    }
}

final class TempoPeriodicityTests: XCTestCase {
    private let sr = 48000.0

    func test_click_track_is_strongly_periodic_at_its_tempo_and_octaves() {
        let samples = Synth.clickTrack(bpm: 120, seconds: 8, sampleRate: sr, noise: 0.05)

        XCTAssertGreaterThan(TempoPeriodicity.strength(samples: samples, sampleRate: sr, bpm: 120), 0.6)
        XCTAssertGreaterThan(TempoPeriodicity.strength(samples: samples, sampleRate: sr, bpm: 60), 0.6)
        XCTAssertGreaterThan(TempoPeriodicity.strength(samples: samples, sampleRate: sr, bpm: 240), 0.6)
        XCTAssertEqual(TempoPeriodicity.quality(strength: TempoPeriodicity.strength(samples: samples, sampleRate: sr, bpm: 120)), 1)
    }

    func test_click_track_is_not_periodic_at_unrelated_tempos() {
        let samples = Synth.clickTrack(bpm: 120, seconds: 8, sampleRate: sr)

        for bpm in [99.0, 180.0, 90.0, 137.0] {
            let strength = TempoPeriodicity.strength(samples: samples, sampleRate: sr, bpm: bpm)
            XCTAssertLessThan(strength, TempoPeriodicity.corroborationThreshold, "120 BPM clicks should not support \(bpm) BPM")
        }
    }

    func test_irregular_clicks_do_not_support_any_tempo() {
        let samples = Synth.irregularClicks(seconds: 12, sampleRate: sr)

        for bpm in stride(from: 60.0, through: 200.0, by: 7.0) {
            let strength = TempoPeriodicity.strength(samples: samples, sampleRate: sr, bpm: bpm)
            XCTAssertLessThan(strength, TempoPeriodicity.corroborationThreshold, "Arhythmic clicks should not support \(bpm) BPM")
            XCTAssertLessThan(TempoPeriodicity.quality(strength: strength), 0.4)
        }
    }

    func test_silence_and_too_short_input_score_zero() {
        XCTAssertEqual(TempoPeriodicity.strength(samples: [Float](repeating: 0, count: Int(sr) * 4), sampleRate: sr, bpm: 120), 0)
        XCTAssertEqual(TempoPeriodicity.strength(samples: Synth.clickTrack(bpm: 120, seconds: 0.5, sampleRate: sr), sampleRate: sr, bpm: 120), 0)
        XCTAssertEqual(TempoPeriodicity.strength(samples: [], sampleRate: sr, bpm: 120), 0)
        XCTAssertEqual(TempoPeriodicity.strength(samples: Synth.clickTrack(bpm: 120, seconds: 4, sampleRate: sr), sampleRate: sr, bpm: .nan), 0)
    }

    func test_quality_ramps_between_noise_floor_and_clear_groove() {
        XCTAssertEqual(TempoPeriodicity.quality(strength: 0.05), 0)
        XCTAssertEqual(TempoPeriodicity.quality(strength: 0.15), 0)
        XCTAssertEqual(TempoPeriodicity.quality(strength: 0.3), 0.5, accuracy: 0.001)
        XCTAssertEqual(TempoPeriodicity.quality(strength: 0.45), 1)
        XCTAssertEqual(TempoPeriodicity.quality(strength: 0.9), 1)
    }
}

final class TempoConsensusTests: XCTestCase {
    func test_confidence_follows_repeatability_and_spread() throws {
        var consensus = TempoConsensus()
        [120.0, 120.2, 119.8, 120.1].forEach { consensus.add($0) }

        let bpm = try XCTUnwrap(consensus.stableEstimate())
        XCTAssertGreaterThan(consensus.confidence(for: bpm), 0.9)
        XCTAssertEqual(BPMConfidence(score: consensus.confidence(for: bpm)), .high)
    }

    func test_confidence_is_low_when_observations_disagree() {
        var consensus = TempoConsensus()
        [90.0, 105.0, 120.0, 135.0, 150.0].forEach { consensus.add($0) }
        XCTAssertEqual(BPMConfidence(score: consensus.confidence(for: 120)), .low)
    }

    func test_best_effort_confidence_is_medium() throws {
        var consensus = TempoConsensus()
        [140.8, 139.7, 140.2].forEach { consensus.add($0) }
        let bpm = try XCTUnwrap(consensus.bestEffortEstimate())
        XCTAssertEqual(BPMConfidence(score: consensus.confidence(for: bpm)), .medium)
    }

    func test_stable_estimate_uses_repeated_tempo_instead_of_outlier() throws {
        var consensus = TempoConsensus()

        [92.0, 128.4, 127.8, 128.1, 128.6].forEach { consensus.add($0) }

        let estimate = try XCTUnwrap(consensus.stableEstimate())
        XCTAssertEqual(estimate, 128.25, accuracy: 0.01)
    }

    func test_stable_estimate_requires_agreement() {
        var consensus = TempoConsensus()

        [90.0, 105.0, 120.0, 135.0, 150.0].forEach { consensus.add($0) }

        XCTAssertNil(consensus.stableEstimate())
        XCTAssertNil(consensus.bestEffortEstimate())
    }

    func test_best_effort_accepts_three_matching_observations() throws {
        var consensus = TempoConsensus()

        [140.8, 139.7, 140.2].forEach { consensus.add($0) }

        XCTAssertNil(consensus.stableEstimate())
        let estimate = try XCTUnwrap(consensus.bestEffortEstimate())
        XCTAssertEqual(estimate, 140.2, accuracy: 0.01)
        XCTAssertEqual(BPMConfidence(score: consensus.confidence(for: estimate)), .medium)
    }

    func test_old_observations_are_discarded() throws {
        var consensus = TempoConsensus(maximumObservations: 4, stableObservationCount: 3)

        [90.0, 90.1, 120.0, 120.1, 119.9, 120.2].forEach { consensus.add($0) }

        XCTAssertEqual(consensus.observations.count, 4)
        let estimate = try XCTUnwrap(consensus.stableEstimate())
        XCTAssertEqual(estimate, 120.05, accuracy: 0.01)
    }
}
