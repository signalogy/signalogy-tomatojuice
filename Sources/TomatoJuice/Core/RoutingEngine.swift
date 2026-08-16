import Combine
import CoreAudio
import Foundation

enum PermissionState {
    case unknown
    case granted
    case denied
}

/// Main-actor view model: enumerates devices and apps, turns the user's rules into a
/// routing plan, and hands that plan to `RouteController` to execute off the main thread.
@MainActor
final class RoutingEngine: ObservableObject {
    @Published private(set) var apps: [AudioApp] = []
    @Published private(set) var devices: [AudioOutputDevice] = []
    @Published private(set) var defaultDeviceUID: String?
    @Published private(set) var permissionState: PermissionState = .unknown
    @Published private(set) var lastErrorMessage: String?
    /// Hardware volume per output device, keyed by device UID. Absent when a device
    /// exposes no readable volume.
    @Published private(set) var deviceVolumes: [String: Float] = [:]

    private let store: Store
    private let controller = RouteController()
    private var listeners: [CAPropertyListener] = []
    private var playbackPollTimer: Timer?
    private var cancellables = Set<AnyCancellable>()
    private var lastPlan: [RouteController.Entry] = []
    private var hasStarted = false

    init(store: Store) {
        self.store = store

        controller.onFailure = { [weak self] _, message, wasTapFailure in
            guard let self else { return }
            self.lastErrorMessage = message
            // A tap that will not build is almost always a missing Microphone grant.
            if wasTapFailure, self.permissionState != .granted { self.permissionState = .denied }
        }
        controller.onSuccess = { [weak self] in
            self?.permissionState = .granted
            self?.lastErrorMessage = nil
        }
    }

    /// Deliberately separate from `init`. Everything here can block on `coreaudiod`, and
    /// the permission probe can raise a prompt, so none of it may run before the app has
    /// an event loop to draw that prompt with.
    func start() {
        guard !hasStarted else { return }
        hasStarted = true

        AggregateDevice.destroyOrphans()
        refreshDevices()
        refreshApps()
        installListeners()
        startPlaybackPolling()

        store.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.reconcile() }
            .store(in: &cancellables)

        probePermission()
        reconcile()
    }

    // MARK: - Observation

    private func installListeners() {
        let system = AudioObjectID(kAudioObjectSystemObject)

        // Handlers arrive on the listener queue and hop to the main actor, which owns the
        // published state.
        listeners = [
            CAPropertyListener(objectID: system, selector: kAudioHardwarePropertyProcessObjectList) { [weak self] in
                Task { @MainActor in
                    AudioProcessCatalog.invalidateIdentityCache()
                    self?.refreshApps()
                    self?.reconcile()
                }
            },
            CAPropertyListener(objectID: system, selector: kAudioHardwarePropertyDevices) { [weak self] in
                Task { @MainActor in
                    self?.refreshDevices()
                    self?.reconcile()
                }
            },
            CAPropertyListener(objectID: system, selector: kAudioHardwarePropertyDefaultOutputDevice) { [weak self] in
                Task { @MainActor in
                    self?.refreshDevices()
                    self?.reconcile()
                }
            },
        ]
    }

    /// `kAudioProcessPropertyIsRunningOutput` has no system-wide notification, so the
    /// "currently playing" dot is refreshed on a slow poll.
    private func startPlaybackPolling() {
        playbackPollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshApps()
                self?.refreshDeviceVolumes()
            }
        }
    }

    private func refreshDevices() {
        devices = AudioDeviceCatalog.outputDevices()
        defaultDeviceUID = AudioDeviceCatalog.defaultOutputDeviceUID()
        store.remember(devices)
        refreshDeviceVolumes()
    }

    /// Re-read every device's hardware volume, so the list reflects changes made with the
    /// keyboard keys or in Control Center.
    private func refreshDeviceVolumes() {
        var volumes: [String: Float] = [:]
        for device in devices {
            if let volume = SystemAudio.volume(of: device.id) { volumes[device.uid] = volume }
        }
        if volumes != deviceVolumes { deviceVolumes = volumes }
    }

    // MARK: - System output controls

    func volume(for device: AudioOutputDevice) -> Float? { deviceVolumes[device.uid] }

    func setVolume(_ value: Float, for device: AudioOutputDevice) {
        deviceVolumes[device.uid] = value
        SystemAudio.setVolume(value, on: device.id)
    }

    func setDefaultOutputDevice(_ device: AudioOutputDevice) {
        SystemAudio.setDefaultOutputDevice(device.id)
        refreshDevices()
        reconcile()
    }

    private func refreshApps() {
        let updated = AudioProcessCatalog.audioApps()
        // Avoid republishing identical state on every poll tick.
        if updated != apps { apps = updated }
    }

    private func probePermission() {
        guard let sample = apps.first(where: { !$0.processObjectIDs.isEmpty }) else { return }
        controller.probePermission(processObjectIDs: sample.processObjectIDs) { [weak self] granted in
            guard let self, self.permissionState != .granted else { return }
            self.permissionState = granted ? .granted : .denied
        }
    }

    // MARK: - Planning

    private func action(for app: AudioApp) -> RouteController.Action? {
        let rule = store.rule(for: app)

        // Mute needs only a muted tap — no aggregate device, no IO.
        if rule.isMuted { return .mute }

        // A requested device that has since disappeared falls back to the default.
        let requested = rule.deviceUID.flatMap { uid in
            devices.contains(where: { $0.uid == uid }) ? uid : nil
        }
        let needsDeviceChange = requested != nil && requested != defaultDeviceUID
        let needsGainChange = rule.volume != 1.0

        guard needsDeviceChange || needsGainChange else { return nil }
        guard let target = requested ?? defaultDeviceUID else { return nil }
        return .route(deviceUID: target, gain: rule.volume)
    }

    private func reconcile() {
        guard hasStarted else { return }

        let plan = apps.compactMap { app -> RouteController.Entry? in
            guard let action = action(for: app) else { return nil }
            return RouteController.Entry(appID: app.id,
                                         displayName: app.name,
                                         processObjectIDs: app.processObjectIDs,
                                         action: action)
        }

        guard plan != lastPlan else { return }
        lastPlan = plan
        controller.apply(plan)
    }

    // MARK: - Lifecycle

    func shutdown() {
        playbackPollTimer?.invalidate()
        playbackPollTimer = nil
        listeners.removeAll()
        cancellables.removeAll()
        lastPlan = []
        controller.shutdown()
    }

    // MARK: - Queries for the UI

    func device(uid: String?) -> AudioOutputDevice? {
        guard let uid else { return nil }
        return devices.first { $0.uid == uid }
    }

    var defaultDevice: AudioOutputDevice? { device(uid: defaultDeviceUID) }

    /// Apps worth showing: anything the user would recognise, plus anything making noise.
    /// Unbundled system daemons stay hidden even with the background toggle on — they are
    /// noise in a list whose job is "pick an app".
    var visibleApps: [AudioApp] {
        apps.filter { app in
            if store.rules[app.id] != nil { return true }
            if app.isPlaying { return true }
            if app.isForegroundApp { return true }
            return store.showBackgroundProcesses && app.bundleURL != nil
        }
    }

    /// Devices chosen at some point but not currently present — an unplugged interface, or
    /// an AirPlay receiver that is not the active output. Still selectable: a rule naming
    /// one waits, and the route attaches by UID the moment the device reappears.
    var offlineDevices: [KnownDevice] {
        let present = Set(devices.map(\.uid))
        return store.knownDevices.values
            .filter { !present.contains($0.uid) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The routing plan currently in force, for diagnostics: which apps are being routed
    /// where, after absent devices have been resolved away.
    var plannedRoutes: [RouteController.Entry] { lastPlan }

    func knownDevice(uid: String?) -> KnownDevice? {
        guard let uid else { return nil }
        return store.knownDevices[uid]
    }

    /// Apps currently producing sound, listed first and separately.
    var playingApps: [AudioApp] { visibleApps.filter(\.isPlaying) }
    var idleApps: [AudioApp] { visibleApps.filter { !$0.isPlaying } }
}
