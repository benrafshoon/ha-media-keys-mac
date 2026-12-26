import Foundation

public enum AppIdentifiers {
    public static let mainBundleId = "io.github.benrafshoon.ha-media-keys"
    public static let agentPlistName = "io.github.benrafshoon.ha-media-keys.helper.plist"
    public static let machServiceName = "io.github.benrafshoon.ha-media-keys.helper"
    public static let defaultsSuiteName = mainBundleId
    public static let keychainService = mainBundleId
    public static let keychainAccount = "ha-long-lived-token"
}

public struct HelperStatus: Equatable, Sendable, Codable {
    public var state: String
    public var entityCount: Int
    public var errorMessage: String?
    public var activePlayerName: String?
    public var activeMediaTitle: String?
    public var activePlaybackState: String?
    public var hasSavedToken: Bool

    public init(
        state: String,
        entityCount: Int = 0,
        errorMessage: String? = nil,
        activePlayerName: String? = nil,
        activeMediaTitle: String? = nil,
        activePlaybackState: String? = nil,
        hasSavedToken: Bool = false
    ) {
        self.state = state
        self.entityCount = entityCount
        self.errorMessage = errorMessage
        self.activePlayerName = activePlayerName
        self.activeMediaTitle = activeMediaTitle
        self.activePlaybackState = activePlaybackState
        self.hasSavedToken = hasSavedToken
    }
}

public enum HelperIPCRequest: Equatable, Sendable, Codable {
    case saveAndConnect(baseURL: String, dashboardURL: String, newToken: String?, players: [String])
    case listPlayers
    case getStatus
    case reloadPreferences
    case quit
}

public struct HelperIPCResponse: Equatable, Sendable, Codable {
    public let ok: Bool
    public let error: String?
    public let availablePlayers: [AvailableMediaPlayer]?
    public let status: HelperStatus?

    public init(
        ok: Bool,
        error: String? = nil,
        availablePlayers: [AvailableMediaPlayer]? = nil,
        status: HelperStatus? = nil
    ) {
        self.ok = ok
        self.error = error
        self.availablePlayers = availablePlayers
        self.status = status
    }
}
