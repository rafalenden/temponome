import XCTest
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
}

