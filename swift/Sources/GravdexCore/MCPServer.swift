// Gravdex — Pure Swift Zero-Dependency MCP Streamable HTTP + Stdio Server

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
                    "service_tier": ["type": "string"],
                    "agy_conversation_id": ["type": "string"],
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
                    "service_tier": ["type": "string"],
                    "agy_conversation_id": ["type": "string"],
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
                    "service_tier": ["type": "string"],
                    "agy_conversation_id": ["type": "string"],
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
        let sandbox = (res["effective_sandbox"] as? String) ?? (res["sandbox"] as? String) ?? "unknown"
        let tid = (res["thread_id"] as? String) ?? "none"
        let tierPart = tier.isEmpty ? "" : " | Tier: \(tier)"
        return "[Codex Model: \(model) | Reasoning: \(effort)\(tierPart) | effective_sandbox: \(sandbox) | Thread: \(tid)]"
    }

    static func process(data: Data, engine: CodexEngine) -> Any? {
        func error(_ code: Int) -> [String: Any] {
            ["jsonrpc": "2.0", "id": NSNull(), "error": ["code": code, "message": code == -32700 ? "Parse error" : "Invalid Request"]]
        }
        guard let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return error(-32700) }
        func single(_ value: Any) -> [String: Any]? {
            guard let msg = value as? [String: Any], msg["jsonrpc"] as? String == "2.0",
                  msg["method"] is String || (msg["id"] != nil && (msg["result"] != nil || msg["error"] != nil)) else { return error(-32600) }
            return handleMessage(engine: engine, message: msg).response
        }
        if let items = object as? [Any] {
            guard !items.isEmpty else { return error(-32600) }
            let responses = items.compactMap(single)
            return responses.isEmpty ? nil : responses
        }
        return single(object)
    }

    static func handleMessage(engine: CodexEngine, message: [String: Any]) -> (statusCode: Int, response: [String: Any]?) {
        let method = (message["method"] as? String) ?? ""
        let params = (message["params"] as? [String: Any]) ?? [:]
        if message["method"] == nil, message["result"] != nil || message["error"] != nil { return (202, nil) }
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
                "protocolVersion": ["2024-11-05", "2025-03-26", "2025-06-18"].contains(proto) ? proto : "2025-06-18",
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
            if key == "job_id" && !JobFileStore.validID(v) { throw POSIXError(.EINVAL) }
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
                serviceTier: args["service_tier"] as? String,
                threadId: args["thread_id"] as? String,
                agyId: args["agy_conversation_id"] as? String,
                timeoutSec: max(10, min(7200, (args["timeout_sec"] as? Double) ?? 600))
            )
            return ("\(formatHeader(res))\n\((res["text"] as? String) ?? "")", res)

        case "codex_run_task":
            let res = try engine.runTask(
                prompt: try reqStr("prompt"),
                cwd: try reqStr("cwd"),
                model: args["model"] as? String,
                effort: args["reasoning_effort"] as? String,
                serviceTier: args["service_tier"] as? String,
                sandbox: (args["sandbox"] as? String) ?? "workspace-write",
                threadId: args["thread_id"] as? String,
                timeoutSec: max(10, min(7200, (args["timeout_sec"] as? Double) ?? 900)),
                agyId: args["agy_conversation_id"] as? String
            )
            return ("\(formatHeader(res.dict))\n\(res.text)", res.dict)

        case "codex_start_task":
            let job = try engine.startTask(
                prompt: try reqStr("prompt"),
                cwd: try reqStr("cwd"),
                model: args["model"] as? String,
                effort: args["reasoning_effort"] as? String,
                serviceTier: args["service_tier"] as? String,
                sandbox: (args["sandbox"] as? String) ?? "workspace-write",
                threadId: args["thread_id"] as? String,
                timeoutSec: max(10, min(7200, (args["timeout_sec"] as? Double) ?? 1800)),
                agyId: args["agy_conversation_id"] as? String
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
            let limit = max(1, min(100, (args["limit"] as? Int) ?? 20))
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

        case "codex_open_monitor":
            let (stats, jobs) = engine.listMergedJobs(limit: max(1, min(100, (args["limit"] as? Int) ?? 20)))
            let counters: [String: Any] = [
                "today_calls": stats.todayCalls, "total_calls": stats.totalCalls, "success_count": stats.successCount,
                "failed_count": stats.failedCount, "avg_duration_ms": stats.avgDurationMs, "p95_duration_ms": stats.p95DurationMs,
                "total_tokens": stats.totalTokens, "input_tokens": stats.inputTokens, "output_tokens": stats.outputTokens,
                "cached_input_tokens": stats.cachedInputTokens, "reasoning_output_tokens": stats.reasoningOutputTokens,
                "cache_hit_rate": stats.cacheHitRate,
                "daily_7d": stats.daily7d.map { ["date": $0.date, "calls": $0.calls, "tokens": $0.tokens, "failed": $0.failed] },
                "by_model": stats.byModel.map { ["model": $0.model, "calls": $0.calls, "total_tokens": $0.totalTokens, "efforts": $0.efforts] }
            ]
            let out: [String: Any] = ["stats": counters, "quota": engine.getCachedQuota()?.toDict() as Any,
                                      "jobs": jobs.map { $0.toDict() }]
            return (jsonText(out), out)
        case "codex_open_status":
            let rt = engine.buildRuntimeSnapshot()
            let bindings = try JSONEncoder().encode(engine.bindingStore.loadDocument().bindings)
            let out: [String: Any] = ["codex_state": rt.codexState, "pid": rt.appPid,
                "active_writers": rt.activeWriters.map { ["cwd": $0.cwd, "owner_id": $0.ownerId] },
                "active_tasks": engine.listMergedJobs(limit: Int.max).1.filter { !$0.isTerminal }.map { $0.toDict() },
                "bindings": try JSONSerialization.jsonObject(with: bindings)]
            return (jsonText(out), out)
        case "codex_open_live_app":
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
    let port: Int
    private var serverFD: Int32 = -1
    private let lock = NSLock()
    private let lifecycleLock = NSLock()
    private let acceptEnded = DispatchGroup()
    private var clients = Set<Int32>()
    private var wakeWriter: Int32 = -1
    private var actualPort: UInt16 = 0
    var boundPort: UInt16 { lock.withLock { actualPort } }

    init(engine: CodexEngine, port: Int = GravdexMeta.defaultPort) {
        self.engine = engine
        self.port = port
    }

    func start() throws {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        Darwin.signal(SIGPIPE, SIG_IGN)
        lock.lock()
        defer { lock.unlock() }
        guard let bindPort = UInt16(exactly: port) else { throw POSIXError(.EINVAL) }
        guard serverFD < 0 else { return }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "GravdexHTTP", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "socket() failed"])
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, 4)
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = bindPort.bigEndian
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
                NSLocalizedDescriptionKey: GravdexL10n.text(
                    "端口 127.0.0.1:\(port) 已被占用 (errno=\(e))，请先释放原进程后重启 Gravdex。",
                    "Port 127.0.0.1:\(port) is already in use (errno=\(e)). Release the existing process and restart Gravdex."
                ),
            ])
        }
        guard listen(fd, 64) == 0 else {
            let e = errno
            close(fd)
            throw NSError(domain: "GravdexHTTP", code: Int(e), userInfo: [NSLocalizedDescriptionKey: "listen() failed"])
        }

        var wake = [Int32](repeating: -1, count: 2)
        guard pipe(&wake) == 0 else {
            let error = errno
            close(fd)
            throw POSIXError(.init(rawValue: error) ?? .EIO)
        }
        for end in wake { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        let wakeReader = wake[0]
        wakeWriter = wake[1]
        self.serverFD = fd
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &addr) { ptr in
            _ = ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
        }
        actualPort = UInt16(bigEndian: addr.sin_port)
        engine.setMCPListening(true)
        engine.recordDiag(source: "mcp", level: "info", message: "Pure Swift MCP Streamable HTTP listening at http://127.0.0.1:\(actualPort)/mcp")

        acceptEnded.enter()
        let thread = Thread {
            defer { self.acceptEnded.leave() }
            self.acceptLoop(listenFD: fd, wakeReader: wakeReader)
        }
        thread.name = "Gravdex.accept"
        thread.start()
    }

    func stop() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        lock.withLock {
            guard serverFD >= 0 else { return }
            close(wakeWriter)
            wakeWriter = -1
            for client in clients { Darwin.shutdown(client, SHUT_RDWR) }
            serverFD = -1
            actualPort = 0
            engine.setMCPListening(false)
        }
        acceptEnded.wait()
    }

    private func acceptLoop(listenFD: Int32, wakeReader: Int32) {
        defer {
            close(wakeReader)
            lock.withLock {
                if serverFD == listenFD {
                    close(wakeWriter)
                    wakeWriter = -1
                    serverFD = -1
                    actualPort = 0
                    engine.setMCPListening(false)
                }
                close(listenFD)
            }
        }
        _ = fcntl(listenFD, F_SETFL, O_NONBLOCK)
        var readiness = [listenFD, wakeReader].map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        while lock.withLock({ serverFD == listenFD }) {
            let ready = poll(&readiness, 2, -1)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 && readiness[1].revents == 0 else { break }
            var clientAddr = sockaddr_in()
            var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFD, $0, &addrLen)
                }
            }
            if clientFD < 0 {
                let error = errno
                if [EMFILE, ENFILE, ENOBUFS, ENOMEM].contains(error) { usleep(50000) }
                else if ![EINTR, ECONNABORTED, EAGAIN].contains(error) { break }
                continue
            }
            _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)
            var yes: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, 4)
            lock.lock()
            guard serverFD == listenFD else { lock.unlock(); close(clientFD); break }
            guard clients.count < 64 else { lock.unlock(); close(clientFD); continue }
            _ = fcntl(clientFD, F_SETFL, 0)
            clients.insert(clientFD)
            lock.unlock()
            let thread = Thread {
                defer { self.lock.withLock { self.clients.remove(clientFD); close(clientFD) } }
                HTTPConnection(fd: clientFD, engine: self.engine, port: self.boundPort).run()
            }
            thread.name = "Gravdex.http"
            thread.start()
        }
    }
}

private final class HTTPConnection {
    let fd: Int32
    let engine: CodexEngine
    let port: UInt16
    var buffer = Data()
    var closing = false
    private let defaultSessionId = "gravdex-local-session"

    init(fd: Int32, engine: CodexEngine, port: UInt16) {
        self.fd = fd
        self.engine = engine
        self.port = port
    }

    func run() {
        var tv = timeval(tv_sec: 30, tv_usec: 0)
        for opt in [SO_RCVTIMEO, SO_SNDTIMEO] {
            setsockopt(fd, SOL_SOCKET, opt, &tv, socklen_t(MemoryLayout<timeval>.size))
        }
        while !closing, let req = readHTTPRequest() {
            closing = req.headers["connection"]?.lowercased().split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces) == "close" } == true
            respond(req)
        }
    }

    private func respond(_ req: HTTPReq) {
        let authority = #"(?:localhost|127\.0\.0\.1|\[::1\])(?::[0-9]{1,5})?"#
        func matches(_ value: String?, _ pattern: String) -> Bool {
            guard let value, value.range(of: "^(?:" + pattern + ")$", options: [.regularExpression, .caseInsensitive]) != nil,
                  let url = URLComponents(string: value.contains("://") ? value : "http://" + value), url.host != nil else { return false }
            return url.port.map { (0...65535).contains($0) } ?? true
        }
        guard matches(req.headers["host"], authority),
              req.headers["origin"].map({ matches($0, "https?://" + authority) }) ?? true else {
            closing = true
            sendHTTP(fd: fd, status: 403, reason: "Forbidden", body: Data())
            return
        }
        let path = req.path.split(separator: "?").first.map(String.init) ?? req.path

        if path == "/mcp" {
            let activeSessionId = (req.headers["mcp-session-id"]?.isEmpty == false) ? req.headers["mcp-session-id"]! : defaultSessionId
            if req.method == "POST" {
                let headers = ["Mcp-Session-Id": activeSessionId]
                guard let reply = MCPDispatcher.process(data: req.body, engine: engine) else {
                    sendHTTP(fd: fd, status: 202, reason: "Accepted", body: Data(), extraHeaders: headers)
                    return
                }
                guard JSONSerialization.isValidJSONObject(reply), let data = try? JSONSerialization.data(withJSONObject: reply) else {
                    sendHTTP(fd: fd, status: 500, reason: "Internal Server Error", body: Data())
                    return
                }
                let code = ((reply as? [String: Any])?["error"] as? [String: Any])?["code"] as? Int
                sendHTTP(fd: fd, status: code == -32700 ? 400 : 200, reason: code == -32700 ? "Bad Request" : "OK", body: data, extraHeaders: headers)
                return
            }
            if req.method == "DELETE" {
                sendHTTP(fd: fd, status: 200, reason: "OK", body: Data("{\"ok\":true}".utf8))
                return
            }
            do {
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
                "mcp_endpoint": "http://127.0.0.1:\(port)/mcp",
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
                "mcp_endpoint": "http://127.0.0.1:\(port)/mcp",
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

    private func fill() -> Bool {
        var chunk = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { return false }
            buffer.append(contentsOf: chunk.prefix(n))
            return true
        }
    }

    private func line(limit: Int) -> String? {
        var pos = buffer.startIndex
        while true {
            if let end = buffer[pos...].firstIndex(of: 10) {
                guard end > buffer.startIndex, end - buffer.startIndex <= limit, buffer[end - 1] == 13 else { return nil }
                let value = String(data: buffer[..<(end - 1)], encoding: .utf8)
                buffer = buffer.dropFirst(end - buffer.startIndex + 1)
                return value
            }
            guard buffer.count <= limit else { return nil }
            pos = buffer.endIndex
            guard fill() else { return nil }
        }
    }

    private func take(_ count: Int) -> Data? {
        while buffer.count < count { if !fill() { return nil } }
        let bytes = buffer.prefix(count)
        buffer = buffer.dropFirst(count)
        return bytes
    }

    private func readHTTPRequest() -> HTTPReq? {
        guard let first = line(limit: 8192) else { return nil }
        let parts = first.split(separator: " ")
        guard parts.count == 3, parts[2] == "HTTP/1.1" else { return nil }
        var headers: [String: String] = [:]
        var remaining = 65536
        while true {
            guard let field = line(limit: remaining) else { return nil }
            if field.isEmpty { break }
            remaining -= field.utf8.count + 2
            guard remaining > 0, let colon = field.firstIndex(of: ":") else { return nil }
            let key = field[..<colon].lowercased()
            guard !key.isEmpty, key.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
                  headers[key] == nil else { return nil }
            headers[key] = field[field.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let maximum = 8 * 1024 * 1024
        let raw = headers["content-length"] ?? "0"
        guard raw.utf8.allSatisfy({ (48...57).contains($0) }), let length = Int(raw), length <= maximum else { return nil }
        let transfer = headers["transfer-encoding"]?.lowercased()
        guard transfer == nil || (transfer == "chunked" && headers["content-length"] == nil) else { return nil }
        if headers["expect"]?.lowercased() == "100-continue" { write(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)) }
        var body = Data()
        if transfer != nil {
            while true {
                guard let text = line(limit: 1024), let hex = text.components(separatedBy: ";").first,
                      !hex.isEmpty, hex.allSatisfy(\.isHexDigit), let n = Int(hex, radix: 16), n <= maximum - body.count else { return nil }
                if n == 0 { guard line(limit: 2) == "" else { return nil }; break }
                guard let bytes = take(n), take(2) == Data([13, 10]) else { return nil }
                body.append(bytes)
            }
        } else {
            guard let bytes = take(length) else { return nil }
            body = bytes
        }
        return HTTPReq(method: String(parts[0]), path: String(parts[1]), headers: headers, body: body)
    }

    private func sendJSON(fd: Int32, status: Int, obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { sendHTTP(fd: fd, status: 500, reason: "Internal Server Error", body: Data()); return }
        let reason = status == 200 ? "OK" : (status == 404 ? "Not Found" : "Error")
        sendHTTP(fd: fd, status: status, reason: reason, body: data)
    }

    private func sendHTTP(fd: Int32, status: Int, reason: String, body: Data, extraHeaders: [String: String] = [:]) {
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        if !body.isEmpty { head += "Content-Type: application/json; charset=utf-8\r\n" }
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += closing ? "Connection: close\r\n" : "Connection: keep-alive\r\n"
        for (k, v) in extraHeaders { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        write(Data(head.utf8))
        write(body)
    }

    private func write(_ data: Data) {
        data.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = Darwin.send(fd, ptr.advanced(by: sent), data.count - sent, 0)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { closing = true; break }
                sent += n
            }
        }
    }
}
