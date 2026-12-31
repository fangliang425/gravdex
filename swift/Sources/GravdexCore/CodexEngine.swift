// Gravdex — Pure Swift Official `codex app-server --stdio` JSON-RPC Engine

import Darwin
import Foundation
import os

enum TurnTimeout {
    static let defaultSeconds = 1800
    static let maximumSeconds = 7200
    static let minimumSeconds = 10
}

// The directory descriptor keeps the lock alive across cancellation until the
// owning worker exits. No lock file, stale PID, or cross-project cleanup.
private final class WorkspaceWriter {
    let ownerId: String
    let startedAt = Date().timeIntervalSince1970
    private let fd: Int32

    init(cwd: String, ownerId: String) throws {
        let handle = open(cwd, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard handle >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        guard flock(handle, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(handle)
            if code == EWOULDBLOCK {
                throw NSError(domain: "GravdexLock", code: 409, userInfo: [NSLocalizedDescriptionKey:
                    GravdexL10n.text("该项目有写入任务正在执行，请等待完成。", "This project already has an active writer.")])
            }
            throw POSIXError(.init(rawValue: code) ?? .EIO)
        }
        self.ownerId = ownerId
        self.fd = handle
    }

    deinit { close(fd) }
}

private final class PendingRPC {
    let sem = DispatchSemaphore(value: 0)
    var response: [String: Any]?
}

final class ThreadEventChannel {
    private let rawLock: UnsafeMutablePointer<os_unfair_lock>
    private let sem = DispatchSemaphore(value: 0)
    private var queue: [[String: Any]?] = []
    private var head = 0

    init() {
        rawLock = .allocate(capacity: 1)
        rawLock.initialize(to: os_unfair_lock())
    }

    deinit {
        rawLock.deinitialize(count: 1)
        rawLock.deallocate()
    }

    func push(_ event: [String: Any]?) {
        os_unfair_lock_lock(rawLock)
        queue.append(event)
        os_unfair_lock_unlock(rawLock)
        sem.signal()
    }

    func pop(timeout: TimeInterval) -> (timedOut: Bool, event: [String: Any]?) {
        let res = sem.wait(timeout: timeout <= 0 ? .now() : .now() + timeout)
        if res == .timedOut {
            return (true, nil)
        }
        os_unfair_lock_lock(rawLock)
        guard head < queue.count else {
            os_unfair_lock_unlock(rawLock)
            return (false, nil)
        }
        let item = queue[head]
        queue[head] = nil
        head &+= 1
        if head == queue.count {
            if head >= 64 {
                queue.removeAll(keepingCapacity: queue.capacity <= 4096)
                head = 0
            }
        } else if head >= 1024 && head >= queue.count / 2 {
            queue.removeFirst(head)
            head = 0
        }
        os_unfair_lock_unlock(rawLock)
        return (false, item)
    }
}

final class CodexEngine: @unchecked Sendable {
    static let shared = CodexEngine()

    let jobStore: JobFileStore
    let telemetryStore: TelemetryStore
    let bindingStore: BindingStore
    let codexCatalog: CodexCatalog
    let agyQuotaService: AgyQuotaService
    private let configURL: URL
    private let quotaURL: URL
    private let binaryLookup: () -> String?

    var onStateChanged: (() -> Void)?
    var onJobTerminal: ((JobRecord) -> Void)?
    var onApprovalRequested: ((PendingApprovalRequest) -> Void)?

    private let lifecycleLock = NSLock()
    private let writeLock = NSLock()
    private let jobWriteLock = NSLock()
    private let stateLock = NSLock()

    private var shuttingDown = false
    private var proc: Process?
    private var procReady = false
    private var stdinHandle: FileHandle?
    private var nextId: Int = 1
    private var pending: [Int: PendingRPC] = [:]
    private var pendingApprovals: [PendingApprovalEntry] = []
    private var approvalActivityMono: [String: TimeInterval] = [:]
    private var abortingThreads = Set<String>()
    private var interactiveApprovalsEnabled: Bool = true
    private var turnIDs: [String: String] = [:]
    private var threadChannels: [String: ThreadEventChannel] = [:]
    private var activeWireIDs: [String: String] = [:]
    private var activeTurnOwners: [String: TurnOwner] = [:]
    private var wireLocks: [String: (lock: NSLock, users: Int)] = [:]
    private var rotatingWires = Set<String>()
    private let rotationQueue = DispatchQueue(label: "Gravdex.context-rotation", qos: .utility)
    private var threadLocks: [String: (lock: NSLock, users: Int)] = [:]
    private var persistentThreads: [String: PersistentThreadMeta] = [:]
    private var observedThreadNames: [String: String] = [:]
    var primeTimeoutSec: TimeInterval = 20.0
    var primeDrainSec: TimeInterval = 5.0
    private let ownershipQueue = DispatchQueue(label: "Gravdex.thread-ownership", qos: .utility, attributes: .concurrent)
    private var claimingThreads = Set<String>()
    private var recoveryScheduled = false
    private var activeWriters: [String: WorkspaceWriter] = [:]
    private var jobs: [String: JobRecord] = [:]
    // Bound calls publish a snapshot for a separate stdio/UI process. Reuse
    // the telemetry ID so the history never shows two jobs for one call.
    private var liveCalls: [String: JobRecord] = [:]
    private var jobVersions: [String: UInt64] = [:]
    private var jobDoneSems: [String: [DispatchSemaphore]] = [:]
    private var activeJobThreads: Int = 0
    private static let maxActiveJobThreads = 64
    private let quotaQueue = DispatchQueue(label: "Gravdex.quota", qos: .userInitiated)
    private var diagLogs: [DiagLogEntry] = []
    private var diagSeq: UInt64 = 0
    private var stderrTail: [String] = []

    private let appStartedAt: TimeInterval = Date().timeIntervalSince1970
    private var procStartedAt: TimeInterval?
    private var procLastExitCode: Int32?
    private var userAgent: String?
    private var accountType: String = "chatgpt"
    private var planType: String?
    private var quotaCache: (fetchedMono: TimeInterval, payload: QuotaPayload)?
    private var quotaRefreshing: DispatchGroup?
    private var codexQuotaLastAttemptMono: TimeInterval?
    private var codexQuotaLastSuccessMono: TimeInterval?
    private var codexQuotaConsecutiveFailures: Int = 0
    private var codexQuotaMissingBinary: Bool = false
    private var codexLastActivityMono: TimeInterval?
    private var codexQuotaFromPush: Bool = false
    private let diskModelLock = NSLock()
    private let diskModelURL: URL
    private var diskModelCache: (files: ProjectDirectorySnapshot, stamp: FileStamp, options: [CodexModelOption])?
    private var modelCache: (time: TimeInterval, options: [CodexModelOption])?
    private var threadsCatalogCache: (fetchedMono: TimeInterval, catalogRevision: UInt64, items: [CodexThreadInfo])?
    private var recentCreatedThreads: [String: CodexThreadInfo] = [:]
    private var threadsRefreshing: DispatchGroup?
    private var threadListSupportsStateDbOnly = true
    private var supportsExperimentalApi = true
    private var attemptedPrimeRepairs = Set<String>()
    private var mcpListening: Bool = false
    private var mcpRequestsCount: Int = 0

    init(jobStore: JobFileStore = JobFileStore(), telemetryStore: TelemetryStore = TelemetryStore(),
         bindingStore: BindingStore = BindingStore(), quotaURL: URL = GravdexPaths.quotaCacheFile,
         configURL: URL = GravdexPaths.codexConfigToml,
         codexCatalog: CodexCatalog? = nil,
         binaryLookup: @escaping () -> String? = CodexDiscovery.findCodexBinary,
         agyQuotaURL: URL? = nil,
         agyBinaryLookup: @escaping () -> String? = AgyDiscovery.findAgyBinary,
         interactiveApprovalsEnabled: Bool = true) {
        self.configURL = configURL
        self.interactiveApprovalsEnabled = interactiveApprovalsEnabled
        let codexHome = configURL.deletingLastPathComponent()
        self.codexCatalog = codexCatalog ?? CodexCatalog(codexHome: codexHome)
        diskModelURL = codexHome.appendingPathComponent("models_cache.json")
        self.binaryLookup = binaryLookup
        self.jobStore = jobStore
        self.telemetryStore = telemetryStore
        self.bindingStore = bindingStore
        jobStore.bindings = bindingStore
        telemetryStore.bindings = bindingStore
        self.quotaURL = quotaURL
        let resolvedAgyURL = agyQuotaURL ?? (quotaURL == GravdexPaths.quotaCacheFile
            ? GravdexPaths.agyQuotaCacheFile
            : quotaURL.deletingLastPathComponent().appendingPathComponent("agy-quota-cache.json"))
        self.agyQuotaService = AgyQuotaService(cacheURL: resolvedAgyURL, binaryLookup: agyBinaryLookup)
        self.agyQuotaService.onUpdated = { [weak self] in self?.notifyUI() }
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
        guard let trimmed = message.nonempty else { return }
        let clean = GravdexFmt.redactSensitive(trimmed)
        guard !clean.isEmpty else { return }
        let ts = GravdexFmt.nowISO()
        let clipped = clean.count > 400 ? String(clean.prefix(400)) : clean
        stateLock.lock()
        diagSeq &+= 1
        let entry = DiagLogEntry(
            id: "d-\(diagSeq)",
            ts: ts,
            source: source,
            level: level,
            message: clipped
        )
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

    private let notificationLock = UnfairLock()
    private var notifyGen: UInt64 = 0
    private var pendingNotification: DispatchWorkItem?

    private func notifyUI(immediate: Bool = false) {
        notificationLock.lock()
        if immediate {
            pendingNotification?.cancel()
            pendingNotification = nil
            notifyGen &+= 1
            notificationLock.unlock()
            DispatchQueue.main.async { [weak self] in self?.onStateChanged?() }
            return
        }
        // Coalesce burst notifications without starving delivery.
        if pendingNotification != nil {
            notificationLock.unlock()
            return
        }
        notifyGen &+= 1
        let gen = notifyGen
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.notificationLock.lock()
            if self.notifyGen == gen { self.pendingNotification = nil }
            self.notificationLock.unlock()
            self.onStateChanged?()
        }
        pendingNotification = item
        notificationLock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: item)
    }

    private func waitCommandForJob(_ jobId: String, wire: SessionBinding) -> String {
        let bin = Bundle.main.executablePath ?? CommandLine.arguments.first ?? "/Applications/Gravdex.app/Contents/MacOS/Gravdex"
        func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        return "\(quote(bin)) --wait \(jobId) --conversation-id \(quote(wire.agy_conversation_id)) --binding-id \(quote(wire.id))"
    }

    private func allowApiKey() -> Bool {
        guard let ptr = Darwin.getenv("CODEX_ALLOW_API_KEY") else { return false }
        let raw = String(cString: ptr).lowercased()
        return raw == "1" || raw == "true" || raw == "yes"
    }

    // Serialize job file persistence outside stateLock while preventing stale writes from overwriting newer state.
    @discardableResult
    private func persistJob(_ job: JobRecord, version: UInt64) -> Bool {
        jobWriteLock.lock()
        defer { jobWriteLock.unlock() }
        if let current = stateLock.withLock({ jobVersions[job.job_id] }), current > version { return true }
        for attempt in 0..<(job.isTerminal ? 3 : 1) {
            do {
                try jobStore.writeJob(job)
                return true
            } catch {
                if job.binding_id.map({ !bindingStore.activeIDs.contains($0) }) == true { return false }
                if job.isTerminal && attempt < 2 {
                    Thread.sleep(forTimeInterval: 0.05 * Double(attempt + 1))
                    continue
                }
                if job.isTerminal, job.binding_id != nil, (try? jobStore.saveCompletion(job)) != nil {
                    recordDiag(source: "job", level: "warn", message: "Saved \(job.job_id) completion in the wire directory.")
                    return true
                }
                recordDiag(source: "job", level: "error", message: "Cannot save job \(job.job_id): \(error.localizedDescription)")
            }
        }
        return false
    }

    // MARK: - Subprocess Lifecycle (official `codex app-server --stdio`)

    func ensureStarted() throws {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        if stateLock.withLock({ shuttingDown }) { throw CancellationError() }
        if stateLock.withLock({ proc?.isRunning == true && procReady }) {
            return
        }
        try startLocked()
    }

    private func startLocked() throws {
        terminateProcLocked()
        stateLock.lock()
        persistentThreads.removeAll()
        threadChannels.removeAll()
        turnIDs.removeAll()
        stderrTail.removeAll()
        threadListSupportsStateDbOnly = true
        procReady = false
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
        // The unsubscribe RPC should return a detached thread to Codex promptly.
        p.arguments = ["app-server", "--stdio", "-c", "thread_unload_delay_secs=0"]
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
        _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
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
        self.procReady = false
        self.stdinHandle = inPipe.fileHandleForWriting
        self.procStartedAt = Date().timeIntervalSince1970
        self.procLastExitCode = nil
        let aborted = shuttingDown
        stateLock.unlock()
        if aborted {
            terminateProcLocked()
            throw CancellationError()
        }

        recordDiag(source: "codex", level: "info", message: "Spawned official codex app-server (pid=\(p.processIdentifier))")

        // Background stderr reader (O(N) scan)
        let errFH = errPipe.fileHandleForReading
        let stderrReader = Thread { [weak self] in
            defer { try? errFH.close() }
            Self.readLines(from: errFH, limit: 16384) { data in
                self?.handleStderrLine(String(decoding: data, as: UTF8.self))
            }
        }
        stderrReader.name = "Gravdex.stderr"
        stderrReader.start()

        let outFH = outPipe.fileHandleForReading
        let reader = Thread { [weak self] in
            defer { try? outFH.close() }
            self?.readerLoop(proc: p, handle: outFH)
        }
        reader.name = "Gravdex.rpc"
        reader.start()

        do {
            var expEnabled = true
            let initRes: [String: Any]
            do {
                initRes = try sendRequest(
                    method: "initialize",
                    params: [
                        "clientInfo": ["name": "gravdex", "version": GravdexMeta.version],
                        "capabilities": ["experimentalApi": true],
                    ],
                    timeout: 20.0,
                    expected: p,
                    allowDuringInit: true
                )
            } catch let err as NSError where err.domain == "GravdexCodex" && err.code == 500 {
                expEnabled = false
                initRes = try sendRequest(
                    method: "initialize",
                    params: ["clientInfo": ["name": "gravdex", "version": GravdexMeta.version]],
                    timeout: 20.0,
                    expected: p,
                    allowDuringInit: true
                )
            }
            let ua = initRes["userAgent"] as? String
            try sendJSON(["method": "initialized"], expected: p, allowDuringInit: true)
            let acctRes = try sendRequest(
                method: "account/read",
                params: ["refreshToken": false],
                timeout: 15.0,
                expected: p,
                allowDuringInit: true
            )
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
            if shuttingDown {
                stateLock.unlock()
                throw CancellationError()
            }
            if self.proc === p {
                self.procReady = true
                self.supportsExperimentalApi = expEnabled
                self.userAgent = ua
                self.accountType = aType.isEmpty ? "chatgpt" : aType
                self.planType = acct["planType"] as? String
            }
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

    static func readLines(from handle: FileHandle, limit: Int, consume: (Data) -> Void) {
        var line = Data()
        var bytes = [UInt8](repeating: 0, count: 8192)
        let fd = handle.fileDescriptor
        while true {
            let n = Darwin.read(fd, &bytes, bytes.count)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { break }
            bytes.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                var start = 0
                while start < n {
                    let rem = n &- start
                    let ptr = Darwin.memchr(base.advanced(by: start), 10, rem)
                    let end = ptr.map { $0 - base } ?? n
                    let span = end &- start
                    if ptr != nil {
                        if line.isEmpty {
                            let take = min(span, limit)
                            if take > 0 {
                                let view = Data(bytesNoCopy: base.advanced(by: start), count: take, deallocator: .none)
                                consume(view)
                            }
                        } else {
                            let room = limit &- line.count
                            if room > 0 && span > 0 {
                                line.append(base.advanced(by: start).assumingMemoryBound(to: UInt8.self), count: min(span, room))
                            }
                            if !line.isEmpty { consume(line) }
                            line.removeAll(keepingCapacity: line.count <= 65536)
                        }
                        start = end &+ 1
                    } else {
                        let room = limit &- line.count
                        if room > 0 && span > 0 {
                            line.append(base.advanced(by: start).assumingMemoryBound(to: UInt8.self), count: min(span, room))
                        }
                        start = n
                    }
                }
            }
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
        var oldStdin: FileHandle?
        var waiters: [PendingRPC] = []
        var channels: [ThreadEventChannel] = []
        stateLock.lock()
        if self.proc === p {
            self.proc = nil
            self.procReady = false
            oldStdin = self.stdinHandle
            self.stdinHandle = nil
            self.procStartedAt = nil
            self.procLastExitCode = p.terminationStatus
            waiters = Array(pending.values)
            pending.removeAll()
            channels = Array(threadChannels.values)
            threadChannels.removeAll()
            activeWireIDs.removeAll()
            activeTurnOwners.removeAll()
            abortingThreads.removeAll()
            turnIDs.removeAll()
            persistentThreads.removeAll()
            observedThreadNames.removeAll()
            pendingApprovals.removeAll()
            approvalActivityMono.removeAll()
        }
        stateLock.unlock()
        if let fh = oldStdin { writeLock.withLock { try? fh.close() } }
        for w in waiters { w.sem.signal() }
        for ch in channels { ch.push(nil) }
        recordDiag(source: "codex", level: "info", message: "codex app-server exited (exit=\(p.terminationStatus))")
        scheduleOwnershipRecovery()
    }

    // MARK: - Interactive Approval Queue (Codex App-Server ServerRequest)

    func setInteractiveApprovalsEnabled(_ enabled: Bool) {
        stateLock.withLock { interactiveApprovalsEnabled = enabled }
    }

    func listPendingApprovals() -> [PendingApprovalRequest] {
        stateLock.withLock { pendingApprovals.map(\.request) }
    }

    func hasPendingApproval(threadId: String) -> Bool {
        stateLock.withLock { pendingApprovals.contains { $0.request.threadId == threadId } }
    }

    private func consumeApprovalActivity(threadId: String) -> TimeInterval? {
        stateLock.withLock { approvalActivityMono.removeValue(forKey: threadId) }
    }

    /// Restores the active turn owner's phase out of `"waiting"` once no pending approvals remain for `threadId`.
    /// Must be called with `stateLock` held. Returns an updated background job snapshot to persist outside the lock.
    private func restoreActiveTurnPhaseLocked(threadId: String) -> (JobRecord, UInt64)? {
        guard !pendingApprovals.contains(where: { $0.request.threadId == threadId }),
              let owner = activeTurnOwners[threadId] else { return nil }
        let now = Date().timeIntervalSince1970
        let resumedNote = GravdexL10n.text("Codex 继续执行…", "Codex resumed…")
        switch owner {
        case .background(let jid):
            guard var job = jobs[jid], job.status == "running", job.phase == OrbPhase.waiting.rawValue else { return nil }
            job.phase = job.steps.isEmpty
                ? OrbPhase.thinking.rawValue
                : OrbPhase.resolve(isRunning: true, status: job.status, steps: job.steps).rawValue
            job.progress_note = job.steps.last?.label ?? resumedNote
            job.elapsed_ms = GravdexFmt.nonnegativeInt((now - job.started_at_ts) * 1000)
            job.updated_at_ts = now
            jobs[jid] = job
            let ver = (jobVersions[jid] ?? 0) &+ 1
            jobVersions[jid] = ver
            return (job, ver)
        case .synchronous(let cid):
            guard var call = liveCalls[cid], call.status == "running", call.phase == OrbPhase.waiting.rawValue else { return nil }
            call.phase = call.steps.isEmpty
                ? OrbPhase.thinking.rawValue
                : OrbPhase.resolve(isRunning: true, status: call.status, steps: call.steps).rawValue
            call.progress_note = call.steps.last?.label ?? resumedNote
            call.elapsed_ms = GravdexFmt.nonnegativeInt((now - call.started_at_ts) * 1000)
            call.updated_at_ts = now
            liveCalls[cid] = call
            return nil
        }
    }

    @discardableResult
    func resolveApproval(id: String, decision: ApprovalDecision) -> Bool {
        var restoredJob: (JobRecord, UInt64)?
        var rejectedInvalid = false
        let entry: PendingApprovalEntry? = stateLock.withLock {
            guard let idx = pendingApprovals.firstIndex(where: { $0.id == id }) else { return nil }
            let candidate = pendingApprovals[idx]
            guard candidate.request.allows(decision) else {
                rejectedInvalid = true
                return nil
            }
            let removed = pendingApprovals.remove(at: idx)
            approvalActivityMono[removed.request.threadId] = ProcessInfo.processInfo.systemUptime
            restoredJob = restoreActiveTurnPhaseLocked(threadId: removed.request.threadId)
            guard proc === removed.process else { return nil }
            return removed
        }
        if let (job, ver) = restoredJob { persistJob(job, version: ver) }
        guard let entry else {
            if !rejectedInvalid { notifyUI(immediate: true) }
            return false
        }
        let result = entry.responseResult(for: decision)
        replyQueue.async {
            try? self.sendJSON(["id": entry.rpcId.jsonValue, "result": result], expected: entry.process, allowDuringInit: true)
        }
        recordDiag(
            source: "approval",
            level: decision == .decline || decision == .cancel ? "warn" : "info",
            message: "Resolved \(entry.method) with \(decision.rawValue) (\(entry.request.projectName))"
        )
        notifyUI(immediate: true)
        return true
    }

    private func dismissApprovals(threadId: String, turnId: String? = nil, decision: ApprovalDecision? = nil) {
        var restoredJob: (JobRecord, UInt64)?
        let removed: [PendingApprovalEntry] = stateLock.withLock {
            var matched: [PendingApprovalEntry] = []
            pendingApprovals.removeAll { entry in
                let sameThread = entry.request.threadId == threadId
                let sameTurn = turnId == nil || entry.request.turnId == nil || entry.request.turnId == turnId
                if sameThread && sameTurn {
                    if proc === entry.process { matched.append(entry) }
                    return true
                }
                return false
            }
            if !matched.isEmpty {
                approvalActivityMono[threadId] = ProcessInfo.processInfo.systemUptime
                restoredJob = restoreActiveTurnPhaseLocked(threadId: threadId)
            }
            return matched
        }
        if let (job, ver) = restoredJob { persistJob(job, version: ver) }
        guard !removed.isEmpty else { return }
        if let decision {
            for entry in removed {
                let effectiveDecision: ApprovalDecision = entry.request.allows(decision) ? decision : .decline
                let result = entry.responseResult(for: effectiveDecision)
                replyQueue.async {
                    try? self.sendJSON(["id": entry.rpcId.jsonValue, "result": result], expected: entry.process, allowDuringInit: true)
                }
            }
        }
        notifyUI(immediate: true)
    }

    private enum ApprovalQueueOutcome {
        case queued(((PendingApprovalRequest) -> Void)?)
        case autoReply(ApprovalDecision, String)
        case unsupported
    }

    private func handleServerRequest(_ obj: [String: Any], method: String, rpcId: RPCRequestID, process: Process) {
        let params = (obj["params"] as? [String: Any]) ?? [:]
        if ApprovalKind.from(method: method) != nil {
            let tid = (params["threadId"] as? String ?? params["conversationId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let ownedContext: (bindingId: String?, fallbackCwd: String)? = stateLock.withLock {
                guard proc === process, !shuttingDown, !tid.isEmpty, threadChannels[tid] != nil else { return nil }
                let bid = activeWireIDs[tid]
                let cwd = persistentThreads[tid]?.cwd ?? ""
                return (bid, cwd)
            }
            if let ctx = ownedContext,
               let entry = PendingApprovalEntry.parse(
                   rpcId: rpcId,
                   method: method,
                   params: params,
                   process: process,
                   bindingId: ctx.bindingId,
                   fallbackCwd: ctx.fallbackCwd
               ) {
                let wireStillActive = ctx.bindingId.map { bindingStore.activeIDs.contains($0) } ?? true
                let outcome: ApprovalQueueOutcome = stateLock.withLock {
                    guard proc === process, !shuttingDown, threadChannels[tid] != nil else {
                        return .unsupported
                    }
                    if abortingThreads.contains(tid) {
                        let dec: ApprovalDecision = entry.request.canCancelTurn ? .cancel : .decline
                        return .autoReply(dec, "Auto-\(dec.rawValue) \(method) during turn shutdown")
                    }
                    if activeTurnOwners[tid] == nil {
                        let dec: ApprovalDecision = entry.request.canCancelTurn ? .cancel : .decline
                        return .autoReply(dec, "Auto-\(dec.rawValue) \(method) during internal background turn")
                    }
                    if !wireStillActive {
                        return .autoReply(.decline, "Auto-declined \(method) because wire was disconnected")
                    }
                    if case .background(let jid) = activeTurnOwners[tid], jobs[jid]?.status != "running" {
                        let dec: ApprovalDecision = entry.request.canCancelTurn ? .cancel : .decline
                        return .autoReply(dec, "Auto-\(dec.rawValue) \(method) for non-running job \(jid)")
                    }
                    if !interactiveApprovalsEnabled {
                        let dec: ApprovalDecision = entry.request.canCancelTurn ? .cancel : .decline
                        return .autoReply(dec, "Declined interactive approval \(method) in headless CLI mode; open Gravdex.app for interactive approvals")
                    }
                    pendingApprovals.removeAll { $0.rpcId == rpcId && $0.process === process }
                    pendingApprovals.append(entry)
                    approvalActivityMono[tid] = ProcessInfo.processInfo.systemUptime
                    let note = GravdexL10n.text(
                        "等待批准：\(entry.request.summaryLine(lang: .zh))",
                        "Awaiting approval: \(entry.request.summaryLine(lang: .en))"
                    )
                    if let owner = activeTurnOwners[tid] {
                        switch owner {
                        case .background(let jid):
                            if var job = jobs[jid], job.status == "running" {
                                job.phase = OrbPhase.waiting.rawValue
                                job.progress_note = note
                                job.updated_at_ts = Date().timeIntervalSince1970
                                jobs[jid] = job
                            }
                        case .synchronous(let cid):
                            if var call = liveCalls[cid], call.status == "running" {
                                call.phase = OrbPhase.waiting.rawValue
                                call.progress_note = note
                                call.updated_at_ts = Date().timeIntervalSince1970
                                liveCalls[cid] = call
                            }
                        }
                    }
                    return .queued(onApprovalRequested)
                }
                switch outcome {
                case .queued(let callback):
                    recordDiag(source: "approval", level: "warn", message: "Awaiting user approval for \(method) (\(entry.request.projectName))")
                    notifyUI(immediate: true)
                    callback?(entry.request)
                    return
                case .autoReply(let decision, let diag):
                    let result = entry.responseResult(for: decision)
                    replyQueue.async {
                        try? self.sendJSON(["id": entry.rpcId.jsonValue, "result": result], expected: process, allowDuringInit: true)
                    }
                    recordDiag(source: "approval", level: "warn", message: diag)
                    return
                case .unsupported:
                    break
                }
            }
        }
        // Reject unsupported or unowned server-initiated requests cleanly so Codex never hangs.
        replyQueue.async { try? self.sendJSON([
            "id": rpcId.jsonValue,
            "error": ["code": -32601, "message": "Server requests are disabled."],
        ], expected: process, allowDuringInit: true) }
    }

    private func handleRPCLine(_ obj: [String: Any], process: Process) {
        if let method = obj["method"] as? String, let rpcId = RPCRequestID(obj["id"]) {
            handleServerRequest(obj, method: method, rpcId: rpcId, process: process)
            return
        }
        if let reqId = obj["id"] as? Int, obj["method"] == nil {
            stateLock.lock()
            let waiter = proc === process ? pending.removeValue(forKey: reqId) : nil
            waiter?.response = obj
            stateLock.unlock()
            if let w = waiter {
                w.sem.signal()
            }
            return
        }
        if let method = obj["method"] as? String,
           method == "account/rateLimits/updated",
           let params = obj["params"] as? [String: Any] {
            handleRateLimitsNotification(params, process: process)
            return
        }
        if let method = obj["method"] as? String,
           method == "serverRequest/resolved",
           let params = obj["params"] as? [String: Any],
           let resolvedId = RPCRequestID(params["requestId"]) {
            var restoredJobs: [(JobRecord, UInt64)] = []
            let removed = stateLock.withLock { () -> Bool in
                guard proc === process else { return false }
                let before = pendingApprovals.count
                var touchedThreads = Set<String>()
                for entry in pendingApprovals where entry.rpcId == resolvedId && entry.process === process {
                    approvalActivityMono[entry.request.threadId] = ProcessInfo.processInfo.systemUptime
                    touchedThreads.insert(entry.request.threadId)
                }
                pendingApprovals.removeAll { $0.rpcId == resolvedId && $0.process === process }
                for tid in touchedThreads {
                    if let restored = restoreActiveTurnPhaseLocked(threadId: tid) {
                        restoredJobs.append(restored)
                    }
                }
                return pendingApprovals.count != before
            }
            for (job, ver) in restoredJobs { persistJob(job, version: ver) }
            if removed { notifyUI(immediate: true) }
            return
        }
        if let params = obj["params"] as? [String: Any],
           let tid = params["threadId"] as? String {
            stateLock.lock()
            let ch = proc === process ? threadChannels[tid] : nil
            let closed = proc === process && obj["method"] as? String == "thread/closed"
            if closed {
                persistentThreads.removeValue(forKey: tid)
                observedThreadNames.removeValue(forKey: tid)
                claimingThreads.remove(tid)
                threadChannels.removeValue(forKey: tid)
                activeWireIDs.removeValue(forKey: tid)
                activeTurnOwners.removeValue(forKey: tid)
                abortingThreads.remove(tid)
                turnIDs.removeValue(forKey: tid)
                pendingApprovals.removeAll { $0.request.threadId == tid && $0.process === process }
            }
            stateLock.unlock()
            if closed {
                ch?.push(nil)
                scheduleOwnershipRecovery()
                notifyUI()
            } else {
                ch?.push(obj)
            }
        }
    }

    private func terminateProcLocked() {
        stateLock.lock()
        let p = self.proc
        self.proc = nil
        self.procReady = false
        let fh = self.stdinHandle
        self.stdinHandle = nil
        self.procStartedAt = nil
        let waiters = Array(pending.values)
        pending.removeAll()
        let channels = Array(threadChannels.values)
        threadChannels.removeAll()
        activeWireIDs.removeAll()
        activeTurnOwners.removeAll()
        abortingThreads.removeAll()
        turnIDs.removeAll()
        persistentThreads.removeAll()
        observedThreadNames.removeAll()
        pendingApprovals.removeAll()
        approvalActivityMono.removeAll()
        stateLock.unlock()

        // Close stdin and wake blocked waiters immediately before waiting on process exit.
        // Try writeLock non-blockingly first so a sendJSON blocked on a full pipe buffer cannot
        // deadlock shutdown/reset; if busy, terminate/kill the child first so write(2) returns EPIPE.
        var stdinClosed = false
        if let fh, writeLock.try() {
            try? fh.close()
            writeLock.unlock()
            stdinClosed = true
        }
        for w in waiters { w.sem.signal() }
        for ch in channels { ch.push(nil) }

        if let proc = p, proc.isRunning {
            proc.terminate()
            let deadline = ProcessInfo.processInfo.systemUptime + 2.5
            while proc.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
                proc.waitUntilExit()
            }
        }
        if let fh, !stdinClosed {
            writeLock.withLock { try? fh.close() }
        }
        if p != nil { notifyUI() }
    }

    func shutdown() {
        // Mark any in-flight jobs as interrupted so --wait clients wake cleanly
        let now = Date().timeIntervalSince1970
        stateLock.lock()
        shuttingDown = true
        var interrupted: [(JobRecord, UInt64)] = []
        for (jid, var job) in jobs where job.status == "running" {
            job.status = "interrupted"
            job.phase = "failed"
            job.error = GravdexL10n.text("Gravdex 已退出，运行中的任务已中断。", "Gravdex exited; running task was interrupted.")
            job.progress_note = GravdexL10n.text("Gravdex 已关闭", "Gravdex stopped")
            job.elapsed_ms = GravdexFmt.nonnegativeInt((now - job.started_at_ts) * 1000)
            job.updated_at_ts = now
            jobs[jid] = job
            let ver = (jobVersions[jid] ?? 0) &+ 1
            jobVersions[jid] = ver
            interrupted.append((job, ver))
        }
        let allSems = jobDoneSems.values.flatMap { $0 }
        jobDoneSems.removeAll()
        // If startLocked() is blocked in its handshake while holding lifecycleLock, wake its
        // pending RPC waiters and terminate the spawning subprocess immediately so shutdown never stalls.
        let startupProc = !procReady ? proc : nil
        let startupWaiters = !procReady ? Array(pending.values) : []
        if !procReady { pending.removeAll() }
        stateLock.unlock()

        for (j, ver) in interrupted { persistJob(j, version: ver) }
        if !interrupted.isEmpty { notifyUI(immediate: true) }
        for s in allSems { s.signal() }
        for w in startupWaiters { w.sem.signal() }
        if let sp = startupProc, sp.isRunning { sp.terminate() }
        agyQuotaService.shutdown()

        lifecycleLock.lock()
        terminateProcLocked()
        lifecycleLock.unlock()
        // Drain any queued background context rotation after process teardown so shutdown
        // never races with disk writes or temp directory cleanup.
        rotationQueue.sync {}
    }

    private func sendJSON(_ obj: [String: Any], expected: Process? = nil, allowDuringInit: Bool = false) throws {
        var payload = try JSONSerialization.data(withJSONObject: obj)
        payload.append(0x0A)
        writeLock.lock()
        defer { writeLock.unlock() }
        stateLock.lock()
        let fh = self.stdinHandle
        let alive = !self.shuttingDown
            && self.proc?.isRunning == true
            && (allowDuringInit || self.procReady)
            && (expected == nil || proc === expected)
        stateLock.unlock()
        guard alive, let handle = fh else {
            throw NSError(domain: "GravdexCodex", code: 503, userInfo: [
                NSLocalizedDescriptionKey: GravdexL10n.text("Codex app-server 未运行。", "Codex app-server is not running."),
            ])
        }
        try handle.write(contentsOf: payload)
    }

    private func sendRequest(method: String, params: [String: Any], timeout: TimeInterval = 30.0,
                             expected: Process? = nil, allowDuringInit: Bool = false) throws -> [String: Any] {
        let waiter = PendingRPC()
        stateLock.lock()
        if shuttingDown {
            stateLock.unlock()
            throw CancellationError()
        }
        let rid = nextId
        nextId += 1
        pending[rid] = waiter
        stateLock.unlock()

        defer {
            stateLock.lock()
            if pending[rid] === waiter {
                pending.removeValue(forKey: rid)
            }
            stateLock.unlock()
        }

        try sendJSON(["id": rid, "method": method, "params": params], expected: expected, allowDuringInit: allowDuringInit)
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
        var seen = Set<String>()
        var models: [[String: Any]] = []
        options.reserveCapacity(rows.count)
        models.reserveCapacity(rows.count)
        for row in rows {
            guard let option = CodexModelOption.parse(row), seen.insert(option.id).inserted else { continue }
            options.append(option)
            var item = option.toDict()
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

    private func readDiskModelOptions() -> [CodexModelOption] {
        diskModelLock.lock()
        defer { diskModelLock.unlock() }
        if let hit = diskModelCache, hit.files.unchanged() { return hit.options }
        guard let stamp = FileStamp(diskModelURL) else {
            diskModelCache = nil
            return []
        }
        let files = ProjectDirectorySnapshot()
        if let hit = diskModelCache, hit.stamp == stamp {
            files.watchInput(diskModelURL.path, stamp: stamp)
            diskModelCache = (files, stamp, hit.options)
            return hit.options
        }
        guard let loaded = try? GravdexPaths.readFileWithStamp(path: diskModelURL.path),
              let object = try? JSONSerialization.jsonObject(with: loaded.data) as? [String: Any],
              let rows = object["models"] as? [[String: Any]] else {
            diskModelCache = nil
            return []
        }
        var seen = Set<String>()
        var options: [CodexModelOption] = []
        options.reserveCapacity(rows.count)
        for row in rows {
            if let opt = CodexModelOption.parse(row), seen.insert(opt.id).inserted {
                options.append(opt)
            }
        }
        files.watchInput(diskModelURL.path, stamp: loaded.stamp)
        diskModelCache = (files, loaded.stamp, options)
        return options
    }

    func listModelOptions(force: Bool = false, preferLive: Bool = false) -> [CodexModelOption] {
        stateLock.lock()
        let cached = modelCache
        let ready = proc?.isRunning == true && procReady
        stateLock.unlock()
        if !force, let cached, ProcessInfo.processInfo.systemUptime - cached.time < 60 { return cached.options }
        if !force && (!ready || (!preferLive && cached == nil)) {
            let options = readDiskModelOptions()
            if !options.isEmpty || !ready { return options }
        }
        if (try? listModels()) != nil { return stateLock.withLock { modelCache?.options ?? [] } }
        return cached?.options ?? readDiskModelOptions()
    }

    private func loadQuotaDiskCache() {
        guard let data = try? Data(contentsOf: quotaURL),
              let q = try? JSONDecoder().decode(QuotaPayload.self, from: data),
              q.available else { return }
        let age = max(0.0, Date().timeIntervalSince1970 - (q.fetched_at ?? 0))
        let mono = QuotaClock.now() - age
        quotaCache = (mono, q)
        codexQuotaLastSuccessMono = mono
        codexQuotaLastAttemptMono = mono
    }

    func getCachedQuota() -> QuotaPayload? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return quotaCache?.payload
    }

    func getCachedAgyQuota() -> AgyQuotaPayload? {
        agyQuotaService.getCachedQuota()
    }

    func isQuotaSyncing() -> Bool {
        stateLock.withLock { quotaRefreshing != nil } || agyQuotaService.isRefreshing()
    }

    func isCodexQuotaLivePush() -> Bool {
        stateLock.withLock { codexQuotaFromPush }
    }

    static func parseQuotaWindow(_ raw: Any?) -> QuotaWindow? {
        guard let d = raw as? [String: Any] else { return nil }
        let used: Int
        if let i = d["usedPercent"] as? Int {
            used = max(0, min(100, i))
        } else if let dbl = d["usedPercent"] as? Double, dbl.isFinite {
            used = Int(round(max(0.0, min(100.0, dbl))))
        } else {
            return nil
        }
        let mins: Int
        if let i = d["windowDurationMins"] as? Int {
            mins = max(0, i)
        } else if let dbl = d["windowDurationMins"] as? Double, dbl.isFinite {
            mins = Int(max(0.0, min(Double(Int.max / 2), dbl)))
        } else {
            mins = 0
        }
        let resets: Double?
        if let dbl = d["resetsAt"] as? Double, dbl.isFinite, dbl > 86400 {
            resets = dbl
        } else if let i = d["resetsAt"] as? Int, i > 86400 {
            resets = Double(i)
        } else {
            resets = nil
        }
        return QuotaWindow(
            used_percent: used,
            remaining_percent: max(0, min(100, 100 - used)),
            window_minutes: mins,
            resets_at: resets
        )
    }

    /// Merges a sparse `account/rateLimits/updated` server notification into the latest cached snapshot.
    private func handleRateLimitsNotification(_ params: [String: Any], process: Process) {
        guard let rl = params["rateLimits"] as? [String: Any] else { return }
        let limitId = (rl["limitId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Reject specialized non-primary alias buckets unconditionally so they never poison primary quota.
        guard limitId == nil || limitId == "" || limitId == "codex" else { return }
        let pWin = Self.parseQuotaWindow(rl["primary"])
        let sWin = Self.parseQuotaWindow(rl["secondary"])
        let pushedPlan = (rl["planType"] as? String)?.nonempty
        guard pWin != nil || sWin != nil || pushedPlan != nil else { return }

        let nowEpoch = Date().timeIntervalSince1970
        let nowMono = QuotaClock.now()
        let merged: QuotaPayload? = stateLock.withLock {
            guard proc === process else { return nil }
            let previous = quotaCache?.payload
            let primary = pWin ?? previous?.primary
            let secondary = sWin ?? previous?.secondary
            guard primary != nil || secondary != nil else { return nil }
            let nextPlan = pushedPlan ?? previous?.plan_type ?? planType
            if let pushedPlan { planType = pushedPlan }
            let updated = QuotaPayload(
                available: true,
                mode: "chatgpt_official",
                plan_type: nextPlan,
                primary: primary,
                secondary: secondary,
                reset_credits_available: previous?.reset_credits_available ?? 0,
                fetched_at: nowEpoch,
                reason: nil
            )
            quotaCache = (nowMono, updated)
            codexQuotaLastSuccessMono = nowMono
            codexQuotaLastAttemptMono = nowMono
            codexQuotaConsecutiveFailures = 0
            codexQuotaMissingBinary = false
            codexQuotaFromPush = true
            return updated
        }
        guard let merged else { return }
        let targetURL = quotaURL
        quotaQueue.async {
            try? GravdexPaths.atomicWriteJSON(merged, to: targetURL)
        }
        notifyUI()
    }

    /// Non-blocking adaptive auto-refresh check for Codex official quota.
    @discardableResult
    func refreshCodexQuotaIfNeeded(isVisible: Bool, lowPowerMode: Bool) -> Bool {
        let nowMono = QuotaClock.now()
        let nowEpoch = Date().timeIntervalSince1970
        let group: DispatchGroup? = stateLock.withLock {
            guard !shuttingDown, quotaRefreshing == nil else { return nil }
            let cachedPayload = quotaCache?.payload
            var resets: [Double] = []
            if let r = cachedPayload?.primary?.resets_at { resets.append(r) }
            if let r = cachedPayload?.secondary?.resets_at { resets.append(r) }
            let hadActivity: Bool
            if let act = codexLastActivityMono {
                hadActivity = act > (codexQuotaLastSuccessMono ?? -Double.infinity) + 2.0
            } else {
                hadActivity = false
            }
            let ctx = QuotaRefreshPolicy.Context(
                nowMono: nowMono,
                nowEpoch: nowEpoch,
                isVisible: isVisible,
                lowPowerMode: lowPowerMode,
                lastAttemptMono: codexQuotaLastAttemptMono,
                lastSuccessMono: codexQuotaLastSuccessMono,
                lastFetchedEpoch: cachedPayload?.fetched_at,
                consecutiveFailures: codexQuotaConsecutiveFailures,
                missingBinary: codexQuotaMissingBinary,
                resetTimestamps: resets,
                hadRecentActivity: hadActivity,
                codexRunning: proc?.isRunning == true && procReady
            )
            guard QuotaRefreshPolicy.shouldRefreshCodex(ctx) else { return nil }
            let next = DispatchGroup()
            next.enter()
            quotaRefreshing = next
            return next
        }
        guard let group else { return false }
        quotaQueue.async { [weak self] in
            guard let self else {
                group.leave()
                return
            }
            defer {
                self.stateLock.withLock {
                    if self.quotaRefreshing === group { self.quotaRefreshing = nil }
                }
                group.leave()
            }
            _ = self.fetchQuotaLive(preserveValidOnFailure: true)
        }
        return true
    }

    @discardableResult
    func refreshQuota(force: Bool = false) -> QuotaPayload {
        let now = QuotaClock.now()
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
            return stateLock.withLock {
                quotaCache?.payload ?? QuotaPayload(
                    available: false, mode: "unavailable", plan_type: planType,
                    primary: nil, secondary: nil, reset_credits_available: 0,
                    fetched_at: nil, reason: "Quota unavailable"
                )
            }
        }
        let group = DispatchGroup()
        group.enter()
        quotaRefreshing = group
        stateLock.unlock()

        @Sendable func runRefresh(_ engine: CodexEngine) -> QuotaPayload {
            defer {
                engine.stateLock.withLock { engine.quotaRefreshing = nil }
                group.leave()
            }
            return engine.fetchQuotaLive(preserveValidOnFailure: !force)
        }
        if !force, let cached {
            quotaQueue.async { [weak self] in
                guard let self else {
                    group.leave()
                    return
                }
                _ = runRefresh(self)
            }
            return cached.payload
        }
        return runRefresh(self)
    }

    private func fetchQuotaLive(preserveValidOnFailure: Bool = false) -> QuotaPayload {
        var payload: QuotaPayload
        var missingBinary = false
        do {
            try ensureStarted()
            let raw = try sendRequest(method: "account/rateLimits/read", params: [:], timeout: 15.0)
            let rl = (raw["rateLimits"] as? [String: Any]) ?? [:]
            let credits = (raw["rateLimitResetCredits"] as? [String: Any]) ?? [:]
            let pWin = Self.parseQuotaWindow(rl["primary"])
            let sWin = Self.parseQuotaWindow(rl["secondary"])
            payload = QuotaPayload(
                available: (pWin != nil || sWin != nil),
                mode: "chatgpt_official",
                plan_type: (rl["planType"] as? String)?.nonempty ?? stateLock.withLock { planType },
                primary: pWin,
                secondary: sWin,
                reset_credits_available: (credits["availableCount"] as? Int) ?? 0,
                fetched_at: Date().timeIntervalSince1970,
                reason: nil
            )
        } catch {
            if (error as NSError).domain == "GravdexCodex" && (error as NSError).code == 404 {
                missingBinary = true
            }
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
        // Record completion monotonic time so failure backoff and success TTL cover the full interval.
        let doneMono = QuotaClock.now()
        let finalPayload: QuotaPayload
        stateLock.lock()
        codexQuotaLastAttemptMono = doneMono
        codexQuotaMissingBinary = missingBinary
        if payload.available {
            codexQuotaLastSuccessMono = doneMono
            codexQuotaConsecutiveFailures = 0
            codexQuotaFromPush = false
            quotaCache = (doneMono, payload)
            finalPayload = payload
        } else {
            codexQuotaConsecutiveFailures += 1
            if preserveValidOnFailure, let existing = quotaCache, existing.payload.available {
                finalPayload = existing.payload
            } else {
                quotaCache = (doneMono, payload)
                finalPayload = payload
            }
        }
        stateLock.unlock()
        if payload.available {
            try? GravdexPaths.atomicWriteJSON(payload, to: quotaURL)
        }
        notifyUI()
        return finalPayload
    }

    func listCodexThreads(limit: Int = 50, force: Bool = false) -> [CodexThreadInfo] {
        let nowMono = ProcessInfo.processInfo.systemUptime
        let catalogSnapshot = codexCatalog.snapshot()
        stateLock.lock()
        let cached = threadsCatalogCache
        if !force, let c = cached,
           c.catalogRevision == catalogSnapshot.revision,
           (nowMono - c.fetchedMono) < 12.0 {
            stateLock.unlock()
            return mergeSynthesizedThreads(rpcItems: c.items, limit: limit, catalogSnapshot: catalogSnapshot)
        }
        if let group = threadsRefreshing {
            stateLock.unlock()
            group.wait()
            let fresh = stateLock.withLock { threadsCatalogCache }
            return mergeSynthesizedThreads(rpcItems: fresh?.items ?? [], limit: limit, catalogSnapshot: codexCatalog.snapshot())
        }
        let group = DispatchGroup()
        group.enter()
        threadsRefreshing = group
        let useStateDb = threadListSupportsStateDbOnly
        stateLock.unlock()

        defer {
            stateLock.withLock { threadsRefreshing = nil }
            group.leave()
        }

        var items: [CodexThreadInfo] = []
        do {
            try ensureStarted()
            let raw: [String: Any]
            if useStateDb {
                do {
                    raw = try sendRequest(
                        method: "thread/list",
                        params: ["limit": 100, "useStateDbOnly": true, "sortKey": "updated_at"],
                        timeout: 12.0
                    )
                } catch let err as NSError where err.domain == "GravdexCodex" && err.code == 500 {
                    // Cache legacy CLI capability for this process lifetime to avoid duplicate RPCs.
                    stateLock.withLock { threadListSupportsStateDbOnly = false }
                    raw = try sendRequest(method: "thread/list", params: ["limit": 100], timeout: 12.0)
                }
            } else {
                raw = try sendRequest(method: "thread/list", params: ["limit": 100], timeout: 12.0)
            }
            let currentMemSet = stateLock.withLock { Set(persistentThreads.keys) }
            var projects: [String: String] = [:]
            for project in bindingStore.loadProjects().values where !project.path.isEmpty {
                projects[GravdexFmt.normPath(project.path)] = project.name
            }
            var deduped: [String: (order: Int, rpcUpdatedAt: Double, info: CodexThreadInfo)] = [:]
            for (index, row) in ((raw["data"] as? [[String: Any]]) ?? []).enumerated() {
                guard let tid = (row["id"] as? String)?.nonempty else { continue }
                if (row["ephemeral"] as? Bool) == true { continue }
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
                    let firstLine = preview.firstIndex(of: "\n").map { preview[..<$0] } ?? preview[...]
                    name = firstLine.isEmpty ? String(tid.prefix(8)) : String(firstLine.prefix(40))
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
                    active_in_memory: currentMemSet.contains(tid)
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
            return mergeSynthesizedThreads(rpcItems: cached?.items ?? [], limit: limit, catalogSnapshot: codexCatalog.snapshot())
        }
        let doneMono = ProcessInfo.processInfo.systemUptime
        let latestCatalog = codexCatalog.snapshot()
        stateLock.lock()
        threadsCatalogCache = (doneMono, latestCatalog.revision, items)
        stateLock.unlock()
        return mergeSynthesizedThreads(rpcItems: items, limit: limit, catalogSnapshot: latestCatalog)
    }

    /// Merges bound zero-turn / off-page threads and freshly created zero-turn threads omitted by
    /// Codex `thread/list` (which hides threads until their first user turn) without extra RPCs.
    private func mergeSynthesizedThreads(
        rpcItems: [CodexThreadInfo],
        limit: Int,
        catalogSnapshot: CodexCatalog.Snapshot
    ) -> [CodexThreadInfo] {
        let cap = max(0, limit)
        guard cap > 0 else { return [] }
        let currentBindings = bindingStore.loadDocument().bindings
        let boundIds = Set(currentBindings.map(\.codex_thread_id))
        let rpcIds = Set(rpcItems.map(\.id))

        let (memSet, persistentCopy, recentCopy) = stateLock.withLock { () -> (Set<String>, [String: PersistentThreadMeta], [CodexThreadInfo]) in
            if !recentCreatedThreads.isEmpty {
                recentCreatedThreads = recentCreatedThreads.filter { tid, _ in
                    !rpcIds.contains(tid) && catalogSnapshot.stateThreads[tid]?.archived != true
                }
            }
            return (Set(persistentThreads.keys), persistentThreads, Array(recentCreatedThreads.values))
        }

        var merged: [(order: Int, info: CodexThreadInfo)] = []
        merged.reserveCapacity(rpcItems.count + currentBindings.count + recentCopy.count)
        var seen = Set<String>()
        for (idx, item) in rpcItems.enumerated() {
            guard catalogSnapshot.stateThreads[item.id]?.archived != true else { continue }
            guard GravdexFmt.isProjectDirectory(item.cwd) else { continue }
            guard seen.insert(item.id).inserted else { continue }
            var updated = item
            updated.active_in_memory = memSet.contains(item.id)
            merged.append((idx, updated))
        }

        let needsBoundSynthesis = currentBindings.contains { !seen.contains($0.codex_thread_id) }
        var agyProjects: [String: String] = [:]
        var defaults: CodexDefaults?
        if needsBoundSynthesis {
            for project in bindingStore.loadProjects().values where !project.path.isEmpty {
                agyProjects[GravdexFmt.normPath(project.path)] = project.name
            }
        }

        var nextOrder = rpcItems.count
        for wire in currentBindings {
            let tid = wire.codex_thread_id
            guard !seen.contains(tid) else { continue }
            let stateThread = catalogSnapshot.stateThreads[tid]
            let isLiveOwned = persistentCopy[tid] != nil
            let isRotatedWire = wire.last_rotated_at != nil
            let isNonArchivedInStateDb = stateThread != nil && stateThread?.archived == false
            // Only synthesize threads corroborated by Codex state DB, live ownership, or Gravdex rotation.
            guard isLiveOwned || isRotatedWire || isNonArchivedInStateDb else { continue }
            if stateThread?.archived == true && !isLiveOwned { continue }

            let effectiveCwd = (stateThread?.cwd.nonempty).flatMap { GravdexFmt.isProjectDirectory($0) ? $0 : nil } ?? wire.cwd
            guard GravdexFmt.isProjectDirectory(effectiveCwd) else { continue }
            let normCwd = GravdexFmt.normPath(effectiveCwd)
            let projectName = codexCatalog.projectName(forCwd: effectiveCwd, fallbackAgyProjects: agyProjects, snapshot: catalogSnapshot)
            let updatedAt = max(
                stateThread?.updatedAt ?? 0,
                wire.last_rotated_at.flatMap(GravdexFmt.parseISO)?.timeIntervalSince1970 ?? 0,
                wire.updated_at.flatMap(GravdexFmt.parseISO)?.timeIntervalSince1970 ?? 0,
                wire.created_at.flatMap(GravdexFmt.parseISO)?.timeIntervalSince1970 ?? 0
            )
            let liveMeta = persistentCopy[tid]
            let defs: CodexDefaults
            if let existing = defaults {
                defs = existing
            } else {
                let loaded = CodexDiscovery.readCodexDefaults(url: configURL)
                defaults = loaded
                defs = loaded
            }
            let model = liveMeta?.model.nonempty ?? wire.model?.nonempty ?? defs.model
            let effort = liveMeta?.reasoningEffort.nonempty ?? wire.reasoning_effort?.nonempty ?? defs.reasoningEffort
            let title = wire.codex_title.nonempty ?? String(tid.prefix(8))
            let info = CodexThreadInfo(
                normCwd: normCwd,
                id: tid,
                name: title,
                preview: "",
                cwd: effectiveCwd,
                project_name: projectName,
                model: model,
                reasoning_effort: effort,
                branch: "",
                updated_at: updatedAt,
                active_in_memory: memSet.contains(tid)
            )
            merged.append((nextOrder, info))
            nextOrder += 1
            seen.insert(tid)
        }

        for recent in recentCopy {
            guard !seen.contains(recent.id) else { continue }
            guard catalogSnapshot.stateThreads[recent.id]?.archived != true else { continue }
            guard GravdexFmt.isProjectDirectory(recent.cwd) else { continue }
            var copy = recent
            copy.active_in_memory = memSet.contains(recent.id)
            merged.append((nextOrder, copy))
            nextOrder += 1
            seen.insert(recent.id)
        }

        merged.sort {
            $0.info.updated_at != $1.info.updated_at ? $0.info.updated_at > $1.info.updated_at : $0.order < $1.order
        }
        let sorted = merged.map(\.info)
        guard sorted.count > cap else { return sorted }
        var result = Array(sorted.prefix(cap))
        var included = Set(result.map(\.id))
        for item in sorted.dropFirst(cap) where boundIds.contains(item.id) && included.insert(item.id).inserted {
            result.append(item)
        }
        return result
    }

    /// Starts a Codex thread with optional canonical `projectId` assignment so Codex Desktop
    /// places the thread under the matching project folder, falling back gracefully on older CLIs.
    private func startCodexThread(
        cwd: String,
        model: String,
        projectId: String?,
        expected: Process? = nil,
        timeout: TimeInterval = 20.0
    ) throws -> [String: Any] {
        var params: [String: Any] = [
            "cwd": cwd,
            "approvalPolicy": "never",
            "sandbox": "workspace-write",
            "model": model,
        ]
        let allowExp = stateLock.withLock { supportsExperimentalApi }
        let assignedPid = allowExp ? projectId?.nonempty : nil
        if let assignedPid {
            params["projectId"] = assignedPid
        }
        do {
            return try sendRequest(method: "thread/start", params: params, timeout: timeout, expected: expected)
        } catch let err as NSError where assignedPid != nil && err.domain == "GravdexCodex" && err.code == 500 {
            params.removeValue(forKey: "projectId")
            return try sendRequest(method: "thread/start", params: params, timeout: timeout, expected: expected)
        }
    }

    private func repairMissingProjectAssignmentIfNeeded(
        threadId: String,
        cwd: String,
        rpcProjectId: String?,
        expected: Process?
    ) {
        guard rpcProjectId?.nonempty == nil else { return }
        guard stateLock.withLock({ supportsExperimentalApi && procReady && !shuttingDown && (expected == nil || proc === expected) }) else {
            return
        }
        let snap = codexCatalog.snapshot()
        guard snap.stateThreads[threadId]?.projectId == nil else { return }
        let prevIds = bindingStore.loadDocument().bindings.first(where: { $0.codex_thread_id == threadId })?.previousThreadIds ?? []
        guard let pid = codexCatalog.canonicalAppServerProjectId(
            threadId: threadId,
            previousThreadIds: prevIds,
            cwd: cwd,
            snapshot: snap
        ) else { return }
        _ = try? sendRequest(
            method: "thread/metadata/update",
            params: ["threadId": threadId, "projectId": pid],
            timeout: 5.0,
            expected: expected
        )
    }

    func createCodexThread(cwd: String, name: String, model: String? = nil, effort: String? = nil) throws -> CodexThreadInfo {
        let targetCwd = cwd.nonempty ?? FileManager.default.homeDirectoryForCurrentUser.path
        guard GravdexFmt.isProjectDirectory(targetCwd) else {
            throw NSError(domain: "GravdexCodex", code: 400, userInfo: [NSLocalizedDescriptionKey: GravdexL10n.text("目录不存在: \(targetCwd)", "Directory does not exist: \(targetCwd)")])
        }
        try ensureStarted()
        let defs = CodexDiscovery.readCodexDefaults(url: configURL)
        let effModel = model?.nonempty ?? defs.model
        let effEffort = effort?.nonempty ?? defs.reasoningEffort
        let projectId = codexCatalog.canonicalAppServerProjectId(cwd: targetCwd)
        let res = try startCodexThread(cwd: targetCwd, model: effModel, projectId: projectId, timeout: 20.0)
        let tid = ((res["thread"] as? [String: Any])?["id"] as? String) ?? ""
        guard !tid.isEmpty else {
            throw NSError(domain: "GravdexCodex", code: 500, userInfo: [NSLocalizedDescriptionKey: GravdexL10n.text("Codex thread/start 未返回 thread_id", "Codex thread/start did not return a thread_id")])
        }
        let cleanName = name.nonempty ?? GravdexFmt.projectName(targetCwd)
        _ = try? sendRequest(method: "thread/name/set", params: ["threadId": tid, "name": cleanName], timeout: 10.0)
        stateLock.lock()
        persistentThreads[tid] = PersistentThreadMeta(threadId: tid, model: effModel, reasoningEffort: effEffort, cwd: targetCwd, turnCount: 0)
        threadsCatalogCache = nil
        stateLock.unlock()
        // Creating a candidate does not commit a wire. Cancelling the rules
        // sheet must leave the new conversation available in the desktop app.
        try unsubscribe(tid)
        recordDiag(source: "codex", level: "info", message: "Created Codex thread \"\(cleanName)\" (\(tid.prefix(8)))")
        notifyUI()
        var agyProjects: [String: String] = [:]
        for project in bindingStore.loadProjects().values where !project.path.isEmpty {
            agyProjects[GravdexFmt.normPath(project.path)] = project.name
        }
        let info = CodexThreadInfo(
            normCwd: GravdexFmt.normPath(targetCwd),
            id: tid, name: cleanName, preview: "", cwd: targetCwd,
            project_name: codexCatalog.projectName(forCwd: targetCwd, fallbackAgyProjects: agyProjects),
            model: effModel, reasoning_effort: effEffort, branch: "",
            updated_at: Date().timeIntervalSince1970, active_in_memory: false
        )
        stateLock.withLock {
            if recentCreatedThreads.count >= 32,
               let oldest = recentCreatedThreads.min(by: { $0.value.updated_at < $1.value.updated_at })?.key {
                recentCreatedThreads.removeValue(forKey: oldest)
            }
            recentCreatedThreads[tid] = info
            threadsCatalogCache = nil
        }
        return info
    }

    // MARK: - Native Codex thread ownership

    // A capability for one specific, locally owned turn. Never infer ownership
    // from a shared server PID, project path, window title or desktop focus.
    struct TakeoverTurn: Equatable {
        fileprivate let thread: String
        fileprivate let turn: String
        fileprivate let wire: String
        fileprivate let channel: ObjectIdentifier
    }

    private func localTurnLocked(_ thread: String) -> TakeoverTurn? {
        guard let id = turnIDs[thread]?.nonempty, let wire = activeWireIDs[thread],
              let channel = threadChannels[thread], procReady else { return nil }
        return TakeoverTurn(thread: thread, turn: id, wire: wire, channel: ObjectIdentifier(channel))
    }

    private func takeoverTurn(_ tid: String, project: String) -> TakeoverTurn? {
        let (turn, cwd) = stateLock.withLock { (localTurnLocked(tid), persistentThreads[tid]?.cwd) }
        guard let cwd, GravdexFmt.normPath(cwd) == GravdexFmt.normPath(project) else { return nil }
        return turn
    }

    func interruptForTakeover(_ turn: TakeoverTurn, pair: WireProposal) throws {
        try bindingStore.checkAvailable(pair)
        let project = pair.agy.workspace_path
        guard turn.thread == pair.codex.id,
              codexCatalog.matchThreadProject(threadId: turn.thread, targetNormCwd: GravdexFmt.normPath(project)).match != .assignedMismatch,
              takeoverTurn(turn.thread, project: project) == turn,
              let process = stateLock.withLock({ localTurnLocked(turn.thread) == turn ? proc : nil }) else {
            // The original turn finished. The next attempt can only claim or wait.
            return
        }
        _ = try sendRequest(method: "turn/interrupt", params: ["threadId": turn.thread, "turnId": turn.turn],
                            timeout: 5, expected: process)
    }

    enum ThreadConflict: CustomNSError, Equatable {
        case external, local(TakeoverTurn?)
        static var errorDomain: String { "GravdexBinding" }
        var errorCode: Int { 409 }
        var errorUserInfo: [String: Any] {
            let message = self == .external
                ? GravdexL10n.text("这条会话正在其他应用中使用。请关闭该会话后重试。", "Close this thread in the other app and retry.")
                : GravdexL10n.text("Gravdex 正在使用这条会话，请稍后重试。", "Gravdex is using this thread. Retry shortly.")
            return [NSLocalizedDescriptionKey: message]
        }
    }

    func ownsThread(_ tid: String) -> Bool {
        stateLock.withLock { procReady && !shuttingDown && persistentThreads[tid] != nil }
    }

    private struct ClaimOutcome {
        let needsPrimeRepair: Bool
        let observedRPCName: String?
        let process: Process
    }

    // The caller holds the per-thread lock. Resuming subscribes our app-server
    // as the writer even during the idle gaps between Antigravity requests.
    @discardableResult
    private func claimThread(_ tid: String, cwd: String, timeout: TimeInterval = 20, schedulePrimeRepairFor wire: SessionBinding? = nil) throws -> ClaimOutcome {
        let norm = GravdexFmt.normPath(cwd)
        let check = codexCatalog.matchThreadProject(threadId: tid, targetNormCwd: norm)
        let mismatch = NSError(domain: "GravdexBinding", code: 403, userInfo: [NSLocalizedDescriptionKey:
            GravdexL10n.text("Codex 会话与所选项目不一致，请重新选择。", "Select a Codex thread in the same project.")])
        guard check.match != .assignedMismatch else { throw mismatch }
        try ensureStarted()
        enum ClaimEntry {
            case owned(meta: PersistentThreadMeta, observedName: String?, process: Process)
            case needsResume(process: Process)
            case unavailable
        }
        let entry: ClaimEntry = stateLock.withLock {
            guard procReady, !shuttingDown, let currentProc = proc else { return .unavailable }
            if let known = persistentThreads[tid] {
                return .owned(meta: known, observedName: observedThreadNames[tid], process: currentProc)
            }
            claimingThreads.insert(tid)
            return .needsResume(process: currentProc)
        }
        let process: Process
        switch entry {
        case .unavailable:
            throw CancellationError()
        case .owned(let known, let observedName, let currentProc):
            guard GravdexFmt.normPath(known.cwd) == norm else { throw mismatch }
            return ClaimOutcome(needsPrimeRepair: false, observedRPCName: observedName, process: currentProc)
        case .needsResume(let currentProc):
            process = currentProc
        }
        var params: [String: Any] = ["threadId": tid, "excludeTurns": true]
        if check.match == .assignedMatch && check.stateCwdNorm != norm { params["cwd"] = cwd }
        defer { _ = stateLock.withLock { claimingThreads.remove(tid) } }
        let result: [String: Any]
        do { result = try sendRequest(method: "thread/resume", params: params, timeout: timeout, expected: process) }
        catch {
            if error.localizedDescription.contains("already has an active writer") { throw ThreadConflict.external }
            if (error as NSError).code == 504 {
                _ = try? sendRequest(method: "thread/unsubscribe", params: ["threadId": tid], timeout: 5, expected: process)
            }
            throw error
        }
        let thread = result["thread"] as? [String: Any]
        let returnedCwd = (thread?["cwd"] as? String)?.nonempty
        let sameProject = returnedCwd.map { GravdexFmt.normPath($0) == norm } ?? (check.match == .assignedMatch)
        guard thread?["id"] as? String == tid, sameProject else {
            _ = try? sendRequest(method: "thread/unsubscribe", params: ["threadId": tid], timeout: 5, expected: process)
            throw mismatch
        }
        let rpcThreadName = (thread?["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        try stateLock.withLock {
            guard procReady, proc === process, claimingThreads.contains(tid), !shuttingDown else { throw CancellationError() }
            persistentThreads[tid] = PersistentThreadMeta(threadId: tid, model: result["model"] as? String ?? "",
                reasoningEffort: result["reasoningEffort"] as? String ?? "", cwd: cwd, turnCount: 0)
            observedThreadNames[tid] = rpcThreadName
        }
        repairMissingProjectAssignmentIfNeeded(
            threadId: tid,
            cwd: cwd,
            rpcProjectId: (thread?["projectId"] as? String) ?? (thread?["project_id"] as? String),
            expected: process
        )
        let needsPrimeRepair = wire != nil
            && wire?.enabled == true
            && wire?.last_rotated_at != nil
            && wire?.generationTurnCount == 0
            && (thread?["preview"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) == ""
        notifyUI()
        return ClaimOutcome(needsPrimeRepair: needsPrimeRepair, observedRPCName: rpcThreadName, process: process)
    }

    /// Restores legacy ` (#N)` rotation suffixes on previously rotated wires back to their original base title
    /// in both Codex and `bindings.json`, while leaving unrotated wires and manual Codex renames untouched.
    private func repairRotatedThreadTitleIfNeeded(
        wire: SessionBinding,
        threadId: String,
        observedRPCName: String?,
        expected process: Process
    ) -> Bool {
        guard let liveWire = bindingStore.loadDocument().bindings.first(where: {
            $0.id == wire.id && $0.codex_thread_id == threadId && $0.historyHash == nil
        }) else {
            return true
        }
        guard liveWire.threadGeneration > 1 || liveWire.last_rotated_at != nil else { return true }

        let wireTitle = liveWire.codex_title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanWire = CodexContextPolicy.stripGenerationSuffix(wireTitle)
        let wireHadSuffix = !cleanWire.isEmpty && cleanWire != wireTitle

        // Resolve the live Codex thread name if the thread was owned via a path without thread/resume.
        let resolvedRPCName: String
        if let known = observedRPCName {
            resolvedRPCName = known
        } else {
            guard wireHadSuffix else { return true }
            guard stateLock.withLock({ procReady && !shuttingDown && proc === process }) else { return false }
            do {
                let readRes = try sendRequest(
                    method: "thread/read",
                    params: ["threadId": threadId, "includeTurns": false],
                    timeout: 5.0,
                    expected: process
                )
                let threadObj = readRes["thread"] as? [String: Any]
                let fetched = (threadObj?["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                stateLock.withLock {
                    if proc === process { observedThreadNames[threadId] = fetched }
                }
                resolvedRPCName = fetched
            } catch {
                recordDiag(source: "bridge", level: "warn", message: "Deferred rotated title check for \(threadId.prefix(8)): \(error.localizedDescription)")
                return false
            }
        }

        let rpcName = resolvedRPCName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanRpc = CodexContextPolicy.stripGenerationSuffix(rpcName)
        let rpcHadSuffix = !rpcName.isEmpty && !cleanRpc.isEmpty && cleanRpc != rpcName
        guard wireHadSuffix || rpcHadSuffix else { return true }

        func persistWireTitle(_ title: String) -> Bool {
            guard liveWire.codex_title != title else { return true }
            do {
                _ = try bindingStore.updateCodexTitle(id: liveWire.id, expectedThreadId: threadId, title: title)
                return true
            } catch {
                recordDiag(source: "bridge", level: "warn", message: "Failed to persist restored title for \(threadId.prefix(8)): \(error.localizedDescription)")
                return false
            }
        }

        // Preserve any clean manual rename in Codex Desktop without sending thread/name/set.
        if !rpcName.isEmpty && !rpcHadSuffix {
            guard persistWireTitle(rpcName) else { return false }
            stateLock.withLock { threadsCatalogCache = nil }
            notifyUI(immediate: true)
            return true
        }

        // If Codex has a different base title that happens to end in ` (#N)` (manual rename like "Issue (#42)"),
        // never strip or overwrite Codex; only sync Gravdex if our stored title still carried a legacy suffix.
        if rpcHadSuffix && !cleanWire.isEmpty && cleanRpc != cleanWire {
            if wireHadSuffix {
                guard persistWireTitle(rpcName) else { return false }
                stateLock.withLock { threadsCatalogCache = nil }
                notifyUI(immediate: true)
            }
            return true
        }

        let targetTitle = !cleanWire.isEmpty ? cleanWire : cleanRpc
        guard !targetTitle.isEmpty else { return true }
        let needsRpcRename = rpcName != targetTitle
        if needsRpcRename {
            // Re-verify wire ownership right before sending RPC in case disconnectWire ran concurrently.
            guard bindingStore.loadDocument().bindings.contains(where: {
                $0.id == liveWire.id && $0.codex_thread_id == threadId && $0.historyHash == nil
            }) else {
                return true
            }
            guard stateLock.withLock({ procReady && !shuttingDown && proc === process }) else {
                return false
            }
            do {
                _ = try sendRequest(
                    method: "thread/name/set",
                    params: ["threadId": threadId, "name": targetTitle],
                    timeout: 10.0,
                    expected: process
                )
            } catch {
                recordDiag(source: "bridge", level: "warn", message: "Failed to restore rotated thread title for \(threadId.prefix(8)): \(error.localizedDescription)")
                return false
            }
            stateLock.withLock {
                if proc === process { observedThreadNames[threadId] = targetTitle }
            }
        }
        guard persistWireTitle(targetTitle) else { return false }
        stateLock.withLock { threadsCatalogCache = nil }
        recordDiag(source: "bridge", level: "info", message: "Restored rotated thread title to \"\(targetTitle)\" (\(threadId.prefix(8))).")
        notifyUI(immediate: true)
        return true
    }

    private func unsubscribe(_ tid: String, expected process: Process? = nil) throws {
        guard stateLock.withLock({ persistentThreads[tid] != nil && procReady && (process == nil || proc === process) }) else { return }
        var result: [String: Any] = [:]
        for attempt in 0..<3 {
            do {
                result = try sendRequest(method: "thread/unsubscribe", params: ["threadId": tid], timeout: 5, expected: process)
                break
            } catch {
                if !stateLock.withLock({ persistentThreads[tid] != nil && procReady && (process == nil || proc === process) }) { return }
                if attempt == 2 {
                    recordDiag(source: "bridge", level: "error", message: error.localizedDescription)
                    throw error
                }
            }
        }
        if result["status"] as? String == "unsubscribed" {
            // The acknowledgement can precede the actual writer release.
            for _ in 0..<50 {
                if stateLock.withLock({ persistentThreads[tid] == nil || (process != nil && proc !== process) }) { break }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        stateLock.withLock {
            if process == nil || proc === process {
                persistentThreads.removeValue(forKey: tid)
                observedThreadNames.removeValue(forKey: tid)
            }
        }
        notifyUI()
    }

    func connectWire(threadId: String, cwd: String, save: () throws -> SessionBinding) throws -> SessionBinding {
        let lock = threadLock(for: threadId)
        defer { releaseThreadLock(threadId) }
        guard lock.try() else { throw ThreadConflict.local(takeoverTurn(threadId, project: cwd)) }
        defer { lock.unlock() }
        try claimThread(threadId, cwd: cwd)
        // A close notification may have triggered recovery before the save
        // became visible. Make sure the persisted wire gets a fresh attempt.
        defer { if !ownsThread(threadId) { scheduleOwnershipRecovery() } }
        do { return try save() }
        catch {
            if !bindingStore.loadDocument().bindings.contains(where: { $0.codex_thread_id == threadId }) {
                try? unsubscribe(threadId)
            }
            throw error
        }
    }

    func disconnectWire(_ wire: SessionBinding) throws {
        let result = Result { try bindingStore.deleteBinding(id: wire.id) }
        stateLock.withLock { threadsCatalogCache = nil }
        let deletedThreadId: String?
        if case .success(let deleted) = result { deletedThreadId = deleted.codex_thread_id }
        else { deletedThreadId = nil }
        let threadIds: [String] = deletedThreadId.map { [$0] } ?? [wire.codex_thread_id]
        // Never interrupt an in-flight turn. Decline any awaiting approval so the turn can finish and release the thread,
        // but never disturb a thread currently owned by another active wire.
        let remainingBindings = bindingStore.loadDocument().bindings
        for tid in threadIds {
            if !remainingBindings.contains(where: { $0.codex_thread_id == tid }) {
                dismissApprovals(threadId: tid, decision: .decline)
            }
            let lock = threadLock(for: tid)
            if lock.try() {
                defer { lock.unlock(); releaseThreadLock(tid) }
                if !bindingStore.loadDocument().bindings.contains(where: { $0.codex_thread_id == tid }) {
                    try unsubscribe(tid)
                }
            } else {
                ownershipQueue.async { [weak self] in
                    guard let self else { return }
                    lock.lock()
                    defer { lock.unlock(); self.releaseThreadLock(tid) }
                    if !self.bindingStore.loadDocument().bindings.contains(where: { $0.codex_thread_id == tid }) {
                        try? self.unsubscribe(tid)
                    }
                }
            }
        }
        _ = try result.get()
    }

    func scheduleOwnershipRecovery(after delay: TimeInterval = 1) {
        let shouldStart = stateLock.withLock {
            guard mcpListening, !shuttingDown, !recoveryScheduled else { return false }
            recoveryScheduled = true
            return true
        }
        guard shouldStart else { return }
        ownershipQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            let ready = self.stateLock.withLock {
                self.recoveryScheduled = false
                return self.mcpListening && !self.shuttingDown
            }
            if ready { self.restoreWireOwnership() }
        }
    }

    func restoreWireOwnership() {
        var retry = false
        var repairsToSchedule: [(bindingId: String, threadId: String)] = []
        for wire in bindingStore.loadDocument().bindings where wire.historyHash == nil {
            let tid = wire.codex_thread_id
            let lock = threadLock(for: tid)
            defer { releaseThreadLock(tid) }
            guard lock.try() else { retry = true; continue }
            defer { lock.unlock() }
            guard let liveWire = bindingStore.loadDocument().bindings.first(where: {
                $0.id == wire.id && $0.codex_thread_id == tid && $0.historyHash == nil
            }) else { continue }
            do {
                let claim = try claimThread(tid, cwd: liveWire.cwd, schedulePrimeRepairFor: liveWire)
                if !repairRotatedThreadTitleIfNeeded(wire: liveWire, threadId: tid, observedRPCName: claim.observedRPCName, expected: claim.process) {
                    retry = true
                }
                if claim.needsPrimeRepair {
                    repairsToSchedule.append((liveWire.id, tid))
                }
            } catch {
                retry = true
                recordDiag(source: "bridge", level: "warn", message: error.localizedDescription)
            }
        }
        // Dispatch startup prime repairs strictly AFTER every threadLock above has been released.
        for item in repairsToSchedule {
            scheduleRotatedThreadPrimeRepair(bindingId: item.bindingId, expectedThreadId: item.threadId)
        }
        if retry { scheduleOwnershipRecovery(after: 10) }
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
            let lock = threadLock(for: tid)
            defer { releaseThreadLock(tid) }
            guard lock.try() else { throw ThreadConflict.local(nil) }
            defer { lock.unlock() }
            guard !bindingStore.loadDocument().bindings.contains(where: { $0.codex_thread_id == tid }) else {
                throw NSError(domain: "GravdexBinding", code: 409, userInfo: [NSLocalizedDescriptionKey:
                    GravdexL10n.text("请先断开连线，再释放会话。", "Disconnect the wire before releasing this thread.")])
            }
            let existed = stateLock.withLock { persistentThreads[tid] != nil }
            try unsubscribe(tid)
            return ["action": "close", "thread_id": tid, "closed": existed]
        case "reset":
            lifecycleLock.lock()
            guard stateLock.withLock({ threadLocks.isEmpty && wireLocks.isEmpty && rotatingWires.isEmpty && threadChannels.isEmpty && liveCalls.isEmpty && activeJobThreads == 0 }),
                  bindingStore.loadDocument().bindings.isEmpty else {
                lifecycleLock.unlock()
                throw NSError(domain: "GravdexBinding", code: 409, userInfo: [NSLocalizedDescriptionKey:
                    GravdexL10n.text("请等任务结束并断开连线后再重载。", "Finish active tasks and disconnect wires before reloading.")])
            }
            let count = stateLock.withLock { persistentThreads.count }
            terminateProcLocked()
            stateLock.lock()
            threadsCatalogCache = nil
            stateLock.unlock()
            lifecycleLock.unlock()
            scheduleOwnershipRecovery(after: 0)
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
            cmd = cmd.split(whereSeparator: \.isWhitespace).joined(separator: " ")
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
            return "\(completed ? "Searched" : "Searching"): \(GravdexFmt.redactSensitive(q).prefix(72))"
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

    private func wireLock(for key: String) -> NSLock {
        stateLock.lock()
        defer { stateLock.unlock() }
        let entry = wireLocks[key] ?? (NSLock(), 0)
        wireLocks[key] = (entry.lock, entry.users + 1)
        return entry.lock
    }

    private func releaseWireLock(_ key: String) {
        stateLock.withLock {
            guard let entry = wireLocks[key] else { return }
            if entry.users == 1 { wireLocks.removeValue(forKey: key) }
            else { wireLocks[key] = (entry.lock, entry.users - 1) }
        }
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

    // MARK: - Seamless Codex Context Rotation & Archiving

    func archiveCodexThread(_ threadId: String) throws {
        guard !threadId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        try ensureStarted()
        _ = try sendRequest(method: "thread/archive", params: ["threadId": threadId], timeout: 10.0)
        stateLock.withLock {
            recentCreatedThreads.removeValue(forKey: threadId)
            threadsCatalogCache = nil
        }
    }

    func unarchiveCodexThread(_ threadId: String) throws {
        guard !threadId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        try ensureStarted()
        _ = try sendRequest(method: "thread/unarchive", params: ["threadId": threadId], timeout: 10.0)
        stateLock.withLock { threadsCatalogCache = nil }
        notifyUI(immediate: true)
    }

    func isRotatingContext(bindingId: String) -> Bool {
        stateLock.withLock { rotatingWires.contains(bindingId) }
    }

    func rotatingWireIds() -> Set<String> {
        stateLock.withLock { rotatingWires }
    }

    private func fastestPrimeEffort(for model: String, fallback: String) -> String {
        let supported = listModelOptions(force: false)
            .first(where: { $0.id == model })?
            .supported_reasoning_efforts ?? []
        for preferred in ["none", "minimal", "low"] {
            if supported.contains(preferred) { return preferred }
        }
        return supported.isEmpty ? "low" : (supported.first ?? fallback)
    }

    private enum PrimeOutcome {
        case succeeded
        case failedIdle
        case failedUncertain
    }

    /// Runs a minimal, read-only priming turn so Codex materializes the thread's preview/turn
    /// metadata and makes it immediately visible under its project folder in Codex Desktop.
    private func primeRotatedThread(
        threadId: String,
        cwd: String,
        model: String,
        effort: String,
        prompt: String,
        expected process: Process,
        timeoutSec: TimeInterval = 20.0
    ) -> PrimeOutcome {
        let channel = ThreadEventChannel()
        let registered = stateLock.withLock { () -> Bool in
            guard proc === process, procReady, !shuttingDown else { return false }
            threadChannels[threadId] = channel
            return true
        }
        guard registered else { return .failedIdle }
        defer {
            dismissApprovals(threadId: threadId, decision: .cancel)
            stateLock.withLock {
                if threadChannels[threadId] === channel {
                    threadChannels.removeValue(forKey: threadId)
                }
            }
        }

        func drainUntilCompleted(expectedTurnId: String?, waitSec: TimeInterval) -> Bool {
            var targetTurn = expectedTurnId
            var interrupted = expectedTurnId != nil
            let drainDeadline = ProcessInfo.processInfo.systemUptime + waitSec
            while true {
                let rem = drainDeadline - ProcessInfo.processInfo.systemUptime
                if rem <= 0 { return false }
                let pop = channel.pop(timeout: min(0.5, rem))
                if pop.timedOut {
                    if stateLock.withLock({ proc !== process || !procReady || shuttingDown }) { return true }
                    continue
                }
                guard let evt = pop.event else { return true }
                let method = (evt["method"] as? String) ?? ""
                let params = (evt["params"] as? [String: Any]) ?? [:]
                let turnObj = (params["turn"] as? [String: Any]) ?? [:]
                let eventTurn = (params["turnId"] as? String) ?? (turnObj["id"] as? String)
                if method == "turn/started", targetTurn == nil, let eventTurn, !eventTurn.isEmpty {
                    targetTurn = eventTurn
                    if !interrupted {
                        interrupted = true
                        _ = try? sendRequest(method: "turn/interrupt", params: ["threadId": threadId, "turnId": eventTurn], timeout: 3.0, expected: process)
                    }
                    continue
                }
                if method == "turn/completed" {
                    if let targetTurn, let eventTurn, eventTurn != targetTurn { continue }
                    return true
                }
            }
        }

        let turnParams: [String: Any] = [
            "threadId": threadId,
            "input": [["type": "text", "text": prompt]],
            "cwd": cwd,
            "approvalPolicy": "never",
            "sandboxPolicy": ["type": "readOnly"],
            "model": model,
            "effort": effort,
            "serviceTier": "default",
        ]
        let turnRes: [String: Any]
        do {
            turnRes = try sendRequest(method: "turn/start", params: turnParams, timeout: min(15.0, timeoutSec), expected: process)
        } catch {
            if (error as NSError).code == 504 {
                // turn/start timed out in-flight; drain briefly so we never commit a still-running thread.
                return drainUntilCompleted(expectedTurnId: nil, waitSec: 3.0) ? .failedIdle : .failedUncertain
            }
            return .failedIdle
        }
        var activeTurnId = (turnRes["turn"] as? [String: Any])?["id"] as? String
        let deadline = ProcessInfo.processInfo.systemUptime + timeoutSec
        while true {
            let rem = deadline - ProcessInfo.processInfo.systemUptime
            if rem <= 0 {
                if let activeTurnId {
                    _ = try? sendRequest(method: "turn/interrupt", params: ["threadId": threadId, "turnId": activeTurnId], timeout: 3.0, expected: process)
                }
                return drainUntilCompleted(expectedTurnId: activeTurnId, waitSec: primeDrainSec) ? .failedIdle : .failedUncertain
            }
            let pop = channel.pop(timeout: min(1.0, rem))
            if pop.timedOut {
                if stateLock.withLock({ proc !== process || !procReady || shuttingDown }) { return .failedIdle }
                continue
            }
            guard let evt = pop.event else { return .failedIdle }
            let method = (evt["method"] as? String) ?? ""
            let params = (evt["params"] as? [String: Any]) ?? [:]
            let turnObj = (params["turn"] as? [String: Any]) ?? [:]
            let eventTurn = (params["turnId"] as? String) ?? (turnObj["id"] as? String)
            if method == "turn/started", activeTurnId == nil, let eventTurn, !eventTurn.isEmpty {
                activeTurnId = eventTurn
                continue
            }
            guard method == "turn/completed" else { continue }
            if let activeTurnId, let eventTurn, eventTurn != activeTurnId { continue }
            let status = (turnObj["status"] as? String) ?? "completed"
            return status == "completed" ? .succeeded : .failedIdle
        }
    }

    /// Holds the wire/thread locks until an uncertain startup priming turn on an existing live thread
    /// is confirmed quiescent (`idle`/`notLoaded`, thread closed, or app-server exited), preventing
    /// queued Antigravity turns from colliding with a lingering priming turn or its approval requests.
    private func awaitThreadQuiescentAfterUncertainPrime(threadId: String, expected process: Process, maxWaitSec: TimeInterval = 30.0) {
        let deadline = ProcessInfo.processInfo.systemUptime + maxWaitSec
        while ProcessInfo.processInfo.systemUptime < deadline {
            if stateLock.withLock({ proc !== process || !procReady || shuttingDown }) { return }
            dismissApprovals(threadId: threadId, decision: .cancel)
            do {
                let res = try sendRequest(
                    method: "thread/read",
                    params: ["threadId": threadId, "includeTurns": false],
                    timeout: 5.0,
                    expected: process
                )
                let info = res["thread"] as? [String: Any]
                let status = (info?["status"] as? [String: Any])?["type"] as? String
                if status == "idle" || status == "notLoaded" { return }
            } catch let err as NSError {
                if err.domain == "GravdexCodex" && (err.code == 500 || err.code == 502 || err.code == 503) { return }
            } catch {
                return
            }
            _ = try? sendRequest(method: "thread/unsubscribe", params: ["threadId": threadId], timeout: 3.0, expected: process)
            Thread.sleep(forTimeInterval: 0.2)
        }
    }

    /// Seamlessly rotates a wire to a fresh zero-context Codex thread without disrupting
    /// Antigravity's wire identity, hooks, inline cards, or historical transcript.
    @discardableResult
    func rotateWireContext(
        bindingId: String,
        carrySummary: Bool? = nil,
        archiveOld: Bool? = nil,
        reason: String = "manual",
        expectedThreadId: String? = nil,
        allowBusySkip: Bool = false,
        primeThread: Bool = true
    ) throws -> CodexContextRotationResult? {
        let busyError = NSError(domain: "GravdexBinding", code: 409, userInfo: [NSLocalizedDescriptionKey:
            GravdexL10n.text("当前连线正在执行任务，请等待完成后再重置上下文。", "This wire has an active task. Wait for it to finish before resetting context.")])

        let wLock = wireLock(for: bindingId)
        defer { releaseWireLock(bindingId) }
        guard wLock.try() else {
            if allowBusySkip { return nil }
            throw busyError
        }
        defer { wLock.unlock() }

        guard let rawWire = bindingStore.loadDocument().bindings.first(where: { $0.id == bindingId }) else {
            if allowBusySkip { return nil }
            throw NSError(domain: "GravdexBinding", code: 404, userInfo: [NSLocalizedDescriptionKey: GravdexL10n.text("连线不存在或已断开。", "Session wire not found or disconnected.")])
        }
        guard rawWire.enabled else {
            if allowBusySkip { return nil }
            throw NSError(domain: "GravdexBinding", code: 403, userInfo: [NSLocalizedDescriptionKey: GravdexL10n.text("该连线已暂停，无法重置上下文。", "Wire is paused; enable it before resetting context.")])
        }
        // Validate workspace/conversation enablement, uniqueness, and valid project directory.
        let wire: SessionBinding
        do {
            guard let resolved = try bindingStore.resolveBinding(agyId: rawWire.agy_conversation_id, cwd: rawWire.cwd),
                  resolved.id == bindingId else {
                if allowBusySkip { return nil }
                throw NSError(domain: "GravdexBinding", code: 403, userInfo: [NSLocalizedDescriptionKey: GravdexL10n.text("当前连线或工作区已停用，无法重置上下文。", "Wire or workspace is disabled; cannot reset context.")])
            }
            wire = resolved
        } catch {
            if allowBusySkip { return nil }
            throw error
        }

        let oldTid = wire.codex_thread_id
        if let expectedThreadId, oldTid != expectedThreadId {
            return nil
        }

        // Enforce workspace policy (.codex-mcp-policy.json) so rotation never breaks pinned-thread
        // or codex_disabled workspaces.
        let policyURL = quotaURL.deletingLastPathComponent().appendingPathComponent("codex-mcp-policy.json")
        let policy = try PolicyEngine.loadPolicy(cwd: wire.cwd, globalURL: policyURL)
        if policy?.codex_disabled == true {
            if allowBusySkip { return nil }
            throw NSError(domain: "GravdexPolicy", code: 403, userInfo: [
                NSLocalizedDescriptionKey: "Policy violation: Codex collaboration is disabled for this workspace (.codex-mcp-policy.json).",
            ])
        }
        if policy?.use_gravdex_bindings != true,
           policy?.enforce_pinned_thread == true,
           let pinned = policy?.pinned_thread_id?.trimmingCharacters(in: .whitespaces), !pinned.isEmpty {
            if allowBusySkip { return nil }
            throw NSError(domain: "GravdexPolicy", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "Policy violation: workspace pins thread_id '\(pinned)'; context rotation is disabled.",
            ])
        }

        let canStart: Bool = stateLock.withLock {
            guard !shuttingDown, !rotatingWires.contains(bindingId) else { return false }
            let hasBusyJob = jobs.values.contains { $0.binding_id == bindingId && $0.status == "running" }
            let hasLiveCall = liveCalls.values.contains { $0.binding_id == bindingId && $0.status == "running" }
            let hasApproval = pendingApprovals.contains { $0.request.threadId == oldTid || $0.request.bindingId == bindingId }
            guard !hasBusyJob && !hasLiveCall && !hasApproval else { return false }
            rotatingWires.insert(bindingId)
            return true
        }
        guard canStart else {
            if allowBusySkip { return nil }
            throw busyError
        }
        notifyUI(immediate: true)
        defer {
            stateLock.withLock { _ = rotatingWires.remove(bindingId) }
            notifyUI(immediate: true)
        }

        let oldLock = threadLock(for: oldTid)
        defer { releaseThreadLock(oldTid) }
        guard oldLock.try() else {
            if allowBusySkip { return nil }
            throw busyError
        }
        defer { oldLock.unlock() }

        let shouldCarrySummary = carrySummary ?? wire.carryHandoffSummary
        let handoff: String?
        if shouldCarrySummary {
            let messages = bindingStore.listMessages(bindingId: wire.id, limit: 16)
            let recentJobs = (try? scopedJobs(for: wire, limit: 8).1) ?? []
            handoff = CodexContextPolicy.buildHandoffSummary(wire: wire, messages: messages, jobs: recentJobs)
        } else {
            handoff = nil
        }

        try ensureStarted()
        guard let process = stateLock.withLock({ (!shuttingDown && procReady) ? proc : nil }) else {
            throw CancellationError()
        }
        let defs = CodexDiscovery.readCodexDefaults(url: configURL)
        let effModel = wire.model?.nonempty ?? policy?.default_model?.nonempty ?? defs.model
        let effEffort = wire.reasoning_effort?.nonempty ?? policy?.default_reasoning_effort?.nonempty ?? defs.reasoningEffort
        let projectId = codexCatalog.canonicalAppServerProjectId(
            threadId: oldTid,
            previousThreadIds: wire.previousThreadIds,
            cwd: wire.cwd
        )
        let startRes = try startCodexThread(
            cwd: wire.cwd,
            model: effModel,
            projectId: projectId,
            expected: process,
            timeout: 20.0
        )
        let newTid = ((startRes["thread"] as? [String: Any])?["id"] as? String) ?? ""
        guard !newTid.isEmpty, newTid != oldTid else {
            throw NSError(domain: "GravdexCodex", code: 500, userInfo: [NSLocalizedDescriptionKey:
                GravdexL10n.text("Codex thread/start 未返回有效的新线程 ID。", "Codex thread/start did not return a valid new thread ID.")])
        }
        // Hold newLock across both binding commit and persistentThreads publication so a concurrent
        // disconnectWire cannot observe persistentThreads[newTid] == nil and skip unsubscribing it.
        // Lock ordering remains acyclic: wLock -> oldLock -> newLock (newTid is a freshly minted ID).
        let newLock = threadLock(for: newTid)
        newLock.lock()
        defer {
            newLock.unlock()
            releaseThreadLock(newTid)
        }
        let nextGen = wire.threadGeneration + 1
        let nextTitle = CodexContextPolicy.nextThreadTitle(current: wire.codex_title, generation: nextGen)
        _ = try? sendRequest(method: "thread/name/set", params: ["threadId": newTid, "name": nextTitle], timeout: 10.0, expected: process)

        func rollbackNewThread() {
            _ = try? sendRequest(method: "thread/unsubscribe", params: ["threadId": newTid], timeout: 5.0, expected: process)
            _ = try? sendRequest(method: "thread/archive", params: ["threadId": newTid], timeout: 5.0, expected: process)
            stateLock.withLock {
                persistentThreads.removeValue(forKey: newTid)
                threadsCatalogCache = nil
            }
        }

        // Prime the new thread with a lightweight read-only handshake BEFORE committing and archiving
        // the old thread so Codex Desktop immediately shows the new thread under its project folder.
        var primed = false
        if primeThread {
            guard stateLock.withLock({ proc === process && procReady && !shuttingDown }) else {
                rollbackNewThread()
                throw CancellationError()
            }
            let primeEffort = fastestPrimeEffort(for: effModel, fallback: effEffort)
            let primePrompt = CodexContextPolicy.buildPrimePrompt(generation: nextGen, handoff: handoff)
            switch primeRotatedThread(
                threadId: newTid,
                cwd: wire.cwd,
                model: effModel,
                effort: primeEffort,
                prompt: primePrompt,
                expected: process,
                timeoutSec: primeTimeoutSec
            ) {
            case .succeeded:
                primed = true
            case .failedIdle:
                primed = false
                recordDiag(source: "bridge", level: "warn", message: "Priming turn did not complete for rotated thread \(newTid.prefix(8)); continuing with fallback handoff.")
            case .failedUncertain:
                rollbackNewThread()
                throw NSError(domain: "GravdexCodex", code: 504, userInfo: [NSLocalizedDescriptionKey:
                    GravdexL10n.text("新线程初始化超时，已保留原连线，请稍后重试。", "Timed out initializing the fresh thread; kept the existing wire intact. Please retry.")])
            }
        }

        // Verify the pinned server process is still alive and not shutting down before committing to disk.
        guard stateLock.withLock({ proc === process && procReady && !shuttingDown }) else {
            rollbackNewThread()
            throw CancellationError()
        }

        // If the priming turn already delivered the handoff summary into newTid, do not inject it twice.
        let pendingHandoffForNextTurn: String? = (primed && handoff != nil) ? nil : handoff

        // Commit binding rotation BEFORE publishing newTid in persistentThreads so no concurrent
        // manageThreads(action: "close") can observe newTid as an unbound thread and unsubscribe it.
        let updatedWire: SessionBinding
        do {
            updatedWire = try bindingStore.rotateCodexThread(
                id: wire.id,
                expectedOldThreadId: oldTid,
                newThreadId: newTid,
                newTitle: nextTitle,
                handoffSummary: pendingHandoffForNextTurn
            )
        } catch {
            rollbackNewThread()
            throw error
        }

        stateLock.withLock {
            if proc === process && procReady && !shuttingDown {
                persistentThreads[newTid] = PersistentThreadMeta(
                    threadId: newTid, model: effModel, reasoningEffort: effEffort, cwd: wire.cwd, turnCount: primed ? 1 : 0
                )
                observedThreadNames[newTid] = nextTitle
            }
            threadsCatalogCache = nil
        }

        // Release old thread from app-server memory and optionally archive it cleanly.
        try? unsubscribe(oldTid, expected: process)
        let shouldArchive = archiveOld ?? updatedWire.autoArchiveRotated
        var archivedOld = false
        if shouldArchive {
            do {
                try archiveCodexThread(oldTid)
                archivedOld = true
            } catch {
                recordDiag(source: "bridge", level: "warn", message: "Rotated \(wire.id) to \(newTid.prefix(8)), but failed to archive old thread \(oldTid.prefix(8)): \(error.localizedDescription)")
            }
        }
        stateLock.withLock { threadsCatalogCache = nil }
        recordDiag(
            source: "bridge",
            level: "info",
            message: "Rotated Codex context (\(reason)): \(oldTid.prefix(8)) -> \(newTid.prefix(8)) (gen #\(updatedWire.threadGeneration), project=\(projectId ?? "none"), primed=\(primed), archived=\(archivedOld), handoff=\(handoff != nil))"
        )
        notifyUI(immediate: true)

        var agyProjects: [String: String] = [:]
        for project in bindingStore.loadProjects().values where !project.path.isEmpty {
            agyProjects[GravdexFmt.normPath(project.path)] = project.name
        }
        let threadInfo = CodexThreadInfo(
            normCwd: GravdexFmt.normPath(wire.cwd),
            id: newTid,
            name: nextTitle,
            preview: "",
            cwd: wire.cwd,
            project_name: codexCatalog.projectName(forCwd: wire.cwd, fallbackAgyProjects: agyProjects),
            model: effModel,
            reasoning_effort: effEffort,
            branch: "",
            updated_at: Date().timeIntervalSince1970,
            active_in_memory: true
        )
        return CodexContextRotationResult(
            wire: updatedWire,
            previousThreadId: oldTid,
            newThread: threadInfo,
            archivedOldThread: archivedOld,
            carriedHandoff: handoff != nil,
            primedThread: primed,
            reason: reason
        )
    }

    /// One-shot background self-heal on startup for previously rotated 0-turn wires whose preview
    /// is still empty so they immediately reappear under their project folder in Codex Desktop.
    private func scheduleRotatedThreadPrimeRepair(bindingId: String, expectedThreadId: String) {
        let shouldRun = stateLock.withLock { () -> Bool in
            guard !shuttingDown, attemptedPrimeRepairs.insert(expectedThreadId).inserted else { return false }
            return true
        }
        guard shouldRun else { return }
        rotationQueue.async { [weak self] in
            guard let self else { return }
            guard !self.stateLock.withLock({ self.shuttingDown }) else { return }
            let wLock = self.wireLock(for: bindingId)
            defer { self.releaseWireLock(bindingId) }
            guard wLock.try() else {
                _ = self.stateLock.withLock { self.attemptedPrimeRepairs.remove(expectedThreadId) }
                return
            }
            defer { wLock.unlock() }

            guard let rawWire = self.bindingStore.loadDocument().bindings.first(where: { $0.id == bindingId }),
                  rawWire.enabled,
                  rawWire.codex_thread_id == expectedThreadId,
                  rawWire.last_rotated_at != nil,
                  rawWire.generationTurnCount == 0 else { return }
            guard let wire = try? self.bindingStore.resolveBinding(agyId: rawWire.agy_conversation_id, cwd: rawWire.cwd),
                  wire.id == bindingId,
                  wire.codex_thread_id == expectedThreadId else { return }
            let policyURL = self.quotaURL.deletingLastPathComponent().appendingPathComponent("codex-mcp-policy.json")
            let policy: WorkspacePolicy?
            do {
                policy = try PolicyEngine.loadPolicy(cwd: wire.cwd, globalURL: policyURL)
            } catch {
                // Fail closed on malformed or unreadable workspace policy files.
                return
            }
            if policy?.codex_disabled == true { return }

            let tLock = self.threadLock(for: expectedThreadId)
            defer { self.releaseThreadLock(expectedThreadId) }
            guard tLock.try() else {
                _ = self.stateLock.withLock { self.attemptedPrimeRepairs.remove(expectedThreadId) }
                return
            }
            defer { tLock.unlock() }

            guard let process = self.stateLock.withLock({ () -> Process? in
                guard !self.shuttingDown, self.procReady, self.persistentThreads[expectedThreadId] != nil else { return nil }
                let hasQueuedJob = self.jobs.values.contains { $0.binding_id == bindingId && $0.status == "running" }
                return hasQueuedJob ? nil : self.proc
            }) else {
                return
            }
            let defs = CodexDiscovery.readCodexDefaults(url: self.configURL)
            let effModel = wire.model?.nonempty ?? policy?.default_model?.nonempty ?? defs.model
            let effEffort = wire.reasoning_effort?.nonempty ?? policy?.default_reasoning_effort?.nonempty ?? defs.reasoningEffort
            let primeEffort = self.fastestPrimeEffort(for: effModel, fallback: effEffort)
            let pendingHandoff = wire.pending_handoff?.nonempty
            let primePrompt = CodexContextPolicy.buildPrimePrompt(generation: wire.threadGeneration, handoff: pendingHandoff)

            switch self.primeRotatedThread(
                threadId: expectedThreadId,
                cwd: wire.cwd,
                model: effModel,
                effort: primeEffort,
                prompt: primePrompt,
                expected: process,
                timeoutSec: self.primeTimeoutSec
            ) {
            case .succeeded:
                if pendingHandoff != nil {
                    _ = try? self.bindingStore.recordThreadMetrics(
                        id: wire.id,
                        threadId: expectedThreadId,
                        completedTurn: false,
                        compactionsDelta: 0,
                        lastContextTokens: nil,
                        contextWindowTokens: nil,
                        clearHandoff: true
                    )
                }
                self.stateLock.withLock {
                    if let cur = self.persistentThreads[expectedThreadId] {
                        self.persistentThreads[expectedThreadId] = PersistentThreadMeta(
                            threadId: cur.threadId,
                            model: cur.model.nonempty ?? effModel,
                            reasoningEffort: cur.reasoningEffort.nonempty ?? effEffort,
                            cwd: cur.cwd,
                            turnCount: max(1, cur.turnCount)
                        )
                    }
                    self.threadsCatalogCache = nil
                }
                self.recordDiag(source: "bridge", level: "info", message: "Repaired rotated zero-turn thread \(expectedThreadId.prefix(8)) for Codex Desktop visibility.")
                self.notifyUI(immediate: true)
            case .failedIdle:
                self.recordDiag(source: "bridge", level: "warn", message: "Startup prime repair skipped for \(expectedThreadId.prefix(8)).")
            case .failedUncertain:
                self.awaitThreadQuiescentAfterUncertainPrime(threadId: expectedThreadId, expected: process)
                try? self.unsubscribe(expectedThreadId, expected: process)
                self.stateLock.withLock {
                    if self.proc === process {
                        self.persistentThreads.removeValue(forKey: expectedThreadId)
                        self.observedThreadNames.removeValue(forKey: expectedThreadId)
                    }
                }
                self.scheduleOwnershipRecovery(after: 5)
            }
        }
    }

    private func scheduleAutoContextRotation(bindingId: String, expectedThreadId: String) {
        rotationQueue.async { [weak self] in
            guard let self else { return }
            guard !self.stateLock.withLock({ self.shuttingDown }) else { return }
            guard let current = self.bindingStore.loadDocument().bindings.first(where: { $0.id == bindingId }),
                  current.codex_thread_id == expectedThreadId,
                  current.shouldAutoRotate else { return }
            do {
                _ = try self.rotateWireContext(
                    bindingId: bindingId,
                    carrySummary: nil,
                    archiveOld: nil,
                    reason: "auto",
                    expectedThreadId: expectedThreadId,
                    allowBusySkip: true
                )
            } catch {
                self.recordDiag(source: "bridge", level: "warn", message: "Auto context rotation skipped for \(bindingId): \(error.localizedDescription)")
            }
        }
    }

    private typealias EffectiveTaskParams = (model: String, effort: String, tier: String, permissionMode: CodexPermissionMode, effectiveSandbox: String, policy: WorkspacePolicy?, threadId: String, preventConcurrent: Bool, binding: SessionBinding)
    typealias TaskResult = (dict: [String: Any], files: [ChangedFile], diffStat: String, tokens: TokenUsage?, durationMs: Int, text: String, threadId: String, turnId: String?, model: String, effort: String, tier: String?)

    private func resolveEffectiveParams(cwd: String?, model: String?, effort: String?, serviceTier: String?,
                                        sandbox: String, threadId: String?, agyId: String? = nil, question: Bool = false, expectedWire: String? = nil) throws
        -> EffectiveTaskParams {
        guard ["workspace-write", "read-only"].contains(sandbox) else { throw POSIXError(.EINVAL) }
        let defs = CodexDiscovery.readCodexDefaults(url: configURL)
        let policyURL = quotaURL.deletingLastPathComponent().appendingPathComponent("codex-mcp-policy.json")
        guard let binding = try bindingStore.resolveBinding(agyId: agyId, cwd: cwd),
              expectedWire == nil || binding.id == expectedWire,
              threadId == nil || binding.ownsThread(threadId!) else { throw POSIXError(.EACCES) }
        let policy = try PolicyEngine.loadPolicy(cwd: binding.cwd, globalURL: policyURL)
        if binding.rules.discussionOnly == true && !question {
            throw NSError(domain: "GravdexBinding", code: 403, userInfo: [NSLocalizedDescriptionKey: WireRules.discussionRestriction])
        }
        let result = try PolicyEngine.apply(policy: policy, model: binding.model?.nonempty ?? model?.nonempty,
                                            effort: binding.reasoning_effort?.nonempty ?? effort?.nonempty, sandbox: sandbox,
                                            threadId: binding.codex_thread_id, permissionMode: binding.permissionMode)
        if result.permissionMode != binding.permissionMode {
            recordDiag(source: "approval", level: "warn", message: "Workspace policy allow_sandbox restricted \(binding.permissionMode.rawValue) to \(result.permissionMode.rawValue)")
        }
        let tier = CodexServiceTierOption.canonicalID(binding.service_tier?.nonempty ?? serviceTier?.nonempty ?? defs.serviceTier)
        return (result.model ?? defs.model, result.effort ?? defs.reasoningEffort, tier, result.permissionMode, result.effectiveSandbox, policy, binding.codex_thread_id, result.preventConcurrent, binding)
    }

    private enum TurnOwner: Equatable {
        case background(String)
        case synchronous(String)
    }

    private func finishLiveCall(_ id: String, text: String = "", error: Error? = nil,
                                files: [ChangedFile] = [], diff: String = "", tokens: TokenUsage? = nil) {
        guard var call = stateLock.withLock({ liveCalls[id] }) else { return }
        call.status = error == nil ? "completed" : "failed"
        call.phase = call.status
        call.updated_at_ts = Date().timeIntervalSince1970
        call.elapsed_ms = GravdexFmt.nonnegativeInt((call.updated_at_ts - call.started_at_ts) * 1000)
        call.error = error.map { GravdexFmt.redactSensitive($0.localizedDescription) }
        call.summary_text = GravdexFmt.redactSensitive(text)
        call.progress_note = call.error ?? String(call.summary_text.prefix(200))
        call.changed_files = files
        call.diff_stat = diff
        call.token_usage = tokens
        if call.binding_id != nil { persistJob(call, version: 1) }
        _ = stateLock.withLock { liveCalls.removeValue(forKey: id) }
        notifyUI()
    }

    private typealias ExecutedTurn = (
        text: String,
        threadId: String,
        turnId: String?,
        model: String,
        effort: String,
        tier: String?,
        permissionMode: CodexPermissionMode,
        effectiveSandbox: String,
        durationMs: Int,
        tokens: TokenUsage?,
        compactions: Int,
        lastContextTokens: Int?,
        contextWindowTokens: Int?,
        consumedHandoff: Bool
    )

    private func executeTurn(
        prompt: String,
        cwd: String,
        sandbox: String,
        model: String,
        effort: String,
        serviceTier: String,
        permissionMode: CodexPermissionMode,
        policy: WorkspacePolicy?,
        threadId: String,
        binding: SessionBinding,
        timeoutSec: TimeInterval,
        owner: TurnOwner,
        onProgress: ((String, String?, String) -> Void)? = nil,
        onMilestone: ((String, String) -> Void)? = nil
    ) throws -> ExecutedTurn {
        let t0 = ProcessInfo.processInfo.systemUptime
        let jobId: String?
        let callId: String?
        switch owner {
        case .background(let id): jobId = id; callId = nil
        case .synchronous(let id): jobId = nil; callId = id
        }
        func remaining(_ maximum: TimeInterval) throws -> TimeInterval {
            let available = timeoutSec - (ProcessInfo.processInfo.systemUptime - t0)
            guard available > 0 else { throw POSIXError(.ETIMEDOUT) }
            return min(available, maximum)
        }
        @discardableResult
        func verifyWire() throws -> SessionBinding {
            let current = try bindingStore.resolveBinding(agyId: binding.agy_conversation_id, cwd: cwd)
            guard let current, current.id == binding.id, current.codex_thread_id == threadId,
                  current.rules == binding.rules else {
                throw NSError(domain: "GravdexBinding", code: 403, userInfo: [NSLocalizedDescriptionKey: GravdexL10n.text("任务排队期间连线已切换，请重新派发。", "Wire changed while queued; please dispatch again.")])
            }
            return current
        }
        try checkJob(jobId)
        let initialWire = try verifyWire()
        let initialEffectiveMode = try PolicyEngine.apply(
            policy: policy, model: model, effort: effort, sandbox: sandbox,
            threadId: threadId, permissionMode: initialWire.permissionMode
        ).permissionMode
        let initialEffectiveSandbox = initialEffectiveMode.effectiveSandbox(for: sandbox)
        if let callId {
            let now = Date().timeIntervalSince1970
            let call = JobRecord(
                job_id: callId, binding_id: binding.id, status: "running", phase: "connecting",
                cwd: cwd, sandbox: sandbox, effective_sandbox: initialEffectiveSandbox, model: model, reasoning_effort: effort,
                service_tier: serviceTier, thread_id: threadId, turn_id: nil,
                prompt_preview: String(GravdexFmt.redactSensitive(prompt).prefix(240)),
                progress_note: GravdexL10n.text("正在连接", "Connecting"), summary_text: "",
                started_at_ts: now, started_at_iso: GravdexFmt.nowISO(), updated_at_ts: now, elapsed_ms: 0,
                server_pid: Int(getpid()), steps: [], changed_files: [], diff_stat: "", token_usage: nil,
                error: nil, wait_command: "", live_url: GravdexMeta.baseURLString, from_telemetry: false
            )
            stateLock.withLock { liveCalls[callId] = call }
            notifyUI()
        }
        try ensureStarted()
        try checkJob(jobId)
        let activeTid = binding.codex_thread_id
        try claimThread(activeTid, cwd: cwd, timeout: remaining(60))

        let channel = ThreadEventChannel()
        stateLock.lock()
        threadChannels[activeTid] = channel
        activeWireIDs[activeTid] = binding.id
        activeTurnOwners[activeTid] = owner
        abortingThreads.remove(activeTid)
        if let callId { liveCalls[callId]?.thread_id = activeTid }
        let prevMeta = persistentThreads[activeTid]
        persistentThreads[activeTid] = PersistentThreadMeta(
            threadId: activeTid, model: model, reasoningEffort: effort, cwd: cwd,
            turnCount: prevMeta?.turnCount ?? 0
        )
        stateLock.unlock()
        if jobId == nil { notifyUI() }

        defer {
            stateLock.withLock { _ = abortingThreads.insert(activeTid) }
            dismissApprovals(threadId: activeTid, decision: .cancel)
            stateLock.lock()
            approvalActivityMono.removeValue(forKey: activeTid)
            if threadChannels[activeTid] == nil || threadChannels[activeTid] === channel {
                activeWireIDs.removeValue(forKey: activeTid)
                activeTurnOwners.removeValue(forKey: activeTid)
                abortingThreads.remove(activeTid)
            }
            if threadChannels[activeTid] === channel {
                turnIDs.removeValue(forKey: activeTid)
                threadChannels.removeValue(forKey: activeTid)
            }
            stateLock.unlock()
        }

        onProgress?(activeTid, nil, GravdexL10n.text("已连接会话，开始思考…", "Connected to thread, thinking…"))

        try checkJob(jobId)
        let latestWire = try verifyWire()
        // Re-read the wire's live permissionMode right before turn/start so queued turns
        // honor permission downgrades made while waiting on threadLock, and stay clamped by policy.
        let livePolicyCheck = try PolicyEngine.apply(
            policy: policy, model: model, effort: effort, sandbox: sandbox,
            threadId: activeTid, permissionMode: latestWire.permissionMode
        )
        let effectiveMode = livePolicyCheck.permissionMode
        let policyOverrides = effectiveMode.turnStartOverrides(sandbox: sandbox)
        let effectiveSandbox = policyOverrides.effectiveSandbox
        if let callId {
            stateLock.withLock { liveCalls[callId]?.effective_sandbox = effectiveSandbox }
        } else if let jobId {
            updateRunningJob(jobId) { j, _ in j.effective_sandbox = effectiveSandbox }
        }

        let pendingHandoff = latestWire.pending_handoff?.nonempty
        let basePrompt = CodexContextPolicy.wrapPromptWithHandoff(handoff: pendingHandoff, prompt: prompt)
        let finalPrompt = binding.rules.discussionOnly
            ? "仅参与方案讨论，提供反例、取舍和建议。不要执行命令、修改文件或承担实施任务。\n\n" + basePrompt
            : basePrompt

        var turnParams: [String: Any] = [
            "threadId": activeTid,
            "input": [["type": "text", "text": finalPrompt]],
            "cwd": cwd,
            "approvalPolicy": policyOverrides.approvalPolicy,
            "sandboxPolicy": policyOverrides.sandboxPolicy,
            "model": model,
            "effort": effort,
            "serviceTier": serviceTier,
        ]
        if let reviewer = policyOverrides.approvalsReviewer {
            turnParams["approvalsReviewer"] = reviewer
        }

        let turnRes: [String: Any]
        do {
            turnRes = try sendRequest(method: "turn/start", params: turnParams, timeout: remaining(30))
        } catch {
            if (error as NSError).code == 504 && sandbox == "workspace-write" {
                stateLock.withLock { _ = abortingThreads.insert(activeTid) }
                dismissApprovals(threadId: activeTid, turnId: nil, decision: .cancel)
                awaitWriterStop(thread: activeTid, turn: nil, channel: channel)
            }
            throw error
        }
        let turnId = (turnRes["turn"] as? [String: Any])?["id"] as? String
        let closed = stateLock.withLock {
            guard threadChannels[activeTid] === channel else { return true }
            turnIDs[activeTid] = turnId
            if let callId {
                liveCalls[callId]?.turn_id = turnId
                liveCalls[callId]?.phase = OrbPhase.thinking.rawValue
                liveCalls[callId]?.progress_note = GravdexL10n.text("Codex 正在思考…", "Codex is thinking…")
            }
            let cur = persistentThreads[activeTid]
            persistentThreads[activeTid] = PersistentThreadMeta(
                threadId: activeTid, model: model, reasoningEffort: effort, cwd: cwd,
                turnCount: (cur?.turnCount ?? 0) + 1
            )
            return false
        }
        if closed {
            if let turnId { _ = try? sendRequest(method: "turn/interrupt", params: ["threadId": activeTid, "turnId": turnId], timeout: 5) }
            throw CancellationError()
        }
        onProgress?(activeTid, turnId, GravdexL10n.text("Codex 正在执行…", "Codex is running…"))
        if let callId, let call = stateLock.withLock({ liveCalls[callId] }) {
            if call.binding_id != nil { persistJob(call, version: 0) }
            notifyUI()
        }

        if let jobId {
            guard let job = stateLock.withLock({ jobs[jobId] }) else { throw CancellationError() }
            if job.status == "cancelled" {
                // cancelTask sends the interrupt if it saw the turn ID. When
                // cancellation predated publication, only this thread knows it.
                guard let turnId else { throw CancellationError() }
                if job.turn_id == nil {
                    _ = try? sendRequest(method: "turn/interrupt", params: ["threadId": activeTid, "turnId": turnId], timeout: 5)
                }
                // An interrupt acknowledgement is not a stopped turn. Keep
                // the writer and thread locks through the completion event.
            } else if job.status != "running" {
                throw CancellationError()
            }
        }

        var streamedText = ""
        var finalAgentText = ""
        var lastTokens: TokenUsage?
        var lastContextTokens: Int?
        var modelContextWindow: Int?
        var legacyCompactions = 0
        var itemCompactions = 0
        var lastActivity = ProcessInfo.processInfo.systemUptime
        var commentaryItems = Set<String>()
        var turnFailedErr: String?

        while true {
            // Do not charge user approval review time against the turn's idle timeout.
            if hasPendingApproval(threadId: activeTid) {
                lastActivity = ProcessInfo.processInfo.systemUptime
            } else if let wake = consumeApprovalActivity(threadId: activeTid), wake > lastActivity {
                lastActivity = wake
            }
            let idle = ProcessInfo.processInfo.systemUptime - lastActivity
            // timeout_sec is the turn's idle budget. A matching event renews it.
            // Startup RPCs still share their original bounded startup budget.
            let rem = timeoutSec - idle
            if rem <= 0 {
                stateLock.withLock { _ = abortingThreads.insert(activeTid) }
                dismissApprovals(threadId: activeTid, turnId: turnId, decision: .cancel)
                if let tidTurn = turnId {
                    _ = try? sendRequest(method: "turn/interrupt", params: ["threadId": activeTid, "turnId": tidTurn], timeout: 5.0)
                }
                if sandbox == "workspace-write" { awaitWriterStop(thread: activeTid, turn: turnId, channel: channel) }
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
            let method = (evt["method"] as? String) ?? ""
            let params = (evt["params"] as? [String: Any]) ?? [:]

            let eventTurn = params["turnId"] as? String ?? (params["turn"] as? [String: Any])?["id"] as? String
            if let eventTurn, let turnId, eventTurn != turnId { continue }
            lastActivity = ProcessInfo.processInfo.systemUptime
            if method == "item/agentMessage/delta" {
                if let delta = params["delta"] as? String, !commentaryItems.contains(params["itemId"] as? String ?? "") {
                    streamedText += delta
                }
            } else if method == "item/started" || method == "item/completed" {
                let completed = (method == "item/completed")
                if let item = params["item"] as? [String: Any] {
                    let kind = (item["type"] as? String) ?? "step"
                    if kind == "agentMessage", item["phase"] as? String == "commentary" {
                        commentaryItems.insert(item["id"] as? String ?? "")
                        // Deltas for progress messages must not become the answer.
                        if completed { streamedText = "" }
                    } else if completed && kind == "agentMessage" {
                        if let t = item["text"] as? String, !t.isEmpty {
                            finalAgentText = t
                        }
                    } else if kind == "contextCompaction" {
                        if completed { itemCompactions += 1 }
                        let label = completed
                            ? GravdexL10n.text("Codex 已压缩上下文", "Codex compacted context")
                            : GravdexL10n.text("Codex 正在压缩上下文…", "Codex compacting context…")
                        onMilestone?("compaction", label)
                        if onMilestone == nil { onProgress?(activeTid, turnId, label) }
                    } else if kind != "userMessage" {
                        let label = describeItem(kind: kind, item: item, completed: completed)
                        if let callId {
                            let phase: OrbPhase = completed ? .thinking : .phase(for: kind)
                            let step = JobStep(ts: GravdexFmt.nowISO(), kind: kind, label: label)
                            stateLock.withLock {
                                let awaiting = pendingApprovals.contains { $0.request.threadId == activeTid }
                                if !awaiting {
                                    liveCalls[callId]?.phase = phase.rawValue
                                    liveCalls[callId]?.progress_note = label
                                }
                                liveCalls[callId]?.updated_at_ts = Date().timeIntervalSince1970
                                liveCalls[callId]?.steps.append(step)
                                if let count = liveCalls[callId]?.steps.count, count > 40 {
                                    liveCalls[callId]?.steps.removeFirst(count - 40)
                                }
                            }
                            notifyUI()
                        }
                        onMilestone?(kind, label)
                        if onMilestone == nil { onProgress?(activeTid, turnId, label) }
                    }
                }
            } else if method == "item/autoApprovalReview/started" || method == "item/autoApprovalReview/completed" {
                let review = (params["review"] as? [String: Any]) ?? [:]
                let status = (review["status"] as? String) ?? ""
                let label: String
                if method == "item/autoApprovalReview/started" {
                    label = GravdexL10n.text("Codex 正在自动风控审查…", "Auto-reviewing action…")
                } else {
                    switch status {
                    case "approved":
                        label = GravdexL10n.text("自动风控已放行", "Auto-review approved")
                    case "denied":
                        label = GravdexL10n.text("自动风控已拒绝", "Auto-review denied")
                    case "timedOut":
                        label = GravdexL10n.text("自动风控超时", "Auto-review timed out")
                    case "aborted":
                        label = GravdexL10n.text("自动风控已中止", "Auto-review aborted")
                    default:
                        label = GravdexL10n.text("自动风控已结束", "Auto-review finished")
                    }
                }
                if let callId {
                    let step = JobStep(ts: GravdexFmt.nowISO(), kind: "auto_review", label: label)
                    stateLock.withLock {
                        if !pendingApprovals.contains(where: { $0.request.threadId == activeTid }) {
                            liveCalls[callId]?.progress_note = label
                        }
                        liveCalls[callId]?.updated_at_ts = Date().timeIntervalSince1970
                        liveCalls[callId]?.steps.append(step)
                        if let count = liveCalls[callId]?.steps.count, count > 40 {
                            liveCalls[callId]?.steps.removeFirst(count - 40)
                        }
                    }
                    notifyUI()
                }
                onMilestone?("auto_review", label)
                if onMilestone == nil { onProgress?(activeTid, turnId, label) }
            } else if method == "autoApprovalReview/strictReviewRequired" {
                let label = GravdexL10n.text("已进入严格风控模式", "Strict auto-review enabled")
                recordDiag(source: "approval", level: "warn", message: label)
                onMilestone?("auto_review", label)
                if onMilestone == nil { onProgress?(activeTid, turnId, label) }
            } else if method == "guardianWarning" {
                if let msg = (params["message"] as? String)?.nonempty {
                    recordDiag(source: "approval", level: "warn", message: msg)
                }
            } else if method == "thread/compacted" {
                legacyCompactions += 1
            } else if method == "thread/tokenUsage/updated" {
                let tu = (params["tokenUsage"] as? [String: Any]) ?? [:]
                lastTokens = TokenUsage.fromAny(tu["last"] ?? tu["total"])
                if let lastBreakdown = TokenUsage.fromAny(tu["last"]), lastBreakdown.total_tokens > 0 {
                    lastContextTokens = lastBreakdown.total_tokens
                }
                if let rawWin = tu["modelContextWindow"] ?? tu["model_context_window"],
                   let num = rawWin as? NSNumber,
                   CFGetTypeID(num) != CFBooleanGetTypeID() {
                    let d = num.doubleValue
                    if d.isFinite && floor(d) == d, let win = Int(exactly: num), win > 0 {
                        modelContextWindow = win
                    }
                }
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
                let willRetry = (params["willRetry"] as? Bool) ?? (errObj["willRetry"] as? Bool) ?? false
                if let msg = errObj["message"] as? String, !msg.isEmpty {
                    if willRetry {
                        recordDiag(source: "codex", level: "warn", message: "Retryable turn warning: \(msg)")
                    } else {
                        turnFailedErr = msg
                    }
                }
            }
        }

        if let err = turnFailedErr {
            throw NSError(domain: "GravdexCodex", code: 500, userInfo: [NSLocalizedDescriptionKey: err])
        }
        let durationMs = Int((ProcessInfo.processInfo.systemUptime - t0) * 1000.0)
        stateLock.withLock { codexLastActivityMono = QuotaClock.now() }
        let text = finalAgentText.isEmpty ? streamedText : finalAgentText
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw NSError(domain: "GravdexCodex", code: 502, userInfo: [
                NSLocalizedDescriptionKey: GravdexL10n.text("Codex 已结束，但没有返回最终答复。", "Codex finished without a final answer.")
            ])
        }
        return (
            text, activeTid, turnId, model, effort, serviceTier, effectiveMode, effectiveSandbox,
            durationMs, lastTokens, max(legacyCompactions, itemCompactions), lastContextTokens, modelContextWindow, pendingHandoff != nil
        )
    }

    // Acknowledging an interrupt does not mean the process has stopped writing.
    // Keep both locks until a terminal event, confirmed idle state or EOF.
    private func awaitWriterStop(thread: String, turn: String?, channel: ThreadEventChannel) {
        var target = turn
        stateLock.withLock { _ = abortingThreads.insert(thread) }
        dismissApprovals(threadId: thread, turnId: target, decision: .cancel)
        while stateLock.withLock({ threadChannels[thread] === channel }) {
            let next = channel.pop(timeout: 2)
            if next.timedOut {
                dismissApprovals(threadId: thread, turnId: target, decision: .cancel)
                let result = try? sendRequest(method: "thread/read", params: ["threadId": thread, "includeTurns": false], timeout: 5)
                let info = result?["thread"] as? [String: Any]
                let status = (info?["status"] as? [String: Any])?["type"] as? String
                if status == "idle" || status == "notLoaded" { return }
                continue
            }
            guard let event = next.event else { return }
            let params = event["params"] as? [String: Any] ?? [:]
            let id = params["turnId"] as? String ?? (params["turn"] as? [String: Any])?["id"] as? String
            if let target, let id, target != id { continue }
            if event["method"] as? String == "turn/completed" { return }
            if target == nil, let id, event["method"] as? String == "turn/started" {
                target = id
                _ = try? sendRequest(method: "turn/interrupt", params: ["threadId": thread, "turnId": id], timeout: 5)
            }
        }
    }

    // MARK: - High-Level Public API (Used by MCP Server & SwiftUI App Directly!)

    func ask(prompt: String, cwd: String?, model: String?, effort: String?, serviceTier: String? = nil, threadId: String?, agyId: String? = nil, timeoutSec: TimeInterval = TimeInterval(TurnTimeout.defaultSeconds), expectedWire: String? = nil) throws -> [String: Any] {
        let resolved = try resolveEffectiveParams(cwd: cwd, model: model, effort: effort, serviceTier: serviceTier, sandbox: "read-only", threadId: threadId, agyId: agyId, question: true, expectedWire: expectedWire)
        let b = resolved.binding
        let targetCwd = b.cwd
        let callId = "sync-" + UUID().uuidString.lowercased()
        let started = ProcessInfo.processInfo.systemUptime
        var activeTid = resolved.threadId
        var autoRotateCandidate: (bindingId: String, threadId: String)? = nil
        defer {
            if let cand = autoRotateCandidate {
                scheduleAutoContextRotation(bindingId: cand.bindingId, expectedThreadId: cand.threadId)
            }
        }
        do {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: targetCwd, isDirectory: &isDir), isDir.boolValue else { throw POSIXError(.ENOTDIR) }
            let wLock = wireLock(for: b.id)
            defer { releaseWireLock(b.id) }
            wLock.lock()
            defer { wLock.unlock() }

            // Re-read the wire after acquiring wireLock so any concurrent rotation finishes
            // cleanly and this turn transparently uses the freshly rotated Codex thread.
            guard let liveWire = try bindingStore.resolveBinding(agyId: b.agy_conversation_id, cwd: targetCwd),
                  liveWire.id == b.id, liveWire.rules == b.rules else {
                throw NSError(domain: "GravdexBinding", code: 403, userInfo: [NSLocalizedDescriptionKey: GravdexL10n.text("任务排队期间连线已切换，请重新派发。", "Wire changed while queued; please dispatch again.")])
            }
            activeTid = liveWire.codex_thread_id
            let tLock = threadLock(for: activeTid)
            defer { releaseThreadLock(activeTid) }
            tLock.lock()
            defer { tLock.unlock() }

            _ = try bindingStore.appendMessage(
                bindingId: b.id, agyId: b.agy_conversation_id, codexId: activeTid,
                direction: "agy_to_codex", content: prompt, status: "sent",
                model: resolved.model, effort: resolved.effort
            )
            notifyUI()

            let res = try executeTurn(
                prompt: prompt, cwd: targetCwd, sandbox: "read-only",
                model: resolved.model, effort: resolved.effort, serviceTier: resolved.tier,
                permissionMode: liveWire.permissionMode, policy: resolved.policy,
                threadId: activeTid, binding: liveWire,
                timeoutSec: timeoutSec, owner: .synchronous(callId)
            )
            defer { finishLiveCall(callId, text: res.text, tokens: res.tokens) }
            telemetryStore.appendRecord(bindingId: resolved.binding.id, callId: callId,
                tool: "codex_ask", status: "completed", model: res.model, effort: res.effort, serviceTier: res.tier,
                sandbox: "read-only", cwd: targetCwd, threadId: res.threadId, jobId: nil,
                durationMs: res.durationMs, tokenUsage: res.tokens,
                promptPreview: prompt, summaryPreview: res.text, steps: [], changedFiles: [], diffStat: "", error: nil
            )
            _ = try? bindingStore.appendMessage(
                bindingId: b.id, agyId: b.agy_conversation_id, codexId: res.threadId,
                direction: "codex_to_agy", content: res.text,
                status: looksLikeNeedsInput(res.text) ? "needs_input" : "completed",
                model: res.model, effort: res.effort, durationMs: res.durationMs
            )
            if let updated = try? bindingStore.recordThreadMetrics(
                id: b.id, threadId: res.threadId, completedTurn: true,
                compactionsDelta: res.compactions, lastContextTokens: res.lastContextTokens,
                contextWindowTokens: res.contextWindowTokens, clearHandoff: res.consumedHandoff
            ), updated.shouldAutoRotate {
                autoRotateCandidate = (b.id, res.threadId)
            }
            notifyUI()
            return [
                "status": "completed", "thread_id": res.threadId, "turn_id": res.turnId ?? "",
                "model": res.model, "reasoning_effort": res.effort, "service_tier": res.tier ?? "",
                "permission_mode": res.permissionMode.rawValue,
                "effective_sandbox": "read-only", "sandbox": "read-only", "cwd": targetCwd, "duration_ms": res.durationMs,
                "token_usage": res.tokens?.toDict() as Any, "text": res.text,
            ]
        } catch {
            defer { finishLiveCall(callId, error: error) }
            let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            telemetryStore.appendRecord(bindingId: resolved.binding.id, callId: callId, tool: "codex_ask", status: "failed", model: resolved.model, effort: resolved.effort, serviceTier: resolved.tier, sandbox: "read-only", cwd: targetCwd, threadId: activeTid, jobId: nil, durationMs: ms, tokenUsage: nil, promptPreview: prompt, summaryPreview: "", steps: [], changedFiles: [], diffStat: "", error: error.localizedDescription)
            _ = try? bindingStore.appendMessage(bindingId: b.id, agyId: b.agy_conversation_id, codexId: activeTid, direction: "codex_to_agy", content: error.localizedDescription, status: "failed", durationMs: ms)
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
        timeoutSec: TimeInterval = TimeInterval(TurnTimeout.defaultSeconds),
        jobId: String? = nil,
        agyId: String? = nil,
        bridgeDirection: String = "agy_to_codex",
        expectedWire: String? = nil,
        onProgress: ((String, String?, String) -> Void)? = nil,
        onMilestone: ((String, String) -> Void)? = nil
    ) throws -> TaskResult {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue else {
            throw NSError(domain: "GravdexCodex", code: 400, userInfo: [NSLocalizedDescriptionKey: GravdexL10n.text("目录不存在: \(cwd)", "Directory does not exist: \(cwd)")])
        }
        let resolved = try resolveEffectiveParams(cwd: cwd, model: model, effort: effort, serviceTier: serviceTier, sandbox: sandbox, threadId: threadId, agyId: agyId, expectedWire: expectedWire)
        return try performTask(prompt: prompt, cwd: cwd, sandbox: sandbox, timeoutSec: timeoutSec, jobId: jobId,
                               bridgeDirection: bridgeDirection, resolved: resolved, onProgress: onProgress, onMilestone: onMilestone)
    }

    private func performTask(prompt: String, cwd: String, sandbox: String, timeoutSec: TimeInterval, jobId: String?,
                             bridgeDirection: String, resolved: EffectiveTaskParams,
                             onProgress: ((String, String?, String) -> Void)?, onMilestone: ((String, String) -> Void)?) throws -> TaskResult {
        let canonCwd = GravdexFmt.normPath(cwd)
        let ownerId = jobId ?? "sync-" + UUID().uuidString.lowercased()
        let b = resolved.binding
        var syncAutoRotateCandidate: (bindingId: String, threadId: String)? = nil
        defer {
            if jobId == nil, let cand = syncAutoRotateCandidate {
                scheduleAutoContextRotation(bindingId: cand.bindingId, expectedThreadId: cand.threadId)
            }
        }
        let acquiredLock = jobId == nil && sandbox == "workspace-write" && resolved.preventConcurrent
        if acquiredLock {
            let writer = try WorkspaceWriter(cwd: canonCwd, ownerId: ownerId)
            stateLock.withLock { activeWriters[canonCwd] = writer }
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

        let wLock = wireLock(for: b.id)
        defer { releaseWireLock(b.id) }
        wLock.lock()
        do { try checkJob(jobId) } catch {
            wLock.unlock()
            throw error
        }
        let liveWire: SessionBinding
        do {
            guard let refreshed = try bindingStore.resolveBinding(agyId: b.agy_conversation_id, cwd: cwd),
                  refreshed.id == b.id, refreshed.rules == b.rules else {
                throw NSError(domain: "GravdexBinding", code: 403, userInfo: [NSLocalizedDescriptionKey: GravdexL10n.text("任务排队期间连线已切换，请重新派发。", "Wire changed while queued; please dispatch again.")])
            }
            liveWire = refreshed
        } catch {
            wLock.unlock()
            throw error
        }
        let activeTid = liveWire.codex_thread_id
        if let jobId, activeTid != resolved.threadId {
            updateRunningJob(jobId) { j, _ in j.thread_id = activeTid }
        }

        if jobId == nil {
            do {
                _ = try bindingStore.appendMessage(
                    bindingId: b.id, agyId: b.agy_conversation_id, codexId: activeTid,
                    direction: bridgeDirection, content: prompt, status: "sent",
                    model: resolved.model, effort: resolved.effort
                )
            } catch {
                wLock.unlock()
                throw error
            }
            notifyUI()
        }

        let tLock = threadLock(for: activeTid)
        defer { releaseThreadLock(activeTid) }
        tLock.lock()
        do { try checkJob(jobId) } catch {
            tLock.unlock()
            wLock.unlock()
            throw error
        }
        let started = ProcessInfo.processInfo.systemUptime
        var steps: [JobStep] = []
        let beforeMap = GitAudit.snapshotStatus(cwd: cwd)
        let turnResult: ExecutedTurn
        do {
            turnResult = try executeTurn(
                prompt: prompt, cwd: cwd, sandbox: sandbox,
                model: resolved.model, effort: resolved.effort, serviceTier: resolved.tier,
                permissionMode: liveWire.permissionMode, policy: resolved.policy,
                threadId: activeTid, binding: liveWire,
                timeoutSec: timeoutSec, owner: jobId.map(TurnOwner.background) ?? .synchronous(ownerId),
                onProgress: onProgress, onMilestone: { kind, label in
                    steps.append(JobStep(ts: GravdexFmt.nowISO(), kind: kind, label: label))
                    onMilestone?(kind, label)
                }
            )
        } catch {
            tLock.unlock()
            wLock.unlock()
            defer { if jobId == nil { finishLiveCall(ownerId, error: error) } }
            try checkJob(jobId)
            let failedMs = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            telemetryStore.appendRecord(bindingId: resolved.binding.id, callId: jobId == nil ? ownerId : nil,
                tool: jobId == nil ? "codex_run_task" : "codex_start_task", status: "failed",
                model: resolved.model, effort: resolved.effort, serviceTier: resolved.tier, sandbox: resolved.effectiveSandbox, cwd: cwd,
                threadId: activeTid, jobId: jobId, durationMs: failedMs, tokenUsage: nil,
                promptPreview: prompt, summaryPreview: "", steps: steps, changedFiles: [], diffStat: "", error: error.localizedDescription
            )
            if jobId == nil {
                _ = try? bindingStore.appendMessage(
                    bindingId: b.id, agyId: b.agy_conversation_id, codexId: activeTid,
                    direction: "codex_to_agy", content: error.localizedDescription, status: "failed",
                    model: resolved.model, effort: resolved.effort, durationMs: failedMs
                )
            }
            notifyUI()
            throw error
        }
        let (files, diffStat) = GitAudit.computeDelta(cwd: cwd, before: beforeMap)
        defer {
            if jobId == nil { finishLiveCall(ownerId, text: turnResult.text, files: files, diff: diffStat, tokens: turnResult.tokens) }
        }
        // Record metrics and clear one-shot pending_handoff BEFORE releasing wireLock/threadLock
        // so a queued turn on the same wire never double-injects the handoff preamble.
        do {
            try checkJob(jobId)
            if let updated = try? bindingStore.recordThreadMetrics(
                id: b.id, threadId: turnResult.threadId, completedTurn: true,
                compactionsDelta: turnResult.compactions, lastContextTokens: turnResult.lastContextTokens,
                contextWindowTokens: turnResult.contextWindowTokens, clearHandoff: turnResult.consumedHandoff
            ), updated.shouldAutoRotate {
                syncAutoRotateCandidate = (b.id, turnResult.threadId)
            }
        } catch {
            tLock.unlock()
            wLock.unlock()
            throw error
        }
        tLock.unlock()
        wLock.unlock()

        telemetryStore.appendRecord(bindingId: resolved.binding.id, callId: jobId == nil ? ownerId : nil,
            tool: jobId == nil ? "codex_run_task" : "codex_start_task", status: "completed",
            model: turnResult.model, effort: turnResult.effort, serviceTier: turnResult.tier, sandbox: turnResult.effectiveSandbox, cwd: cwd,
            threadId: turnResult.threadId, jobId: jobId, durationMs: turnResult.durationMs,
            tokenUsage: turnResult.tokens, promptPreview: prompt, summaryPreview: turnResult.text,
            steps: steps, changedFiles: files, diffStat: diffStat, error: nil
        )
        if jobId == nil {
            _ = try? bindingStore.appendMessage(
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
            "permission_mode": turnResult.permissionMode.rawValue,
            "effective_sandbox": turnResult.effectiveSandbox, "sandbox": sandbox, "cwd": cwd, "duration_ms": turnResult.durationMs,
            "token_usage": turnResult.tokens?.toDict() ?? NSNull(), "text": turnResult.text,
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
        timeoutSec: TimeInterval = TimeInterval(TurnTimeout.defaultSeconds),
        agyId: String? = nil,
        bridgeDirection: String = "agy_to_codex",
        expectedWire: String? = nil
    ) throws -> JobRecord {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue else {
            throw NSError(domain: "GravdexCodex", code: 400, userInfo: [NSLocalizedDescriptionKey: GravdexL10n.text("目录不存在: \(cwd)", "Directory does not exist: \(cwd)")])
        }
        let resolved = try resolveEffectiveParams(cwd: cwd, model: model, effort: effort, serviceTier: serviceTier, sandbox: sandbox, threadId: threadId, agyId: agyId,
                                                  question: bridgeDirection == "user_to_codex" && sandbox == "read-only", expectedWire: expectedWire)
        let canonCwd = GravdexFmt.normPath(cwd)
        let jid = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10).lowercased()
        let nowTs = Date().timeIntervalSince1970
        let preview = String(GravdexFmt.redactSensitive(prompt).prefix(240))

        let writer = sandbox == "workspace-write" && resolved.preventConcurrent
            ? try WorkspaceWriter(cwd: canonCwd, ownerId: jid) : nil
        stateLock.lock()
        guard !shuttingDown else { stateLock.unlock(); throw CancellationError() }
        guard activeJobThreads < Self.maxActiveJobThreads else {
            stateLock.unlock()
            throw NSError(domain: "GravdexCodex", code: 429, userInfo: [
                NSLocalizedDescriptionKey: GravdexL10n.text(
                    "并发异步任务数已达上限（\(Self.maxActiveJobThreads)），请稍后再试。",
                    "Too many concurrent async jobs (limit: \(Self.maxActiveJobThreads)); please retry later."
                ),
            ])
        }
        if let writer { activeWriters[canonCwd] = writer }
        activeJobThreads += 1

        let job = JobRecord(
            job_id: jid, binding_id: resolved.binding.id, status: "running", phase: "connecting",
            cwd: cwd, sandbox: sandbox, effective_sandbox: resolved.effectiveSandbox, model: resolved.model, reasoning_effort: resolved.effort,
            service_tier: resolved.tier, thread_id: resolved.threadId, turn_id: nil,
            prompt_preview: preview, progress_note: GravdexL10n.text("启动中…", "Starting…"), summary_text: "",
            started_at_ts: nowTs, started_at_iso: GravdexFmt.nowISO(), updated_at_ts: nowTs,
            elapsed_ms: 0, server_pid: Int(getpid()), steps: [], changed_files: [], diff_stat: "",
            token_usage: nil, error: nil, wait_command: waitCommandForJob(jid, wire: resolved.binding),
            live_url: GravdexMeta.baseURLString, from_telemetry: false
        )
        jobs[jid] = job
        let initVersion: UInt64 = 1
        jobVersions[jid] = initVersion
        stateLock.unlock()

        let b = resolved.binding
        let persisted = persistJob(job, version: initVersion)
        do {
            guard persisted else { throw POSIXError(.EIO) }
            _ = try bindingStore.appendMessage(
                bindingId: b.id, agyId: b.agy_conversation_id, codexId: b.codex_thread_id,
                direction: bridgeDirection, content: prompt, status: "sent", jobId: jid,
                model: resolved.model, effort: resolved.effort
            )
        } catch {
            if persisted, let id = job.binding_id {
                try? bindingStore.withHistory(id) { try FileManager.default.removeItem(at: $0.jobs.jobURL(jid)) }
            }
            let waiters = stateLock.withLock {
                jobs.removeValue(forKey: jid)
                jobVersions.removeValue(forKey: jid)
                activeJobThreads -= 1
                if activeWriters[canonCwd]?.ownerId == jid { activeWriters.removeValue(forKey: canonCwd) }
                return jobDoneSems.removeValue(forKey: jid) ?? []
            }
            for waiter in waiters { waiter.signal() }
            throw NSError(domain: "GravdexJob", code: 500, userInfo: [NSLocalizedDescriptionKey:
                GravdexL10n.text("无法保存任务，未启动执行。请检查任务目录和可用空间。",
                                 "Could not save the job. Nothing was started. Check the jobs directory and free space.")])
        }
        if job.binding_id == nil { jobStore.pruneOld() }
        recordDiag(source: "job", level: "info", message: "Started job \(jid) (effective_sandbox=\(resolved.effectiveSandbox), \(GravdexFmt.projectName(cwd)))")
        notifyUI()

        // Run blocking turn execution on a dedicated OS thread rather than DispatchQueue.global(),
        // avoiding non-overcommit thread-pool starvation under low-core Swift Concurrency workloads.
        let jobThread = Thread { [weak self] in
            guard let self = self else { return }
            var terminalJob: (JobRecord, UInt64)?
            var completedThreadForAutoRotate: String? = nil
            defer {
                self.stateLock.lock()
                self.activeJobThreads = max(0, self.activeJobThreads - 1)
                if self.activeWriters[canonCwd]?.ownerId == jid {
                    self.activeWriters.removeValue(forKey: canonCwd)
                }
                let finished = self.jobs.values.filter { $0.isTerminal }.sorted { $0.updated_at_ts > $1.updated_at_ts }
                for old in finished.dropFirst(100) {
                    self.jobs.removeValue(forKey: old.job_id)
                    self.jobVersions.removeValue(forKey: old.job_id)
                }
                let sems = self.jobDoneSems.removeValue(forKey: jid) ?? []
                self.stateLock.unlock()

                if let (tj, ver) = terminalJob {
                    if (try? self.visibleJob(tj)) != nil {
                        if self.persistJob(tj, version: ver) {
                            self.onJobTerminal?(tj)
                        } else if (try? self.visibleJob(tj)) != nil {
                            var warning = tj
                            warning.status = "failed"
                            warning.error = GravdexL10n.text("完成记录未能写盘，请在 Gravdex 中查看任务结果。", "Could not save completion. Check the result in Gravdex.")
                            warning.progress_note = warning.error ?? ""
                            self.onJobTerminal?(warning)
                        }
                    } else {
                        self.stateLock.withLock {
                            self.jobs.removeValue(forKey: jid)
                            self.jobVersions.removeValue(forKey: jid)
                        }
                    }
                }
                for s in sems { s.signal() }
                self.notifyUI(immediate: true)
                if let rotTid = completedThreadForAutoRotate {
                    self.scheduleAutoContextRotation(bindingId: b.id, expectedThreadId: rotTid)
                }
            }
            do {
                try self.checkJob(jid)
                let res = try self.performTask(
                    prompt: prompt, cwd: cwd, sandbox: sandbox, timeoutSec: timeoutSec,
                    jobId: jid, bridgeDirection: bridgeDirection, resolved: resolved,
                    onProgress: { tid, turnId, note in
                        self.updateRunningJob(jid) { j, awaitingApproval in
                            j.thread_id = tid
                            if let t = turnId { j.turn_id = t }
                            if !awaitingApproval {
                                if turnId != nil { j.phase = OrbPhase.thinking.rawValue }
                                j.progress_note = note
                            }
                        }
                    },
                    onMilestone: { kind, label in
                        self.updateRunningJob(jid) { j, awaitingApproval in
                            j.steps.append(JobStep(ts: GravdexFmt.nowISO(), kind: kind, label: label))
                            if j.steps.count > 40 { j.steps.removeFirst(j.steps.count - 40) }
                            if !awaitingApproval {
                                j.progress_note = label
                                j.phase = OrbPhase.resolve(isRunning: true, status: j.status, steps: j.steps).rawValue
                            }
                        }
                    }
                )
                let summary = String(GravdexFmt.redactSensitive(res.text).prefix(200))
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
                    j.progress_note = summary
                    j.updated_at_ts = Date().timeIntervalSince1970
                    self.jobs[jid] = j
                    let ver = (self.jobVersions[jid] ?? 0) &+ 1
                    self.jobVersions[jid] = ver
                    terminalJob = (j, ver)
                }
                self.stateLock.unlock()
                guard terminalJob != nil else { return }
                self.recordDiag(source: "job", level: "info", message: "Completed job \(jid) (\(GravdexFmt.duration(res.durationMs)))")
                _ = try? self.bindingStore.appendMessage(
                    bindingId: b.id, agyId: b.agy_conversation_id, codexId: res.threadId,
                    direction: "codex_to_agy", content: res.text,
                    status: self.looksLikeNeedsInput(res.text) ? "needs_input" : "completed",
                    jobId: jid, model: res.model, effort: res.effort,
                    durationMs: res.durationMs, changedFilesCount: res.files.count
                )
                if let latest = self.bindingStore.loadDocument().bindings.first(where: { $0.id == b.id }),
                   latest.codex_thread_id == res.threadId, latest.shouldAutoRotate {
                    completedThreadForAutoRotate = res.threadId
                }
            } catch {
                let reason = GravdexFmt.redactSensitive(error.localizedDescription)
                self.stateLock.lock()
                if var j = self.jobs[jid], !j.isTerminal {
                    j.status = "failed"
                    j.phase = "failed"
                    j.error = reason
                    j.progress_note = String(reason.prefix(200))
                    j.elapsed_ms = GravdexFmt.nonnegativeInt((Date().timeIntervalSince1970 - j.started_at_ts) * 1000)
                    j.updated_at_ts = Date().timeIntervalSince1970
                    self.jobs[jid] = j
                    let ver = (self.jobVersions[jid] ?? 0) &+ 1
                    self.jobVersions[jid] = ver
                    terminalJob = (j, ver)
                }
                self.stateLock.unlock()
                guard terminalJob != nil else { return }
                self.recordDiag(source: "job", level: "error", message: "Job \(jid) failed: \(error.localizedDescription)")
                _ = try? self.bindingStore.appendMessage(
                    bindingId: b.id, agyId: b.agy_conversation_id, codexId: terminalJob?.0.thread_id ?? resolved.threadId,
                    direction: "codex_to_agy", content: GravdexL10n.text("执行失败：\(error.localizedDescription)", "Execution failed: \(error.localizedDescription)"),
                    status: "failed", jobId: jid, model: resolved.model, effort: resolved.effort
                )
            }
        }
        jobThread.name = "Gravdex.job.\(jid)"
        jobThread.qualityOfService = .userInitiated
        jobThread.start()

        return job
    }

    private func updateRunningJob(_ jid: String, mutate: (inout JobRecord, Bool) -> Void) {
        let now = Date().timeIntervalSince1970
        stateLock.lock()
        guard var j = jobs[jid], j.status == "running" else {
            stateLock.unlock()
            return
        }
        let awaitingApproval = j.thread_id.map { tid in
            activeTurnOwners[tid] == .background(jid) && pendingApprovals.contains { $0.request.threadId == tid }
        } ?? false
        mutate(&j, awaitingApproval)
        j.elapsed_ms = GravdexFmt.nonnegativeInt((now - j.started_at_ts) * 1000)
        j.updated_at_ts = now
        jobs[jid] = j
        let ver = (jobVersions[jid] ?? 0) &+ 1
        jobVersions[jid] = ver
        stateLock.unlock()
        persistJob(j, version: ver)
        notifyUI()
    }

    func taskStatus(jobId: String) throws -> JobRecord {
        stateLock.lock()
        if let j = jobs[jobId] ?? liveCalls[jobId] {
            stateLock.unlock()
            return try visibleJob(j.updatingElapsed(at: Date().timeIntervalSince1970))
        }
        stateLock.unlock()
        if let disk = jobStore.readJob(jobId, checkOrphan: true) {
            return disk.updatingElapsed(at: Date().timeIntervalSince1970)
        }
        throw NSError(domain: "GravdexCodex", code: 404, userInfo: [NSLocalizedDescriptionKey: "Unknown job_id: \(jobId)"])
    }

    func waitTask(jobId: String, maxWaitSec: TimeInterval = 120.0) throws -> JobRecord {
        let waitSec = maxWaitSec.isFinite ? max(1.0, min(300.0, maxWaitSec)) : 120.0
        let cur = try taskStatus(jobId: jobId)
        if cur.isSynchronous && cur.binding_id == nil { return cur }
        if cur.isTerminal { return cur }
        let sem = DispatchSemaphore(value: 0)
        stateLock.lock()
        if let j = jobs[jobId], j.isTerminal {
            stateLock.unlock()
            return try visibleJob(j)
        }
        if jobs[jobId] == nil {
            stateLock.unlock()
            let watcher = try JobDirectoryWatcher(dir: jobStore.storeForJob(jobId).dir)
            let deadline = ProcessInfo.processInfo.systemUptime + waitSec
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
        _ = sem.wait(timeout: .now() + waitSec)
        return try taskStatus(jobId: jobId)
    }

    func cancelTask(jobId: String, expectedWire: String? = nil) throws -> JobRecord {
        let now = Date().timeIntervalSince1970
        stateLock.lock()
        guard var j = jobs[jobId] else {
            stateLock.unlock()
            if let disk = jobStore.readJob(jobId), disk.isTerminal, expectedWire == nil || disk.binding_id == expectedWire { return disk }
            throw NSError(domain: "GravdexCodex", code: 404, userInfo: [NSLocalizedDescriptionKey: "Unknown job_id: \(jobId)"])
        }
        guard expectedWire == nil || j.binding_id == expectedWire else { stateLock.unlock(); throw POSIXError(.EACCES) }
        guard !j.isTerminal else { stateLock.unlock(); return try visibleJob(j) }
        let tid = j.thread_id
        let turnId = j.turn_id
        let isActiveOwner = tid.map { activeTurnOwners[$0] == .background(jobId) } ?? false
        let activeTurnId = turnId ?? tid.flatMap { turnIDs[$0] }
        if isActiveOwner, let t = tid {
            abortingThreads.insert(t)
        }
        if j.status == "running" {
            j.status = "cancelled"
            j.phase = "failed"
            j.progress_note = GravdexL10n.text("已手动中断", "Cancelled manually")
            j.error = GravdexL10n.text("用户已取消任务", "Cancelled by user")
            j.elapsed_ms = GravdexFmt.nonnegativeInt((now - j.started_at_ts) * 1000)
            j.updated_at_ts = now
            jobs[jobId] = j
        }
        let ver = (jobVersions[jobId] ?? 0) &+ 1
        jobVersions[jobId] = ver
        let sems = jobDoneSems.removeValue(forKey: jobId) ?? []
        stateLock.unlock()

        // Persist cancelled status and wake waiters immediately before turn/interrupt RPC.
        persistJob(j, version: ver)
        for s in sems { s.signal() }
        if isActiveOwner, let t = tid {
            dismissApprovals(threadId: t, turnId: activeTurnId, decision: .cancel)
        }
        if let t = tid, let turn = turnId {
            _ = try? sendRequest(method: "turn/interrupt", params: ["threadId": t, "turnId": turn], timeout: 5.0)
        }
        recordDiag(source: "job", level: "warn", message: "Cancelled job \(jobId)")
        notifyUI(immediate: true)
        return j.binding_id.map { bindingStore.activeIDs.contains($0) } == false ? j.withoutHistory : j
    }

    func sendDirectMessage(bindingId: String, prompt: String, sandbox: String) throws -> JobRecord {
        let doc = bindingStore.loadDocument()
        guard let b = doc.bindings.first(where: { $0.id == bindingId }) else {
            throw NSError(domain: "GravdexBinding", code: 404, userInfo: [NSLocalizedDescriptionKey: GravdexL10n.text("找不到该会话连线", "Session wire not found")])
        }
        if b.rules.discussionOnly && sandbox != "read-only" {
            throw NSError(domain: "GravdexBinding", code: 403, userInfo: [NSLocalizedDescriptionKey: WireRules.discussionRestriction])
        }
        guard b.enabled else {
            throw NSError(domain: "GravdexBinding", code: 403, userInfo: [NSLocalizedDescriptionKey: GravdexL10n.text("该会话连线已暂停", "Session wire is paused")])
        }
        guard try bindingStore.resolveBinding(agyId: b.agy_conversation_id, cwd: b.cwd)?.id == b.id else { throw POSIXError(.EACCES) }
        let targetCwd = b.cwd
        return try startTask(
            prompt: prompt, cwd: targetCwd, model: b.model, effort: b.reasoning_effort,
            serviceTier: b.service_tier, sandbox: sandbox, threadId: b.codex_thread_id, agyId: b.agy_conversation_id,
            bridgeDirection: "user_to_codex", expectedWire: bindingId
        )
    }

    private func visibleJob(_ job: JobRecord) throws -> JobRecord {
        guard let id = job.binding_id, !bindingStore.activeIDs.contains(id) else { return job }
        guard !job.isTerminal else { throw POSIXError(.ENOENT) }
        return job.withoutHistory
    }

    private func visibleJobs() -> [JobRecord] {
        let live = bindingStore.activeIDs
        return stateLock.withLock {
            (Array(jobs.values) + liveCalls.values).compactMap { job in
                guard let id = job.binding_id, !live.contains(id) else { return job }
                return job.isTerminal ? nil : job.withoutHistory
            }
        }
    }

    func listActiveJobs() -> [JobRecord] {
        let now = Date().timeIntervalSince1970
        let memJobs = visibleJobs()
        let diskJobs = jobStore.listJobs(limit: Int.max)
        var byId: [String: JobRecord] = [:]
        for d in diskJobs where !d.isTerminal { byId[d.job_id] = d.updatingElapsed(at: now) }
        for m in memJobs {
            if m.isTerminal {
                byId.removeValue(forKey: m.job_id)
            } else {
                byId[m.job_id] = m.updatingElapsed(at: now)
            }
        }
        return byId.values.sorted { a, b in
            if a.started_at_ts == b.started_at_ts { return a.job_id < b.job_id }
            return a.started_at_ts > b.started_at_ts
        }
    }

    func scopedJobs(for wire: SessionBinding, limit: Int) throws -> (TelemetryStats, [JobRecord]) {
        let files = try bindingStore.withHistory(wire.id) { $0 }
        let (stats, history) = TelemetryStore(fileURL: files.telemetry).computeStatsAndHistory(limit: limit)
        let disk = files.jobs.listJobs(limit: limit)
        let now = Date().timeIntervalSince1970
        var jobs: [String: JobRecord] = [:]
        for job in history + disk + visibleJobs() where wire.owns(job) {
            jobs[job.job_id] = job.updatingElapsed(at: now)
        }
        return (stats, Array(jobs.values.sorted(by: JobRecord.runningFirst).prefix(limit)))
    }

    func listMergedJobs(limit: Int = 60) -> (TelemetryStats, [JobRecord]) {
        let (stats, hist) = telemetryStore.computeStatsAndHistory(limit: limit)
        let now = Date().timeIntervalSince1970
        let memJobs = visibleJobs()
        let diskJobs = jobStore.listJobs(limit: limit)

        var byId: [String: JobRecord] = [:]
        byId.reserveCapacity(hist.count + diskJobs.count + memJobs.count)
        for h in hist { byId[h.job_id] = h }
        for d in diskJobs { byId[d.job_id] = d.updatingElapsed(at: now) }
        for m in memJobs { byId[m.job_id] = m.updatingElapsed(at: now) }
        let merged = byId.values.sorted(by: JobRecord.runningFirst)
        return (stats, Array(merged.prefix(max(0, limit))))
    }

    func buildRuntimeAPIDict(port: UInt16) -> [String: Any] {
        let defs = CodexDiscovery.readCodexDefaults(url: configURL)
        let now = Date().timeIntervalSince1970
        stateLock.lock()
        let p = proc
        let pExit = procLastExitCode
        let writersCount = activeWriters.count
        let reqs = mcpRequestsCount
        stateLock.unlock()

        let alive = p?.isRunning == true
        let cPid: Any = alive ? Int(p!.processIdentifier) : NSNull()
        let cState = alive ? "running" : ((pExit != nil && pExit != 0) ? "exited" : "standby")
        return [
            "app_pid": Int(getpid()),
            "app_uptime_sec": max(0, Int(now - appStartedAt)),
            "app_rss_mb": GravdexPaths.ownMemoryMB(),
            "mcp_endpoint": "http://127.0.0.1:\(port)/mcp",
            "mcp_requests_served": reqs,
            "codex_state": cState,
            "codex_pid": cPid,
            "default_model": defs.model,
            "default_effort": defs.reasoningEffort,
            "service_tier": defs.serviceTier,
            "active_writers_count": writersCount,
        ]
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
        let activeThreads = threadChannels.keys.map { ($0, activeWireIDs[$0]) }
        let logs = diagLogs
        let listening = mcpListening
        let reqs = mcpRequestsCount
        stateLock.unlock()

        let live = activeThreads.isEmpty ? [] : bindingStore.activeIDs
        let activeThreadIds = Set(activeThreads.compactMap { tid, wire in
            wire.map { live.contains($0) } == false ? nil : tid
        })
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
            activeThreadIds: activeThreadIds,
            logs: logs
        )
    }

    func doctorReport() -> [String: Any] {
        let exe = CodexDiscovery.findCodexBinary()
        let exeOk = exe != nil
        let defs = CodexDiscovery.readCodexDefaults(url: configURL)
        return [
            "ok": exeOk,
            "brand": GravdexMeta.appName,
            "server_version": GravdexMeta.version,
            "runtime": "pure_swift_native",
            "protocol": "codex app-server --stdio",
            "mcp_endpoint": GravdexMeta.mcpURLString,
            "official_binary": exeOk,
            "codex_exe": exe ?? GravdexL10n.text("未检测到", "Not found"),
            "configured_default_model": defs.model,
            "configured_default_reasoning_effort": defs.reasoningEffort,
            "configured_service_tier": defs.serviceTier,
            "app_pid": Int(getpid()),
            "app_rss_mb": GravdexPaths.ownMemoryMB(),
        ]
    }
}
