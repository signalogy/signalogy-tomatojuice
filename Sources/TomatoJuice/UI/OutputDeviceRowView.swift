import SwiftUI

/// One output device: its hardware volume, and whether it is the current system output.
struct OutputDeviceRowView: View {
    let device: AudioOutputDevice

    @EnvironmentObject private var engine: RoutingEngine

    private var isCurrent: Bool { device.uid == engine.defaultDeviceUID }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: device.symbolName)
                    .font(.system(size: 12))
                    .frame(width: 22)
                    .foregroundStyle(isCurrent ? Color.accentColor : .secondary)

                Text(device.name)
                    .font(.system(size: 12, weight: isCurrent ? .semibold : .regular))
                    .lineLimit(1)
                    .truncationMode(.tail)

                if device.hasHighLatency {
                    Text("delayed")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 4)

                if isCurrent {
                    Label("System Default", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                } else {
                    Button("Use") { engine.setDefaultOutputDevice(device) }
                        .buttonStyle(.borderless)
                        .font(.system(size: 10))
                        .help("Make \(device.name) the system output")
                }
            }

            HStack(spacing: 8) {
                if let volume = engine.volume(for: device), device.hasVolumeControl {
                    Slider(
                        value: Binding(
                            get: { volume },
                            set: { engine.setVolume($0, for: device) }
                        ),
                        in: 0...1
                    )
                    .controlSize(.mini)
                    Text("\(Int((volume * 100).rounded()))%")
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 34, alignment: .trailing)
                } else {
                    // HDMI displays and virtual devices usually have no software volume.
                    Text("No hardware volume control")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                    Spacer()
                }
            }
            .padding(.leading, 30)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(isCurrent ? Color.accentColor.opacity(0.07) : .clear)
    }
}

/// A device TomatoJuice has seen before that is not connected right now. It stays listed so
/// it can still be chosen for an app; the route attaches by UID when it returns.
struct OfflineDeviceRowView: View {
    let device: KnownDevice

    @EnvironmentObject private var store: Store

    private var appsWaiting: [AppRule] {
        store.rules.values.filter { $0.deviceUID == device.uid }
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: device.symbolName)
                .font(.system(size: 12))
                .frame(width: 22)
                .foregroundStyle(.tertiary)

            VStack(alignment: .leading, spacing: 1) {
                Text(device.name)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text(waitingDescription)
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button("Forget") { store.forgetDevice(uid: device.uid) }
                .buttonStyle(.borderless)
                .font(.system(size: 10))
                .help("Stop offering \(device.name) and clear any rule using it")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private var waitingDescription: String {
        let waiting = appsWaiting
        switch waiting.count {
        case 0: return device.isAirPlay ? "Not connected — select it as system output to use it" : "Not connected"
        case 1: return "Not connected — \(waiting[0].displayName) is waiting for it"
        default: return "Not connected — \(waiting.count) apps waiting for it"
        }
    }
}
