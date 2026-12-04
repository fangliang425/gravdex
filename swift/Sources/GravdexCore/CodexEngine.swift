// Gravdex — Pure Swift Official `codex app-server --stdio` JSON-RPC Engine

import Darwin
import Foundation

private final class PendingRPC {
    let sem = DispatchSemaphore(value: 0)
    var response: [String: Any]?
}

final class ThreadEventChannel {
    private let lock = NSLock()
    private let sem = DispatchSemaphore(value: 0)
    private var queue: [[String: Any]?] = []

    private var head = 0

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
        let item = queue[head]
        queue[head] = nil
        head += 1
        if head == queue.count || (head >= 1024 && head >= queue.count / 2) {
            queue.removeFirst(head)
            head = 0
        }
        lock.unlock()
        return (false, item)
    }
}

final class CodexEngine: @unchecked Sendable {
    static let shared = CodexEngine()

    let jobStore: JobFileStore
    let telemetryStore: TelemetryStore
    let bindingStore: BindingStore
    let codexCatalog: CodexCatalog
    private let configURL: URL
    private let quotaURL: URL
    private let binaryLookup: () -> String?

    var onStateChanged: (() -> Void)?
    var onJobTerminal: ((JobRecord) -> Void)?

    private let lifecycleLock = NSLock()
    private let writeLock = NSLock()
    private let stateLock = NSLock()

    private var shuttingDown = false
    private var proc: Process?
    private var stdinHandle: FileHandle?
    private var nextId: Int = 1
    private var pending: [Int: PendingRPC] = [:]
    private var turnIDs: [String: String] = [:]
    private var threadChannels: [String: ThreadEventChannel] = [:]
    private var threadLocks: [String: (lock: NSLock, users: Int)] = [:]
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
    private var quotaRefreshing: DispatchGroup?
    private let diskModelLock = NSLock()
    private let diskModelURL: URL
    private let diskModelPath: String
    private var diskModelCache: (FileStamp, [CodexModelOption])?
    private var modelCache: (time: TimeInterval, options: [CodexModelOption])?
    private var threadsCatalogCache: (fetchedMono: TimeInterval, catalogRevision: UInt64, items: [CodexThreadInfo])?
    private var mcpListening: Bool = false
    private var mcpRequestsCount: Int = 0
    private var askCwdURL: URL?

    init(jobStore: JobFileStore = JobFileStore(), telemetryStore: TelemetryStore = TelemetryStore(),
         bindingStore: BindingStore = BindingStore(), quotaURL: URL = GravdexPaths.quotaCacheFile,
         configURL: URL = GravdexPaths.codexConfigToml,
         codexCatalog: CodexCatalog? = nil,
         binaryLookup: @escaping () -> String? = CodexDiscovery.findCodexBinary) {
        self.configURL = configURL
        let codexHome = configURL.deletingLastPathComponent()
        self.codexCatalog = codexCatalog ?? CodexCatalog(codexHome: codexHome)
        diskModelURL = codexHome.appendingPathComponent("models_cache.json")
        diskModelPath = diskModelURL.path
        self.binaryLookup = binaryLookup
        self.jobStore = jobStore
        self.telemetryStore = telemetryStore
        self.bindingStore = bindingStore
        self.quotaURL = quotaURL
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
        recordDiag(source: "mcp", level: "info", message: "Diagnostic logs cleared")
    }

    private let notificationLock = NSLock()
    private var pendingNotification: DispatchWorkItem?

    private func notifyUI(immediate: Bool = false) {
        notificationLock.withLock {
            pendingNotification?.cancel()
            pendingNotification = nil
            if immediate {
                DispatchQueue.main.async { [weak self] in self?.onStateChanged?() }
                return
            }
            let item = DispatchWorkItem { [weak self] in self?.onStateChanged?() }
            pendingNotification = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: item)
        }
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
        if stateLock.withLock({ shuttingDown }) { throw CancellationError() }
        if stateLock.withLock({ proc?.isRunning == true }) {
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

        guard let exe = binaryLookup() else {
            throw NSError(domain: "GravdexCodex", code: 404, userInfo: [
                NSLocalizedDescriptionKey: GravdexL10n.text(
                    "未找到本机官方 Codex 二进制文件（请确认已安装 ChatGPT / Codex CLI）。",
                    "Official local Codex binary not found (install OpenAI Codex CLI or Codex Desktop)."
                ),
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
            recordDiag(source: "codex", level: "error", message: "Failed to spawn codex app-server: \(error.localizedDescription)")
            throw error
        }

        stateLock.lock()
        self.proc = p
        self.stdinHandle = inPipe.fileHandleForWriting
        self.procStartedAt = Date().timeIntervalSince1970
        self.procLastExitCode = nil
        stateLock.unlock()

        recordDiag(source: "codex", level: "info", message: "Spawned official codex app-server (pid=\(p.processIdentifier))")

        // Background stderr reader (O(N) scan)
        let errFH = errPipe.fileHandleForReading
        let stderrReader = Thread { [weak self] in
            Self.readLines(from: errFH, limit: 16384) { data in
                self?.handleStderrLine(String(decoding: data, as: UTF8.self))
            }
        }
        stderrReader.name = "Gravdex.stderr"
        stderrReader.start()

        let outFH = outPipe.fileHandleForReading
        let reader = Thread { [weak self] in self?.readerLoop(proc: p, handle: outFH) }
        reader.name = "Gravdex.rpc"
        reader.start()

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
                    NSLocalizedDescriptionKey: GravdexL10n.text(
                        "Codex 未登录 ChatGPT 官方账号，请先执行 codex login。",
                        "Codex is not signed in to an official ChatGPT account. Run `codex login` first."
                    ),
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

    private static func readLines(from handle: FileHandle, limit: Int, consume: (Data) -> Void) {
        var line = Data()
        var bytes = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = Darwin.read(handle.fileDescriptor, &bytes, bytes.count)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { break }
            var start = 0
            for i in 0..<n where bytes[i] == 10 {
                line.append(contentsOf: bytes[start..<i].prefix(limit - line.count))
                if !line.isEmpty { consume(line) }
                line.removeAll(keepingCapacity: true)
                start = i + 1
            }
            line.append(contentsOf: bytes[start..<n].prefix(limit - line.count))
        }
        if !line.isEmpty { consume(line) }
    }

    private let replyQueue = DispatchQueue(label: "Gravdex.rpc.replies")

    private func readerLoop(proc p: Process, handle: FileHandle) {
        Self.readLines(from: handle, limit: Int.max) { data in
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               stateLock.withLock({ proc === p }) { handleRPCLine(obj, process: p) }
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
        recordDiag(source: "codex", level: "info", message: "codex app-server exited (exit=\(p.terminationStatus))")
    }

    private func handleRPCLine(_ obj: [String: Any], process: Process) {
        if obj["method"] != nil, let reqId = obj["id"] {
            // Reject server-initiated requests cleanly
            replyQueue.async { try? self.sendJSON([
                "id": reqId,
                "error": ["code": -32601, "message": "Server requests are disabled."],
            ], expected: process) }
            return
        }
        if let reqId = obj["id"] as? Int, obj["method"] == nil {
            stateLock.lock()
            let waiter = proc === process ? pending[reqId] : nil
            waiter?.response = obj
            stateLock.unlock()
            if let w = waiter {
                w.sem.signal()
            }
            return
        }
        if let params = obj["params"] as? [String: Any],
           let tid = params["threadId"] as? String {
            stateLock.lock()
            let ch = proc === process ? threadChannels[tid] : nil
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

        defer { writeLock.withLock { try? fh?.close() } }
        guard let proc = p else { return }
        if proc.isRunning {
            proc.terminate()
            let deadline = Date().addingTimeInterval(2.5)
            while proc.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
                proc.waitUntilExit()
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
        shuttingDown = true
        var interrupted: [JobRecord] = []
        for (jid, var job) in jobs where job.status == "running" {
            job.status = "interrupted"
            job.phase = "failed"
            job.error = GravdexL10n.text("Gravdex 已退出，运行中的任务已中断。", "Gravdex exited; running task was interrupted.")
            job.progress_note = GravdexL10n.text("Gravdex 已关闭", "Gravdex stopped")
            job.updated_at_ts = Date().timeIntervalSince1970
            jobs[jid] = job
            interrupted.append(job)
        }
        let allSems = jobDoneSems.values.flatMap { $0 }
        jobDoneSems.removeAll()
        stateLock.unlock()

        for j in interrupted { jobStore.writeJob(j) }
        if !interrupted.isEmpty { notifyUI(immediate: true) }
        for s in allSems { s.signal() }

        lifecycleLock.lock()
        terminateProcLocked()
        lifecycleLock.unlock()

        stateLock.lock()
        defer { stateLock.unlock() }
        if let tmp = askCwdURL {
            try? FileManager.default.removeItem(at: tmp)
            askCwdURL = nil
        }
    }

    private func sendJSON(_ obj: [String: Any], expected: Process? = nil) throws {
        let data = try JSONSerialization.data(withJSONObject: obj)
        var payload = data
        payload.append(0x0A)
        writeLock.lock()
        defer { writeLock.unlock() }
        stateLock.lock()
        let fh = self.stdinHandle
        let alive = self.proc?.isRunning == true && (expected == nil || proc === expected)
        stateLock.unlock()
        guard alive, let handle = fh else {
            throw NSError(domain: "GravdexCodex", code: 503, userInfo: [
                NSLocalizedDescriptionKey: GravdexL10n.text("Codex app-server 未运行。", "Codex app-server is not running."),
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
                NSLocalizedDescriptionKey: GravdexL10n.text("Codex \(method) 响应超时（\(Int(timeout))s）。", "Codex \(method) timed out (\(Int(timeout))s)."),
            ])
        }
        guard let resp = stateLock.withLock({ waiter.response }) else {
            throw NSError(domain: "GravdexCodex", code: 502, userInfo: [
                NSLocalizedDescriptionKey: GravdexL10n.text("等待 \(method) 时 Codex app-server 连接已关闭。", "Codex app-server closed while waiting for \(method)."),
            ])
        }
        if let err = resp["error"] as? [String: Any] {
            let msg = (err["message"] as? String) ?? "\(err)"
            throw NSError(domain: "GravdexCodex", code: 500, userInfo: [
                NSLocalizedDescriptionKey: GravdexL10n.text("Codex \(method) 失败: \(msg)", "Codex \(method) failed: \(msg)"),
            ])
        }
        return (resp["result"] as? [String: Any]) ?? [:]
    }

    // MARK: - Models, Quota & Threads RPCs

    func listModels() throws -> [String: Any] {
        try ensureStarted()
        let defs = CodexDiscovery.readCodexDefaults(url: configURL)
        let raw = try sendRequest(method: "model/list", params: ["limit": 50], timeout: 20.0)
        let rows = raw["data"] as? [[String: Any]] ?? []
        var options: [CodexModelOption] = []
        var models: [[String: Any]] = []
        for row in rows {
            guard let option = CodexModelOption.parse(row), !options.contains(where: { $0.id == option.id }) else { continue }
            options.append(option)
            var item = try JSONSerialization.jsonObject(with: JSONEncoder().encode(option)) as? [String: Any] ?? [:]
            item["is_cli_default"] = row["isDefault"] as? Bool ?? false
            item["is_configured_default"] = option.id == defs.model
            models.append(item)
        }
        guard !options.isEmpty else {
            throw NSError(domain: "GravdexCodex", code: 502, userInfo: [
                NSLocalizedDescriptionKey: GravdexL10n.text("Codex 未返回模型目录", "Codex returned an empty model catalog"),
            ])
        }
        stateLock.withLock { modelCache = (ProcessInfo.processInfo.systemUptime, options) }
        return [
            "configured_default_model": defs.model,
            "configured_default_reasoning_effort": defs.reasoningEffort,
            "configured_service_tier": defs.serviceTier,
            "models": models,
        ]
    }

    func listModelOptions(force: Bool = false, preferLive: Bool = false) -> [CodexModelOption] {
        let (cached, ready) = stateLock.withLock { (modelCache, proc?.isRunning == true) }
        if !force, let cached, ProcessInfo.processInfo.systemUptime - cached.time < 60 { return cached.options }
        func disk() -> [CodexModelOption] {
            diskModelLock.withLock {
                guard let stamp = FileStamp(path: diskModelPath) else { diskModelCache = nil; return [] }
                if let hit = diskModelCache, hit.0 == stamp { return hit.1 }
                guard let data = try? Data(contentsOf: diskModelURL),
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rows = object["models"] as? [[String: Any]] else { return [] }
                let options = rows.compactMap(CodexModelOption.parse)
                diskModelCache = (stamp, options)
                return options
            }
        }
        if !force && (!ready || (!preferLive && cached == nil)) {
            let options = disk()
            if !options.isEmpty || !ready { return options }
        }
        if (try? listModels()) != nil { return stateLock.withLock { modelCache?.options ?? [] } }
        return cached?.options ?? disk()
    }

    private func loadQuotaDiskCache() {
        guard let data = try? Data(contentsOf: quotaURL),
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
        let now = ProcessInfo.processInfo.systemUptime
        stateLock.lock()
        let cached = quotaCache
        if !force, let cached, now - cached.fetchedMono < (cached.payload.available ? 60 : 10) {
            stateLock.unlock()
            return cached.payload
        }
        if let group = quotaRefreshing {
            stateLock.unlock()
            if !force, let cached { return cached.payload }
            group.wait()
            return stateLock.withLock { quotaCache!.payload }
        }
        let group = DispatchGroup()
        group.enter()
        quotaRefreshing = group
        stateLock.unlock()

        @Sendable func refresh() -> QuotaPayload {
            defer {
                stateLock.withLock { quotaRefreshing = nil }
                group.leave()
            }
            return fetchQuotaLive()
        }
        if !force, let cached {
            DispatchQueue.global(qos: .utility).async { _ = refresh() }
            return cached.payload
        }
        return refresh()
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
                plan_type: (rl["planType"] as? String) ?? stateLock.withLock { planType },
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
                plan_type: stateLock.withLock { planType },
                primary: nil,
                secondary: nil,
                reset_credits_available: 0,
                fetched_at: nil,
                reason: error.localizedDescription
            )
        }
        stateLock.lock()
        quotaCache = (nowMono, payload)
        stateLock.unlock()
        if payload.available {
            try? GravdexPaths.atomicWriteJSON(payload, to: quotaURL)
        }
        notifyUI()
        return payload
    }

    func listCodexThreads(limit: Int = 50, force: Bool = false) -> [CodexThreadInfo] {
        let nowMono = ProcessInfo.processInfo.systemUptime
        let catalogSnapshot = codexCatalog.snapshot()
        stateLock.lock()
        let cached = threadsCatalogCache
        let memSet = Set(persistentThreads.keys)
        stateLock.unlock()

        if !force, let c = cached,
           c.catalogRevision == catalogSnapshot.revision,
           (nowMono - c.fetchedMono) < 12.0 {
            return Array(c.items.lazy.filter { GravdexFmt.isProjectDirectory($0.cwd) }.prefix(max(0, limit)).map { item in
                var updated = item
                updated.active_in_memory = memSet.contains(item.id)
                return updated
            })
        }

        var items: [CodexThreadInfo] = []
        do {
            try ensureStarted()
            let raw: [String: Any]
            do {
                raw = try sendRequest(
                    method: "thread/list",
                    params: ["limit": 100, "useStateDbOnly": true, "sortKey": "updated_at"],
                    timeout: 12.0
                )
            } catch let err as NSError where err.domain == "GravdexCodex" && err.code == 500 {
                // Fall back for older Codex CLI builds that reject useStateDbOnly / sortKey.
                raw = try sendRequest(method: "thread/list", params: ["limit": 100], timeout: 12.0)
            }
            var projects: [String: String] = [:]
            for project in bindingStore.loadProjects().values where !project.path.isEmpty {
                projects[GravdexFmt.normPath(project.path)] = project.name
            }
            var deduped: [String: (order: Int, rpcUpdatedAt: Double, info: CodexThreadInfo)] = [:]
            for (index, row) in ((raw["data"] as? [[String: Any]]) ?? []).enumerated() {
                let tid = ((row["id"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
                if tid.isEmpty || ((row["ephemeral"] as? Bool) == true) { continue }
                if let attached = (row["attachedToThreadId"] as? String)?.nonempty, !attached.isEmpty { continue }
                if let parent = (row["parentThreadId"] as? String)?.nonempty, !parent.isEmpty { continue }

                let rawCwd = (row["cwd"] as? String) ?? ""
                let rpcProjectId = ((row["projectId"] ?? row["project_id"]) as? String)?.nonempty
                let rpcProjectName = ((row["projectName"] ?? row["project_name"]) as? String)?.nonempty
                let rpcUpdatedAt = (row["updatedAt"] as? Double) ?? (row["updatedAt"] as? Int).map(Double.init) ?? 0

                guard let resolved = codexCatalog.resolveThread(
                    id: tid,
                    rpcCwd: rawCwd,
                    rpcProjectId: rpcProjectId,
                    rpcProjectName: rpcProjectName,
                    rpcUpdatedAt: rpcUpdatedAt,
                    agyProjectsByNormPath: projects,
                    snapshot: catalogSnapshot
                ) else { continue }

                let preview = ((row["preview"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                var name = ((row["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if name.isEmpty {
                    let first = preview.split(separator: "\n").first.map(String.init) ?? ""
                    name = first.isEmpty ? String(tid.prefix(8)) : String(first.prefix(40))
                }
                let git = (row["gitInfo"] as? [String: Any]) ?? [:]
                let branch = resolved.cwdChangedFromRPC ? "" : ((git["branch"] as? String) ?? "")
                let info = CodexThreadInfo(
                    normCwd: resolved.normCwd, id: tid,
                    name: name,
                    preview: String(preview.prefix(160)),
                    cwd: resolved.cwd,
                    project_name: resolved.projectName,
                    model: (row["model"] as? String) ?? "",
                    reasoning_effort: (row["reasoningEffort"] as? String) ?? "",
                    branch: branch,
                    updated_at: resolved.updatedAt,
                    active_in_memory: memSet.contains(tid)
                )
                if let existing = deduped[tid] {
                    if rpcUpdatedAt > existing.rpcUpdatedAt
                        || (rpcUpdatedAt == existing.rpcUpdatedAt && info.updated_at > existing.info.updated_at) {
                        deduped[tid] = (existing.order, rpcUpdatedAt, info)
                    }
                } else {
                    deduped[tid] = (index, rpcUpdatedAt, info)
                }
            }
            items = deduped.values.sorted {
                $0.info.updated_at != $1.info.updated_at ? $0.info.updated_at > $1.info.updated_at : $0.order < $1.order
            }.map(\.info)
        } catch {
            recordDiag(source: "codex", level: "warn", message: "Failed to list Codex threads: \(error.localizedDescription)")
            return Array((cached?.items ?? []).lazy.filter { GravdexFmt.isProjectDirectory($0.cwd) }.prefix(max(0, limit)))
        }
        do {
            stateLock.lock()
            threadsCatalogCache = (nowMono, catalogSnapshot.revision, items)
            stateLock.unlock()
        }
        return Array(items.prefix(max(0, limit)))
    }

    func createCodexThread(cwd: String, name: String, model: String? = nil, effort: String? = nil) throws -> CodexThreadInfo {
        let targetCwd = cwd.trimmingCharacters(in: .whitespaces).isEmpty ? FileManager.default.homeDirectoryForCurrentUser.path : cwd
        guard GravdexFmt.isProjectDirectory(targetCwd) else {
            throw NSError(domain: "GravdexCodex", code: 400, userInfo: [NSLocalizedDescriptionKey: GravdexL10n.text("目录不存在: \(targetCwd)", "Directory does not exist: \(targetCwd)")])
        }
        try ensureStarted()
        let defs = CodexDiscovery.readCodexDefaults(url: configURL)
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
            throw NSError(domain: "GravdexCodex", code: 500, userInfo: [NSLocalizedDescriptionKey: GravdexL10n.text("Codex thread/start 未返回 thread_id", "Codex thread/start did not return a thread_id")])
        }
        let cleanName = name.trimmingCharacters(in: .whitespaces).isEmpty ? GravdexFmt.projectName(targetCwd) : name.trimmingCharacters(in: .whitespaces)
        _ = try? sendRequest(method: "thread/name/set", params: ["threadId": tid, "name": cleanName], timeout: 10.0)
        stateLock.lock()
        persistentThreads[tid] = PersistentThreadMeta(threadId: tid, model: effModel, reasoningEffort: effEffort, cwd: targetCwd, turnCount: 0)
        threadsCatalogCache = nil
        stateLock.unlock()
        recordDiag(source: "codex", level: "info", message: "Created Codex thread \"\(cleanName)\" (\(tid.prefix(8)))")
        notifyUI()
        var agyProjects: [String: String] = [:]
        for project in bindingStore.loadProjects().values where !project.path.isEmpty {
            agyProjects[GravdexFmt.normPath(project.path)] = project.name
        }
        return CodexThreadInfo(
            normCwd: GravdexFmt.normPath(targetCwd),
            id: tid, name: cleanName, preview: "", cwd: targetCwd,
            project_name: codexCatalog.projectName(forCwd: targetCwd, fallbackAgyProjects: agyProjects),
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
                throw NSError(domain: "GravdexCodex", code: 400, userInfo: [NSLocalizedDescriptionKey: "close requires thread_id"])
            }
            stateLock.lock()
            let existed = persistentThreads.removeValue(forKey: tid) != nil
            let channel = threadChannels.removeValue(forKey: tid)
            let turn = turnIDs.removeValue(forKey: tid)
            stateLock.unlock()
            notifyUI()
            if let turn { _ = try? sendRequest(method: "turn/interrupt", params: ["threadId": tid, "turnId": turn], timeout: 5) }
            channel?.push(nil)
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
            recordDiag(source: "codex", level: "info", message: "Reset Codex engine and cleared \(count) resident thread(s)")
            notifyUI()
            return ["action": "reset", "cleared_threads": count, "restarted": true]
        default:
            throw NSError(domain: "GravdexCodex", code: 400, userInfo: [NSLocalizedDescriptionKey: "action must be one of list / close / reset"])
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
        let entry = threadLocks[key] ?? (NSLock(), 0)
        threadLocks[key] = (entry.lock, entry.users + 1)
        return entry.lock
    }

    private func releaseThreadLock(_ key: String) {
        stateLock.withLock {
            guard let entry = threadLocks[key] else { return }
            if entry.users == 1 { threadLocks.removeValue(forKey: key) }
            else { threadLocks[key] = (entry.lock, entry.users - 1) }
        }
    }

    private typealias EffectiveTaskParams = (model: String, effort: String, tier: String, threadId: String?, preventConcurrent: Bool, binding: SessionBinding?)
    typealias TaskResult = (dict: [String: Any], files: [ChangedFile], diffStat: String, tokens: TokenUsage?, durationMs: Int, text: String, threadId: String, turnId: String?, model: String, effort: String, tier: String?)

    private func resolveEffectiveParams(cwd: String?, model: String?, effort: String?, serviceTier: String?,
                                        sandbox: String, threadId: String?, agyId: String? = nil) throws
        -> EffectiveTaskParams {
        guard ["workspace-write", "read-only"].contains(sandbox) else { throw POSIXError(.EINVAL) }
        let defs = CodexDiscovery.readCodexDefaults(url: configURL)
        let policyURL = quotaURL.deletingLastPathComponent().appendingPathComponent("codex-mcp-policy.json")
        let project = try cwd?.nonempty ?? bindingStore.resolveBinding(agyId: agyId, requireWire: true)?.cwd
        let policy = try PolicyEngine.loadPolicy(cwd: project, globalURL: policyURL)
        let binding = policy?.use_gravdex_bindings == false ? nil : try bindingStore.resolveBinding(agyId: agyId, cwd: cwd, requireWire: true)
        let result = try PolicyEngine.apply(policy: policy, model: binding?.model?.nonempty ?? model?.nonempty,
                                            effort: binding?.reasoning_effort?.nonempty ?? effort?.nonempty, sandbox: sandbox,
                                            threadId: binding?.codex_thread_id ?? threadId?.nonempty)
        let tier = CodexServiceTierOption.canonicalID(binding?.service_tier?.nonempty ?? serviceTier?.nonempty ?? defs.serviceTier)
        return (result.model ?? defs.model, result.effort ?? defs.reasoningEffort, tier, result.threadId, result.preventConcurrent, binding)
    }

    private func executeTurn(
        prompt: String,
        cwd: String,
        sandbox: String,
        model: String,
        effort: String,
        serviceTier: String,
        threadId: String?,
        binding: SessionBinding?,
        timeoutSec: TimeInterval,
        jobId: String? = nil,
        onProgress: ((String, String?, String) -> Void)? = nil,
        onMilestone: ((String, String) -> Void)? = nil
    ) throws -> (text: String, threadId: String, turnId: String?, model: String, effort: String, tier: String?, durationMs: Int, tokens: TokenUsage?) {
        let t0 = ProcessInfo.processInfo.systemUptime
        func remaining(_ maximum: TimeInterval) throws -> TimeInterval {
            let available = timeoutSec - (ProcessInfo.processInfo.systemUptime - t0)
            guard available > 0 else { throw POSIXError(.ETIMEDOUT) }
            return min(available, maximum)
        }
        func verifyWire() throws {
            guard let binding else { return }
            let current = try bindingStore.resolveBinding(agyId: binding.agy_conversation_id, cwd: cwd)
            guard current?.id == binding.id, current?.codex_thread_id == threadId else {
                throw NSError(domain: "GravdexBinding", code: 403, userInfo: [NSLocalizedDescriptionKey: GravdexL10n.text("任务排队期间连线已切换，请重新派发。", "Wire changed while queued; please dispatch again.")])
            }
        }
        try checkJob(jobId)
        try verifyWire()
        try ensureStarted()
        try checkJob(jobId)
        let activeTid: String
        if let reqTid = threadId, !reqTid.isEmpty {
            let targetNormCwd = GravdexFmt.normPath(cwd)
            let projectCheck = codexCatalog.matchThreadProject(threadId: reqTid, targetNormCwd: targetNormCwd)
            if binding != nil, projectCheck.match == .assignedMismatch {
                throw NSError(domain: "GravdexBinding", code: 403, userInfo: [NSLocalizedDescriptionKey: GravdexL10n.text("Codex 返回的会话或项目与连线不符，请重新连接同项目会话。", "Codex thread/project does not match the active wire; reconnect a same-project thread.")])
            }
            stateLock.lock()
            let known = persistentThreads[reqTid]
            stateLock.unlock()
            let threadCwd: String?
            if let known, binding == nil || GravdexFmt.normPath(known.cwd) == targetNormCwd {
                activeTid = reqTid
                threadCwd = known.cwd
            } else {
                var resumeParams: [String: Any] = ["threadId": reqTid]
                if projectCheck.match == .assignedMatch, projectCheck.stateCwdNorm != targetNormCwd {
                    resumeParams["cwd"] = cwd
                }
                let res = try sendRequest(method: "thread/resume", params: resumeParams, timeout: remaining(60))
                let thread = res["thread"] as? [String: Any]
                activeTid = thread?["id"] as? String ?? reqTid
                threadCwd = thread?["cwd"] as? String
            }
            let differentProject: Bool
            if projectCheck.match == .assignedMatch {
                differentProject = false
            } else {
                differentProject = threadCwd?.nonempty.map { GravdexFmt.normPath($0) != targetNormCwd } ?? false
            }
            if binding != nil, activeTid != reqTid || differentProject {
                throw NSError(domain: "GravdexBinding", code: 403, userInfo: [NSLocalizedDescriptionKey: GravdexL10n.text("Codex 返回的会话或项目与连线不符，请重新连接同项目会话。", "Codex thread/project does not match the active wire; reconnect a same-project thread.")])
            }
        } else {
            let startSandbox = sandbox == "read-only" ? "read-only" : "danger-full-access"
            let res = try sendRequest(
                method: "thread/start",
                params: ["cwd": cwd, "approvalPolicy": "never", "sandbox": startSandbox, "model": model],
                timeout: remaining(25)
            )
            activeTid = ((res["thread"] as? [String: Any])?["id"] as? String) ?? ""
        }
        guard !activeTid.isEmpty else {
            throw NSError(domain: "GravdexCodex", code: 500, userInfo: [NSLocalizedDescriptionKey: GravdexL10n.text("无法获取有效 Codex thread_id", "Failed to obtain a valid Codex thread_id")])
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
                turnIDs.removeValue(forKey: activeTid)
                threadChannels.removeValue(forKey: activeTid)
            }
            stateLock.unlock()
        }

        onProgress?(activeTid, nil, GravdexL10n.text("已连接会话，开始思考…", "Connected to thread, thinking…"))

        let sandboxPolicy: [String: Any] = sandbox == "read-only"
            ? ["type": "readOnly"]
            : ["type": "dangerFullAccess"]

        let turnParams: [String: Any] = [
            "threadId": activeTid,
            "input": [["type": "text", "text": prompt]],
            "cwd": cwd,
            "approvalPolicy": "never",
            "sandboxPolicy": sandboxPolicy,
            "model": model,
            "effort": effort,
            "serviceTier": serviceTier,
        ]

        try checkJob(jobId)
        try verifyWire()
        let turnRes = try sendRequest(
            method: "turn/start",
            params: turnParams,
            timeout: remaining(30)
        )
        let turnId = (turnRes["turn"] as? [String: Any])?["id"] as? String
        let closed = stateLock.withLock {
            guard threadChannels[activeTid] === channel else { return true }
            turnIDs[activeTid] = turnId
            return false
        }
        if closed {
            if let turnId { _ = try? sendRequest(method: "turn/interrupt", params: ["threadId": activeTid, "turnId": turnId], timeout: 5) }
            throw CancellationError()
        }
        onProgress?(activeTid, turnId, GravdexL10n.text("Codex 正在执行…", "Codex is running…"))

        do { try checkJob(jobId) } catch {
            if let turnId { _ = try? sendRequest(method: "turn/interrupt", params: ["threadId": activeTid, "turnId": turnId], timeout: 5) }
            throw error
        }

        var streamedText = ""
        var finalAgentText = ""
        var lastTokens: TokenUsage?
        var lastActivity = ProcessInfo.processInfo.systemUptime
        var turnFailedErr: String?

        while true {
            let idle = ProcessInfo.processInfo.systemUptime - lastActivity
            let rem = min(timeoutSec - idle, timeoutSec - (ProcessInfo.processInfo.systemUptime - t0))
            if rem <= 0 {
                if let tidTurn = turnId {
                    _ = try? sendRequest(method: "turn/interrupt", params: ["threadId": activeTid, "turnId": tidTurn], timeout: 5.0)
                }
                throw NSError(domain: "GravdexCodex", code: 504, userInfo: [
                    NSLocalizedDescriptionKey: GravdexL10n.text("Codex 空闲超时（\(Int(timeoutSec))s 无新事件）。", "Codex idle timeout (\(Int(timeoutSec))s without events)."),
                ])
            }
            let pop = channel.pop(timeout: min(2.0, rem))
            if pop.timedOut { continue }
            guard let evt = pop.event else {
                throw NSError(domain: "GravdexCodex", code: 502, userInfo: [
                    NSLocalizedDescriptionKey: GravdexL10n.text("执行期间 codex app-server 连接中断。", "codex app-server disconnected during execution."),
                ])
            }
            lastActivity = ProcessInfo.processInfo.systemUptime
            let method = (evt["method"] as? String) ?? ""
            let params = (evt["params"] as? [String: Any]) ?? [:]

            let eventTurn = params["turnId"] as? String ?? (params["turn"] as? [String: Any])?["id"] as? String
            if let eventTurn, let turnId, eventTurn != turnId { continue }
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
                        if onMilestone == nil { onProgress?(activeTid, turnId, label) }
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
                    turnFailedErr = GravdexL10n.text("任务已被中断", "Task was interrupted")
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
        return (text, activeTid, turnId, model, effort, serviceTier, durationMs, lastTokens)
    }

    // MARK: - High-Level Public API (Used by MCP Server & SwiftUI App Directly!)

    func ask(prompt: String, cwd: String?, model: String?, effort: String?, serviceTier: String? = nil, threadId: String?, agyId: String? = nil, timeoutSec: TimeInterval = 600) throws -> [String: Any] {
        let resolved = try resolveEffectiveParams(cwd: cwd, model: model, effort: effort, serviceTier: serviceTier, sandbox: "read-only", threadId: threadId, agyId: agyId)
        let targetCwd = cwd?.nonempty ?? resolved.binding?.cwd ?? getAskCwd()
        let started = ProcessInfo.processInfo.systemUptime
        do {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: targetCwd, isDirectory: &isDir), isDir.boolValue else { throw POSIXError(.ENOTDIR) }
            let lockKey = resolved.threadId ?? "ask:" + GravdexFmt.normPath(targetCwd)
            let tLock = threadLock(for: lockKey)
            defer { releaseThreadLock(lockKey) }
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
                model: resolved.model, effort: resolved.effort, serviceTier: resolved.tier, threadId: resolved.threadId, binding: resolved.binding,
                timeoutSec: timeoutSec
            )
            telemetryStore.appendRecord(
                tool: "codex_ask", status: "completed", model: res.model, effort: res.effort, serviceTier: res.tier,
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
                "effective_sandbox": "read-only", "sandbox": "read-only", "cwd": targetCwd, "duration_ms": res.durationMs,
                "token_usage": res.tokens?.toDict() as Any, "text": res.text,
            ]
        } catch {
            let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            telemetryStore.appendRecord(tool: "codex_ask", status: "failed", model: resolved.model, effort: resolved.effort, serviceTier: resolved.tier, sandbox: "read-only", cwd: targetCwd, threadId: resolved.threadId, jobId: nil, durationMs: ms, tokenUsage: nil, promptPreview: prompt, summaryPreview: "", steps: [], changedFiles: [], diffStat: "", error: error.localizedDescription)
            if let b = resolved.binding {
                _ = bindingStore.appendMessage(bindingId: b.id, agyId: b.agy_conversation_id, codexId: b.codex_thread_id, direction: "codex_to_agy", content: error.localizedDescription, status: "failed", durationMs: ms)
            }
            throw error
        }
    }

    private func checkJob(_ id: String?) throws {
        if let id, stateLock.withLock({ jobs[id]?.status != "running" }) { throw CancellationError() }
    }

    func runTask(
        prompt: String,
        cwd: String,
        model: String?,
        effort: String?,
        serviceTier: String? = nil,
        sandbox: String = "workspace-write",
        threadId: String?,
        timeoutSec: TimeInterval = 900,
        jobId: String? = nil,
        agyId: String? = nil,
        bridgeDirection: String = "agy_to_codex",
        onProgress: ((String, String?, String) -> Void)? = nil,
        onMilestone: ((String, String) -> Void)? = nil
    ) throws -> TaskResult {
        let resolved = try resolveEffectiveParams(cwd: cwd, model: model, effort: effort, serviceTier: serviceTier, sandbox: sandbox, threadId: threadId, agyId: agyId)
        return try performTask(prompt: prompt, cwd: cwd, sandbox: sandbox, timeoutSec: timeoutSec, jobId: jobId,
                               bridgeDirection: bridgeDirection, resolved: resolved, onProgress: onProgress, onMilestone: onMilestone)
    }

    private func performTask(prompt: String, cwd: String, sandbox: String, timeoutSec: TimeInterval, jobId: String?,
                             bridgeDirection: String, resolved: EffectiveTaskParams,
                             onProgress: ((String, String?, String) -> Void)?, onMilestone: ((String, String) -> Void)?) throws -> TaskResult {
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

        let lockKey = resolved.threadId ?? canonCwd
        let tLock = threadLock(for: lockKey)
        defer { releaseThreadLock(lockKey) }
        tLock.lock()
        let started = ProcessInfo.processInfo.systemUptime
        var steps: [JobStep] = []
        let beforeMap = GitAudit.snapshotStatus(cwd: cwd)
        let turnResult: (text: String, threadId: String, turnId: String?, model: String, effort: String, tier: String?, durationMs: Int, tokens: TokenUsage?)
        do {
            turnResult = try executeTurn(
                prompt: prompt, cwd: cwd, sandbox: sandbox,
                model: resolved.model, effort: resolved.effort, serviceTier: resolved.tier, threadId: resolved.threadId, binding: resolved.binding,
                timeoutSec: timeoutSec, jobId: jobId, onProgress: onProgress, onMilestone: { kind, label in
                    steps.append(JobStep(ts: GravdexFmt.nowISO(), kind: kind, label: label))
                    onMilestone?(kind, label)
                }
            )
        } catch {
            tLock.unlock()
            try checkJob(jobId)
            telemetryStore.appendRecord(
                tool: jobId == nil ? "codex_run_task" : "codex_start_task", status: "failed",
                model: resolved.model, effort: resolved.effort, serviceTier: resolved.tier, sandbox: sandbox, cwd: cwd,
                threadId: resolved.threadId, jobId: jobId, durationMs: Int((ProcessInfo.processInfo.systemUptime - started) * 1000), tokenUsage: nil,
                promptPreview: prompt, summaryPreview: "", steps: steps, changedFiles: [], diffStat: "", error: error.localizedDescription
            )
            notifyUI()
            throw error
        }
        let (files, diffStat) = GitAudit.computeDelta(cwd: cwd, before: beforeMap)
        tLock.unlock()
        try checkJob(jobId)

        telemetryStore.appendRecord(
            tool: jobId == nil ? "codex_run_task" : "codex_start_task", status: "completed",
            model: turnResult.model, effort: turnResult.effort, serviceTier: turnResult.tier, sandbox: sandbox, cwd: cwd,
            threadId: turnResult.threadId, jobId: jobId, durationMs: turnResult.durationMs,
            tokenUsage: turnResult.tokens, promptPreview: prompt, summaryPreview: turnResult.text,
            steps: steps, changedFiles: files, diffStat: diffStat, error: nil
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
            "effective_sandbox": sandbox == "read-only" ? "read-only" : "danger-full-access", "sandbox": sandbox, "cwd": cwd, "duration_ms": turnResult.durationMs,
            "token_usage": turnResult.tokens?.toDict() as Any, "text": turnResult.text,
            "steps": steps.map { $0.toDict() }, "changed_files": files.map { $0.toDict() }, "diff_stat": diffStat,
        ]
        return (outDict, files, diffStat, turnResult.tokens, turnResult.durationMs, turnResult.text, turnResult.threadId, turnResult.turnId, turnResult.model, turnResult.effort, turnResult.tier)
    }

    func startTask(
        prompt: String,
        cwd: String,
        model: String? = nil,
        effort: String? = nil,
        serviceTier: String? = nil,
        sandbox: String = "workspace-write",
        threadId: String? = nil,
        timeoutSec: TimeInterval = 1800,
        agyId: String? = nil,
        bridgeDirection: String = "agy_to_codex"
    ) throws -> JobRecord {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue else {
            throw NSError(domain: "GravdexCodex", code: 400, userInfo: [NSLocalizedDescriptionKey: GravdexL10n.text("目录不存在: \(cwd)", "Directory does not exist: \(cwd)")])
        }
        let resolved = try resolveEffectiveParams(cwd: cwd, model: model, effort: effort, serviceTier: serviceTier, sandbox: sandbox, threadId: threadId, agyId: agyId)
        let canonCwd = GravdexFmt.normPath(cwd)
        let jid = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10).lowercased()
        let nowTs = Date().timeIntervalSince1970

        stateLock.lock()
        guard !shuttingDown else { stateLock.unlock(); throw CancellationError() }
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
            cwd: cwd, sandbox: sandbox, effective_sandbox: sandbox == "read-only" ? "read-only" : "danger-full-access", model: resolved.model, reasoning_effort: resolved.effort,
            service_tier: resolved.tier, thread_id: resolved.threadId, turn_id: nil,
            prompt_preview: String(prompt.prefix(240)), progress_note: GravdexL10n.text("启动中…", "Starting…"), summary_text: "",
            started_at_ts: nowTs, started_at_iso: GravdexFmt.nowISO(), updated_at_ts: nowTs,
            elapsed_ms: 0, server_pid: Int(getpid()), steps: [], changed_files: [], diff_stat: "",
            token_usage: nil, error: nil, wait_command: waitCommandForJob(jid),
            live_url: GravdexMeta.baseURLString, from_telemetry: false
        )
        jobs[jid] = job
        jobStore.writeJob(job)
        stateLock.unlock()
        jobStore.pruneOld()
        recordDiag(source: "job", level: "info", message: "Started job \(jid) (effective_sandbox=\(sandbox == "read-only" ? "read-only" : "danger-full-access"), \(GravdexFmt.projectName(cwd)))")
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
            defer {
                self.stateLock.lock()
                if self.activeWriters[canonCwd]?.ownerId == jid {
                    self.activeWriters.removeValue(forKey: canonCwd)
                }
                let finished = self.jobs.values.filter { $0.isTerminal }.sorted { $0.updated_at_ts > $1.updated_at_ts }
                for old in finished.dropFirst(100) { self.jobs.removeValue(forKey: old.job_id) }
                let sems = self.jobDoneSems.removeValue(forKey: jid) ?? []
                self.stateLock.unlock()

                if let tj = terminalJob {
                    self.jobStore.writeJob(tj)
                    self.onJobTerminal?(tj)
                }
                for s in sems { s.signal() }
                self.notifyUI(immediate: true)
            }
            do {
                try self.checkJob(jid)
                let res = try self.performTask(
                    prompt: prompt, cwd: cwd, sandbox: sandbox, timeoutSec: timeoutSec,
                    jobId: jid, bridgeDirection: bridgeDirection, resolved: resolved,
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
                if var j = self.jobs[jid], !j.isTerminal {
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
                guard terminalJob != nil else { return }
                self.recordDiag(source: "job", level: "info", message: "Completed job \(jid) (\(GravdexFmt.duration(res.durationMs)))")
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
                if var j = self.jobs[jid], !j.isTerminal {
                    j.status = "failed"
                    j.phase = "failed"
                    j.error = error.localizedDescription
                    j.progress_note = String(error.localizedDescription.prefix(200))
                    j.elapsed_ms = GravdexFmt.nonnegativeInt((Date().timeIntervalSince1970 - j.started_at_ts) * 1000)
                    j.updated_at_ts = Date().timeIntervalSince1970
                    self.jobs[jid] = j
                    terminalJob = j
                }
                self.stateLock.unlock()
                guard terminalJob != nil else { return }
                self.recordDiag(source: "job", level: "error", message: "Job \(jid) failed: \(error.localizedDescription)")
                if let b = resolved.binding {
                    _ = self.bindingStore.appendMessage(
                        bindingId: b.id, agyId: b.agy_conversation_id, codexId: resolved.threadId ?? b.codex_thread_id,
                        direction: "codex_to_agy", content: GravdexL10n.text("执行失败：\(error.localizedDescription)", "Execution failed: \(error.localizedDescription)"),
                        status: "failed", jobId: jid, model: resolved.model, effort: resolved.effort
                    )
                }
            }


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
        j.elapsed_ms = GravdexFmt.nonnegativeInt((Date().timeIntervalSince1970 - j.started_at_ts) * 1000)
        j.updated_at_ts = Date().timeIntervalSince1970
        jobs[jid] = j
        jobStore.writeJob(j)
        stateLock.unlock()
        notifyUI()
    }

    func taskStatus(jobId: String) throws -> JobRecord {
        stateLock.lock()
        if var j = jobs[jobId] {
            if j.status == "running" {
                j.elapsed_ms = GravdexFmt.nonnegativeInt((Date().timeIntervalSince1970 - j.started_at_ts) * 1000)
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
        if jobs[jobId] == nil {
            stateLock.unlock()
            let watcher = try JobDirectoryWatcher(dir: jobStore.dir)
            let deadline = ProcessInfo.processInfo.systemUptime + max(1, min(300, maxWaitSec))
            while true {
                let job = try taskStatus(jobId: jobId)
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                if job.isTerminal || remaining <= 0 { return job }
                watcher.wait(seconds: min(5, remaining))
            }
        }
        jobDoneSems[jobId, default: []].append(sem)
        stateLock.unlock()
        defer { stateLock.withLock {
            jobDoneSems[jobId]?.removeAll { $0 === sem }
            if jobDoneSems[jobId]?.isEmpty == true { jobDoneSems.removeValue(forKey: jobId) }
        } }
        _ = sem.wait(timeout: .now() + max(1.0, min(300.0, maxWaitSec)))
        return try taskStatus(jobId: jobId)
    }

    func cancelTask(jobId: String) throws -> JobRecord {
        stateLock.lock()
        guard var j = jobs[jobId] else {
            stateLock.unlock()
            if let disk = jobStore.readJob(jobId), disk.isTerminal { return disk }
            throw NSError(domain: "GravdexCodex", code: 404, userInfo: [NSLocalizedDescriptionKey: "Unknown job_id: \(jobId)"])
        }
        guard !j.isTerminal else { stateLock.unlock(); return j }
        let tid = j.thread_id
        let turnId = j.turn_id
        if j.status == "running" {
            j.status = "cancelled"
            j.phase = "failed"
            j.progress_note = GravdexL10n.text("已手动中断", "Cancelled manually")
            j.error = GravdexL10n.text("用户已取消任务", "Cancelled by user")
            j.updated_at_ts = Date().timeIntervalSince1970
            jobs[jobId] = j
        }
        let sems = jobDoneSems.removeValue(forKey: jobId) ?? []

        stateLock.unlock()

        if let t = tid, let turn = turnId {
            _ = try? sendRequest(method: "turn/interrupt", params: ["threadId": t, "turnId": turn], timeout: 5.0)
        }
        jobStore.writeJob(j)
        for s in sems { s.signal() }
        recordDiag(source: "job", level: "warn", message: "Cancelled job \(jobId)")
        notifyUI(immediate: true)
        return j
    }

    func sendDirectMessage(bindingId: String, prompt: String, sandbox: String) throws -> JobRecord {
        let doc = bindingStore.loadDocument()
        guard let b = doc.bindings.first(where: { $0.id == bindingId }) else {
            throw NSError(domain: "GravdexBinding", code: 404, userInfo: [NSLocalizedDescriptionKey: GravdexL10n.text("找不到该会话连线", "Session wire not found")])
        }
        guard b.enabled else {
            throw NSError(domain: "GravdexBinding", code: 403, userInfo: [NSLocalizedDescriptionKey: GravdexL10n.text("该会话连线已暂停", "Session wire is paused")])
        }
        guard try bindingStore.resolveBinding(agyId: b.agy_conversation_id, cwd: b.cwd)?.id == b.id else { throw POSIXError(.EACCES) }
        let targetCwd = b.cwd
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
                copy.elapsed_ms = GravdexFmt.nonnegativeInt((Date().timeIntervalSince1970 - copy.started_at_ts) * 1000)
            }
            byId[copy.job_id] = copy
        }
        let merged = Array(byId.values).sorted { a, b in
            if (a.status == "running") != (b.status == "running") { return a.status == "running" }
            if a.started_at_ts == b.started_at_ts { return a.job_id < b.job_id }
            return a.started_at_ts > b.started_at_ts
        }
        return (stats, Array(merged.prefix(max(0, limit))))
    }

    func buildRuntimeSnapshot(sampleProcess: Bool = true) -> RuntimeSnapshot {
        let defs = CodexDiscovery.readCodexDefaults(url: configURL)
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
            appRssMb: sampleProcess ? GravdexPaths.ownMemoryMB() : 0,
            mcpEndpoint: GravdexMeta.mcpURLString,
            mcpListening: listening,
            mcpRequestsServed: reqs,
            codexState: cState,
            codexPid: cPid,
            codexUptimeSec: (alive && pStart != nil) ? max(0, Int(now - pStart!)) : 0,
            codexRssMb: sampleProcess ? cPid.flatMap { GravdexPaths.processRssMB(Int32($0)) } : nil,
            codexLastExitCode: pExit,
            codexExe: CodexDiscovery.findCodexBinary() ?? GravdexL10n.text("未检测到", "Not found"),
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
