// Gravdex — Pure Swift Local Storage, Policy, Bindings, Telemetry & Git Audit

import Darwin
import Foundation

// MARK: - Paths & Atomic IO

enum GravdexPaths {
    static var configDir: URL {
        if let path = ProcessInfo.processInfo.environment["GRAVDEX_CONFIG_DIR"] { return URL(fileURLWithPath: path) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/config", isDirectory: true)
    }
    static var jobsDir: URL {
        if let env = ProcessInfo.processInfo.environment["CODEX_JOBS_DIR"], !env.isEmpty {
            return URL(fileURLWithPath: env, isDirectory: true)
        }
        return configDir.appendingPathComponent("codex-jobs", isDirectory: true)
    }
    static var telemetryFile: URL {
        if let env = ProcessInfo.processInfo.environment["CODEX_TELEMETRY_FILE"], !env.isEmpty {
            return URL(fileURLWithPath: env)
        }
        return configDir.appendingPathComponent("codex-mcp-telemetry.jsonl")
    }
    static var quotaCacheFile: URL {
        configDir.appendingPathComponent("codex-mcp-quota-cache.json")
    }
    static var bindingsFile: URL {
        if let env = ProcessInfo.processInfo.environment["GRAVDEX_BINDINGS_FILE"], !env.isEmpty {
            return URL(fileURLWithPath: env)
        }
        return configDir.appendingPathComponent("gravdex-bindings.json")
    }
    static var agySessionsFile: URL {
        if let env = ProcessInfo.processInfo.environment["GRAVDEX_AGY_SESSIONS_FILE"], !env.isEmpty {
            return URL(fileURLWithPath: env)
        }
        return configDir.appendingPathComponent("gravdex-agy-sessions.json")
    }
    static var messagesFile: URL {
        if let env = ProcessInfo.processInfo.environment["GRAVDEX_MESSAGES_FILE"], !env.isEmpty {
            return URL(fileURLWithPath: env)
        }
        return configDir.appendingPathComponent("gravdex-messages.jsonl")
    }
    static var runtimeCtxFile: URL {
        if let env = ProcessInfo.processInfo.environment["GRAVDEX_RUNTIME_CTX_FILE"], !env.isEmpty {
            return URL(fileURLWithPath: env)
        }
        return configDir.appendingPathComponent("gravdex-runtime-ctx.json")
    }
    static var projectsDir: URL {
        configDir.appendingPathComponent("projects", isDirectory: true)
    }
    static var agyDatabase: URL {
        if let path = ProcessInfo.processInfo.environment["GRAVDEX_AGY_DB_FILE"]?.nonempty { return URL(fileURLWithPath: path) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity/conversation_summaries.db")
    }
    static var annotationsDir: URL {
        if let path = ProcessInfo.processInfo.environment["GRAVDEX_ANNOTATIONS_DIR"]?.nonempty { return URL(fileURLWithPath: path) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity/annotations")
    }
    static var codexConfigToml: URL {
        if let path = ProcessInfo.processInfo.environment["GRAVDEX_CODEX_CONFIG_TOML"] { return URL(fileURLWithPath: path) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/config.toml")
    }

    static func atomicWrite(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(getpid()).\(UUID().uuidString.prefix(6)).tmp")
        defer { try? fm.removeItem(at: tmp) }
        try data.write(to: tmp)
        let fd = open(tmp.path, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard fsync(fd) == 0, rename(tmp.path, url.path) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
    }

    static func atomicWriteJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(value)
        try atomicWrite(data, to: url)
    }

    static func pidIsAlive(_ pid: Int32) -> Bool {
        guard pid > 1 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    static func ownMemoryMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        if kerr == KERN_SUCCESS {
            return round((Double(info.resident_size) / (1024.0 * 1024.0)) * 10.0) / 10.0
        }
        return 0
    }

    static func processRssMB(_ pid: Int32) -> Double? {
        guard pid > 0 else { return nil }
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size else { return nil }
        return Double(info.pti_resident_size) / 1048576
    }
}

// MARK: - Codex Discovery & ~/.codex/config.toml Reader

enum CodexDiscovery {
    private static let lock = NSLock()
    private static var binary: (time: Double, value: String?)?
    private static var defaults: (url: URL, stamp: FileStamp?, value: CodexDefaults)?

    static func findCodexBinary() -> String? {
        lock.withLock {
            let now = ProcessInfo.processInfo.systemUptime
            if let binary, now - binary.time < 60 { return binary.value }
            let found = discoverBinary()
            binary = (now, found)
            return found
        }
    }

    private static func discoverBinary() -> String? {
        if let env = ProcessInfo.processInfo.environment["CODEX_BIN"]?.trimmingCharacters(in: .whitespaces),
           !env.isEmpty, FileManager.default.isExecutableFile(atPath: env) {
            return env
        }
        let candidates = [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/codex").path,
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        // Fallback: search PATH
        let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for dir in pathEnv.split(separator: ":") {
            let p = "\(dir)/codex"
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    static func readCodexDefaults(url: URL = GravdexPaths.codexConfigToml) -> CodexDefaults {
        lock.lock()
        defer { lock.unlock() }
        let stamp = FileStamp(url)
        if let defaults, defaults.url == url && defaults.stamp == stamp { return defaults.value }
        var defs = CodexDefaults()
        defer { defaults = (url, stamp, defs) }
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else {
            return defs
        }
        var inTable = false
        for rawLine in raw.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("[") {
                inTable = true
                continue
            }
            if inTable { continue }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            var val = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            var quote: Character?
            var escaped = false
            for index in val.indices {
                let char = val[index]
                if escaped { escaped = false; continue }
                if quote == "\"" && char == "\\" { escaped = true; continue }
                if let current = quote {
                    if char == current { quote = nil }
                } else if char == "\"" || char == "'" {
                    quote = char
                } else if char == "#" {
                    val = val[..<index].trimmingCharacters(in: .whitespaces)
                    break
                }
            }
            if val.hasPrefix("\""), val.hasSuffix("\""), val.count >= 2 {
                val = String(val.dropFirst().dropLast())
            } else if val.hasPrefix("'"), val.hasSuffix("'"), val.count >= 2 {
                val = String(val.dropFirst().dropLast())
            }
            switch key {
            case "model": if !val.isEmpty { defs.model = val }
            case "model_reasoning_effort": if !val.isEmpty { defs.reasoningEffort = val }
            case "service_tier": if !val.isEmpty { defs.serviceTier = val }
            default: break
            }
        }
        return defs
    }
}

// MARK: - Workspace Policy Loader

enum PolicyEngine {
    static func loadPolicy(cwd: String?, globalURL: URL = GravdexPaths.configDir.appendingPathComponent("codex-mcp-policy.json")) throws -> WorkspacePolicy? {
        func read(_ url: URL) throws -> [String: Any]? {
            do {
                let data = try Data(contentsOf: url)
                _ = try JSONDecoder().decode(WorkspacePolicy.self, from: data)
                return try JSONSerialization.jsonObject(with: data) as? [String: Any]
            } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
                return nil
            }
        }
        var merged = try read(globalURL) ?? [:]
        if merged["use_gravdex_bindings"] as? Bool == false { merged.removeValue(forKey: "use_gravdex_bindings") }
        if let cwd, !cwd.isEmpty {
            var dir = URL(fileURLWithPath: GravdexFmt.normPath(cwd))
            while true {
                if let local = try read(dir.appendingPathComponent(".codex-mcp-policy.json")) {
                    merged.merge(local) { _, new in new }
                    break
                }
                if dir.path == "/" || FileManager.default.fileExists(atPath: dir.appendingPathComponent(".git").path) { break }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path || parent.path.isEmpty { break }
                dir = parent
            }
        }
        return try JSONDecoder().decode(WorkspacePolicy.self, from: JSONSerialization.data(withJSONObject: merged))
    }

    static func apply(
        cwd: String?,
        model: String?,
        effort: String?,
        sandbox: String,
        threadId: String?,
        globalURL: URL = GravdexPaths.configDir.appendingPathComponent("codex-mcp-policy.json")
    ) throws -> (model: String?, effort: String?, threadId: String?, preventConcurrent: Bool) {
        try apply(policy: loadPolicy(cwd: cwd, globalURL: globalURL), model: model, effort: effort, sandbox: sandbox, threadId: threadId)
    }

    static func apply(policy: WorkspacePolicy?, model: String?, effort: String?, sandbox: String, threadId: String?)
        throws -> (model: String?, effort: String?, threadId: String?, preventConcurrent: Bool) {
        guard let pol = policy else {
            return (model, effort, threadId, true)
        }
        if pol.codex_disabled == true {
            throw NSError(domain: "GravdexPolicy", code: 403, userInfo: [
                NSLocalizedDescriptionKey: "Policy violation: Codex collaboration is disabled for this workspace (.codex-mcp-policy.json).",
            ])
        }
        if let allowed = pol.allow_sandbox, !allowed.isEmpty, !allowed.contains(sandbox) {
            throw NSError(domain: "GravdexPolicy", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "Policy violation: sandbox '\(sandbox)' is not allowed (allowed: \(allowed.joined(separator: ", "))).",
            ])
        }
        var effThread = threadId?.trimmingCharacters(in: .whitespaces)
        if effThread?.isEmpty == true { effThread = nil }
        if pol.use_gravdex_bindings != true, let pinned = pol.pinned_thread_id?.trimmingCharacters(in: .whitespaces), !pinned.isEmpty {
            if effThread == nil {
                effThread = pinned
            } else if pol.enforce_pinned_thread == true, effThread != pinned {
                throw NSError(domain: "GravdexPolicy", code: 400, userInfo: [
                    NSLocalizedDescriptionKey: "Policy violation: workspace pins thread_id '\(pinned)', refusing '\(effThread!)'.",
                ])
            }
        }
        let effModel = (model?.isEmpty == false ? model : nil) ?? (pol.default_model?.isEmpty == false ? pol.default_model : nil)
        let effEffort = (effort?.isEmpty == false ? effort : nil) ?? (pol.default_reasoning_effort?.isEmpty == false ? pol.default_reasoning_effort : nil)
        return (effModel, effEffort, effThread, pol.prevent_concurrent_writers ?? true)
    }
}

// MARK: - Git Audit Helper

enum GitAudit {
    static func runGit(_ args: [String], cwd: String, timeout: TimeInterval = 10) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: cwd)
        let outPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            let timer = DispatchWorkItem {
                guard p.isRunning else { return }
                p.terminate()
                Thread.sleep(forTimeInterval: 0.2)
                if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
            defer { timer.cancel() }
            // A descendant may keep stdout open even after git exits.
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            let fd = outPipe.fileHandleForReading.fileDescriptor
            var readable = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            var bytes = [UInt8](repeating: 0, count: 32768)
            var data = Data()
            var eof = false
            while true {
                let ms = Int32(max(0, min(Double(Int32.max), (deadline - ProcessInfo.processInfo.systemUptime) * 1000)))
                if ms == 0 { break }
                let ready = poll(&readable, 1, ms)
                if ready < 0 && errno == EINTR { continue }
                guard ready > 0 else { break }
                let n = Darwin.read(fd, &bytes, bytes.count)
                if n < 0 && errno == EINTR { continue }
                if n == 0 { eof = true; break }
                guard n > 0 else { break }
                data.append(contentsOf: bytes.prefix(n))
            }
            try? outPipe.fileHandleForReading.close()
            p.waitUntilExit()
            guard eof else { return (1, "") }
            return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
        } catch {
            return (1, "")
        }
    }

    static func snapshotStatus(cwd: String) -> [String: (status: String, mtime: TimeInterval, size: Int64)]? {
        let (rcRoot, root) = runGit(["rev-parse", "--show-toplevel"], cwd: cwd)
        guard rcRoot == 0 else { return nil }
        let cwd = String(root.dropLast())
        let (rc, out) = runGit(["status", "--porcelain=v1", "-uall", "-z"], cwd: cwd)
        guard rc == 0 else { return nil }
        var map: [String: (String, TimeInterval, Int64)] = [:]
        let fm = FileManager.default
        var entries = out.split(separator: "\0").makeIterator()
        while let line = entries.next() {
            guard line.utf8.count > 3 else { continue }
            let st = String(line.prefix(2)).trimmingCharacters(in: .whitespaces)
            let rel = String(decoding: line.utf8.dropFirst(3), as: UTF8.self)
            if st.contains("R") || st.contains("C") { _ = entries.next() }
            let full = URL(fileURLWithPath: cwd).appendingPathComponent(rel).path
            var mtime: TimeInterval = 0
            var size: Int64 = 0
            if let attrs = try? fm.attributesOfItem(atPath: full) {
                mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            }
            map[rel] = (st.isEmpty ? "M" : st, mtime, size)
        }
        return map
    }

    static func computeDelta(cwd: String, before: [String: (status: String, mtime: TimeInterval, size: Int64)]?) -> ([ChangedFile], String) {
        guard let before = before, let after = snapshotStatus(cwd: cwd) else {
            return ([], "")
        }
        var changed: [ChangedFile] = []
        for (path, cur) in after {
            if let prev = before[path] {
                if prev.status != cur.status || prev.mtime != cur.mtime || prev.size != cur.size {
                    changed.append(ChangedFile(path: path, status: cur.status))
                }
            } else {
                changed.append(ChangedFile(path: path, status: cur.status))
            }
        }
        let (code, root) = runGit(["rev-parse", "--show-toplevel"], cwd: cwd)
        guard code == 0 else { return ([], "") }
        let base = String(root.dropLast())
        for (path, _) in before where after[path] == nil {
            changed.append(ChangedFile(path: path, status: FileManager.default.fileExists(atPath: URL(fileURLWithPath: base).appendingPathComponent(path).path) ? "reverted_or_committed" : "D"))
        }
        changed.sort { $0.path < $1.path }
        guard !changed.isEmpty else { return ([], "") }
        let (rcDiff, diffOut) = runGit(["--literal-pathspecs", "diff", "--stat", "--no-color", "--"] + changed.map(\.path), cwd: base)
        let stat = rcDiff == 0 ? diffOut.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        return (changed, stat)
    }
}

// MARK: - Job File Store (compatible with --wait <job_id>)

final class JobFileStore {
    let dir: URL
    private let lock = NSLock()

    private var terminalCache: [String: (FileStamp, JobRecord)] = [:]
    private let pruneQueue = DispatchQueue(label: "Gravdex.prune", qos: .utility)

    init(dir: URL = GravdexPaths.jobsDir) {
        self.dir = dir
    }

    static func validID(_ id: String) -> Bool {
        (1...64).contains(id.utf8.count) && id.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    func jobURL(_ jobId: String) throws -> URL {
        guard Self.validID(jobId) else { throw POSIXError(.EINVAL) }
        return dir.appendingPathComponent("\(jobId).json")
    }

    func writeJob(_ job: JobRecord) {
        lock.lock()
        defer { lock.unlock() }
        try? GravdexPaths.atomicWriteJSON(job, to: jobURL(job.job_id))
    }

    func readJob(_ jobId: String, checkOrphan: Bool = true) -> JobRecord? {
        lock.lock()
        defer { lock.unlock() }
        guard let url = try? jobURL(jobId), let stamp = FileStamp(url) else {
            terminalCache.removeValue(forKey: jobId)
            return nil
        }
        if let cached = terminalCache[jobId], cached.0 == stamp { return cached.1 }
        guard let data = try? Data(contentsOf: url),
              var job = try? JSONDecoder().decode(JobRecord.self, from: data) else {
            return nil
        }
        if checkOrphan, job.status == "running", job.server_pid > 1, !GravdexPaths.pidIsAlive(Int32(clamping: job.server_pid)) {
            job.status = "orphaned"
            job.phase = "failed"
            job.error = "Gravdex process (pid \(job.server_pid)) exited before job finished."
            job.progress_note = "Server exited"
            try? GravdexPaths.atomicWriteJSON(job, to: jobURL(jobId))
        }
        if job.isTerminal { terminalCache[jobId] = (stamp, job) }
        return job
    }

    func listJobs(limit: Int = 60) -> [JobRecord] {
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else {
            return []
        }
        var items: [JobRecord] = []
        for f in files where f.pathExtension == "json" && !f.lastPathComponent.hasPrefix(".") {
            let jid = f.deletingPathExtension().lastPathComponent
            if let j = readJob(jid, checkOrphan: true) {
                items.append(j)
            }
        }
        items.sort { $0.started_at_ts > $1.started_at_ts }
        return Array(items.prefix(max(0, limit)))
    }

    func pruneOld(maxKeep: Int = 150) {
        pruneQueue.async {
            let fm = FileManager.default
            guard let files = try? fm.contentsOfDirectory(at: self.dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
            let ordered = files.filter { $0.pathExtension == "json" }.map {
                ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
            }.sorted { $0.1 > $1.1 }
            for (url, _) in ordered.dropFirst(max(0, maxKeep)) {
                let id = url.deletingPathExtension().lastPathComponent
                if self.readJob(id)?.isTerminal == true {
                    try? fm.removeItem(at: url)
                    self.lock.withLock { _ = self.terminalCache.removeValue(forKey: id) }
                }
            }
            for file in files where file.lastPathComponent.hasSuffix(".events.jsonl") {
                let job = file.deletingPathExtension().deletingPathExtension().appendingPathExtension("json")
                if !fm.fileExists(atPath: job.path) { try? fm.removeItem(at: file) }
            }
        }
    }
}

// MARK: - Telemetry JSONL Store (reads existing ~/.gemini/config/codex-mcp-telemetry.jsonl!)

final class TelemetryStore {
    let fileURL: URL
    private let lock = NSLock()

    init(fileURL: URL = GravdexPaths.telemetryFile) {
        self.fileURL = fileURL
    }

    func appendRecord(
        tool: String,
        status: String,
        model: String,
        effort: String,
        serviceTier: String? = nil,
        sandbox: String,
        cwd: String,
        threadId: String?,
        jobId: String?,
        durationMs: Int,
        tokenUsage: TokenUsage?,
        promptPreview: String,
        summaryPreview: String,
        steps: [JobStep],
        changedFiles: [ChangedFile],
        diffStat: String,
        error: String?
    ) {
        let now = GravdexFmt.nowISO()
        var rec: [String: Any] = [
            "call_id": UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased(),
            "timestamp": now,
            "date": GravdexFmt.todayString(),
            "tool": tool,
            "status": status,
            "model": model,
            "reasoning_effort": effort,
            "sandbox": sandbox,
            "effective_sandbox": sandbox == "read-only" ? "read-only" : "danger-full-access",
            "cwd": cwd,
            "duration_ms": durationMs,
            "prompt_preview": String(promptPreview.prefix(240)),
            "summary_preview": String(summaryPreview.prefix(360)),
            "steps": steps.map { $0.toDict() },
            "changed_files": changedFiles.map { $0.toDict() },
            "diff_stat": diffStat,
        ]
        if let tid = threadId { rec["thread_id"] = tid }
        if let tier = serviceTier { rec["service_tier"] = tier }
        if let jid = jobId { rec["job_id"] = jid }
        if let tok = tokenUsage { rec["token_usage"] = tok.toDict() }
        if let err = error { rec["error"] = err }

        guard let data = try? JSONSerialization.data(withJSONObject: rec) else { return }
        lock.withLock { try? records.append(data, to: fileURL, maximum: 2000) }
    }

    private let records = LineCache<[String: Any]> { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    private var cached: (stamp: FileStamp?, day: String, limit: Int, stats: TelemetryStats, history: [JobRecord])?

    func clear() -> Int {
        lock.withLock {
            (try? GravdexPaths.withFileLock(url: fileURL) {
                let count = try records.read(fileURL).count
                try? FileManager.default.removeItem(at: fileURL)
                cached = nil
                return count
            }) ?? 0
        }
    }

    func computeStatsAndHistory(limit: Int = 60) -> (TelemetryStats, [JobRecord]) {
        lock.lock()
        defer { lock.unlock() }
        let stamp = FileStamp(fileURL)
        let now = Date()
        let today = GravdexFmt.todayString(now)
        if let cached, cached.stamp == stamp, cached.day == today, cached.limit == limit { return (cached.stats, cached.history) }
        let raw = stamp == nil ? [] : (try? GravdexPaths.withFileLock(url: fileURL) { try records.read(fileURL) }) ?? []

        var stats = TelemetryStats()
        var durations: [Int] = []
        var modelMap: [String: (calls: Int, tokens: Int, efforts: [String: Int])] = [:]

        // Build last 7 calendar days
        let cal = Calendar(identifier: .gregorian)
        let dfDate = DateFormatter()
        dfDate.locale = Locale(identifier: "en_US_POSIX")
        dfDate.calendar = cal
        dfDate.dateFormat = "yyyy-MM-dd"
        let dfShort = DateFormatter()
        dfShort.locale = Locale(identifier: "en_US_POSIX")
        dfShort.calendar = cal
        dfShort.dateFormat = "MM-dd"
        var dayKeys: [String] = []
        var dayLabels: [String: String] = [:]
        var dayBuckets: [String: (calls: Int, tokens: Int, failed: Int)] = [:]
        for offset in stride(from: -6, through: 0, by: 1) {
            if let d = cal.date(byAdding: .day, value: offset, to: now) {
                let k = dfDate.string(from: d)
                dayKeys.append(k)
                dayLabels[k] = dfShort.string(from: d)
                dayBuckets[k] = (0, 0, 0)
            }
        }

        func add(_ lhs: Int, _ rhs: Int) -> Int {
            let (sum, overflow) = lhs.addingReportingOverflow(rhs)
            return overflow ? Int.max : sum
        }
        for r in raw {
            stats.totalCalls += 1
            let st = (r["status"] as? String) ?? "completed"
            if st == "completed" { stats.successCount += 1 } else { stats.failedCount += 1 }
            let dateStr = (r["date"] as? String) ?? String(((r["timestamp"] as? String) ?? "").prefix(10))
            if dateStr == today { stats.todayCalls += 1 }
            let dur = (r["duration_ms"] as? Int) ?? 0
            if dur > 0 { durations.append(dur) }

            let tok = TokenUsage.fromAny(r["token_usage"])
            let totTok = tok?.total_tokens ?? 0
            stats.totalTokens = add(stats.totalTokens, totTok)
            stats.inputTokens = add(stats.inputTokens, tok?.input_tokens ?? 0)
            stats.cachedInputTokens = add(stats.cachedInputTokens, tok?.cached_input_tokens ?? 0)
            stats.outputTokens = add(stats.outputTokens, tok?.output_tokens ?? 0)
            stats.reasoningOutputTokens = add(stats.reasoningOutputTokens, tok?.reasoning_output_tokens ?? 0)

            if var bucket = dayBuckets[dateStr] {
                bucket.calls += 1
                bucket.tokens = add(bucket.tokens, totTok)
                if st != "completed" { bucket.failed += 1 }
                dayBuckets[dateStr] = bucket
            }

            let m = ((r["model"] as? String) ?? "unknown").trimmingCharacters(in: .whitespaces)
            let mKey = m.isEmpty ? "unknown" : m
            let eff = (r["reasoning_effort"] as? String) ?? ""
            var mb = modelMap[mKey] ?? (0, 0, [:])
            mb.calls += 1
            mb.tokens = add(mb.tokens, totTok)
            if !eff.isEmpty { mb.efforts[eff, default: 0] += 1 }
            modelMap[mKey] = mb
        }

        if !durations.isEmpty {
            let sum = durations.reduce(0, add)
            stats.avgDurationMs = sum / durations.count
            let sorted = durations.sorted()
            let p95Idx = min(sorted.count - 1, max(0, Int(ceil(Double(sorted.count) * 0.95)) - 1))
            stats.p95DurationMs = sorted[p95Idx]
        }
        if stats.inputTokens > 0 {
            stats.cacheHitRate = Double(stats.cachedInputTokens) / Double(stats.inputTokens)
        }
        stats.daily7d = dayKeys.map { k in
            let b = dayBuckets[k] ?? (0, 0, 0)
            return DailyTrendItem(date: k, label: dayLabels[k] ?? k, calls: b.calls, tokens: b.tokens, failed: b.failed)
        }
        stats.byModel = modelMap.map { k, v in
            ModelBucket(model: k, calls: v.calls, totalTokens: v.tokens, efforts: v.efforts)
        }.sorted { $0.calls > $1.calls }

        var hist: [JobRecord] = []
        for r in raw.reversed().prefix(max(0, limit)) {
            let jid = (r["job_id"] as? String) ?? (r["call_id"] as? String) ?? GravdexFmt.stableID((try? JSONSerialization.data(withJSONObject: r, options: [.sortedKeys])) ?? Data())
            let tsIso = (r["timestamp"] as? String) ?? ""
            let tsEpoch = GravdexFmt.parseISO(tsIso)?.timeIntervalSince1970 ?? 0
            let stepsArr: [JobStep] = ((r["steps"] as? [[String: Any]]) ?? []).enumerated().map { index, step in
                JobStep(step_id: step["step_id"] as? String ?? "\(jid)-\(index)", ts: step["ts"] as? String ?? "",
                        kind: step["kind"] as? String ?? "step", label: step["label"] as? String ?? "")
            }
            let filesArr: [ChangedFile] = ((r["changed_files"] as? [[String: Any]]) ?? []).map {
                ChangedFile(path: ($0["path"] as? String) ?? "", status: ($0["status"] as? String) ?? "M")
            }
            let summary = (r["summary_preview"] as? String) ?? ""
            let prompt = (r["prompt_preview"] as? String) ?? ""
            let st = (r["status"] as? String) ?? "completed"
            hist.append(
                JobRecord(
                    job_id: jid,
                    status: st,
                    phase: st == "completed" ? "completed" : "failed",
                    cwd: (r["cwd"] as? String) ?? "",
                    sandbox: (r["sandbox"] as? String) ?? "",
                    effective_sandbox: r["effective_sandbox"] as? String,
                    model: (r["model"] as? String) ?? "unknown",
                    reasoning_effort: (r["reasoning_effort"] as? String) ?? "",
                    service_tier: r["service_tier"] as? String,
                    thread_id: r["thread_id"] as? String,
                    turn_id: nil,
                    prompt_preview: prompt,
                    progress_note: summary.isEmpty ? prompt : summary,
                    summary_text: summary,
                    started_at_ts: tsEpoch,
                    started_at_iso: tsIso,
                    updated_at_ts: tsEpoch,
                    elapsed_ms: (r["duration_ms"] as? Int) ?? 0,
                    server_pid: 0,
                    steps: stepsArr,
                    changed_files: filesArr,
                    diff_stat: (r["diff_stat"] as? String) ?? "",
                    token_usage: TokenUsage.fromAny(r["token_usage"]),
                    error: r["error"] as? String,
                    wait_command: "",
                    live_url: GravdexMeta.baseURLString,
                    from_telemetry: true
                )
            )
        }
        cached = (stamp, today, limit, stats, hist)
        return (stats, hist)
    }
}

// MARK: - Session Bindings & Bidirectional Bridge Store

final class BindingStore {
    private let lock = NSLock()
    let bindingsURL: URL
    let agySessionsURL: URL
    let messagesURL: URL
    let runtimeCtxURL: URL
    let projectsDir: URL
    private let sessionsPath: String
    private let catalog: AgyCatalog
    private let syncEnabled: Bool
    private let languageProvider: () -> AppLanguage

    private func t(_ zh: String, _ en: String) -> String {
        GravdexL10n.text(zh, en, lang: languageProvider())
    }

    init(
        bindingsURL: URL = GravdexPaths.bindingsFile,
        agySessionsURL: URL = GravdexPaths.agySessionsFile,
        messagesURL: URL = GravdexPaths.messagesFile,
        runtimeCtxURL: URL = GravdexPaths.runtimeCtxFile,
        projectsDir: URL = GravdexPaths.projectsDir,
        databaseURL: URL = GravdexPaths.agyDatabase,
        annotationsDir: URL = GravdexPaths.annotationsDir,
        syncEnabled: Bool = true,
        languageProvider: @escaping () -> AppLanguage = { GravdexL10n.current }
    ) {
        self.bindingsURL = bindingsURL
        self.agySessionsURL = agySessionsURL
        sessionsPath = agySessionsURL.path
        self.messagesURL = messagesURL
        self.runtimeCtxURL = runtimeCtxURL
        self.projectsDir = projectsDir
        self.syncEnabled = syncEnabled
        self.languageProvider = languageProvider
        projectIndex = StampedDirectory(projectsDir, extension: "json")
        catalog = AgyCatalog(database: databaseURL, annotations: annotationsDir)
    }

    func loadDocument() -> BindingsDocument {
        lock.lock()
        defer { lock.unlock() }
        return (try? loadDocLocked()) ?? BindingsDocument()
    }

    private var cachedDoc: (FileStamp, BindingsDocument)?

    private func loadDocLocked() throws -> BindingsDocument {
        let stamp = FileStamp(bindingsURL)
        if let cachedDoc, cachedDoc.0 == stamp { return cachedDoc.1 }
        do {
            let doc = try JSONDecoder().decode(BindingsDocument.self, from: Data(contentsOf: bindingsURL))
            if let stamp { cachedDoc = (stamp, doc) }
            return doc
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return BindingsDocument()
        } catch {
            NSLog("Gravdex: failed to load bindings: %@", error.localizedDescription)
            throw error
        }
    }

    private func editDocument<T>(projects: ((BindingsDocument) -> [String])? = nil,
                                 didSync: ((String, GeminiSyncOutcome) -> Void)? = nil,
                                 _ changes: (inout BindingsDocument) throws -> T) throws -> T {
        try GravdexPaths.withFileLock(url: bindingsURL) {
            var doc = try loadDocLocked()
            let previous = projects?(doc) ?? []
            let result = try changes(&doc)
            doc.updated_at = GravdexFmt.nowISO()
            try GravdexPaths.atomicWriteJSON(doc, to: bindingsURL)
            var failed: [String] = []
            for cwd in Set(previous + (projects?(doc) ?? [])) {
                let outcome = syncEnabled ? GeminiSync.syncProject(cwd: cwd, bindings: doc.bindings,
                    disabledConversations: Set(doc.disabled_conversations)) : .skipped
                didSync?(cwd, outcome)
                if syncEnabled && outcome == .skipped && GravdexFmt.isProjectDirectory(cwd) { failed.append(cwd) }
            }
            if didSync == nil && !failed.isEmpty {
                throw NSError(domain: "GravdexGeminiSync", code: 500, userInfo: [NSLocalizedDescriptionKey:
                    t("连线变更已保存，但未能同步 GEMINI.md：" + failed.joined(separator: "、"),
                      "Wire saved, but failed to sync GEMINI.md: " + failed.joined(separator: ", "))])
            }
            return result
        }
    }

    func upsertBinding(
        agyId: String,
        agyTitle: String,
        codexId: String,
        codexTitle: String,
        cwd: String,
        model: String?,
        effort: String?,
        enabled: Bool = true, codexCwd: String? = nil, serviceTier: String? = nil
    ) throws -> SessionBinding {
        guard !agyId.isEmpty, !codexId.isEmpty, GravdexFmt.isProjectDirectory(cwd) else {
            throw Self.denied(t("请选择有效的项目目录和会话。", "Select a valid project directory and session."))
        }
        if let codexCwd, !GravdexFmt.isProjectDirectory(codexCwd) || GravdexFmt.normPath(cwd) != GravdexFmt.normPath(codexCwd) {
            throw Self.denied(t(
                "仅支持同项目连线：Antigravity 属于「\(cwd)」，Codex 属于「\(codexCwd)」。请选择同项目会话或点击「+ 新建」。",
                "Same-project wiring only: Antigravity is in \"\(cwd)\" while Codex is in \"\(codexCwd)\". Pick a thread in the same project or click \"+ New\"."
            ))
        }
        let source = catalog.snapshot()
        guard !source.excluded.contains(agyId), source.notes[agyId]?.archived != true else {
            throw Self.denied(t("仅支持未归档的项目级主会话。", "Only active, non-archived top-level project sessions can be wired."))
        }
        if let row = source.rows.first(where: { $0["id"] as? String == agyId }) ?? sessionRows().first(where: { $0["id"] as? String == agyId }) {
            let pid = row["project_id"] as? String ?? ""
            guard !["outside-of-project", "default-cli-project"].contains(pid) else {
                throw Self.denied(t("仅支持项目级会话连线。", "Only project-scoped sessions can be wired."))
            }
            let workspace = (row["workspace_paths"] as? [String])?.first(where: GravdexFmt.isProjectDirectory) ?? (row["workspace_path"] as? String)?.nonempty ?? loadProjects()[pid]?.path.nonempty
            if let workspace, GravdexFmt.normPath(workspace) != GravdexFmt.normPath(cwd) {
                throw Self.denied(t(
                    "仅支持同项目连线：Antigravity 当前属于「\(workspace)」，所选目录为「\(cwd)」。请刷新后重新选择。",
                    "Same-project wiring only: Antigravity belongs to \"\(workspace)\", not \"\(cwd)\". Refresh and try again."
                ))
            }
        }
        lock.lock()
        defer { lock.unlock() }
        return try editDocument(projects: { $0.bindings.filter { $0.agy_conversation_id == agyId }.map(\.cwd) }) { doc in
            if let existing = doc.bindings.first(where: { $0.agy_conversation_id == agyId && $0.codex_thread_id != codexId }) {
                throw Self.denied(t(
                    "仅支持 1 对 1 连线：左侧「\(existing.agy_title)」已连线至「\(existing.codex_title)」，请先断开旧连线。",
                    "1-to-1 wiring only: \"\(existing.agy_title)\" is already wired to \"\(existing.codex_title)\". Disconnect it first."
                ))
            }
            if let existing = doc.bindings.first(where: { $0.codex_thread_id == codexId && $0.agy_conversation_id != agyId }) {
                throw Self.denied(t(
                    "仅支持 1 对 1 连线：右侧 Codex「\(existing.codex_title)」已被「\(existing.agy_title)」占用，请先断开旧连线。",
                    "1-to-1 wiring only: Codex thread \"\(existing.codex_title)\" is already occupied by \"\(existing.agy_title)\". Disconnect it first."
                ))
            }
            if codexCwd == nil, let other = doc.bindings.first(where: { $0.codex_thread_id == codexId && GravdexFmt.normPath($0.cwd) != GravdexFmt.normPath(cwd) }) {
                throw Self.denied(t(
                    "仅支持同项目连线，Codex 会话已属于「\(other.cwd)」。",
                    "Same-project wiring only: Codex thread belongs to \"\(other.cwd)\"."
                ))
            }
            let normCwd = GravdexFmt.normPath(cwd)
            let now = GravdexFmt.nowISO()
            var result: SessionBinding
            if let idx = doc.bindings.firstIndex(where: { $0.agy_conversation_id == agyId }) {
                var b = doc.bindings[idx]
                if !agyTitle.isEmpty { b.agy_title = agyTitle }
                if !codexTitle.isEmpty { b.codex_title = codexTitle }
                if !normCwd.isEmpty { b.cwd = normCwd }
                if let m = model { b.model = m.isEmpty ? nil : m }
                if let e = effort { b.reasoning_effort = e.isEmpty ? nil : e }
                if let tier = serviceTier { b.service_tier = tier.isEmpty ? nil : tier }
                b.enabled = enabled
                b.updated_at = now
                doc.bindings[idx] = b
                result = b
            } else {
                result = SessionBinding(
                    id: "wire-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased())",
                    agy_conversation_id: agyId,
                    agy_title: agyTitle.isEmpty ? String(agyId.prefix(8)) : agyTitle,
                    codex_thread_id: codexId,
                    codex_title: codexTitle.isEmpty ? String(codexId.prefix(8)) : codexTitle,
                    cwd: normCwd,
                    model: model?.isEmpty == true ? nil : model,
                    reasoning_effort: effort?.isEmpty == true ? nil : effort,
                    service_tier: serviceTier?.isEmpty == true ? nil : serviceTier,
                    enabled: enabled,
                    created_at: now,
                    updated_at: now,
                    last_activity_at: nil,
                    message_count: 0
                )
                doc.bindings.insert(result, at: 0)
            }
            if enabled {
                doc.disabled_conversations.removeAll { $0 == agyId }
            }
            return result
        }
    }

    func deleteBinding(id: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try editDocument(projects: { $0.bindings.filter { $0.id == id }.map(\.cwd) }) { doc in
            doc.bindings.removeAll { $0.id == id }
        }
    }

    func setConversationDisabled(agyId: String, disabled: Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        try editDocument(projects: { $0.bindings.filter { $0.agy_conversation_id == agyId }.map(\.cwd) }) { doc in
            if disabled {
                if !doc.disabled_conversations.contains(agyId) {
                    doc.disabled_conversations.append(agyId)
                }
            } else {
                doc.disabled_conversations.removeAll { $0 == agyId }
            }
            for i in doc.bindings.indices where doc.bindings[i].agy_conversation_id == agyId {
                doc.bindings[i].enabled = !disabled
                doc.bindings[i].updated_at = GravdexFmt.nowISO()
            }
        }
    }

    private var syncCache: [String: (FileStamp?, [SessionBinding], Bool)] = [:]

    func syncedProjects(_ doc: BindingsDocument) -> Set<String> {
        let active = doc.bindings.filter { $0.enabled && !doc.disabled_conversations.contains($0.agy_conversation_id) }
        let groups = Dictionary(grouping: active, by: \.cwd)
        return lock.withLock {
            syncCache = syncCache.filter { groups[$0.key] != nil }
            return Set(groups.compactMap { path, wires in
                let url = URL(fileURLWithPath: path).appendingPathComponent("GEMINI.md")
                let stamp = FileStamp(url)
                if let cached = syncCache[path], cached.0 == stamp && cached.1 == wires { return cached.2 ? path : nil }
                let ok = GeminiSync.isCurrent(file: url, active: wires)
                syncCache[path] = (stamp, wires, ok)
                return ok ? path : nil
            })
        }
    }

    func syncBinding(id: String) throws -> GeminiSyncOutcome {
        try lock.withLock {
            try GravdexPaths.withFileLock(url: bindingsURL) {
                let doc = try loadDocLocked()
                guard let wire = doc.bindings.first(where: { $0.id == id }) else { throw Self.denied(t("连线已断开。", "Wire is disconnected.")) }
                guard syncEnabled, wire.enabled, !doc.disabled_conversations.contains(wire.agy_conversation_id) else { return .skipped }
                return GeminiSync.syncProject(cwd: wire.cwd, bindings: doc.bindings, disabledConversations: Set(doc.disabled_conversations))
            }
        }
    }

    func updateBindingConfig(id: String, model: String?, effort: String?, serviceTier: String?) throws -> (SessionBinding, GeminiSyncOutcome) {
        try lock.withLock {
            var outcome = GeminiSyncOutcome.skipped
            let wire = try editDocument(projects: { $0.bindings.filter { $0.id == id }.map(\.cwd) },
                                        didSync: { _, state in outcome = state }) { doc in
                guard let i = doc.bindings.firstIndex(where: { $0.id == id }) else { throw Self.denied(t("连线已断开。", "Wire is disconnected.")) }
                doc.bindings[i].model = model?.isEmpty == false ? model : nil
                doc.bindings[i].reasoning_effort = effort?.isEmpty == false ? effort : nil
                doc.bindings[i].service_tier = serviceTier?.isEmpty == false ? serviceTier : nil
                doc.bindings[i].updated_at = GravdexFmt.nowISO()
                return doc.bindings[i]
            }
            return (wire, outcome)
        }
    }

    private static func denied(_ reason: String) -> NSError {
        NSError(domain: "GravdexBinding", code: 403, userInfo: [NSLocalizedDescriptionKey: "Gravdex: " + reason])
    }

    private func inferRecentAgyId(forCwd normCwd: String) -> String? {
        guard !normCwd.isEmpty,
              let data = try? Data(contentsOf: runtimeCtxURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let byCwd = obj["by_cwd"] as? [String: Any],
              let entry = byCwd[normCwd] as? [String: Any],
              let cid = entry["conversation_id"] as? String else {
            return nil
        }
        let ts = (entry["updated_at_ts"] as? Double) ?? 0
        if ts <= 0 || (Date().timeIntervalSince1970 - ts) > 300 { return nil }
        return cid.isEmpty ? nil : cid
    }

    func resolveBinding(agyId: String? = nil, cwd: String? = nil, requireWire: Bool = true) throws -> SessionBinding? {
        let doc = try lock.withLock { try loadDocLocked() }
        let norm = GravdexFmt.normPath(cwd ?? "")
        if !norm.isEmpty && doc.disabled_workspaces.map(GravdexFmt.normPath).contains(norm) {
            throw Self.denied(t("工作区 '\(norm)' 已关闭 Codex 协作。", "Codex collaboration is disabled for workspace '\(norm)'."))
        }
        let effAgy = (agyId?.isEmpty == false ? agyId : nil) ?? inferRecentAgyId(forCwd: norm)
        if let cid = effAgy {
            if doc.disabled_conversations.contains(cid) {
                throw Self.denied(t("此 Antigravity 会话已关闭 Codex 协作，如需恢复请在 Gravdex 中开启。", "Codex collaboration is disabled for this Antigravity session. Re-enable it in Gravdex."))
            }
            if let wire = doc.bindings.first(where: { $0.agy_conversation_id == cid }) {
                if !wire.enabled {
                    throw Self.denied(t("会话连线「\(wire.agy_title) → \(wire.codex_title)」已暂停。", "Wire \"\(wire.agy_title) → \(wire.codex_title)\" is paused."))
                }
                guard GravdexFmt.isProjectDirectory(wire.cwd), !wire.codex_thread_id.isEmpty,
                      norm.isEmpty || GravdexFmt.normPath(wire.cwd) == norm else {
                    if requireWire { throw Self.denied(t("禁止跨项目调用 Codex，或连线项目目录已失效。", "Cross-project Codex call denied, or wired project directory no longer exists.")) }
                    return nil
                }
                if doc.disabled_workspaces.map(GravdexFmt.normPath).contains(GravdexFmt.normPath(wire.cwd)) {
                    throw Self.denied(t("该项目已停用。", "This project is disabled."))
                }
                return wire
            }
            if requireWire {
                throw Self.denied(t("当前 Antigravity 会话尚未建立连线，严禁调用 Codex。请先在 Gravdex 连线画布中连接该项目的会话。", "This Antigravity conversation is not wired to a Codex thread. Connect it in Gravdex Wiring Studio first."))
            }
            return nil
        }
        if GravdexFmt.isProjectDirectory(norm) {
            let matches = doc.bindings.filter { $0.enabled && !$0.codex_thread_id.isEmpty && !doc.disabled_conversations.contains($0.agy_conversation_id) && GravdexFmt.normPath($0.cwd) == norm }
            let latest = matches.max {
                let lhs = $0.last_activity_at ?? $0.updated_at ?? ""
                let rhs = $1.last_activity_at ?? $1.updated_at ?? ""
                if let a = GravdexFmt.parseISO(lhs), let b = GravdexFmt.parseISO(rhs) { return a < b }
                return lhs < rhs
            }
            if let latest { return latest }
        }
        if requireWire {
            throw Self.denied(t("项目「\(norm)」尚未建立活跃连线，严禁调用 Codex。", "Project \"\(norm)\" has no active wire; Codex calls are denied by default."))
        }
        return nil
    }

    private let projectIndex: StampedDirectory
    private var projectSnapshot: (revision: UInt64, stamp: FileStamp?, projects: [String: (name: String, path: String)])?
    private let sessionListLock = NSLock()
    private struct SessionListKey: Equatable {
        let catalog: UInt64
        let projects: UInt64
        let legacy: FileStamp?
        let bindings: [SessionBinding]
        let disabled: [String]
    }
    private var sessionList: (SessionListKey, ProjectDirectorySnapshot, [AgySession])?
    private var projectCache: [URL: (FileStamp, String, String, String)] = [:]
    private var sessionCache: (FileStamp, [[String: Any]])?

    private func sessionRows() -> [[String: Any]] {
        lock.withLock {
            guard let stamp = FileStamp(agySessionsURL) else { return [] }
            if let sessionCache, sessionCache.0 == stamp { return sessionCache.1 }
            guard let data = try? Data(contentsOf: agySessionsURL),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = root["conversations"] as? [[String: Any]] else { return [] }
            sessionCache = (stamp, rows)
            return rows
        }
    }

    func loadProjects() -> [String: (name: String, path: String)] {
        projectsSnapshot().projects
    }

    private func projectsSnapshot() -> (revision: UInt64, stamp: FileStamp?, projects: [String: (name: String, path: String)]) {
        lock.lock()
        defer { lock.unlock() }
        let files = projectIndex.snapshot()
        if let projectSnapshot, projectSnapshot.revision == files.revision { return projectSnapshot }
        var out: [String: (String, String)] = [:]
        projectCache = projectCache.filter { files.entries[$0.key] != nil }
        for (f, fileStamp) in files.entries {
            if let hit = projectCache[f], hit.0 == fileStamp { out[hit.1] = (hit.2, hit.3); continue }
            guard let data = try? Data(contentsOf: f),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let pid = (obj["id"] as? String) ?? f.deletingPathExtension().lastPathComponent
            let name = (obj["name"] as? String) ?? ""
            var ws = ""
            if let pr = obj["projectResources"] as? [String: Any],
               let resList = pr["resources"] as? [[String: Any]] {
                for r in resList {
                    let gf = (r["gitFolder"] as? [String: Any]) ?? (r["folder"] as? [String: Any]) ?? r
                    let rawUri = (gf["folderUri"] as? String) ?? (gf["path"] as? String) ?? ""
                    let uri = rawUri.removingPercentEncoding ?? rawUri
                    if uri.hasPrefix("file://") {
                        ws = URL(string: rawUri)?.path ?? ""
                        break
                    } else if !uri.isEmpty {
                        ws = uri
                        break
                    }
                }
            }
            let label = name.isEmpty ? GravdexFmt.projectName(ws) : name
            projectCache[f] = (fileStamp, pid, label, ws)
            out[pid] = (label, ws)
        }
        let result = (files.revision, projectIndex.stamp, out)
        projectSnapshot = result
        return result
    }

    func listAgySessions(document: BindingsDocument? = nil) -> [AgySession] {
        let doc = document ?? loadDocument()
        sessionListLock.lock()
        defer { sessionListLock.unlock() }
        if let (key, directories, rows) = sessionList,
           key.bindings == doc.bindings, key.disabled == doc.disabled_conversations,
           directories.unchanged(), catalog.filesUnchanged(since: key.catalog),
           lock.withLock({ projectIndex.filesUnchanged(since: key.projects) }) {
            return rows
        }
        let source = catalog.snapshot()
        let projectState = projectsSnapshot()
        let key = SessionListKey(catalog: source.revision, projects: projectState.revision, legacy: FileStamp(path: sessionsPath),
                                 bindings: doc.bindings, disabled: doc.disabled_conversations)
        if let (previous, directories, rows) = sessionList, previous == key,
           directories.unchanged() || directories.fallbackDirectoriesMatch() { return rows }
        let directories = ProjectDirectorySnapshot()
        catalog.watchInputs(source, in: directories)
        directories.watchInput(projectsDir.path, stamp: projectState.stamp)
        directories.watchInput(sessionsPath, stamp: key.legacy)
        let projects = projectState.projects
        let disabledSet = Set(doc.disabled_conversations)
        var byAgy: [String: SessionBinding] = [:]
        for b in doc.bindings { byAgy[b.agy_conversation_id] = b }

        let databaseIDs = Set(source.rows.compactMap { $0["id"] as? String })
        var seen = source.excluded.union(source.notes.filter { $0.value.archived }.keys)
        var result: [AgySession] = []

        for item in source.rows + sessionRows() {
            let cid = ((item["id"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
            if cid.isEmpty || seen.contains(cid) { continue }
            seen.insert(cid)
            let pid = (item["project_id"] as? String) ?? ""
            guard !["outside-of-project", "default-cli-project"].contains(pid) else { continue }
            let proj = projects[pid]
            let wire = byAgy[cid]
            var paths = (item["workspace_paths"] as? [String]) ?? [(item["workspace_path"] as? String)?.nonempty].compactMap { $0 }
            if let mapped = proj?.path.nonempty { paths.append(mapped) }
            if paths.isEmpty && !databaseIDs.contains(cid), let bound = wire?.cwd { paths.append(bound) }
            guard let ws = paths.first(where: { directories.normalized($0) != nil }) else { continue }
            let pname = (item["project_name"] as? String)?.nonempty ?? proj?.name.nonempty ?? GravdexFmt.projectName(ws)
            let rawTitle = (item["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let summary = item["summary"] as? String ?? ""
            let wireTitle = wire?.agy_title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let title: String
            if let annotated = source.notes[cid]?.title.nonempty { title = annotated }
            else if (rawTitle.isEmpty || rawTitle == pname), !wireTitle.isEmpty, wireTitle != pname {
                title = wireTitle
            } else {
                title = rawTitle.isEmpty ? summary.trimmingCharacters(in: .whitespacesAndNewlines) : rawTitle
            }
            result.append(
                AgySession(
                    pinned: source.notes[cid]?.pinned == true, normCwd: directories.normalized(ws), id: cid,
                    title: title.isEmpty ? String(cid.prefix(8)) : title,
                    summary: summary,
                    project_id: pid,
                    project_name: pname.isEmpty ? t("工作区", "Workspace") : pname,
                    workspace_path: ws,
                    run_state: (item["run_state"] as? String) ?? "RUN_STATE_IDLE",
                    update_time: (item["update_time"] as? String) ?? "",
                    disabled: disabledSet.contains(cid),
                    binding_id: wire?.id,
                    codex_thread_id: wire?.codex_thread_id
                )
            )
        }

        for b in doc.bindings where !seen.contains(b.agy_conversation_id) && directories.normalized(b.cwd) != nil {
            seen.insert(b.agy_conversation_id)
            result.append(
                AgySession(
                    pinned: source.notes[b.agy_conversation_id]?.pinned == true, normCwd: directories.normalized(b.cwd), id: b.agy_conversation_id,
                    title: source.notes[b.agy_conversation_id]?.title.nonempty ?? b.agy_title,
                    summary: "",
                    project_id: "",
                    project_name: GravdexFmt.projectName(b.cwd),
                    workspace_path: b.cwd,
                    run_state: "RUN_STATE_IDLE",
                    update_time: b.updated_at ?? "",
                    disabled: disabledSet.contains(b.agy_conversation_id),
                    binding_id: b.id,
                    codex_thread_id: b.codex_thread_id
                )
            )
        }
        let ordered = result.filter(\.pinned) + result.filter { !$0.pinned }
        sessionList = (key, directories, ordered)
        return ordered
    }

    func appendMessage(
        bindingId: String?,
        agyId: String?,
        codexId: String?,
        direction: String,
        content: String,
        status: String = "completed",
        jobId: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        durationMs: Int? = nil,
        changedFilesCount: Int = 0
    ) -> BridgeMessage {
        let msg = BridgeMessage(
            id: "msg-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10).lowercased())",
            ts: GravdexFmt.nowISO(),
            ts_ms: Int(Date().timeIntervalSince1970 * 1000),
            binding_id: bindingId,
            agy_conversation_id: agyId,
            codex_thread_id: codexId,
            direction: direction,
            status: status,
            job_id: jobId,
            model: model,
            reasoning_effort: effort,
            duration_ms: durationMs,
            changed_files_count: changedFilesCount,
            content: String(GravdexFmt.redactSensitive(content).prefix(4000))
        )
        lock.lock()
        defer { lock.unlock() }
        if let data = try? JSONEncoder().encode(msg) {
            try? messages.append(data, to: messagesURL, maximum: 1000)
        }
        if let bid = bindingId {
            try? editDocument { doc in
                if let idx = doc.bindings.firstIndex(where: { $0.id == bid }) {
                    doc.bindings[idx].last_activity_at = msg.ts
                    doc.bindings[idx].message_count = (doc.bindings[idx].message_count ?? 0) + 1
                }
            }
        }
        return msg
    }

    func listMessages(bindingId: String? = nil, limit: Int = 100) -> [BridgeMessage] {
        lock.withLock {
            let all = (try? GravdexPaths.withFileLock(url: messagesURL) { try messages.read(messagesURL) }) ?? []
            let selected = bindingId.map { id in all.filter { $0.binding_id == id } } ?? all
            return Array(selected.suffix(max(0, limit)))
        }
    }

    private let messages = LineCache<BridgeMessage> { try? JSONDecoder().decode(BridgeMessage.self, from: $0) }
}
