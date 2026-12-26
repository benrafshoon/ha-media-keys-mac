import Darwin
import Foundation
import HAMediaKeysCore

@objc protocol HelperXPCServiceProtocol {
    func sendRequest(_ requestData: Data, withReply reply: @escaping @Sendable (Data) -> Void)
}

@objc protocol HelperXPCClientProtocol {
    func didUpdateStatus(_ statusData: Data)
}

private struct HelperXPCError: LocalizedError {
    let errorDescription: String?
}

private final class XPCClientBridge: NSObject, HelperXPCClientProtocol, @unchecked Sendable {
    private let onStatus: @MainActor (HelperStatus) -> Void

    init(onStatus: @escaping @MainActor (HelperStatus) -> Void) {
        self.onStatus = onStatus
    }

    func didUpdateStatus(_ statusData: Data) {
        guard let status = try? JSONDecoder().decode(HelperStatus.self, from: statusData) else {
            return
        }
        let onStatus = self.onStatus
        Task { @MainActor in
            onStatus(status)
        }
    }
}

private final class OnceContinuation<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(with result: Result<T, Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(with: result)
    }
}

private final class SendableConnectionBox: @unchecked Sendable {
    let connection: NSXPCConnection
    init(_ connection: NSXPCConnection) { self.connection = connection }
}

/// Hosts the `launchd`-managed Mach XPC service inside `HAMediaKeysHelper`.
@MainActor
public final class HelperXPCServer {
    private final class ListenerDelegate: NSObject, NSXPCListenerDelegate, HelperXPCServiceProtocol, @unchecked Sendable {
        private let handler: @MainActor (HelperIPCRequest) async -> HelperIPCResponse
        private let onAccept: @MainActor (NSXPCConnection) -> Void

        init(
            handler: @escaping @MainActor (HelperIPCRequest) async -> HelperIPCResponse,
            onAccept: @escaping @MainActor (NSXPCConnection) -> Void
        ) {
            self.handler = handler
            self.onAccept = onAccept
        }

        func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
            guard newConnection.effectiveUserIdentifier == getuid() else {
                return false
            }
            newConnection.exportedInterface = NSXPCInterface(with: HelperXPCServiceProtocol.self)
            newConnection.exportedObject = self
            newConnection.remoteObjectInterface = NSXPCInterface(with: HelperXPCClientProtocol.self)
            let onAccept = self.onAccept
            let box = SendableConnectionBox(newConnection)
            Task { @MainActor in
                onAccept(box.connection)
            }
            newConnection.resume()
            return true
        }

        func sendRequest(_ requestData: Data, withReply reply: @escaping @Sendable (Data) -> Void) {
            guard let request = try? JSONDecoder().decode(HelperIPCRequest.self, from: requestData) else {
                let err = (try? JSONEncoder().encode(HelperIPCResponse(ok: false, error: "Invalid XPC request."))) ?? Data()
                reply(err)
                return
            }
            let handler = self.handler
            Task { @MainActor in
                let response = await handler(request)
                let encoded = (try? JSONEncoder().encode(response)) ?? Data()
                reply(encoded)
            }
        }
    }

    private let listener: NSXPCListener
    private var delegate: ListenerDelegate?
    private var connections: [ObjectIdentifier: NSXPCConnection] = [:]

    public init(handler: @escaping @MainActor (HelperIPCRequest) async -> HelperIPCResponse) {
        self.listener = NSXPCListener(machServiceName: AppIdentifiers.machServiceName)
        let listenerDelegate = ListenerDelegate(handler: handler) { [weak self] conn in
            self?.track(conn)
        }
        self.delegate = listenerDelegate
        self.listener.delegate = listenerDelegate
    }

    public func start() {
        listener.resume()
    }

    public func stop() {
        listener.invalidate()
        for conn in connections.values {
            conn.invalidate()
        }
        connections.removeAll()
    }

    public func broadcastStatus(_ status: HelperStatus) {
        guard !connections.isEmpty,
              let data = try? JSONEncoder().encode(status) else {
            return
        }
        for conn in connections.values {
            (conn.remoteObjectProxy as? HelperXPCClientProtocol)?.didUpdateStatus(data)
        }
    }

    private func track(_ connection: NSXPCConnection) {
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        let cleanup: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in
                _ = self?.connections.removeValue(forKey: id)
            }
        }
        connection.invalidationHandler = cleanup
        connection.interruptionHandler = cleanup
    }
}

/// Connects `HAMediaKeysApp` (Settings) to `HAMediaKeysHelper` over Mach XPC.
@MainActor
public final class HelperXPCClient {
    public var onStatusUpdate: ((HelperStatus) -> Void)?
    public var onDisconnect: (() -> Void)?

    private var connection: NSXPCConnection?

    public init() {}

    public func send(_ request: HelperIPCRequest) async throws -> HelperIPCResponse {
        let requestData = try JSONEncoder().encode(request)
        let conn = activeConnection()

        return try await withCheckedThrowingContinuation { continuation in
            let once = OnceContinuation(continuation)

            let proxy = conn.remoteObjectProxyWithErrorHandler { error in
                once.resume(with: .failure(HelperXPCError(errorDescription: error.localizedDescription)))
            } as? HelperXPCServiceProtocol

            guard let proxy else {
                once.resume(with: .failure(HelperXPCError(errorDescription: "Helper XPC proxy unavailable.")))
                return
            }

            proxy.sendRequest(requestData) { replyData in
                do {
                    let response = try JSONDecoder().decode(HelperIPCResponse.self, from: replyData)
                    once.resume(with: .success(response))
                } catch {
                    once.resume(with: .failure(HelperXPCError(errorDescription: "Invalid response from background helper.")))
                }
            }
        }
    }

    public func invalidate() {
        connection?.invalidationHandler = nil
        connection?.interruptionHandler = nil
        connection?.invalidate()
        connection = nil
    }

    private func activeConnection() -> NSXPCConnection {
        if let existing = connection {
            return existing
        }
        let conn = NSXPCConnection(machServiceName: AppIdentifiers.machServiceName, options: [])
        conn.remoteObjectInterface = NSXPCInterface(with: HelperXPCServiceProtocol.self)
        conn.exportedInterface = NSXPCInterface(with: HelperXPCClientProtocol.self)
        conn.exportedObject = XPCClientBridge { [weak self] status in
            self?.onStatusUpdate?(status)
        }
        let connID = ObjectIdentifier(conn)
        let handleDrop: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, let current = self.connection, ObjectIdentifier(current) == connID else { return }
                self.connection = nil
                self.onDisconnect?()
            }
        }
        conn.interruptionHandler = handleDrop
        conn.invalidationHandler = handleDrop
        conn.resume()
        connection = conn
        return conn
    }
}
