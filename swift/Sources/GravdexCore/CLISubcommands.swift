// Gravdex — Ultra-Fast Pure Swift Native CLI Subcommands (<8ms startup)
// Handles: --wait <job_id>, --hook-sync, --hook-no-poll, --doctor, --mcp-stdio, --restart-codex

import Darwin
import Foundation

public enum CLISubcommands {
    private static let maxHookInputBytes = RelaySocket.maxInput
    static let maxStdioLineBytes = 8 * 1_048_576

    private static let taskHexRegex = try! NSRegularExpression(pattern: "任务\\s*[0-9a-f]{8,}")
    private static let pollKeywords = [
        "进度", "状态", "结果", "探查", "轮询", "检查", "poll", "status", "progress", "check", "finish", "完成", "等待",
    ]

    /// Dedicated no-proxy ephemeral session for localhost probes so system HTTP proxies cannot hijack loopback calls.
    static let loopbackSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.timeoutIntervalForRequest = 2.0
        config.timeoutIntervalForResource = 2.5
        return URLSession(configuration: config)
    }()

    /// Returns exit code if handled as a CLI subcommand; returns nil to launch GUI App.
    public static func handleIfNeeded(args: [String]) -> Int32? {
        let help = "Gravdex [--wait JOB_ID --conversation-id ID --binding-id ID [--timeout SEC] | --hook-no-poll | --hook-sync | --doctor | --mcp-stdio [--inline-cards] | --restart-codex | --version | --help]"
        let flags = Array(args.dropFirst())
        if flags.isEmpty || flags.allSatisfy({ $0.hasPrefix("-psn_") }) {
            return nil
        }
        switch flags.first {
        case "--help" where flags.count == 1, "-h" where flags.count == 1: print(help); return 0
        case "--version" where flags.count == 1: print(GravdexMeta.version); return 0
        case "--wait":
            guard (flags.count == 6 || flags.count == 8), flags[2] == "--conversation-id", flags[4] == "--binding-id",
                  let conversation = flags[3].nonempty, let binding = flags[5].nonempty else { break }
            var timeout = 7200.0
            if flags.count == 8 {
                guard flags[6] == "--timeout", let value = Double(flags[7]), value.isFinite, value >= 0 else { break }
                timeout = value
            }
            return runWait(jobId: flags[1], timeout: timeout, conversation: conversation, binding: binding)
        case "--hook-no-poll" where flags.count == 1: return runHookNoPoll()
        case "--hook-sync" where flags.count == 1: return runHookSync()
        case "--doctor" where flags.count == 1: return runDoctor()
        case "--mcp-stdio" where flags.count == 1 || flags == ["--mcp-stdio", "--inline-cards"]:
            return runMCPStdio(inlineCards: flags.count == 2)
        case "--restart-codex" where flags.count == 1:
            guard StdioRelay(engine: .shared).requestRestartPrompt() else {
                let reason = GravdexL10n.text("无法显示重启确认。请在 Gravdex 连线遇到外部占用时使用此命令，并确认 Codex 桌面端正在运行。",
                                              "No restart prompt opened. Use this command at an external wire conflict with the Codex desktop app running.")
                fputs(reason + "\n", stderr)
                return 1
            }
            print(GravdexL10n.text("请在 Gravdex 确认是否重启。尚未退出 Codex。", "Review the confirmation in Gravdex. Codex has not been closed."))
            return 0
        default: break
        }
        fputs("Invalid arguments. \(help)\n", stderr)
        return 2
    }

    static func runWait(
        jobId: String,
        timeout: Double,
        store: JobFileStore = JobFileStore(bindings: BindingStore()),
        conversation: String? = nil, binding: String? = nil,
        notFoundTimeout: Double = 10,
        output: (String) -> Void = { line in
            // The parent wakes on stdout, without waiting for app framework teardown.
            print(line)
            fflush(stdout)
        }
    ) -> Int32 {
        func report(_ status: String, _ error: String, _ code: Int32) -> Int32 {
            let data = try? JSONSerialization.data(withJSONObject: ["job_id": jobId, "status": status, "error": error])
            output(String(decoding: data ?? Data("{}".utf8), as: UTF8.self))
            return code
        }
        guard JobFileStore.validID(jobId) else { return report("invalid", "Invalid job_id", 2) }
        let files: JobFileStore
        if let bindings = store.bindings {
            guard let binding, let conversation,
                  let wire = try? bindings.resolveBinding(agyId: conversation), wire.id == binding,
                  let jobs = try? bindings.withHistory(binding, { $0.jobs }) else {
                return report("denied", "Missing or mismatched conversation", 2)
            }
            files = jobs
        } else { files = store }
        let watcher: JobDirectoryWatcher
        do {
            if store.bindings == nil { try FileManager.default.createDirectory(at: files.dir, withIntermediateDirectories: true) }
            watcher = try JobDirectoryWatcher(dir: files.dir)
        } catch { return report("failed", error.localizedDescription, 1) }
        let start = ProcessInfo.processInfo.systemUptime
        while true {
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            var found = false
            let record: JobRecord?
            if let bindings = store.bindings, let binding {
                // Serialize refreshing the binding snapshot and validating the job file under the
                // same bindingsURL flock as rotateCodexThread so a concurrent rotation cannot race.
                let readResult: Result<JobRecord?, Error>
                do {
                    readResult = try bindings.withHistory(binding) { history in
                        Result { try history.jobs.readValidatedJob(jobId) }
                    }
                } catch {
                    return report("denied", "Missing or mismatched conversation", 2)
                }
                do { record = try readResult.get() }
                catch { return report("failed", "Invalid job record", 1) }
            } else {
                do { record = try files.readValidatedJob(jobId) }
                catch { return report("failed", "Invalid job record", 1) }
            }
            if let job = record {
                if job.binding_id != nil || binding != nil {
                    guard let binding, binding == job.binding_id, let conversation, let bindings = store.bindings,
                          let wire = try? bindings.resolveBinding(agyId: conversation, cwd: job.cwd),
                          wire.id == binding, job.thread_id.map(wire.ownsThread) == true else {
                        return report("denied", "Missing or mismatched conversation", 2)
                    }
                }
                found = true
                if job.isTerminal {
                    let dict = job.toDict()
                    guard JSONSerialization.isValidJSONObject(dict),
                          let data = try? JSONSerialization.data(withJSONObject: dict) else {
                        return report("failed", "Invalid job record", 1)
                    }
                    output(String(decoding: data, as: UTF8.self))
                    return job.status == "completed" ? 0 : 1
                }
            } else if elapsed >= notFoundTimeout {
                return report("not_found", "Job file not found", 2)
            }
            let remaining = timeout - (ProcessInfo.processInfo.systemUptime - start)
            guard remaining > 0 else { return report("timeout", "Wait timed out", 1) }
            var waitSec = min(5.0, remaining)
            if !found {
                let untilNotFound = max(0.01, notFoundTimeout - (ProcessInfo.processInfo.systemUptime - start))
                waitSec = min(waitSec, untilNotFound)
            }
            watcher.wait(seconds: waitSec)
        }
    }

    private static func hookInput() -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        while true {
            let remaining = maxHookInputBytes + 1 - data.count
            let chunkSize = min(buffer.count, remaining)
            let count = Darwin.read(STDIN_FILENO, &buffer, chunkSize)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            data.append(buffer, count: count)
            if data.count > maxHookInputBytes { return Data() }
        }
        return data
    }

    // MARK: - Global PreToolUse Hook: Block `schedule` Polling Codex (`Gravdex --hook-no-poll`)

    static func evaluateHookNoPoll(payload: [String: Any]) -> [String: Any] {
        guard let tc = payload["toolCall"] as? [String: Any],
              (tc["name"] as? String) == "schedule",
              let args = tc["args"] as? [String: Any],
              let prompt = (args["Prompt"] as? String) ?? (args["prompt"] as? String) else {
            return ["decision": "allow"]
        }
        let low = prompt.lowercased()
        let mentionsCodex: Bool
        if low.contains("codex") || low.contains("job_id") {
            mentionsCodex = true
        } else if low.contains("任务") {
            let range = NSRange(low.startIndex..., in: low)
            mentionsCodex = taskHexRegex.firstMatch(in: low, range: range) != nil
        } else {
            mentionsCodex = false
        }
        if mentionsCodex && pollKeywords.contains(where: { low.contains($0) }) {
            return [
                "decision": "deny",
                "reason": "Gravdex Native Guard: Never poll Codex task status with schedule timers. Run the wait_command returned by codex_start_task (Gravdex --wait <job_id>) in the background for zero-polling completion wakeup.",
            ]
        }
        return ["decision": "allow"]
    }

    private static func runHookNoPoll() -> Int32 {
        let stdinData = hookInput()
        guard let obj = try? JSONSerialization.jsonObject(with: stdinData) as? [String: Any] else {
            print("{\"decision\":\"allow\"}")
            return 0
        }
        let reply = evaluateHookNoPoll(payload: obj)
        if let data = try? JSONSerialization.data(withJSONObject: reply), let s = String(data: data, encoding: .utf8) {
            print(s)
        } else {
            print("{\"decision\":\"allow\"}")
        }
        return 0
    }

    // MARK: - Global Lifecycle Hook: Sync Antigravity Sessions & Auto-Wire Codex (`Gravdex --hook-sync`)

    private static func runHookSync() -> Int32 {
        let data = hookReply(hookInput(), store: BindingStore(), sessionStart: true)
        print(String(decoding: data, as: UTF8.self))
        return 0
    }

    static func hookReply(_ input: Data, store: BindingStore, sessionStart: Bool = false) -> Data {
        let denied = Data(#"{"decision":"deny","reason":"Invalid Gravdex hook input"}"#.utf8)
        guard input.count <= maxHookInputBytes,
              let payload = try? JSONSerialization.jsonObject(with: input) as? [String: Any] else { return denied }
        let reply: [String: Any]
        switch payload["hookEventName"] as? String {
        case "SessionStart" where sessionStart:
            if let id = caller(payload)?.id { try? store.beginSession(id) }
            syncAgySessions(payload: payload, force: true, store: store)
            reply = [:]
        case "PreInvocation":
            reply = invocationInstructions(payload: payload, store: store)
        case "PreToolUse":
            reply = handlePreToolAutoWire(payload: payload, store: store)
        default: return denied
        }
        return (try? JSONSerialization.data(withJSONObject: reply)) ?? denied
    }

    private static func caller(_ payload: [String: Any]) -> (id: String, cwd: String)? {
        guard let id = (payload["conversationId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nonempty else { return nil }
        let paths = payload["workspacePaths"] as? [String] ?? []
        guard let cwd = (payload["cwd"] as? String)?.nonempty ?? (paths.count == 1 ? paths.first?.nonempty : nil),
              cwd.hasPrefix("/") else { return nil }
        return (id, GravdexFmt.normPath(cwd))
    }

    static func invocationInstructions(payload: [String: Any], store: BindingStore) -> [String: Any] {
        guard let caller = caller(payload) else { return [:] }
        do {
            guard let message = try store.changedInstructions(conversation: caller.id, cwd: caller.cwd) else { return [:] }
            return ["injectSteps": [["systemMessage": ["systemMessage": message]]]]
        } catch {
            return ["injectSteps": [["systemMessage": ["systemMessage": "Gravdex 无法确认当前连线。旧规则失效，请暂停调用 Codex。"]]]]
        }
    }

    static func syncAgySessions(
        payload: [String: Any],
        force: Bool,
        targetURL: URL = GravdexPaths.agySessionsFile,
        store: BindingStore = BindingStore(),
        env: [String: String] = ProcessInfo.processInfo.environment
    ) {
        let modified = try? targetURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let fresh = !force && (modified.map { Date().timeIntervalSince($0) < 10 } ?? false)
        final class ResultBox: @unchecked Sendable {
            let lock = NSLock()
            var rows: [[String: Any]] = []
        }
        let box = ResultBox()
        let failure = targetURL.appendingPathExtension("retry")
        let backoff = (try? failure.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { Date().timeIntervalSince($0) < 30 } ?? false
        var attemptedFetch = false

        if !fresh, !backoff, let addr = env["ANTIGRAVITY_LS_ADDRESS"], !addr.isEmpty,
           let csrf = env["ANTIGRAVITY_CSRF_TOKEN"], !csrf.isEmpty,
           let url = URL(string: (addr.contains("://") ? addr : "http://" + addr) + "/product.v1.ConversationService/ListConversations") {
            attemptedFetch = true
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 2.0
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
            req.setValue(csrf, forHTTPHeaderField: "x-antigravity-csrf-token")
            req.httpBody = Data("{\"pageSize\":40,\"includeArchived\":false}".utf8)

            let sem = DispatchSemaphore(value: 0)
            let task = loopbackSession.dataTask(with: req) { data, response, _ in
                defer { sem.signal() }
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      let data,
                      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let list = root["conversations"] as? [[String: Any]], !list.isEmpty else { return }
                let projects = store.loadProjects()
                var localRows: [[String: Any]] = []
                localRows.reserveCapacity(list.count)
                for item in list {
                    let cid = ((item["id"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if cid.isEmpty { continue }
                    let meta = (item["metadata"] as? [String: Any]) ?? [:]
                    let ann = (item["annotations"] as? [String: Any]) ?? [:]
                    let st = (item["state"] as? [String: Any]) ?? [:]
                    let pid = (meta["projectId"] as? String) ?? ""
                    let proj = projects[pid]
                    let annTitle = (ann["title"] as? String) ?? ""
                    localRows.append([
                        "id": cid,
                        "title": annTitle.nonempty ?? String(cid.prefix(8)),
                        "project_id": pid,
                        "project_name": proj?.name ?? "",
                        "workspace_path": proj?.path ?? "",
                        "run_state": (st["runState"] as? String) ?? "RUN_STATE_IDLE",
                        "update_time": (st["updateTime"] as? String) ?? (meta["createTime"] as? String) ?? "",
                    ])
                }
                box.lock.withLock { box.rows = localRows }
            }
            task.resume()
            if sem.wait(timeout: .now() + 2.2) == .timedOut { task.cancel() }
        }

        let fetched = box.lock.withLock { box.rows }
        if attemptedFetch && fetched.isEmpty { try? GravdexPaths.atomicWrite(Data(), to: failure) }
        if !fetched.isEmpty { try? FileManager.default.removeItem(at: failure) }
        try? GravdexPaths.withFileLock(url: targetURL) {
            var convs = fetched
            if convs.isEmpty, let old = try? Data(contentsOf: targetURL),
               let doc = (try? JSONSerialization.jsonObject(with: old)) as? [String: Any] {
                convs = doc["conversations"] as? [[String: Any]] ?? []
            }
            var changed = !fetched.isEmpty
            // Earlier catalog versions used the message preview as a fallback title.
            for i in convs.indices {
                guard let preview = convs[i].removeValue(forKey: "summary") as? String else { continue }
                if convs[i]["title"] as? String == preview {
                    convs[i]["title"] = String((convs[i]["id"] as? String ?? "").prefix(8))
                }
                changed = true
            }
            if let id = (payload["conversationId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
                let index = convs.firstIndex { $0["id"] as? String == id }
                var row = index.map { convs[$0] } ?? ["id": id, "title": String(id.prefix(8))]
                if let ws = (payload["workspacePaths"] as? [String])?.first, !ws.isEmpty,
                   (row["workspace_path"] as? String ?? "").isEmpty {
                    row["workspace_path"] = ws
                    changed = true
                }
                if let index { convs[index] = row } else { convs.append(row); changed = true }
            }
            if changed {
                let out: [String: Any] = ["updated_at": GravdexFmt.nowISO(), "conversations": convs]
                try GravdexPaths.atomicWrite(JSONSerialization.data(withJSONObject: out), to: targetURL, mode: 0o600)
            }
        }
    }

    static func handlePreToolAutoWire(payload: [String: Any], store: BindingStore = BindingStore()) -> [String: Any] {
        let allow: [String: Any] = ["decision": "allow"]
        func deny(_ reason: String) -> [String: Any] { ["decision": "deny", "reason": reason] }
        guard let tc = payload["toolCall"] as? [String: Any], let name = tc["name"] as? String else {
            return deny("Missing tool identity")
        }
        let args = tc["args"] as? [String: Any] ?? [:]
        let wrapped = name == "call_mcp_tool"
        let tool: String
        var inner: [String: Any]
        if wrapped {
            guard args["ServerName"] as? String == "codex" else { return allow }
            guard let target = args["ToolName"] as? String else { return deny("Missing Codex tool") }
            tool = target
            inner = args["Arguments"] as? [String: Any] ?? [:]
        } else if name.hasPrefix("mcp_codex_") {
            tool = String(name.dropFirst("mcp_codex_".count))
            inner = args
        } else { return allow }
        guard WireAccess.scoped.contains(tool) else { return deny("Unknown Gravdex tool") }
        guard let caller = caller(payload) else {
            return deny(GravdexL10n.text("缺少当前会话 ID 或项目目录，已拒绝调用。", "Missing conversation ID or workspace."))
        }
        do {
            let wire = try store.preparedWire(conversation: caller.id, cwd: caller.cwd)
            for (field, expected) in [("agy_conversation_id", caller.id), ("binding_id", wire.id)] {
                if let supplied = inner[field], supplied as? String != expected {
                    return deny("Conflicting Codex or Antigravity session identity")
                }
            }
            if let suppliedThread = inner["thread_id"] {
                guard let tid = suppliedThread as? String, wire.ownsThread(tid) else {
                    return deny("Conflicting Codex or Antigravity session identity")
                }
            }
            if let requested = (inner["cwd"] as? String)?.nonempty, GravdexFmt.normPath(requested) != caller.cwd {
                return deny("Cross-project Codex call denied")
            }
            if wire.rules.discussionOnly && WireAccess.turns.contains(tool) && tool != "codex_ask" {
                return deny(WireRules.discussionRestriction)
            }
            if tool == "codex_manage_threads", inner["action"] as? String != "list" {
                return deny("Manage thread ownership from Gravdex")
            }
            inner["cwd"] = wire.cwd
            inner["agy_conversation_id"] = wire.agy_conversation_id
            inner["thread_id"] = wire.codex_thread_id
            inner["binding_id"] = wire.id
            if WireAccess.turns.contains(tool) {
                if let model = wire.model?.nonempty { inner["model"] = model }
                if let effort = wire.reasoning_effort?.nonempty { inner["reasoning_effort"] = effort }
                if let tier = wire.service_tier?.nonempty { inner["service_tier"] = tier }
            }
            inner["wire_proof"] = try WireAccess.proof(tool: tool, args: inner, wire: wire, store: store)
            let replacement: [String: Any] = wrapped ? ["Arguments": inner] : inner
            return ["decision": "allow", "overwrite": replacement]
        } catch { return deny(error.localizedDescription) }
    }

    // MARK: - `--doctor`

    private static func runDoctor() -> Int32 {
        var report = CodexEngine.shared.doctorReport()
        final class Probe: @unchecked Sendable { let lock = NSLock(); var ping: [String: Any]? }
        let probe = Probe()
        let sem = DispatchSemaphore(value: 0)
        let request = URLRequest(url: URL(string: GravdexMeta.baseURLString + "/api/ping")!, timeoutInterval: 2)
        let task = loopbackSession.dataTask(with: request) { data, response, _ in
            defer { sem.signal() }
            if (response as? HTTPURLResponse)?.statusCode == 200, let data,
               let ping = try? JSONSerialization.jsonObject(with: data) as? [String: Any], ping["brand"] as? String == GravdexMeta.appName {
                probe.lock.withLock { probe.ping = ping }
            }
        }
        task.resume()
        if sem.wait(timeout: .now() + 2.2) == .timedOut { task.cancel() }
        let ping = probe.lock.withLock { probe.ping }
        report["cli_pid"] = Int(getpid())
        report["app_pid"] = ping?["pid"] ?? NSNull()
        report["resident_service"] = ping ?? ["ok": false]
        report["ok"] = (report["ok"] as? Bool == true) && ping != nil
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]),
           let s = String(data: data, encoding: .utf8) {
            print(s)
        }
        return (report["ok"] as? Bool) == true ? 0 : 1
    }

    // MARK: - `--mcp-stdio` (Optional CLI Stdio Fallback)

    static func writeAll(fd: Int32, data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return }
                offset += n
            }
        }
    }

    static func normalizedStdioLine(_ line: Data) -> Data {
        var end = line.endIndex
        while end > line.startIndex && line[line.index(before: end)] == 13 {
            end = line.index(before: end)
        }
        return end == line.endIndex ? line : line[line.startIndex..<end]
    }

    private static func runMCPStdio(inlineCards: Bool) -> Int32 {
        Darwin.signal(SIGPIPE, SIG_IGN)
        let engine = CodexEngine.shared
        // Headless CLI fallback has no UI to answer interactive ServerRequest approvals;
        // desktop-relayed calls run inside Gravdex.app where interactive approvals stay enabled.
        engine.setInteractiveApprovalsEnabled(false)
        let relay = StdioRelay(engine: engine)
        let group = DispatchGroup()
        let cards = inlineCards ? InlineCards(engine: engine, workers: group) : nil
        let writer = NSLock()
        let slots = DispatchSemaphore(value: 16)
        func emitObject(_ obj: Any) {
            guard JSONSerialization.isValidJSONObject(obj),
                  var out = try? JSONSerialization.data(withJSONObject: obj) else { return }
            out.append(10)
            writer.withLock { writeAll(fd: STDOUT_FILENO, data: out) }
        }
        func dispatch(_ rawLine: Data) {
            let line = normalizedStdioLine(rawLine)
            guard !line.isEmpty else { return }
            slots.wait()
            DispatchQueue.global().async(group: group) {
                defer { slots.signal() }
                let result = cards == nil ? relay.dispatch(line) : MCPDispatcher.process(data: line, engine: engine, cards: cards)
                if let result { emitObject(result) }
            }
        }
        func emitOversizedError() {
            emitObject(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32600, "message": "Request line exceeds maximum size"]])
        }
        var tail = Data()
        var oversized = false
        var bytes = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = Darwin.read(STDIN_FILENO, &bytes, bytes.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            let data = bytes.prefix(count)
            var start = data.startIndex
            for i in data.indices where data[i] == 10 {
                if oversized {
                    emitOversizedError()
                    oversized = false
                } else {
                    let chunkLen = i - start
                    if tail.count + chunkLen > maxStdioLineBytes {
                        emitOversizedError()
                    } else {
                        tail.append(contentsOf: data[start..<i])
                        dispatch(tail)
                    }
                }
                if tail.count > 65536 {
                    tail = Data()
                } else {
                    tail.removeAll(keepingCapacity: true)
                }
                start = i + 1
            }
            if !oversized && start < data.endIndex {
                let remLen = data.endIndex - start
                if tail.count + remLen > maxStdioLineBytes {
                    oversized = true
                    tail.removeAll(keepingCapacity: false)
                } else {
                    tail.append(contentsOf: data[start...])
                }
            }
        }
        if oversized {
            emitOversizedError()
        } else {
            dispatch(tail)
        }
        cards?.closeViews()
        group.wait()
        engine.shutdown()
        return 0
    }
}
