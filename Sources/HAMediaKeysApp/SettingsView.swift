import HAMediaKeysCore
import SwiftUI

struct SettingsView: View {
    @ObservedObject var controller: SettingsController
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            statusCard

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

            VStack(alignment: .leading, spacing: 8) {
                Toggle("Launch at Login", isOn: Binding(
                    get: { controller.launchAtLogin },
                    set: { controller.setLaunchAtLogin($0) }
                ))

                if let loginError = controller.launchAtLoginError {
                    Text(loginError)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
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
                Text("Sets what the Rewind / Fast-Forward media keys (F7 / F9) do for each player.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                VStack(spacing: 6) {
                    ForEach(controller.players) { player in
                        playerRow(player)
                    }
                }
            }
        }
    }

    private func playerRow(_ player: PlayerConfig) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(controller.friendlyName(for: player.entityId))
                    .font(.subheadline)
                    .lineLimit(1)
                if controller.friendlyName(for: player.entityId) != player.entityId {
                    Text(player.entityId)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()

            Picker("", selection: Binding(
                get: { player.navMode },
                set: { controller.updateNavMode(for: player.entityId, navMode: $0) }
            )) {
                Text("Seek").tag("seek_relative")
                Text("Track Skip").tag("track_skip")
                Text("FF / Rewind").tag("fast_forward_rewind")
            }
            .labelsHidden()
            .frame(width: 112)
            .help("Action for the Rewind / Fast-Forward (F7 / F9) media keys")

            if player.navMode == "seek_relative" {
                HStack(spacing: 2) {
                    TextField(
                        "10",
                        value: Binding(
                            get: { Int(player.seekStep) },
                            set: { controller.updateSeekStep(for: player.entityId, seekStep: Double($0)) }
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

            Button {
                controller.removePlayer(player.entityId)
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
        guard let status = controller.helperStatus else {
            return controller.helperRunning ? .orange : .gray
        }
        switch status.state {
        case "connected": return .green
        case "connecting": return .orange
        case "error": return .red
        default: return .gray
        }
    }

    private var statusHeadline: String {
        guard let status = controller.helperStatus else {
            if !controller.isConfigured { return "Not configured" }
            return controller.helperRunning ? "Connecting to Home Assistant…" : "Helper stopped"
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
