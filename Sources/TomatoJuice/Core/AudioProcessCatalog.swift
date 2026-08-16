import AppKit
import CoreAudio
import Darwin
import Foundation

/// One user-facing application, which may be backed by several Core Audio process objects.
///
/// Chrome is the motivating case: the browser process and every helper process each get
/// their own Core Audio process object, but the user thinks of them as one app.
struct AudioApp: Identifiable, Hashable {
    /// Stable across launches — used as the persistence key for routing rules.
    let id: String
    let name: String
    let bundleURL: URL?
    var processObjectIDs: [AudioObjectID]
    var pids: [pid_t]
    var isPlaying: Bool
    /// True when at least one backing process is a normal, user-facing app.
    var isForegroundApp: Bool

    var icon: NSImage? {
        guard let bundleURL else { return nil }
        return NSWorkspace.shared.icon(forFile: bundleURL.path)
    }
}

enum AudioProcessCatalog {

    // MARK: - Enumeration

    static func audioApps() -> [AudioApp] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let objectIDs = caArray(system, caAddress(kAudioHardwarePropertyProcessObjectList), as: AudioObjectID.self)
        let ownPID = ProcessInfo.processInfo.processIdentifier

        var grouped: [String: AudioApp] = [:]

        for objectID in objectIDs {
            guard let pid = caScalar(objectID, caAddress(kAudioProcessPropertyPID), as: pid_t.self),
                  pid > 0, pid != ownPID else { continue }

            guard let identity = resolveIdentity(pid: pid, objectID: objectID) else { continue }

            let isPlaying = (caScalar(objectID, caAddress(kAudioProcessPropertyIsRunningOutput), as: UInt32.self) ?? 0) != 0
            let isForeground = NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular

            if var existing = grouped[identity.id] {
                existing.processObjectIDs.append(objectID)
                existing.pids.append(pid)
                existing.isPlaying = existing.isPlaying || isPlaying
                existing.isForegroundApp = existing.isForegroundApp || isForeground
                grouped[identity.id] = existing
            } else {
                grouped[identity.id] = AudioApp(
                    id: identity.id,
                    name: identity.name,
                    bundleURL: identity.bundleURL,
                    processObjectIDs: [objectID],
                    pids: [pid],
                    isPlaying: isPlaying,
                    isForegroundApp: isForeground
                )
            }
        }

        return grouped.values.sorted { lhs, rhs in
            if lhs.isPlaying != rhs.isPlaying { return lhs.isPlaying }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    // MARK: - Identity resolution

    private struct Identity {
        let id: String
        let name: String
        let bundleURL: URL?
    }

    /// Resolving identity touches LaunchServices and the filesystem, which is far too
    /// slow to redo on every playback poll. Cleared whenever the process list changes.
    private static var identityCache: [pid_t: Identity] = [:]

    static func invalidateIdentityCache() {
        identityCache.removeAll()
    }

    /// Works out which user-facing app a Core Audio process belongs to.
    ///
    /// Three signals are needed, because no single one covers every case:
    ///  - `NSRunningApplication` knows about main app processes but not most helpers.
    ///  - Path-walking to the outermost `.app` catches helpers, but misses processes
    ///    launched from a translocated/`code_sign_clone` path (Chrome's browser process).
    ///  - Stripping a `.helper*` bundle-ID suffix catches the rest.
    private static func resolveIdentity(pid: pid_t, objectID: AudioObjectID) -> Identity? {
        if let cached = identityCache[pid] { return cached }
        guard let identity = computeIdentity(pid: pid, objectID: objectID) else { return nil }
        identityCache[pid] = identity
        return identity
    }

    private static func computeIdentity(pid: pid_t, objectID: AudioObjectID) -> Identity? {
        let runningApp = NSRunningApplication(processIdentifier: pid)
        let processBundleID = caString(objectID, caAddress(kAudioProcessPropertyBundleID))
        let executablePath = executablePath(for: pid)

        // Candidate bundle identifiers, best first.
        let candidates = [runningApp?.bundleIdentifier, processBundleID]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .map(normalizedBundleID)

        // A canonical on-disk bundle for a known identifier beats any runtime path,
        // which may point into a translocated clone.
        for candidate in candidates {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: candidate) {
                return Identity(id: candidate, name: displayName(for: url), bundleURL: url)
            }
        }

        // Fall back to the outermost .app enclosing the executable.
        if let path = executablePath, let appURL = outermostAppBundle(in: path) {
            let bundleID = Bundle(url: appURL)?.bundleIdentifier ?? appURL.path
            return Identity(id: normalizedBundleID(bundleID), name: displayName(for: appURL), bundleURL: appURL)
        }

        // Bundled identifier with no locatable bundle (rare) — still routable, just iconless.
        if let candidate = candidates.first {
            return Identity(id: candidate, name: runningApp?.localizedName ?? candidate, bundleURL: nil)
        }

        // Unbundled daemon or CLI tool.
        if let path = executablePath {
            return Identity(id: path, name: (path as NSString).lastPathComponent, bundleURL: nil)
        }

        return nil
    }

    /// `com.google.Chrome.helper.renderer` -> `com.google.Chrome`
    private static func normalizedBundleID(_ bundleID: String) -> String {
        guard let range = bundleID.range(of: ".helper", options: [.caseInsensitive]) else { return bundleID }
        let base = String(bundleID[bundleID.startIndex..<range.lowerBound])
        return base.isEmpty ? bundleID : base
    }

    /// The *outermost* `.app` in a path, so a Chrome helper resolves to Chrome itself
    /// rather than to `Google Chrome Helper.app`.
    private static func outermostAppBundle(in path: String) -> URL? {
        var accumulated: [String] = []
        for component in path.components(separatedBy: "/") {
            accumulated.append(component)
            if component.hasSuffix(".app") {
                return URL(fileURLWithPath: accumulated.joined(separator: "/"))
            }
        }
        return nil
    }

    private static func executablePath(for pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    private static func displayName(for bundleURL: URL) -> String {
        if let info = Bundle(url: bundleURL)?.infoDictionary,
           let name = (info["CFBundleDisplayName"] ?? info["CFBundleName"]) as? String,
           !name.isEmpty {
            return name
        }
        return bundleURL.deletingPathExtension().lastPathComponent
    }
}
