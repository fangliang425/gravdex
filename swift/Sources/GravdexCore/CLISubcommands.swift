// Gravdex — Ultra-Fast Pure Swift Native CLI Subcommands (<8ms startup)
// Handles: --wait <job_id>, --hook-sync, --hook-no-poll, --doctor, --mcp-stdio, --restart-codex

import Darwin
import Foundation

public enum CLISubcommands {
    private static let maxHookInputBytes = 1_048_576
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
        let help = "Gravdex [--wait JOB_ID [--timeout SEC] | --hook-no-poll | --hook-sync | --doctor | --mcp-stdio | --restart-codex | --version | --help]"
        let flags = Array(args.dropFirst())
        if flags.isEmpty || flags.allSatisfy({ $0.hasPrefix("-psn_") }) {
            return nil
        }
        switch flags.first {
        case "--help" where flags.count == 1, "-h" where flags.count == 1: print(help); return 0
        case "--version" where flags.count == 1: print(GravdexMeta.version); return 0
        case "--wait":
            if flags.count == 2 { return runWait(jobId: flags[1], timeout: 7200) }
            if flags.count == 4, flags[2] == "--timeout", let timeout = Double(flags[3]), timeout.isFinite, timeout >= 0 {
                return runWait(jobId: flags[1], timeout: timeout)
            }
        case "--hook-no-poll" where flags.count == 1: return runHookNoPoll()
        case "--hook-sync" where flags.count == 1: return runHookSync()
        case "--doctor" where flags.count == 1: return runDoctor()
        case "--mcp-stdio" where flags.count == 1: return runMCPStdio()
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
        notFoundTimeout: Double = 10,
        output: (String) -> Void = { print($0) }
    ) -> Int32 {
        func report(_ status: String, _ error: String, _ code: Int32) -> Int32 {
            let data = try? JSONSerialization.data(withJSONObject: ["job_id": jobId, "status": status, "error": error])
            output(String(decoding: data ?? Data("{}".utf8), as: UTF8.self))
            return code
        }
        guard JobFileStore.validID(jobId) else { return report("invalid", "Invalid job_id", 2) }
        var watched = store.storeForJob(jobId).dir
        if watched == store.dir {
            do { try FileManager.default.createDirectory(at: store.dir, withIntermediateDirectories: true) }
            catch { return report("failed", error.localizedDescription, 1) }
        }
        var watcher: JobDirectoryWatcher
        do { watcher = try JobDirectoryWatcher(dir: watched) }
        catch { return report("failed", error.localizedDescription, 1) }
        let start = ProcessInfo.processInfo.systemUptime
        while true {
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            var found = false
            let record: JobRecord?
            do { record = try store.readValidatedJob(jobId) }
            catch { return report("failed", "Invalid job record", 1) }
            if let job = record {
                found = true
                let actual = store.storeForJob(jobId).dir
                if actual != watched, let next = try? JobDirectoryWatcher(dir: actual) {
                    watcher = next
                    watched = actual
                    continue
                }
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
        let stdinData = hookInput()
        guard let payload = try? JSONSerialization.jsonObject(with: stdinData) as? [String: Any] else {
            print("{}")
            return 0
        }
        let event = (payload["hookEventName"] as? String) ?? ""
        if event == "SessionStart" || event == "PreInvocation" {
            syncAgySessions(payload: payload, force: event == "SessionStart")
            print("{}")
            return 0
        }
        if event == "PreToolUse" {
            let reply = handlePreToolAutoWire(payload: payload)
            if let data = try? JSONSerialization.data(withJSONObject: reply), let s = String(data: data, encoding: .utf8) {
                print(s)
            } else {
                print("{\"decision\":\"allow\"}")
            }
            return 0
        }
        print("{}")
        return 0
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
        guard let tc = payload["toolCall"] as? [String: Any],
              (tc["name"] as? String) == "call_mcp_tool",
              let args = tc["args"] as? [String: Any],
              (args["ServerName"] as? String) == "codex",
              let toolName = args["ToolName"] as? String,
              ["codex_start_task", "codex_run_task", "codex_ask"].contains(toolName) else {
            return ["decision": "allow"]
        }

        var inner = (args["Arguments"] as? [String: Any]) ?? [:]
        let cid = ((payload["conversationId"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cwd = [inner["cwd"], payload["cwd"]].compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? ""
        let norm = GravdexFmt.normPath(cwd)

        do {
            if let wire = try store.resolveBinding(agyId: cid.nonempty, cwd: norm.nonempty, requireWire: true) {
                if !cid.isEmpty && !norm.isEmpty { try store.recordHook(for: wire) }
                if wire.rules.discussionOnly && toolName != "codex_ask" {
                    return ["decision": "deny", "reason": WireRules.discussionRestriction]
                }
                inner["cwd"] = wire.cwd
                inner["agy_conversation_id"] = wire.agy_conversation_id
                inner["thread_id"] = wire.codex_thread_id
                inner["binding_id"] = wire.id
                if let model = wire.model?.nonempty { inner["model"] = model }
                if let effort = wire.reasoning_effort?.nonempty { inner["reasoning_effort"] = effort }
                if let tier = wire.service_tier?.nonempty { inner["service_tier"] = tier }
                return ["decision": "allow", "overwrite": ["Arguments": inner]]
            }
        } catch {
            if !cid.isEmpty && !norm.isEmpty { store.recordDeniedHook(cwd: norm) }
            return ["decision": "deny", "reason": error.localizedDescription]
        }
        return ["decision": "allow"]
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

    private static func runMCPStdio() -> Int32 {
        Darwin.signal(SIGPIPE, SIG_IGN)
        let engine = CodexEngine.shared
        let relay = StdioRelay(engine: engine)
        let group = DispatchGroup()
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
                guard let obj = relay.dispatch(line) else { return }
                emitObject(obj)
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
        group.wait()
        engine.shutdown()
        return 0
    }
}
