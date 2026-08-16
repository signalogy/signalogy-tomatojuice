import AVFoundation
import CoreAudio
import Foundation

/// End-to-end check of the routing pipeline, run with `--selftest`.
///
/// It plays a system sound through `afplay`, routes that process the same way the UI
/// would, and reports what the realtime callback actually saw. A non-zero peak proves
/// the whole chain works: permission, tap creation, aggregate device, and IO.
enum Diagnostics {

    /// Where the tap gets its audio from, so a silent result can be bisected.
    enum Mode: String {
        /// Per-process tap that also silences the app's normal output. What the app ships.
        case muted
        /// Per-process tap that leaves the app audible. Isolates mute behaviour.
        case unmuted
        /// System-wide tap. Isolates per-process targeting from permission problems.
        case global
        /// Taps a process that is not playing anything, and never starts a test tone.
        /// Isolates "building a route" from "building a route against live audio IO".
        case idle
        /// Two players routed to two different devices at once — the headline feature.
        case dual
    }

    static var logURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TomatoJuice/selftest.log")
    }

    private static var transcript = ""

    private static func log(_ message: String) {
        print(message)
        transcript += message + "\n"
        try? transcript.write(to: logURL, atomically: true, encoding: .utf8)
    }

    static func runSelfTest() -> Never {
        let mode = CommandLine.arguments
            .first { $0.hasPrefix("--mode=") }
            .flatMap { Mode(rawValue: String($0.dropFirst("--mode=".count))) } ?? .muted

        transcript = ""
        log("TomatoJuice self-test — mode: \(mode.rawValue)\n")

        let devices = AudioDeviceCatalog.outputDevices()
        let defaultUID = AudioDeviceCatalog.defaultOutputDeviceUID()
        log("Output devices:")
        for device in devices {
            let marker = device.uid == defaultUID ? " (default)" : ""
            log("  - \(device.name)  [\(device.channelCount)ch]\(marker)")
        }

        // `--target=<name substring>` routes somewhere other than the system default, which
        // separates "routing works" from "routing to the device the app already uses works".
        let targetName = CommandLine.arguments
            .first { $0.hasPrefix("--target=") }
            .map { String($0.dropFirst("--target=".count)) }
        let targetDevice = targetName.flatMap { needle in
            devices.first { $0.name.localizedCaseInsensitiveContains(needle) }
        }
        guard let targetUID = targetDevice?.uid ?? defaultUID else {
            fail("No default output device.")
        }
        if mode == .dual {
            runDualTest(devices: devices, defaultUID: defaultUID)
        }

        log("\nRouting to: \(targetDevice?.name ?? "system default")")

        var player: Process?
        defer { player.map(stop) }

        let app: AudioApp
        if mode == .idle {
            guard let idle = AudioProcessCatalog.audioApps()
                .first(where: { !$0.isPlaying && !$0.processObjectIDs.isEmpty }) else {
                fail("No idle audio process to tap.")
            }
            app = idle
            log("\nTapping an idle process (no audio will be playing).")
        } else {
            guard let toneURL = makeToneFile(seconds: 20, amplitude: 0.5) else {
                fail("Could not generate the test tone.")
            }
            log("\nPlaying a 440 Hz tone through afplay… (you will hear a quiet steady tone)")
            player = startPlayback(of: toneURL)

            guard let found = waitForAudioApp(matching: "afplay", timeout: 10) else {
                fail("afplay never appeared in the Core Audio process list.")
            }
            app = found
        }
        log("Found: \(app.name)  id=\(app.id)  pids=\(app.pids)  processObjects=\(app.processObjectIDs)")

        let source: ProcessTap.Source
        let muteBehavior: CATapMuteBehavior
        switch mode {
        case .muted:
            source = .processes(app.processObjectIDs)
            muteBehavior = .muted
        case .unmuted:
            source = .processes(app.processObjectIDs)
            muteBehavior = .unmuted
        case .global:
            source = .globalExcluding([])
            muteBehavior = .unmuted
        case .idle, .dual:
            // `.dual` never reaches here — runDualTest above does not return.
            source = .processes(app.processObjectIDs)
            muteBehavior = .muted
        }

        // Build the pipeline one stage at a time so a hang or failure can be attributed to
        // an exact Core Audio call rather than to "routing" as a whole.
        let stage = CommandLine.arguments
            .first { $0.hasPrefix("--stage=") }
            .map { String($0.dropFirst("--stage=".count)) } ?? "full"

        // The partial stages build their own throwaway objects. The full stage must not,
        // or the measurement would be preceded by an unrelated create/destroy cycle.
        if stage == "tap" || stage == "agg" {
            log("\n[stage tap] creating process tap…")
            let tap: ProcessTap
            do {
                tap = try ProcessTap(source: source, muteBehavior: muteBehavior, displayName: "selftest")
            } catch {
                fail("""
                Tap creation failed: \(error.localizedDescription)
                If this is a permission error, grant TomatoJuice access under
                System Settings > Privacy & Security > Screen & System Audio Recording.
                """)
            }
            if let format = tap.format {
                log("[stage tap] ok — \(format.mSampleRate)Hz \(format.mChannelsPerFrame)ch flags=\(format.mFormatFlags)")
            } else {
                log("[stage tap] ok — but kAudioTapPropertyFormat returned nothing")
            }
            guard stage != "tap" else { tap.invalidate(); log("\nstopped after tap stage"); exit(0) }

            log("[stage agg] creating aggregate device…")
            let aggregateID: AudioObjectID
            do {
                aggregateID = try AggregateDevice.create(tapUUID: tap.uuid,
                                                         outputDeviceUID: targetUID,
                                                         displayName: "selftest",
                                                         autoStartTap: false)
            } catch {
                tap.invalidate()
                fail("Aggregate creation failed: \(error.localizedDescription)")
            }
            log("[stage agg] ok — id=\(aggregateID) \(AggregateDevice.summary(aggregateID))")
            AggregateDevice.destroy(aggregateID)
            tap.invalidate()
            log("\nstopped after aggregate stage")
            exit(0)
        }

        let gain = CommandLine.arguments
            .first { $0.hasPrefix("--gain=") }
            .flatMap { Float(String($0.dropFirst("--gain=".count))) } ?? 0.25
        let useSerialQueue = CommandLine.arguments.contains("--ioqueue=serial")
        log("[stage full] building the real route… (ioQueue: \(useSerialQueue ? "serial" : "realtime"))")
        let route: RoutedTap
        do {
            route = try RoutedTap(appID: app.id,
                                  displayName: app.name,
                                  source: source,
                                  muteBehavior: muteBehavior,
                                  outputDeviceUID: targetUID,
                                  gain: gain,
                                  ioQueue: useSerialQueue
                                      ? DispatchQueue(label: "com.tomatojuice.io", qos: .userInteractive)
                                      : nil)
        } catch {
            fail("Could not build the route: \(error.localizedDescription)")
        }

        let tickCount = 10
        let silenceFloor: Float = 0.0001
        log("Route created. Sampling the realtime callback for 5s…\n")

        var best = RoutedTap.Metrics(peak: 0, callbacks: 0, frames: 0, clipped: 0)
        var audibleTicks = 0
        for tick in 1...tickCount {
            Thread.sleep(forTimeInterval: 0.5)
            let metrics = route.consumeMetrics()
            best.peak = max(best.peak, metrics.peak)
            best.callbacks = metrics.callbacks
            best.frames = metrics.frames
            best.clipped = metrics.clipped
            if metrics.peak > silenceFloor { audibleTicks += 1 }
            log(String(format: "  t=%4.1fs  peak=%.4f  callbacks=%llu  frames=%llu  clipped=%llu",
                       Double(tick) * 0.5, metrics.peak, metrics.callbacks, metrics.frames, metrics.clipped))
        }

        route.invalidate()
        player.map(stop)

        log("")
        if mode == .idle {
            log("PASS — route built and torn down against an idle process without hanging.")
            exit(0)
        }
        guard best.callbacks > 0 else {
            fail("The IOProc never fired — the aggregate device was created but never started.")
        }
        guard best.frames > 0 else {
            fail("Callbacks fired but no frames were rendered.")
        }
        guard best.peak > silenceFloor else {
            fail("""
            Frames rendered but every sample was silent (peak \(best.peak)).
            The tap is not receiving the app's audio. If the app was never granted audio
            capture, macOS hands back a working tap that only ever produces zeros — check
            System Settings > Privacy & Security > Screen & System Audio Recording.
            """)
        }
        // A tap bound to a process that has exited goes quiet part-way through. Requiring a
        // sustained signal catches that, where a single peak reading would not.
        guard audibleTicks >= tickCount - 2 else {
            fail("""
            Signal was present for only \(audibleTicks) of \(tickCount) intervals — the tap
            stopped receiving audio part-way through.
            """)
        }

        log("""
            PASS — peak \(String(format: "%.4f", best.peak)) sustained across \(audibleTicks)/\(tickCount) intervals, \
            \(best.frames) frames in \(best.callbacks) callbacks.
            """)
        exit(0)
    }

    /// Prints exactly what the menu bar popover would list, to tell "the UI is broken"
    /// apart from "the catalog found nothing".
    static func dumpMenuContents() -> Never {
        transcript = ""
        log("TomatoJuice menu dump\n")

        // Start the engine and let it settle so the plan below is the real one.
        DispatchQueue.main.sync { AppServices.shared.engine.start() }
        Thread.sleep(forTimeInterval: 2.5)

        // `--apply-profile=<name>` exercises the load path end to end: profile -> rules
        // -> routing plan, so "loading a profile actually re-routes audio" is testable.
        if let name = CommandLine.arguments
            .first(where: { $0.hasPrefix("--apply-profile=") })
            .map({ String($0.dropFirst("--apply-profile=".count)) }) {
            let applied = DispatchQueue.main.sync { () -> Bool in
                let store = AppServices.shared.store
                guard let profile = store.profiles.first(where: { $0.name == name }) else { return false }
                store.apply(profile)
                return true
            }
            log(applied ? "APPLIED PROFILE: \(name)\n" : "PROFILE NOT FOUND: \(name)\n")
            Thread.sleep(forTimeInterval: 1.5)
        }

        let store = DispatchQueue.main.sync { AppServices.shared.store }
        let settings = DispatchQueue.main.sync {
            (background: store.showBackgroundProcesses, boost: store.allowBoost,
             rules: store.rules.values.map { "\($0.id) vol=\($0.volume) muted=\($0.isMuted) dev=\($0.deviceUID ?? "default")" },
             profiles: store.profiles.map(\.name))
        }
        log("SETTINGS: showBackground=\(settings.background) allowBoost=\(settings.boost)")
        log("RULES (\(settings.rules.count)): \(settings.rules.isEmpty ? "none" : "")")
        for rule in settings.rules { log("  - \(rule)") }
        log("PROFILES: \(settings.profiles.isEmpty ? "none" : settings.profiles.joined(separator: ", "))")

        let (plan, offline) = DispatchQueue.main.sync {
            (AppServices.shared.engine.plannedRoutes.map { entry -> String in
                switch entry.action {
                case .mute: return "\(entry.displayName) -> muted"
                case let .route(uid, gain): return "\(entry.displayName) -> \(uid) @ gain \(gain)"
                }
             },
             AppServices.shared.engine.offlineDevices.map { "\($0.name) [\($0.uid)]" })
        }
        log("ACTIVE ROUTES (\(plan.count)):")
        for line in plan { log("  - \(line)") }
        log("OFFLINE KNOWN DEVICES (\(offline.count)):")
        for line in offline { log("  - \(line)") }
        log("")

        let devices = AudioDeviceCatalog.outputDevices()
        let defaultUID = AudioDeviceCatalog.defaultOutputDeviceUID()
        log("OUTPUT DEVICES (\(devices.count)):")
        for device in devices {
            log("  - \(device.name)  [\(device.channelCount)ch] \(device.uid == defaultUID ? "(default)" : "")")
        }

        let apps = AudioProcessCatalog.audioApps()
        log("\nAUDIO PROCESSES (\(apps.count)):")
        for app in apps {
            let flags = [
                app.isPlaying ? "playing" : nil,
                app.isForegroundApp ? "foreground" : "background",
                app.bundleURL == nil ? "no-bundle" : nil,
            ].compactMap { $0 }.joined(separator: ",")
            log("  - \(app.name)  [\(flags)]  id=\(app.id)  pids=\(app.pids)")
        }

        let foreground = apps.filter { $0.isForegroundApp || $0.isPlaying }
        log("\nWOULD SHOW BY DEFAULT (\(foreground.count)):")
        for app in foreground { log("  - \(app.name)") }

        exit(0)
    }

    // MARK: - Dual routing

    /// Two players, two destination devices, two gains, at the same time.
    ///
    /// The two tones use different amplitudes and the two routes different gains, so the
    /// expected peaks differ. Matching both proves each route carries its own app's audio
    /// at its own volume, rather than one leaking into the other.
    private static func runDualTest(devices: [AudioOutputDevice], defaultUID: String?) -> Never {
        guard let firstUID = defaultUID,
              let second = devices.first(where: { $0.uid != defaultUID && $0.channelCount >= 2 }) else {
            fail("Need two output devices with at least two channels for the dual test.")
        }
        let first = devices.first { $0.uid == firstUID }

        // Two distinct executable paths, so the two players resolve to two distinct apps.
        // Two copies of /usr/bin/afplay would collapse into a single entry keyed by path.
        guard let playerB = makeSecondPlayer() else {
            fail("Could not prepare a second player binary.")
        }
        guard let toneA = makeToneFile(seconds: 20, amplitude: 0.5, frequency: 440, name: "tone-a"),
              let toneB = makeToneFile(seconds: 20, amplitude: 0.2, frequency: 880, name: "tone-b") else {
            fail("Could not generate the test tones.")
        }

        log("\nPlayer A -> \(first?.name ?? "system default")   (amplitude 0.5, gain 0.25, expect 0.1250)")
        log("Player B -> \(second.name)   (amplitude 0.2, gain 0.50, expect 0.1000)")

        let processA = startPlayback(of: toneA)
        let processB = startPlayback(of: toneB, using: playerB)
        defer { stop(processA); stop(processB) }

        guard let appA = waitForAudioApp(matching: "/usr/bin/afplay", timeout: 10) else {
            fail("Player A never appeared in the Core Audio process list.")
        }
        guard let appB = waitForAudioApp(matching: playerB.lastPathComponent, timeout: 10) else {
            fail("Player B never appeared in the Core Audio process list.")
        }
        log("A: \(appA.id) pids=\(appA.pids)")
        log("B: \(appB.id) pids=\(appB.pids)")

        let routeA: RoutedTap
        let routeB: RoutedTap
        do {
            routeA = try RoutedTap(appID: appA.id, displayName: "A",
                                   processObjectIDs: appA.processObjectIDs,
                                   outputDeviceUID: firstUID, gain: 0.25)
            routeB = try RoutedTap(appID: appB.id, displayName: "B",
                                   processObjectIDs: appB.processObjectIDs,
                                   outputDeviceUID: second.uid, gain: 0.5)
        } catch {
            fail("Could not build both routes: \(error.localizedDescription)")
        }

        log("\nBoth routes live. Sampling for 5s…\n")
        var peakA: Float = 0
        var peakB: Float = 0
        var bothAudible = 0
        for tick in 1...10 {
            Thread.sleep(forTimeInterval: 0.5)
            let a = routeA.consumeMetrics()
            let b = routeB.consumeMetrics()
            peakA = max(peakA, a.peak)
            peakB = max(peakB, b.peak)
            if a.peak > 0.0001 && b.peak > 0.0001 { bothAudible += 1 }
            log(String(format: "  t=%4.1fs  A.peak=%.4f  B.peak=%.4f", Double(tick) * 0.5, a.peak, b.peak))
        }

        routeA.invalidate()
        routeB.invalidate()
        stop(processA)
        stop(processB)

        log("")
        guard abs(peakA - 0.125) < 0.005 else {
            fail("Route A peaked at \(peakA), expected 0.1250 — wrong source or wrong gain.")
        }
        guard abs(peakB - 0.100) < 0.005 else {
            fail("Route B peaked at \(peakB), expected 0.1000 — wrong source or wrong gain.")
        }
        guard bothAudible >= 8 else {
            fail("Both routes carried audio in only \(bothAudible) of 10 intervals.")
        }

        log("""
            PASS — two apps routed to two devices simultaneously, each at its own volume. \
            A=\(String(format: "%.4f", peakA)) to \(first?.name ?? "default"), \
            B=\(String(format: "%.4f", peakB)) to \(second.name).
            """)
        exit(0)
    }

    /// A second copy of `afplay` at its own path, ad-hoc signed so it still launches.
    private static func makeSecondPlayer() -> URL? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("TomatoJuicePlayerB")
        try? FileManager.default.removeItem(at: url)
        guard (try? FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/afplay"), to: url)) != nil else {
            return nil
        }
        let signer = Process()
        signer.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        signer.arguments = ["-f", "-s", "-", url.path]
        signer.standardError = FileHandle.nullDevice
        try? signer.run()
        signer.waitUntilExit()
        return signer.terminationStatus == 0 ? url : nil
    }

    // MARK: - Helpers

    private static func waitForAudioApp(matching needle: String, timeout: TimeInterval) -> AudioApp? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            AudioProcessCatalog.invalidateIdentityCache()
            if let match = AudioProcessCatalog.audioApps().first(where: { $0.id.contains(needle) }) {
                return match
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return nil
    }

    /// Writes a steady sine tone to a temp file.
    ///
    /// The signal has to outlive the whole measurement in a *single* process. Looping a
    /// short system sound does not work: each `afplay` invocation exits and the next gets
    /// a new PID, so a tap bound to the first process object goes silent after one play.
    private static func makeToneFile(seconds: Double,
                                     amplitude: Float,
                                     frequency: Float = 440,
                                     name: String = "tone") -> URL? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tomatojuice-selftest-\(name).wav")
        try? FileManager.default.removeItem(at: url)

        let sampleRate = 44_100.0
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: sampleRate,
                                         channels: 1,
                                         interleaved: false) else { return nil }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]

        let frameCount = AVAudioFrameCount(sampleRate * seconds)
        guard let file = try? AVAudioFile(forWriting: url, settings: settings),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let samples = buffer.floatChannelData?[0] else { return nil }

        buffer.frameLength = frameCount
        for frame in 0..<Int(frameCount) {
            samples[frame] = amplitude * sinf(2 * .pi * frequency * Float(frame) / Float(sampleRate))
        }

        guard (try? file.write(from: buffer)) != nil else { return nil }
        return url
    }

    private static func startPlayback(of url: URL, using player: URL? = nil) -> Process {
        let process = Process()
        process.executableURL = player ?? URL(fileURLWithPath: "/usr/bin/afplay")
        process.arguments = [url.path]
        try? process.run()
        return process
    }

    private static func stop(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
    }

    private static func fail(_ message: String) -> Never {
        log("FAIL — \(message)")
        exit(1)
    }
}
