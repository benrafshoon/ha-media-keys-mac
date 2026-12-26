import HAMediaKeysCore
import SwiftUI

struct SettingsView: View {
    @ObservedObject var controller: SettingsController
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            statusCard

            if let agentError = controller.agentError {
                Text(agentError)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("Home Assistant")
                    .font(.headline)

                VStack(alignment: .leading, spacing: 4) {
                    Text("URL")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("https://homeassistant.local:8123", text: $controller.baseURL)
                        .textFieldStyle(.roundedBorder)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Long-Lived Access Token")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    SecureField(
                        controller.hasSavedToken ? "Saved in Keychain, enter new token to change" : "Paste token from HA Profile → Security",
                        text: $controller.tokenInput
                    )
                    .textFieldStyle(.roundedBorder)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Now Playing Click URL (Optional)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        TextField("web+homeassistant://dashboard-tv or https://…", text: $controller.dashboardURL)
                            .textFieldStyle(.roundedBorder)
                        Button("Open URL") {
                            controller.openDashboardURL()
                        }
                        .disabled(
                            controller.dashboardURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                                controller.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )
                    }
                }
            }

            Divider()

            mediaPlayersSection

            Divider()

            HStack(spacing: 8) {
                Text("Rewind / Fast-Forward (F7 / F9)")
                    .font(.subheadline)
                Spacer()
                Picker("", selection: Binding(
                    get: { controller.navigationBehavior.mode },
                    set: { controller.setNavigationMode($0) }
                )) {
                    Text("Seek").tag(NavigationMode.seekRelative)
                    Text("Track Skip").tag(NavigationMode.trackSkip)
                    Text("FF / Rewind").tag(NavigationMode.fastForwardRewind)
                }
                .labelsHidden()
                .frame(width: 112)

                if controller.navigationBehavior.mode == .seekRelative {
                    HStack(spacing: 2) {
                        TextField(
                            "10",
                            value: Binding(
                                get: { Int(controller.navigationBehavior.seekStep) },
                                set: { controller.setSeekStep(Double($0)) }
                            ),
                            format: .number
                        )
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 42)
                        Text("s")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(minHeight: 24)
            .help("Action for the Rewind / Fast-Forward (F7 / F9) media keys across all media players")

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Toggle("Ignore Bluetooth headphone controls", isOn: Binding(
                    get: { controller.remoteCommandFilter.ignoreBluetoothControls },
                    set: { controller.setRemoteCommandFilter(\.ignoreBluetoothControls, to: $0) }
                ))
                .help("Ignore play/pause and skip commands from Bluetooth headphones (including AirPods stem pinches)")

                Toggle("Ignore AirPods automatic ear detection", isOn: Binding(
                    get: { controller.remoteCommandFilter.ignoreAirPodsEarDetection },
                    set: { controller.setRemoteCommandFilter(\.ignoreAirPodsEarDetection, to: $0) }
                ))
                .help("Ignore automatic pause/resume when removing or inserting AirPods")
            }

            HStack {
                Button(controller.isTestingSave ? "Connecting…" : "Save & Connect") {
                    controller.saveAndConnect()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!controller.canSave)

                if let ok = controller.saveStatusMessage {
                    Text(ok)
                        .font(.caption)
                        .foregroundStyle(.green)
                } else if let err = controller.saveErrorMessage {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }

                Spacer()
            }

            Text("Closing this window leaves the background helper running. Open HA Media Keys from /Applications or Spotlight (or Option-click Now Playing) to return here.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button("Quit HA Media Keys", role: .destructive) {
                    controller.quitAll()
                }
                Spacer()
                Button("Close") {
                    onClose()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 500)
    }

    private var mediaPlayersSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Media Players")
                    .font(.headline)
                Spacer()
                if controller.isLoadingPlayers {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Menu("Add Player") {
                        if controller.unconfiguredPlayers.isEmpty {
                            Text(controller.availablePlayers.isEmpty
                                ? "Save & Connect first to load players"
                                : "All media players added")
                        } else {
                            ForEach(controller.unconfiguredPlayers) { candidate in
                                Button("\(candidate.friendlyName) (\(candidate.entityId))") {
                                    controller.addPlayer(candidate.entityId)
                                }
                            }
                        }
                    }
                    .fixedSize()
                }
            }

            if controller.players.isEmpty {
                Text("No media players selected. Click Add Player after connecting.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 6) {
                    ForEach(controller.players, id: \.self) { entityId in
                        playerRow(entityId)
                    }
                }
            }
        }
    }

    private func playerRow(_ entityId: String) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(controller.friendlyName(for: entityId))
                    .font(.subheadline)
                    .lineLimit(1)
                if controller.friendlyName(for: entityId) != entityId {
                    Text(entityId)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()

            Button {
                controller.removePlayer(entityId)
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .help("Remove player")
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(6)
    }

    private var statusCard: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(statusColor)
                .frame(width: 10, height: 10)

            VStack(alignment: .leading, spacing: 2) {
                Text(statusHeadline)
                    .font(.subheadline.weight(.medium))
                if let status = controller.helperStatus,
                   let player = status.activePlayerName,
                   let title = status.activeMediaTitle,
                   let playback = status.activePlaybackState {
                    Text("\(player) (\(playback)) — \(title)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(8)
    }

    private var statusColor: Color {
        guard let status = controller.helperStatus else { return .gray }
        switch status.state {
        case "connected": return .green
        case "connecting": return .orange
        case "error": return .red
        default: return .gray
        }
    }

    private var statusHeadline: String {
        guard let status = controller.helperStatus else {
            return controller.isConfigured ? "Helper stopped" : "Not configured"
        }
        switch status.state {
        case "connected":
            let count = status.entityCount
            return "Connected — \(count) configured \(count == 1 ? "player" : "players")"
        case "connecting":
            return "Connecting to Home Assistant…"
        case "error":
            return "Error: \(status.errorMessage ?? "Connection failed")"
        default:
            return controller.isConfigured ? "Disconnected" : "Not configured"
        }
    }
}
