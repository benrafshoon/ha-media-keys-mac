import Foundation

public enum AppIdentifiers {
    public static let mainBundleId = "io.github.benrafshoon.ha-media-keys"
    public static let helperBundleId = "io.github.benrafshoon.ha-media-keys.helper"
    public static let defaultsSuiteName = mainBundleId
    public static let keychainService = mainBundleId
    public static let keychainAccount = "ha-long-lived-token"
    public static let helperRelativePath = "Contents/Library/LoginItems/HA Media Keys Helper.app"
}

public enum IPCNotification {
    public static let requestStatus = Notification.Name("io.github.benrafshoon.ha-media-keys.requestStatus")
    public static let statusUpdate = Notification.Name("io.github.benrafshoon.ha-media-keys.statusUpdate")
    public static let quitHelper = Notification.Name("io.github.benrafshoon.ha-media-keys.quitHelper")
}

public struct HelperStatus: Equatable, Sendable {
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

    public func toUserInfo() -> [AnyHashable: Any] {
        var dict: [AnyHashable: Any] = [
            "state": state,
            "entityCount": entityCount,
            "hasSavedToken": hasSavedToken,
        ]
        if let errorMessage { dict["errorMessage"] = errorMessage }
        if let activePlayerName { dict["activePlayerName"] = activePlayerName }
        if let activeMediaTitle { dict["activeMediaTitle"] = activeMediaTitle }
        if let activePlaybackState { dict["activePlaybackState"] = activePlaybackState }
        return dict
    }

    public static func from(userInfo: [AnyHashable: Any]?) -> HelperStatus? {
        guard let userInfo, let state = userInfo["state"] as? String else { return nil }
        let entityCount = (userInfo["entityCount"] as? NSNumber)?.intValue ?? 0
        let hasSavedToken = (userInfo["hasSavedToken"] as? NSNumber)?.boolValue ?? false
        return HelperStatus(
            state: state,
            entityCount: entityCount,
            errorMessage: userInfo["errorMessage"] as? String,
            activePlayerName: userInfo["activePlayerName"] as? String,
            activeMediaTitle: userInfo["activeMediaTitle"] as? String,
            activePlaybackState: userInfo["activePlaybackState"] as? String,
            hasSavedToken: hasSavedToken
        )
    }
}

public enum HelperIPCRequest: Equatable, Sendable, Codable {
    case saveAndConnect(baseURL: String, dashboardURL: String, newToken: String?, players: [PlayerConfig])
    case listPlayers
}

public struct HelperIPCResponse: Equatable, Sendable, Codable {
    public let ok: Bool
    public let error: String?
    public let availablePlayers: [AvailableMediaPlayer]?

    public init(
        ok: Bool,
        error: String? = nil,
        availablePlayers: [AvailableMediaPlayer]? = nil
    ) {
        self.ok = ok
        self.error = error
        self.availablePlayers = availablePlayers
    }
}
