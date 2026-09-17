import Foundation

enum Synth {
    /// Generate a mono click track with short impulses at a given BPM.
    static func clickTrack(bpm: Double,
                           seconds: Double,
                           sampleRate: Double = 44100,
                           noise: Double = 0.0,
                           clickAmplitude: Float = 0.9) -> [Float] {
        let totalSamples = Int(seconds * sampleRate)
        var out = [Float](repeating: 0, count: totalSamples)
        let samplesPerBeat = Int(round(sampleRate * 60.0 / bpm))

        // Simple exponential decay click of 5 ms duration
        let clickLen = max(1, Int(sampleRate * 0.005))
        var click = [Float](repeating: 0, count: clickLen)
        let tau: Float = 0.001
        for i in 0..<clickLen {
            let t = Float(i) / Float(sampleRate)
            click[i] = clickAmplitude * exp(-t / tau)
        }

        var pos = 0
        while pos < totalSamples {
            for i in 0..<clickLen {
                let idx = pos + i
                if idx < totalSamples { out[idx] += click[i] }
            }
            pos += samplesPerBeat
        }

        if noise > 0 {
            var rng = SeededGenerator(seed: 42)
            for i in 0..<out.count {
                let n = (Double.random(in: -1...1, using: &rng)) * noise
                out[i] = (out[i] + Float(n)).clamped(to: -1...1)
            }
        }

        return out
    }

    /// A mathematical percussion pulse with an audible decay on each eighth note.
    static func eighthNotePercussion(bpm: Double, seconds: Double, sampleRate: Double) -> [Float] {
        var samples = [Float](repeating: 0, count: Int(seconds * sampleRate))
        let interval = 30 / bpm
        for beat in 0..<Int(seconds / interval) {
            let start = Int((0.05 + Double(beat) * interval) * sampleRate)
            for offset in 0..<Int(sampleRate * 0.04) where start + offset < samples.count {
                let time = Double(offset) / sampleRate
                let amplitude = 0.8 * exp(-time / 0.008)
                samples[start + offset] += Float(amplitude * sin(2 * .pi * 2000 * time))
            }
        }
        return samples
    }

    /// Straight bass beats under swung high-frequency percussion.
    static func swungPercussion(bpm: Double, seconds: Double, sampleRate: Double) -> [Float] {
        var samples = [Float](repeating: 0, count: Int(seconds * sampleRate))
        let beatDuration = 60 / bpm
        func addHit(at time: Double, frequency: Double, amplitude: Double, decay: Double) {
            let start = Int(time * sampleRate)
            for offset in 0..<Int(sampleRate * decay * 6) where start + offset < samples.count {
                let t = Double(offset) / sampleRate
                samples[start + offset] += Float(amplitude * exp(-t / decay) * sin(2 * .pi * frequency * t))
            }
        }
        for beat in 0..<Int(seconds / beatDuration) {
            let time = 0.05 + Double(beat) * beatDuration
            addHit(at: time, frequency: 70, amplitude: 0.8, decay: 0.04)
            addHit(at: time, frequency: 2000, amplitude: 0.35, decay: 0.008)
            addHit(at: time + beatDuration * 2 / 3, frequency: 2000, amplitude: 0.35, decay: 0.008)
        }
        return samples
    }

    /// Generate clicks at random, non-repeating intervals: audible signal without a tempo.
    static func irregularClicks(seconds: Double,
                                sampleRate: Double = 44100,
                                seed: UInt64 = 7,
                                clickAmplitude: Float = 0.9) -> [Float] {
        let totalSamples = Int(seconds * sampleRate)
        var out = [Float](repeating: 0, count: totalSamples)
        let clickLen = max(1, Int(sampleRate * 0.005))
        let tau: Float = 0.001
        var rng = SeededGenerator(seed: seed)

        var pos = 0
        while pos < totalSamples {
            for i in 0..<clickLen {
                let idx = pos + i
                if idx < totalSamples {
                    out[idx] += clickAmplitude * exp(-(Float(i) / Float(sampleRate)) / tau)
                }
            }
            pos += Int(Double.random(in: 0.15...0.9, using: &rng) * sampleRate)
        }
        return out
    }
}

private struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { self.state = seed }
    mutating func next() -> UInt64 {
        // xorshift64*
        var x = state
        x &+= 0x9E3779B97F4A7C15
        x = (x ^ (x >> 30)) &* 0xBF58476D1CE4E5B9
        x = (x ^ (x >> 27)) &* 0x94D049BB133111EB
        state = x ^ (x >> 31)
        return state
    }
}

private extension Comparable {
    func clamped(to limits: ClosedRange<Self>) -> Self { min(max(self, limits.lowerBound), limits.upperBound) }
}

