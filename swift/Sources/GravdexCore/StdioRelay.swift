import Darwin
import Foundation

/// A stdio child and the menu-bar app must not open two writers for one thread.
/// Use a private, same-user socket. One connection carries one JSON-RPC message.
final class StdioRelay {
    private let engine: CodexEngine
    private let path: String
    private let queue = DispatchQueue(label: "Gravdex.stdio.accept")
    private var listener: DispatchSourceRead?
    private let slots = DispatchSemaphore(value: 16)

    init(engine: CodexEngine) {
        self.engine = engine
        let registry = engine.bindingStore.bindingsURL.standardizedFileURL.path
        path = RelaySocket.path(for: registry)
    }

    // This frame includes an embedded line break so it cannot be forwarded
    // from the line-delimited MCP transport. It can only ask the GUI to prompt.
    private static let restartPrompt = Data("Gravdex\nshow-restart-confirmation".utf8)

    func requestRestartPrompt() -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              RelaySocket.address(path, { connect(fd, $0, $1) }) == 0, RelaySocket.verified(fd) else { return false }
        do {
            try GravdexPaths.writeAll(Self.restartPrompt, to: fd)
            shutdown(fd, SHUT_WR)
            return try Self.read(fd, maximum: 1) == Data([1])
        } catch { return false }
    }

    func start(promptRestart: (@MainActor @Sendable () -> Bool)? = nil) throws {
        guard listener == nil else { return }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EMFILE) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var info = stat()
        if lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() {
            let test = socket(AF_UNIX, SOCK_STREAM, 0)
            if test >= 0 {
                if RelaySocket.address(path, { connect(test, $0, $1) }) != 0 && errno == ECONNREFUSED { unlink(path) }
                close(test)
            }
        }
        guard RelaySocket.address(path, { bind(fd, $0, $1) }) == 0 else { close(fd); throw POSIXError(.EADDRINUSE) }
        guard chmod(path, 0o600) == 0, listen(fd, 16) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            close(fd)
            unlink(path)
            throw POSIXError(.EIO)
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            guard RelaySocket.verified(client), self.slots.wait(timeout: .now()) == .success else { close(client); return }
            _ = fcntl(client, F_SETFL, 0)
            Thread.detachNewThread {
                defer { close(client); self.slots.signal() }
                var timeout = timeval(tv_sec: 10, tv_usec: 0)
                setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                guard let data = try? Self.read(client, maximum: CLISubcommands.maxStdioLineBytes), !data.isEmpty else { return }
                if data.starts(with: RelaySocket.hookFrame) {
                    let input = data.dropFirst(RelaySocket.hookFrame.count)
                    let reply = CLISubcommands.hookReply(input, store: self.engine.bindingStore)
                    try? GravdexPaths.writeAll(reply, to: client)
                    return
                }
                if data == Self.restartPrompt {
                    let shown = DispatchQueue.main.sync { promptRestart?() == true }
                    try? GravdexPaths.writeAll(Data([shown ? 1 : 0]), to: client)
                    return
                }
                let response = MCPDispatcher.process(data: data, engine: self.engine)
                guard let encoded = try? JSONSerialization.data(withJSONObject: response ?? NSNull(), options: .fragmentsAllowed) else { return }
                try? GravdexPaths.writeAll(encoded, to: client)
            }
        }
        source.setCancelHandler { close(fd) }
        listener = source
        source.resume()
    }

    func stop() {
        guard let listener else { return }
        unlink(path)
        listener.cancel()
        self.listener = nil
    }

    deinit { stop() }

    private static func read(_ fd: Int32, maximum: Int) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: 16384)
        var data = Data()
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count == 0 { return data }
            if count < 0 && errno == EINTR { continue }
            guard count > 0, count <= maximum - data.count else { throw POSIXError(.EIO) }
            data.append(contentsOf: buffer.prefix(count))
        }
    }

    func dispatch(_ data: Data, submitted: (() -> Void)? = nil) -> Any? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        defer { if fd >= 0 { close(fd) } }
        guard fd >= 0, RelaySocket.address(path, { connect(fd, $0, $1) }) == 0 else {
            submitted?()
            return MCPDispatcher.process(data: data, engine: engine)
        }
        do {
            guard RelaySocket.verified(fd) else { throw POSIXError(.EACCES) }
            try GravdexPaths.writeAll(data, to: fd)
            shutdown(fd, SHUT_WR)
            submitted?()
            let bytes = try Self.read(fd, maximum: 128 * 1_048_576)
            let reply = try JSONSerialization.jsonObject(with: bytes, options: .fragmentsAllowed)
            return reply is NSNull ? nil : reply
        } catch {
            // A write might already have run. Never replay a failed relay.
            let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            return ["jsonrpc": "2.0", "id": request?["id"] ?? NSNull(),
                    "error": ["code": -32603, "message": "Gravdex desktop connection failed. Check task status before retrying."] as [String: Any]]
        }
    }
}
