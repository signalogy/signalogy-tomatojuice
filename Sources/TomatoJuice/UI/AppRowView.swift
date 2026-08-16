import SwiftUI

struct AppRowView: View {
    let app: AudioApp

    @EnvironmentObject private var store: Store
    @EnvironmentObject private var engine: RoutingEngine

    private var rule: AppRule { store.rule(for: app) }
    private var selectedDevice: AudioOutputDevice? { engine.device(uid: rule.deviceUID) }
    private var deviceIsMissing: Bool { rule.deviceUID != nil && selectedDevice == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                icon
                Text(app.name)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                muteButton
                deviceMenu
            }

            HStack(spacing: 8) {
                Slider(value: volumeBinding, in: 0...store.maxVolume)
                    .controlSize(.mini)
                    .disabled(rule.isMuted)
                Text("\(Int((rule.volume * 100).rounded()))%")
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(rule.volume > 1.0 ? .orange : .secondary)
                    .frame(width: 34, alignment: .trailing)
            }
            .padding(.leading, 30)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .opacity(rule.isMuted ? 0.55 : 1)
    }

    // MARK: - Pieces

    @ViewBuilder
    private var icon: some View {
        if let image = app.icon {
            Image(nsImage: image)
                .resizable()
                .frame(width: 22, height: 22)
        } else {
            Image(systemName: "app.dashed")
                .frame(width: 22, height: 22)
                .foregroundStyle(.secondary)
        }
    }

    private var muteButton: some View {
        Button {
            var updated = rule
            updated.displayName = app.name
            updated.isMuted.toggle()
            store.update(updated)
        } label: {
            Image(systemName: rule.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: 10))
                .frame(width: 18, height: 16)
                .foregroundStyle(rule.isMuted ? .red : .secondary)
        }
        .buttonStyle(.borderless)
        .help(rule.isMuted ? "Unmute \(app.name)" : "Mute \(app.name)")
    }

    private var deviceMenu: some View {
        Menu {
            Button {
                setDevice(nil)
            } label: {
                Label(defaultDeviceLabel, systemImage: rule.deviceUID == nil ? "checkmark" : "speaker.wave.2")
            }

            Divider()

            ForEach(engine.devices) { device in
                Button {
                    setDevice(device.uid)
                } label: {
                    Label(device.hasHighLatency ? "\(device.name) — delayed" : device.name,
                          systemImage: rule.deviceUID == device.uid ? "checkmark" : device.symbolName)
                }
            }

            // Devices seen before but absent now. Choosing one arms the rule: the route
            // attaches by UID as soon as the device comes back.
            if !engine.offlineDevices.isEmpty {
                Section("Not connected") {
                    ForEach(engine.offlineDevices) { known in
                        Button {
                            setDevice(known.uid)
                        } label: {
                            Label(known.name,
                                  systemImage: rule.deviceUID == known.uid ? "checkmark" : known.symbolName)
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: deviceSymbol).font(.system(size: 9))
                Text(deviceLabel)
                    .font(.system(size: 10))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .foregroundStyle(deviceTint)
            // Menu overrides foregroundStyle on its label, so colour alone cannot signal
            // "this device is not here". Dimming survives the menu's own styling.
            .opacity(deviceIsMissing ? 0.5 : 1)
        }
        .menuStyle(.borderlessButton)
        .frame(maxWidth: 148, alignment: .trailing)
        .help(deviceHelp)
    }

    // MARK: - Labels

    private var defaultDeviceLabel: String {
        if let name = engine.defaultDevice?.name { return "System Default (\(name))" }
        return "System Default"
    }

    /// A rule can name a device that is not here yet. Show its remembered name rather than
    /// a bare "Unavailable", so the row still says where the audio is meant to go.
    private var deviceLabel: String {
        if let selectedDevice { return selectedDevice.name }
        if deviceIsMissing { return engine.knownDevice(uid: rule.deviceUID)?.name ?? "Unavailable" }
        return "System Default"
    }

    /// Following the system default still shows that device's icon, so the row says where
    /// the audio actually goes rather than repeating the mute button's speaker glyph.
    private var deviceSymbol: String {
        if deviceIsMissing {
            return engine.knownDevice(uid: rule.deviceUID)?.symbolName ?? "exclamationmark.triangle.fill"
        }
        return (selectedDevice ?? engine.defaultDevice)?.symbolName ?? "speaker.wave.2"
    }

    private var deviceTint: Color {
        if deviceIsMissing { return .orange }
        return selectedDevice == nil ? .secondary : .accentColor
    }

    private var deviceHelp: String {
        if deviceIsMissing {
            let name = engine.knownDevice(uid: rule.deviceUID)?.name ?? "That device"
            return "\(name) is not connected. \(app.name) stays on the system default and moves over automatically when it reappears."
        }
        if selectedDevice?.hasHighLatency == true {
            return "AirPlay buffers about two seconds ahead. Fine for music, but video will look out of sync."
        }
        return "Choose an output device for \(app.name)"
    }

    // MARK: - Bindings

    private func setDevice(_ uid: String?) {
        var updated = rule
        updated.displayName = app.name
        updated.deviceUID = uid
        store.update(updated)
    }

    private var volumeBinding: Binding<Float> {
        Binding(
            // Clamp: a rule saved at 150% must not sit outside the slider's range after
            // boost is switched back off.
            get: { min(rule.volume, store.maxVolume) },
            set: { newValue in
                var updated = rule
                updated.displayName = app.name
                // Snap to 100% so unity gain is easy to hit with a mouse.
                updated.volume = abs(newValue - 1.0) < 0.04 ? 1.0 : (newValue * 100).rounded() / 100
                store.update(updated)
            }
        )
    }
}
