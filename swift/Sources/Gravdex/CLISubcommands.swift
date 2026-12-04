// Gravdex v4.0 — Ultra-Fast Pure Swift Native CLI Subcommands (<8ms startup)
// Handles: --wait <job_id>, --hook-sync, --hook-no-poll, --doctor, --mcp-stdio

import Foundation

enum CLISubcommands {
    /// Returns exit code if handled as a CLI subcommand; returns nil to launch GUI App.
    static func handleIfNeeded(args: [String]) -> Int32? {
        if let idx = args.firstIndex(of: "--wait") {
            let jobId = (idx + 1 < args.count) ? args[idx + 1] : ""
            return runWait(jobId: jobId)
        }
        if args.contains("--hook-no-poll") {
            return runHookNoPoll()
        }
        if args.contains("--hook-sync") {
            return runHookSync()
        }
        if args.contains("--doctor") {
            return runDoctor()
        }
        if args.contains("--mcp-stdio") {
            return runMCPStdio()
        }
        return nil
    }

    // MARK: - Zero-Polling Native Blocker (`Gravdex --wait <job_id>`)

    private static func runWait(jobId: String) -> Int32 {
        let jid = jobId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !jid.isEmpty else {
            fputs("Usage: Gravdex --wait <job_id>\n", stderr)
            return 2
        }
        let store = JobFileStore()
        let deadline = Date().addingTimeInterval(3600)
        var missingTicks = 0
        while Date() < deadline {
            if let job = store.readJob(jid, checkOrphan: true) {
                if job.isTerminal {
                    if let data = try? JSONSerialization.data(withJSONObject: job.toDict(), options: [.prettyPrinted, .sortedKeys]),
                       let text = String(data: data, encoding: .utf8) {
                        print(text)
                    }
                    return job.status == "completed" ? 0 : 1
                }
            } else {
                missingTicks += 1
                if missingTicks > 40 {
                    print("{\"job_id\":\"\(jid)\",\"status\":\"not_found\",\"error\":\"Job file not found\"}")
                    return 2
                }
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        print("{\"job_id\":\"\(jid)\",\"status\":\"timeout\",\"error\":\"Wait timed out\"}")
        return 1
    }

    // MARK: - Global PreToolUse Hook: Block `schedule` Polling Codex (`Gravdex --hook-no-poll`)

    private static func runHookNoPoll() -> Int32 {
        let stdinData = FileHandle.standardInput.readDataToEndOfFile()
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
        let stdinData = FileHandle.standardInput.readDataToEndOfFile()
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
        if !force, let attrs = try? FileManager.default.attributesOfItem(atPath: targetURL.path),
           let mod = attrs[.modificationDate] as? Date, Date().timeIntervalSince(mod) < 10.0 {
            return
        }
        let store = BindingStore()
        let projects = store.loadProjects()
        var convs: [[String: Any]] = []

        let env = ProcessInfo.processInfo.environment
        if let addr = env["ANTIGRAVITY_LS_ADDRESS"], !addr.isEmpty,
           let csrf = env["ANTIGRAVITY_CSRF_TOKEN"], !csrf.isEmpty,
           let url = URL(string: "http://\(addr)/product.v1.ConversationService/ListConversations") {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 2.0
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
            req.setValue(csrf, forHTTPHeaderField: "x-antigravity-csrf-token")
            req.httpBody = Data("{\"pageSize\":40,\"includeArchived\":false}".utf8)

            let sem = DispatchSemaphore(value: 0)
            URLSession.shared.dataTask(with: req) { data, _, _ in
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
                    convs.append([
                        "id": cid,
                        "title": title,
                        "summary": (st["summary"] as? String) ?? "",
                        "project_id": pid,
                        "project_name": proj?.name ?? "",
                        "workspace_path": proj?.path ?? "",
                        "run_state": (st["runState"] as? String) ?? "RUN_STATE_IDLE",
                        "update_time": (st["updateTime"] as? String) ?? (meta["createTime"] as? String) ?? "",
                    ])
                }
            }.resume()
            _ = sem.wait(timeout: .now() + 2.2)
        }

        if !convs.isEmpty {
            let out: [String: Any] = ["updated_at": GravdexFmt.nowISO(), "conversations": convs]
            if let data = try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted]) {
                try? GravdexPaths.atomicWrite(data, to: targetURL)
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
        let cwd = ((inner["cwd"] as? String) ?? (payload["cwd"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
        let norm = GravdexFmt.normPath(cwd)

        if !cid.isEmpty && !norm.isEmpty {
            var byCwd: [String: Any] = [:]
            if let d = try? Data(contentsOf: GravdexPaths.runtimeCtxFile),
               let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               let prev = obj["by_cwd"] as? [String: Any] {
                byCwd = prev
            }
            byCwd[norm] = ["conversation_id": cid, "updated_at_ts": Date().timeIntervalSince1970]
            if let data = try? JSONSerialization.data(withJSONObject: ["by_cwd": byCwd]) {
                try? GravdexPaths.atomicWrite(data, to: GravdexPaths.runtimeCtxFile)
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
        let report = CodexEngine.shared.doctorReport()
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]),
           let s = String(data: data, encoding: .utf8) {
            print(s)
        }
        return (report["ok"] as? Bool) == true ? 0 : 1
    }

    // MARK: - `--mcp-stdio` (Optional CLI Stdio Fallback)

    private static func runMCPStdio() -> Int32 {
        let engine = CodexEngine.shared
        let stdin = FileHandle.standardInput
        let stdout = FileHandle.standardOutput
        var buf = Data()
        while true {
            let chunk = stdin.availableData
            if chunk.isEmpty { break }
            buf.append(chunk)
            while let nl = buf.firstIndex(of: 0x0A) {
                let lineData = buf[..<nl]
                buf.removeSubrange(...nl)
                guard !lineData.isEmpty,
                      let msg = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else { continue }
                let (_, resp) = MCPDispatcher.handleMessage(engine: engine, message: msg)
                if let r = resp, var out = try? JSONSerialization.data(withJSONObject: r) {
                    out.append(0x0A)
                    try? stdout.write(contentsOf: out)
                }
            }
        }
        engine.shutdown()
        return 0
    }
}
