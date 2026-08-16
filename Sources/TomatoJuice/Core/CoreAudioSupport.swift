import CoreAudio
import Foundation

/// Identifiers TomatoJuice stamps onto the Core Audio objects it creates, so it can
/// recognise (and clean up) its own leftovers after a crash.
enum TomatoJuiceIdentifiers {
    static let aggregateUIDPrefix = "com.tomatojuice.aggregate."
    static let tapNamePrefix = "TomatoJuice Tap"
    /// Pre-rename prefix, still recognised so leftovers from an Audiology build that did
    /// not exit cleanly are cleaned up too.
    static let legacyAggregateUIDPrefix = "com.audiology.aggregate."
}

struct CoreAudioError: LocalizedError {
    let status: OSStatus
    let operation: String

    var errorDescription: String? { "\(operation) failed with \(Self.describe(status))" }

    /// Core Audio statuses are usually four-character codes; show them that way when possible.
    static func describe(_ status: OSStatus) -> String {
        var bigEndian = status.bigEndian
        let bytes = withUnsafeBytes(of: &bigEndian) { Array($0) }
        if bytes.allSatisfy({ (0x20...0x7e).contains($0) }), let text = String(bytes: bytes, encoding: .ascii) {
            return "'\(text)' (\(status))"
        }
        return "\(status)"
    }
}

@inline(__always)
func caAddress(
    _ selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
    element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
}

/// Reads a fixed-size, trivially-copyable property value.
func caScalar<T>(_ objectID: AudioObjectID, _ address: AudioObjectPropertyAddress, as type: T.Type = T.self) -> T? {
    var address = address
    var size = UInt32(MemoryLayout<T>.size)
    let raw = UnsafeMutableRawPointer.allocate(byteCount: MemoryLayout<T>.size,
                                               alignment: MemoryLayout<T>.alignment)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, raw) == noErr else { return nil }
    return raw.load(as: T.self)
}

/// Reads a variable-length property as an array of trivially-copyable values.
func caArray<T>(_ objectID: AudioObjectID, _ address: AudioObjectPropertyAddress, as type: T.Type = T.self) -> [T] {
    var address = address
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(objectID, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
    let count = Int(size) / MemoryLayout<T>.stride
    guard count > 0 else { return [] }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<T>.alignment)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, raw) == noErr else { return [] }
    return Array(UnsafeBufferPointer(start: raw.assumingMemoryBound(to: T.self), count: count))
}

/// Reads a CFString property, taking ownership of the +1 reference Core Audio hands back.
func caString(_ objectID: AudioObjectID, _ address: AudioObjectPropertyAddress) -> String? {
    var address = address
    var unmanaged: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &unmanaged) == noErr,
          let unmanaged else { return nil }
    return unmanaged.takeRetainedValue() as String
}

/// Total channel count of a device's stream configuration in the given scope.
func caChannelCount(_ deviceID: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
    var address = caAddress(kAudioDevicePropertyStreamConfiguration, scope: scope)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size),
                                               alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, raw) == noErr else { return 0 }
    let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
    return list.reduce(0) { $0 + Int($1.mNumberChannels) }
}

/// A scoped Core Audio property listener that unregisters itself on deinit.
///
/// Notifications are delivered on a dedicated serial queue rather than the main queue.
/// The app makes synchronous HAL calls (creating aggregate devices and IOProcs) from the
/// main thread, and those block until `coreaudiod` replies; keeping notification delivery
/// off the main queue avoids coupling the two.
final class CAPropertyListener {
    static let queue = DispatchQueue(label: "com.tomatojuice.coreaudio-listeners")

    private let objectID: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let block: AudioObjectPropertyListenerBlock

    init(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        handler: @escaping () -> Void
    ) {
        self.objectID = objectID
        self.address = caAddress(selector, scope: scope)
        self.block = { _, _ in handler() }
        AudioObjectAddPropertyListenerBlock(objectID, &address, Self.queue, block)
    }

    deinit {
        AudioObjectRemovePropertyListenerBlock(objectID, &address, Self.queue, block)
    }
}
