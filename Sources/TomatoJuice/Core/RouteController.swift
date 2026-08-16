import CoreAudio
import Foundation

/// Owns the live Core Audio objects for every routed app.
///
/// Every call that reaches `coreaudiod` runs on this class's serial queue, never on the
/// main thread. That matters because creating a process tap can trigger a Microphone
/// permission prompt, and `coreaudiod` will not reply until the user answers it — doing
/// this on the main thread deadlocks the app before it can draw the prompt.
final class RouteController {

    enum Action: Equatable {
        /// Silence the app with a muted tap. Needs no aggregate device and no IO.
        case mute
        case route(deviceUID: String, gain: Float)
    }

    struct Entry: Equatable {
        let appID: String
        let displayName: String
        let processObjectIDs: [AudioObjectID]
        let action: Action
    }

    private let queue = DispatchQueue(label: "com.tomatojuice.routing")
    private var routes: [String: RoutedTap] = [:]
    private var muteTaps: [String: ProcessTap] = [:]

    /// Reports trouble back on the main queue: (appID, message, wasTapCreation).
    var onFailure: ((String, String, Bool) -> Void)?
    /// Reports that a tap was created successfully, which proves permission was granted.
    var onSuccess: (() -> Void)?

    // MARK: - Permission

    /// Creates and immediately destroys a throwaway tap purely to surface the Microphone
    /// prompt at a moment of our choosing, rather than mid-interaction.
    func probePermission(processObjectIDs: [AudioObjectID], completion: @escaping (Bool) -> Void) {
        queue.async {
            let granted: Bool
            do {
                let probe = try ProcessTap(processObjectIDs: processObjectIDs,
                                           muteBehavior: .unmuted,
                                           displayName: "permission probe")
                probe.invalidate()
                granted = true
            } catch {
                granted = false
            }
            DispatchQueue.main.async { completion(granted) }
        }
    }

    // MARK: - Applying a plan

    func apply(_ plan: [Entry]) {
        queue.async { self.applyOnQueue(plan) }
    }

    private func applyOnQueue(_ plan: [Entry]) {
        // Snapshot the keys: teardown mutates both dictionaries.
        let wanted = Set(plan.map(\.appID))
        for appID in Array(routes.keys) where !wanted.contains(appID) { teardown(appID) }
        for appID in Array(muteTaps.keys) where !wanted.contains(appID) { teardown(appID) }

        for entry in plan {
            switch entry.action {
            case .mute:
                routes.removeValue(forKey: entry.appID)?.invalidate()
                if let existing = muteTaps[entry.appID],
                   existing.processObjectIDs == entry.processObjectIDs { continue }
                muteTaps.removeValue(forKey: entry.appID)?.invalidate()
                do {
                    muteTaps[entry.appID] = try ProcessTap(processObjectIDs: entry.processObjectIDs,
                                                           muteBehavior: .muted,
                                                           displayName: entry.displayName)
                    reportSuccess()
                } catch {
                    report(error, for: entry)
                }

            case let .route(deviceUID, gain):
                muteTaps.removeValue(forKey: entry.appID)?.invalidate()
                if let existing = routes[entry.appID],
                   existing.outputDeviceUID == deviceUID,
                   existing.processObjectIDs == entry.processObjectIDs {
                    existing.setGain(gain)
                    continue
                }
                routes.removeValue(forKey: entry.appID)?.invalidate()
                do {
                    routes[entry.appID] = try RoutedTap(appID: entry.appID,
                                                        displayName: entry.displayName,
                                                        processObjectIDs: entry.processObjectIDs,
                                                        outputDeviceUID: deviceUID,
                                                        gain: gain)
                    reportSuccess()
                } catch {
                    report(error, for: entry)
                }
            }
        }
    }

    private func teardown(_ appID: String) {
        routes.removeValue(forKey: appID)?.invalidate()
        muteTaps.removeValue(forKey: appID)?.invalidate()
    }

    private func report(_ error: Error, for entry: Entry) {
        let isTapFailure = (error as? CoreAudioError)?.operation.contains("ProcessTap") ?? false
        let message = "\(entry.displayName): \(error.localizedDescription)"
        DispatchQueue.main.async { self.onFailure?(entry.appID, message, isTapFailure) }
    }

    private func reportSuccess() {
        DispatchQueue.main.async { self.onSuccess?() }
    }

    // MARK: - Lifecycle

    /// Synchronous so the app cannot exit before the taps are gone — a leaked muted tap
    /// would leave the tapped app silent with nothing left to un-mute it.
    func shutdown() {
        queue.sync {
            for route in routes.values { route.invalidate() }
            for tap in muteTaps.values { tap.invalidate() }
            routes.removeAll()
            muteTaps.removeAll()
            AggregateDevice.destroyOrphans()
        }
    }
}
