import AppKit
import SwiftUI

private struct ContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct MenuBarContentView: View {
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var engine: RoutingEngine

    @State private var isNamingProfile = false
    @State private var draftProfileName = ""
    @FocusState private var profileNameFocused: Bool

    private let maxListHeight: CGFloat = 460
    @State private var measuredContentHeight: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            if engine.permissionState == .denied {
                permissionBanner
                Divider()
            }

            if isNamingProfile {
                profileNameField
                Divider()
            }

            contentList

            Divider()
            footer
        }
        .frame(width: 380)
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 6) {
            Image(nsImage: BrandIcon.menuBar(active: true))
                .renderingMode(.template)
                .foregroundStyle(Color(red: 0.85, green: 0.22, blue: 0.16))
            Text("TomatoJuice")
                .font(.system(size: 13, weight: .semibold))
            Spacer()
            profileMenu
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private var profileMenu: some View {
        Menu {
            if store.profiles.isEmpty {
                Text("No saved profiles yet")
            } else {
                Section("Load Profile") {
                    ForEach(store.profiles) { profile in
                        Button {
                            store.apply(profile)
                        } label: {
                            Label("\(profile.name)  (\(profile.rules.count) apps)",
                                  systemImage: store.activeProfileID == profile.id
                                      ? "checkmark"
                                      : "square.stack.3d.up")
                        }
                    }
                }
            }

            Divider()

            Section("Manage") {
                // Deliberately always enabled: a profile with no rules is meaningful — it
                // is the "put everything back to normal" preset. Requiring a rule first
                // made profiles look unavailable before you had ever made one.
                Button("Save Current Setup as Profile…") {
                    draftProfileName = ""
                    isNamingProfile = true
                    profileNameFocused = true
                }

                if let active = store.profiles.first(where: { $0.id == store.activeProfileID }) {
                    Button("Update “\(active.name)” with Current Setup") { store.overwrite(active) }
                }

                if !store.profiles.isEmpty {
                    Menu("Delete Profile") {
                        ForEach(store.profiles) { profile in
                            Button(profile.name) { store.delete(profile) }
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "square.stack.3d.up")
                Text(activeProfileName).lineLimit(1)
            }
            .font(.system(size: 11))
        }
        .menuStyle(.borderlessButton)
        .frame(maxWidth: 190, alignment: .trailing)
        .help("Load, save and manage routing profiles")
    }

    /// Shows the loaded profile's name, or a count so saved profiles are discoverable
    /// without opening the menu.
    private var activeProfileName: String {
        if let active = store.profiles.first(where: { $0.id == store.activeProfileID }) {
            return active.name
        }
        return store.profiles.isEmpty ? "Profiles" : "Profiles (\(store.profiles.count))"
    }

    private var profileNameField: some View {
        HStack(spacing: 6) {
            TextField("Profile name", text: $draftProfileName)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .focused($profileNameFocused)
                .onSubmit(commitProfile)
            Button("Save", action: commitProfile)
                .controlSize(.small)
                .disabled(draftProfileName.trimmingCharacters(in: .whitespaces).isEmpty)
            Button("Cancel") { isNamingProfile = false }
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private func commitProfile() {
        store.saveCurrentAsProfile(named: draftProfileName)
        isNamingProfile = false
    }

    // MARK: - Permission

    private var permissionBanner: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text("Microphone permission needed")
                    .font(.system(size: 11, weight: .semibold))
                Text("Routing app audio uses a Core Audio tap, which macOS gates behind the Microphone permission. Without it every tap returns silence.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Open System Settings") {
                    let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
                    NSWorkspace.shared.open(url)
                }
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - Sections

    private var playing: [AudioApp] { engine.playingApps }
    private var idle: [AudioApp] { engine.idleApps }

    /// A ScrollView has no intrinsic height. Inside a MenuBarExtra window, which sizes
    /// itself to fit its content, that makes it collapse to nothing.
    ///
    /// The height is measured from the laid-out content rather than estimated from a row
    /// count: rows are not uniform (placeholders and devices without a volume slider are
    /// shorter), and estimating left dead space at the bottom. A plain VStack is used so
    /// every row is laid out and the measurement is truthful.
    private var listHeight: CGFloat {
        min(max(measuredContentHeight, 60), maxListHeight)
    }

    private var contentList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Section {
                    if playing.isEmpty {
                        emptyPlayingRow
                    } else {
                        rows(for: playing)
                    }
                } header: {
                    sectionHeader("Playing", count: playing.count)
                }

                Section {
                    if store.applicationsExpanded {
                        if idle.isEmpty {
                            placeholder("No other audio apps")
                        } else {
                            rows(for: idle)
                        }
                    }
                } header: {
                    collapsibleHeader("Applications",
                                      count: idle.count,
                                      isExpanded: $store.applicationsExpanded)
                }

                Section {
                    if store.outputsExpanded {
                        ForEach(Array(engine.devices.enumerated()), id: \.element.id) { index, device in
                            if index > 0 { Divider().padding(.leading, 44) }
                            OutputDeviceRowView(device: device)
                        }
                        ForEach(engine.offlineDevices) { device in
                            Divider().padding(.leading, 44)
                            OfflineDeviceRowView(device: device)
                        }
                        if !engine.devices.contains(where: \.isAirPlay) { airPlayHint }
                    }
                } header: {
                    collapsibleHeader("Outputs",
                                      count: engine.devices.count + engine.offlineDevices.count,
                                      isExpanded: $store.outputsExpanded)
                }
            }
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(key: ContentHeightKey.self, value: proxy.size.height)
                }
            )
        }
        .frame(height: listHeight)
        .onPreferenceChange(ContentHeightKey.self) { measuredContentHeight = $0 }
    }

    /// AirPlay endpoints are absent from the Core Audio device list unless they are the
    /// active output, so an empty-looking list is expected rather than a bug. Say so.
    private var airPlayHint: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "airplayaudio")
                .font(.system(size: 10))
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text("AirPlay receivers appear here only while macOS holds a live connection to them.")
                    .font(.system(size: 10))
                    .fixedSize(horizontal: false, vertical: true)
                Button("Connect one in Sound Settings") {
                    let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension")!
                    NSWorkspace.shared.open(url)
                }
                .buttonStyle(.borderless)
                .font(.system(size: 10))
            }
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var emptyPlayingRow: some View {
        placeholder("Nothing is playing right now")
    }

    private func placeholder(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 14)
    }

    private func rows(for apps: [AudioApp]) -> some View {
        ForEach(Array(apps.enumerated()), id: \.element.id) { index, app in
            if index > 0 { Divider().padding(.leading, 44) }
            AppRowView(app: app)
        }
    }

    private func sectionHeader(_ title: String, count: Int? = nil) -> some View {
        HStack(spacing: 5) {
            Text(title.uppercased())
                .font(.system(size: 9, weight: .semibold))
            if let count, count > 0 {
                Text("\(count)")
                    .font(.system(size: 9).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            Spacer()
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 3)
        .background(.regularMaterial)
    }

    private func collapsibleHeader(_ title: String,
                                   count: Int,
                                   isExpanded: Binding<Bool>) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) { isExpanded.wrappedValue.toggle() }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .rotationEffect(.degrees(isExpanded.wrappedValue ? 90 : 0))
                Text(title.uppercased())
                    .font(.system(size: 9, weight: .semibold))
                Text("\(count)")
                    .font(.system(size: 9).monospacedDigit())
                    .foregroundStyle(.tertiary)
                Spacer()
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 3)
            .contentShape(Rectangle())
            .background(.regularMaterial)
        }
        .buttonStyle(.plain)
        .help(isExpanded.wrappedValue ? "Hide \(title.lowercased())" : "Show \(title.lowercased())")
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 6) {
            Menu {
                Toggle("Show Background Apps", isOn: $store.showBackgroundProcesses)
                Toggle("Allow Volume Boost to 200%", isOn: $store.allowBoost)
                Button("Reset All Routing") { store.resetAll() }
                    .disabled(store.rules.isEmpty)
            } label: {
                Image(systemName: "gearshape").font(.system(size: 11))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 24)

            if let error = engine.lastErrorMessage {
                Text(error)
                    .font(.system(size: 9))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            Button("Quit") { NSApp.terminate(nil) }
                .buttonStyle(.borderless)
                .font(.system(size: 11))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }
}
