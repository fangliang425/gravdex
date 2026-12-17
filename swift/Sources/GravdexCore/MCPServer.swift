// Gravdex — Pure Swift Zero-Dependency MCP Streamable HTTP + Stdio Server

import Darwin
import Foundation

// MARK: - MCP JSON-RPC 2.0 Dispatcher (Shared by Streamable HTTP /mcp & --mcp-stdio)

enum MCPDispatcher {
    static let serverInfo: [String: Any] = [
        "name": "gravdex-codex-mcp",
        "version": GravdexMeta.version,
    ]

    private static let turnTimeoutSchema: [String: Any] = [
        "type": "number", "minimum": TurnTimeout.minimumSeconds, "maximum": TurnTimeout.maximumSeconds,
        "default": TurnTimeout.defaultSeconds, "description": "Seconds without Codex turn activity. Progress resets the idle timer."
    ]
    static let toolsSchema: [[String: Any]] = definitions.map { definition in
        guard let name = definition["name"] as? String, WireAccess.scoped.contains(name),
              var input = definition["inputSchema"] as? [String: Any],
              var properties = input["properties"] as? [String: Any] else { return definition }
        var result = definition
        for key in ["cwd", "thread_id", "agy_conversation_id", "binding_id", "wire_proof"] where properties[key] == nil {
            properties[key] = ["type": "string", "description": "Supplied automatically by the Gravdex hook."]
        }
        input["properties"] = properties
        if ReplyCard.tools.contains(name) {
            result["_meta"] = ["ui": ["resourceUri": ReplyCard.uri]]
        }
        result["inputSchema"] = input
        return result
    }

    private static let definitions: [[String: Any]] = [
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
                    "binding_id": ["type": "string", "description": "Wire ID supplied by Gravdex when routing a bound call."],
                    "reasoning_effort": ["type": "string", "enum": ["low", "medium", "high", "xhigh", "max", "ultra"]],
                    "thread_id": ["type": "string"],
                    "timeout_sec": turnTimeoutSchema,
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
                    "binding_id": ["type": "string", "description": "Wire ID supplied by Gravdex when routing a bound call."],
                    "reasoning_effort": ["type": "string", "enum": ["low", "medium", "high", "xhigh", "max", "ultra"]],
                    "sandbox": ["type": "string", "enum": ["workspace-write", "read-only"], "default": "workspace-write"],
                    "thread_id": ["type": "string"],
                    "timeout_sec": turnTimeoutSchema,
                ],
                "required": ["prompt", "cwd"],
                "additionalProperties": false,
            ],
        ],
        [
            "name": "codex_start_task",
            "description": "Start an asynchronous task. Use codex_wait_task for its reply card, or run the returned wait_command unchanged in the background and call codex_task_status once on completion.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "prompt": ["type": "string", "minLength": 1],
                    "cwd": ["type": "string", "minLength": 1],
                    "model": ["type": "string"],
                    "service_tier": ["type": "string"],
                    "agy_conversation_id": ["type": "string"],
                    "binding_id": ["type": "string", "description": "Wire ID supplied by Gravdex when routing a bound call."],
                    "reasoning_effort": ["type": "string", "enum": ["low", "medium", "high", "xhigh", "max", "ultra"]],
                    "sandbox": ["type": "string", "enum": ["workspace-write", "read-only"], "default": "workspace-write"],
                    "thread_id": ["type": "string"],
                    "timeout_sec": turnTimeoutSchema,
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
            "description": "List the persistent Codex thread for this connection. Manage ownership in Gravdex.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "action": ["type": "string", "enum": ["list"]],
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

    private static func isValidRPCId(_ value: Any) -> Bool {
        if value is String || value is NSNull { return true }
        if let num = value as? NSNumber {
            return CFGetTypeID(num) != CFBooleanGetTypeID()
        }
        return false
    }

    static func process(data: Data, engine: CodexEngine, cards: InlineCards? = nil) -> Any? {
        func error(_ code: Int) -> [String: Any] {
            ["jsonrpc": "2.0", "id": NSNull(), "error": ["code": code, "message": code == -32700 ? "Parse error" : "Invalid Request"]]
        }
        guard let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return error(-32700) }
        func single(_ value: Any) -> [String: Any]? {
            guard let msg = value as? [String: Any], msg["jsonrpc"] as? String == "2.0",
                  msg["method"] is String || (msg["id"] != nil && (msg["result"] != nil || msg["error"] != nil)) else { return error(-32600) }
            if let id = msg["id"], !isValidRPCId(id) { return error(-32600) }
            return handleMessage(engine: engine, message: msg, cards: cards).response
        }
        if let items = object as? [Any] {
            guard !items.isEmpty else { return error(-32600) }
            let responses = items.compactMap(single)
            return responses.isEmpty ? nil : responses
        }
        return single(object)
    }

    static func handleMessage(engine: CodexEngine, message: [String: Any], cards: InlineCards? = nil) -> (statusCode: Int, response: [String: Any]?) {
        let method = (message["method"] as? String) ?? ""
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

        let params: [String: Any]
        if let rawParams = message["params"], !(rawParams is NSNull) {
            guard let dict = rawParams as? [String: Any] else {
                return err(-32602, "Invalid params")
            }
            params = dict
        } else {
            params = [:]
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
            return ok(["tools": cards == nil ? toolsSchema : InlineCards.tools])
        case "resources/list":
            return ok(["resources": [["uri": ReplyCard.uri, "mimeType": ReplyCard.mime, "name": "Codex reply"]]])
        case "resources/read":
            guard params["uri"] as? String == ReplyCard.uri else { return err(-32002, "Resource not found") }
            return ok(["contents": [["uri": ReplyCard.uri, "mimeType": ReplyCard.mime, "text": ReplyCard.html]]])
        case "tools/call":
            let name = (params["name"] as? String) ?? ""
            let args = (params["arguments"] as? [String: Any]) ?? [:]
            do {
                if let cards { return ok(try cards.call(message: message, name: name, args: args)) }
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
            guard let v = args[key] as? String, !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw NSError(domain: "GravdexMCP", code: 400, userInfo: [NSLocalizedDescriptionKey: "Missing required parameter '\(key)'."])
            }
            if key == "job_id" && !JobFileStore.validID(v) { throw POSIXError(.EINVAL) }
            return v
        }
        func clampedTimeout(_ key: String, fallback: Double, min lo: Double, max hi: Double) -> Double {
            guard let v = args[key] as? Double, v.isFinite else { return fallback }
            return Swift.max(lo, Swift.min(hi, v))
        }
        func turnTimeout() -> TimeInterval {
            clampedTimeout("timeout_sec", fallback: Double(TurnTimeout.defaultSeconds),
                           min: Double(TurnTimeout.minimumSeconds), max: Double(TurnTimeout.maximumSeconds))
        }

        // Only absent routing options may use a default. A malformed value
        // must never select another conversation or grant write access.
        for key in ["sandbox", "agy_conversation_id", "thread_id", "cwd", "binding_id"] where args[key] != nil {
            _ = try reqStr(key)
        }
        let scope = try WireAccess.verified(tool: name, args: args, store: engine.bindingStore)
        func currentWire() throws -> SessionBinding {
            guard let current = try engine.bindingStore.resolveBinding(agyId: scope.agy_conversation_id, cwd: scope.cwd),
                  scope.sameConnection(as: current), scope.rules == current.rules else { throw POSIXError(.EACCES) }
            return scope
        }
        func owned(_ job: JobRecord) throws -> JobRecord {
            let wire = try currentWire()
            guard wire.owns(job) else { throw POSIXError(.EACCES) }
            return job
        }
        if name == "codex_wait_task" || name == "codex_cancel_task" {
            _ = try owned(engine.taskStatus(jobId: reqStr("job_id")))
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
                timeoutSec: turnTimeout(), expectedWire: args["binding_id"] as? String
            )
            guard try currentWire().codex_thread_id == res["thread_id"] as? String else { throw POSIXError(.EACCES) }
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
                timeoutSec: turnTimeout(),
                agyId: args["agy_conversation_id"] as? String, expectedWire: args["binding_id"] as? String
            )
            guard try currentWire().codex_thread_id == res.dict["thread_id"] as? String else { throw POSIXError(.EACCES) }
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
                timeoutSec: turnTimeout(),
                agyId: args["agy_conversation_id"] as? String, expectedWire: args["binding_id"] as? String
            )
            let d = job.toDict()
            return ("\(formatHeader(d))\n\(jsonText(d))", d)

        case "codex_task_status":
            let job = try owned(engine.taskStatus(jobId: reqStr("job_id")))
            let d = job.toDict()
            return ("\(formatHeader(d))\n\(jsonText(d))", d)

        case "codex_wait_task":
            let job = try owned(engine.waitTask(
                jobId: try reqStr("job_id"),
                maxWaitSec: clampedTimeout("max_wait_sec", fallback: 120, min: 1, max: 300)
            ))
            let d = job.toDict()
            return ("\(formatHeader(d))\n\(jsonText(d))", d)

        case "codex_list_jobs":
            let limit = max(1, min(100, (args["limit"] as? Int) ?? 20))
            let (_, jobs) = try engine.scopedJobs(for: currentWire(), limit: limit)
            let running = jobs.filter { $0.status == "running" }.count
            let out: [String: Any] = [
                "count": jobs.count,
                "running_count": running,
                "mcp_endpoint": GravdexMeta.mcpURLString,
                "jobs": jobs.map { $0.toDict() },
            ]
            return ("[Gravdex Jobs | Total: \(jobs.count) | Running: \(running)]\n\(jsonText(out))", out)

        case "codex_cancel_task":
            let job = try owned(engine.cancelTask(jobId: reqStr("job_id"), expectedWire: currentWire().id))
            let d = job.toDict()
            return ("[Gravdex Cancelled | Job: \(job.job_id)]\n\(jsonText(d))", d)

        case "codex_manage_threads":
            let wire = try currentWire()
            guard try reqStr("action") == "list" else { throw POSIXError(.EACCES) }
            let all = try engine.manageThreads(action: "list")["threads"] as? [[String: Any]] ?? []
            let threads = all.filter { $0["thread_id"] as? String == wire.codex_thread_id }
            let res: [String: Any] = ["action": "list", "count": threads.count, "threads": threads]
            return ("[Gravdex Threads]\n\(jsonText(res))", res)

        case "codex_open_monitor":
            let (stats, jobs) = try engine.scopedJobs(for: currentWire(), limit: max(1, min(100, (args["limit"] as? Int) ?? 20)))
            let counters: [String: Any] = [
                "today_calls": stats.todayCalls, "total_calls": stats.totalCalls, "success_count": stats.successCount,
                "failed_count": stats.failedCount, "avg_duration_ms": stats.avgDurationMs, "p95_duration_ms": stats.p95DurationMs,
                "total_tokens": stats.totalTokens, "input_tokens": stats.inputTokens, "output_tokens": stats.outputTokens,
                "cached_input_tokens": stats.cachedInputTokens, "reasoning_output_tokens": stats.reasoningOutputTokens,
                "cache_hit_rate": stats.cacheHitRate,
                "daily_7d": stats.daily7d.map { ["date": $0.date, "calls": $0.calls, "tokens": $0.tokens, "failed": $0.failed] },
                "by_model": stats.byModel.map { ["model": $0.model, "calls": $0.calls, "total_tokens": $0.totalTokens, "efforts": $0.efforts] }
            ]
            let out: [String: Any] = ["stats": counters, "quota": engine.getCachedQuota()?.toDict() ?? NSNull(),
                                      "agy_quota": engine.getCachedAgyQuota()?.toDict() ?? NSNull(),
                                      "jobs": jobs.map { $0.toDict() }]
            return (jsonText(out), out)
        case "codex_open_status":
            let rt = engine.buildRuntimeSnapshot()
            let wire = try currentWire()
            let bindings = try JSONEncoder().encode([wire])
            let tasks = engine.listActiveJobs().filter(wire.owns)
            let owners = Set(tasks.map(\.job_id))
            let out: [String: Any] = ["codex_state": rt.codexState, "pid": rt.appPid,
                "active_writers": rt.activeWriters.filter { owners.contains($0.ownerId) }.map { ["cwd": $0.cwd, "owner_id": $0.ownerId] },
                "active_tasks": tasks.map { $0.toDict() },
                "bindings": try JSONSerialization.jsonObject(with: bindings)]
            return (jsonText(out), out)
        case "codex_open_live_app":
            DispatchQueue.main.async { onBringWindowToFront?() }
            let rt = engine.buildRuntimeSnapshot()
            let out: [String: Any] = [
                "app": GravdexMeta.appName,
                "version": GravdexMeta.version,
                "mcp_endpoint": rt.mcpEndpoint,
                "pid": rt.appPid,
                "rss_mb": rt.appRssMb,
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
    private var pingPayload = Data()
    private var pingKeepAliveResponse = Data()
    var boundPort: UInt16 { lock.withLock { actualPort } }

    init(engine: CodexEngine, port: Int = GravdexMeta.defaultPort) {
        self.engine = engine
        self.port = port
    }

    private static func makePingPayloads(port: UInt16) -> (body: Data, keepAliveFrame: Data) {
        let obj: [String: Any] = [
            "ok": true,
            "app": "codex-live-command-center",
            "brand": GravdexMeta.appName,
            "runtime": "pure_swift_native",
            "version": GravdexMeta.version,
            "pid": Int(getpid()),
            "mcp_endpoint": "http://127.0.0.1:\(port)/mcp",
        ]
        let body = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{\"ok\":true}".utf8)
        let head = "HTTP/1.1 200 OK\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: keep-alive\r\n\r\n"
        var frame = Data(capacity: head.utf8.count + body.count)
        frame.append(contentsOf: head.utf8)
        frame.append(body)
        return (body, frame)
    }

    func start() throws {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        Darwin.signal(SIGPIPE, SIG_IGN)
        let startedPort: UInt16
        let listenFD: Int32
        let wakeReader: Int32
        do {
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
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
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
            wakeReader = wake[0]
            wakeWriter = wake[1]
            self.serverFD = fd
            listenFD = fd
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            withUnsafeMutablePointer(to: &addr) { ptr in
                _ = ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
            }
            actualPort = UInt16(bigEndian: addr.sin_port)
            startedPort = actualPort
            let prebuilt = Self.makePingPayloads(port: actualPort)
            pingPayload = prebuilt.body
            pingKeepAliveResponse = prebuilt.keepAliveFrame
        }

        // Notify engine outside server lock to avoid lock-order nesting.
        engine.setMCPListening(true)
        engine.recordDiag(source: "mcp", level: "info", message: "Pure Swift MCP Streamable HTTP listening at http://127.0.0.1:\(startedPort)/mcp")

        acceptEnded.enter()
        let thread = Thread {
            defer { self.acceptEnded.leave() }
            self.acceptLoop(listenFD: listenFD, wakeReader: wakeReader)
        }
        thread.name = "Gravdex.accept"
        thread.start()
    }

    func stop() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        let stopped: Bool = lock.withLock {
            guard serverFD >= 0 else { return false }
            close(wakeWriter)
            wakeWriter = -1
            for client in clients { Darwin.shutdown(client, SHUT_RDWR) }
            serverFD = -1
            actualPort = 0
            return true
        }
        if stopped {
            engine.setMCPListening(false)
            acceptEnded.wait()
        }
    }

    private func acceptLoop(listenFD: Int32, wakeReader: Int32) {
        defer {
            close(wakeReader)
            let notifyStopped: Bool = lock.withLock {
                let wasActive = serverFD == listenFD
                if wasActive {
                    close(wakeWriter)
                    wakeWriter = -1
                    serverFD = -1
                    actualPort = 0
                }
                close(listenFD)
                return wasActive
            }
            if notifyStopped { engine.setMCPListening(false) }
        }
        _ = fcntl(listenFD, F_SETFL, O_NONBLOCK)
        var readiness = [listenFD, wakeReader].map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        while lock.withLock({ serverFD == listenFD }) {
            readiness[0].revents = 0
            readiness[1].revents = 0
            let ready = poll(&readiness, 2, -1)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 && readiness[1].revents == 0 else { break }
            var fatalAccept = false
            while true {
                var clientAddr = sockaddr_in()
                var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        accept(listenFD, $0, &addrLen)
                    }
                }
                if clientFD < 0 {
                    let error = errno
                    if error == EAGAIN || error == EWOULDBLOCK { break }
                    if error == EINTR || error == ECONNABORTED { continue }
                    if [EMFILE, ENFILE, ENOBUFS, ENOMEM].contains(error) { usleep(50000); break }
                    fatalAccept = true
                    break
                }
                _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)
                var yes: Int32 = 1
                setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
                setsockopt(clientFD, IPPROTO_TCP, TCP_NODELAY, &yes, socklen_t(MemoryLayout<Int32>.size))
                lock.lock()
                guard serverFD == listenFD else { lock.unlock(); close(clientFD); fatalAccept = true; break }
                guard clients.count < 64 else { lock.unlock(); close(clientFD); continue }
                let connPort = actualPort
                let connPing = pingPayload
                let connPingFrame = pingKeepAliveResponse
                _ = fcntl(clientFD, F_SETFL, 0)
                clients.insert(clientFD)
                lock.unlock()
                let thread = Thread {
                    defer { self.lock.withLock { self.clients.remove(clientFD); close(clientFD) } }
                    HTTPConnection(fd: clientFD, engine: self.engine, port: connPort, pingPayload: connPing, pingKeepAliveResponse: connPingFrame).run()
                }
                thread.name = "Gravdex.http"
                thread.start()
            }
            if fatalAccept { break }
        }
    }
}

private final class HTTPConnection {
    let fd: Int32
    let engine: CodexEngine
    let port: UInt16
    let pingPayload: Data
    let pingKeepAliveResponse: Data
    private var rxBuf = [UInt8](repeating: 0, count: 8192)
    private var readPos = 0
    private var writePos = 0
    var closing = false
    private let defaultSessionId = "gravdex-local-session"
    private static let okBody = Data("{\"ok\":true}".utf8)
    private static let notFoundBody = Data("{\"error\":\"Not found\"}".utf8)
    private static let continueResponse = "HTTP/1.1 100 Continue\r\n\r\n"
    private static let singletonHeaders: Set<String> = [
        "host", "content-length", "transfer-encoding", "origin", "expect", "authorization", "mcp-session-id",
    ]

    init(fd: Int32, engine: CodexEngine, port: UInt16, pingPayload: Data, pingKeepAliveResponse: Data) {
        self.fd = fd
        self.engine = engine
        self.port = port
        self.pingPayload = pingPayload
        self.pingKeepAliveResponse = pingKeepAliveResponse
    }

    func run() {
        var tv = timeval(tv_sec: 30, tv_usec: 0)
        for opt in [SO_RCVTIMEO, SO_SNDTIMEO] {
            setsockopt(fd, SOL_SOCKET, opt, &tv, socklen_t(MemoryLayout<timeval>.size))
        }
        while !closing, let req = readHTTPRequest() {
            if let conn = req.headers["connection"], Self.connectionHeaderHasClose(conn) {
                closing = true
            }
            respond(req)
        }
    }

    private static func connectionHeaderHasClose(_ value: String) -> Bool {
        value.split(separator: ",").contains { part in
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            return trimmed.count == 5 && trimmed.caseInsensitiveCompare("close") == .orderedSame
        }
    }

    private static func isLocalAuthorityBytes(_ base: UnsafePointer<UInt8>, count n: Int, requireScheme: Bool) -> Bool {
        var pos = 0
        if requireScheme {
            guard n >= 12 else { return false }
            guard (base[0] | 0x20) == 104 && (base[1] | 0x20) == 116 && (base[2] | 0x20) == 116 && (base[3] | 0x20) == 112 else { return false }
            pos = 4
            if (base[pos] | 0x20) == 115 { pos &+= 1 }
            guard pos &+ 3 <= n && base[pos] == 58 && base[pos &+ 1] == 47 && base[pos &+ 2] == 47 else { return false }
            pos &+= 3
        }
        let rem = n &- pos
        if rem >= 9 && (base[pos] | 0x20) == 108 && (base[pos &+ 1] | 0x20) == 111 && (base[pos &+ 2] | 0x20) == 99
            && (base[pos &+ 3] | 0x20) == 97 && (base[pos &+ 4] | 0x20) == 108 && (base[pos &+ 5] | 0x20) == 104
            && (base[pos &+ 6] | 0x20) == 111 && (base[pos &+ 7] | 0x20) == 115 && (base[pos &+ 8] | 0x20) == 116 {
            pos &+= 9
        } else if rem >= 9 && base[pos] == 49 && base[pos &+ 1] == 50 && base[pos &+ 2] == 55 && base[pos &+ 3] == 46
            && base[pos &+ 4] == 48 && base[pos &+ 5] == 46 && base[pos &+ 6] == 48 && base[pos &+ 7] == 46 && base[pos &+ 8] == 49 {
            pos &+= 9
        } else if rem >= 5 && base[pos] == 91 && base[pos &+ 1] == 58 && base[pos &+ 2] == 58 && base[pos &+ 3] == 49 && base[pos &+ 4] == 93 {
            pos &+= 5
        } else {
            return false
        }
        if pos == n { return true }
        guard base[pos] == 58 else { return false }
        pos &+= 1
        let digits = n &- pos
        guard digits >= 1 && digits <= 5 else { return false }
        var portVal = 0
        while pos < n {
            let d = Int(base[pos]) &- 48
            if d < 0 || d > 9 { return false }
            portVal = portVal &* 10 &+ d
            pos &+= 1
        }
        return portVal <= 65535
    }

    private static func isLocalAuthority(_ value: String?, requireScheme: Bool) -> Bool {
        guard let value else { return false }
        if let res = value.utf8.withContiguousStorageIfAvailable({ buf -> Bool in
            guard let base = buf.baseAddress else { return false }
            return isLocalAuthorityBytes(base, count: buf.count, requireScheme: requireScheme)
        }) {
            return res
        }
        let arr = Array(value.utf8)
        return arr.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return false }
            return isLocalAuthorityBytes(base, count: buf.count, requireScheme: requireScheme)
        }
    }

    private static func validSessionId(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, raw.utf8.count <= 256 else { return nil }
        guard raw.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }) else { return nil }
        return raw
    }

    private static func isTokenByte(_ b: UInt8) -> Bool {
        if (b >= 97 && b <= 122) || (b >= 65 && b <= 90) || (b >= 48 && b <= 57) { return true }
        switch b {
        case 33, 35, 36, 37, 38, 39, 42, 43, 45, 46, 94, 95, 96, 124, 126: return true
        default: return false
        }
    }

    private func respond(_ req: HTTPReq) {
        let path: Substring
        if let q = req.path.firstIndex(of: "?") {
            let prefix = req.path[..<q]
            path = prefix.isEmpty ? req.path[...] : prefix
        } else {
            path = req.path[...]
        }

        if path == "/mcp" {
            let activeSessionId = Self.validSessionId(req.headers["mcp-session-id"]) ?? defaultSessionId
            if req.method == "POST" {
                let headers = [("Mcp-Session-Id", activeSessionId)]
                guard let reply = MCPDispatcher.process(data: req.body, engine: engine) else {
                    sendHTTP(status: 202, reason: "Accepted", body: Data(), extraHeaders: headers)
                    return
                }
                guard JSONSerialization.isValidJSONObject(reply), let data = try? JSONSerialization.data(withJSONObject: reply) else {
                    sendHTTP(status: 500, reason: "Internal Server Error", body: Data())
                    return
                }
                let code = ((reply as? [String: Any])?["error"] as? [String: Any])?["code"] as? Int
                sendHTTP(status: code == -32700 ? 400 : 200, reason: code == -32700 ? "Bad Request" : "OK", body: data, extraHeaders: headers)
                return
            }
            if req.method == "DELETE" {
                sendHTTP(status: 200, reason: "OK", body: Self.okBody)
                return
            }
            sendHTTP(status: 405, reason: "Method Not Allowed", body: Data(), extraHeaders: [("Allow", "POST, DELETE")])
            return
        }

        if req.method == "GET" && path == "/api/ping" {
            if !closing {
                writeData(pingKeepAliveResponse)
            } else {
                sendHTTP(status: 200, reason: "OK", body: pingPayload)
            }
            return
        }

        if req.method == "GET" && path == "/api/health" {
            sendJSON(status: 200, obj: engine.doctorReport())
            return
        }

        if req.method == "GET" && path == "/api/runtime" {
            sendJSON(status: 200, obj: engine.buildRuntimeAPIDict(port: port))
            return
        }

        sendHTTP(status: 404, reason: "Not Found", body: Self.notFoundBody)
    }

    private struct HTTPReq {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    private func resetIfEmpty() {
        if readPos == writePos {
            readPos = 0
            writePos = 0
            if rxBuf.count > 65536 {
                rxBuf = [UInt8](repeating: 0, count: 8192)
            }
        }
    }

    private func fill() -> Bool {
        if readPos == writePos {
            readPos = 0
            writePos = 0
        } else if writePos == rxBuf.count {
            if readPos > 0 {
                let remaining = writePos - readPos
                rxBuf.withUnsafeMutableBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    Darwin.memmove(base, base.advanced(by: readPos), remaining)
                }
                readPos = 0
                writePos = remaining
            } else {
                let extra = min(rxBuf.count, 65536)
                rxBuf.append(contentsOf: repeatElement(0, count: extra))
            }
        }
        while true {
            let n = rxBuf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.recv(fd, base.advanced(by: writePos), raw.count - writePos, 0)
            }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { return false }
            writePos &+= n
            return true
        }
    }

    private func line(limit: Int) -> String? {
        var scannedOffset = 0
        while true {
            let available = writePos &- readPos
            let searchCount = available &- scannedOffset
            if searchCount > 0 {
                let foundRel: Int? = rxBuf.withUnsafeBytes { raw -> Int? in
                    guard let base = raw.baseAddress else { return nil }
                    let readBase = base.advanced(by: readPos)
                    let startPtr = readBase.advanced(by: scannedOffset)
                    guard let ptr = Darwin.memchr(startPtr, 10, searchCount) else { return nil }
                    return readBase.distance(to: UnsafeRawPointer(ptr))
                }
                if let rel = foundRel {
                    guard rel >= 1, rel <= limit, rxBuf[readPos &+ rel &- 1] == 13 else { return nil }
                    let contentEnd = readPos &+ rel &- 1
                    // Reject embedded bare CR or NUL bytes inside request/header lines.
                    var k = readPos
                    while k < contentEnd {
                        let b = rxBuf[k]
                        if b == 13 || b == 0 { return nil }
                        k &+= 1
                    }
                    let value = String(bytes: rxBuf[readPos..<contentEnd], encoding: .utf8)
                    readPos &+= rel &+ 1
                    resetIfEmpty()
                    return value
                }
            }
            guard available <= limit else { return nil }
            scannedOffset = available
            guard fill() else { return nil }
        }
    }

    private func take(_ count: Int) -> Data? {
        if count == 0 { return Data() }
        let avail = writePos &- readPos
        if avail >= count {
            let bytes = rxBuf.withUnsafeBytes { raw in
                Data(bytes: raw.baseAddress!.advanced(by: readPos), count: count)
            }
            readPos &+= count
            resetIfEmpty()
            return bytes
        }
        var out = Data()
        out.reserveCapacity(min(count, 65536))
        if avail > 0 {
            rxBuf.withUnsafeBytes { raw in
                out.append(raw.baseAddress!.advanced(by: readPos).assumingMemoryBound(to: UInt8.self), count: avail)
            }
            readPos = 0
            writePos = 0
        }
        var remaining = count &- avail
        while remaining > 0 {
            guard fill() else { return nil }
            let chunk = min(remaining, writePos &- readPos)
            rxBuf.withUnsafeBytes { raw in
                out.append(raw.baseAddress!.advanced(by: readPos).assumingMemoryBound(to: UInt8.self), count: chunk)
            }
            readPos &+= chunk
            resetIfEmpty()
            remaining &-= chunk
        }
        return out
    }

    private func consumeCRLF() -> Bool {
        while writePos &- readPos < 2 {
            if !fill() { return false }
        }
        guard rxBuf[readPos] == 13 && rxBuf[readPos &+ 1] == 10 else { return false }
        readPos &+= 2
        resetIfEmpty()
        return true
    }

    private static func trimHTTPWhitespace(_ slice: Substring) -> String {
        let u = slice.utf8
        var start = u.startIndex
        var end = u.endIndex
        while start < end {
            let b = u[start]
            if b == 32 || b == 9 { start = u.index(after: start) } else { break }
        }
        while end > start {
            let prev = u.index(before: end)
            let b = u[prev]
            if b == 32 || b == 9 { end = prev } else { break }
        }
        return String(slice[start..<end])
    }

    private static func asciiLowercased(_ slice: Substring) -> String {
        var needsLower = false
        for b in slice.utf8 {
            if b >= 65 && b <= 90 { needsLower = true; break }
        }
        if !needsLower { return String(slice) }
        var out: [UInt8] = []
        out.reserveCapacity(slice.utf8.count)
        for b in slice.utf8 {
            out.append((b >= 65 && b <= 90) ? (b | 0x20) : b)
        }
        return String(decoding: out, as: UTF8.self)
    }

    private func readHTTPRequest() -> HTTPReq? {
        guard let first = line(limit: 8192) else { return nil }
        guard let sp1 = first.firstIndex(of: " "), sp1 > first.startIndex else { return nil }
        let afterSp1 = first.index(after: sp1)
        guard afterSp1 < first.endIndex, let sp2 = first[afterSp1...].firstIndex(of: " "), sp2 > afterSp1 else { return nil }
        let afterSp2 = first.index(after: sp2)
        guard first[afterSp2...] == "HTTP/1.1" else { return nil }
        let methodSlice = first[..<sp1]
        let pathSlice = first[afterSp1..<sp2]
        guard methodSlice.utf8.allSatisfy(Self.isTokenByte) else { return nil }
        var headers: [String: String] = [:]
        headers.reserveCapacity(8)
        var remaining = 65536
        while true {
            guard let field = line(limit: remaining) else { return nil }
            if field.isEmpty { break }
            remaining -= field.utf8.count + 2
            guard remaining > 0, let colon = field.firstIndex(of: ":") else { return nil }
            let rawKey = field[..<colon]
            guard !rawKey.isEmpty, rawKey.utf8.allSatisfy(Self.isTokenByte) else { return nil }
            let key = Self.asciiLowercased(rawKey)
            let rawVal = field[field.index(after: colon)...]
            guard rawVal.utf8.allSatisfy({ ($0 >= 32 && $0 != 127) || $0 == 9 }) else { return nil }
            let val = Self.trimHTTPWhitespace(rawVal)
            if let existing = headers[key] {
                guard !Self.singletonHeaders.contains(key) else { return nil }
                headers[key] = existing + ", " + val
            } else {
                headers[key] = val
            }
        }
        let maximum = 8 * 1024 * 1024
        let raw = headers["content-length"] ?? "0"
        guard !raw.isEmpty, raw.utf8.allSatisfy({ (48...57).contains($0) }), let length = Int(raw), length <= maximum else { return nil }
        let transfer = headers["transfer-encoding"]?.lowercased()
        guard transfer == nil || (transfer == "chunked" && headers["content-length"] == nil) else { return nil }

        // Enforce localhost Host & Origin boundaries before 100-continue or body reads.
        guard Self.isLocalAuthority(headers["host"], requireScheme: false),
              headers["origin"].map({ Self.isLocalAuthority($0, requireScheme: true) }) ?? true else {
            closing = true
            sendHTTP(status: 403, reason: "Forbidden", body: Data())
            return nil
        }

        if let expect = headers["expect"], expect.caseInsensitiveCompare("100-continue") == .orderedSame {
            writePair(Self.continueResponse, Data())
            if closing { return nil }
        }
        var body = Data()
        if transfer != nil {
            while true {
                guard let text = line(limit: 1024) else { return nil }
                let sizeSlice = text.firstIndex(of: ";").map { text[..<$0] } ?? text[...]
                let hex = Self.trimHTTPWhitespace(sizeSlice)
                guard !hex.isEmpty, hex.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
                      let n = Int(hex, radix: 16), n <= maximum - body.count else { return nil }
                if n == 0 {
                    // Consume optional RFC 9112 chunked trailer fields up to bounded limit.
                    var trailerRemaining = 16384
                    while true {
                        guard let trailer = line(limit: trailerRemaining) else { return nil }
                        if trailer.isEmpty { break }
                        trailerRemaining -= trailer.utf8.count + 2
                        guard trailerRemaining > 0 else { return nil }
                    }
                    break
                }
                guard let bytes = take(n), consumeCRLF() else { return nil }
                body.append(bytes)
            }
        } else {
            guard let bytes = take(length) else { return nil }
            body = bytes
        }
        return HTTPReq(method: String(methodSlice), path: String(pathSlice), headers: headers, body: body)
    }

    private func sendJSON(status: Int, obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else {
            sendHTTP(status: 500, reason: "Internal Server Error", body: Data())
            return
        }
        let reason = status == 200 ? "OK" : (status == 404 ? "Not Found" : "Error")
        sendHTTP(status: status, reason: reason, body: data)
    }

    private func sendHTTP(status: Int, reason: String, body: Data, extraHeaders: [(String, String)] = []) {
        let head: String
        if extraHeaders.isEmpty && !body.isEmpty {
            let conn = closing ? "close" : "keep-alive"
            head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: \(conn)\r\n\r\n"
        } else {
            var h = "HTTP/1.1 \(status) \(reason)\r\n"
            if !body.isEmpty { h += "Content-Type: application/json; charset=utf-8\r\n" }
            h += "Content-Length: \(body.count)\r\nCache-Control: no-store\r\n"
            h += closing ? "Connection: close\r\n" : "Connection: keep-alive\r\n"
            for (k, v) in extraHeaders { h += "\(k): \(v)\r\n" }
            h += "\r\n"
            head = h
        }
        writePair(head, body)
    }

    private func writeData(_ data: Data) {
        data.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = Darwin.send(fd, ptr.advanced(by: sent), data.count &- sent, 0)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { closing = true; break }
                sent &+= n
            }
        }
    }

    private func writePair(_ head: String, _ body: Data) {
        var mutableHead = head
        mutableHead.withUTF8 { headBuf in
            body.withUnsafeBytes { bodyBuf in
                let hBase = headBuf.baseAddress
                let hLen = headBuf.count
                let bBase = bodyBuf.baseAddress
                let bLen = bodyBuf.count
                var offset = 0
                let total = hLen &+ bLen
                while offset < total {
                    var iovs = (iovec(), iovec())
                    var iovCount: Int32 = 0
                    if offset < hLen, let hBase {
                        iovs.0 = iovec(iov_base: UnsafeMutableRawPointer(mutating: hBase.advanced(by: offset)), iov_len: hLen &- offset)
                        iovCount = 1
                        if bLen > 0, let bBase {
                            iovs.1 = iovec(iov_base: UnsafeMutableRawPointer(mutating: bBase), iov_len: bLen)
                            iovCount = 2
                        }
                    } else if let bBase {
                        let bOff = offset &- hLen
                        iovs.0 = iovec(iov_base: UnsafeMutableRawPointer(mutating: bBase.advanced(by: bOff)), iov_len: bLen &- bOff)
                        iovCount = 1
                    } else {
                        break
                    }
                    let n = withUnsafePointer(to: &iovs) { ptr in
                        ptr.withMemoryRebound(to: iovec.self, capacity: 2) {
                            Darwin.writev(fd, $0, iovCount)
                        }
                    }
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 { closing = true; break }
                    offset &+= n
                }
            }
        }
    }
}
