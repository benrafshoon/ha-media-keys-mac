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
    @Published var players: [PlayerConfig]
    @Published var availablePlayers: [AvailableMediaPlayer] = []
    @Published var isLoadingPlayers = false

    @Published var launchAtLogin: Bool
    @Published var launchAtLoginError: String?

    @Published var helperStatus: HelperStatus?
    @Published var helperRunning: Bool = false

    @Published var isTestingSave = false
    @Published var saveStatusMessage: String?
    @Published var saveErrorMessage: String?

    private let configStore: ConfigStore
    private let loginItemService = SMAppService.loginItem(identifier: AppIdentifiers.helperBundleId)
    private var statusObserver: NSObjectProtocol?

    var isConfigured: Bool {
        !baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && hasSavedToken
    }

    var canSave: Bool {
        !isTestingSave &&
            !baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            (hasSavedToken || !tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var unconfiguredPlayers: [AvailableMediaPlayer] {
        let configuredIds = Set(players.map(\.entityId))
        return availablePlayers.filter { !configuredIds.contains($0.entityId) }
    }

    init(configStore: ConfigStore = ConfigStore()) {
        self.configStore = configStore

        // Never read Keychain from the Settings UI process; only HAMediaKeysHelper touches Keychain.
        let stored = configStore.loadNonSecret()
        self.baseURL = stored.baseURL
        self.dashboardURL = stored.dashboardURL
        self.hasSavedToken = stored.hasSavedToken
        self.players = stored.players
        self.launchAtLogin = loginItemService.status == .enabled

        installStatusObserver()
        refreshHelperState()
    }

    func shutdown() {
        if let statusObserver {
            DistributedNotificationCenter.default().removeObserver(statusObserver)
            self.statusObserver = nil
        }
    }

    func onSettingsOpened() {
        launchAtLogin = loginItemService.status == .enabled
        if !baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ensureHelperRunning()
        }
        refreshHelperState()
        requestHelperStatus()
        if isConfigured {
            refreshAvailablePlayers()
        }
    }

    func friendlyName(for entityId: String) -> String {
        availablePlayers.first(where: { $0.entityId == entityId })?.friendlyName ?? entityId
    }

    func addPlayer(_ entityId: String) {
        guard !players.contains(where: { $0.entityId == entityId }) else { return }
        players.append(PlayerConfig(entityId: entityId))
        saveStatusMessage = nil
    }

    func removePlayer(_ entityId: String) {
        players.removeAll { $0.entityId == entityId }
        saveStatusMessage = nil
    }

    func updateNavMode(for entityId: String, navMode: String) {
        guard let idx = players.firstIndex(where: { $0.entityId == entityId }) else { return }
        players[idx].navMode = navMode
        saveStatusMessage = nil
    }

    func updateSeekStep(for entityId: String, seekStep: Double) {
        guard let idx = players.firstIndex(where: { $0.entityId == entityId }) else { return }
        players[idx].seekStep = max(1, seekStep)
        saveStatusMessage = nil
    }

    func refreshAvailablePlayers() {
        guard !isLoadingPlayers else { return }
        isLoadingPlayers = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isLoadingPlayers = false }
            do {
                try await self.ensureHelperSocketReady()
                let response = try await HelperIPCClient.send(.listPlayers)
                if response.ok, let list = response.availablePlayers {
                    self.availablePlayers = list
                }
            } catch {
                // Ignore silent background refresh errors when unconfigured.
            }
        }
    }

    func setLaunchAtLogin(_ newValue: Bool) {
        launchAtLoginError = nil
        do {
            if newValue {
                try loginItemService.register()
            } else {
                try loginItemService.unregister()
            }
            launchAtLogin = loginItemService.status == .enabled
            if newValue && loginItemService.status == .requiresApproval {
                launchAtLoginError = "Approve HA Media Keys in System Settings → General → Login Items."
            }
        } catch {
            launchAtLogin = loginItemService.status == .enabled
            launchAtLoginError = "Launch at Login failed: \(error.localizedDescription)"
        }
    }

    func saveAndConnect() {
        let trimmedURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDashboard = dashboardURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedToken = tokenInput.trimmingCharacters(in: .whitespacesAndNewlines)

        saveStatusMessage = nil
        saveErrorMessage = nil
        isTestingSave = true

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isTestingSave = false }
            do {
                try await self.ensureHelperSocketReady()
                let request = HelperIPCRequest.saveAndConnect(
                    baseURL: trimmedURL,
                    dashboardURL: trimmedDashboard,
                    newToken: trimmedToken.isEmpty ? nil : trimmedToken,
                    players: self.players
                )
                let response = try await HelperIPCClient.send(request)
                if response.ok {
                    self.baseURL = trimmedURL
                    self.dashboardURL = trimmedDashboard
                    self.tokenInput = ""
                    self.hasSavedToken = true
                    if let list = response.availablePlayers {
                        self.availablePlayers = list
                    }
                    let count = self.players.count
                    self.saveStatusMessage = "Saved (\(count) \(count == 1 ? "player" : "players"))."
                    self.requestHelperStatus()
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
        postIPC(IPCNotification.quitHelper)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: AppIdentifiers.helperBundleId) {
                app.terminate()
            }
            NSApp.terminate(nil)
        }
    }

    // MARK: - Helper management & IPC

    private func isHelperRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: AppIdentifiers.helperBundleId).isEmpty
    }

    private func refreshHelperState() {
        helperRunning = isHelperRunning()
        if !helperRunning {
            helperStatus = nil
        }
    }

    private func launchHelperProcess() async throws {
        let url = Bundle.main.bundleURL.appendingPathComponent(AppIdentifiers.helperRelativePath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw HelperIPCError.socketUnavailable("Embedded helper app not found at \(url.path).")
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.hides = true
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
        refreshHelperState()
    }

    private func ensureHelperRunning() {
        if isHelperRunning() {
            helperRunning = true
            return
        }
        Task { @MainActor [weak self] in
            do {
                try await self?.launchHelperProcess()
                try? await Task.sleep(nanoseconds: 400_000_000)
                self?.requestHelperStatus()
            } catch {
                self?.saveErrorMessage = "Failed to start helper: \(error.localizedDescription)"
            }
        }
    }

    private func ensureHelperSocketReady() async throws {
        let sockPath = HelperSocketPath.socketPath()
        if !isHelperRunning() {
            try await launchHelperProcess()
        }

        let deadline = Date().addingTimeInterval(4.0)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: sockPath) && isHelperRunning() {
                return
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        if !FileManager.default.fileExists(atPath: sockPath) {
            throw HelperIPCError.socketUnavailable("Background helper did not become ready in time.")
        }
    }

    private func requestHelperStatus() {
        postIPC(IPCNotification.requestStatus)
    }

    private func postIPC(_ name: Notification.Name) {
        DistributedNotificationCenter.default().postNotificationName(
            name,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    private func installStatusObserver() {
        statusObserver = DistributedNotificationCenter.default().addObserver(
            forName: IPCNotification.statusUpdate,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let parsed = HelperStatus.from(userInfo: note.userInfo)
            Task { @MainActor [weak self] in
                guard let self, let parsed else { return }
                self.helperRunning = true
                self.helperStatus = parsed
                if parsed.hasSavedToken {
                    self.hasSavedToken = true
                }
            }
        }
    }
}
