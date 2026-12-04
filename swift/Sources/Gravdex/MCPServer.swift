// Gravdex v4.0 — Pure Swift Zero-Dependency MCP Streamable HTTP + Stdio Server

import Darwin
import Foundation

// MARK: - MCP JSON-RPC 2.0 Dispatcher (Shared by Streamable HTTP /mcp & --mcp-stdio)

enum MCPDispatcher {
    static let serverInfo: [String: Any] = [
        "name": "gravdex-codex-mcp",
        "version": GravdexMeta.version,
    ]

    static let toolsSchema: [[String: Any]] = [
        [
            "name": "codex_list_models",
            "description": "List available local OpenAI Codex models and configured defaults.",
            "inputSchema": ["type": "object", "properties": [:], "additionalProperties": false],
        ],
        [
            "name": "codex_ask",
            "description": "Run a read-only question, review, or root-cause analysis with local Codex. Automatically routes via Gravdex session wire when bound.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "prompt": ["type": "string", "minLength": 1],
                    "cwd": ["type": "string"],
                    "model": ["type": "string"],
                    "reasoning_effort": ["type": "string", "enum": ["low", "medium", "high", "xhigh", "max", "ultra"]],
                    "thread_id": ["type": "string"],
                    "timeout_sec": ["type": "number", "minimum": 10, "maximum": 3600],
                ],
                "required": ["prompt"],
                "additionalProperties": false,
            ],
        ],
        [
            "name": "codex_run_task",
            "description": "Run a synchronous local Codex coding/review task in cwd. Automatically uses Gravdex-wired Codex thread when bound.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "prompt": ["type": "string", "minLength": 1],
                    "cwd": ["type": "string", "minLength": 1],
                    "model": ["type": "string"],
                    "reasoning_effort": ["type": "string", "enum": ["low", "medium", "high", "xhigh", "max", "ultra"]],
                    "sandbox": ["type": "string", "enum": ["workspace-write", "read-only"], "default": "workspace-write"],
                    "thread_id": ["type": "string"],
                    "timeout_sec": ["type": "number", "minimum": 10, "maximum": 3600],
                ],
                "required": ["prompt", "cwd"],
                "additionalProperties": false,
            ],
        ],
        [
            "name": "codex_start_task",
            "description": "Start a long-running local Codex task asynchronously. Returns job_id and a zero-polling native Swift wait_command (`Gravdex --wait <job_id>`).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "prompt": ["type": "string", "minLength": 1],
                    "cwd": ["type": "string", "minLength": 1],
                    "model": ["type": "string"],
                    "reasoning_effort": ["type": "string", "enum": ["low", "medium", "high", "xhigh", "max", "ultra"]],
                    "sandbox": ["type": "string", "enum": ["workspace-write", "read-only"], "default": "workspace-write"],
                    "thread_id": ["type": "string"],
                    "timeout_sec": ["type": "number", "minimum": 10, "maximum": 7200],
                ],
                "required": ["prompt", "cwd"],
                "additionalProperties": false,
            ],
        ],
        [
            "name": "codex_task_status",
            "description": "Inspect live status, steps, elapsed time, and final result of an async Codex job.",
            "inputSchema": [
                "type": "object",
                "properties": ["job_id": ["type": "string", "minLength": 1]],
                "required": ["job_id"],
                "additionalProperties": false,
            ],
        ],
        [
            "name": "codex_wait_task",
            "description": "Block in-process until an async Codex job finishes (zero polling).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "job_id": ["type": "string", "minLength": 1],
                    "max_wait_sec": ["type": "number", "minimum": 1, "maximum": 300, "default": 120],
                ],
                "required": ["job_id"],
                "additionalProperties": false,
            ],
        ],
        [
            "name": "codex_list_jobs",
            "description": "List running and recent persisted Codex jobs.",
            "inputSchema": [
                "type": "object",
                "properties": ["limit": ["type": "integer", "minimum": 1, "maximum": 100, "default": 20]],
                "additionalProperties": false,
            ],
        ],
        [
            "name": "codex_cancel_task",
            "description": "Interrupt a running async Codex job and release its workspace write lock.",
            "inputSchema": [
                "type": "object",
                "properties": ["job_id": ["type": "string", "minLength": 1]],
                "required": ["job_id"],
                "additionalProperties": false,
            ],
        ],
        [
            "name": "codex_manage_threads",
            "description": "List, close, or reset persistent Codex threads (reset reloads ~/.codex/config.toml).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "action": ["type": "string", "enum": ["list", "close", "reset"]],
                    "thread_id": ["type": "string"],
                ],
                "required": ["action"],
                "additionalProperties": false,
            ],
        ],
        [
            "name": "codex_open_live_app",
            "description": "Bring the native macOS Gravdex desktop window to front and return server status.",
            "inputSchema": [
                "type": "object",
                "properties": ["open_browser": ["type": "boolean", "default": false]],
                "additionalProperties": false,
            ],
        ],
        [
            "name": "codex_open_monitor",
            "description": "Return Gravdex telemetry summary and quota status.",
            "inputSchema": [
                "type": "object",
                "properties": ["limit": ["type": "integer", "minimum": 1, "maximum": 100, "default": 20]],
                "additionalProperties": false,
            ],
        ],
        [
            "name": "codex_open_status",
            "description": "Return active Codex execution status and bound session wire.",
            "inputSchema": ["type": "object", "properties": [:], "additionalProperties": false],
        ],
    ]

    static var onBringWindowToFront: (() -> Void)?

    private static func formatHeader(_ res: [String: Any]) -> String {
        let model = (res["model"] as? String) ?? "unknown"
        let effort = (res["reasoning_effort"] as? String) ?? "default"
        let tier = (res["service_tier"] as? String) ?? ""
        let sandbox = (res["sandbox"] as? String) ?? "unknown"
        let tid = (res["thread_id"] as? String) ?? "none"
        let tierPart = tier.isEmpty ? "" : " | Tier: \(tier)"
        return "[Codex Model: \(model) | Reasoning: \(effort)\(tierPart) | Sandbox: \(sandbox) | Thread: \(tid)]"
    }

    static func handleMessage(engine: CodexEngine, message: [String: Any]) -> (statusCode: Int, response: [String: Any]?) {
        let method = (message["method"] as? String) ?? ""
        let params = (message["params"] as? [String: Any]) ?? [:]
        guard let reqId = message["id"] else {
            // Notification (e.g. notifications/initialized) -> HTTP 202 / no stdio reply
            return (202, nil)
        }
        engine.incrementMCPRequests()

        func ok(_ result: Any) -> (Int, [String: Any]?) {
            (200, ["jsonrpc": "2.0", "id": reqId, "result": result])
        }
        func err(_ code: Int, _ msg: String) -> (Int, [String: Any]?) {
            (200, ["jsonrpc": "2.0", "id": reqId, "error": ["code": code, "message": msg]])
        }

        switch method {
        case "initialize":
            let proto = (params["protocolVersion"] as? String) ?? "2025-03-26"
            return ok([
                "protocolVersion": proto,
                "capabilities": ["tools": [:], "resources": [:]],
                "serverInfo": serverInfo,
            ])
        case "ping":
            return ok([:])
        case "tools/list":
            return ok(["tools": toolsSchema])
        case "resources/list":
            return ok(["resources": []])
        case "tools/call":
            let name = (params["name"] as? String) ?? ""
            let args = (params["arguments"] as? [String: Any]) ?? [:]
            do {
                let (text, structured) = try dispatchTool(engine: engine, name: name, args: args)
                return ok([
                    "content": [["type": "text", "text": text]],
                    "structuredContent": structured,
                    "isError": false,
                ])
            } catch {
                return ok([
                    "content": [["type": "text", "text": error.localizedDescription]],
                    "isError": true,
                ])
            }
        default:
            return err(-32601, "Unknown method: \(method)")
        }
    }

    private static func jsonText(_ obj: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }

    private static func dispatchTool(engine: CodexEngine, name: String, args: [String: Any]) throws -> (String, [String: Any]) {
        func reqStr(_ key: String) throws -> String {
            guard let v = args[key] as? String, !v.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw NSError(domain: "GravdexMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "Missing required parameter '\(key)'."])
            }
            return v
        }

        switch name {
        case "codex_list_models":
            let res = try engine.listModels()
            return ("[Gravdex Models]\n\(jsonText(res))", res)

        case "codex_ask":
            let res = try engine.ask(
                prompt: try reqStr("prompt"),
                cwd: args["cwd"] as? String,
                model: args["model"] as? String,
                effort: args["reasoning_effort"] as? String,
                threadId: args["thread_id"] as? String,
                timeoutSec: (args["timeout_sec"] as? Double) ?? 600
            )
            return ("\(formatHeader(res))\n\((res["text"] as? String) ?? "")", res)

        case "codex_run_task":
            let res = try engine.runTask(
                prompt: try reqStr("prompt"),
                cwd: try reqStr("cwd"),
                model: args["model"] as? String,
                effort: args["reasoning_effort"] as? String,
                sandbox: (args["sandbox"] as? String) ?? "workspace-write",
                threadId: args["thread_id"] as? String,
                timeoutSec: (args["timeout_sec"] as? Double) ?? 900
            )
            return ("\(formatHeader(res.dict))\n\(res.text)", res.dict)

        case "codex_start_task":
            let job = try engine.startTask(
                prompt: try reqStr("prompt"),
                cwd: try reqStr("cwd"),
                model: args["model"] as? String,
                effort: args["reasoning_effort"] as? String,
                sandbox: (args["sandbox"] as? String) ?? "workspace-write",
                threadId: args["thread_id"] as? String,
                timeoutSec: (args["timeout_sec"] as? Double) ?? 1800
            )
            let d = job.toDict()
            return ("\(formatHeader(d))\n\(jsonText(d))", d)

        case "codex_task_status":
            let job = try engine.taskStatus(jobId: try reqStr("job_id"))
            let d = job.toDict()
            return ("\(formatHeader(d))\n\(jsonText(d))", d)

        case "codex_wait_task":
            let job = try engine.waitTask(
                jobId: try reqStr("job_id"),
                maxWaitSec: (args["max_wait_sec"] as? Double) ?? 120
            )
            let d = job.toDict()
            return ("\(formatHeader(d))\n\(jsonText(d))", d)

        case "codex_list_jobs":
            let limit = (args["limit"] as? Int) ?? 20
            let (_, jobs) = engine.listMergedJobs(limit: limit)
            let running = jobs.filter { $0.status == "running" }.count
            let out: [String: Any] = [
                "count": jobs.count,
                "running_count": running,
                "mcp_endpoint": GravdexMeta.mcpURLString,
                "jobs": jobs.map { $0.toDict() },
            ]
            return ("[Gravdex Jobs | Total: \(jobs.count) | Running: \(running)]\n\(jsonText(out))", out)

        case "codex_cancel_task":
            let job = try engine.cancelTask(jobId: try reqStr("job_id"))
            let d = job.toDict()
            return ("[Gravdex Cancelled | Job: \(job.job_id)]\n\(jsonText(d))", d)

        case "codex_manage_threads":
            let res = try engine.manageThreads(action: try reqStr("action"), threadId: args["thread_id"] as? String)
            return ("[Gravdex Threads]\n\(jsonText(res))", res)

        case "codex_open_live_app", "codex_open_monitor", "codex_open_status":
            DispatchQueue.main.async { onBringWindowToFront?() }
            let (_, jobs) = engine.listMergedJobs(limit: 20)
            let rt = engine.buildRuntimeSnapshot()
            let out: [String: Any] = [
                "app": GravdexMeta.appName,
                "version": GravdexMeta.version,
                "mcp_endpoint": rt.mcpEndpoint,
                "pid": rt.appPid,
                "rss_mb": rt.appRssMb,
                "running_count": jobs.filter { $0.status == "running" }.count,
                "total_jobs": jobs.count,
            ]
            return ("[Gravdex Native App | MCP: \(rt.mcpEndpoint) | PID: \(rt.appPid)]\n\(jsonText(out))", out)

        default:
            throw NSError(domain: "GravdexMCP", code: 404, userInfo: [NSLocalizedDescriptionKey: "Unknown tool: \(name)"])
        }
    }
}

// MARK: - Pure Swift Zero-Dependency Localhost HTTP/1.1 Server (127.0.0.1:18923)

final class LocalMCPHTTPServer {
    private let engine: CodexEngine
    let port: UInt16
    private var serverFD: Int32 = -1
    private var running = false
    private let defaultSessionId = "gravdex-local-session"

    init(engine: CodexEngine, port: Int = GravdexMeta.defaultPort) {
        self.engine = engine
        self.port = UInt16(port)
    }

    func start() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "GravdexHTTP", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "socket() failed"])
        }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            let e = errno
            close(fd)
            throw NSError(domain: "GravdexHTTP", code: Int(e), userInfo: [
                NSLocalizedDescriptionKey: "端口 127.0.0.1:\(port) 已被占用 (errno=\(e))，请先释放原进程后重启 Gravdex。",
            ])
        }
        guard listen(fd, 64) == 0 else {
            let e = errno
            close(fd)
            throw NSError(domain: "GravdexHTTP", code: Int(e), userInfo: [NSLocalizedDescriptionKey: "listen() failed"])
        }

        self.serverFD = fd
        self.running = true
        engine.setMCPListening(true)
        engine.recordDiag(source: "mcp", level: "info", message: "纯 Swift MCP Streamable HTTP 已监听 http://127.0.0.1:\(port)/mcp")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
    }

    func stop() {
        running = false
        let fd = serverFD
        serverFD = -1
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            close(fd)
        }
        engine.setMCPListening(false)
    }

    private func acceptLoop(listenFD: Int32) {
        while running {
            var clientAddr = sockaddr_in()
            var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFD, $0, &addrLen)
                }
            }
            if clientFD < 0 {
                if !running { break }
                continue
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { close(fd) }
        var tv = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        guard let req = readHTTPRequest(fd: fd) else { return }

        // DNS rebinding / cross-origin guard per MCP Streamable HTTP security spec
        if let origin = req.headers["origin"], !origin.isEmpty {
            if let u = URL(string: origin), let h = u.host, h != "127.0.0.1", h != "localhost" {
                sendHTTP(fd: fd, status: 403, reason: "Forbidden", body: Data("{\"error\":\"Cross-origin denied\"}".utf8))
                return
            }
        }

        let path = req.path.split(separator: "?").first.map(String.init) ?? req.path

        if path == "/mcp" {
            let activeSessionId = (req.headers["mcp-session-id"]?.isEmpty == false) ? req.headers["mcp-session-id"]! : defaultSessionId
            if req.method == "POST" {
                guard let parsed = try? JSONSerialization.jsonObject(with: req.body) else {
                    sendHTTP(fd: fd, status: 400, reason: "Bad Request", body: Data("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Parse error\"}}".utf8))
                    return
                }
                if let batch = parsed as? [[String: Any]] {
                    var responses: [[String: Any]] = []
                    for item in batch {
                        let (_, r) = MCPDispatcher.handleMessage(engine: engine, message: item)
                        if let resp = r { responses.append(resp) }
                    }
                    if responses.isEmpty {
                        sendHTTP(fd: fd, status: 202, reason: "Accepted", body: Data(), extraHeaders: ["Mcp-Session-Id": activeSessionId])
                    } else if let data = try? JSONSerialization.data(withJSONObject: responses) {
                        sendHTTP(fd: fd, status: 200, reason: "OK", body: data, extraHeaders: ["Mcp-Session-Id": activeSessionId])
                    }
                    return
                }
                if let single = parsed as? [String: Any] {
                    let (code, resp) = MCPDispatcher.handleMessage(engine: engine, message: single)
                    if code == 202 || resp == nil {
                        sendHTTP(fd: fd, status: 202, reason: "Accepted", body: Data(), extraHeaders: ["Mcp-Session-Id": activeSessionId])
                    } else if let r = resp, let data = try? JSONSerialization.data(withJSONObject: r) {
                        sendHTTP(fd: fd, status: 200, reason: "OK", body: data, extraHeaders: ["Mcp-Session-Id": activeSessionId])
                    }
                    return
                }
                sendHTTP(fd: fd, status: 400, reason: "Bad Request", body: Data("{\"error\":\"Invalid JSON-RPC\"}".utf8))
                return
            }
            if req.method == "DELETE" {
                sendHTTP(fd: fd, status: 200, reason: "OK", body: Data("{\"ok\":true}".utf8))
                return
            }
            if req.method == "GET" {
                sendHTTP(fd: fd, status: 405, reason: "Method Not Allowed", body: Data(), extraHeaders: ["Allow": "POST, DELETE"])
                return
            }
        }

        if req.method == "GET" && path == "/api/ping" {
            let obj: [String: Any] = [
                "ok": true,
                "app": "codex-live-command-center",
                "brand": GravdexMeta.appName,
                "runtime": "pure_swift_native",
                "version": GravdexMeta.version,
                "pid": Int(getpid()),
                "mcp_endpoint": GravdexMeta.mcpURLString,
            ]
            sendJSON(fd: fd, status: 200, obj: obj)
            return
        }

        if req.method == "GET" && path == "/api/health" {
            sendJSON(fd: fd, status: 200, obj: engine.doctorReport())
            return
        }

        if req.method == "GET" && path == "/api/runtime" {
            let rt = engine.buildRuntimeSnapshot()
            sendJSON(fd: fd, status: 200, obj: [
                "app_pid": rt.appPid,
                "app_uptime_sec": rt.appUptimeSec,
                "app_rss_mb": rt.appRssMb,
                "mcp_endpoint": rt.mcpEndpoint,
                "mcp_requests_served": rt.mcpRequestsServed,
                "codex_state": rt.codexState,
                "codex_pid": rt.codexPid as Any,
                "default_model": rt.defaultModel,
                "default_effort": rt.defaultEffort,
                "service_tier": rt.serviceTier,
                "active_writers_count": rt.activeWriters.count,
            ])
            return
        }

        sendJSON(fd: fd, status: 404, obj: ["error": "Not found"])
    }

    private struct HTTPReq {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    private func readHTTPRequest(fd: Int32) -> HTTPReq? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        let sep = Data("\r\n\r\n".utf8)
        var headerEnd: Range<Data.Index>?

        while headerEnd == nil {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<n])
            if buffer.count > 65536 { return nil }
            headerEnd = buffer.range(of: sep)
        }
        guard let hEnd = headerEnd else { return nil }
        guard let headStr = String(data: buffer[..<hEnd.lowerBound], encoding: .utf8) else { return nil }
        let lines = headStr.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let path = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        let contentLen = Int(headers["content-length"] ?? "0") ?? 0
        if contentLen > 8 * 1024 * 1024 { return nil }
        var body = Data(buffer[hEnd.upperBound...])
        while body.count < contentLen {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { break }
            body.append(contentsOf: chunk[0..<n])
        }
        if body.count > contentLen && contentLen > 0 {
            body = body.prefix(contentLen)
        }
        return HTTPReq(method: method, path: path, headers: headers, body: body)
    }

    private func sendJSON(fd: Int32, status: Int, obj: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        let reason = status == 200 ? "OK" : (status == 404 ? "Not Found" : "Error")
        sendHTTP(fd: fd, status: status, reason: reason, body: data)
    }

    private func sendHTTP(fd: Int32, status: Int, reason: String, body: Data, extraHeaders: [String: String] = [:]) {
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: application/json; charset=utf-8\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Connection: close\r\n"
        for (k, v) in extraHeaders { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        var full = Data(head.utf8)
        full.append(body)
        full.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < full.count {
                let n = Darwin.send(fd, ptr.advanced(by: sent), full.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }
}
