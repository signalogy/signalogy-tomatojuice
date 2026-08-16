import CoreAudio
import Foundation

/// Shared by live devices and by remembered ones, which have only a transport type.
func audioDeviceSymbolName(transportType: UInt32) -> String {
    switch transportType {
    case kAudioDeviceTransportTypeBuiltIn: return "laptopcomputer"
    case kAudioDeviceTransportTypeAirPlay: return "airplayaudio"
    case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "headphones"
    case kAudioDeviceTransportTypeUSB: return "headphones"
    case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: return "display"
    case kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate: return "square.stack.3d.up"
    case kAudioDeviceTransportTypeThunderbolt: return "bolt.horizontal"
    default: return "hifispeaker"
    }
}

struct AudioOutputDevice: Identifiable, Hashable {
    let id: AudioObjectID
    let uid: String
    let name: String
    let channelCount: Int
    let transportType: UInt32
    /// Many devices — HDMI displays especially — expose no settable hardware volume.
    let hasVolumeControl: Bool

    var symbolName: String { audioDeviceSymbolName(transportType: transportType) }

    /// AirPlay receivers are network endpoints, not persistent Core Audio devices. macOS
    /// publishes a HAL device for one only while it holds a live AirPlay link, which it
    /// opens when you select the receiver and tears down some time after you stop using
    /// it — so the device can be present without being the default, and can vanish later
    /// on its own. Bluetooth, by contrast, stays enumerated while it is connected.
    /// `Store.knownDevices` exists so a receiver stays selectable across those gaps.
    var isAirPlay: Bool { transportType == kAudioDeviceTransportTypeAirPlay }

    /// AirPlay buffers roughly two seconds ahead, which is fine for music but visibly
    /// desyncs video. The UI uses this to warn rather than to block.
    var hasHighLatency: Bool { isAirPlay }
}

enum AudioDeviceCatalog {
    static func outputDevices() -> [AudioOutputDevice] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let ids = caArray(system, caAddress(kAudioHardwarePropertyDevices), as: AudioObjectID.self)

        return ids.compactMap { id -> AudioOutputDevice? in
            let channels = caChannelCount(id, scope: kAudioObjectPropertyScopeOutput)
            guard channels > 0 else { return nil }
            guard let uid = caString(id, caAddress(kAudioDevicePropertyDeviceUID)) else { return nil }
            // Never offer our own plumbing as a destination.
            guard !uid.hasPrefix(TomatoJuiceIdentifiers.aggregateUIDPrefix),
                  !uid.hasPrefix(TomatoJuiceIdentifiers.legacyAggregateUIDPrefix) else { return nil }
            let name = caString(id, caAddress(kAudioObjectPropertyName)) ?? uid

            return AudioOutputDevice(
                id: id,
                uid: uid,
                name: name,
                channelCount: channels,
                transportType: caScalar(id, caAddress(kAudioDevicePropertyTransportType), as: UInt32.self) ?? 0,
                hasVolumeControl: SystemAudio.canSetVolume(of: id)
            )
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func defaultOutputDeviceID() -> AudioObjectID? {
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard let id = caScalar(system, caAddress(kAudioHardwarePropertyDefaultOutputDevice), as: AudioObjectID.self),
              id != AudioObjectID(kAudioObjectUnknown) else { return nil }
        return id
    }

    static func defaultOutputDeviceUID() -> String? {
        guard let id = defaultOutputDeviceID() else { return nil }
        return caString(id, caAddress(kAudioDevicePropertyDeviceUID))
    }
}
