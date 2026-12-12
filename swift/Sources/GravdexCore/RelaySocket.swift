import Darwin

// Shared by the app and the tiny hook client. Keep the startup path free of AppKit.
enum RelaySocket {
    static let hookFrame = Array("Gravdex\nhook-sync\n".utf8)
    static let maxInput = 1_048_576

    static func path(for registry: String) -> String {
        // Foundation standardizes /private/tmp to /tmp. Resolve the parent in
        // both clients even when the first wire has not created the file yet.
        let key: String
        if let slash = registry.lastIndex(of: "/"), let full = realpath(String(registry[..<slash]), nil) {
            defer { free(full) }
            key = String(cString: full) + registry[slash...]
        } else { key = registry }
        let hash = key.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        return "/tmp/gravdex-\(geteuid())-\(String(hash, radix: 16)).sock"
    }

    static func address(_ path: String, _ operation: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8) + [UInt8(0)]
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return -1 }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                operation($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    static func verified(_ fd: Int32) -> Bool {
        var user: uid_t = 0, group: gid_t = 0
        guard getpeereid(fd, &user, &group) == 0, user == geteuid() else { return false }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var yes: Int32 = 1
        return setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0
    }
}
