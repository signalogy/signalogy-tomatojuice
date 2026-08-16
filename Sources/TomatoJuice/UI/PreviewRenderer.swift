import AppKit
import SwiftUI

/// Renders the popover offscreen to a PNG (`--preview`).
///
/// The menu bar popover cannot be opened from a script, so this is the only way to check
/// the layout without a human clicking. It exists because the app list once collapsed to
/// zero height inside `MenuBarExtra` and nothing in the build caught it.
@MainActor
enum PreviewRenderer {

    static func render(to path: String) {
        let services = AppServices.shared
        services.engine.start()

        // Let the catalog populate before drawing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            let content = MenuBarContentView()
                .environmentObject(services.store)
                .environmentObject(services.engine)

            let hosting = NSHostingView(rootView: content)
            hosting.frame = NSRect(origin: .zero, size: hosting.fittingSize)

            let window = NSWindow(
                contentRect: hosting.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.contentView = hosting
            window.layoutIfNeeded()
            hosting.layoutSubtreeIfNeeded()

            let size = hosting.fittingSize
            hosting.frame = NSRect(origin: .zero, size: size)
            hosting.layoutSubtreeIfNeeded()

            guard size.width > 0, size.height > 0,
                  let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
                print("preview: nothing to draw (size \(size))")
                exit(1)
            }
            hosting.cacheDisplay(in: hosting.bounds, to: rep)

            guard let data = rep.representation(using: .png, properties: [:]) else {
                print("preview: could not encode PNG")
                exit(1)
            }
            try? data.write(to: URL(fileURLWithPath: path))
            print("preview: wrote \(path)  size=\(Int(size.width))x\(Int(size.height))")
            exit(0)
        }
    }
}
