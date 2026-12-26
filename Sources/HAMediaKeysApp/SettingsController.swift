import AppKit
import Foundation
import HAMediaKeysCore
import HAMediaKeysShared
import ServiceManagement

@MainActor
final class SettingsController: ObservableObject {
    @Published var baseURL: String
    @Published var dashboardURL: String
    @Published var tokenInput: String = ""
    @Published var hasSavedToken: Bool
    @Published var players: [String]
    @Published var availablePlayers: [AvailableMediaPlayer] = []
    @Published var isLoadingPlayers = false

    @Published var agentError: String?
    @Published var navigationBehavior: NavigationBehavior
    @Published var remoteCommandFilter: RemoteCommandFilter

    @Published var helperStatus: HelperStatus?

    @Published var isTestingSave = false
    @Published var saveStatusMessage: String?
    @Published var saveErrorMessage: String?

    private let configStore = ConfigStore()
    private let agentService = SMAppService.agent(plistName: AppIdentifiers.agentPlistName)
    private let xpcClient = HelperXPCClient()

    var isConfigured: Bool {
        !baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && hasSavedToken
    }

    var canSave: Bool {
        !isTestingSave &&
            !baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            (hasSavedToken || !tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var unconfiguredPlayers: [AvailableMediaPlayer] {
        let configuredIds = Set(players)
        return availablePlayers.filter { !configuredIds.contains($0.entityId) }
    }

    init() {
        // Never read Keychain from the Settings UI process; only HAMediaKeysHelper touches Keychain.
        let stored = configStore.loadNonSecret()
        self.baseURL = stored.baseURL
        self.dashboardURL = stored.dashboardURL
        self.hasSavedToken = stored.hasSavedToken
        self.players = stored.players
        self.navigationBehavior = configStore.loadNavigationBehavior()
        self.remoteCommandFilter = configStore.loadRemoteCommandFilter()

        xpcClient.onStatusUpdate = { [weak self] status in
            self?.applyHelperStatus(status)
        }
        xpcClient.onDisconnect = { [weak self] in
            self?.helperStatus = nil
        }
    }

    func shutdown() {
        xpcClient.invalidate()
    }

    func onSettingsOpened() {
        navigationBehavior = configStore.loadNavigationBehavior()
        remoteCommandFilter = configStore.loadRemoteCommandFilter()

        guard ensureAgentRegistered() else {
            helperStatus = nil
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            if let response = try? await self.xpcClient.send(.getStatus),
               let status = response.status {
                self.applyHelperStatus(status)
            }
        }
        if isConfigured {
            refreshAvailablePlayers()
        }
    }

    func friendlyName(for entityId: String) -> String {
        availablePlayers.first(where: { $0.entityId == entityId })?.friendlyName ?? entityId
    }

    func addPlayer(_ entityId: String) {
        guard !players.contains(entityId) else { return }
        players.append(entityId)
        saveStatusMessage = nil
    }

    func removePlayer(_ entityId: String) {
        players.removeAll { $0 == entityId }
        saveStatusMessage = nil
    }

    func refreshAvailablePlayers() {
        guard !isLoadingPlayers else { return }
        isLoadingPlayers = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isLoadingPlayers = false }
            do {
                let response = try await self.xpcClient.send(.listPlayers)
                if response.ok, let list = response.availablePlayers {
                    self.availablePlayers = list
                }
            } catch {
                // Ignore silent background refresh errors when unconfigured.
            }
        }
    }

    func setNavigationMode(_ mode: NavigationMode) {
        navigationBehavior.mode = mode
        saveNavigationPreferences()
    }

    func setSeekStep(_ seekStep: Double) {
        navigationBehavior.seekStep = max(1, seekStep)
        saveNavigationPreferences()
    }

    private func saveNavigationPreferences() {
        configStore.saveNavigationBehavior(navigationBehavior)
        notifyPreferencesChanged()
    }

    func setRemoteCommandFilter(
        _ keyPath: WritableKeyPath<RemoteCommandFilter, Bool>,
        to newValue: Bool
    ) {
        remoteCommandFilter[keyPath: keyPath] = newValue
        configStore.saveRemoteCommandFilter(remoteCommandFilter)
        notifyPreferencesChanged()
    }

    func saveAndConnect() {
        let trimmedURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDashboard = dashboardURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedToken = tokenInput.trimmingCharacters(in: .whitespacesAndNewlines)

        saveStatusMessage = nil
        saveErrorMessage = nil

        guard ensureAgentRegistered() else {
            saveErrorMessage = agentError ?? "Background agent is not enabled."
            return
        }

        isTestingSave = true

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isTestingSave = false }
            do {
                let request = HelperIPCRequest.saveAndConnect(
                    baseURL: trimmedURL,
                    dashboardURL: trimmedDashboard,
                    newToken: trimmedToken.isEmpty ? nil : trimmedToken,
                    players: self.players
                )
                let response = try await self.xpcClient.send(request)
                if response.ok {
                    self.baseURL = trimmedURL
                    self.dashboardURL = trimmedDashboard
                    self.tokenInput = ""
                    self.hasSavedToken = true
                    if let list = response.availablePlayers {
                        self.availablePlayers = list
                    }
                    if let status = response.status {
                        self.applyHelperStatus(status)
                    }
                    let count = self.players.count
                    self.saveStatusMessage = "Saved (\(count) \(count == 1 ? "player" : "players"))."
                } else {
                    self.saveErrorMessage = response.error ?? "Connection failed."
                }
            } catch {
                self.saveErrorMessage = error.localizedDescription
            }
        }
    }

    func openDashboardURL() {
        saveErrorMessage = nil
        guard let url = MediaKeysLogic.resolveDashboardURL(
            dashboardURL: dashboardURL,
            baseURL: baseURL
        ) else {
            saveErrorMessage = "Enter a valid URL first."
            return
        }
        NSWorkspace.shared.open(url)
    }

    func quitAll() {
        Task { @MainActor [weak self] in
            _ = try? await self?.xpcClient.send(.quit)
            self?.xpcClient.invalidate()
            NSApp.terminate(nil)
        }
    }

    // MARK: - Background agent & XPC

    @discardableResult
    private func ensureAgentRegistered() -> Bool {
        agentError = nil
        if agentService.status == .notRegistered {
            do {
                try agentService.register()
            } catch {
                agentError = "Failed to register background agent: \(error.localizedDescription)"
                return false
            }
        }
        if agentService.status == .requiresApproval {
            agentError = "Allow HA Media Keys in System Settings → General → Login Items & Extensions."
            return false
        }
        return agentService.status == .enabled
    }

    private func notifyPreferencesChanged() {
        Task { @MainActor [weak self] in
            _ = try? await self?.xpcClient.send(.reloadPreferences)
        }
    }

    private func applyHelperStatus(_ status: HelperStatus) {
        helperStatus = status
        if status.hasSavedToken {
            hasSavedToken = true
        }
    }
}
