// Gravdex v4.0 — Pure Swift Local Storage, Policy, Bindings, Telemetry & Git Audit

import Darwin
import Foundation

// MARK: - Paths & Atomic IO

enum GravdexPaths {
    static var configDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/config", isDirectory: true)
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
    static var codexConfigToml: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/config.toml")
    }

    static func atomicWrite(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(getpid()).\(UUID().uuidString.prefix(6)).tmp")
        try data.write(to: tmp, options: [])
        if rename(tmp.path, url.path) != 0 {
            try? fm.removeItem(at: tmp)
            try data.write(to: url, options: [.atomic])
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
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/ps")
        proc.arguments = ["-o", "rss=", "-p", "\(pid)"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            if let s = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               let kb = Double(s) {
                return round((kb / 1024.0) * 10.0) / 10.0
            }
        } catch {}
        return nil
    }
}

// MARK: - Codex Discovery & ~/.codex/config.toml Reader

enum CodexDiscovery {
    static func findCodexBinary() -> String? {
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

    static func readCodexDefaults() -> CodexDefaults {
        var defs = CodexDefaults()
        guard let raw = try? String(contentsOf: GravdexPaths.codexConfigToml, encoding: .utf8) else {
            return defs
        }
        var inTable = false
        for rawLine in raw.split(separator: "\n", omittingEmptySubsequences: false) {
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
            if let hash = val.firstIndex(of: "#") {
                val = val[..<hash].trimmingCharacters(in: .whitespaces)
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
    static func loadPolicy(cwd: String?) -> WorkspacePolicy? {
        guard let cwd = cwd, !cwd.isEmpty else { return nil }
        var dir = URL(fileURLWithPath: GravdexFmt.normPath(cwd), isDirectory: true)
        let fm = FileManager.default
        for _ in 0..<12 {
            let candidate = dir.appendingPathComponent(".codex-mcp-policy.json")
            if fm.isReadableFile(atPath: candidate.path),
               let data = try? Data(contentsOf: candidate),
               let pol = try? JSONDecoder().decode(WorkspacePolicy.self, from: data) {
                return pol
            }
            if fm.fileExists(atPath: dir.appendingPathComponent(".git").path) {
                break
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        return nil
    }

    static func apply(
        cwd: String?,
        model: String?,
        effort: String?,
        sandbox: String,
        threadId: String?
    ) throws -> (model: String?, effort: String?, threadId: String?, preventConcurrent: Bool) {
        guard let pol = loadPolicy(cwd: cwd) else {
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
        if let pinned = pol.pinned_thread_id?.trimmingCharacters(in: .whitespaces), !pinned.isEmpty {
            if effThread == nil {
                effThread = pinned
            } else if pol.enforce_pinned_thread == true, effThread != pinned {
                throw NSError(domain: "GravdexPolicy", code: 400, userInfo: [
                    NSLocalizedDescriptionKey: "Policy violation: workspace pins thread_id '\(pinned)', refusing '\(effThread!)'.",
                ])
            }
        }
        let effModel = (model?.isEmpty == false ? model : nil) ?? pol.default_model
        let effEffort = (effort?.isEmpty == false ? effort : nil) ?? pol.default_reasoning_effort
        return (effModel, effEffort, effThread, pol.prevent_concurrent_writers ?? true)
    }
}

// MARK: - Git Audit Helper

enum GitAudit {
    private static func runGit(_ args: [String], cwd: String) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: cwd)
        let outPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
        } catch {
            return (1, "")
        }
    }

    static func snapshotStatus(cwd: String) -> [String: (status: String, mtime: TimeInterval, size: Int64)]? {
        let (rcRoot, _) = runGit(["rev-parse", "--is-inside-work-tree"], cwd: cwd)
        guard rcRoot == 0 else { return nil }
        let (rc, out) = runGit(["status", "--porcelain=v1", "-uall"], cwd: cwd)
        guard rc == 0 else { return [:] }
        var map: [String: (String, TimeInterval, Int64)] = [:]
        let fm = FileManager.default
        for line in out.split(separator: "\n") {
            guard line.count >= 4 else { continue }
            let st = String(line.prefix(2)).trimmingCharacters(in: .whitespaces)
            var rel = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            if let arrow = rel.range(of: " -> ") {
                rel = String(rel[arrow.upperBound...])
            }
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
        for (path, _) in before where after[path] == nil {
            changed.append(ChangedFile(path: path, status: "D"))
        }
        changed.sort { $0.path < $1.path }
        let (rcDiff, diffOut) = runGit(["diff", "--stat", "--no-color"], cwd: cwd)
        let stat = rcDiff == 0 ? diffOut.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        return (changed, stat)
    }
}

// MARK: - Job File Store (compatible with --wait <job_id>)

final class JobFileStore {
    let dir: URL
    private let lock = NSLock()

    init(dir: URL = GravdexPaths.jobsDir) {
        self.dir = dir
    }

    func jobURL(_ jobId: String) -> URL {
        dir.appendingPathComponent("\(jobId).json")
    }

    func writeJob(_ job: JobRecord) {
        lock.lock()
        defer { lock.unlock() }
        try? GravdexPaths.atomicWriteJSON(job, to: jobURL(job.job_id))
    }

    func readJob(_ jobId: String, checkOrphan: Bool = true) -> JobRecord? {
        guard let data = try? Data(contentsOf: jobURL(jobId)),
              var job = try? JSONDecoder().decode(JobRecord.self, from: data) else {
            return nil
        }
        if checkOrphan, job.status == "running", job.server_pid > 1, !GravdexPaths.pidIsAlive(Int32(job.server_pid)) {
            job.status = "orphaned"
            job.phase = "failed"
            job.error = "Gravdex process (pid \(job.server_pid)) exited before job finished."
            job.progress_note = "Server exited"
            writeJob(job)
        }
        return job
    }

    func listJobs(limit: Int = 60) -> [JobRecord] {
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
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
        return Array(items.prefix(limit))
    }

    func pruneOld(maxKeep: Int = 150) {
        let all = listJobs(limit: 500)
        guard all.count > maxKeep else { return }
        for old in all.dropFirst(maxKeep) where old.isTerminal {
            try? FileManager.default.removeItem(at: jobURL(old.job_id))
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
            "cwd": cwd,
            "duration_ms": durationMs,
            "prompt_preview": String(promptPreview.prefix(240)),
            "summary_preview": String(summaryPreview.prefix(360)),
            "steps": steps.map { $0.toDict() },
            "changed_files": changedFiles.map { $0.toDict() },
            "diff_stat": diffStat,
        ]
        if let tid = threadId { rec["thread_id"] = tid }
        if let jid = jobId { rec["job_id"] = jid }
        if let tok = tokenUsage { rec["token_usage"] = tok.toDict() }
        if let err = error { rec["error"] = err }

        guard let data = try? JSONSerialization.data(withJSONObject: rec),
              var line = String(data: data, encoding: .utf8) else { return }
        line += "\n"
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let fh = try? FileHandle(forWritingTo: fileURL) {
            fh.seekToEndOfFile()
            fh.write(Data(line.utf8))
            try? fh.close()
        } else {
            try? Data(line.utf8).write(to: fileURL)
        }
    }

    func clear() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let count = loadRawRecordsLocked().count
        try? FileManager.default.removeItem(at: fileURL)
        return count
    }

    private func loadRawRecordsLocked() -> [[String: Any]] {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return [] }
        var out: [[String: Any]] = []
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if let data = trimmed.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                out.append(obj)
            }
        }
        return out
    }

    func computeStatsAndHistory(limit: Int = 60) -> (TelemetryStats, [JobRecord]) {
        lock.lock()
        let raw = loadRawRecordsLocked()
        lock.unlock()

        var stats = TelemetryStats()
        let today = GravdexFmt.todayString()
        var durations: [Int] = []
        var modelMap: [String: (calls: Int, tokens: Int, efforts: [String: Int])] = [:]

        // Build last 7 calendar days
        let cal = Calendar.current
        let dfDate = DateFormatter()
        dfDate.dateFormat = "yyyy-MM-dd"
        let dfShort = DateFormatter()
        dfShort.dateFormat = "MM-dd"
        var dayKeys: [String] = []
        var dayLabels: [String: String] = [:]
        var dayBuckets: [String: (calls: Int, tokens: Int, failed: Int)] = [:]
        for offset in stride(from: -6, through: 0, by: 1) {
            if let d = cal.date(byAdding: .day, value: offset, to: Date()) {
                let k = dfDate.string(from: d)
                dayKeys.append(k)
                dayLabels[k] = dfShort.string(from: d)
                dayBuckets[k] = (0, 0, 0)
            }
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
            stats.totalTokens += totTok
            stats.inputTokens += tok?.input_tokens ?? 0
            stats.cachedInputTokens += tok?.cached_input_tokens ?? 0
            stats.outputTokens += tok?.output_tokens ?? 0
            stats.reasoningOutputTokens += tok?.reasoning_output_tokens ?? 0

            if var bucket = dayBuckets[dateStr] {
                bucket.calls += 1
                bucket.tokens += totTok
                if st != "completed" { bucket.failed += 1 }
                dayBuckets[dateStr] = bucket
            }

            let m = ((r["model"] as? String) ?? "unknown").trimmingCharacters(in: .whitespaces)
            let mKey = m.isEmpty ? "unknown" : m
            let eff = (r["reasoning_effort"] as? String) ?? ""
            var mb = modelMap[mKey] ?? (0, 0, [:])
            mb.calls += 1
            mb.tokens += totTok
            if !eff.isEmpty { mb.efforts[eff, default: 0] += 1 }
            modelMap[mKey] = mb
        }

        if !durations.isEmpty {
            let sum = durations.reduce(0, +)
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
        for r in raw.reversed().prefix(limit) {
            let jid = (r["job_id"] as? String) ?? (r["call_id"] as? String) ?? UUID().uuidString.prefix(8).lowercased()
            let tsIso = (r["timestamp"] as? String) ?? ""
            let tsEpoch = GravdexFmt.parseISO(tsIso)?.timeIntervalSince1970 ?? 0
            let stepsArr: [JobStep] = ((r["steps"] as? [[String: Any]]) ?? []).map {
                JobStep(ts: ($0["ts"] as? String) ?? "", kind: ($0["kind"] as? String) ?? "step", label: ($0["label"] as? String) ?? "")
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
                    model: (r["model"] as? String) ?? "unknown",
                    reasoning_effort: (r["reasoning_effort"] as? String) ?? "",
                    service_tier: nil,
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

    init(
        bindingsURL: URL = GravdexPaths.bindingsFile,
        agySessionsURL: URL = GravdexPaths.agySessionsFile,
        messagesURL: URL = GravdexPaths.messagesFile,
        runtimeCtxURL: URL = GravdexPaths.runtimeCtxFile,
        projectsDir: URL = GravdexPaths.projectsDir
    ) {
        self.bindingsURL = bindingsURL
        self.agySessionsURL = agySessionsURL
        self.messagesURL = messagesURL
        self.runtimeCtxURL = runtimeCtxURL
        self.projectsDir = projectsDir
    }

    func loadDocument() -> BindingsDocument {
        lock.lock()
        defer { lock.unlock() }
        return loadDocLocked()
    }

    private func loadDocLocked() -> BindingsDocument {
        if let data = try? Data(contentsOf: bindingsURL),
           let doc = try? JSONDecoder().decode(BindingsDocument.self, from: data) {
            return doc
        }
        return BindingsDocument()
    }

    private func saveDocLocked(_ doc: BindingsDocument) {
        var copy = doc
        copy.updated_at = GravdexFmt.nowISO()
        try? GravdexPaths.atomicWriteJSON(copy, to: bindingsURL)
    }

    func upsertBinding(
        agyId: String,
        agyTitle: String,
        codexId: String,
        codexTitle: String,
        cwd: String,
        model: String?,
        effort: String?,
        enabled: Bool = true
    ) -> SessionBinding {
        lock.lock()
        defer { lock.unlock() }
        var doc = loadDocLocked()
        let normCwd = GravdexFmt.normPath(cwd)
        let now = GravdexFmt.nowISO()
        var result: SessionBinding
        if let idx = doc.bindings.firstIndex(where: { $0.agy_conversation_id == agyId }) {
            var b = doc.bindings[idx]
            b.codex_thread_id = codexId
            if !agyTitle.isEmpty { b.agy_title = agyTitle }
            if !codexTitle.isEmpty { b.codex_title = codexTitle }
            if !normCwd.isEmpty { b.cwd = normCwd }
            if let m = model { b.model = m }
            if let e = effort { b.reasoning_effort = e }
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
                model: model,
                reasoning_effort: effort,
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
        saveDocLocked(doc)
        return result
    }

    func deleteBinding(id: String) {
        lock.lock()
        defer { lock.unlock() }
        var doc = loadDocLocked()
        doc.bindings.removeAll { $0.id == id }
        saveDocLocked(doc)
    }

    func setConversationDisabled(agyId: String, disabled: Bool) {
        lock.lock()
        defer { lock.unlock() }
        var doc = loadDocLocked()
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
        saveDocLocked(doc)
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
        if ts > 0 && (Date().timeIntervalSince1970 - ts) > 300 { return nil }
        return cid.isEmpty ? nil : cid
    }

    func resolveBinding(agyId: String? = nil, cwd: String? = nil) throws -> SessionBinding? {
        let doc = loadDocument()
        let norm = GravdexFmt.normPath(cwd ?? "")
        if !norm.isEmpty && doc.disabled_workspaces.map(GravdexFmt.normPath).contains(norm) {
            throw NSError(domain: "GravdexBinding", code: 403, userInfo: [
                NSLocalizedDescriptionKey: "Gravdex: 工作区 '\(norm)' 已关闭 Codex 协作。",
            ])
        }
        let effAgy = (agyId?.isEmpty == false ? agyId : nil) ?? inferRecentAgyId(forCwd: norm)
        if let cid = effAgy {
            if doc.disabled_conversations.contains(cid) {
                throw NSError(domain: "GravdexBinding", code: 403, userInfo: [
                    NSLocalizedDescriptionKey: "Gravdex: 此 Antigravity 会话已关闭 Codex 协作，如需恢复请在 Gravdex 中开启。",
                ])
            }
            if let wire = doc.bindings.first(where: { $0.agy_conversation_id == cid }) {
                if !wire.enabled {
                    throw NSError(domain: "GravdexBinding", code: 403, userInfo: [
                        NSLocalizedDescriptionKey: "Gravdex: 会话连线「\(wire.agy_title) → \(wire.codex_title)」已暂停。",
                    ])
                }
                return wire
            }
        }
        if !norm.isEmpty {
            let matches = doc.bindings.filter { $0.enabled && GravdexFmt.normPath($0.cwd) == norm }
            if let first = matches.first { return first }
        }
        return nil
    }

    func loadProjects() -> [String: (name: String, path: String)] {
        var out: [String: (String, String)] = [:]
        guard let files = try? FileManager.default.contentsOfDirectory(at: projectsDir, includingPropertiesForKeys: nil) else {
            return out
        }
        for f in files where f.pathExtension == "json" {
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
                        ws = String(uri.dropFirst("file://".count))
                        break
                    } else if !uri.isEmpty {
                        ws = uri
                        break
                    }
                }
            }
            out[pid] = (name.isEmpty ? GravdexFmt.projectName(ws) : name, ws)
        }
        return out
    }

    func listAgySessions() -> [AgySession] {
        let doc = loadDocument()
        let projects = loadProjects()
        let disabledSet = Set(doc.disabled_conversations)
        var byAgy: [String: SessionBinding] = [:]
        for b in doc.bindings { byAgy[b.agy_conversation_id] = b }

        var seen = Set<String>()
        var result: [AgySession] = []

        if let data = try? Data(contentsOf: agySessionsURL),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let arr = root["conversations"] as? [[String: Any]] {
            for item in arr {
                let cid = ((item["id"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
                if cid.isEmpty || seen.contains(cid) { continue }
                seen.insert(cid)
                let pid = (item["project_id"] as? String) ?? ""
                let proj = projects[pid]
                let ws = ((item["workspace_path"] as? String) ?? "").isEmpty ? (proj?.path ?? "") : ((item["workspace_path"] as? String) ?? "")
                let pname = ((item["project_name"] as? String) ?? "").isEmpty ? (proj?.name ?? GravdexFmt.projectName(ws)) : ((item["project_name"] as? String) ?? "")
                let title = ((item["title"] as? String) ?? "").isEmpty ? ((item["summary"] as? String) ?? String(cid.prefix(8))) : ((item["title"] as? String) ?? "")
                let wire = byAgy[cid]
                result.append(
                    AgySession(
                        id: cid,
                        title: title,
                        summary: (item["summary"] as? String) ?? "",
                        project_id: pid,
                        project_name: pname.isEmpty ? "工作区" : pname,
                        workspace_path: ws,
                        run_state: (item["run_state"] as? String) ?? "RUN_STATE_IDLE",
                        update_time: (item["update_time"] as? String) ?? "",
                        disabled: disabledSet.contains(cid),
                        binding_id: wire?.id,
                        codex_thread_id: wire?.codex_thread_id
                    )
                )
            }
        }

        for b in doc.bindings where !seen.contains(b.agy_conversation_id) {
            seen.insert(b.agy_conversation_id)
            result.append(
                AgySession(
                    id: b.agy_conversation_id,
                    title: b.agy_title,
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
        return result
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
        if let data = try? JSONEncoder().encode(msg), var line = String(data: data, encoding: .utf8) {
            line += "\n"
            try? FileManager.default.createDirectory(at: messagesURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let fh = try? FileHandle(forWritingTo: messagesURL) {
                fh.seekToEndOfFile()
                fh.write(Data(line.utf8))
                try? fh.close()
            } else {
                try? Data(line.utf8).write(to: messagesURL)
            }
        }
        if let bid = bindingId {
            var doc = loadDocLocked()
            if let idx = doc.bindings.firstIndex(where: { $0.id == bid }) {
                doc.bindings[idx].last_activity_at = msg.ts
                doc.bindings[idx].message_count = (doc.bindings[idx].message_count ?? 0) + 1
                saveDocLocked(doc)
            }
        }
        return msg
    }

    func listMessages(bindingId: String? = nil, limit: Int = 100) -> [BridgeMessage] {
        guard let text = try? String(contentsOf: messagesURL, encoding: .utf8) else { return [] }
        let dec = JSONDecoder()
        var out: [BridgeMessage] = []
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if let data = trimmed.data(using: .utf8),
               let msg = try? dec.decode(BridgeMessage.self, from: data) {
                if let bid = bindingId, msg.binding_id != bid { continue }
                out.append(msg)
            }
        }
        if out.count > limit {
            return Array(out.suffix(limit))
        }
        return out
    }
}
