import Foundation
import CoreAudio
import AudioToolbox
import OSLog

protocol AudioRecording: AnyObject {
    func beginIO() throws
    func endIO()
}

/// Lifecycle runs on callbackQueue. The IO proc reads only immutable configuration.
final class AudioRecorder: AudioRecording {
    typealias InputHandler = (UnsafePointer<Float>, UInt32, Double) -> Void

    fileprivate let deviceID: AudioObjectID
    fileprivate let sampleRate: Double
    fileprivate let callbackQueue: DispatchQueue
    fileprivate let onInput: InputHandler
    private let onFailure: (Error) -> Void
    // Bound queued buffers if analysis temporarily falls behind the audio device.
    fileprivate let pendingBuffers = DispatchSemaphore(value: 32)
    private var ioProcID: AudioDeviceIOProcID?
    private var aliveListener: AudioObjectPropertyListenerBlock?

    init(deviceID: AudioObjectID, sampleRate: Double, callbackQueue: DispatchQueue,
         onInput: @escaping InputHandler, onFailure: @escaping (Error) -> Void) {
        self.deviceID = deviceID
        self.sampleRate = sampleRate
        self.callbackQueue = callbackQueue
        self.onInput = onInput
        self.onFailure = onFailure
    }

    func beginIO() throws {
        dispatchPrecondition(condition: .onQueue(callbackQueue))
        guard ioProcID == nil, deviceID != 0 else { throw AudioCaptureError.internalState }
        var created: AudioDeviceIOProcID?
        try AudioCaptureError.check(AudioDeviceCreateIOProcID(deviceID, ioproc, Unmanaged.passUnretained(self).toOpaque(), &created), operation: "Create audio IO proc")
        guard let created else { throw AudioCaptureError.internalState }
        ioProcID = created
        do {
            let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self, self.ioProcID != nil else { return }
                var address = capturePropertyAddress(kAudioDevicePropertyDeviceIsAlive)
                var alive: UInt32 = 0
                var size = UInt32(MemoryLayout<UInt32>.size)
                let status = AudioObjectGetPropertyData(self.deviceID, &address, 0, nil, &size, &alive)
                if status != noErr || alive == 0 {
                    self.onFailure(AudioCaptureError.operationFailed("Audio device disconnected", status == noErr ? kAudioHardwareBadDeviceError : status))
                }
            }
            var address = capturePropertyAddress(kAudioDevicePropertyDeviceIsAlive)
            try AudioCaptureError.check(AudioObjectAddPropertyListenerBlock(deviceID, &address, callbackQueue, listener), operation: "Observe audio device")
            aliveListener = listener
            try AudioCaptureError.check(AudioDeviceStart(deviceID, created), operation: "Start audio device")
        } catch {
            endIO()
            throw error
        }
    }

    func endIO() {
        dispatchPrecondition(condition: .onQueue(callbackQueue))
        if let listener = aliveListener {
            var address = capturePropertyAddress(kAudioDevicePropertyDeviceIsAlive)
            let status = AudioObjectRemovePropertyListenerBlock(deviceID, &address, callbackQueue, listener)
            if status != noErr { Logger.recorder.error("Remove device listener failed: \(status)") }
            aliveListener = nil
        }
        if let io = ioProcID {
            let stopStatus = AudioDeviceStop(deviceID, io)
            let destroyStatus = AudioDeviceDestroyIOProcID(deviceID, io)
            if stopStatus != noErr { Logger.recorder.error("Stop audio IO failed: \(stopStatus)") }
            if destroyStatus != noErr { Logger.recorder.error("Destroy audio IO proc failed: \(destroyStatus)") }
            ioProcID = nil
        }
    }
}

private func ioproc(_ inDevice: AudioObjectID,
                    _ inNow: UnsafePointer<AudioTimeStamp>,
                    _ inInputData: UnsafePointer<AudioBufferList>,
                    _ inInputTime: UnsafePointer<AudioTimeStamp>,
                    _ outOutputData: UnsafeMutablePointer<AudioBufferList>,
                    _ inOutputTime: UnsafePointer<AudioTimeStamp>,
                    _ inClientData: UnsafeMutableRawPointer?) -> OSStatus {
    guard let opaque = inClientData else { return noErr }
    let recorder = Unmanaged<AudioRecorder>.fromOpaque(opaque).takeUnretainedValue()
    // The mono Float32 tap format is validated before IO starts.
    guard inInputData.pointee.mNumberBuffers == 1 else { return noErr }
    let buffer = inInputData.pointee.mBuffers
    guard buffer.mNumberChannels == 1,
          let source = buffer.mData?.assumingMemoryBound(to: Float.self) else { return noErr }
    let frames = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
    guard frames > 0, recorder.pendingBuffers.wait(timeout: .now()) == .success else { return noErr }
    let mono = Array(UnsafeBufferPointer(start: source, count: frames))
    let callback = recorder.onInput
    let sampleRate = recorder.sampleRate
    let pending = recorder.pendingBuffers
    recorder.callbackQueue.async {
        defer { pending.signal() }
        mono.withUnsafeBufferPointer { samples in
            callback(samples.baseAddress!, UInt32(frames), sampleRate)
        }
    }
    return noErr
}
