import Darwin

/// PreInvocation and PreToolUse run on every round trip. The desktop owns
/// all routing decisions. Fall back to the sibling CLI before reading stdin.
@main enum GravdexHook {
    static func setting(_ name: String) -> String? {
        guard let p = getenv(name), p.pointee != 0 else { return nil }
        return String(cString: p)
    }

    static func registry() -> String? {
        if let file = setting("GRAVDEX_BINDINGS_FILE") { return file }
        if let folder = setting("GRAVDEX_CONFIG_DIR") { return folder + "/gravdex-bindings.json" }
        guard let home = getpwuid(geteuid())?.pointee.pw_dir else { return nil }
        return String(cString: home) + "/.gemini/config/gravdex-bindings.json"
    }

    static func fallback() -> Never {
        guard let path = CommandLine.arguments.first, path.hasSuffix("/GravdexHook") else { deny() }
        let bin = String(path.dropLast(4))
        var args = [strdup(bin), strdup("--hook-sync"), nil]
        execv(bin, &args)
        deny()
    }

    static func deny() -> Never {
        print(#"{"decision":"deny","reason":"Gravdex hook unavailable. Retry the current conversation."}"#)
        exit(0)
    }

    static func readAll(_ fd: Int32, limit: Int) -> [UInt8] {
        var bytes = [UInt8](), buffer = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n == 0 { return bytes }
            if n < 0 && errno == EINTR { continue }
            guard n > 0, n <= limit - bytes.count else { deny() }
            bytes.append(contentsOf: buffer.prefix(n))
        }
    }

    static func sendAll(_ bytes: [UInt8], to fd: Int32) {
        bytes.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = write(fd, raw.baseAddress!.advanced(by: sent), raw.count - sent)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { deny() }
                sent += n
            }
        }
    }

    static func main() {
        guard let registry = registry(), registry.hasPrefix("/") else { fallback() }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { fallback() }
        defer { close(fd) }
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size) == 0,
              RelaySocket.address(RelaySocket.path(for: registry), { connect(fd, $0, $1) }) == 0 else {
            close(fd)
            fallback()
        }
        guard RelaySocket.verified(fd) else { deny() }
        let request = readAll(STDIN_FILENO, limit: RelaySocket.maxInput)
        sendAll(RelaySocket.hookFrame + request, to: fd)
        shutdown(fd, SHUT_WR)
        let reply = readAll(fd, limit: 8 * RelaySocket.maxInput)
        guard reply.first == 123, reply.last == 125 else { deny() }
        sendAll(reply + [10], to: STDOUT_FILENO)
    }
}
