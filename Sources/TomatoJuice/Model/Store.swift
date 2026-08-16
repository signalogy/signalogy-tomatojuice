import Combine
import CoreAudio
import Foundation

/// Per-app routing rule. Keyed by bundle identifier so it survives app restarts.
struct AppRule: Codable, Equatable, Identifiable {
    var id: String
    var displayName: String
    /// `nil` means "follow the system default output device".
    var deviceUID: String?
    var volume: Float = 1.0
    var isMuted: Bool = false

    var isNeutral: Bool { deviceUID == nil && volume == 1.0 && !isMuted }

    static func neutral(id: String, displayName: String) -> AppRule {
        AppRule(id: id, displayName: displayName)
    }

    init(id: String, displayName: String, deviceUID: String? = nil,
         volume: Float = 1.0, isMuted: Bool = false) {
        self.id = id
        self.displayName = displayName
        self.deviceUID = deviceUID
        self.volume = volume
        self.isMuted = isMuted
    }

    /// Tolerant of missing keys for the same reason as `PersistedState`: these are the
    /// user's saved rules, and losing them to a schema addition would be unforgivable.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        displayName = ((try? container.decodeIfPresent(String.self, forKey: .displayName)) ?? nil) ?? id
        deviceUID = (try? container.decodeIfPresent(String.self, forKey: .deviceUID)) ?? nil
        volume = ((try? container.decodeIfPresent(Float.self, forKey: .volume)) ?? nil) ?? 1.0
        isMuted = ((try? container.decodeIfPresent(Bool.self, forKey: .isMuted)) ?? nil) ?? false
    }
}

/// An output device TomatoJuice has seen before.
///
/// Remembered so a device can be chosen for an app while it is disconnected — AirPlay
/// receivers in particular exist as Core Audio devices only while they are the system
/// output, so without this they could never be picked in advance.
struct KnownDevice: Codable, Equatable, Identifiable {
    var uid: String
    var name: String
    var transportType: UInt32

    var id: String { uid }
    var symbolName: String { audioDeviceSymbolName(transportType: transportType) }
    var isAirPlay: Bool { transportType == kAudioDeviceTransportTypeAirPlay }

    init(uid: String, name: String, transportType: UInt32) {
        self.uid = uid
        self.name = name
        self.transportType = transportType
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        uid = try container.decode(String.self, forKey: .uid)
        name = ((try? container.decodeIfPresent(String.self, forKey: .name)) ?? nil) ?? uid
        transportType = ((try? container.decodeIfPresent(UInt32.self, forKey: .transportType)) ?? nil) ?? 0
    }
}

struct Profile: Codable, Equatable, Identifiable {
    var id: UUID = UUID()
    var name: String
    var rules: [AppRule]
}

private struct PersistedState: Codable {
    var rules: [AppRule] = []
    var profiles: [Profile] = []
    var activeProfileID: UUID?
    var showBackgroundProcesses: Bool = false
    var allowBoost: Bool = false
    var applicationsExpanded: Bool = false
    var outputsExpanded: Bool = true
    var knownDevices: [KnownDevice] = []

    init(rules: [AppRule], profiles: [Profile], activeProfileID: UUID?,
         showBackgroundProcesses: Bool, allowBoost: Bool, applicationsExpanded: Bool,
         outputsExpanded: Bool, knownDevices: [KnownDevice]) {
        self.rules = rules
        self.profiles = profiles
        self.activeProfileID = activeProfileID
        self.showBackgroundProcesses = showBackgroundProcesses
        self.allowBoost = allowBoost
        self.applicationsExpanded = applicationsExpanded
        self.outputsExpanded = outputsExpanded
        self.knownDevices = knownDevices
    }

    /// Decoded field by field rather than with the synthesized initialiser, which requires
    /// every key to be present. Adding a setting must never make an older settings file
    /// undecodable — that silently throws away the user's saved profiles.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            ((try? container.decodeIfPresent(T.self, forKey: key)) ?? nil) ?? fallback
        }
        rules = value(.rules, [])
        profiles = value(.profiles, [])
        activeProfileID = (try? container.decodeIfPresent(UUID.self, forKey: .activeProfileID)) ?? nil
        showBackgroundProcesses = value(.showBackgroundProcesses, false)
        allowBoost = value(.allowBoost, false)
        applicationsExpanded = value(.applicationsExpanded, false)
        outputsExpanded = value(.outputsExpanded, true)
        knownDevices = value(.knownDevices, [])
    }
}

@MainActor
final class Store: ObservableObject {
    @Published var rules: [String: AppRule] = [:]
    @Published var profiles: [Profile] = []
    @Published var activeProfileID: UUID?
    @Published var showBackgroundProcesses = false
    /// Off by default so 100% sits at the end of the slider rather than in the middle,
    /// which reads as "the volume is halfway" to everyone who has not opted into boost.
    @Published var allowBoost = false
    /// Collapsed by default: the interesting rows are the ones making sound.
    @Published var applicationsExpanded = false
    /// Expanded by default — unlike Applications, this list is short and usually wanted.
    @Published var outputsExpanded = true
    /// Every output device seen so far, keyed by UID, so absent ones stay selectable.
    @Published var knownDevices: [String: KnownDevice] = [:]

    static let boostedMaxVolume: Float = 2.0
    var maxVolume: Float { allowBoost ? Self.boostedMaxVolume : 1.0 }

    private var saveCancellable: AnyCancellable?

    private static var stateURL: URL {
        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TomatoJuice", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("settings.json")
    }

    /// Where settings lived under previous names, newest first.
    private static var legacyStateURLs: [URL] {
        let support = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return ["MyMux/settings.json", "Audiology/settings.json"]
            .map { support.appendingPathComponent($0) }
    }

    init() {
        load()

        // Coalesce rapid changes (slider drags) into one write.
        saveCancellable = Publishers.MergeMany(
            $rules.map { _ in () }.eraseToAnyPublisher(),
            $profiles.map { _ in () }.eraseToAnyPublisher(),
            $activeProfileID.map { _ in () }.eraseToAnyPublisher(),
            $showBackgroundProcesses.map { _ in () }.eraseToAnyPublisher(),
            $allowBoost.map { _ in () }.eraseToAnyPublisher(),
            $applicationsExpanded.map { _ in () }.eraseToAnyPublisher(),
            $outputsExpanded.map { _ in () }.eraseToAnyPublisher(),
            $knownDevices.map { _ in () }.eraseToAnyPublisher()
        )
        .dropFirst()
        .debounce(for: .milliseconds(400), scheduler: RunLoop.main)
        .sink { [weak self] in self?.save() }
    }

    // MARK: - Rule access

    func rule(for app: AudioApp) -> AppRule {
        rules[app.id] ?? .neutral(id: app.id, displayName: app.name)
    }

    func update(_ rule: AppRule) {
        if rule.isNeutral {
            rules.removeValue(forKey: rule.id)
        } else {
            rules[rule.id] = rule
        }
        // Any manual edit means we are no longer exactly on a saved profile.
        if let activeProfileID, profiles.first(where: { $0.id == activeProfileID })?.rules.sorted(by: { $0.id < $1.id })
            != rules.values.sorted(by: { $0.id < $1.id }) {
            self.activeProfileID = nil
        }
    }

    // MARK: - Known devices

    /// Records the devices currently present. Only publishes when something actually
    /// changed, so this can be called from every device refresh without churn.
    func remember(_ devices: [AudioOutputDevice]) {
        var updated = knownDevices
        for device in devices {
            // A device read while it is connecting or going away can come back with no
            // name (the catalog falls back to the UID) and no transport type. Persisting
            // that would leave a permanently ugly entry, so never let an incomplete read
            // overwrite a good record.
            let isIncomplete = device.name == device.uid || device.transportType == 0
            if isIncomplete, updated[device.uid] != nil { continue }
            updated[device.uid] = KnownDevice(uid: device.uid,
                                              name: device.name,
                                              transportType: device.transportType)
        }
        if updated != knownDevices { knownDevices = updated }
    }

    func forgetDevice(uid: String) {
        knownDevices.removeValue(forKey: uid)
        // Any rule pointing at it goes back to following the system default.
        for (key, rule) in rules where rule.deviceUID == uid {
            var updated = rule
            updated.deviceUID = nil
            if updated.isNeutral { rules.removeValue(forKey: key) } else { rules[key] = updated }
        }
    }

    func resetAll() {
        rules.removeAll()
        activeProfileID = nil
    }

    // MARK: - Profiles

    func saveCurrentAsProfile(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let profile = Profile(name: trimmed, rules: Array(rules.values))
        profiles.append(profile)
        activeProfileID = profile.id
    }

    func apply(_ profile: Profile) {
        rules = Dictionary(uniqueKeysWithValues: profile.rules.map { ($0.id, $0) })
        activeProfileID = profile.id
    }

    func overwrite(_ profile: Profile) {
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        profiles[index].rules = Array(rules.values)
        activeProfileID = profile.id
    }

    func delete(_ profile: Profile) {
        profiles.removeAll { $0.id == profile.id }
        if activeProfileID == profile.id { activeProfileID = nil }
    }

    // MARK: - Persistence

    private func load() {
        // One-time carry-over of rules and profiles from a previous name.
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: Self.stateURL.path),
           let previous = Self.legacyStateURLs.first(where: { fileManager.fileExists(atPath: $0.path) }) {
            try? fileManager.copyItem(at: previous, to: Self.stateURL)
        }

        guard let data = try? Data(contentsOf: Self.stateURL),
              let state = try? JSONDecoder().decode(PersistedState.self, from: data) else { return }
        rules = Dictionary(uniqueKeysWithValues: state.rules.map { ($0.id, $0) })
        profiles = state.profiles
        activeProfileID = state.activeProfileID
        showBackgroundProcesses = state.showBackgroundProcesses
        allowBoost = state.allowBoost
        applicationsExpanded = state.applicationsExpanded
        outputsExpanded = state.outputsExpanded
        // Drop records captured while a device was connecting or going away, where the
        // name lookup failed and fell back to the UID. They are useless as labels and the
        // device is re-remembered properly the next time it appears.
        knownDevices = Dictionary(uniqueKeysWithValues: state.knownDevices
            .filter { $0.name != $0.uid }
            .map { ($0.uid, $0) })
    }

    private func save() {
        let state = PersistedState(
            rules: Array(rules.values),
            profiles: profiles,
            activeProfileID: activeProfileID,
            showBackgroundProcesses: showBackgroundProcesses,
            allowBoost: allowBoost,
            applicationsExpanded: applicationsExpanded,
            outputsExpanded: outputsExpanded,
            knownDevices: Array(knownDevices.values).sorted { $0.uid < $1.uid }
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(state) else { return }
        try? data.write(to: Self.stateURL, options: .atomic)
    }
}
