import Foundation

public enum JSONValue: Equatable, Sendable, Codable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let number = try? container.decode(Double.self) {
            self = .number(number)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([JSONValue].self) {
            self = .array(array)
        } else if let object = try? container.decode([String: JSONValue].self) {
            self = .object(object)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var doubleValue: Double? {
        switch self {
        case .number(let n): return n
        case .string(let s): return Double(s)
        default: return nil
        }
    }

    public var intValue: Int? {
        guard let d = doubleValue, d.isFinite else { return nil }
        return Int(d)
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let obj) = self { return obj }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let arr) = self { return arr }
        return nil
    }
}

public enum NavigationMode: String, Equatable, Sendable {
    case seekRelative = "seek_relative"
    case trackSkip = "track_skip"
    case fastForwardRewind = "fast_forward_rewind"
}

public struct NavigationBehavior: Equatable, Sendable {
    public var mode: NavigationMode
    public var seekStep: Double

    public init(mode: NavigationMode = .seekRelative, seekStep: Double = 10) {
        self.mode = mode
        self.seekStep = seekStep
    }
}

public struct AvailableMediaPlayer: Equatable, Sendable, Codable, Identifiable {
    public var id: String { entityId }
    public let entityId: String
    public let friendlyName: String

    public init(entityId: String, friendlyName: String) {
        self.entityId = entityId
        self.friendlyName = friendlyName
    }
}

public struct RegistryEntity: Equatable, Sendable {
    public let entityId: String
    public let deviceId: String?

    public init(entityId: String, deviceId: String? = nil) {
        self.entityId = entityId
        self.deviceId = deviceId
    }
}

public struct MediaKeysEntry: Equatable, Sendable {
    public let entityId: String
    public let remoteEntityId: String?

    public init(
        entityId: String,
        remoteEntityId: String? = nil
    ) {
        self.entityId = entityId
        self.remoteEntityId = remoteEntityId
    }
}

public struct EntityState: Equatable, Sendable {
    public var state: String
    public var attributes: [String: JSONValue]
    public var lastUpdated: Double

    public init(state: String, attributes: [String: JSONValue] = [:], lastUpdated: Double = 0) {
        self.state = state
        self.attributes = attributes
        self.lastUpdated = lastUpdated
    }

    public var supportedFeatures: Int {
        attributes["supported_features"]?.intValue ?? 0
    }
}

public struct ActiveTarget: Equatable, Sendable {
    public let entry: MediaKeysEntry
    public let state: EntityState

    public init(entry: MediaKeysEntry, state: EntityState) {
        self.entry = entry
        self.state = state
    }
}

public struct PositionState: Equatable, Sendable {
    /// `nil` represents a live/indeterminate stream (equivalent to `Infinity` in Web MediaSession).
    public let duration: Double?
    public let playbackRate: Double
    public let position: Double

    public init(duration: Double?, playbackRate: Double, position: Double) {
        self.duration = duration
        self.playbackRate = playbackRate
        self.position = position
    }
}

public struct MetadataFields: Equatable, Sendable {
    public let title: String
    public let artist: String
    public let artworkURL: String

    public init(title: String, artist: String, artworkURL: String) {
        self.title = title
        self.artist = artist
        self.artworkURL = artworkURL
    }
}

public struct ServiceCall: Equatable, Sendable {
    public let domain: String
    public let service: String
    public let data: [String: JSONValue]

    public init(domain: String, service: String, data: [String: JSONValue]) {
        self.domain = domain
        self.service = service
        self.data = data
    }
}

public struct RemoteCommandFilter: Equatable, Sendable {
    public var ignoreBluetoothControls: Bool
    public var ignoreAirPodsEarDetection: Bool

    public init(
        ignoreBluetoothControls: Bool = true,
        ignoreAirPodsEarDetection: Bool = true
    ) {
        self.ignoreBluetoothControls = ignoreBluetoothControls
        self.ignoreAirPodsEarDetection = ignoreAirPodsEarDetection
    }
}

public struct RemoteCommandMetadata: Equatable, Sendable {
    public let senderID: String?
    public let interfaceID: String?
    public let alwaysIgnoreDuringSharePlay: Bool

    public init(
        senderID: String? = nil,
        interfaceID: String? = nil,
        alwaysIgnoreDuringSharePlay: Bool = false
    ) {
        self.senderID = senderID
        self.interfaceID = interfaceID
        self.alwaysIgnoreDuringSharePlay = alwaysIgnoreDuringSharePlay
    }

    public var isBluetoothControl: Bool {
        if let senderID,
           senderID.localizedCaseInsensitiveContains("com.apple.bluetoothd") {
            return true
        }
        if let interfaceID,
           interfaceID.localizedCaseInsensitiveContains("AVRCP") {
            return true
        }
        return false
    }
}
