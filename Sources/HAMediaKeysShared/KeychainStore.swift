import Foundation
import HAMediaKeysCore
import Security

public enum KeychainError: LocalizedError {
    case unexpectedStatus(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            if let message = SecCopyErrorMessageString(status, nil) as String? {
                return "Keychain error (\(status)): \(message)"
            }
            return "Keychain error (\(status))"
        }
    }
}

public struct KeychainStore: Sendable {
    public let service: String
    public let account: String

    public init(
        service: String = AppIdentifiers.keychainService,
        account: String = AppIdentifiers.keychainAccount
    ) {
        self.service = service
        self.account = account
    }

    public func loadToken() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    public func saveToken(_ token: String) throws {
        guard let data = token.data(using: .utf8) else { return }

        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]

        let updateAttrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]

        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, updateAttrs as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw KeychainError.unexpectedStatus(updateStatus)
        }

        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        addQuery[kSecAttrLabel as String] = "HA Media Keys Access Token"

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainError.unexpectedStatus(addStatus)
        }
    }
}

public final class ConfigStore {
    private enum Keys {
        static let baseURL = "ha_base_url"
        static let dashboardURL = "ha_dashboard_url"
        static let players = "ha_media_players"
        static let navMode = "ha_nav_mode"
        static let seekStep = "ha_seek_step"
        static let hasSavedToken = "ha_has_saved_token"
        static let ignoreBluetoothControls = "ha_ignore_bluetooth_controls"
        static let ignoreAirPodsEarDetection = "ha_ignore_airpods_ear_detection"
    }

    private let defaults: UserDefaults
    private let keychain: KeychainStore

    public init(
        defaults: UserDefaults = UserDefaults(suiteName: AppIdentifiers.defaultsSuiteName) ?? .standard,
        keychain: KeychainStore = KeychainStore()
    ) {
        self.defaults = defaults
        self.keychain = keychain
    }

    public func loadToken() -> String {
        let token = keychain.loadToken() ?? ""
        if !token.isEmpty {
            defaults.set(true, forKey: Keys.hasSavedToken)
        }
        return token
    }

    public func loadDashboardURL() -> URL? {
        let url = defaults.string(forKey: Keys.baseURL) ?? ""
        let dashboard = defaults.string(forKey: Keys.dashboardURL) ?? ""
        return MediaKeysLogic.resolveDashboardURL(dashboardURL: dashboard, baseURL: url)
    }

    public func loadNonSecret() -> (
        baseURL: String,
        dashboardURL: String,
        hasSavedToken: Bool,
        players: [String]
    ) {
        let url = defaults.string(forKey: Keys.baseURL) ?? ""
        let dashboard = defaults.string(forKey: Keys.dashboardURL) ?? ""
        let hasSavedToken = defaults.bool(forKey: Keys.hasSavedToken)
        let players = defaults.stringArray(forKey: Keys.players) ?? []
        return (url, dashboard, hasSavedToken, players)
    }

    public func loadNavigationBehavior() -> NavigationBehavior {
        let mode = defaults.string(forKey: Keys.navMode).flatMap(NavigationMode.init(rawValue:)) ?? .seekRelative
        let storedStep = defaults.object(forKey: Keys.seekStep) as? Double ?? 10
        return NavigationBehavior(mode: mode, seekStep: max(1, storedStep))
    }

    public func saveNavigationBehavior(_ behavior: NavigationBehavior) {
        defaults.set(behavior.mode.rawValue, forKey: Keys.navMode)
        defaults.set(max(1, behavior.seekStep), forKey: Keys.seekStep)
    }

    public func loadRemoteCommandFilter() -> RemoteCommandFilter {
        let ignoreBluetooth = defaults.object(forKey: Keys.ignoreBluetoothControls) as? Bool ?? true
        let ignoreAirPods = defaults.object(forKey: Keys.ignoreAirPodsEarDetection) as? Bool ?? true
        return RemoteCommandFilter(
            ignoreBluetoothControls: ignoreBluetooth,
            ignoreAirPodsEarDetection: ignoreAirPods
        )
    }

    public func saveRemoteCommandFilter(_ filter: RemoteCommandFilter) {
        defaults.set(filter.ignoreBluetoothControls, forKey: Keys.ignoreBluetoothControls)
        defaults.set(filter.ignoreAirPodsEarDetection, forKey: Keys.ignoreAirPodsEarDetection)
    }

    public func save(
        baseURL: String,
        dashboardURL: String,
        players: [String],
        token: String,
        updateKeychain: Bool
    ) throws {
        defaults.set(baseURL.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Keys.baseURL)
        defaults.set(dashboardURL.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Keys.dashboardURL)
        defaults.set(players, forKey: Keys.players)
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if updateKeychain {
            try keychain.saveToken(trimmedToken)
        }
        defaults.set(!trimmedToken.isEmpty, forKey: Keys.hasSavedToken)
    }
}
