import XCTest
import AVFoundation
@testable import Temponome

/// All audio is generated here from mathematical impulses, with no recordings or melodies.
final class SyntheticAudioTests: XCTestCase {
    func test_generated_audio_windows_at_multiple_tempos() throws {
        for bpm in [90.0, 120, 123, 129, 140, 150] {
            for sampleRate in [44_100.0, 48_000] {
                let samples = Synth.clickTrack(bpm: bpm, seconds: 24, sampleRate: sampleRate, noise: 0.01)
                for offset in [0, 8, 16] {
                    let start = Int(Double(offset) * sampleRate)
                    let end = start + Int(8 * sampleRate)
                    let result = try BPMDetector.analyze(samples: Array(samples[start..<end]), sampleRate: sampleRate)
                    XCTAssertEqual(result.bpm, bpm, accuracy: 2,
                                   "\(bpm) BPM at \(sampleRate) Hz, offset \(offset)s")
                }
            }
        }
    }

    func test_generated_stereo_audio_file_round_trip() throws {
        let sampleRate = 48_000.0
        let samples = Synth.clickTrack(bpm: 120, seconds: 8, sampleRate: sampleRate)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("generated.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
        buffer.frameLength = buffer.frameCapacity
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for index in samples.indices {
            channels[0][index] = samples[index]
            channels[1][index] = samples[index] * 0.5
        }
        // Close the writer before reopening the file so its header is finalized.
        do {
            let writer = try AVAudioFile(forWriting: url, settings: format.settings)
            try writer.write(from: buffer)
        }
        let reader = try AVAudioFile(forReading: url)
        XCTAssertEqual(reader.length, AVAudioFramePosition(samples.count))
        let decoded = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: reader.processingFormat,
                                                    frameCapacity: AVAudioFrameCount(reader.length)))
        try reader.read(into: decoded)
        let decodedChannels = try XCTUnwrap(decoded.floatChannelData)
        let mono = (0..<Int(decoded.frameLength)).map { (decodedChannels[0][$0] + decodedChannels[1][$0]) / 2 }
        for index in samples.indices {
            XCTAssertEqual(mono[index], samples[index] * 0.75, accuracy: 0.00001)
        }
        let result = try BPMDetector.analyze(samples: mono, sampleRate: reader.processingFormat.sampleRate)
        XCTAssertEqual(result.bpm, 120, accuracy: 2)
    }
}
