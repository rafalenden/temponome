import XCTest
import CoreAudio
@testable import Temponome

final class AudioCaptureTests: XCTestCase {
    func test_downmix_interleaved_stereo_to_mono() {
        // Stereo interleaved [L0, R0, L1, R1, L2, R2]
        let interleaved: [Float] = [1.0, -1.0, 0.5, 0.5, -0.5, -0.5]
        interleaved.withUnsafeBufferPointer { ptr in
            let mono = AudioCapture.downmixInterleavedToMono(src: ptr.baseAddress!, channels: 2, frames: 3)
            // Expected averages: [(1 + -1)/2 = 0, (0.5 + 0.5)/2 = 0.5, (-0.5 + -0.5)/2 = -0.5]
            XCTAssertEqual(mono.count, 3)
            XCTAssertEqual(mono[0], 0.0, accuracy: 1e-6)
            XCTAssertEqual(mono[1], 0.5, accuracy: 1e-6)
            XCTAssertEqual(mono[2], -0.5, accuracy: 1e-6)
        }
    }

    func test_downmix_interleaved_mono_passthrough() {
        let monoIn: [Float] = [0.25, -0.25, 0.75, -0.75]
        monoIn.withUnsafeBufferPointer { ptr in
            let mono = AudioCapture.downmixInterleavedToMono(src: ptr.baseAddress!, channels: 1, frames: monoIn.count)
            XCTAssertEqual(mono, monoIn)
        }
    }

    func test_downmix_averages_all_channels_across_streams() {
        // A stereo stream, a disabled stream without data, then a mono stream.
        var stereo: [Float] = [0.3, 0.6, -0.3, 0]
        var single: [Float] = [0.9, -0.6]
        let streams = AudioBufferList.allocate(maximumBuffers: 3)
        defer { free(streams.unsafeMutablePointer) }
        stereo.withUnsafeMutableBytes { stereoBytes in
            single.withUnsafeMutableBytes { singleBytes in
                streams[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(stereoBytes.count), mData: stereoBytes.baseAddress)
                streams[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(singleBytes.count), mData: nil)
                streams[2] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(singleBytes.count), mData: singleBytes.baseAddress)
                let mono = AudioCapture.downmixToMono(streams)
                XCTAssertEqual(mono.count, 2)
                XCTAssertEqual(mono[0], 0.6, accuracy: 1e-6)
                XCTAssertEqual(mono[1], -0.3, accuracy: 1e-6)
            }
        }
    }
}

