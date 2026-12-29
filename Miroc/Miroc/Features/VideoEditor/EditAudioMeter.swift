import AVFoundation
import MediaToolbox
import Synchronization

/// Shared by the audio render callback and UI; stores measured post-gain sample peaks.
nonisolated final class EditAudioMeter: @unchecked Sendable {
    private let state = Mutex((peak: 0.0, updated: Date.distantPast))
    func record(_ peak: Double) {
        state.withLock { value in
            let now = Date()
            value.peak = now.timeIntervalSince(value.updated) < 0.035 ? max(value.peak, peak) : peak
            value.updated = now
        }
    }
    var peak: Double {
        state.withLock { Date().timeIntervalSince($0.updated) < 0.25 ? $0.peak : 0 }
    }
}

nonisolated private final class EditAudioTapState {
    let gain: Float
    let meter: EditAudioMeter
    var float32 = false
    var float64 = false
    init(gain: Float, meter: EditAudioMeter) { self.gain = gain; self.meter = meter }
}

nonisolated enum EditAudioTap {
    static func make(gain: Float, meter: EditAudioMeter) throws -> MTAudioProcessingTap {
        let state = Unmanaged.passRetained(EditAudioTapState(gain: gain, meter: meter)).toOpaque()
        var callbacks = MTAudioProcessingTapCallbacks(version: kMTAudioProcessingTapCallbacksVersion_0, clientInfo: state, init: { _, info, storage in
            storage.pointee = info
        }, finalize: { tap in
            Unmanaged<EditAudioTapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
        }, prepare: { tap, _, format in
            let state = Unmanaged<EditAudioTapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
            let asbd = format.pointee
            state.float32 = asbd.mFormatID == kAudioFormatLinearPCM && asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0 && asbd.mBitsPerChannel == 32
            state.float64 = asbd.mFormatID == kAudioFormatLinearPCM && asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0 && asbd.mBitsPerChannel == 64
        }, unprepare: nil, process: { tap, frames, _, buffers, count, flags in
            let status = MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flags, nil, count)
            guard status == noErr else { count.pointee = 0; return }
            let state = Unmanaged<EditAudioTapState>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
            var peak = 0.0
            for buffer in UnsafeMutableAudioBufferListPointer(buffers) {
                guard let data = buffer.mData else { continue }
                if state.float32 {
                    let samples = data.assumingMemoryBound(to: Float.self)
                    for index in 0..<(Int(buffer.mDataByteSize) / 4) {
                        let amplified = samples[index] * state.gain
                        peak = max(peak, Double(abs(amplified)))
                        samples[index] = min(1, max(-1, amplified))
                    }
                } else if state.float64 {
                    let samples = data.assumingMemoryBound(to: Double.self)
                    for index in 0..<(Int(buffer.mDataByteSize) / 8) {
                        let amplified = samples[index] * Double(state.gain)
                        peak = max(peak, abs(amplified))
                        samples[index] = min(1, max(-1, amplified))
                    }
                }
            }
            state.meter.record(peak)
        })
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        guard status == noErr, let tap else {
            Unmanaged<EditAudioTapState>.fromOpaque(state).release()
            throw VideoEditError.message(String(localized: "Unable to prepare the audio gain processor."))
        }
        return tap
    }
}
