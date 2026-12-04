// Gravdex v4.0 — Ultra-Fast Pure Swift Native CLI Subcommands (<8ms startup)
// Handles: --wait <job_id>, --hook-sync, --hook-no-poll, --doctor, --mcp-stdio

import Foundation

public enum CLISubcommands {
    /// Returns exit code if handled as a CLI subcommand; returns nil to launch GUI App.
    public static func handleIfNeeded(args: [String]) -> Int32? {
        let help = "Gravdex [--wait JOB_ID [--timeout SEC] | --hook-no-poll | --hook-sync | --doctor | --mcp-stdio | --version | --help]"
        let flags = Array(args.dropFirst())
        switch flags.first {
        case nil: return nil
        case "--help", "-h": print(help); return 0
        case "--version": print(GravdexMeta.version); return 0
        case "--wait":
            if flags.count == 2 { return runWait(jobId: flags[1], timeout: 7200) }
            if flags.count == 4, flags[2] == "--timeout", let timeout = Double(flags[3]), timeout.isFinite, timeout >= 0 {
                return runWait(jobId: flags[1], timeout: timeout)
            }
        case "--hook-no-poll" where flags.count == 1: return runHookNoPoll()
        case "--hook-sync" where flags.count == 1: return runHookSync()
        case "--doctor" where flags.count == 1: return runDoctor()
        case "--mcp-stdio" where flags.count == 1: return runMCPStdio()
        default: break
        }
        fputs("Invalid arguments. \(help)\n", stderr)
        return 2
    }

    private static func runWait(jobId: String, timeout: Double) -> Int32 {
        func report(_ status: String, _ error: String, _ code: Int32) -> Int32 {
            let data = try? JSONSerialization.data(withJSONObject: ["job_id": jobId, "status": status, "error": error])
            print(String(decoding: data ?? Data("{}".utf8), as: UTF8.self))
            return code
        }
        guard JobFileStore.validID(jobId) else { return report("invalid", "Invalid job_id", 2) }
        let store = JobFileStore()
        do { try FileManager.default.createDirectory(at: store.dir, withIntermediateDirectories: true) }
        catch { return report("failed", error.localizedDescription, 1) }
        let watcher: JobDirectoryWatcher
        do { watcher = try JobDirectoryWatcher(dir: store.dir) }
        catch { return report("failed", error.localizedDescription, 1) }
        let start = ProcessInfo.processInfo.systemUptime
        while true {
            if let job = store.readJob(jobId) {
                if job.isTerminal {
                    guard let data = try? JSONSerialization.data(withJSONObject: job.toDict()) else { return report("failed", "Invalid job record", 1) }
                    print(String(decoding: data, as: UTF8.self))
                    return job.status == "completed" ? 0 : 1
                }
            } else if ProcessInfo.processInfo.systemUptime - start >= 10 {
                return report("not_found", "Job file not found", 2)
            }
            let remaining = timeout - (ProcessInfo.processInfo.systemUptime - start)
            guard remaining > 0 else { return report("timeout", "Wait timed out", 1) }
            watcher.wait(seconds: min(5, remaining))
        }
    }

    private static func hookInput() -> Data {
        var data = Data()
        do {
            while let part = try FileHandle.standardInput.read(upToCount: min(65536, 1048577 - data.count)), !part.isEmpty {
                data.append(part)
                if data.count > 1048576 { return Data() }
            }
        } catch { return Data() }
        return data
    }

    // MARK: - Global PreToolUse Hook: Block `schedule` Polling Codex (`Gravdex --hook-no-poll`)

    private static func runHookNoPoll() -> Int32 {
        let stdinData = hookInput()
        guard let obj = try? JSONSerialization.jsonObject(with: stdinData) as? [String: Any],
              let tc = obj["toolCall"] as? [String: Any],
              (tc["name"] as? String) == "schedule",
              let args = tc["args"] as? [String: Any],
              let prompt = args["Prompt"] as? String else {
            print("{\"decision\":\"allow\"}")
            return 0
        }
        let low = prompt.lowercased()
        let mentionsCodex = low.contains("codex") || low.contains("job_id") || low.range(of: "任务\\s*[0-9a-f]{8,}", options: .regularExpression) != nil
        let mentionsPoll = ["进度", "状态", "结果", "探查", "轮询", "检查", "poll", "status", "progress", "check", "finish", "完成", "等待"].contains { low.contains($0) }
        if mentionsCodex && mentionsPoll {
            let reply: [String: Any] = [
                "decision": "deny",
                "reason": "Gravdex v4.0 Native Guard: 严禁使用 schedule 定时器轮询 Codex 任务状态。请直接后台运行 codex_start_task 返回的 wait_command（Gravdex --wait <job_id>）实现零轮询单次唤醒。",
            ]
            if let data = try? JSONSerialization.data(withJSONObject: reply), let s = String(data: data, encoding: .utf8) {
                print(s)
            }
            return 0
        }
        print("{\"decision\":\"allow\"}")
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

    private static func syncAgySessions(payload: [String: Any], force: Bool) {
        let targetURL = GravdexPaths.agySessionsFile
        let modified = try? targetURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let fresh = !force && (modified.map { Date().timeIntervalSince($0) < 10 } ?? false)
        let store = BindingStore()
        let projects = store.loadProjects()
        final class ResultBox: @unchecked Sendable {
            let lock = NSLock()
            var rows: [[String: Any]] = []
        }
        let box = ResultBox()
        let failure = targetURL.appendingPathExtension("retry")
        let backoff = (try? failure.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { Date().timeIntervalSince($0) < 30 } ?? false

        let env = ProcessInfo.processInfo.environment
        if !fresh, !backoff, let addr = env["ANTIGRAVITY_LS_ADDRESS"], !addr.isEmpty,
           let csrf = env["ANTIGRAVITY_CSRF_TOKEN"], !csrf.isEmpty,
           let url = URL(string: (addr.contains("://") ? addr : "http://" + addr) + "/product.v1.ConversationService/ListConversations") {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 2.0
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
            req.setValue(csrf, forHTTPHeaderField: "x-antigravity-csrf-token")
            req.httpBody = Data("{\"pageSize\":40,\"includeArchived\":false}".utf8)

            let sem = DispatchSemaphore(value: 0)
            let task = URLSession.shared.dataTask(with: req) { data, _, _ in
                defer { sem.signal() }
                guard let data = data,
                      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let list = root["conversations"] as? [[String: Any]] else { return }
                for item in list {
                    let cid = ((item["id"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
                    if cid.isEmpty { continue }
                    let meta = (item["metadata"] as? [String: Any]) ?? [:]
                    let ann = (item["annotations"] as? [String: Any]) ?? [:]
                    let st = (item["state"] as? [String: Any]) ?? [:]
                    let pid = (meta["projectId"] as? String) ?? ""
                    let proj = projects[pid]
                    let title = ((ann["title"] as? String) ?? "").isEmpty ? (((st["summary"] as? String) ?? "").isEmpty ? String(cid.prefix(8)) : ((st["summary"] as? String) ?? "")) : ((ann["title"] as? String) ?? "")
                    box.lock.withLock { box.rows.append([
                        "id": cid,
                        "title": title,
                        "summary": (st["summary"] as? String) ?? "",
                        "project_id": pid,
                        "project_name": proj?.name ?? "",
                        "workspace_path": proj?.path ?? "",
                        "run_state": (st["runState"] as? String) ?? "RUN_STATE_IDLE",
                        "update_time": (st["updateTime"] as? String) ?? (meta["createTime"] as? String) ?? "",
                    ]) }
                }
            }
            task.resume()
            if sem.wait(timeout: .now() + 2.2) == .timedOut { task.cancel() }
        }

        let fetched = box.lock.withLock { box.rows }
        if fetched.isEmpty && !backoff && !fresh { try? GravdexPaths.atomicWrite(Data(), to: failure) }
        if !fetched.isEmpty { try? FileManager.default.removeItem(at: failure) }
        try? GravdexPaths.withFileLock(url: targetURL) {
            var convs = fetched
            if convs.isEmpty, let old = try? Data(contentsOf: targetURL) {
                let doc = try JSONSerialization.jsonObject(with: old) as? [String: Any]
                convs = doc?["conversations"] as? [[String: Any]] ?? []
            }
            var changed = !fetched.isEmpty
            if let id = payload["conversationId"] as? String, !id.isEmpty {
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
                try GravdexPaths.atomicWrite(JSONSerialization.data(withJSONObject: out), to: targetURL)
            }
        }
    }

    private static func handlePreToolAutoWire(payload: [String: Any]) -> [String: Any] {
        guard let tc = payload["toolCall"] as? [String: Any],
              (tc["name"] as? String) == "call_mcp_tool",
              let args = tc["args"] as? [String: Any],
              (args["ServerName"] as? String) == "codex",
              let toolName = args["ToolName"] as? String,
              ["codex_start_task", "codex_run_task", "codex_ask"].contains(toolName) else {
            return ["decision": "allow"]
        }

        var inner = (args["Arguments"] as? [String: Any]) ?? [:]
        let cid = ((payload["conversationId"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
        let cwd = [inner["cwd"], payload["cwd"]].compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? ""
        let norm = GravdexFmt.normPath(cwd)

        if !cid.isEmpty && !norm.isEmpty {
            try? GravdexPaths.withFileLock(url: GravdexPaths.runtimeCtxFile) {
                var byCwd: [String: Any] = [:]
                if let d = try? Data(contentsOf: GravdexPaths.runtimeCtxFile),
                   let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                   let prev = obj["by_cwd"] as? [String: Any] {
                    byCwd = prev.filter { Date().timeIntervalSince1970 - (($0.value as? [String: Any])?["updated_at_ts"] as? Double ?? 0) <= 3600 }
                }
                byCwd[norm] = ["conversation_id": cid, "updated_at_ts": Date().timeIntervalSince1970]
                if let data = try? JSONSerialization.data(withJSONObject: ["by_cwd": byCwd]) {
                    try? GravdexPaths.atomicWrite(data, to: GravdexPaths.runtimeCtxFile)
                }
            }
        }

        let store = BindingStore()
        do {
            if let wire = try store.resolveBinding(agyId: cid.isEmpty ? nil : cid, cwd: norm.isEmpty ? nil : norm) {
                var changed = false
                if ((inner["thread_id"] as? String) ?? "").isEmpty && !wire.codex_thread_id.isEmpty {
                    inner["thread_id"] = wire.codex_thread_id
                    changed = true
                }
                if ((inner["model"] as? String) ?? "").isEmpty, let m = wire.model, !m.isEmpty {
                    inner["model"] = m
                    changed = true
                }
                if ((inner["reasoning_effort"] as? String) ?? "").isEmpty, let e = wire.reasoning_effort, !e.isEmpty {
                    inner["reasoning_effort"] = e
                    changed = true
                }
                if changed {
                    return ["decision": "allow", "overwrite": ["Arguments": inner]]
                }
            }
        } catch {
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
        let task = URLSession.shared.dataTask(with: request) { data, response, _ in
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

    private static func runMCPStdio() -> Int32 {
        Darwin.signal(SIGPIPE, SIG_IGN)
        let engine = CodexEngine.shared
        let group = DispatchGroup()
        let writer = NSLock()
        let slots = DispatchSemaphore(value: 16)
        func dispatch(_ line: Data) {
            guard !line.isEmpty else { return }
            slots.wait()
            DispatchQueue.global().async(group: group) {
                defer { slots.signal() }
                let reply = MCPDispatcher.process(data: line, engine: engine)
                guard let obj = reply, var out = try? JSONSerialization.data(withJSONObject: obj) else { return }
                out.append(10)
                writer.withLock { try? FileHandle.standardOutput.write(contentsOf: out) }
            }
        }
        var tail = Data()
        var bytes = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = Darwin.read(STDIN_FILENO, &bytes, bytes.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            let data = bytes.prefix(count)
            var start = data.startIndex
            for i in data.indices where data[i] == 10 {
                tail.append(contentsOf: data[start..<i])
                dispatch(tail)
                tail = Data()
                start = i + 1
            }
            tail.append(contentsOf: data[start...])
        }
        dispatch(tail)
        group.wait()
        engine.shutdown()
        return 0
    }
}
