import CoreAudio
import Foundation

/// A Core Audio process tap: a private stereo mixdown of one or more processes' output.
///
/// Creating a tap with `.muted` silences the tapped processes on their normal output
/// device. That alone implements per-app mute; pair it with `RoutedTap` to replay the
/// captured audio somewhere else.
final class ProcessTap {
    let uuid = UUID()
    private(set) var tapID = AudioObjectID(kAudioObjectUnknown)
    private(set) var format: AudioStreamBasicDescription?

    enum Source: Equatable {
        /// A stereo mixdown of exactly these process objects.
        case processes([AudioObjectID])
        /// Everything the system is playing, minus these process objects.
        case globalExcluding([AudioObjectID])

        var processObjectIDs: [AudioObjectID] {
            switch self {
            case let .processes(ids), let .globalExcluding(ids): return ids
            }
        }
    }

    let source: Source

    /// Process objects this tap was created for, so callers can detect when an app's
    /// process set changes (Chrome spawning a new helper) and rebuild.
    var processObjectIDs: [AudioObjectID] { source.processObjectIDs }

    convenience init(processObjectIDs: [AudioObjectID], muteBehavior: CATapMuteBehavior, displayName: String) throws {
        try self.init(source: .processes(processObjectIDs), muteBehavior: muteBehavior, displayName: displayName)
    }

    init(source: Source, muteBehavior: CATapMuteBehavior, displayName: String) throws {
        self.source = source

        let description: CATapDescription
        switch source {
        case let .processes(ids):
            description = CATapDescription(stereoMixdownOfProcesses: ids)
        case let .globalExcluding(ids):
            description = CATapDescription(stereoGlobalTapButExcludeProcesses: ids)
        }
        description.uuid = uuid
        description.name = "\(TomatoJuiceIdentifiers.tapNamePrefix) — \(displayName)"
        description.isPrivate = true
        description.muteBehavior = muteBehavior

        let status = AudioHardwareCreateProcessTap(description, &tapID)
        guard status == noErr, tapID != AudioObjectID(kAudioObjectUnknown) else {
            throw CoreAudioError(status: status, operation: "AudioHardwareCreateProcessTap")
        }

        format = caScalar(tapID, caAddress(kAudioTapPropertyFormat), as: AudioStreamBasicDescription.self)
    }

    func invalidate() {
        guard tapID != AudioObjectID(kAudioObjectUnknown) else { return }
        AudioHardwareDestroyProcessTap(tapID)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    deinit { invalidate() }
}
