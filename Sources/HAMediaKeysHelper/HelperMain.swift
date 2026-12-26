import AppKit
import Foundation
import HAMediaKeysCore
import HAMediaKeysShared

@main
@MainActor
final class HelperAppDelegate: NSObject, NSApplicationDelegate {
    private let configStore = ConfigStore()
    private let wsClient = HAWebSocketClient()
    private let nowPlaying = NowPlayingBridge()

    private var connectionState: ConnectionState = .disconnected
    private var activePlayerName: String?
    private var activeMediaTitle: String?
    private var activePlaybackState: String?
    private var currentBaseURL: String = ""
    private var currentPlayers: [PlayerConfig] = []
    private var cachedToken: String = ""

    private let launchedAt: TimeInterval = ProcessInfo.processInfo.systemUptime
    private var lastDashboardOpenAt: TimeInterval = 0

    private var workspaceObservers: [NSObjectProtocol] = []
    private var ipcObservers: [NSObjectProtocol] = []
    private var ipcServer: HelperIPCServer?

    static func main() {
        guard ensureSingleInstance() else { return }

        let app = NSApplication.shared
        let delegate = HelperAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    private static func ensureSingleInstance() -> Bool {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(
            withBundleIdentifier: AppIdentifiers.helperBundleId
        ).filter { $0.processIdentifier != selfPID }
        guard !others.isEmpty else { return true }

        let isLaunchdManaged = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == AppIdentifiers.helperBundleId
        guard isLaunchdManaged else {
            return false
        }

        // Take over from any manually launched helper so launchd owns the sole instance.
        for other in others {
            other.terminate()
        }
        let deadline = Date().addingTimeInterval(1.0)
        while Date() < deadline && others.contains(where: { !$0.isTerminated }) {
            usleep(25_000)
        }
        for other in others where !other.isTerminated {
            other.forceTerminate()
        }
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        wsClient.onConnectionStateChange = { [weak self] state in
            self?.connectionState = state
            if case .disconnected = state {
                self?.clearActiveDisplay()
            }
            self?.broadcastStatus()
        }

        wsClient.onStateUpdate = { [weak self] entries, states in
            self?.handleStateUpdate(entries: entries, states: states)
        }

        nowPlaying.onServiceCall = { [weak self] call in
            self?.wsClient.callService(call)
        }

        installWorkspaceObservers()
        installIPCObservers()
        startIPCServer()
        connectInitialConfig()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openDashboard()
        return false
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        openDashboard()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        ipcServer?.stop()
        ipcServer = nil
        wsClient.stop()
        nowPlaying.releaseSession()

        let wsCenter = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers { wsCenter.removeObserver(obs) }
        workspaceObservers.removeAll()

        let distCenter = DistributedNotificationCenter.default()
        for obs in ipcObservers { distCenter.removeObserver(obs) }
        ipcObservers.removeAll()
    }

    // MARK: - Dashboard click action

    private func openDashboard() {
        let now = ProcessInfo.processInfo.systemUptime
        // Ignore transient activation right at startup and deduplicate reopen + didBecomeActive.
        if now - launchedAt < 1.0 { return }
        if now - lastDashboardOpenAt < 1.0 { return }
        lastDashboardOpenAt = now

        if NSEvent.modifierFlags.contains(.option) {
            openMainSettingsApp()
            return
        }

        guard let url = configStore.loadDashboardURL() else { return }
        NSWorkspace.shared.open(url)
    }

    private func openMainSettingsApp() {
        // Helper lives at <Main>.app/Contents/Library/LoginItems/<Helper>.app
        let enclosingMainApp = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        let targetURL: URL?
        if enclosingMainApp.pathExtension == "app",
           FileManager.default.fileExists(atPath: enclosingMainApp.path) {
            targetURL = enclosingMainApp
        } else {
            targetURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: AppIdentifiers.mainBundleId)
        }

        guard let targetURL else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        Task { @MainActor in
            _ = try? await NSWorkspace.shared.openApplication(at: targetURL, configuration: config)
        }
    }

    // MARK: - Config & state sync

    private func connectInitialConfig() {
        let nonSecret = configStore.loadNonSecret()
        cachedToken = configStore.loadToken()
        currentBaseURL = nonSecret.baseURL
        currentPlayers = nonSecret.players

        guard !nonSecret.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !cachedToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            wsClient.stop()
            nowPlaying.releaseSession()
            clearActiveDisplay()
            broadcastStatus()
            return
        }

        let origin = MediaKeysLogic.normalizeOrigin(nonSecret.baseURL) ?? nonSecret.baseURL
        nowPlaying.configure(origin: origin, token: cachedToken)
        wsClient.start(baseURL: nonSecret.baseURL, token: cachedToken, players: nonSecret.players)
    }

    private func handleStateUpdate(entries: [MediaKeysEntry], states: [String: EntityState]) {
        nowPlaying.update(entries: entries, states: states)

        if let active = MediaKeysLogic.pickActiveEntry(entries: entries, states: states) {
            let origin = MediaKeysLogic.normalizeOrigin(currentBaseURL) ?? currentBaseURL
            let meta = MediaKeysLogic.buildMetadataFields(active.state, origin: origin)
            activePlayerName = active.state.attributes["friendly_name"]?.stringValue ?? active.entry.entityId
            activeMediaTitle = meta.title
            activePlaybackState = active.state.state
        } else {
            clearActiveDisplay()
        }

        broadcastStatus()
    }

    private func clearActiveDisplay() {
        activePlayerName = nil
        activeMediaTitle = nil
        activePlaybackState = nil
    }

    // MARK: - Sleep/wake and IPC

    private func installWorkspaceObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            wsCenter.addObserver(
                forName: NSWorkspace.willSleepNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.nowPlaying.prepareForSleep()
                    self?.wsClient.suspendForSleep()
                }
            }
        )

        workspaceObservers.append(
            wsCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.nowPlaying.resumeFromWake()
                    self?.wsClient.resumeFromWake()
                }
            }
        )
    }

    private func installIPCObservers() {
        let center = DistributedNotificationCenter.default()

        ipcObservers.append(
            center.addObserver(
                forName: IPCNotification.requestStatus,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.broadcastStatus()
                }
            }
        )

        ipcObservers.append(
            center.addObserver(
                forName: IPCNotification.quitHelper,
                object: nil,
                queue: .main
            ) { _ in
                Task { @MainActor in
                    NSApp.terminate(nil)
                }
            }
        )
    }

    private func startIPCServer() {
        let server = HelperIPCServer { [weak self] request in
            guard let delegate = await MainActor.run(body: { self }) else {
                return HelperIPCResponse(ok: false, error: "Helper is shutting down.")
            }
            return await delegate.handleIPCRequest(request)
        }
        server.start()
        ipcServer = server
    }

    private func handleIPCRequest(_ request: HelperIPCRequest) async -> HelperIPCResponse {
        switch request {
        case .listPlayers:
            let nonSecret = configStore.loadNonSecret()
            if cachedToken.isEmpty {
                cachedToken = configStore.loadToken()
            }
            let url = nonSecret.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !url.isEmpty, !cachedToken.isEmpty else {
                return HelperIPCResponse(ok: false, error: "Connect to Home Assistant first.")
            }
            do {
                let players = try await HAWebSocketClient.testConnectionAndListPlayers(
                    baseURL: url,
                    token: cachedToken
                )
                return HelperIPCResponse(ok: true, availablePlayers: players)
            } catch {
                return HelperIPCResponse(ok: false, error: error.localizedDescription)
            }

        case .saveAndConnect(let baseURL, let dashboardURL, let newToken, let players):
            let trimmedURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedDashboard = dashboardURL.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedNewToken = newToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            let tokenToUse: String
            if !trimmedNewToken.isEmpty {
                tokenToUse = trimmedNewToken
            } else {
                if cachedToken.isEmpty {
                    cachedToken = configStore.loadToken()
                }
                tokenToUse = cachedToken
            }

            guard !tokenToUse.isEmpty else {
                return HelperIPCResponse(ok: false, error: "Enter a Long-Lived Access Token.")
            }

            do {
                let available = try await HAWebSocketClient.testConnectionAndListPlayers(
                    baseURL: trimmedURL,
                    token: tokenToUse
                )
                let tokenChanged = !trimmedNewToken.isEmpty && trimmedNewToken != cachedToken
                try configStore.save(
                    baseURL: trimmedURL,
                    dashboardURL: trimmedDashboard,
                    players: players,
                    token: tokenToUse,
                    updateKeychain: tokenChanged
                )

                let previousBaseURL = currentBaseURL
                let previousPlayers = currentPlayers
                currentBaseURL = trimmedURL
                currentPlayers = players
                cachedToken = tokenToUse

                let needsReconnect: Bool
                if tokenChanged || previousBaseURL != trimmedURL {
                    needsReconnect = true
                } else if case .connected = connectionState {
                    needsReconnect = false
                } else {
                    needsReconnect = true
                }

                if needsReconnect {
                    let origin = MediaKeysLogic.normalizeOrigin(trimmedURL) ?? trimmedURL
                    nowPlaying.configure(origin: origin, token: cachedToken)
                    wsClient.start(baseURL: trimmedURL, token: cachedToken, players: players)
                } else if previousPlayers != players {
                    wsClient.updatePlayers(players)
                    broadcastStatus()
                } else {
                    broadcastStatus()
                }

                return HelperIPCResponse(ok: true, availablePlayers: available)
            } catch {
                return HelperIPCResponse(ok: false, error: error.localizedDescription)
            }
        }
    }

    private func broadcastStatus() {
        let hasToken = !cachedToken.isEmpty || configStore.loadNonSecret().hasSavedToken
        let payload: HelperStatus
        switch connectionState {
        case .connected(let count):
            payload = HelperStatus(
                state: "connected",
                entityCount: count,
                activePlayerName: activePlayerName,
                activeMediaTitle: activeMediaTitle,
                activePlaybackState: activePlaybackState,
                hasSavedToken: hasToken
            )
        case .connecting:
            payload = HelperStatus(state: "connecting", hasSavedToken: hasToken)
        case .disconnected:
            payload = HelperStatus(state: "disconnected", hasSavedToken: hasToken)
        case .error(let msg):
            payload = HelperStatus(state: "error", errorMessage: msg, hasSavedToken: hasToken)
        }

        DistributedNotificationCenter.default().postNotificationName(
            IPCNotification.statusUpdate,
            object: nil,
            userInfo: payload.toUserInfo(),
            deliverImmediately: true
        )
    }
}
