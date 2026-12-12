import Darwin
import Foundation
#if canImport(XCTest)
import XCTest
#else
import Testing
#endif
@testable import GravdexCore

private final class Client {
    let fd: Int32
    var buffer = Data()

    init(port: UInt16) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EMFILE) }
        var address = sockaddr_in()
        address.sin_family = UInt8(AF_INET)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        try check(result == 0, "connect")
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }
    deinit { close(fd) }

    func send(_ text: String) throws {
        let bytes = Array(text.utf8)
        try bytes.withUnsafeBytes { raw in
            var count = 0
            while count < raw.count {
                let n = Darwin.send(fd, raw.baseAddress!.advanced(by: count), raw.count - count, 0)
                try check(n > 0)
                count += n
            }
        }
    }

    func fill() throws {
        var bytes = [UInt8](repeating: 0, count: 8192)
        let n = recv(fd, &bytes, bytes.count, 0)
        try check(n > 0, "unexpected EOF or timeout")
        buffer.append(contentsOf: bytes.prefix(n))
    }

    func response() throws -> (String, String) {
        let end = Data([13, 10, 13, 10])
        while buffer.range(of: end) == nil { try fill() }
        let stop = buffer.range(of: end)!.upperBound
        let head = String(decoding: buffer[..<stop], as: UTF8.self)
        buffer = buffer[stop...]
        let size = head.components(separatedBy: "\r\n").first { $0.hasPrefix("Content-Length: ") }.flatMap { Int($0.dropFirst(16)) } ?? 0
        while buffer.count < size { try fill() }
        let body = String(decoding: buffer.prefix(size), as: UTF8.self)
        buffer = buffer.dropFirst(size)
        return (head, body)
    }
}

final class HTTPTests: TestCase {
    #if !canImport(XCTest)
    @Test
    #endif
    func testProtocol() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bindings = BindingStore(bindingsURL: dir.appendingPathComponent("b"), agySessionsURL: dir.appendingPathComponent("a"), runtimeCtxURL: dir.appendingPathComponent("r"), projectsDir: dir, databaseURL: dir.appendingPathComponent("agy.db"), annotationsDir: dir.appendingPathComponent("annotations"))
        let engine = CodexEngine(jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs")), telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("t")), bindingStore: bindings, quotaURL: dir.appendingPathComponent("q"), configURL: dir.appendingPathComponent("defaults"))
        let server = LocalMCPHTTPServer(engine: engine, port: 0)
        try server.start()
        defer { server.stop() }
        let port = server.boundPort
        try check(port > 0)
        try server.start()
        try check(port == server.boundPort)
        let client = try Client(port: port)
        for path in ["/api/ping", "/api/runtime"] {
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<100 {
                try client.send("GET \(path) HTTP/1.1\r\nHost: localhost\r\n\r\n")
                let (head, body) = try client.response()
                try check(head.hasPrefix("HTTP/1.1 200") && !body.isEmpty)
            }
            print("BENCH \(path) keep_alive us/op=\((DispatchTime.now().uptimeNanoseconds - start) / 100000)")
        }
        try client.send("POST /mcp HTTP/1.1\r\nHost: [::1]\r\nTransfer-Encoding: chunked\r\nExpect: 100-continue\r\n\r\n")
        try check(try client.response().0.hasPrefix("HTTP/1.1 100"))
        try client.send("1\r\n[\r\n1\r\n]\r\n0\r\n\r\nOPTIONS /mcp HTTP/1.1\r\nHost: localhost\r\n\r\n")
        try check(try client.response().1.contains("-32600"))
        let rejection = try client.response().0
        try check(rejection.contains("405") && rejection.contains("Allow: POST, DELETE"))
        let wire = try bindings.upsertBinding(agyId: "a", agyTitle: "A", codexId: "t", codexTitle: "C", cwd: dir.path, model: nil, effort: nil)
        for tool in ["codex_open_monitor", "codex_open_status", "codex_list_jobs"] {
            let data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": try routedArguments(bindings, wire, tool, ["limit": -3])]])
            try client.send("POST /mcp HTTP/1.1\r\nHost: localhost\r\nContent-Length: \(data.count)\r\n\r\n" + String(decoding: data, as: UTF8.self))
            let body = try client.response().1
            try check(body.contains("structuredContent"))
            if tool == "codex_open_monitor" { try check(body.contains("quota") && body.contains("stats") && body.contains("jobs")) }
            if tool == "codex_open_status" { try check(body.contains("active_writers") && body.contains("bindings")) }
        }
        let responseFrame = #"{"jsonrpc":"2.0","id":5,"result":{}}"#
        try client.send("POST /mcp HTTP/1.1\r\nHost: localhost\r\nContent-Length: \(responseFrame.utf8.count)\r\n\r\n" + responseFrame)
        let accepted = try client.response()
        try check(accepted.0.contains("202") && !accepted.0.contains("Content-Type:") && accepted.1.isEmpty)
        let initialize = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"unknown"}}"#
        try client.send("POST /mcp HTTP/1.1\r\nHost: localhost\r\nContent-Length: \(initialize.utf8.count)\r\n\r\n" + initialize)
        try check(try client.response().1.contains("2025-06-18"))
        let doctor = Process()
        doctor.executableURL = try builtCLI()
        doctor.arguments = ["--doctor"]
        doctor.environment = ["CODEX_LIVE_PORT": String(port), "GRAVDEX_CONFIG_DIR": dir.path, "GRAVDEX_AGY_DB_FILE": dir.appendingPathComponent("agy.db").path, "GRAVDEX_ANNOTATIONS_DIR": dir.appendingPathComponent("annotations").path,
                              "GRAVDEX_CODEX_CONFIG_TOML": dir.appendingPathComponent("defaults").path, "PATH": "/usr/bin:/bin"]
        let output = Pipe()
        doctor.standardOutput = output
        try doctor.run()
        let report = try JSONSerialization.jsonObject(with: output.fileHandleForReading.readToEnd() ?? Data()) as? [String: Any]
        doctor.waitUntilExit()
        try check(report?["app_pid"] as? Int == Int(getpid()))
        for headers in ["Host: localhost\r\nOrigin: null", "Host: localhost\r\nOrigin: https://outside.invalid", "Host: outside.invalid"] {
            let other = try Client(port: port)
            try other.send("GET /api/ping HTTP/1.1\r\n\(headers)\r\n\r\n")
            try check(try other.response().0.contains("403"))
        }
        for headers in ["Content-Length: 10", "Content-Length: 2\r\nContent-Length: 2", "Content-Length: -1"] {
            let other = try Client(port: port)
            try other.send("POST /mcp HTTP/1.1\r\nHost: localhost\r\n\(headers)\r\n\r\n[]")
            shutdown(other.fd, SHUT_WR)
            var byte: UInt8 = 0
            let n = recv(other.fd, &byte, 1, 0)
            try check(n == 0 || (n < 0 && errno == ECONNRESET), "malformed frame accepted")
        }
    }
}
