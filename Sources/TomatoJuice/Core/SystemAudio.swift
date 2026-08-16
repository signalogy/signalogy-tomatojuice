import CoreAudio
import Foundation

/// System-wide output controls: which device is the default, and its hardware volume.
enum SystemAudio {

    static func setDefaultOutputDevice(_ deviceID: AudioObjectID) {
        var address = caAddress(kAudioHardwarePropertyDefaultOutputDevice)
        var value = deviceID
        AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                   &address, 0, nil,
                                   UInt32(MemoryLayout<AudioObjectID>.size),
                                   &value)
    }

    /// Devices expose volume either on the main element or per channel, so both are tried.
    private static let volumeElements: [AudioObjectPropertyElement] = [kAudioObjectPropertyElementMain, 1, 2]

    static func volume(of deviceID: AudioObjectID) -> Float? {
        for element in volumeElements {
            let address = caAddress(kAudioDevicePropertyVolumeScalar,
                                    scope: kAudioObjectPropertyScopeOutput,
                                    element: element)
            if let value = caScalar(deviceID, address, as: Float32.self) { return Float(value) }
        }
        return nil
    }

    static func canSetVolume(of deviceID: AudioObjectID) -> Bool {
        volumeElements.contains { isSettable(deviceID, element: $0) }
    }

    static func setVolume(_ value: Float, on deviceID: AudioObjectID) {
        let clamped = max(0, min(1, value))

        if isSettable(deviceID, element: kAudioObjectPropertyElementMain) {
            write(clamped, to: deviceID, element: kAudioObjectPropertyElementMain)
            return
        }
        for element in volumeElements where element != kAudioObjectPropertyElementMain {
            if isSettable(deviceID, element: element) {
                write(clamped, to: deviceID, element: element)
            }
        }
    }

    private static func isSettable(_ deviceID: AudioObjectID, element: AudioObjectPropertyElement) -> Bool {
        var address = caAddress(kAudioDevicePropertyVolumeScalar,
                                scope: kAudioObjectPropertyScopeOutput,
                                element: element)
        guard AudioObjectHasProperty(deviceID, &address) else { return false }
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(deviceID, &address, &settable) == noErr else { return false }
        return settable.boolValue
    }

    private static func write(_ value: Float, to deviceID: AudioObjectID, element: AudioObjectPropertyElement) {
        var address = caAddress(kAudioDevicePropertyVolumeScalar,
                                scope: kAudioObjectPropertyScopeOutput,
                                element: element)
        var scalar = Float32(value)
        AudioObjectSetPropertyData(deviceID, &address, 0, nil,
                                   UInt32(MemoryLayout<Float32>.size), &scalar)
    }
}
