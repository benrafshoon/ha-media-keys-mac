import Darwin
import Foundation
import HAMediaKeysCore

public enum HelperIPCError: LocalizedError {
    case socketUnavailable(String)
    case protocolFailure(String)

    public var errorDescription: String? {
        switch self {
        case .socketUnavailable(let msg): return msg
        case .protocolFailure(let msg): return msg
        }
    }
}

public enum HelperSocketPath {
    public static func socketPath() -> String {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return appSupport
            .appendingPathComponent(AppIdentifiers.mainBundleId, isDirectory: true)
            .appendingPathComponent("helper.sock")
            .path
    }
}

private func makeUnixAddress(path: String) -> sockaddr_un? {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
        return nil
    }
    withUnsafeMutableBytes(of: &addr.sun_path) { buf in
        for (idx, byte) in bytes.enumerated() {
            buf[idx] = byte
        }
        buf[bytes.count] = 0
    }
    return addr
}

private func readSocketLine(fd: Int32) -> Data? {
    var buffer = Data()
    var chunk = [UInt8](repeating: 0, count: 4096)
    while buffer.count < 65_536 {
        let n = read(fd, &chunk, chunk.count)
        if n <= 0 { break }
        if let nl = chunk[0..<n].firstIndex(of: 0x0A) {
            buffer.append(contentsOf: chunk[0..<nl])
            return buffer
        }
        buffer.append(contentsOf: chunk[0..<n])
    }
    return buffer.isEmpty ? nil : buffer
}

private func writeSocketLine<T: Encodable>(_ value: T, fd: Int32) throws {
    var data = try JSONEncoder().encode(value)
    data.append(0x0A)
    try data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var remaining = data.count
        var offset = 0
        while remaining > 0 {
            let written = write(fd, base.advanced(by: offset), remaining)
            if written <= 0 {
                throw HelperIPCError.protocolFailure("Failed writing to helper socket.")
            }
            offset += written
            remaining -= written
        }
    }
}

/// Private user-only (`0700` dir / `0600` socket, `getpeereid` verified) Unix domain socket server
/// hosted by `HAMediaKeysHelper` so only the Helper touches Keychain.
public final class HelperIPCServer: @unchecked Sendable {
    private let path: String
    private let handler: @Sendable (HelperIPCRequest) async -> HelperIPCResponse
    private let queue = DispatchQueue(label: "io.github.benrafshoon.ha-media-keys.ipc-server")
    private var listenFD: Int32 = -1
    private var socketInode: ino_t?
    private var acceptSource: DispatchSourceRead?

    public init(
        path: String = HelperSocketPath.socketPath(),
        handler: @escaping @Sendable (HelperIPCRequest) async -> HelperIPCResponse
    ) {
        self.path = path
        self.handler = handler
    }

    public func start() {
        stop()

        let dirURL = URL(fileURLWithPath: path).deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        chmod(dirURL.path, 0o700)
        unlink(path)

        guard var addr = makeUnixAddress(path: path) else { return }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            close(fd)
            return
        }
        chmod(path, 0o600)
        var st = stat()
        socketInode = (stat(path, &st) == 0) ? st.st_ino : nil

        guard listen(fd, 8) == 0 else {
            close(fd)
            unlinkOwnedSocket()
            return
        }

        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPending()
        }
        source.setCancelHandler {
            close(fd)
        }
        acceptSource = source
        source.resume()
    }

    public func stop() {
        acceptSource?.cancel()
        acceptSource = nil
        listenFD = -1
        unlinkOwnedSocket()
    }

    private func unlinkOwnedSocket() {
        defer { socketInode = nil }
        guard let ownedInode = socketInode else { return }
        var st = stat()
        if stat(path, &st) == 0, st.st_ino == ownedInode {
            unlink(path)
        }
    }

    private func acceptPending() {
        guard listenFD >= 0 else { return }
        let clientFD = accept(listenFD, nil, nil)
        guard clientFD >= 0 else { return }

        // Verify peer belongs to the same macOS user.
        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard getpeereid(clientFD, &peerUID, &peerGID) == 0, peerUID == getuid() else {
            close(clientFD)
            return
        }

        let handler = self.handler
        Task.detached {
            defer { close(clientFD) }
            guard let reqData = readSocketLine(fd: clientFD),
                  let request = try? JSONDecoder().decode(HelperIPCRequest.self, from: reqData) else {
                try? writeSocketLine(HelperIPCResponse(ok: false, error: "Invalid IPC request"), fd: clientFD)
                return
            }
            let response = await handler(request)
            try? writeSocketLine(response, fd: clientFD)
        }
    }
}

public enum HelperIPCClient {
    public static func send(
        _ request: HelperIPCRequest,
        path: String = HelperSocketPath.socketPath()
    ) async throws -> HelperIPCResponse {
        try await Task.detached {
            guard var addr = makeUnixAddress(path: path) else {
                throw HelperIPCError.socketUnavailable("IPC socket path too long.")
            }
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                throw HelperIPCError.socketUnavailable("Could not create local IPC socket.")
            }
            defer { close(fd) }

            var timeout = timeval(tv_sec: 15, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

            let connectResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard connectResult == 0 else {
                throw HelperIPCError.socketUnavailable("Could not reach the background helper.")
            }

            try writeSocketLine(request, fd: fd)
            guard let responseData = readSocketLine(fd: fd) else {
                throw HelperIPCError.protocolFailure("Empty response from background helper.")
            }
            return try JSONDecoder().decode(HelperIPCResponse.self, from: responseData)
        }.value
    }
}
