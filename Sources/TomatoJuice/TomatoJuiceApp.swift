import AppKit
import SwiftUI

/// Process-wide singletons. The Core Audio objects they own outlive any single view,
/// and the app delegate needs to reach them at termination to tear them down.
@MainActor
final class AppServices {
    static let shared = AppServices()

    let store: Store
    let engine: RoutingEngine

    private init() {
        let store = Store()
        self.store = store
        self.engine = RoutingEngine(store: store)
    }
}

@main
struct TomatoJuiceApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = AppServices.shared.store
    @StateObject private var engine = AppServices.shared.engine

    var body: some Scene {
        MenuBarExtra {
            MenuBarContentView()
                .environmentObject(store)
                .environmentObject(engine)
        } label: {
            // Glass fills when at least one app is being routed or muted.
            Image(nsImage: BrandIcon.menuBar(active: !store.rules.isEmpty))
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Creating a process tap can raise a Microphone permission prompt, and coreaudiod
        // does not reply until it is answered. Nothing that talks to Core Audio may run
        // before the app has an event loop, or it deadlocks waiting on a prompt it cannot
        // draw — hence starting here, and off the main thread for the self-test.
        if CommandLine.arguments.contains("--selftest") {
            DispatchQueue.global().async { Diagnostics.runSelfTest() }
            return
        }
        if CommandLine.arguments.contains("--dump") {
            DispatchQueue.global().async { Diagnostics.dumpMenuContents() }
            return
        }
        if let arg = CommandLine.arguments.first(where: { $0.hasPrefix("--preview=") }) {
            MainActor.assumeIsolated {
                PreviewRenderer.render(to: String(arg.dropFirst("--preview=".count)))
            }
            return
        }
        MainActor.assumeIsolated { AppServices.shared.engine.start() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Taps and aggregate devices are system-wide objects; leaving a muted tap behind
        // would keep the tapped app silent after TomatoJuice quits.
        MainActor.assumeIsolated {
            AppServices.shared.engine.shutdown()
        }
    }
}
