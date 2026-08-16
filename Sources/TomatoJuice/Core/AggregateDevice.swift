import CoreAudio
import Foundation

/// Creation and inspection of the private aggregate device that pairs a process tap
/// (input) with a destination output device.
enum AggregateDevice {

    static func create(tapUUID: UUID,
                       outputDeviceUID: String,
                       displayName: String,
                       autoStartTap: Bool) throws -> AudioObjectID {
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "TomatoJuice · \(displayName)",
            kAudioAggregateDeviceUIDKey: TomatoJuiceIdentifiers.aggregateUIDPrefix + tapUUID.uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputDeviceUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: autoStartTap,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outputDeviceUID]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUUID.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                ]
            ],
        ]

        var aggregateID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID)
        guard status == noErr, aggregateID != AudioObjectID(kAudioObjectUnknown) else {
            throw CoreAudioError(status: status, operation: "AudioHardwareCreateAggregateDevice")
        }
        return aggregateID
    }

    static func destroy(_ aggregateID: AudioObjectID) {
        guard aggregateID != AudioObjectID(kAudioObjectUnknown) else { return }
        AudioHardwareDestroyAggregateDevice(aggregateID)
    }

    /// Human-readable summary used by the self-test to confirm the tap really is wired in.
    static func summary(_ aggregateID: AudioObjectID) -> String {
        let inputChannels = caChannelCount(aggregateID, scope: kAudioObjectPropertyScopeInput)
        let outputChannels = caChannelCount(aggregateID, scope: kAudioObjectPropertyScopeOutput)
        let sampleRate = caScalar(aggregateID, caAddress(kAudioDevicePropertyNominalSampleRate), as: Float64.self) ?? 0
        return "input=\(inputChannels)ch output=\(outputChannels)ch rate=\(sampleRate)Hz"
    }

    /// Destroys aggregate devices left behind by a previous run that did not exit cleanly.
    static func destroyOrphans() {
        let system = AudioObjectID(kAudioObjectSystemObject)
        for deviceID in caArray(system, caAddress(kAudioHardwarePropertyDevices), as: AudioObjectID.self) {
            guard let uid = caString(deviceID, caAddress(kAudioDevicePropertyDeviceUID)),
                  uid.hasPrefix(TomatoJuiceIdentifiers.aggregateUIDPrefix)
                    || uid.hasPrefix(TomatoJuiceIdentifiers.legacyAggregateUIDPrefix) else { continue }
            AudioHardwareDestroyAggregateDevice(deviceID)
        }
    }
}
