import Foundation
import HAMediaKeysCore
import Network

public enum ConnectionState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected(entityCount: Int)
    case error(String)
}

public enum HAWebSocketError: LocalizedError {
    case invalidURL
    case authenticationFailed(String)
    case unexpectedResponse(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid Home Assistant URL. Use http:// or https://."
        case .authenticationFailed(let message):
            return "Authentication failed: \(message)"
        case .unexpectedResponse(let message):
            return "Unexpected Home Assistant response: \(message)"
        }
    }
}

@MainActor
public final class HAWebSocketClient {
    public var onConnectionStateChange: ((ConnectionState) -> Void)?
    public var onStateUpdate: (([MediaKeysEntry], [String: EntityState]) -> Void)?

    private var baseURL: String = ""
    private var token: String = ""
    private var players: [PlayerConfig] = []
    private var shouldRun = false
    private var isSleeping = false

    private var session: URLSession?
    private var socketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?

    private var pathMonitor: NWPathMonitor?
    private let monitorQueue = DispatchQueue(label: "io.github.benrafshoon.ha-media-keys.netmonitor")

    private var nextMessageId = 1
    private var registryRequestId: Int?
    private var registryUpdatedSubId: Int?
    private var entitiesSubId: Int?
    private var pendingPongId: Int?

    private var registryEntities: [RegistryEntity] = []
    private var resolvedEntries: [MediaKeysEntry] = []
    private var states: [String: EntityState] = [:]
    private var reconnectDelay: Double = 1.0

    public init() {
        startNetworkMonitor()
    }

    deinit {
        pathMonitor?.cancel()
    }

    public func start(baseURL: String, token: String, players: [PlayerConfig]) {
        self.baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        self.players = players
        self.shouldRun = true
        self.isSleeping = false
        self.reconnectDelay = 1.0

        disconnectSocketOnly()
        connectNow()
    }

    public func updatePlayers(_ newPlayers: [PlayerConfig]) {
        self.players = newPlayers
        guard let task = socketTask else { return }
        applyPlayers(newPlayers, on: task)
    }

    public func stop() {
        shouldRun = false
        reconnectTask?.cancel()
        reconnectTask = nil
        disconnectSocketOnly()
        registryEntities = []
        resolvedEntries = []
        states = [:]
        onStateUpdate?([], [:])
        onConnectionStateChange?(.disconnected)
    }

    public func suspendForSleep() {
        isSleeping = true
        reconnectTask?.cancel()
        reconnectTask = nil
        disconnectSocketOnly()
    }

    public func resumeFromWake() {
        isSleeping = false
        guard shouldRun else { return }
        reconnectDelay = 1.0
        reconnectTask?.cancel()
        reconnectTask = nil
        disconnectSocketOnly()
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let self, !Task.isCancelled, self.shouldRun, !self.isSleeping else { return }
            self.connectNow()
        }
    }

    public func callService(_ call: ServiceCall) {
        guard let socketTask else { return }
        let msgId = allocateMessageId()
        let payload: [String: JSONValue] = [
            "id": .number(Double(msgId)),
            "type": .string("call_service"),
            "domain": .string(call.domain),
            "service": .string(call.service),
            "service_data": .object(call.data),
        ]
        sendJSON(payload, on: socketTask)
    }

    /// One-shot connection verification and `media_player.*` discovery using only core HA WebSocket APIs.
    public static func testConnectionAndListPlayers(
        baseURL: String,
        token: String
    ) async throws -> [AvailableMediaPlayer] {
        guard let wsURL = MediaKeysLogic.webSocketURL(from: baseURL) else {
            throw HAWebSocketError.invalidURL
        }
        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanToken.isEmpty else {
            throw HAWebSocketError.authenticationFailed("Access token is empty.")
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config)
        let task = session.webSocketTask(with: wsURL)
        task.resume()
        defer {
            task.cancel(with: .normalClosure, reason: nil)
            session.invalidateAndCancel()
        }

        let first = try await receiveJSONObject(from: task)
        guard first["type"]?.stringValue == "auth_required" else {
            throw HAWebSocketError.unexpectedResponse("Expected auth_required")
        }

        try await sendJSONObject([
            "type": .string("auth"),
            "access_token": .string(cleanToken),
        ], on: task)

        let authReply = try await receiveJSONObject(from: task)
        switch authReply["type"]?.stringValue {
        case "auth_ok":
            break
        case "auth_invalid":
            let msg = authReply["message"]?.stringValue ?? "Invalid access token"
            throw HAWebSocketError.authenticationFailed(msg)
        default:
            throw HAWebSocketError.unexpectedResponse("Expected auth_ok")
        }

        try await sendJSONObject([
            "id": .number(1),
            "type": .string("get_states"),
        ], on: task)

        let statesReply = try await receiveJSONObject(from: task)
        guard statesReply["type"]?.stringValue == "result" else {
            throw HAWebSocketError.unexpectedResponse("Expected result for get_states")
        }
        if case .bool(false) = statesReply["success"] {
            let errMsg = statesReply["error"]?.objectValue?["message"]?.stringValue ?? "get_states failed"
            throw HAWebSocketError.unexpectedResponse(errMsg)
        }

        return decodeAvailablePlayers(from: statesReply["result"])
    }

    // MARK: - Private connection lifecycle

    private func startNetworkMonitor() {
        self.pathMonitor = Self.makeNetworkMonitor(queue: monitorQueue) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.shouldRun, !self.isSleeping, self.socketTask == nil else { return }
                self.reconnectDelay = 1.0
                self.reconnectTask?.cancel()
                self.reconnectTask = nil
                self.connectNow()
            }
        }
    }

    nonisolated private static func makeNetworkMonitor(
        queue: DispatchQueue,
        onSatisfied: @escaping @Sendable () -> Void
    ) -> NWPathMonitor {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            guard path.status == .satisfied else { return }
            onSatisfied()
        }
        monitor.start(queue: queue)
        return monitor
    }

    private func connectNow() {
        guard shouldRun, !isSleeping else { return }
        guard let wsURL = MediaKeysLogic.webSocketURL(from: baseURL) else {
            onConnectionStateChange?(.error(HAWebSocketError.invalidURL.localizedDescription))
            return
        }

        disconnectSocketOnly()
        onConnectionStateChange?(.connecting)

        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false
        let newSession = URLSession(configuration: config)
        let task = newSession.webSocketTask(with: wsURL)
        self.session = newSession
        self.socketTask = task
        self.nextMessageId = 1
        self.registryRequestId = nil
        self.registryUpdatedSubId = nil
        self.entitiesSubId = nil
        self.pendingPongId = nil

        task.resume()
        receiveTask = Task { @MainActor [weak self] in
            await self?.receiveLoop(task: task)
        }
    }

    private func disconnectSocketOnly() {
        pingTask?.cancel()
        pingTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        socketTask?.cancel(with: .goingAway, reason: nil)
        socketTask = nil
        session?.invalidateAndCancel()
        session = nil
        registryRequestId = nil
        registryUpdatedSubId = nil
        entitiesSubId = nil
        pendingPongId = nil
    }

    private func receiveLoop(task: URLSessionWebSocketTask) async {
        while !Task.isCancelled && task === self.socketTask {
            do {
                let message = try await task.receive()
                guard task === self.socketTask else { return }
                if let obj = try? Self.decodeJSONObject(from: message) {
                    handleIncoming(obj, on: task)
                }
            } catch {
                guard task === self.socketTask else { return }
                handleDisconnect(error: error)
                return
            }
        }
    }

    private func handleIncoming(_ msg: [String: JSONValue], on task: URLSessionWebSocketTask) {
        guard let type = msg["type"]?.stringValue else { return }

        switch type {
        case "auth_required":
            sendJSON([
                "type": .string("auth"),
                "access_token": .string(token),
            ], on: task)

        case "auth_ok":
            reconnectDelay = 1.0
            startPingLoop(on: task)
            subscribeRegistryUpdates(on: task)
            requestRegistry(on: task)
            applyPlayers(players, on: task)

        case "auth_invalid":
            let message = msg["message"]?.stringValue ?? "Invalid access token"
            shouldRun = false
            disconnectSocketOnly()
            onConnectionStateChange?(.error("Authentication failed: \(message)"))

        case "pong":
            if let id = msg["id"]?.intValue, id == pendingPongId {
                pendingPongId = nil
            }

        case "result":
            guard let id = msg["id"]?.intValue else { return }
            if id == registryRequestId {
                if case .bool(true) = msg["success"] {
                    registryEntities = Self.decodeRegistryEntities(from: msg["result"])
                    resolvedEntries = MediaKeysLogic.resolveEntries(
                        players: players,
                        registry: registryEntities
                    )
                    onStateUpdate?(resolvedEntries, states)
                }
            }

        case "event":
            guard let id = msg["id"]?.intValue else { return }
            if id == registryUpdatedSubId {
                requestRegistry(on: task)
            } else if id == entitiesSubId, let eventObj = msg["event"]?.objectValue {
                MediaKeysLogic.applyEntityEvent(states: &states, event: eventObj)
                onStateUpdate?(resolvedEntries, states)
            }

        default:
            break
        }
    }

    private func subscribeRegistryUpdates(on task: URLSessionWebSocketTask) {
        let subId = allocateMessageId()
        registryUpdatedSubId = subId
        sendJSON([
            "id": .number(Double(subId)),
            "type": .string("subscribe_events"),
            "event_type": .string("entity_registry_updated"),
        ], on: task)
    }

    private func requestRegistry(on task: URLSessionWebSocketTask) {
        let reqId = allocateMessageId()
        registryRequestId = reqId
        sendJSON([
            "id": .number(Double(reqId)),
            "type": .string("config/entity_registry/list_for_display"),
            "include_domains": .array([.string("media_player"), .string("remote")]),
        ], on: task)
    }

    private func applyPlayers(_ newPlayers: [PlayerConfig], on task: URLSessionWebSocketTask) {
        if let oldSubId = entitiesSubId {
            let unsubId = allocateMessageId()
            sendJSON([
                "id": .number(Double(unsubId)),
                "type": .string("unsubscribe_events"),
                "subscription": .number(Double(oldSubId)),
            ], on: task)
            entitiesSubId = nil
        }

        resolvedEntries = MediaKeysLogic.resolveEntries(
            players: newPlayers,
            registry: registryEntities
        )
        states = [:]
        onConnectionStateChange?(.connected(entityCount: newPlayers.count))

        let entityIds = newPlayers.map(\.entityId).filter { !$0.isEmpty }
        guard !entityIds.isEmpty else {
            onStateUpdate?(resolvedEntries, states)
            return
        }

        let subId = allocateMessageId()
        entitiesSubId = subId
        sendJSON([
            "id": .number(Double(subId)),
            "type": .string("subscribe_entities"),
            "entity_ids": .array(entityIds.map { .string($0) }),
        ], on: task)
    }

    private func startPingLoop(on task: URLSessionWebSocketTask) {
        pingTask?.cancel()
        pingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard let self, !Task.isCancelled, task === self.socketTask else { return }
                if self.pendingPongId != nil {
                    self.handleDisconnect(error: URLError(.timedOut))
                    return
                }
                let pingId = self.allocateMessageId()
                self.pendingPongId = pingId
                self.sendJSON([
                    "id": .number(Double(pingId)),
                    "type": .string("ping"),
                ], on: task)
            }
        }
    }

    private func handleDisconnect(error: Error) {
        disconnectSocketOnly()
        guard shouldRun, !isSleeping else {
            if !shouldRun {
                onConnectionStateChange?(.disconnected)
            }
            return
        }

        onConnectionStateChange?(.error(error.localizedDescription))
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        reconnectTask?.cancel()
        let delay = reconnectDelay
        reconnectDelay = min(30.0, reconnectDelay * 2.0)

        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled, self.shouldRun, !self.isSleeping else { return }
            self.connectNow()
        }
    }

    private func allocateMessageId() -> Int {
        defer { nextMessageId += 1 }
        return nextMessageId
    }

    private func sendJSON(_ dict: [String: JSONValue], on task: URLSessionWebSocketTask) {
        guard let text = try? Self.encodeJSONText(dict) else { return }
        Task {
            try? await task.send(.string(text))
        }
    }

    private static func encodeJSONText(_ dict: [String: JSONValue]) throws -> String {
        let data = try JSONEncoder().encode(JSONValue.object(dict))
        guard let text = String(data: data, encoding: .utf8) else {
            throw HAWebSocketError.unexpectedResponse("Failed to encode JSON")
        }
        return text
    }

    private static func sendJSONObject(
        _ dict: [String: JSONValue],
        on task: URLSessionWebSocketTask
    ) async throws {
        try await task.send(.string(try encodeJSONText(dict)))
    }

    private static func decodeJSONObject(
        from message: URLSessionWebSocketTask.Message
    ) throws -> [String: JSONValue] {
        let data: Data
        switch message {
        case .string(let text):
            guard let d = text.data(using: .utf8) else {
                throw HAWebSocketError.unexpectedResponse("Invalid UTF-8 frame")
            }
            data = d
        case .data(let d):
            data = d
        @unknown default:
            throw HAWebSocketError.unexpectedResponse("Unknown WebSocket frame")
        }
        let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
        guard let obj = decoded.objectValue else {
            throw HAWebSocketError.unexpectedResponse("Expected JSON object")
        }
        return obj
    }

    private static func receiveJSONObject(
        from task: URLSessionWebSocketTask
    ) async throws -> [String: JSONValue] {
        try decodeJSONObject(from: try await task.receive())
    }

    private static func decodeAvailablePlayers(from result: JSONValue?) -> [AvailableMediaPlayer] {
        guard let items = result?.arrayValue else { return [] }
        var players: [AvailableMediaPlayer] = []
        for item in items {
            guard let obj = item.objectValue,
                  let entityId = obj["entity_id"]?.stringValue,
                  entityId.hasPrefix("media_player.") else {
                continue
            }
            let friendly = obj["attributes"]?.objectValue?["friendly_name"]?.stringValue
            let label = (friendly?.isEmpty == false) ? friendly! : entityId
            players.append(AvailableMediaPlayer(entityId: entityId, friendlyName: label))
        }
        return players.sorted {
            $0.friendlyName.localizedCaseInsensitiveCompare($1.friendlyName) == .orderedAscending
        }
    }

    private static func decodeRegistryEntities(from result: JSONValue?) -> [RegistryEntity] {
        guard let entities = result?.objectValue?["entities"]?.arrayValue else { return [] }
        var decoded: [RegistryEntity] = []
        for item in entities {
            guard let obj = item.objectValue,
                  let entityId = obj["ei"]?.stringValue else {
                continue
            }
            decoded.append(
                RegistryEntity(
                    entityId: entityId,
                    platform: obj["pl"]?.stringValue,
                    deviceId: obj["di"]?.stringValue
                )
            )
        }
        return decoded
    }
}
