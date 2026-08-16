import CoreAudio
import Foundation

/// Routes one app's audio to a chosen output device, with gain.
///
/// The pipeline is: a muted process tap captures the app's output (and silences it on
/// whatever device it would normally have used), a *private* aggregate device pairs that
/// tap with the destination device, and an IOProc copies tap input to device output
/// applying gain. Drift compensation on the tap keeps the two clocks aligned.
final class RoutedTap {
    let appID: String
    let outputDeviceUID: String
    var processObjectIDs: [AudioObjectID] { tap.processObjectIDs }

    private let tap: ProcessTap
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var isRunning = false

    /// Control block shared with the realtime IO thread. `gain` is written by the UI
    /// thread; the metering fields are written by the IO thread and read by the UI. Every
    /// field is naturally aligned and independently meaningful, so no lock is needed —
    /// a stale read simply means one callback's worth of lag.
    struct SharedState {
        var gain: Float = 1.0
        var peak: Float = 0
        var callbacks: UInt64 = 0
        var frames: UInt64 = 0
        /// Samples that had to be clipped because gain pushed them out of range.
        var clipped: UInt64 = 0
    }

    private let state: UnsafeMutablePointer<SharedState>

    convenience init(appID: String,
                     displayName: String,
                     processObjectIDs: [AudioObjectID],
                     outputDeviceUID: String,
                     gain: Float) throws {
        try self.init(appID: appID,
                      displayName: displayName,
                      source: .processes(processObjectIDs),
                      muteBehavior: .muted,
                      outputDeviceUID: outputDeviceUID,
                      gain: gain)
    }

    /// Queue the IOProc block runs on. `nil` asks Core Audio for its own realtime thread.
    private let ioQueue: DispatchQueue?

    init(appID: String,
         displayName: String,
         source: ProcessTap.Source,
         muteBehavior: CATapMuteBehavior,
         outputDeviceUID: String,
         gain: Float,
         ioQueue: DispatchQueue? = nil) throws {
        self.appID = appID
        self.outputDeviceUID = outputDeviceUID
        self.ioQueue = ioQueue

        // Order matters. The tap is created before `state` is allocated: if tap creation
        // throws, the object was never fully initialised, so Swift does not run `deinit`
        // and there is nothing allocated to leak.
        self.tap = try ProcessTap(source: source,
                                  muteBehavior: muteBehavior,
                                  displayName: displayName)

        self.state = UnsafeMutablePointer<SharedState>.allocate(capacity: 1)
        self.state.initialize(to: SharedState(gain: gain))

        // Past this point every stored property is set, so a throw *does* run `deinit`,
        // which performs the whole teardown. Cleaning up here as well would free `state`
        // twice — that crashed the app with a malloc abort.
        try createAggregateDevice(displayName: displayName)
        try startIO()
    }

    // MARK: - Setup

    private func createAggregateDevice(displayName: String) throws {
        // Auto-start is deliberately off: we start the device ourselves once the IOProc
        // is installed, so coreaudiod never has to renegotiate stream usage mid-IO.
        // Cleanup on failure is `deinit`'s job — see the note in `init`.
        aggregateID = try AggregateDevice.create(tapUUID: tap.uuid,
                                                 outputDeviceUID: outputDeviceUID,
                                                 displayName: displayName,
                                                 autoStartTap: false)
    }

    private func startIO() throws {
        let state = self.state

        var procID: AudioDeviceIOProcID?
        let createStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, ioQueue) {
            _, inputData, _, outputData, _ in
            RoutedTap.render(input: inputData, output: outputData, state: state)
        }
        guard createStatus == noErr, let procID else {
            throw CoreAudioError(status: createStatus, operation: "AudioDeviceCreateIOProcIDWithBlock")
        }
        ioProcID = procID

        let startStatus = AudioDeviceStart(aggregateID, procID)
        guard startStatus == noErr else {
            throw CoreAudioError(status: startStatus, operation: "AudioDeviceStart")
        }
        isRunning = true
    }

    // MARK: - Control

    func setGain(_ gain: Float) {
        state.pointee.gain = gain
    }

    /// Snapshot of what the realtime thread has actually done, for level metering and
    /// for diagnosing a route that produces no sound.
    struct Metrics {
        var peak: Float
        var callbacks: UInt64
        var frames: UInt64
        var clipped: UInt64
    }

    /// Reads and resets the peak so successive calls describe successive intervals.
    func consumeMetrics() -> Metrics {
        let snapshot = Metrics(peak: state.pointee.peak,
                               callbacks: state.pointee.callbacks,
                               frames: state.pointee.frames,
                               clipped: state.pointee.clipped)
        state.pointee.peak = 0
        return snapshot
    }

    func invalidate() {
        teardownCoreAudioObjects()
    }

    private func teardownCoreAudioObjects() {
        if let ioProcID {
            if isRunning {
                AudioDeviceStop(aggregateID, ioProcID)
                isRunning = false
            }
            AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            self.ioProcID = nil
        }
        AggregateDevice.destroy(aggregateID)
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tap.invalidate()
    }

    deinit {
        teardownCoreAudioObjects()
        state.deallocate()
    }

    // MARK: - Render

    private static let maxChannels = 64

    private struct ChannelRef {
        var base: UnsafeMutablePointer<Float>
        var stride: Int
    }

    /// Realtime callback. No allocation, no locks, no Objective-C.
    private static func render(input: UnsafePointer<AudioBufferList>,
                               output: UnsafeMutablePointer<AudioBufferList>,
                               state: UnsafeMutablePointer<SharedState>) {
        let gain = state.pointee.gain
        state.pointee.callbacks &+= 1

        let inputList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let outputList = UnsafeMutableAudioBufferListPointer(output)

        withUnsafeTemporaryAllocation(of: ChannelRef.self, capacity: maxChannels) { inputRefs in
            withUnsafeTemporaryAllocation(of: ChannelRef.self, capacity: maxChannels) { outputRefs in
                let (inputCount, inputFrames) = flatten(inputList, into: inputRefs)
                let (outputCount, outputFrames) = flatten(outputList, into: outputRefs)
                guard outputCount > 0, outputFrames > 0 else { return }

                // Start from silence so any channel we do not fill stays clean.
                for channel in 0..<outputCount {
                    let ref = outputRefs[channel]
                    for frame in 0..<outputFrames {
                        ref.base[frame * ref.stride] = 0
                    }
                }

                guard inputCount > 0 else { return }
                let frames = min(inputFrames, outputFrames)
                guard frames > 0 else { return }

                var peak = state.pointee.peak
                var clipped: UInt64 = 0

                for channel in 0..<outputCount {
                    // A mono tap feeds every output channel; otherwise map 1:1 and leave
                    // surplus output channels silent.
                    let sourceIndex = inputCount == 1 ? 0 : (channel < inputCount ? channel : -1)
                    guard sourceIndex >= 0 else { continue }

                    let source = inputRefs[sourceIndex]
                    let destination = outputRefs[channel]
                    for frame in 0..<frames {
                        let amplified = source.base[frame * source.stride] * gain
                        // Gain above 100% can push samples outside the valid -1...1 range.
                        // Clamping here makes that hard-clip audibly but predictably;
                        // handing out-of-range floats to a driver is undefined, and some
                        // wrap rather than clamp, which sounds far worse than distortion.
                        let sample = min(max(amplified, -1.0), 1.0)
                        if sample != amplified { clipped &+= 1 }
                        destination.base[frame * destination.stride] = sample
                        peak = max(peak, abs(sample))
                    }
                }

                state.pointee.peak = peak
                state.pointee.frames &+= UInt64(frames)
                state.pointee.clipped &+= clipped
            }
        }
    }

    /// Flattens an AudioBufferList into per-channel (base, stride) pairs, which handles
    /// interleaved and non-interleaved layouts uniformly.
    private static func flatten(_ list: UnsafeMutableAudioBufferListPointer,
                                into refs: UnsafeMutableBufferPointer<ChannelRef>) -> (count: Int, frames: Int) {
        var count = 0
        var frames = Int.max

        for buffer in list {
            guard let data = buffer.mData else { continue }
            let channels = Int(buffer.mNumberChannels)
            guard channels > 0 else { continue }

            let base = data.assumingMemoryBound(to: Float.self)
            frames = min(frames, Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels))

            for channel in 0..<channels where count < refs.count {
                refs[count] = ChannelRef(base: base.advanced(by: channel), stride: channels)
                count += 1
            }
        }

        return (count, frames == Int.max ? 0 : frames)
    }

}
