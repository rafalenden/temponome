import Foundation
import AVFoundation
import Accelerate
import OSLog
import aubio

struct BeatDetectionResult: Equatable {
    let bpm: Double
    let confidence: Double
}

struct RhythmGridEstimate: Equatable {
    let bpm: Double
    let score: Double
    let margin: Double
}

enum RhythmGridEstimator {
    static func estimate(onsetTimes: [Double],
                         minBPM: Double = 60,
                         maxBPM: Double = 200) -> RhythmGridEstimate? {
        guard onsetTimes.count >= 8 else { return nil }

        var differences: [Double] = []
        for firstIndex in 0..<(onsetTimes.count - 1) {
            for secondIndex in (firstIndex + 1)..<onsetTimes.count {
                let difference = onsetTimes[secondIndex] - onsetTimes[firstIndex]
                if difference > 2.5 { break }
                if difference >= 0.08 {
                    differences.append(difference)
                }
            }
        }
        guard differences.count >= 20 else { return nil }

        // Prefer an eighth-note grid when it is unambiguous. A continuous
        // eighth-note pulse otherwise ties its half-time sixteenth-note grid,
        // allowing a 2:3 alias from the beat tracker to survive.
        for subdivisions in [2.0, 4.0] {
            let candidates = stride(from: minBPM, through: maxBPM, by: 0.25).map { bpm -> (bpm: Double, score: Double) in
                let gridDuration = 60 / bpm / subdivisions
                let score = differences.reduce(0.0) { total, difference in
                    let gridUnits = difference / gridDuration
                    let fractionalError = abs(gridUnits - gridUnits.rounded())
                    return total + exp(-0.5 * pow(fractionalError / 0.08, 2))
                } / Double(differences.count)
                return (bpm, score)
            }.sorted { $0.score > $1.score }

            guard let best = candidates.first,
                  let runnerUp = candidates.first(where: { abs($0.bpm - best.bpm) > 2 }) else {
                continue
            }
            let margin = best.score - runnerUp.score
            if best.score >= 0.7 && margin >= 0.12 {
                return RhythmGridEstimate(bpm: best.bpm, score: best.score, margin: margin)
            }
        }
        return nil
    }
}

// A sensitive onset pass recovers attacks masked by dense mixes. Keep the
// selective pass when it has a grid; weak texture must not displace it.
enum AdaptiveRhythmGrid {
    static func estimate(onsetTimes: [Double], sensitiveOnsetTimes: [Double],
                         minBPM: Double = 60, maxBPM: Double = 200) -> RhythmGridEstimate? {
        if let primary = RhythmGridEstimator.estimate(onsetTimes: onsetTimes, minBPM: minBPM, maxBPM: maxBPM) {
            return primary
        }
        guard let fallback = RhythmGridEstimator.estimate(onsetTimes: sensitiveOnsetTimes, minBPM: minBPM, maxBPM: maxBPM),
              fallback.score >= 0.85 else { return nil }
        return fallback
    }
}

// Aubio keeps reporting a period even for arhythmic audio, and re-reading that
// tracker agrees with itself. Check the audio directly instead: how strongly does
// the energy envelope repeat at the reported beat (or two-beat) period?
enum TempoPeriodicity {
    static let frameDuration: Double = 0.005

    static func strength(samples: [Float], sampleRate: Double, bpm: Double) -> Double {
        guard bpm.isFinite, bpm > 0, sampleRate > 0 else { return 0 }
        let frameLength = max(1, Int(sampleRate * frameDuration))
        let frameCount = samples.count / frameLength
        guard frameCount > 2 else { return 0 }

        var envelope = [Float](repeating: 0, count: frameCount)
        samples.withUnsafeBufferPointer { pointer in
            for frame in 0..<frameCount {
                var meanSquare: Float = 0
                vDSP_measqv(pointer.baseAddress! + frame * frameLength, 1, &meanSquare, vDSP_Length(frameLength))
                envelope[frame] = sqrt(meanSquare)
            }
        }

        // Half-wave rectified flux emphasizes attacks; removing the mean keeps
        // sustained loudness from correlating at every lag.
        var flux = [Float](repeating: 0, count: frameCount)
        for frame in 1..<frameCount {
            flux[frame] = max(0, envelope[frame] - envelope[frame - 1])
        }
        var mean: Float = 0
        vDSP_meanv(flux, 1, &mean, vDSP_Length(frameCount))
        var negativeMean = -mean
        let centeredFlux = [Float](unsafeUninitializedCapacity: frameCount) { buffer, initializedCount in
            vDSP_vsadd(flux, 1, &negativeMean, buffer.baseAddress!, 1, vDSP_Length(frameCount))
            initializedCount = frameCount
        }
        flux = centeredFlux
        var energy: Float = 0
        vDSP_dotpr(flux, 1, flux, 1, &energy, vDSP_Length(frameCount))
        guard energy > 0 else { return 0 }

        let beatFrames = 60 / bpm / frameDuration
        // Half-time grooves repeat most strongly every two beats.
        let lags = [beatFrames, beatFrames * 2].flatMap { period -> [Int] in
            let center = Int(period.rounded())
            return [center - 1, center, center + 1]
        }
        var best: Float = 0
        for lag in lags where lag > 0 && lag * 3 <= frameCount {
            var correlation: Float = 0
            flux.withUnsafeBufferPointer { pointer in
                vDSP_dotpr(pointer.baseAddress!, 1, pointer.baseAddress! + lag, 1, &correlation, vDSP_Length(frameCount - lag))
            }
            best = max(best, correlation / energy)
        }
        return Double(min(1, max(0, best)))
    }

    // Arhythmic audio scores below 0.06 at aubio's guess and rhythmic aliases stay
    // under 0.2, while real grooves and click tracks reach 0.45 and above.
    static let corroborationThreshold: Double = 0.3

    static func quality(strength: Double) -> Double {
        min(1, max(0, (strength - 0.15) / 0.3))
    }
}

struct TempoConsensus {
    private(set) var observations: [Double] = []

    let tolerance: Double
    let maximumObservations: Int
    let stableObservationCount: Int
    let stableFraction: Double

    init(tolerance: Double = 1.5,
         maximumObservations: Int = 8,
         stableObservationCount: Int = 4,
         stableFraction: Double = 0.6) {
        self.tolerance = tolerance
        self.maximumObservations = maximumObservations
        self.stableObservationCount = stableObservationCount
        self.stableFraction = stableFraction
    }

    mutating func add(_ bpm: Double) {
        guard bpm.isFinite, bpm > 0 else { return }

        observations.append(bpm)
        if observations.count > maximumObservations {
            observations.removeFirst(observations.count - maximumObservations)
        }
    }

    // Aubio's raw confidence is an internal peak ratio, not a calibrated 0...1
    // reliability score. Rate the observed tempo's repeatability instead.
    func confidence(for bpm: Double) -> Double {
        guard !observations.isEmpty, bpm.isFinite, tolerance > 0 else { return 0 }
        let matches = observations.filter { abs($0 - bpm) <= tolerance }
        guard !matches.isEmpty else { return 0 }

        let agreement = Double(matches.count) / Double(observations.count)
        let support = min(1, Double(matches.count) / Double(max(1, stableObservationCount)))
        let meanDeviation = matches.reduce(0.0) { $0 + abs($1 - bpm) } / Double(matches.count)
        let precision = 1 - 0.5 * min(1, meanDeviation / tolerance)
        return agreement * support * precision
    }

    func stableEstimate() -> Double? {
        estimate(minimumMatches: stableObservationCount, minimumFraction: stableFraction)
    }

    func bestEffortEstimate() -> Double? {
        estimate(minimumMatches: 3, minimumFraction: 0.5)
    }

    private func estimate(minimumMatches: Int, minimumFraction: Double) -> Double? {
        guard observations.count >= minimumMatches else { return nil }

        let clusters = observations.map { center in
            observations.filter { abs($0 - center) <= tolerance }
        }
        guard let cluster = clusters.max(by: { lhs, rhs in
            if lhs.count == rhs.count {
                return spread(of: lhs) > spread(of: rhs)
            }
            return lhs.count < rhs.count
        }),
        cluster.count >= minimumMatches,
        Double(cluster.count) / Double(observations.count) >= minimumFraction else {
            return nil
        }

        let sorted = cluster.sorted()
        let middle = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[middle - 1] + sorted[middle]) / 2
        }
        return sorted[middle]
    }

    private func spread(of values: [Double]) -> Double {
        guard let minimum = values.min(), let maximum = values.max() else { return .infinity }
        return maximum - minimum
    }
}

enum BeatDetectionError: Error {
    case notEnoughData
    case failedToCreateTempo
}

final class AubioTempoDetector {
    private var tempo: OpaquePointer?
    private var inputBuffer: UnsafeMutablePointer<fvec_t>?
    private var outputBuffer: UnsafeMutablePointer<fvec_t>?

    private let bufferSize: UInt32
    private let hopSize: UInt32
    private let sampleRate: UInt32

    init(sampleRate: UInt32, bufferSize: UInt32 = 2048, hopSize: UInt32 = 64, silenceThreshold: Float = -40) {
        self.sampleRate = sampleRate
        self.bufferSize = bufferSize
        self.hopSize = hopSize

        tempo = new_aubio_tempo("default", bufferSize, hopSize, sampleRate)
        if let tempo = tempo {
            aubio_tempo_set_silence(tempo, silenceThreshold)
        }

        inputBuffer = new_fvec(hopSize)
        outputBuffer = new_fvec(2)
    }

    deinit {
        if let tempo = tempo {
            del_aubio_tempo(tempo)
        }
        if let inputBuffer = inputBuffer {
            del_fvec(inputBuffer)
        }
        if let outputBuffer = outputBuffer {
            del_fvec(outputBuffer)
        }
    }

    func process(samples: [Float]) -> Bool {
        guard let tempo = tempo,
              let inputBuffer = inputBuffer,
              let outputBuffer = outputBuffer else {
            return false
        }

        let count = min(Int(hopSize), samples.count)
        for i in 0..<count {
            fvec_set_sample(inputBuffer, samples[i], UInt32(i))
        }
        for i in count..<Int(hopSize) {
            fvec_set_sample(inputBuffer, 0, UInt32(i))
        }

        aubio_tempo_do(tempo, inputBuffer, outputBuffer)

        let beatDetected = fvec_get_sample(outputBuffer, 0) != 0
        return beatDetected
    }

    func getBPM() -> Float {
        guard let tempo = tempo else { return 0 }
        return aubio_tempo_get_bpm(tempo)
    }

    func getConfidence() -> Float {
        guard let tempo = tempo else { return 0 }
        return aubio_tempo_get_confidence(tempo)
    }

    func getPeriod() -> Float {
        guard let tempo = tempo else { return 0 }
        return aubio_tempo_get_period(tempo)
    }

    var hopSizeValue: UInt32 { hopSize }
}

final class AubioOnsetDetector {
    private var onset: OpaquePointer?
    private var inputBuffer: UnsafeMutablePointer<fvec_t>?
    private var outputBuffer: UnsafeMutablePointer<fvec_t>?

    private let hopSize: UInt32

    init(sampleRate: UInt32,
         bufferSize: UInt32 = 2048,
         hopSize: UInt32 = 256,
         silenceThreshold: Float = -60, threshold: Float = 0.6) {
        self.hopSize = hopSize

        // Quiet attacks can define the grid even when they are below the tempo
        // tracker's cutoff. Overall signal gating still controls result delivery.
        onset = new_aubio_onset("default", bufferSize, hopSize, sampleRate)
        if let onset {
            aubio_onset_set_silence(onset, silenceThreshold)
            // Ignore weak texture transients that obscure the rhythmic grid.
            aubio_onset_set_threshold(onset, threshold)
        }
        inputBuffer = new_fvec(hopSize)
        outputBuffer = new_fvec(1)
    }

    deinit {
        if let onset { del_aubio_onset(onset) }
        if let inputBuffer { del_fvec(inputBuffer) }
        if let outputBuffer { del_fvec(outputBuffer) }
    }

    func process(samples: ArraySlice<Float>) -> Double? {
        guard let onset, let inputBuffer, let outputBuffer else { return nil }

        let count = min(Int(hopSize), samples.count)
        for (index, sample) in samples.prefix(count).enumerated() {
            fvec_set_sample(inputBuffer, sample, UInt32(index))
        }
        for index in count..<Int(hopSize) {
            fvec_set_sample(inputBuffer, 0, UInt32(index))
        }

        aubio_onset_do(onset, inputBuffer, outputBuffer)
        guard fvec_get_sample(outputBuffer, 0) != 0 else { return nil }
        return Double(aubio_onset_get_last_s(onset))
    }

    var hopSizeValue: UInt32 { hopSize }
}

protocol BPMDetectorDelegate: AnyObject {
    func bpmDetector(_ detector: BPMDetector, didDetectBPM bpm: Int, confidence: Double)
}

class BPMDetector {
    weak var delegate: BPMDetectorDelegate?

    private let minBPM: Double = 60
    private let maxBPM: Double = 200
    private let minAnalysisSeconds: Double = 3.0
    private let maxBufferedSeconds: Double = 12.0
    // An uncorroborated tempo keeps the session listening for a better one, but not forever.
    private let maxUncorroboratedListeningSeconds: Double = 20.0

    private var aubioDetector: AubioTempoDetector?
    private var onsetDetector: AubioOnsetDetector?
    private var sensitiveOnsetDetector: AubioOnsetDetector?
    private var sensitiveOnsetTimes: [Double] = []
    private var onsetTimes: [Double] = []
    private var latestGridEstimate: RhythmGridEstimate?
    private var onsetSampleBuffer: [Float] = []
    private var audioBuffer: [Float] = []
    private var startAt: Date?
    private var sessionStartedAt: Date?
    private let inputQueue = DispatchQueue(label: "temponome.detector.input", qos: .userInitiated)
    private var lastAnalysisAt: Date?
    private var tempoConsensus = TempoConsensus()
    private var beatDetectedSinceLastAnalysis = false
    private var currentSampleRate: Double = 48000

    // Silence/energy gating
    private let silenceRmsThreshold: Float = 0.005
    private var emaRMS: Float = 0
    private var everHadSignal = false
    private var signalPresent: Bool = false
    private var signalBecamePresentAt: Date?
    private let presentOnRmsThreshold: Float = 0.003
    private let presentOffRmsThreshold: Float = 0.0015
    private let minPresentDurationForReset: TimeInterval = 0.6
    private let minResetInterval: TimeInterval = 6.0
    private var lastResetAt: Date?

    // Every mutable analysis field, including aubio's C objects, belongs to inputQueue.
    private var generation = UUID()
    private var isAcceptingInput = true
    private var hasPendingResult = false
    private let now: () -> Date
    private var tempoSampleBuffer: [Float] = []

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    var bufferedSampleCount: Int { inputQueue.sync { audioBuffer.count } }

    static func analyze(samples: [Float],
                        sampleRate: Double,
                        minBPM: Double = 60,
                        maxBPM: Double = 200) throws -> BeatDetectionResult {
        let minSamples = Int(sampleRate * 1.5)
        guard samples.count >= minSamples else {
            throw BeatDetectionError.notEnoughData
        }

        let bufferSize: UInt32 = 2048
        let hopSize: UInt32 = 64

        let detector = AubioTempoDetector(
            sampleRate: UInt32(sampleRate),
            bufferSize: bufferSize,
            hopSize: hopSize,
            silenceThreshold: -40
        )
        let onsetDetector = AubioOnsetDetector(
            sampleRate: UInt32(sampleRate),
            silenceThreshold: -60
        )
        let sensitiveOnsetDetector = AubioOnsetDetector(sampleRate: UInt32(sampleRate), threshold: 0.1)
        var sensitiveOnsetTimes: [Double] = []
        var onsetTimes: [Double] = []

        var offset = 0
        while offset + Int(hopSize) <= samples.count {
            let chunk = Array(samples[offset..<(offset + Int(hopSize))])
            _ = detector.process(samples: chunk)
            offset += Int(hopSize)
        }

        if offset < samples.count {
            var lastChunk = Array(samples[offset...])
            while lastChunk.count < Int(hopSize) {
                lastChunk.append(0)
            }
            _ = detector.process(samples: lastChunk)
        }

        let onsetHopSize = Int(onsetDetector.hopSizeValue)
        for onsetOffset in stride(from: 0, to: samples.count, by: onsetHopSize) {
            let end = min(onsetOffset + onsetHopSize, samples.count)
            if let onsetTime = onsetDetector.process(samples: samples[onsetOffset..<end]) {
                onsetTimes.append(onsetTime)
            }
            if let time = sensitiveOnsetDetector.process(samples: samples[onsetOffset..<end]) {
                sensitiveOnsetTimes.append(time)
            }
        }

        let bpm = Double(detector.getBPM())
        let confidence = Double(detector.getConfidence())
        let rawGridEstimate = AdaptiveRhythmGrid.estimate(
            onsetTimes: onsetTimes,
            sensitiveOnsetTimes: sensitiveOnsetTimes,
            minBPM: minBPM,
            maxBPM: maxBPM
        )

        guard bpm > 0 || rawGridEstimate != nil else {
            return BeatDetectionResult(bpm: minBPM, confidence: 0)
        }

        let aubioBPM = bpm > 0
            ? normalizeTempo(bpm, minBPM: minBPM, maxBPM: maxBPM)
            : minBPM
        let gridEstimate = supportedGridEstimate(rawGridEstimate, trackerBPM: bpm > 0 ? aubioBPM : 0,
                                                 samples: samples, sampleRate: sampleRate)
        let normalizedBPM = gridEstimate?.bpm ?? aubioBPM
        let periodicity = rhythmicStrength(samples: samples, sampleRate: sampleRate, bpm: normalizedBPM, gridEstimate: gridEstimate)
        let normalizedConfidence = min(1.0, max(0.0, confidence)) * TempoPeriodicity.quality(strength: periodicity)

        return BeatDetectionResult(bpm: normalizedBPM, confidence: normalizedConfidence)
    }

    func processAudioBuffer(_ buffer: AVAudioPCMBuffer) {
        // Synchronous handoff provides backpressure to the non-realtime capture queue.
        inputQueue.sync {
            guard self.isAcceptingInput, let channelData = buffer.floatChannelData else { return }
            let frameCount = Int(buffer.frameLength)
            let sampleRate = buffer.format.sampleRate
            let mono = Array(UnsafeBufferPointer(start: channelData[0], count: frameCount))

            if self.startAt != nil && self.currentSampleRate != sampleRate {
                self.clearState()
            }
            if self.startAt == nil {
                self.startAt = self.now()
                self.sessionStartedAt = self.sessionStartedAt ?? self.startAt
                self.currentSampleRate = sampleRate
                // Initialize aubio detector with correct sample rate
                self.aubioDetector = AubioTempoDetector(
                    sampleRate: UInt32(sampleRate),
                    bufferSize: 2048,
                    hopSize: 64,
                    silenceThreshold: -40
                )
                self.onsetDetector = AubioOnsetDetector(
                    sampleRate: UInt32(sampleRate),
                    silenceThreshold: -60
                )
                self.sensitiveOnsetDetector = AubioOnsetDetector(sampleRate: UInt32(sampleRate), threshold: 0.1)
                Logger.detector.debug("first buffer received, initialized aubio tempo and onset detectors")
            }

            // Update EMA RMS to track signal presence
            if frameCount > 0 {
                var ms: Float = 0
                vDSP_measqv(mono, 1, &ms, vDSP_Length(frameCount))
                let rms = sqrt(ms)
                let alpha: Float = 0.08
                self.emaRMS = alpha * rms + (1 - alpha) * self.emaRMS

                // Hysteresis: determine present/absent with separate thresholds
                if self.signalPresent {
                    if self.emaRMS < self.presentOffRmsThreshold {
                        self.signalPresent = false
                        self.signalBecamePresentAt = nil
                    }
                } else {
                    if self.emaRMS >= self.presentOnRmsThreshold {
                        if self.signalBecamePresentAt == nil {
                            self.signalBecamePresentAt = self.now()
                        }
                        if let since = self.signalBecamePresentAt, self.now().timeIntervalSince(since) >= self.minPresentDurationForReset {
                            self.signalPresent = true
                            self.everHadSignal = true
                            let now = self.now()
                            if let last = self.lastResetAt, now.timeIntervalSince(last) < self.minResetInterval {
                                Logger.detector.debug("signal rising edge within cooldown; not resetting")
                            } else {
                                self.audioBuffer.removeAll(keepingCapacity: true)
                                self.startAt = self.now()
                                self.tempoConsensus = TempoConsensus()
                                self.beatDetectedSinceLastAnalysis = false
                                self.onsetTimes.removeAll(keepingCapacity: true)
                                self.sensitiveOnsetTimes.removeAll(keepingCapacity: true)
                                self.latestGridEstimate = nil
                                self.onsetSampleBuffer.removeAll(keepingCapacity: true)
                                self.tempoSampleBuffer.removeAll(keepingCapacity: true)
                                self.lastResetAt = now
                                // Recreate aubio detector on reset
                                self.aubioDetector = AubioTempoDetector(
                                    sampleRate: UInt32(sampleRate),
                                    bufferSize: 2048,
                                    hopSize: 64,
                                    silenceThreshold: -40
                                )
                                self.onsetDetector = AubioOnsetDetector(
                                    sampleRate: UInt32(sampleRate),
                                    silenceThreshold: -60
                                )
                                self.sensitiveOnsetDetector = AubioOnsetDetector(sampleRate: UInt32(sampleRate), threshold: 0.1)
                                Logger.detector.notice("signal detected – resetting buffer and aubio detector")
                            }
                        }
                    } else {
                        self.signalBecamePresentAt = nil
                    }
                }
            }

            // Append to buffer for analysis
            let maxCount = Int(sampleRate * self.maxBufferedSeconds)
            if mono.count >= maxCount {
                self.audioBuffer = Array(mono.suffix(maxCount))
            } else {
                let excess = self.audioBuffer.count + mono.count - maxCount
                if excess > 0 { self.audioBuffer.removeFirst(excess) }
                self.audioBuffer.append(contentsOf: mono)
            }

            // Feed audio to aubio detector in real-time
            if let detector = self.aubioDetector {
                let hopSize = Int(detector.hopSizeValue)
                self.tempoSampleBuffer.append(contentsOf: mono)
                var offset = 0
                while offset + hopSize <= self.tempoSampleBuffer.count {
                    let chunk = Array(self.tempoSampleBuffer[offset..<(offset + hopSize)])
                    if detector.process(samples: chunk) {
                        self.beatDetectedSinceLastAnalysis = true
                    }
                    offset += hopSize
                }
                self.tempoSampleBuffer.removeFirst(offset)
            }

            if let onsetDetector = self.onsetDetector {
                let hopSize = Int(onsetDetector.hopSizeValue)
                self.onsetSampleBuffer.append(contentsOf: mono)
                while self.onsetSampleBuffer.count >= hopSize {
                    if let onsetTime = onsetDetector.process(samples: self.onsetSampleBuffer[0..<hopSize]) {
                        self.onsetTimes.append(onsetTime)
                        let cutoff = onsetTime - self.maxBufferedSeconds
                        self.onsetTimes.removeAll { $0 < cutoff }
                    }
                    if let time = self.sensitiveOnsetDetector?.process(samples: self.onsetSampleBuffer[0..<hopSize]) {
                        self.sensitiveOnsetTimes.append(time)
                        self.sensitiveOnsetTimes.removeAll { $0 < time - self.maxBufferedSeconds }
                    }
                    self.onsetSampleBuffer.removeFirst(hopSize)
                }
            }

            // Try analysis when enough time passed
            if let startAt = self.startAt, self.now().timeIntervalSince(startAt) >= self.minAnalysisSeconds {
                let now = self.now()
                if let last = self.lastAnalysisAt, now.timeIntervalSince(last) < 0.4 { return }
                self.lastAnalysisAt = now
                self.analyzeIfPossible(sampleRate: sampleRate)
            }
        }
    }

    private func analyzeIfPossible(sampleRate: Double) {
        let minCount = Int(sampleRate * minAnalysisSeconds)
        guard audioBuffer.count >= minCount else { return }

        guard beatDetectedSinceLastAnalysis else {
            Logger.detector.debug("analyze: waiting for a new beat observation")
            return
        }
        beatDetectedSinceLastAnalysis = false

        // Compute local RMS over the last ~2s to gate emissions
        let gateSeconds: Double = 2.0
        let gateCount = min(audioBuffer.count, Int(sampleRate * gateSeconds))
        let gateSlice = audioBuffer.suffix(gateCount)
        var localMS: Float = 0
        if gateCount > 0 {
            gateSlice.withUnsafeBufferPointer { ptr in
                vDSP_measqv(ptr.baseAddress!, 1, &localMS, vDSP_Length(gateCount))
            }
        }
        let localRMS = sqrt(localMS)

        // Get BPM from aubio detector
        guard let detector = aubioDetector else { return }
        let onsetSnapshot = onsetTimes

        let bpm = Double(detector.getBPM())
        let confidence = Double(detector.getConfidence())

        Logger.detector.info("analyze: aubio bpm=\(bpm, format: .fixed(precision: 2)) conf=\(confidence, format: .fixed(precision: 2))")

        let rawGridEstimate = AdaptiveRhythmGrid.estimate(
            onsetTimes: onsetSnapshot,
            sensitiveOnsetTimes: sensitiveOnsetTimes,
            minBPM: self.minBPM,
            maxBPM: self.maxBPM
        )

        latestGridEstimate = nil
        guard bpm > 0 || rawGridEstimate != nil else {
            Logger.detector.debug("analyze: no tempo detected yet")
            return
        }

        let aubioBPM = bpm > 0
            ? Self.normalizeTempo(bpm, minBPM: self.minBPM, maxBPM: self.maxBPM)
            : self.minBPM
        let gridEstimate = Self.supportedGridEstimate(rawGridEstimate, trackerBPM: bpm > 0 ? aubioBPM : 0,
                                                      samples: audioBuffer, sampleRate: sampleRate)
        latestGridEstimate = gridEstimate
        let normalizedBPM = gridEstimate?.bpm ?? aubioBPM
        if rawGridEstimate != nil && gridEstimate == nil {
            Logger.detector.info("analyze: rejecting onset grid contradicted by stronger beat-period evidence")
        }
        if let gridEstimate {
            Logger.detector.info("analyze: onset grid bpm=\(gridEstimate.bpm, format: .fixed(precision: 2)) score=\(gridEstimate.score, format: .fixed(precision: 2)) margin=\(gridEstimate.margin, format: .fixed(precision: 2))")
        }

        guard localRMS >= self.silenceRmsThreshold else {
            Logger.detector.debug("analyze: ignoring tempo while signal is below the RMS threshold")
            return
        }

        self.tempoConsensus.add(normalizedBPM)
        if let stableBPM = self.tempoConsensus.stableEstimate() {
            let periodicity = self.rhythmicStrength(for: stableBPM)
            guard periodicity >= TempoPeriodicity.corroborationThreshold else {
                Logger.detector.info("analyze: stable bpm=\(stableBPM, format: .fixed(precision: 2)) lacks rhythmic support (rhythmicSupport=\(periodicity, format: .fixed(precision: 2))); continuing to listen")
                return
            }
            Logger.detector.info("analyze: stable bpm=\(stableBPM, format: .fixed(precision: 2)) rhythmicSupport=\(periodicity, format: .fixed(precision: 2)) from \(self.tempoConsensus.observations.count) observations")
            self.finish(with: stableBPM)
        } else {
            Logger.detector.debug("analyze: candidate bpm=\(normalizedBPM, format: .fixed(precision: 2)); waiting for consensus (\(self.tempoConsensus.observations.count) observations)")
        }
    }

    private static func supportedGridEstimate(_ estimate: RhythmGridEstimate?, trackerBPM: Double,
                                               samples: [Float], sampleRate: Double) -> RhythmGridEstimate? {
        guard let estimate, trackerBPM > 0,
              abs(estimate.bpm - trackerBPM) > 1.5 else { return estimate }
        let trackerSupport = TempoPeriodicity.strength(samples: samples, sampleRate: sampleRate, bpm: trackerBPM)
        let gridSupport = TempoPeriodicity.strength(samples: samples, sampleRate: sampleRate, bpm: estimate.bpm)
        // Swung/triplet subdivisions can fit a straight grid at 3/2 the beat
        // tempo. That grid must not override stronger independent beat evidence
        // and then use its own fit to claim high confidence in the wrong tempo.
        if gridSupport < TempoPeriodicity.corroborationThreshold,
           trackerSupport >= 0.08, trackerSupport - gridSupport >= 0.05 {
            return nil
        }
        return estimate
    }

    private static func rhythmicStrength(samples: [Float], sampleRate: Double, bpm: Double,
                                         gridEstimate: RhythmGridEstimate?) -> Double {
        let periodicity = TempoPeriodicity.strength(samples: samples, sampleRate: sampleRate, bpm: bpm)
        guard let gridEstimate, abs(gridEstimate.bpm - bpm) <= 1.5 else { return periodicity }
        // Repeating onset timing can corroborate dense/compressed music even
        // when individual beat amplitudes differ. Discount partial grid fits.
        return max(periodicity, gridEstimate.score * gridEstimate.score)
    }

    private static func normalizeTempo(_ bpm: Double, minBPM: Double, maxBPM: Double) -> Double {
        if bpm.isNaN || bpm.isInfinite { return minBPM }
        var t = bpm
        while t < minBPM { t *= 2 }
        while t > maxBPM { t /= 2 }
        // Preserve in-range tempos: proximity to the range midpoint is not
        // rhythmic evidence for halving a fast track (174 used to become 87).
        let nearest = t.rounded()
        if abs(t - nearest) < 0.2 {
            return nearest
        }
        let biasedRounded = (t - 0.5).rounded()
        if abs(t - biasedRounded) < 0.7 {
            return biasedRounded
        }
        return t
    }

    func reset() {
        inputQueue.sync {
            generation = UUID()
            isAcceptingInput = false
            hasPendingResult = false
            clearState()
        }
    }

    // Called on inputQueue.
    private func rhythmicStrength(for bpm: Double) -> Double {
        Self.rhythmicStrength(samples: audioBuffer, sampleRate: currentSampleRate,
                              bpm: bpm, gridEstimate: latestGridEstimate)
    }

    private func hasExhaustedListeningBudget() -> Bool {
        guard let sessionStartedAt else { return false }
        return now().timeIntervalSince(sessionStartedAt) >= maxUncorroboratedListeningSeconds
    }

    private func clearState() {
        audioBuffer.removeAll()
        startAt = nil
        sessionStartedAt = nil
        lastAnalysisAt = nil
        tempoConsensus = TempoConsensus()
        beatDetectedSinceLastAnalysis = false
        aubioDetector = nil
        onsetDetector = nil
        sensitiveOnsetDetector = nil
        sensitiveOnsetTimes.removeAll()
        onsetTimes.removeAll()
        latestGridEstimate = nil
        onsetSampleBuffer.removeAll()
        tempoSampleBuffer.removeAll()
        emaRMS = 0
        everHadSignal = false
        signalPresent = false
        signalBecamePresentAt = nil
        lastResetAt = nil
    }

    // Called on inputQueue; delivery is on main, after releasing the analysis queue.
    private func finish(with bpm: Double, bestEffort: Bool = false) {
        let completedGeneration = generation
        // Timeout results have fewer agreeing observations, so never show high confidence.
        let repeatability = min(tempoConsensus.confidence(for: bpm), bestEffort ? 0.74 : 1)
        let periodicity = rhythmicStrength(for: bpm)
        let confidence = repeatability * TempoPeriodicity.quality(strength: periodicity)
        Logger.detector.info("finish: bpm=\(bpm, format: .fixed(precision: 2)) confidence=\(confidence, format: .fixed(precision: 2)) repeatability=\(repeatability, format: .fixed(precision: 2)) rhythmicSupport=\(periodicity, format: .fixed(precision: 2)) bestEffort=\(bestEffort)")
        isAcceptingInput = false
        clearState()
        hasPendingResult = true
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.inputQueue.sync(execute: {
                      guard self.generation == completedGeneration else { return false }
                      self.hasPendingResult = false
                      return true
                  }) else { return }
            self.delegate?.bpmDetector(self, didDetectBPM: Int(bpm.rounded()), confidence: confidence)
        }
    }

    func finalizeBestEffort() -> Bool {
        inputQueue.sync {
            // A timeout must not cancel a stable result already waiting on main.
            if hasPendingResult { return true }
            guard isAcceptingInput,
                  let bpm = tempoConsensus.bestEffortEstimate(),
                  emaRMS >= silenceRmsThreshold || everHadSignal else { return false }
            if rhythmicStrength(for: bpm) < TempoPeriodicity.corroborationThreshold && !hasExhaustedListeningBudget() {
                Logger.detector.info("timeout: candidate bpm=\(bpm, format: .fixed(precision: 2)) lacks rhythmic support; keep listening")
                return false
            }
            finish(with: bpm, bestEffort: true)
            return true
        }
    }

    func shouldContinueListeningOnTimeout() -> Bool {
        inputQueue.sync {
            guard isAcceptingInput else { return false }
            guard everHadSignal, let bpm = tempoConsensus.bestEffortEstimate() else { return true }
            return rhythmicStrength(for: bpm) < TempoPeriodicity.corroborationThreshold && !hasExhaustedListeningBudget()
        }
    }
}
