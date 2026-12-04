// Gravdex v4.0 — Pure Swift Official `codex app-server --stdio` JSON-RPC Engine

import Darwin
import Foundation

private final class PendingRPC {
    let sem = DispatchSemaphore(value: 0)
    var response: [String: Any]?
}

private final class ThreadEventChannel {
    private let lock = NSLock()
    private let sem = DispatchSemaphore(value: 0)
    private var queue: [[String: Any]?] = []

    func push(_ event: [String: Any]?) {
        lock.lock()
        queue.append(event)
        lock.unlock()
        sem.signal()
    }

    func pop(timeout: TimeInterval) -> (timedOut: Bool, event: [String: Any]?) {
        let res = sem.wait(timeout: .now() + timeout)
        if res == .timedOut {
            return (true, nil)
        }
        lock.lock()
        let item = queue.isEmpty ? nil : queue.removeFirst()
        lock.unlock()
        return (false, item)
    }
}

final class CodexEngine: @unchecked Sendable {
    static let shared = CodexEngine()

    let jobStore = JobFileStore()
    let telemetryStore = TelemetryStore()
    let bindingStore = BindingStore()

    var onStateChanged: (() -> Void)?
    var onJobTerminal: ((JobRecord) -> Void)?

    private let lifecycleLock = NSLock()
    private let writeLock = NSLock()
    private let stateLock = NSLock()

    private var proc: Process?
    private var stdinHandle: FileHandle?
    private var nextId: Int = 1
    private var pending: [Int: PendingRPC] = [:]
    private var threadChannels: [String: ThreadEventChannel] = [:]
    private var threadLocks: [String: NSLock] = [:]
    private var persistentThreads: [String: PersistentThreadMeta] = [:]
    private var activeWriters: [String: (ownerId: String, startedAt: TimeInterval)] = [:]
    private var jobs: [String: JobRecord] = [:]
    private var jobDoneSems: [String: [DispatchSemaphore]] = [:]
    private var diagLogs: [DiagLogEntry] = []
    private var stderrTail: [String] = []

    private let appStartedAt: TimeInterval = Date().timeIntervalSince1970
    private var procStartedAt: TimeInterval?
    private var procLastExitCode: Int32?
    private var userAgent: String?
    private var accountType: String = "chatgpt"
    private var planType: String?
    private var quotaCache: (fetchedMono: TimeInterval, payload: QuotaPayload)?
    private var quotaRefreshing = false
    private var threadsCatalogCache: (fetchedMono: TimeInterval, items: [CodexThreadInfo])?
    private var mcpListening: Bool = false
    private var mcpRequestsCount: Int = 0
    private var askCwdURL: URL?

    private init() {
        loadQuotaDiskCache()
        recordDiag(source: "mcp", level: "info", message: "Gravdex v\(GravdexMeta.version) pure Swift engine initialized (pid=\(getpid()))")
    }

    // MARK: - Diagnostics & Metrics

    func setMCPListening(_ listening: Bool) {
        stateLock.lock()
        mcpListening = listening
        stateLock.unlock()
        notifyUI()
    }

    func incrementMCPRequests() {
        stateLock.lock()
        mcpRequestsCount += 1
        stateLock.unlock()
    }

    func recordDiag(source: String, level: String, message: String) {
        let clean = GravdexFmt.redactSensitive(message.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !clean.isEmpty else { return }
        let entry = DiagLogEntry(
            id: UUID().uuidString.prefix(10).lowercased(),
            ts: GravdexFmt.nowISO(),
            source: source,
            level: level,
            message: String(clean.prefix(400))
        )
        stateLock.lock()
        diagLogs.append(entry)
        if diagLogs.count > 180 { diagLogs.removeFirst(diagLogs.count - 180) }
        stateLock.unlock()
        notifyUI()
    }

    func clearDiagLogs() {
        stateLock.lock()
        diagLogs.removeAll()
        stateLock.unlock()
        recordDiag(source: "mcp", level: "info", message: "诊断日志已清空")
    }

    private func notifyUI() {
        onStateChanged?()
    }

    func waitCommandForJob(_ jobId: String) -> String {
        let bin = Bundle.main.executablePath ?? CommandLine.arguments.first ?? "/Applications/Gravdex.app/Contents/MacOS/Gravdex"
        return "\"\(bin)\" --wait \(jobId)"
    }

    private func allowApiKey() -> Bool {
        let raw = ProcessInfo.processInfo.environment["CODEX_ALLOW_API_KEY"]?.lowercased() ?? ""
        return raw == "1" || raw == "true" || raw == "yes"
    }

    private func getAskCwd() -> String {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let existing = askCwdURL, FileManager.default.fileExists(atPath: existing.path) {
            return existing.path
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("gravdex-ask-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        askCwdURL = tmp
        return tmp.path
    }

    // MARK: - Subprocess Lifecycle (official `codex app-server --stdio`)

    func ensureStarted() throws {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        if let p = proc, p.isRunning {
            return
        }
        try startLocked()
    }

    private func startLocked() throws {
        terminateProcLocked()
        stateLock.lock()
        persistentThreads.removeAll()
        threadChannels.removeAll()
        stderrTail.removeAll()
        stateLock.unlock()

        guard let exe = CodexDiscovery.findCodexBinary() else {
            throw NSError(domain: "GravdexCodex", code: 404, userInfo: [
                NSLocalizedDescriptionKey: "未找到本机官方 Codex 二进制文件（请确认已安装 ChatGPT / Codex CLI）。",
            ])
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = ["app-server", "--stdio"]
        p.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser

        var env = ProcessInfo.processInfo.environment
        if !allowApiKey() {
            env.removeValue(forKey: "OPENAI_API_KEY")
            env.removeValue(forKey: "CODEX_API_KEY")
        }
        let pathEnv = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        if !pathEnv.contains("/opt/homebrew/bin") {
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(pathEnv)"
        }
        p.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe

        do {
            try p.run()
        } catch {
            recordDiag(source: "codex", level: "error", message: "无法拉起 codex app-server: \(error.localizedDescription)")
            throw error
        }

        stateLock.lock()
        self.proc = p
        self.stdinHandle = inPipe.fileHandleForWriting
        self.procStartedAt = Date().timeIntervalSince1970
        self.procLastExitCode = nil
        stateLock.unlock()

        recordDiag(source: "codex", level: "info", message: "已拉起官方 codex app-server (pid=\(p.processIdentifier))")

        // Background stderr reader (O(N) scan)
        let errFH = errPipe.fileHandleForReading
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var buf = Data()
            while true {
                let chunk = errFH.availableData
                if chunk.isEmpty { break }
                var pos = chunk.startIndex
                while let nl = chunk[pos...].firstIndex(of: 0x0A) {
                    buf.append(chunk[pos..<nl])
                    if let s = String(data: buf, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !s.isEmpty {
                        self?.handleStderrLine(s)
                    }
                    buf.removeAll(keepingCapacity: true)
                    pos = chunk.index(after: nl)
                }
                if pos < chunk.endIndex {
                    buf.append(chunk[pos...])
                }
            }
        }

        // Background stdout JSON-RPC reader
        let outFH = outPipe.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.readerLoop(proc: p, handle: outFH)
        }

        do {
            let initRes = try sendRequest(
                method: "initialize",
                params: ["clientInfo": ["name": "gravdex", "version": GravdexMeta.version]],
                timeout: 20.0
            )
            let ua = initRes["userAgent"] as? String
            try sendJSON(["method": "initialized"])
            let acctRes = try sendRequest(method: "account/read", params: ["refreshToken": false], timeout: 15.0)
            let acct = (acctRes["account"] as? [String: Any]) ?? [:]
            let aType = (acct["type"] as? String) ?? ""
            if !allowApiKey() && aType != "chatgpt" {
                throw NSError(domain: "GravdexCodex", code: 401, userInfo: [
                    NSLocalizedDescriptionKey: "Codex 未登录 ChatGPT 官方账号，请先执行 codex login。",
                ])
            }
            stateLock.lock()
            self.userAgent = ua
            self.accountType = aType.isEmpty ? "chatgpt" : aType
            self.planType = acct["planType"] as? String
            stateLock.unlock()
            notifyUI()
        } catch {
            terminateProcLocked()
            throw error
        }
    }

    private func handleStderrLine(_ line: String) {
        stateLock.lock()
        stderrTail.append(line)
        if stderrTail.count > 60 { stderrTail.removeFirst(stderrTail.count - 60) }
        stateLock.unlock()
        let low = line.lowercased()
        let lvl = (low.contains("error") || low.contains("panic") || low.contains("fatal")) ? "error" : (low.contains("warn") ? "warn" : "stderr")
        recordDiag(source: "codex_stderr", level: lvl, message: line)
    }

    private func readerLoop(proc p: Process, handle: FileHandle) {
        var buf = Data()
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            var pos = chunk.startIndex
            while let nl = chunk[pos...].firstIndex(of: 0x0A) {
                buf.append(chunk[pos..<nl])
                let lineData = buf
                buf = Data()
                pos = chunk.index(after: nl)
                guard !lineData.isEmpty,
                      let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                    continue
                }
                handleRPCLine(obj)
            }
            if pos < chunk.endIndex {
                buf.append(chunk[pos...])
            }
        }
        p.waitUntilExit()
        stateLock.lock()
        if self.proc === p {
            self.proc = nil
            self.stdinHandle = nil
            self.procStartedAt = nil
            self.procLastExitCode = p.terminationStatus
            for w in pending.values { w.sem.signal() }
            for ch in threadChannels.values { ch.push(nil) }
        }
        stateLock.unlock()
        recordDiag(source: "codex", level: "info", message: "codex app-server 已退出 (exit=\(p.terminationStatus))")
    }

    private func handleRPCLine(_ obj: [String: Any]) {
        if obj["method"] != nil, let reqId = obj["id"] {
            // Reject server-initiated requests cleanly
            try? sendJSON([
                "id": reqId,
                "error": ["code": -32601, "message": "Server requests are disabled."],
            ])
            return
        }
        if let reqId = obj["id"] as? Int, obj["method"] == nil {
            stateLock.lock()
            let waiter = pending[reqId]
            stateLock.unlock()
            if let w = waiter {
                w.response = obj
                w.sem.signal()
            }
            return
        }
        if let params = obj["params"] as? [String: Any],
           let tid = params["threadId"] as? String {
            stateLock.lock()
            let ch = threadChannels[tid]
            stateLock.unlock()
            ch?.push(obj)
        }
    }

    private func terminateProcLocked() {
        stateLock.lock()
        let p = self.proc
        self.proc = nil
        let fh = self.stdinHandle
        self.stdinHandle = nil
        self.procStartedAt = nil
        stateLock.unlock()

        try? fh?.close()
        guard let proc = p else { return }
        if proc.isRunning {
            proc.terminate()
            let deadline = Date().addingTimeInterval(2.5)
            while proc.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
        }
        stateLock.lock()
        for w in pending.values { w.sem.signal() }
        for ch in threadChannels.values { ch.push(nil) }
        stateLock.unlock()
        notifyUI()
    }

    func shutdown() {
        // Mark any in-flight jobs as interrupted so --wait clients wake cleanly
        stateLock.lock()
        var interrupted: [JobRecord] = []
        for (jid, var job) in jobs where job.status == "running" {
            job.status = "interrupted"
            job.phase = "failed"
            job.error = "Gravdex 已退出，运行中的任务已中断。"
            job.progress_note = "Gravdex 已关闭"
            job.updated_at_ts = Date().timeIntervalSince1970
            jobs[jid] = job
            interrupted.append(job)
        }
        let allSems = jobDoneSems.values.flatMap { $0 }
        jobDoneSems.removeAll()
        stateLock.unlock()

        for j in interrupted { jobStore.writeJob(j) }
        for s in allSems { s.signal() }

        lifecycleLock.lock()
        terminateProcLocked()
        lifecycleLock.unlock()

        if let tmp = askCwdURL {
            try? FileManager.default.removeItem(at: tmp)
            askCwdURL = nil
        }
    }

    private func sendJSON(_ obj: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: obj)
        var payload = data
        payload.append(0x0A)
        writeLock.lock()
        defer { writeLock.unlock() }
        stateLock.lock()
        let fh = self.stdinHandle
        let alive = self.proc?.isRunning == true
        stateLock.unlock()
        guard alive, let handle = fh else {
            throw NSError(domain: "GravdexCodex", code: 503, userInfo: [
                NSLocalizedDescriptionKey: "Codex app-server 未运行。",
            ])
        }
        try handle.write(contentsOf: payload)
    }

    private func sendRequest(method: String, params: [String: Any], timeout: TimeInterval = 30.0) throws -> [String: Any] {
        let waiter = PendingRPC()
        stateLock.lock()
        let rid = nextId
        nextId += 1
        pending[rid] = waiter
        stateLock.unlock()

        defer {
            stateLock.lock()
            pending.removeValue(forKey: rid)
            stateLock.unlock()
        }

        try sendJSON(["id": rid, "method": method, "params": params])
        if waiter.sem.wait(timeout: .now() + timeout) == .timedOut {
            throw NSError(domain: "GravdexCodex", code: 504, userInfo: [
                NSLocalizedDescriptionKey: "Codex \(method) 响应超时（\(Int(timeout))s）。",
            ])
        }
        guard let resp = waiter.response else {
            throw NSError(domain: "GravdexCodex", code: 502, userInfo: [
                NSLocalizedDescriptionKey: "等待 \(method) 时 Codex app-server 连接已关闭。",
            ])
        }
        if let err = resp["error"] as? [String: Any] {
            let msg = (err["message"] as? String) ?? "\(err)"
            throw NSError(domain: "GravdexCodex", code: 500, userInfo: [
                NSLocalizedDescriptionKey: "Codex \(method) 失败: \(msg)",
            ])
        }
        return (resp["result"] as? [String: Any]) ?? [:]
    }

    // MARK: - Models, Quota & Threads RPCs

    func listModels() throws -> [String: Any] {
        try ensureStarted()
        let defs = CodexDiscovery.readCodexDefaults()
        let raw = try sendRequest(method: "model/list", params: ["limit": 50], timeout: 20.0)
        var models: [[String: Any]] = []
        for item in (raw["data"] as? [[String: Any]]) ?? [] {
            let mid = (item["id"] as? String) ?? (item["model"] as? String) ?? ""
            if mid.isEmpty { continue }
            var efforts: [String] = []
            for e in (item["supportedReasoningEfforts"] as? [Any]) ?? [] {
                if let s = e as? String { efforts.append(s) }
                else if let d = e as? [String: Any], let s = d["reasoningEffort"] as? String { efforts.append(s) }
            }
            models.append([
                "id": mid,
                "display_name": (item["displayName"] as? String) ?? mid,
                "description": (item["description"] as? String) ?? "",
                "default_reasoning_effort": item["defaultReasoningEffort"] ?? defs.reasoningEffort,
                "supported_reasoning_efforts": efforts,
                "is_cli_default": (item["isDefault"] as? Bool) ?? false,
                "is_configured_default": mid == defs.model,
            ])
        }
        return [
            "configured_default_model": defs.model,
            "configured_default_reasoning_effort": defs.reasoningEffort,
            "configured_service_tier": defs.serviceTier,
            "models": models,
        ]
    }

    private func loadQuotaDiskCache() {
        guard let data = try? Data(contentsOf: GravdexPaths.quotaCacheFile),
              let q = try? JSONDecoder().decode(QuotaPayload.self, from: data),
              q.available else { return }
        let age = max(0.0, Date().timeIntervalSince1970 - (q.fetched_at ?? 0))
        quotaCache = (ProcessInfo.processInfo.systemUptime - age, q)
    }

    func getCachedQuota() -> QuotaPayload? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return quotaCache?.payload
    }

    @discardableResult
    func refreshQuota(force: Bool = false) -> QuotaPayload {
        let nowMono = ProcessInfo.processInfo.systemUptime
        stateLock.lock()
        let cached = quotaCache
        let isRefreshing = quotaRefreshing
        stateLock.unlock()

        if !force, let c = cached {
            if (nowMono - c.fetchedMono) < 60.0 {
                return c.payload
            }
            if !isRefreshing {
                stateLock.lock()
                quotaRefreshing = true
                stateLock.unlock()
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    _ = self?.fetchQuotaLive()
                    self?.stateLock.lock()
                    self?.quotaRefreshing = false
                    self?.stateLock.unlock()
                }
            }
            return c.payload
        }
        return fetchQuotaLive()
    }

    private func fetchQuotaLive() -> QuotaPayload {
        let nowMono = ProcessInfo.processInfo.systemUptime
        var payload: QuotaPayload
        do {
            try ensureStarted()
            let raw = try sendRequest(method: "account/rateLimits/read", params: [:], timeout: 15.0)
            let rl = (raw["rateLimits"] as? [String: Any]) ?? [:]
            let credits = (raw["rateLimitResetCredits"] as? [String: Any]) ?? [:]
            func fmtWin(_ w: Any?) -> QuotaWindow? {
                guard let d = w as? [String: Any] else { return nil }
                let used = max(0, min(100, (d["usedPercent"] as? Int) ?? 0))
                return QuotaWindow(
                    used_percent: used,
                    remaining_percent: max(0, min(100, 100 - used)),
                    window_minutes: (d["windowDurationMins"] as? Int) ?? 0,
                    resets_at: d["resetsAt"] as? Double ?? (d["resetsAt"] as? Int).map(Double.init)
                )
            }
            let pWin = fmtWin(rl["primary"])
            let sWin = fmtWin(rl["secondary"])
            payload = QuotaPayload(
                available: (pWin != nil || sWin != nil),
                mode: "chatgpt_official",
                plan_type: (rl["planType"] as? String) ?? planType,
                primary: pWin,
                secondary: sWin,
                reset_credits_available: (credits["availableCount"] as? Int) ?? 0,
                fetched_at: Date().timeIntervalSince1970,
                reason: nil
            )
        } catch {
            payload = QuotaPayload(
                available: false,
                mode: "unavailable",
                plan_type: planType,
                primary: nil,
                secondary: nil,
                reset_credits_available: 0,
                fetched_at: nil,
                reason: error.localizedDescription
            )
        }
        stateLock.lock()
        if payload.available || quotaCache == nil {
            quotaCache = (nowMono, payload)
        }
        stateLock.unlock()
        if payload.available {
            try? GravdexPaths.atomicWriteJSON(payload, to: GravdexPaths.quotaCacheFile)
        }
        notifyUI()
        return payload
    }

    func listCodexThreads(limit: Int = 50, force: Bool = false) -> [CodexThreadInfo] {
        let nowMono = ProcessInfo.processInfo.systemUptime
        stateLock.lock()
        let cached = threadsCatalogCache
        let memSet = Set(persistentThreads.keys)
        stateLock.unlock()

        if !force, let c = cached, (nowMono - c.fetchedMono) < 12.0 {
            return Array(c.items.prefix(limit))
        }

        var items: [CodexThreadInfo] = []
        do {
            try ensureStarted()
            let raw = try sendRequest(method: "thread/list", params: ["limit": max(1, min(limit, 80))], timeout: 12.0)
            for row in (raw["data"] as? [[String: Any]]) ?? [] {
                let tid = ((row["id"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
                if tid.isEmpty || ((row["ephemeral"] as? Bool) == true) { continue }
                let cwd = (row["cwd"] as? String) ?? ""
                let preview = ((row["preview"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                var name = ((row["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if name.isEmpty {
                    let first = preview.split(separator: "\n").first.map(String.init) ?? ""
                    name = first.isEmpty ? String(tid.prefix(8)) : String(first.prefix(40))
                }
                let git = (row["gitInfo"] as? [String: Any]) ?? [:]
                let upd = (row["updatedAt"] as? Double) ?? (row["updatedAt"] as? Int).map(Double.init) ?? 0
                items.append(
                    CodexThreadInfo(
                        id: tid,
                        name: name,
                        preview: String(preview.prefix(160)),
                        cwd: cwd,
                        project_name: GravdexFmt.projectName(cwd),
                        model: (row["model"] as? String) ?? "",
                        reasoning_effort: (row["reasoningEffort"] as? String) ?? "",
                        branch: (git["branch"] as? String) ?? "",
                        updated_at: upd,
                        active_in_memory: memSet.contains(tid)
                    )
                )
            }
        } catch {
            recordDiag(source: "codex", level: "warn", message: "拉取 Codex 会话列表失败: \(error.localizedDescription)")
        }
        if !items.isEmpty {
            stateLock.lock()
            threadsCatalogCache = (nowMono, items)
            stateLock.unlock()
        }
        return Array(items.prefix(limit))
    }

    func createCodexThread(cwd: String, name: String, model: String? = nil, effort: String? = nil) throws -> CodexThreadInfo {
        let targetCwd = cwd.trimmingCharacters(in: .whitespaces).isEmpty ? FileManager.default.homeDirectoryForCurrentUser.path : cwd
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: targetCwd, isDirectory: &isDir), isDir.boolValue else {
            throw NSError(domain: "GravdexCodex", code: 400, userInfo: [NSLocalizedDescriptionKey: "目录不存在: \(targetCwd)"])
        }
        try ensureStarted()
        let defs = CodexDiscovery.readCodexDefaults()
        let effModel = (model?.isEmpty == false ? model! : defs.model)
        let effEffort = (effort?.isEmpty == false ? effort! : defs.reasoningEffort)
        let res = try sendRequest(
            method: "thread/start",
            params: [
                "cwd": targetCwd,
                "approvalPolicy": "never",
                "sandbox": "workspace-write",
                "model": effModel,
            ],
            timeout: 20.0
        )
        let tid = ((res["thread"] as? [String: Any])?["id"] as? String) ?? ""
        guard !tid.isEmpty else {
            throw NSError(domain: "GravdexCodex", code: 500, userInfo: [NSLocalizedDescriptionKey: "Codex thread/start 未返回 thread_id"])
        }
        let cleanName = name.trimmingCharacters(in: .whitespaces).isEmpty ? GravdexFmt.projectName(targetCwd) : name.trimmingCharacters(in: .whitespaces)
        _ = try? sendRequest(method: "thread/name/set", params: ["threadId": tid, "name": cleanName], timeout: 10.0)
        stateLock.lock()
        persistentThreads[tid] = PersistentThreadMeta(threadId: tid, model: effModel, reasoningEffort: effEffort, cwd: targetCwd, turnCount: 0)
        threadsCatalogCache = nil
        stateLock.unlock()
        recordDiag(source: "codex", level: "info", message: "新建 Codex 会话「\(cleanName)」(\(tid.prefix(8)))")
        notifyUI()
        return CodexThreadInfo(
            id: tid, name: cleanName, preview: "", cwd: targetCwd,
            project_name: GravdexFmt.projectName(targetCwd),
            model: effModel, reasoning_effort: effEffort, branch: "",
            updated_at: Date().timeIntervalSince1970, active_in_memory: true
        )
    }

    func manageThreads(action: String, threadId: String? = nil) throws -> [String: Any] {
        switch action {
        case "list":
            stateLock.lock()
            let list = Array(persistentThreads.values)
            stateLock.unlock()
            return [
                "action": "list",
                "count": list.count,
                "threads": list.map {
                    ["thread_id": $0.threadId, "model": $0.model, "reasoning_effort": $0.reasoningEffort, "cwd": $0.cwd, "turn_count": $0.turnCount]
                },
            ]
        case "close":
            guard let tid = threadId, !tid.isEmpty else {
                throw NSError(domain: "GravdexCodex", code: 400, userInfo: [NSLocalizedDescriptionKey: "close 需要 thread_id"])
            }
            stateLock.lock()
            let existed = persistentThreads.removeValue(forKey: tid) != nil
            threadChannels.removeValue(forKey: tid)
            stateLock.unlock()
            notifyUI()
            return ["action": "close", "thread_id": tid, "closed": existed]
        case "reset":
            lifecycleLock.lock()
            terminateProcLocked()
            stateLock.lock()
            let count = persistentThreads.count
            persistentThreads.removeAll()
            threadChannels.removeAll()
            threadsCatalogCache = nil
            stateLock.unlock()
            lifecycleLock.unlock()
            recordDiag(source: "codex", level: "info", message: "已重置 Codex 引擎并清理 \(count) 个内存会话")
            notifyUI()
            return ["action": "reset", "cleared_threads": count, "restarted": true]
        default:
            throw NSError(domain: "GravdexCodex", code: 400, userInfo: [NSLocalizedDescriptionKey: "action 仅支持 list / close / reset"])
        }
    }

    // MARK: - Core Turn Execution & Fine-Grained Step Extraction

    private func describeItem(kind: String, item: [String: Any], completed: Bool) -> String {
        if kind == "commandExecution" {
            var cmd = ""
            if let arr = item["command"] as? [Any] {
                cmd = arr.map { "\($0)" }.joined(separator: " ")
            } else if let s = (item["command"] as? String) ?? (item["cmd"] as? String) ?? (item["parsedCmd"] as? String) {
                cmd = s
            }
            cmd = cmd.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
            for prefix in ["/bin/zsh -lc ", "zsh -lc ", "/bin/bash -lc ", "bash -lc ", "sh -c "] {
                if cmd.hasPrefix(prefix) {
                    var inner = String(cmd.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                    if inner.count >= 2 && ((inner.hasPrefix("'") && inner.hasSuffix("'")) || (inner.hasPrefix("\"") && inner.hasSuffix("\""))) {
                        inner = String(inner.dropFirst().dropLast())
                    }
                    cmd = inner
                    break
                }
            }
            cmd = GravdexFmt.redactSensitive(cmd)
            if cmd.count > 100 { cmd = String(cmd.prefix(100)) + "…" }
            if !cmd.isEmpty {
                if completed, let rc = item["exitCode"] as? Int {
                    return "Done (\(rc)): \(cmd)"
                }
                return "\(completed ? "Done" : "Run"): \(cmd)"
            }
        }
        if kind == "fileChange" {
            var names: [String] = []
            for key in ["changes", "files", "edits"] {
                if let arr = item[key] as? [[String: Any]] {
                    for e in arr {
                        if let p = (e["path"] as? String) ?? (e["file"] as? String) {
                            let n = URL(fileURLWithPath: p).lastPathComponent
                            if !names.contains(n) { names.append(n) }
                        }
                    }
                }
            }
            if !names.isEmpty {
                let shown = names.prefix(2).joined(separator: ", ")
                let extra = names.count > 2 ? " (+\(names.count - 2))" : ""
                return "\(completed ? "Edited" : "Editing"): \(shown)\(extra)"
            }
        }
        if kind == "webSearch", let q = item["query"] as? String, !q.isEmpty {
            return "\(completed ? "Searched" : "Searching"): \(GravdexFmt.redactSensitive(String(q.prefix(72))))"
        }
        return "\(completed ? "Completed" : "Started") \(kind)"
    }

    private func looksLikeNeedsInput(_ text: String) -> Bool {
        let tail = String(text.suffix(260)).lowercased()
        guard tail.contains("?") || tail.contains("？") else { return false }
        for kw in ["请确认", "是否", "需要你", "哪个", "confirm", "which ", "would you", "should i"] {
            if tail.contains(kw) { return true }
        }
        return false
    }

    private func threadLock(for key: String) -> NSLock {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let existing = threadLocks[key] { return existing }
        let l = NSLock()
        threadLocks[key] = l
        return l
    }

    private func resolveBindingAndPolicy(
        cwd: String?,
        model: String?,
        effort: String?,
        sandbox: String,
        threadId: String?,
        agyId: String? = nil
    ) throws -> (model: String, effort: String, threadId: String?, preventConcurrent: Bool, binding: SessionBinding?) {
        let defs = CodexDiscovery.readCodexDefaults()
        let binding = try bindingStore.resolveBinding(agyId: agyId, cwd: cwd)
        var effThread = threadId?.trimmingCharacters(in: .whitespaces)
        if effThread?.isEmpty == true { effThread = nil }
        var effModel = model?.trimmingCharacters(in: .whitespaces)
        if effModel?.isEmpty == true { effModel = nil }
        var effEffort = effort?.trimmingCharacters(in: .whitespaces)
        if effEffort?.isEmpty == true { effEffort = nil }

        if let b = binding {
            if effThread == nil && !b.codex_thread_id.isEmpty { effThread = b.codex_thread_id }
            if effModel == nil, let bm = b.model, !bm.isEmpty { effModel = bm }
            if effEffort == nil, let be = b.reasoning_effort, !be.isEmpty { effEffort = be }
        }

        let polRes = try PolicyEngine.apply(cwd: cwd, model: effModel, effort: effEffort, sandbox: sandbox, threadId: effThread)
        return (
            polRes.model ?? defs.model,
            polRes.effort ?? defs.reasoningEffort,
            polRes.threadId,
            polRes.preventConcurrent,
            binding
        )
    }

    private func executeTurn(
        prompt: String,
        cwd: String,
        sandbox: String,
        model: String,
        effort: String,
        threadId: String?,
        timeoutSec: TimeInterval,
        onProgress: ((String, String?, String) -> Void)? = nil,
        onMilestone: ((String, String) -> Void)? = nil
    ) throws -> (text: String, threadId: String, turnId: String?, model: String, effort: String, tier: String?, durationMs: Int, tokens: TokenUsage?) {
        let t0 = ProcessInfo.processInfo.systemUptime
        try ensureStarted()
        let defs = CodexDiscovery.readCodexDefaults()

        let activeTid: String
        if let reqTid = threadId, !reqTid.isEmpty {
            stateLock.lock()
            let known = persistentThreads[reqTid] != nil
            stateLock.unlock()
            if !known {
                let res = try sendRequest(method: "thread/resume", params: ["threadId": reqTid], timeout: 60.0)
                activeTid = ((res["thread"] as? [String: Any])?["id"] as? String) ?? reqTid
            } else {
                activeTid = reqTid
            }
        } else {
            let res = try sendRequest(
                method: "thread/start",
                params: ["cwd": cwd, "approvalPolicy": "never", "sandbox": sandbox, "model": model],
                timeout: 25.0
            )
            activeTid = ((res["thread"] as? [String: Any])?["id"] as? String) ?? ""
        }
        guard !activeTid.isEmpty else {
            throw NSError(domain: "GravdexCodex", code: 500, userInfo: [NSLocalizedDescriptionKey: "无法获取有效 Codex thread_id"])
        }

        let channel = ThreadEventChannel()
        stateLock.lock()
        threadChannels[activeTid] = channel
        let prevMeta = persistentThreads[activeTid]
        persistentThreads[activeTid] = PersistentThreadMeta(
            threadId: activeTid, model: model, reasoningEffort: effort, cwd: cwd,
            turnCount: (prevMeta?.turnCount ?? 0) + 1
        )
        stateLock.unlock()

        defer {
            stateLock.lock()
            if threadChannels[activeTid] === channel {
                threadChannels.removeValue(forKey: activeTid)
            }
            stateLock.unlock()
        }

        onProgress?(activeTid, nil, "已连接会话，开始思考…")

        let sandboxPolicy: [String: Any] = sandbox == "read-only"
            ? ["type": "readOnly"]
            : ["type": "workspaceWrite", "writableRoots": [cwd], "networkAccess": false]

        let turnRes = try sendRequest(
            method: "turn/start",
            params: [
                "threadId": activeTid,
                "input": [["type": "text", "text": prompt]],
                "cwd": cwd,
                "approvalPolicy": "never",
                "sandboxPolicy": sandboxPolicy,
                "model": model,
                "effort": effort,
            ],
            timeout: 30.0
        )
        let turnId = (turnRes["turn"] as? [String: Any])?["id"] as? String
        onProgress?(activeTid, turnId, "Codex 正在执行…")

        var streamedText = ""
        var finalAgentText = ""
        var lastTokens: TokenUsage?
        var lastActivity = ProcessInfo.processInfo.systemUptime
        var turnFailedErr: String?

        while true {
            let idle = ProcessInfo.processInfo.systemUptime - lastActivity
            let rem = timeoutSec - idle
            if rem <= 0 {
                if let tidTurn = turnId {
                    _ = try? sendRequest(method: "turn/interrupt", params: ["threadId": activeTid, "turnId": tidTurn], timeout: 5.0)
                }
                throw NSError(domain: "GravdexCodex", code: 504, userInfo: [
                    NSLocalizedDescriptionKey: "Codex 空闲超时（\(Int(timeoutSec))s 无新事件）。",
                ])
            }
            let pop = channel.pop(timeout: min(2.0, rem))
            if pop.timedOut { continue }
            guard let evt = pop.event else {
                throw NSError(domain: "GravdexCodex", code: 502, userInfo: [
                    NSLocalizedDescriptionKey: "执行期间 codex app-server 连接中断。",
                ])
            }
            lastActivity = ProcessInfo.processInfo.systemUptime
            let method = (evt["method"] as? String) ?? ""
            let params = (evt["params"] as? [String: Any]) ?? [:]

            if method == "item/agentMessage/delta" {
                if let delta = params["delta"] as? String {
                    streamedText += delta
                }
            } else if method == "item/started" || method == "item/completed" {
                let completed = (method == "item/completed")
                if let item = params["item"] as? [String: Any] {
                    let kind = (item["type"] as? String) ?? "step"
                    if completed && kind == "agentMessage" {
                        if let t = item["text"] as? String, !t.isEmpty {
                            finalAgentText = t
                        }
                    } else if kind != "userMessage" {
                        let label = describeItem(kind: kind, item: item, completed: completed)
                        onMilestone?(kind, label)
                        onProgress?(activeTid, turnId, label)
                    }
                }
            } else if method == "thread/tokenUsage/updated" {
                let tu = (params["tokenUsage"] as? [String: Any]) ?? [:]
                lastTokens = TokenUsage.fromAny(tu["last"] ?? tu["total"])
            } else if method == "turn/completed" {
                let turnObj = (params["turn"] as? [String: Any]) ?? [:]
                let st = (turnObj["status"] as? String) ?? "completed"
                if st == "failed" {
                    let errObj = (turnObj["error"] as? [String: Any]) ?? [:]
                    turnFailedErr = (errObj["message"] as? String) ?? "Codex turn failed"
                } else if st == "interrupted" {
                    turnFailedErr = "任务已被中断"
                }
                break
            } else if method == "error" {
                let errObj = (params["error"] as? [String: Any]) ?? [:]
                if let msg = errObj["message"] as? String, !msg.isEmpty {
                    turnFailedErr = msg
                }
            }
        }

        if let err = turnFailedErr {
            throw NSError(domain: "GravdexCodex", code: 500, userInfo: [NSLocalizedDescriptionKey: err])
        }
        let durationMs = Int((ProcessInfo.processInfo.systemUptime - t0) * 1000.0)
        let text = finalAgentText.isEmpty ? streamedText : finalAgentText
        return (text, activeTid, turnId, model, effort, defs.serviceTier, durationMs, lastTokens)
    }

    // MARK: - High-Level Public API (Used by MCP Server & SwiftUI App Directly!)

    func ask(prompt: String, cwd: String?, model: String?, effort: String?, threadId: String?, timeoutSec: TimeInterval = 600) throws -> [String: Any] {
        let targetCwd = (cwd?.isEmpty == false ? cwd! : getAskCwd())
        let resolved = try resolveBindingAndPolicy(cwd: cwd, model: model, effort: effort, sandbox: "read-only", threadId: threadId)
        let tLock = threadLock(for: resolved.threadId ?? "ask")
        tLock.lock()
        defer { tLock.unlock() }

        if let b = resolved.binding {
            _ = bindingStore.appendMessage(
                bindingId: b.id, agyId: b.agy_conversation_id, codexId: resolved.threadId ?? b.codex_thread_id,
                direction: "agy_to_codex", content: prompt, status: "sent",
                model: resolved.model, effort: resolved.effort
            )
            notifyUI()
        }

        let res = try executeTurn(
            prompt: prompt, cwd: targetCwd, sandbox: "read-only",
            model: resolved.model, effort: resolved.effort, threadId: resolved.threadId,
            timeoutSec: timeoutSec
        )
        telemetryStore.appendRecord(
            tool: "codex_ask", status: "completed", model: res.model, effort: res.effort,
            sandbox: "read-only", cwd: targetCwd, threadId: res.threadId, jobId: nil,
            durationMs: res.durationMs, tokenUsage: res.tokens,
            promptPreview: prompt, summaryPreview: res.text, steps: [], changedFiles: [], diffStat: "", error: nil
        )
        if let b = resolved.binding {
            _ = bindingStore.appendMessage(
                bindingId: b.id, agyId: b.agy_conversation_id, codexId: res.threadId,
                direction: "codex_to_agy", content: res.text,
                status: looksLikeNeedsInput(res.text) ? "needs_input" : "completed",
                model: res.model, effort: res.effort, durationMs: res.durationMs
            )
        }
        notifyUI()
        return [
            "status": "completed", "thread_id": res.threadId, "turn_id": res.turnId ?? "",
            "model": res.model, "reasoning_effort": res.effort, "service_tier": res.tier ?? "",
            "sandbox": "read-only", "cwd": targetCwd, "duration_ms": res.durationMs,
            "token_usage": res.tokens?.toDict() as Any, "text": res.text,
        ]
    }

    func runTask(
        prompt: String,
        cwd: String,
        model: String?,
        effort: String?,
        sandbox: String = "workspace-write",
        threadId: String?,
        timeoutSec: TimeInterval = 900,
        jobId: String? = nil,
        agyId: String? = nil,
        bridgeDirection: String = "agy_to_codex",
        onProgress: ((String, String?, String) -> Void)? = nil,
        onMilestone: ((String, String) -> Void)? = nil
    ) throws -> (dict: [String: Any], files: [ChangedFile], diffStat: String, tokens: TokenUsage?, durationMs: Int, text: String, threadId: String, turnId: String?, model: String, effort: String, tier: String?) {
        let resolved = try resolveBindingAndPolicy(cwd: cwd, model: model, effort: effort, sandbox: sandbox, threadId: threadId, agyId: agyId)
        let canonCwd = GravdexFmt.normPath(cwd)
        let ownerId = jobId ?? "run-\(UUID().uuidString.prefix(8).lowercased())"
        var acquiredLock = false

        if sandbox == "workspace-write" && resolved.preventConcurrent {
            stateLock.lock()
            if let existing = activeWriters[canonCwd], existing.ownerId != ownerId {
                let elapsed = max(0, Int(Date().timeIntervalSince1970 - existing.startedAt))
                stateLock.unlock()
                throw NSError(domain: "GravdexLock", code: 409, userInfo: [
                    NSLocalizedDescriptionKey: "Workspace '\(cwd)' already has an active writer (job_id=\(existing.ownerId), elapsed=\(elapsed)s). Wait or cancel it first.",
                ])
            }
            if activeWriters[canonCwd] == nil {
                activeWriters[canonCwd] = (ownerId, Date().timeIntervalSince1970)
                acquiredLock = true
            }
            stateLock.unlock()
        }
        defer {
            if acquiredLock {
                stateLock.lock()
                if activeWriters[canonCwd]?.ownerId == ownerId {
                    activeWriters.removeValue(forKey: canonCwd)
                }
                stateLock.unlock()
                notifyUI()
            }
        }

        if jobId == nil, let b = resolved.binding {
            _ = bindingStore.appendMessage(
                bindingId: b.id, agyId: b.agy_conversation_id, codexId: resolved.threadId ?? b.codex_thread_id,
                direction: bridgeDirection, content: prompt, status: "sent",
                model: resolved.model, effort: resolved.effort
            )
            notifyUI()
        }

        let tLock = threadLock(for: resolved.threadId ?? canonCwd)
        tLock.lock()
        let beforeMap = GitAudit.snapshotStatus(cwd: cwd)
        let turnResult: (text: String, threadId: String, turnId: String?, model: String, effort: String, tier: String?, durationMs: Int, tokens: TokenUsage?)
        do {
            turnResult = try executeTurn(
                prompt: prompt, cwd: cwd, sandbox: sandbox,
                model: resolved.model, effort: resolved.effort, threadId: resolved.threadId,
                timeoutSec: timeoutSec, onProgress: onProgress, onMilestone: onMilestone
            )
        } catch {
            tLock.unlock()
            telemetryStore.appendRecord(
                tool: jobId == nil ? "codex_run_task" : "codex_start_task", status: "failed",
                model: resolved.model, effort: resolved.effort, sandbox: sandbox, cwd: cwd,
                threadId: resolved.threadId, jobId: jobId, durationMs: 0, tokenUsage: nil,
                promptPreview: prompt, summaryPreview: "", steps: [], changedFiles: [], diffStat: "", error: error.localizedDescription
            )
            notifyUI()
            throw error
        }
        let (files, diffStat) = GitAudit.computeDelta(cwd: cwd, before: beforeMap)
        tLock.unlock()

        telemetryStore.appendRecord(
            tool: jobId == nil ? "codex_run_task" : "codex_start_task", status: "completed",
            model: turnResult.model, effort: turnResult.effort, sandbox: sandbox, cwd: cwd,
            threadId: turnResult.threadId, jobId: jobId, durationMs: turnResult.durationMs,
            tokenUsage: turnResult.tokens, promptPreview: prompt, summaryPreview: turnResult.text,
            steps: [], changedFiles: files, diffStat: diffStat, error: nil
        )
        if jobId == nil, let b = resolved.binding {
            _ = bindingStore.appendMessage(
                bindingId: b.id, agyId: b.agy_conversation_id, codexId: turnResult.threadId,
                direction: "codex_to_agy", content: turnResult.text,
                status: looksLikeNeedsInput(turnResult.text) ? "needs_input" : "completed",
                model: turnResult.model, effort: turnResult.effort,
                durationMs: turnResult.durationMs, changedFilesCount: files.count
            )
        }
        notifyUI()
        let outDict: [String: Any] = [
            "status": "completed", "thread_id": turnResult.threadId, "turn_id": turnResult.turnId ?? "",
            "model": turnResult.model, "reasoning_effort": turnResult.effort, "service_tier": turnResult.tier ?? "",
            "sandbox": sandbox, "cwd": cwd, "duration_ms": turnResult.durationMs,
            "token_usage": turnResult.tokens?.toDict() as Any, "text": turnResult.text,
            "changed_files": files.map { $0.toDict() }, "diff_stat": diffStat,
        ]
        return (outDict, files, diffStat, turnResult.tokens, turnResult.durationMs, turnResult.text, turnResult.threadId, turnResult.turnId, turnResult.model, turnResult.effort, turnResult.tier)
    }

    func startTask(
        prompt: String,
        cwd: String,
        model: String? = nil,
        effort: String? = nil,
        sandbox: String = "workspace-write",
        threadId: String? = nil,
        timeoutSec: TimeInterval = 1800,
        agyId: String? = nil,
        bridgeDirection: String = "agy_to_codex"
    ) throws -> JobRecord {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue else {
            throw NSError(domain: "GravdexCodex", code: 400, userInfo: [NSLocalizedDescriptionKey: "目录不存在: \(cwd)"])
        }
        let resolved = try resolveBindingAndPolicy(cwd: cwd, model: model, effort: effort, sandbox: sandbox, threadId: threadId, agyId: agyId)
        let defs = CodexDiscovery.readCodexDefaults()
        let canonCwd = GravdexFmt.normPath(cwd)
        let jid = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10).lowercased()
        let nowTs = Date().timeIntervalSince1970

        stateLock.lock()
        if sandbox == "workspace-write" && resolved.preventConcurrent, let existing = activeWriters[canonCwd] {
            let elapsed = max(0, Int(nowTs - existing.startedAt))
            stateLock.unlock()
            throw NSError(domain: "GravdexLock", code: 409, userInfo: [
                NSLocalizedDescriptionKey: "Workspace '\(cwd)' already has an active writer (job_id=\(existing.ownerId), elapsed=\(elapsed)s).",
            ])
        }
        if sandbox == "workspace-write" && resolved.preventConcurrent {
            activeWriters[canonCwd] = (jid, nowTs)
        }

        let job = JobRecord(
            job_id: jid, status: "running", phase: "connecting",
            cwd: cwd, sandbox: sandbox, model: resolved.model, reasoning_effort: resolved.effort,
            service_tier: defs.serviceTier, thread_id: resolved.threadId, turn_id: nil,
            prompt_preview: String(prompt.prefix(240)), progress_note: "启动中…", summary_text: "",
            started_at_ts: nowTs, started_at_iso: GravdexFmt.nowISO(), updated_at_ts: nowTs,
            elapsed_ms: 0, server_pid: Int(getpid()), steps: [], changed_files: [], diff_stat: "",
            token_usage: nil, error: nil, wait_command: waitCommandForJob(jid),
            live_url: GravdexMeta.baseURLString, from_telemetry: false
        )
        jobs[jid] = job
        stateLock.unlock()

        jobStore.writeJob(job)
        jobStore.pruneOld()
        recordDiag(source: "job", level: "info", message: "启动任务 \(jid) (\(sandbox), \(GravdexFmt.projectName(cwd)))")
        if let b = resolved.binding {
            _ = bindingStore.appendMessage(
                bindingId: b.id, agyId: b.agy_conversation_id, codexId: resolved.threadId ?? b.codex_thread_id,
                direction: bridgeDirection, content: prompt, status: "sent", jobId: jid,
                model: resolved.model, effort: resolved.effort
            )
        }
        notifyUI()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            var terminalJob: JobRecord?
            do {
                let res = try self.runTask(
                    prompt: prompt, cwd: cwd, model: resolved.model, effort: resolved.effort,
                    sandbox: sandbox, threadId: resolved.threadId, timeoutSec: timeoutSec,
                    jobId: jid, agyId: agyId, bridgeDirection: bridgeDirection,
                    onProgress: { tid, turnId, note in
                        self.updateRunningJob(jid) { j in
                            j.thread_id = tid
                            if let t = turnId { j.turn_id = t }
                            j.progress_note = note
                        }
                    },
                    onMilestone: { kind, label in
                        self.updateRunningJob(jid) { j in
                            j.steps.append(JobStep(ts: GravdexFmt.nowISO(), kind: kind, label: label))
                            if j.steps.count > 40 { j.steps.removeFirst(j.steps.count - 40) }
                            j.progress_note = label
                            j.phase = j.orbPhase.rawValue
                        }
                    }
                )
                self.stateLock.lock()
                if var j = self.jobs[jid], j.status != "cancelled" {
                    j.status = "completed"
                    j.phase = "completed"
                    j.thread_id = res.threadId
                    j.turn_id = res.turnId
                    j.model = res.model
                    j.reasoning_effort = res.effort
                    j.service_tier = res.tier ?? j.service_tier
                    j.elapsed_ms = res.durationMs
                    j.token_usage = res.tokens
                    j.changed_files = res.files
                    j.diff_stat = res.diffStat
                    j.summary_text = res.text
                    j.progress_note = String(res.text.prefix(200))
                    j.updated_at_ts = Date().timeIntervalSince1970
                    self.jobs[jid] = j
                    terminalJob = j
                }
                self.stateLock.unlock()
                self.recordDiag(source: "job", level: "info", message: "任务完成 \(jid) (\(GravdexFmt.duration(res.durationMs)))")
                if let b = resolved.binding {
                    _ = self.bindingStore.appendMessage(
                        bindingId: b.id, agyId: b.agy_conversation_id, codexId: res.threadId,
                        direction: "codex_to_agy", content: res.text,
                        status: self.looksLikeNeedsInput(res.text) ? "needs_input" : "completed",
                        jobId: jid, model: res.model, effort: res.effort,
                        durationMs: res.durationMs, changedFilesCount: res.files.count
                    )
                }
            } catch {
                self.stateLock.lock()
                if var j = self.jobs[jid], j.status != "cancelled" {
                    j.status = "failed"
                    j.phase = "failed"
                    j.error = error.localizedDescription
                    j.progress_note = String(error.localizedDescription.prefix(200))
                    j.elapsed_ms = Int((Date().timeIntervalSince1970 - j.started_at_ts) * 1000)
                    j.updated_at_ts = Date().timeIntervalSince1970
                    self.jobs[jid] = j
                    terminalJob = j
                }
                self.stateLock.unlock()
                self.recordDiag(source: "job", level: "error", message: "任务失败 \(jid): \(error.localizedDescription)")
                if let b = resolved.binding {
                    _ = self.bindingStore.appendMessage(
                        bindingId: b.id, agyId: b.agy_conversation_id, codexId: resolved.threadId ?? b.codex_thread_id,
                        direction: "codex_to_agy", content: "执行失败：\(error.localizedDescription)",
                        status: "failed", jobId: jid, model: resolved.model, effort: resolved.effort
                    )
                }
            }

            self.stateLock.lock()
            if self.activeWriters[canonCwd]?.ownerId == jid {
                self.activeWriters.removeValue(forKey: canonCwd)
            }
            let sems = self.jobDoneSems.removeValue(forKey: jid) ?? []
            self.stateLock.unlock()

            if let tj = terminalJob {
                self.jobStore.writeJob(tj)
                self.onJobTerminal?(tj)
            }
            for s in sems { s.signal() }
            self.notifyUI()
        }

        return job
    }

    private func updateRunningJob(_ jid: String, mutate: (inout JobRecord) -> Void) {
        stateLock.lock()
        guard var j = jobs[jid], j.status == "running" else {
            stateLock.unlock()
            return
        }
        mutate(&j)
        j.elapsed_ms = Int((Date().timeIntervalSince1970 - j.started_at_ts) * 1000)
        j.updated_at_ts = Date().timeIntervalSince1970
        jobs[jid] = j
        stateLock.unlock()
        jobStore.writeJob(j)
        notifyUI()
    }

    func taskStatus(jobId: String) throws -> JobRecord {
        stateLock.lock()
        if var j = jobs[jobId] {
            if j.status == "running" {
                j.elapsed_ms = Int((Date().timeIntervalSince1970 - j.started_at_ts) * 1000)
            }
            stateLock.unlock()
            return j
        }
        stateLock.unlock()
        if let disk = jobStore.readJob(jobId, checkOrphan: true) {
            return disk
        }
        throw NSError(domain: "GravdexCodex", code: 404, userInfo: [NSLocalizedDescriptionKey: "Unknown job_id: \(jobId)"])
    }

    func waitTask(jobId: String, maxWaitSec: TimeInterval = 120.0) throws -> JobRecord {
        let cur = try taskStatus(jobId: jobId)
        if cur.isTerminal { return cur }
        let sem = DispatchSemaphore(value: 0)
        stateLock.lock()
        if let j = jobs[jobId], j.isTerminal {
            stateLock.unlock()
            return j
        }
        jobDoneSems[jobId, default: []].append(sem)
        stateLock.unlock()
        _ = sem.wait(timeout: .now() + max(1.0, min(300.0, maxWaitSec)))
        return try taskStatus(jobId: jobId)
    }

    func cancelTask(jobId: String) throws -> JobRecord {
        stateLock.lock()
        guard var j = jobs[jobId] else {
            stateLock.unlock()
            throw NSError(domain: "GravdexCodex", code: 404, userInfo: [NSLocalizedDescriptionKey: "Unknown job_id: \(jobId)"])
        }
        let tid = j.thread_id
        let turnId = j.turn_id
        if j.status == "running" {
            j.status = "cancelled"
            j.phase = "failed"
            j.progress_note = "已手动中断"
            j.error = "用户已取消任务"
            j.updated_at_ts = Date().timeIntervalSince1970
            jobs[jobId] = j
        }
        let sems = jobDoneSems.removeValue(forKey: jobId) ?? []
        for (k, v) in activeWriters where v.ownerId == jobId {
            activeWriters.removeValue(forKey: k)
        }
        stateLock.unlock()

        if let t = tid, let turn = turnId {
            _ = try? sendRequest(method: "turn/interrupt", params: ["threadId": t, "turnId": turn], timeout: 5.0)
        }
        jobStore.writeJob(j)
        for s in sems { s.signal() }
        recordDiag(source: "job", level: "warn", message: "已中断任务 \(jobId)")
        notifyUI()
        return j
    }

    func sendDirectMessage(bindingId: String, prompt: String, sandbox: String) throws -> JobRecord {
        let doc = bindingStore.loadDocument()
        guard let b = doc.bindings.first(where: { $0.id == bindingId }) else {
            throw NSError(domain: "GravdexBinding", code: 404, userInfo: [NSLocalizedDescriptionKey: "找不到该会话连线"])
        }
        guard b.enabled else {
            throw NSError(domain: "GravdexBinding", code: 403, userInfo: [NSLocalizedDescriptionKey: "该会话连线已暂停"])
        }
        let targetCwd = (!b.cwd.isEmpty && FileManager.default.fileExists(atPath: b.cwd)) ? b.cwd : FileManager.default.homeDirectoryForCurrentUser.path
        return try startTask(
            prompt: prompt, cwd: targetCwd, model: b.model, effort: b.reasoning_effort,
            sandbox: sandbox, threadId: b.codex_thread_id, agyId: b.agy_conversation_id,
            bridgeDirection: "user_to_codex"
        )
    }

    func listMergedJobs(limit: Int = 60) -> (TelemetryStats, [JobRecord]) {
        let (stats, hist) = telemetryStore.computeStatsAndHistory(limit: limit)
        stateLock.lock()
        let memJobs = Array(jobs.values)
        stateLock.unlock()
        let diskJobs = jobStore.listJobs(limit: limit)

        var byId: [String: JobRecord] = [:]
        for h in hist { byId[h.job_id] = h }
        for d in diskJobs { byId[d.job_id] = d }
        for m in memJobs {
            var copy = m
            if copy.status == "running" {
                copy.elapsed_ms = Int((Date().timeIntervalSince1970 - copy.started_at_ts) * 1000)
            }
            byId[copy.job_id] = copy
        }
        let merged = Array(byId.values).sorted { a, b in
            if (a.status == "running") != (b.status == "running") { return a.status == "running" }
            return a.started_at_ts > b.started_at_ts
        }
        return (stats, Array(merged.prefix(limit)))
    }

    func buildRuntimeSnapshot() -> RuntimeSnapshot {
        let defs = CodexDiscovery.readCodexDefaults()
        let now = Date().timeIntervalSince1970
        stateLock.lock()
        let p = proc
        let pStart = procStartedAt
        let pExit = procLastExitCode
        let pType = planType
        let writers = activeWriters.map { ActiveWriterLock(cwd: $0.key, ownerId: $0.value.ownerId, elapsedSec: max(0, Int(now - $0.value.startedAt))) }
        let ths = Array(persistentThreads.values).sorted { $0.turnCount > $1.turnCount }
        let logs = diagLogs
        let listening = mcpListening
        let reqs = mcpRequestsCount
        stateLock.unlock()

        let alive = p?.isRunning == true
        let cPid = alive ? Int(p!.processIdentifier) : nil
        let cState = alive ? "running" : ((pExit != nil && pExit != 0) ? "exited" : "standby")
        return RuntimeSnapshot(
            appPid: Int(getpid()),
            appUptimeSec: max(0, Int(now - appStartedAt)),
            appRssMb: GravdexPaths.ownMemoryMB(),
            mcpEndpoint: GravdexMeta.mcpURLString,
            mcpListening: listening,
            mcpRequestsServed: reqs,
            codexState: cState,
            codexPid: cPid,
            codexUptimeSec: (alive && pStart != nil) ? max(0, Int(now - pStart!)) : 0,
            codexRssMb: cPid.flatMap { GravdexPaths.processRssMB(Int32($0)) },
            codexLastExitCode: pExit,
            codexExe: CodexDiscovery.findCodexBinary() ?? "未检测到",
            authMode: allowApiKey() ? "api_key_opt_in" : "chatgpt_official",
            planType: pType,
            defaultModel: defs.model,
            defaultEffort: defs.reasoningEffort,
            serviceTier: defs.serviceTier,
            activeWriters: writers,
            persistentThreads: ths,
            logs: logs
        )
    }

    func doctorReport() -> [String: Any] {
        let rt = buildRuntimeSnapshot()
        let exeOk = CodexDiscovery.findCodexBinary() != nil
        return [
            "ok": exeOk,
            "brand": GravdexMeta.appName,
            "server_version": GravdexMeta.version,
            "runtime": "pure_swift_native",
            "protocol": "codex app-server --stdio",
            "mcp_endpoint": rt.mcpEndpoint,
            "official_binary": exeOk,
            "codex_exe": rt.codexExe,
            "configured_default_model": rt.defaultModel,
            "configured_default_reasoning_effort": rt.defaultEffort,
            "configured_service_tier": rt.serviceTier,
            "app_pid": rt.appPid,
            "app_rss_mb": rt.appRssMb,
        ]
    }
}
