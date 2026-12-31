// Gravdex — Pure Swift Local Storage, Policy, Bindings, Telemetry & Git Audit

import Darwin
import Foundation

// MARK: - Paths & Atomic IO

enum GravdexPaths {
    static var configDir: URL {
        if let path = ProcessInfo.processInfo.environment["GRAVDEX_CONFIG_DIR"], !path.isEmpty { return URL(fileURLWithPath: path) }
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
    static var agyQuotaCacheFile: URL {
        configDir.appendingPathComponent("gravdex-agy-quota-cache.json")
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
        if let path = ProcessInfo.processInfo.environment["GRAVDEX_CODEX_CONFIG_TOML"], !path.isEmpty { return URL(fileURLWithPath: path) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/config.toml")
    }

    static func atomicWrite(_ data: Data, to url: URL, mode: mode_t = 0o644, createParent: Bool = true) throws {
        let dir = url.deletingLastPathComponent()
        let tmpPath = dir.appendingPathComponent(".\(url.lastPathComponent).\(getpid()).\(UUID().uuidString.prefix(12)).tmp").path
        var fd = open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode)
        if createParent && fd < 0 && errno == ENOENT {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            fd = open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode)
        }
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var fdOpen = true
        var committed = false
        defer {
            if fdOpen { _ = close(fd) }
            if !committed { _ = unlink(tmpPath) }
        }
        try writeAll(data, to: fd)
        if mode != 0o644 { _ = fchmod(fd, mode) }
        guard fsync(fd) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        let closeRC = close(fd)
        fdOpen = false
        guard closeRC == 0, rename(tmpPath, url.path) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        committed = true
    }

    static func atomicWriteJSON<T: Encodable>(_ value: T, to url: URL, createParent: Bool = true) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(value)
        try atomicWrite(data, to: url, mode: 0o600, createParent: createParent)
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
        guard stamp != nil else {
            defaults = (url, nil, defs)
            return defs
        }
        do {
            guard let loaded = try GravdexPaths.readFileWithStamp(path: url.path) else {
                defaults = (url, nil, defs)
                return defs
            }
            let raw = String(decoding: loaded.data, as: UTF8.self)
            parseTopLevelTOML(raw, into: &defs)
            defaults = (url, loaded.stamp, defs)
            return defs
        } catch {
            // Do not cache empty defaults on transient IO/permission errors so the next call retries.
            return defs
        }
    }

    private static func parseTopLevelTOML(_ raw: String, into defs: inout CodexDefaults) {
        var i = raw.startIndex
        let end = raw.endIndex
        if i < end && raw[i] == "\u{FEFF}" { raw.formIndex(after: &i) }

        @inline(__always) func skipHorizontalWS() {
            while i < end && (raw[i] == " " || raw[i] == "\t") { raw.formIndex(after: &i) }
        }
        @inline(__always) func skipToNextLine() {
            while i < end && !raw[i].isNewline { raw.formIndex(after: &i) }
            if i < end { raw.formIndex(after: &i) }
        }
        func skipWSAndComments() {
            while i < end {
                let c = raw[i]
                if c == " " || c == "\t" || c == "\n" || c == "\r" || c == "\r\n" {
                    raw.formIndex(after: &i)
                } else if c == "#" {
                    skipToNextLine()
                } else {
                    break
                }
            }
        }
        func hasTriple(_ quote: Character) -> Bool {
            var p = i
            for _ in 0..<3 {
                guard p < end, raw[p] == quote else { return false }
                raw.formIndex(after: &p)
            }
            return true
        }
        func decodeEscape(from p: inout String.Index, into out: inout String) -> Bool {
            guard p < end else { return false }
            let c = raw[p]
            raw.formIndex(after: &p)
            switch c {
            case "b": out.append("\u{08}")
            case "t": out.append("\t")
            case "n": out.append("\n")
            case "f": out.append("\u{0C}")
            case "r": out.append("\r")
            case "\"": out.append("\"")
            case "\\": out.append("\\")
            case "u", "U":
                let count = c == "u" ? 4 : 8
                var val: UInt32 = 0
                for _ in 0..<count {
                    guard p < end, let d = raw[p].hexDigitValue else { return false }
                    val = (val << 4) | UInt32(d)
                    raw.formIndex(after: &p)
                }
                guard let scalar = UnicodeScalar(val) else { return false }
                out.append(Character(scalar))
            default:
                out.append(c)
            }
            return true
        }
        func parseBasicString(multiline: Bool) -> String? {
            if multiline {
                for _ in 0..<3 { raw.formIndex(after: &i) }
                if i < end && (raw[i] == "\n" || raw[i] == "\r\n") { raw.formIndex(after: &i) }
                else if i < end && raw[i] == "\r" { raw.formIndex(after: &i) }
            } else {
                raw.formIndex(after: &i)
            }
            var out = ""
            while i < end {
                let c = raw[i]
                if multiline && hasTriple("\"") {
                    for _ in 0..<3 { raw.formIndex(after: &i) }
                    // Up to two extra quotes are allowed immediately before closing """.
                    var extra = 0
                    while extra < 2 && i < end && raw[i] == "\"" {
                        out.append("\"")
                        raw.formIndex(after: &i)
                        extra += 1
                    }
                    return out
                }
                if !multiline && c == "\"" {
                    raw.formIndex(after: &i)
                    return out
                }
                if !multiline && (c == "\n" || c == "\r" || c == "\r\n") { return nil }
                if c == "\\" {
                    raw.formIndex(after: &i)
                    if multiline {
                        // Line-ending backslash trims newline and following whitespace.
                        var probe = i
                        while probe < end && (raw[probe] == " " || raw[probe] == "\t") { raw.formIndex(after: &probe) }
                        if probe < end && (raw[probe] == "\n" || raw[probe] == "\r" || raw[probe] == "\r\n") {
                            i = probe
                            while i < end && (raw[i] == " " || raw[i] == "\t" || raw[i] == "\n" || raw[i] == "\r" || raw[i] == "\r\n") {
                                raw.formIndex(after: &i)
                            }
                            continue
                        }
                    }
                    guard decodeEscape(from: &i, into: &out) else { return nil }
                } else {
                    out.append(c)
                    raw.formIndex(after: &i)
                }
            }
            return nil
        }
        func parseLiteralString(multiline: Bool) -> String? {
            if multiline {
                for _ in 0..<3 { raw.formIndex(after: &i) }
                if i < end && (raw[i] == "\n" || raw[i] == "\r\n") { raw.formIndex(after: &i) }
                else if i < end && raw[i] == "\r" { raw.formIndex(after: &i) }
            } else {
                raw.formIndex(after: &i)
            }
            let start = i
            while i < end {
                let c = raw[i]
                if multiline && hasTriple("'") {
                    var str = String(raw[start..<i])
                    for _ in 0..<3 { raw.formIndex(after: &i) }
                    var extra = 0
                    while extra < 2 && i < end && raw[i] == "'" {
                        str.append("'")
                        raw.formIndex(after: &i)
                        extra += 1
                    }
                    return str
                }
                if !multiline && c == "'" {
                    let str = String(raw[start..<i])
                    raw.formIndex(after: &i)
                    return str
                }
                if !multiline && (c == "\n" || c == "\r" || c == "\r\n") { return nil }
                raw.formIndex(after: &i)
            }
            return nil
        }
        func skipBalancedValue() {
            var depth = 0
            while i < end {
                let c = raw[i]
                if c == "#" {
                    skipToNextLine()
                } else if hasTriple("\"") {
                    _ = parseBasicString(multiline: true)
                } else if hasTriple("'") {
                    _ = parseLiteralString(multiline: true)
                } else if c == "\"" {
                    _ = parseBasicString(multiline: false)
                } else if c == "'" {
                    _ = parseLiteralString(multiline: false)
                } else if c == "[" || c == "{" {
                    depth += 1
                    raw.formIndex(after: &i)
                } else if c == "]" || c == "}" {
                    depth -= 1
                    raw.formIndex(after: &i)
                    if depth <= 0 { return }
                } else {
                    raw.formIndex(after: &i)
                }
            }
        }

        while i < end {
            skipWSAndComments()
            guard i < end else { break }
            // Stop at the first [table] or [[array-of-tables]] header: only root keys apply.
            if raw[i] == "[" { break }

            let key: String
            if raw[i] == "\"" {
                guard let k = parseBasicString(multiline: false) else { skipToNextLine(); continue }
                key = k
            } else if raw[i] == "'" {
                guard let k = parseLiteralString(multiline: false) else { skipToNextLine(); continue }
                key = k
            } else {
                let kStart = i
                while i < end && raw[i] != "=" && raw[i] != "\n" && raw[i] != "\r" && raw[i] != "\r\n" && raw[i] != "#" {
                    raw.formIndex(after: &i)
                }
                key = raw[kStart..<i].trimmingCharacters(in: .whitespaces)
            }

            skipHorizontalWS()
            guard i < end, raw[i] == "=" else { skipToNextLine(); continue }
            raw.formIndex(after: &i)
            skipHorizontalWS()
            guard i < end else { break }

            let val: String?
            if hasTriple("\"") {
                val = parseBasicString(multiline: true)
            } else if hasTriple("'") {
                val = parseLiteralString(multiline: true)
            } else if raw[i] == "\"" {
                val = parseBasicString(multiline: false)
            } else if raw[i] == "'" {
                val = parseLiteralString(multiline: false)
            } else if raw[i] == "[" || raw[i] == "{" {
                skipBalancedValue()
                val = nil
            } else {
                let vStart = i
                while i < end && raw[i] != "#" && raw[i] != "\n" && raw[i] != "\r" && raw[i] != "\r\n" {
                    raw.formIndex(after: &i)
                }
                val = raw[vStart..<i].trimmingCharacters(in: .whitespaces)
            }

            if let val, !val.isEmpty {
                switch key {
                case "model": defs.model = val
                case "model_reasoning_effort": defs.reasoningEffort = val
                case "service_tier": defs.serviceTier = val
                default: break
                }
            }
            skipToNextLine()
        }
    }
}

// MARK: - Workspace Policy Loader

enum PolicyEngine {
    static func loadPolicy(cwd: String?, globalURL: URL = GravdexPaths.configDir.appendingPathComponent("codex-mcp-policy.json")) throws -> WorkspacePolicy? {
        func readRaw(_ url: URL) throws -> Data? {
            do {
                return try GravdexPaths.readFileWithStamp(path: url.path)?.data
            } catch let error as POSIXError where error.code == .ENOENT || error.code == .ENOTDIR {
                return nil
            }
        }
        let globalData = try readRaw(globalURL)
        var localData: Data?
        if let cwd {
            let norm = GravdexFmt.normPath(cwd)
            if !norm.isEmpty {
                var dir = URL(fileURLWithPath: norm)
                while true {
                    if let data = try readRaw(dir.appendingPathComponent(".codex-mcp-policy.json")) {
                        localData = data
                        break
                    }
                    if dir.path == "/" || FileManager.default.fileExists(atPath: dir.appendingPathComponent(".git").path) { break }
                    let parent = dir.deletingLastPathComponent()
                    if parent.path == dir.path || parent.path.isEmpty { break }
                    dir = parent
                }
            }
        }
        // Fast path: 0 JSON parses when no policy files exist, 1 decode when only one exists.
        if globalData == nil && localData == nil {
            return WorkspacePolicy()
        }
        let decoder = JSONDecoder()
        if let g = globalData, localData == nil {
            var pol = try decoder.decode(WorkspacePolicy.self, from: g)
            if pol.use_gravdex_bindings == false { pol.use_gravdex_bindings = nil }
            return pol
        }
        if globalData == nil, let l = localData {
            return try decoder.decode(WorkspacePolicy.self, from: l)
        }
        // Both global and local exist: validate both schemas and merge local keys over global.
        _ = try decoder.decode(WorkspacePolicy.self, from: globalData!)
        _ = try decoder.decode(WorkspacePolicy.self, from: localData!)
        var merged = (try JSONSerialization.jsonObject(with: globalData!) as? [String: Any]) ?? [:]
        if merged["use_gravdex_bindings"] as? Bool == false { merged.removeValue(forKey: "use_gravdex_bindings") }
        if let local = try JSONSerialization.jsonObject(with: localData!) as? [String: Any] {
            merged.merge(local) { _, new in new }
        }
        return try decoder.decode(WorkspacePolicy.self, from: JSONSerialization.data(withJSONObject: merged))
    }

    static func apply(
        cwd: String?,
        model: String?,
        effort: String?,
        sandbox: String,
        threadId: String?,
        permissionMode: CodexPermissionMode = .defaultMode,
        globalURL: URL = GravdexPaths.configDir.appendingPathComponent("codex-mcp-policy.json")
    ) throws -> (model: String?, effort: String?, threadId: String?, preventConcurrent: Bool, permissionMode: CodexPermissionMode, effectiveSandbox: String) {
        try apply(policy: loadPolicy(cwd: cwd, globalURL: globalURL), model: model, effort: effort, sandbox: sandbox, threadId: threadId, permissionMode: permissionMode)
    }

    static func apply(
        policy: WorkspacePolicy?,
        model: String?,
        effort: String?,
        sandbox: String,
        threadId: String?,
        permissionMode: CodexPermissionMode = .defaultMode
    ) throws -> (model: String?, effort: String?, threadId: String?, preventConcurrent: Bool, permissionMode: CodexPermissionMode, effectiveSandbox: String) {
        guard let pol = policy else {
            return (model, effort, threadId, true, permissionMode, permissionMode.effectiveSandbox(for: sandbox))
        }
        if pol.codex_disabled == true {
            throw NSError(domain: "GravdexPolicy", code: 403, userInfo: [
                NSLocalizedDescriptionKey: "Policy violation: Codex collaboration is disabled for this workspace (.codex-mcp-policy.json).",
            ])
        }
        var effectiveMode = permissionMode
        if let allowed = pol.allow_sandbox, !allowed.isEmpty {
            if sandbox == "workspace-write",
               effectiveMode == .fullAccess,
               !allowed.contains("danger-full-access"),
               allowed.contains("workspace-write") {
                effectiveMode = .ask
            }
            let effectiveSandbox = effectiveMode.effectiveSandbox(for: sandbox)
            if !allowed.contains(effectiveSandbox) {
                throw NSError(domain: "GravdexPolicy", code: 400, userInfo: [
                    NSLocalizedDescriptionKey: "Policy violation: sandbox '\(effectiveSandbox)' is not allowed (allowed: \(allowed.joined(separator: ", "))).",
                ])
            }
        }
        let effectiveSandbox = effectiveMode.effectiveSandbox(for: sandbox)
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
        return (effModel, effEffort, effThread, pol.prevent_concurrent_writers ?? true, effectiveMode, effectiveSandbox)
    }
}

// MARK: - Git Audit Helper

enum GitAudit {
    private static func stripTrailingNewlines(_ s: String) -> String {
        var out = s
        while out.last == "\n" || out.last == "\r" { out.removeLast() }
        return out
    }

    private static func terminateAndReap(_ p: Process) {
        if p.isRunning {
            p.terminate()
            let killDeadline = ProcessInfo.processInfo.systemUptime + 0.2
            while p.isRunning && ProcessInfo.processInfo.systemUptime < killDeadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }
        p.waitUntilExit()
    }

    static func runGit(_ args: [String], cwd: String, timeout: TimeInterval = 10) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: cwd)
        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            // A descendant may keep stdout open even after git exits.
            let deadline = ProcessInfo.processInfo.systemUptime + max(0.001, timeout)
            let fd = outPipe.fileHandleForReading.fileDescriptor
            var readable = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            var bytes = [UInt8](repeating: 0, count: 32768)
            var data = Data()
            var eof = false
            while true {
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                if remaining <= 0 { break }
                let ms = max(1, Int32(min(Double(Int32.max), ceil(remaining * 1000))))
                readable.revents = 0
                let ready = poll(&readable, 1, ms)
                if ready < 0 && errno == EINTR { continue }
                guard ready > 0 else { break }
                let n = Darwin.read(fd, &bytes, bytes.count)
                if n < 0 && errno == EINTR { continue }
                if n == 0 { eof = true; break }
                guard n > 0 else { break }
                data.append(bytes, count: n)
            }
            try? outPipe.fileHandleForReading.close()
            if !eof {
                terminateAndReap(p)
                return (1, "")
            }
            if p.isRunning {
                let exitDeadline = max(deadline, ProcessInfo.processInfo.systemUptime + 0.5)
                while p.isRunning && ProcessInfo.processInfo.systemUptime < exitDeadline {
                    Thread.sleep(forTimeInterval: 0.0005)
                }
                if p.isRunning {
                    terminateAndReap(p)
                    return (1, "")
                }
            }
            p.waitUntilExit()
            return (p.terminationStatus, String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self))
        } catch {
            return (1, "")
        }
    }

    private static func snapshotStatusWithRoot(cwd: String) -> (root: String, map: [String: (status: String, mtime: TimeInterval, size: Int64)])? {
        let (rcRoot, rootRaw) = runGit(["rev-parse", "--show-toplevel"], cwd: cwd)
        guard rcRoot == 0 else { return nil }
        let root = stripTrailingNewlines(rootRaw)
        guard !root.isEmpty else { return nil }
        let (rc, out) = runGit(["status", "--porcelain=v1", "-uall", "-z"], cwd: root)
        guard rc == 0 else { return nil }
        var map: [String: (String, TimeInterval, Int64)] = [:]
        var entries = out.split(separator: "\0").makeIterator()
        let rootPrefix = root.hasSuffix("/") ? root : root + "/"
        while let line = entries.next() {
            let utf8 = line.utf8
            guard utf8.count > 3 else { continue }
            let idx2 = utf8.index(utf8.startIndex, offsetBy: 2)
            let idx3 = utf8.index(after: idx2)
            let st = String(decoding: utf8[..<idx2], as: UTF8.self).trimmingCharacters(in: .whitespaces)
            let rel = String(decoding: utf8[idx3...], as: UTF8.self)
            if st.contains("R") || st.contains("C") { _ = entries.next() }
            let full = rootPrefix + rel
            var mtime: TimeInterval = 0
            var size: Int64 = 0
            var s = stat()
            if lstat(full, &s) == 0 {
                mtime = Double(s.st_mtimespec.tv_sec) + Double(s.st_mtimespec.tv_nsec) * 1e-9
                size = s.st_size
            }
            map[rel] = (st.isEmpty ? "M" : st, mtime, size)
        }
        return (root, map)
    }

    static func snapshotStatus(cwd: String) -> [String: (status: String, mtime: TimeInterval, size: Int64)]? {
        snapshotStatusWithRoot(cwd: cwd)?.map
    }

    static func computeDelta(cwd: String, before: [String: (status: String, mtime: TimeInterval, size: Int64)]?) -> ([ChangedFile], String) {
        guard let before = before, let current = snapshotStatusWithRoot(cwd: cwd) else {
            return ([], "")
        }
        let base = current.root
        let after = current.map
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
        let basePrefix = base.hasSuffix("/") ? base : base + "/"
        for (path, _) in before where after[path] == nil {
            var s = stat()
            let exists = lstat(basePrefix + path, &s) == 0
            changed.append(ChangedFile(path: path, status: exists ? "reverted_or_committed" : "D"))
        }
        changed.sort { $0.path < $1.path }
        guard !changed.isEmpty else { return ([], "") }
        // Chunk path arguments to avoid exceeding ARG_MAX (E2BIG) on huge deltas.
        let paths = changed.map(\.path)
        var statParts: [String] = []
        var chunk: [String] = []
        var chunkBytes = 0
        func flushChunk() {
            guard !chunk.isEmpty else { return }
            let (rcDiff, diffOut) = runGit(["--literal-pathspecs", "diff", "--stat", "--no-color", "--"] + chunk, cwd: base)
            if rcDiff == 0 {
                let trimmed = diffOut.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { statParts.append(trimmed) }
            }
            chunk.removeAll(keepingCapacity: true)
            chunkBytes = 0
        }
        for p in paths {
            let len = p.utf8.count + 1
            if !chunk.isEmpty && (chunk.count >= 500 || chunkBytes + len > 128 * 1024) {
                flushChunk()
            }
            chunk.append(p)
            chunkBytes += len
        }
        flushChunk()
        return (changed, statParts.joined(separator: "\n"))
    }
}

// MARK: - Job File Store

final class JobFileStore {
    let dir: URL
    private let lock = NSLock()
    private let stampedDir: StampedDirectory
    private var terminalCache: [String: (FileStamp, JobRecord)] = [:]
    private var listCache: (revision: UInt64, liveOwners: Set<Int32>, jobs: [JobRecord])?
    private let pruneQueue = DispatchQueue(label: "Gravdex.prune", qos: .utility)

    var bindings: BindingStore?

    private let wire: SessionBinding?

    init(dir: URL = GravdexPaths.jobsDir, bindings: BindingStore? = nil, wire: SessionBinding? = nil) {
        self.wire = wire
        self.bindings = bindings
        self.dir = dir
        self.stampedDir = StampedDirectory(dir, extension: "json")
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

    func writeJob(_ job: JobRecord) throws {
        guard belongsHere(job) else { throw POSIXError(.EINVAL) }
        if let id = job.binding_id, let bindings {
            return try bindings.withHistory(id) { try $0.jobs.writeJob(job) }
        }
        lock.lock()
        defer { lock.unlock() }
        let url = try jobURL(job.job_id)
        try GravdexPaths.atomicWriteJSON(job, to: url)
        if job.isTerminal, let stamp = FileStamp(url) {
            terminalCache[job.job_id] = (stamp, job)
        } else {
            terminalCache.removeValue(forKey: job.job_id)
        }
        listCache = nil
    }

    func matchesWire(_ other: SessionBinding) -> Bool {
        wire?.id == other.id && wire?.codex_thread_id == other.codex_thread_id &&
            wire?.previousThreadIds == other.previousThreadIds
    }

    private func belongsHere(_ job: JobRecord) -> Bool {
        guard let wire else { return true }
        return job.binding_id == wire.id && GravdexFmt.normPath(job.cwd) == wire.cwd &&
            (job.thread_id == nil || wire.ownsThread(job.thread_id!))
    }

    // If jobs/ becomes read-only mid-turn, --wait must still see the
    // completion. Stay inside the same wire and never recreate a deleted one.
    private func completionURL(_ id: String) -> URL {
        dir.deletingLastPathComponent().appendingPathComponent(".completion-\(id).json")
    }

    func saveCompletion(_ job: JobRecord) throws {
        guard let bindings, let id = job.binding_id, job.isTerminal, Self.validID(job.job_id) else {
            throw POSIXError(.EINVAL)
        }
        try bindings.withHistory(id) { files in
            let target = files.jobs
            try target.lock.withLock {
                guard target.belongsHere(job), FileStamp(try target.jobURL(job.job_id)) != nil else {
                    throw POSIXError(.ENOENT)
                }
                try GravdexPaths.atomicWriteJSON(job, to: target.completionURL(job.job_id), createParent: false)
                target.listCache = nil
            }
        }
    }

    private func recoveredCompletion(_ job: JobRecord) -> JobRecord? {
        guard wire != nil, job.status == "running" else { return nil }
        let file = completionURL(job.job_id)
        guard (try? WireHistory.check(file, directory: false)) == true,
              let data = try? GravdexPaths.readFileWithStamp(path: file.path)?.data,
              let saved = try? JSONDecoder().decode(JobRecord.self, from: data),
              belongsHere(saved), saved.job_id == job.job_id, saved.server_pid == job.server_pid,
              saved.started_at_ts == job.started_at_ts, saved.isTerminal else { return nil }
        return saved
    }

    private func readJobLocked(_ jobId: String, url: URL, stamp: FileStamp, checkOrphan: Bool, didMutate: inout Bool) -> JobRecord? {
        if let cached = terminalCache[jobId], cached.0 == stamp { return cached.1 }
        guard (try? WireHistory.check(url, directory: false)) == true,
              let loaded = try? GravdexPaths.readFileWithStamp(path: url.path),
              var job = try? JSONDecoder().decode(JobRecord.self, from: loaded.data),
              job.job_id == jobId, belongsHere(job), job.status == "running" || job.isTerminal else {
            terminalCache.removeValue(forKey: jobId)
            return nil
        }
        if let completion = recoveredCompletion(job) { return completion }
        var finalStamp = loaded.stamp
        if checkOrphan, job.status == "running", job.server_pid > 1, job.server_pid <= Int(Int32.max),
           !GravdexPaths.pidIsAlive(Int32(job.server_pid)) {
            job.status = "orphaned"
            job.phase = "failed"
            job.error = "Gravdex process (pid \(job.server_pid)) exited before job finished."
            job.progress_note = "Server exited"
            if (try? GravdexPaths.atomicWriteJSON(job, to: url, createParent: false)) != nil {
                finalStamp = FileStamp(url) ?? finalStamp
                didMutate = true
            }
        }
        if job.isTerminal { terminalCache[jobId] = (finalStamp, job) }
        return job
    }

    func readJob(_ jobId: String, checkOrphan: Bool = true) -> JobRecord? {
        try? readValidatedJob(jobId, checkOrphan: checkOrphan)
    }

    // A missing file can appear later. An invalid record must never complete a waiter.
    func storeForJob(_ id: String) -> JobFileStore {
        guard let bindings, Self.validID(id) else { return self }
        return bindings.withHistories { files in
            files.first { FileStamp($0.jobs.dir.appendingPathComponent(id + ".json")) != nil }?.jobs ?? self
        }
    }

    func readValidatedJob(_ jobId: String, checkOrphan: Bool = true) throws -> JobRecord? {
        let source = storeForJob(jobId)
        if source !== self { return try source.readValidatedJob(jobId, checkOrphan: checkOrphan) }
        lock.lock()
        defer { lock.unlock() }
        let url = try jobURL(jobId)
        guard let stamp = FileStamp(url) else {
            terminalCache.removeValue(forKey: jobId)
            return nil
        }
        var mutated = false
        let job = readJobLocked(jobId, url: url, stamp: stamp, checkOrphan: checkOrphan, didMutate: &mutated)
        if job == nil && FileStamp(url) == stamp { throw POSIXError(.EBADMSG) }
        if mutated { listCache = nil }
        return job
    }

    func listJobs(limit: Int = 60) -> [JobRecord] {
        guard let bindings else { return localJobs(limit: limit) }
        var all = localJobs(limit: limit)
        bindings.withHistories { files in
            for file in files { all += file.jobs.listJobs(limit: limit) }
        }
        all.sort(by: JobRecord.runningFirst)
        return Array(all.prefix(max(0, limit)))
    }

    private func localJobs(limit: Int) -> [JobRecord] {
        let cap = max(0, limit)
        lock.lock()
        defer { lock.unlock() }
        // A process can exit without touching its job file. Recheck owners,
        // while reusing the entire sorted snapshot until a file changes.
        if let listCache, stampedDir.stamp != nil, stampedDir.filesUnchanged(since: listCache.revision),
           listCache.liveOwners.allSatisfy(GravdexPaths.pidIsAlive) {
            let slice = listCache.jobs.prefix(cap)
            if wire != nil && slice.first?.status == "running" {
                return slice.map { recoveredCompletion($0) ?? $0 }.sorted(by: JobRecord.runningFirst)
            }
            return Array(slice)
        }
        let snap = stampedDir.snapshot()
        guard !snap.entries.isEmpty else {
            terminalCache.removeAll()
            listCache = (snap.revision, [], [])
            return []
        }
        var liveIds = Set<String>()
        liveIds.reserveCapacity(snap.entries.count)
        var items: [JobRecord] = []
        items.reserveCapacity(snap.entries.count)
        var mutated = false
        for (url, fileStamp) in snap.entries {
            let filename = url.lastPathComponent
            if filename.hasPrefix(".") { continue }
            let jid = url.deletingPathExtension().lastPathComponent
            guard Self.validID(jid) else { continue }
            liveIds.insert(jid)
            if let j = readJobLocked(jid, url: url, stamp: fileStamp, checkOrphan: true, didMutate: &mutated) {
                items.append(j)
            }
        }
        if terminalCache.count > liveIds.count {
            terminalCache = terminalCache.filter { liveIds.contains($0.key) }
        }
        items.sort(by: JobRecord.runningFirst)
        let owners = Set(items.prefix { $0.status == "running" }.compactMap { job in
            job.server_pid > 1 ? Int32(exactly: job.server_pid) : nil
        })
        listCache = mutated ? nil : (snap.revision, owners, items)
        return Array(items.prefix(cap))
    }

    func pruneOld(maxKeep: Int = 150) {
        pruneQueue.async {
            let fm = FileManager.default
            guard let files = try? fm.contentsOfDirectory(at: self.dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
            let ordered = files.filter { $0.pathExtension == "json" && !$0.lastPathComponent.hasPrefix(".") }.map {
                ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
            }.sorted { $0.1 > $1.1 }
            for (url, _) in ordered.dropFirst(max(0, maxKeep)) {
                let id = url.deletingPathExtension().lastPathComponent
                guard Self.validID(id) else { continue }
                self.lock.withLock {
                    guard let stamp = FileStamp(url) else {
                        self.terminalCache.removeValue(forKey: id)
                        return
                    }
                    var mutated = false
                    if self.readJobLocked(id, url: url, stamp: stamp, checkOrphan: true, didMutate: &mutated)?.isTerminal == true {
                        try? fm.removeItem(at: url)
                        self.terminalCache.removeValue(forKey: id)
                        self.listCache = nil
                    } else if mutated {
                        self.listCache = nil
                    }
                }
            }
            for file in files where file.lastPathComponent.hasSuffix(".events.jsonl") {
                let job = file.deletingPathExtension().deletingPathExtension().appendingPathExtension("json")
                if !fm.fileExists(atPath: job.path) { try? fm.removeItem(at: file) }
            }
        }
    }
}

// MARK: - Statistics for connected wires and standalone tasks

private struct TelemetryJSONScanner {
    let p: UnsafePointer<UInt8>
    let rawPtr: UnsafeRawPointer
    let end: Int
    var i: Int

    init(p: UnsafePointer<UInt8>, start: Int, end: Int) {
        self.p = p
        self.rawPtr = UnsafeRawPointer(p)
        self.end = end
        self.i = start
    }

    @inline(__always)
    static func bytesEqual(_ p: UnsafePointer<UInt8>, _ offset: Int, _ s: UnsafePointer<CChar>, _ len: Int) -> Bool {
        memcmp(p.advanced(by: offset), s, len) == 0
    }

    @inline(__always)
    static func hexVal(_ b: UInt8) -> UInt32? {
        if b >= 48 && b <= 57 { return UInt32(b - 48) }
        if b >= 65 && b <= 70 { return UInt32(b - 55) }
        if b >= 97 && b <= 102 { return UInt32(b - 87) }
        return nil
    }

    @inline(__always)
    static func parseHex4(_ p: UnsafePointer<UInt8>, at pos: Int, end: Int) -> UInt32? {
        guard pos + 4 <= end,
              let h0 = hexVal(p[pos]), let h1 = hexVal(p[pos + 1]),
              let h2 = hexVal(p[pos + 2]), let h3 = hexVal(p[pos + 3]) else { return nil }
        return (h0 << 12) | (h1 << 8) | (h2 << 4) | h3
    }

    @inline(__always)
    mutating func skipWS() {
        while i < end {
            let b = p[i]
            if b == 32 || b == 9 || b == 10 || b == 13 { i += 1 } else { break }
        }
    }

    mutating func scanStringRange() -> (start: Int, end: Int, escaped: Bool)? {
        guard i < end, p[i] == 34 else { return nil }
        i += 1
        let sStart = i
        var escaped = false
        while i < end {
            while i + 8 <= end {
                let w = rawPtr.loadUnaligned(fromByteOffset: i, as: UInt64.self)
                let x = w ^ 0x2222_2222_2222_2222
                let y = w ^ 0x5C5C_5C5C_5C5C_5C5C
                let lt20 = (w &- 0x2020_2020_2020_2020) & ~w
                let eq22 = (x &- 0x0101_0101_0101_0101) & ~x
                let eq5c = (y &- 0x0101_0101_0101_0101) & ~y
                if ((lt20 | eq22 | eq5c) & 0x8080_8080_8080_8080) == 0 {
                    i += 8
                    continue
                }
                break
            }
            guard i < end else { return nil }
            let b = p[i]
            if b == 34 {
                let sEnd = i
                i += 1
                return (sStart, sEnd, escaped)
            }
            if b == 92 {
                escaped = true
                i += 1
                guard i < end else { return nil }
                let e = p[i]
                if e == 117 {
                    guard Self.parseHex4(p, at: i + 1, end: end) != nil else { return nil }
                    i += 5
                } else if e == 34 || e == 92 || e == 47 || e == 98 || e == 102 || e == 110 || e == 114 || e == 116 {
                    i += 1
                } else {
                    return nil
                }
                continue
            }
            if b < 0x20 { return nil }
            i += 1
        }
        return nil
    }

    func decodeString(_ span: (start: Int, end: Int, escaped: Bool)) -> String? {
        if !span.escaped {
            if span.start == span.end { return "" }
            return String(decoding: UnsafeBufferPointer(start: p.advanced(by: span.start), count: span.end - span.start), as: UTF8.self)
        }
        var out: [UInt8] = []
        out.reserveCapacity(span.end - span.start)
        var q = span.start
        while q < span.end {
            let b = p[q]
            if b != 92 {
                out.append(b)
                q += 1
                continue
            }
            q += 1
            guard q < span.end else { return nil }
            let e = p[q]
            q += 1
            switch e {
            case 34: out.append(34)
            case 92: out.append(92)
            case 47: out.append(47)
            case 98: out.append(8)
            case 102: out.append(12)
            case 110: out.append(10)
            case 114: out.append(13)
            case 116: out.append(9)
            case 117:
                guard let u1 = Self.parseHex4(p, at: q, end: span.end) else { return nil }
                q += 4
                let scalarVal: UInt32
                if u1 >= 0xD800 && u1 <= 0xDBFF {
                    guard q + 6 <= span.end, p[q] == 92, p[q + 1] == 117,
                          let u2 = Self.parseHex4(p, at: q + 2, end: span.end), u2 >= 0xDC00 && u2 <= 0xDFFF else { return nil }
                    q += 6
                    scalarVal = 0x10000 + ((u1 - 0xD800) << 10) + (u2 - 0xDC00)
                } else if u1 >= 0xDC00 && u1 <= 0xDFFF {
                    return nil
                } else {
                    scalarVal = u1
                }
                guard let scalar = UnicodeScalar(scalarVal) else { return nil }
                for u in scalar.utf8 { out.append(u) }
            default:
                return nil
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    mutating func scanNumberSpan() -> Range<Int>? {
        let start = i
        if i < end && p[i] == 45 { i += 1 }
        guard i < end else { return nil }
        if p[i] == 48 {
            i += 1
        } else if p[i] >= 49 && p[i] <= 57 {
            i += 1
            while i < end && p[i] >= 48 && p[i] <= 57 { i += 1 }
        } else {
            return nil
        }
        if i < end && p[i] == 46 {
            i += 1
            guard i < end && p[i] >= 48 && p[i] <= 57 else { return nil }
            while i < end && p[i] >= 48 && p[i] <= 57 { i += 1 }
        }
        if i < end && (p[i] == 101 || p[i] == 69) {
            i += 1
            if i < end && (p[i] == 43 || p[i] == 45) { i += 1 }
            guard i < end && p[i] >= 48 && p[i] <= 57 else { return nil }
            while i < end && p[i] >= 48 && p[i] <= 57 { i += 1 }
        }
        return start..<i
    }

    func parseIntFromNumber(_ span: Range<Int>, allowFloat: Bool) -> Int? {
        var q = span.lowerBound
        let neg = p[q] == 45
        if neg { q += 1 }
        var val = 0
        var hasFractionOrExp = false
        while q < span.upperBound {
            let b = p[q]
            if b >= 48 && b <= 57 {
                let (mul, ov1) = val.multipliedReportingOverflow(by: 10)
                let (add, ov2) = mul.addingReportingOverflow(Int(b - 48))
                val = (ov1 || ov2) ? Int.max : add
                q += 1
            } else {
                hasFractionOrExp = true
                break
            }
        }
        if !hasFractionOrExp {
            return neg ? (val == 0 ? 0 : -val) : val
        }
        guard allowFloat else { return nil }
        let s = String(decoding: UnsafeBufferPointer(start: p.advanced(by: span.lowerBound), count: span.count), as: UTF8.self)
        guard let d = Double(s), d.isFinite else { return nil }
        if d >= Double(Int.max) { return Int.max }
        if d <= Double(Int.min) { return Int.min }
        return Int(d)
    }

    mutating func skipValue(depth: Int) -> Bool {
        guard depth <= 128 else { return false }
        if i < end && p[i] <= 32 { skipWS() }
        guard i < end else { return false }
        switch p[i] {
        case 34: return scanStringRange() != nil
        case 123: // '{'
            i += 1
            if i < end && p[i] <= 32 { skipWS() }
            if i < end && p[i] == 125 { i += 1; return true }
            while i < end {
                guard scanStringRange() != nil else { return false }
                if i < end && p[i] <= 32 { skipWS() }
                guard i < end && p[i] == 58 else { return false }
                i += 1
                guard skipValue(depth: depth + 1) else { return false }
                if i < end && p[i] <= 32 { skipWS() }
                guard i < end else { return false }
                if p[i] == 44 { i += 1; if i < end && p[i] <= 32 { skipWS() } }
                else if p[i] == 125 { i += 1; return true }
                else { return false }
            }
            return false
        case 91: // '['
            i += 1
            if i < end && p[i] <= 32 { skipWS() }
            if i < end && p[i] == 93 { i += 1; return true }
            while i < end {
                guard skipValue(depth: depth + 1) else { return false }
                if i < end && p[i] <= 32 { skipWS() }
                guard i < end else { return false }
                if p[i] == 44 { i += 1; if i < end && p[i] <= 32 { skipWS() } }
                else if p[i] == 93 { i += 1; return true }
                else { return false }
            }
            return false
        case 116: // true
            guard i + 4 <= end, p[i + 1] == 114, p[i + 2] == 117, p[i + 3] == 101 else { return false }
            i += 4
            return true
        case 102: // false
            guard i + 5 <= end, p[i + 1] == 97, p[i + 2] == 108, p[i + 3] == 115, p[i + 4] == 101 else { return false }
            i += 5
            return true
        case 110: // null
            guard i + 4 <= end, p[i + 1] == 117, p[i + 2] == 108, p[i + 3] == 108 else { return false }
            i += 4
            return true
        case 45, 48...57: return scanNumberSpan() != nil
        default: return false
        }
    }

    mutating func parseTokenCountValue() -> (valid: Bool, value: Int?) {
        if i < end && p[i] <= 32 { skipWS() }
        guard i < end else { return (false, nil) }
        let b = p[i]
        if b == 45 || (b >= 48 && b <= 57) {
            guard let span = scanNumberSpan() else { return (false, nil) }
            if let n = parseIntFromNumber(span, allowFloat: false) {
                return (true, max(0, n))
            }
            let s = String(decoding: UnsafeBufferPointer(start: p.advanced(by: span.lowerBound), count: span.count), as: UTF8.self)
            if let d = Double(s), d.isFinite, d.rounded(.towardZero) == d {
                if d <= 0 { return (true, 0) }
                if d >= Double(Int.max) { return (true, Int.max) }
                return (true, Int(d))
            }
            return (true, nil)
        }
        if b == 34 {
            guard let span = scanStringRange(), let s = decodeString(span) else { return (false, nil) }
            return (true, Int(s).map { max(0, $0) })
        }
        return (skipValue(depth: 2), nil)
    }

    func matchKey(_ span: (start: Int, end: Int, escaped: Bool), _ lit: UnsafePointer<CChar>, _ len: Int, firstByte: UInt8) -> Bool {
        if !span.escaped {
            let spanLen = span.end - span.start
            return spanLen == len && p[span.start] == firstByte && Self.bytesEqual(p, span.start, lit, len)
        }
        guard let decoded = decodeString(span) else { return false }
        let utf8 = decoded.utf8
        guard utf8.count == len else { return false }
        return decoded == String(cString: lit)
    }
}

private struct TelemetrySummary {
    let completed: Bool
    let date: String
    let durationMs: Int
    let model: String
    let effort: String
    let inputTokens: Int
    let cachedInputTokens: Int
    let outputTokens: Int
    let reasoningOutputTokens: Int
    let totalTokens: Int

    /// Strict RFC 8259 JSON object scanner that extracts only the fields needed for
    /// telemetry stats directly from UTF-8 bytes without allocating NSDictionary/NSString graphs.
    static func parse(bytes buf: UnsafeBufferPointer<UInt8>, range: Range<Int>) -> TelemetrySummary? {
        guard let p = buf.baseAddress else { return nil }
        var sc = TelemetryJSONScanner(p: p, start: range.lowerBound, end: range.upperBound)
        let end = range.upperBound

        if sc.i < end && p[sc.i] <= 32 { sc.skipWS() }
        guard sc.i < end && p[sc.i] == 123 /* '{' */ else { return nil }
        sc.i += 1
        if sc.i < end && p[sc.i] <= 32 { sc.skipWS() }

        var completed = true
        var dateValue: String?
        var timestampPrefix: String?
        var durationMs = 0
        var model = "unknown"
        var effort = ""
        var hasTokenUsage = false
        var inpCamel: Int?, inpSnake: Int?
        var cacCamel: Int?, cacSnake: Int?
        var outCamel: Int?, outSnake: Int?
        var reaCamel: Int?, reaSnake: Int?
        var totCamel: Int?, totSnake: Int?

        if sc.i < end && p[sc.i] == 125 {
            sc.i += 1
        } else {
            while sc.i < end {
                guard let keySpan = sc.scanStringRange() else { return nil }
                if sc.i < end && p[sc.i] <= 32 { sc.skipWS() }
                guard sc.i < end && p[sc.i] == 58 /* ':' */ else { return nil }
                sc.i += 1
                if sc.i < end && p[sc.i] <= 32 { sc.skipWS() }
                guard sc.i < end else { return nil }

                let keyLen = keySpan.end - keySpan.start
                let k0: UInt8 = (!keySpan.escaped && keyLen > 0) ? p[keySpan.start] : 0

                if (k0 == 115 && keyLen == 6 && TelemetryJSONScanner.bytesEqual(p, keySpan.start, "status", 6))
                    || (keySpan.escaped && sc.matchKey(keySpan, "status", 6, firstByte: 115)) {
                    if p[sc.i] == 34 {
                        guard let vSpan = sc.scanStringRange() else { return nil }
                        completed = sc.matchKey(vSpan, "completed", 9, firstByte: 99)
                    } else {
                        guard sc.skipValue(depth: 1) else { return nil }
                        completed = true
                    }
                } else if (k0 == 100 && keyLen == 4 && TelemetryJSONScanner.bytesEqual(p, keySpan.start, "date", 4))
                    || (keySpan.escaped && sc.matchKey(keySpan, "date", 4, firstByte: 100)) {
                    if p[sc.i] == 34 {
                        guard let vSpan = sc.scanStringRange(), let s = sc.decodeString(vSpan) else { return nil }
                        dateValue = s
                    } else {
                        guard sc.skipValue(depth: 1) else { return nil }
                        dateValue = nil
                    }
                } else if (k0 == 116 && keyLen == 9 && TelemetryJSONScanner.bytesEqual(p, keySpan.start, "timestamp", 9))
                    || (keySpan.escaped && sc.matchKey(keySpan, "timestamp", 9, firstByte: 116)) {
                    if p[sc.i] == 34 {
                        guard let vSpan = sc.scanStringRange() else { return nil }
                        if dateValue == nil {
                            if !vSpan.escaped {
                                let len = min(10, vSpan.end - vSpan.start)
                                timestampPrefix = String(decoding: UnsafeBufferPointer(start: p.advanced(by: vSpan.start), count: len), as: UTF8.self)
                            } else if let s = sc.decodeString(vSpan) {
                                timestampPrefix = String(s.prefix(10))
                            } else {
                                return nil
                            }
                        }
                    } else {
                        guard sc.skipValue(depth: 1) else { return nil }
                    }
                } else if (k0 == 100 && keyLen == 11 && TelemetryJSONScanner.bytesEqual(p, keySpan.start, "duration_ms", 11))
                    || (keySpan.escaped && sc.matchKey(keySpan, "duration_ms", 11, firstByte: 100)) {
                    if p[sc.i] == 45 || (p[sc.i] >= 48 && p[sc.i] <= 57) {
                        guard let numSpan = sc.scanNumberSpan() else { return nil }
                        durationMs = sc.parseIntFromNumber(numSpan, allowFloat: true) ?? 0
                    } else {
                        guard sc.skipValue(depth: 1) else { return nil }
                        durationMs = 0
                    }
                } else if (k0 == 109 && keyLen == 5 && TelemetryJSONScanner.bytesEqual(p, keySpan.start, "model", 5))
                    || (keySpan.escaped && sc.matchKey(keySpan, "model", 5, firstByte: 109)) {
                    if p[sc.i] == 34 {
                        guard let vSpan = sc.scanStringRange(), let s = sc.decodeString(vSpan) else { return nil }
                        let trimmed = s.trimmingCharacters(in: .whitespaces)
                        model = trimmed.isEmpty ? "unknown" : trimmed
                    } else {
                        guard sc.skipValue(depth: 1) else { return nil }
                        model = "unknown"
                    }
                } else if (k0 == 114 && keyLen == 16 && TelemetryJSONScanner.bytesEqual(p, keySpan.start, "reasoning_effort", 16))
                    || (keySpan.escaped && sc.matchKey(keySpan, "reasoning_effort", 16, firstByte: 114)) {
                    if p[sc.i] == 34 {
                        guard let vSpan = sc.scanStringRange(), let s = sc.decodeString(vSpan) else { return nil }
                        effort = s
                    } else {
                        guard sc.skipValue(depth: 1) else { return nil }
                        effort = ""
                    }
                } else if (k0 == 116 && keyLen == 11 && TelemetryJSONScanner.bytesEqual(p, keySpan.start, "token_usage", 11))
                    || (keySpan.escaped && sc.matchKey(keySpan, "token_usage", 11, firstByte: 116)) {
                    if p[sc.i] == 123 {
                        hasTokenUsage = true
                        inpCamel = nil; inpSnake = nil
                        cacCamel = nil; cacSnake = nil
                        outCamel = nil; outSnake = nil
                        reaCamel = nil; reaSnake = nil
                        totCamel = nil; totSnake = nil
                        sc.i += 1
                        if sc.i < end && p[sc.i] <= 32 { sc.skipWS() }
                        if sc.i < end && p[sc.i] == 125 {
                            sc.i += 1
                        } else {
                            while sc.i < end {
                                guard let tKey = sc.scanStringRange() else { return nil }
                                if sc.i < end && p[sc.i] <= 32 { sc.skipWS() }
                                guard sc.i < end && p[sc.i] == 58 else { return nil }
                                sc.i += 1
                                let tLen = tKey.end - tKey.start
                                let tk0: UInt8 = (!tKey.escaped && tLen > 0) ? p[tKey.start] : 0
                                if (tk0 == 105 && tLen == 11 && TelemetryJSONScanner.bytesEqual(p, tKey.start, "inputTokens", 11))
                                    || (tKey.escaped && sc.matchKey(tKey, "inputTokens", 11, firstByte: 105)) {
                                    let r = sc.parseTokenCountValue(); guard r.valid else { return nil }; inpCamel = r.value
                                } else if (tk0 == 105 && tLen == 12 && TelemetryJSONScanner.bytesEqual(p, tKey.start, "input_tokens", 12))
                                    || (tKey.escaped && sc.matchKey(tKey, "input_tokens", 12, firstByte: 105)) {
                                    let r = sc.parseTokenCountValue(); guard r.valid else { return nil }; inpSnake = r.value
                                } else if (tk0 == 99 && tLen == 17 && TelemetryJSONScanner.bytesEqual(p, tKey.start, "cachedInputTokens", 17))
                                    || (tKey.escaped && sc.matchKey(tKey, "cachedInputTokens", 17, firstByte: 99)) {
                                    let r = sc.parseTokenCountValue(); guard r.valid else { return nil }; cacCamel = r.value
                                } else if (tk0 == 99 && tLen == 19 && TelemetryJSONScanner.bytesEqual(p, tKey.start, "cached_input_tokens", 19))
                                    || (tKey.escaped && sc.matchKey(tKey, "cached_input_tokens", 19, firstByte: 99)) {
                                    let r = sc.parseTokenCountValue(); guard r.valid else { return nil }; cacSnake = r.value
                                } else if (tk0 == 111 && tLen == 12 && TelemetryJSONScanner.bytesEqual(p, tKey.start, "outputTokens", 12))
                                    || (tKey.escaped && sc.matchKey(tKey, "outputTokens", 12, firstByte: 111)) {
                                    let r = sc.parseTokenCountValue(); guard r.valid else { return nil }; outCamel = r.value
                                } else if (tk0 == 111 && tLen == 13 && TelemetryJSONScanner.bytesEqual(p, tKey.start, "output_tokens", 13))
                                    || (tKey.escaped && sc.matchKey(tKey, "output_tokens", 13, firstByte: 111)) {
                                    let r = sc.parseTokenCountValue(); guard r.valid else { return nil }; outSnake = r.value
                                } else if (tk0 == 114 && tLen == 21 && TelemetryJSONScanner.bytesEqual(p, tKey.start, "reasoningOutputTokens", 21))
                                    || (tKey.escaped && sc.matchKey(tKey, "reasoningOutputTokens", 21, firstByte: 114)) {
                                    let r = sc.parseTokenCountValue(); guard r.valid else { return nil }; reaCamel = r.value
                                } else if (tk0 == 114 && tLen == 23 && TelemetryJSONScanner.bytesEqual(p, tKey.start, "reasoning_output_tokens", 23))
                                    || (tKey.escaped && sc.matchKey(tKey, "reasoning_output_tokens", 23, firstByte: 114)) {
                                    let r = sc.parseTokenCountValue(); guard r.valid else { return nil }; reaSnake = r.value
                                } else if (tk0 == 116 && tLen == 11 && TelemetryJSONScanner.bytesEqual(p, tKey.start, "totalTokens", 11))
                                    || (tKey.escaped && sc.matchKey(tKey, "totalTokens", 11, firstByte: 116)) {
                                    let r = sc.parseTokenCountValue(); guard r.valid else { return nil }; totCamel = r.value
                                } else if (tk0 == 116 && tLen == 12 && TelemetryJSONScanner.bytesEqual(p, tKey.start, "total_tokens", 12))
                                    || (tKey.escaped && sc.matchKey(tKey, "total_tokens", 12, firstByte: 116)) {
                                    let r = sc.parseTokenCountValue(); guard r.valid else { return nil }; totSnake = r.value
                                } else {
                                    guard sc.skipValue(depth: 2) else { return nil }
                                }
                                if sc.i < end && p[sc.i] <= 32 { sc.skipWS() }
                                guard sc.i < end else { return nil }
                                if p[sc.i] == 44 { sc.i += 1; if sc.i < end && p[sc.i] <= 32 { sc.skipWS() } }
                                else if p[sc.i] == 125 { sc.i += 1; break }
                                else { return nil }
                            }
                        }
                    } else {
                        guard sc.skipValue(depth: 1) else { return nil }
                        hasTokenUsage = false
                    }
                } else {
                    guard sc.skipValue(depth: 1) else { return nil }
                }

                if sc.i < end && p[sc.i] <= 32 { sc.skipWS() }
                guard sc.i < end else { return nil }
                if p[sc.i] == 44 /* ',' */ {
                    sc.i += 1
                    if sc.i < end && p[sc.i] <= 32 { sc.skipWS() }
                } else if p[sc.i] == 125 /* '}' */ {
                    sc.i += 1
                    break
                } else {
                    return nil
                }
            }
        }
        if sc.i < end && p[sc.i] <= 32 { sc.skipWS() }
        guard sc.i == end else { return nil }

        let inp = hasTokenUsage ? (inpCamel ?? inpSnake ?? 0) : 0
        let cac = hasTokenUsage ? (cacCamel ?? cacSnake ?? 0) : 0
        let out = hasTokenUsage ? (outCamel ?? outSnake ?? 0) : 0
        let rea = hasTokenUsage ? (reaCamel ?? reaSnake ?? 0) : 0
        let tot: Int
        if hasTokenUsage {
            if let t = totCamel ?? totSnake {
                tot = t
            } else {
                let (sum, overflow) = inp.addingReportingOverflow(out)
                tot = overflow ? Int.max : sum
            }
        } else {
            tot = 0
        }

        return TelemetrySummary(
            completed: completed,
            date: dateValue ?? timestampPrefix ?? "",
            durationMs: durationMs,
            model: model,
            effort: effort,
            inputTokens: inp,
            cachedInputTokens: cac,
            outputTokens: out,
            reasoningOutputTokens: rea,
            totalTokens: tot
        )
    }
}

final class TelemetryStore {
    var bindings: BindingStore?
    private var projectRecords: [URL: LineCache<TelemetrySummary>] = [:]
    private var projectStamps: [URL: FileStamp] = [:]
    let fileURL: URL
    private let filePath: String
    private let lock = NSLock()

    init(fileURL: URL = GravdexPaths.telemetryFile) {
        self.fileURL = fileURL
        self.filePath = fileURL.path
    }

    func appendRecord(
        bindingId: String? = nil,
        callId: String? = nil,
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
            "call_id": callId ?? UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased(),
            "timestamp": now,
            "date": String(now.prefix(10)),
            "tool": tool,
            "status": status,
            "model": model,
            "reasoning_effort": effort,
            "sandbox": sandbox,
            "effective_sandbox": sandbox,
            "cwd": cwd,
            "duration_ms": durationMs,
            "prompt_preview": String(GravdexFmt.redactSensitive(promptPreview).prefix(240)),
            "summary_preview": String(GravdexFmt.redactSensitive(summaryPreview).prefix(360)),
            "steps": steps.map { $0.toDict() },
            "changed_files": changedFiles.map { $0.toDict() },
            "diff_stat": diffStat,
        ]
        if let tid = threadId { rec["thread_id"] = tid }
        if let tier = serviceTier { rec["service_tier"] = tier }
        if let jid = jobId { rec["job_id"] = jid }
        if let tok = tokenUsage { rec["token_usage"] = tok.toDict() }
        if let err = error { rec["error"] = GravdexFmt.redactSensitive(err) }

        if let bindingId {
            rec["binding_id"] = bindingId
            do {
                let data = try JSONSerialization.data(withJSONObject: rec)
                guard let bindings else { throw POSIXError(.ENOENT) }
                try bindings.withHistory(bindingId) { try GravdexPaths.appendJSONLine(data, to: $0.telemetry) }
            } catch {
                NSLog("Gravdex: wire statistics not saved: %@", error.localizedDescription)
            }
            return
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rec) else { return }
        lock.withLock {
            try? records.append(data, to: fileURL, maximum: 2000)
            cached = nil
        }
    }

    private let records = LineCache<TelemetrySummary>(decodeBytes: TelemetrySummary.parse)
    private var cached: (
        stamp: FileStamp?,
        dirs: ProjectDirectorySnapshot,
        dayStart: time_t,
        dayEnd: time_t,
        tzCheckedAt: time_t,
        year: Int32,
        month: Int32,
        day: Int32,
        limit: Int,
        stats: TelemetryStats,
        history: [JobRecord]
    )?

    func clear() -> Int {
        lock.withLock {
            (try? GravdexPaths.withFileLock(url: fileURL) {
                let count = try records.read(fileURL).count
                try? FileManager.default.removeItem(at: fileURL)
                records.reset()
                cached = nil
                return count
            }) ?? 0
        }
    }

    private static func formatDay(_ year: Int32, _ month: Int32, _ day: Int32) -> (key: String, label: String) {
        let y = Int(year)
        let m = Int(month)
        let d = Int(day)
        let bytes: [UInt8] = [
            UInt8(48 + (y / 1000) % 10),
            UInt8(48 + (y / 100) % 10),
            UInt8(48 + (y / 10) % 10),
            UInt8(48 + y % 10),
            45,
            UInt8(48 + (m / 10) % 10),
            UInt8(48 + m % 10),
            45,
            UInt8(48 + (d / 10) % 10),
            UInt8(48 + d % 10),
        ]
        let key = String(decoding: bytes, as: UTF8.self)
        let label = String(decoding: bytes[5...9], as: UTF8.self)
        return (key, label)
    }

    private static func localDayBounds(for localTm: tm) -> (start: time_t, end: time_t) {
        var s = localTm
        s.tm_hour = 0; s.tm_min = 0; s.tm_sec = 0; s.tm_isdst = -1
        let start = mktime(&s)
        var e = localTm
        e.tm_mday += 1
        e.tm_hour = 0; e.tm_min = 0; e.tm_sec = 0; e.tm_isdst = -1
        let end = mktime(&e)
        return (start, end)
    }

    func computeStatsAndHistory(limit: Int = 60) -> (TelemetryStats, [JobRecord]) {
        let cap = max(0, limit)
        let urls = bindings?.withHistories { $0.map(\.telemetry) } ?? []
        lock.lock()
        defer { lock.unlock() }
        var stamps: [URL: FileStamp] = [:]
        for url in urls { stamps[url] = FileStamp(url) }
        if stamps != projectStamps {
            projectStamps = stamps
            projectRecords = projectRecords.filter { stamps[$0.key] != nil }
            cached = nil
        }
        var nowSec = time(nil)
        if let hit = cached,
           cap <= hit.limit,
           nowSec >= hit.dayStart && nowSec < hit.dayEnd,
           (nowSec - hit.tzCheckedAt) < 5,
           hit.dirs.unchanged() {
            if cap == hit.limit { return (hit.stats, hit.history) }
            return (hit.stats, Array(hit.history.prefix(cap)))
        }

        let stamp = FileStamp(path: filePath)
        var localTm = tm()
        localtime_r(&nowSec, &localTm)
        if var hit = cached,
           hit.stamp == stamp,
           hit.year == localTm.tm_year,
           hit.month == localTm.tm_mon,
           hit.day == localTm.tm_mday,
           cap <= hit.limit {
            let bounds = Self.localDayBounds(for: localTm)
            let dirs = ProjectDirectorySnapshot()
            dirs.watchInput(filePath, stamp: stamp)
            hit.dirs = dirs
            hit.dayStart = bounds.start
            hit.dayEnd = bounds.end
            hit.tzCheckedAt = nowSec
            cached = hit
            if cap == hit.limit { return (hit.stats, hit.history) }
            return (hit.stats, Array(hit.history.prefix(cap)))
        }

        var raw: [TelemetrySummary]
        let readStamp: FileStamp?
        var readSucceeded: Bool
        if stamp == nil {
            records.reset()
            raw = []
            readStamp = nil
            readSucceeded = true
        } else if let loaded = try? GravdexPaths.withFileLock(url: fileURL, { try records.readWithStamp(fileURL) }) {
            raw = loaded.values
            readStamp = loaded.stamp
            readSucceeded = true
        } else {
            raw = []
            readStamp = nil
            readSucceeded = false
        }

        for url in stamps.keys {
            let cache = projectRecords[url] ?? LineCache<TelemetrySummary>(decodeBytes: TelemetrySummary.parse)
            projectRecords[url] = cache
            if let values = try? cache.read(url) { raw += values }
            else { readSucceeded = false }
        }
        var stats = TelemetryStats()
        var durations: [Int] = []
        durations.reserveCapacity(raw.count)
        var modelMap: [String: (calls: Int, tokens: Int, efforts: [String: Int])] = [:]

        // Build last 7 calendar days via POSIX localtime/mktime (zero DateFormatter/Calendar allocations).
        var dayKeys: [String] = []
        dayKeys.reserveCapacity(7)
        var dayLabels: [String] = []
        dayLabels.reserveCapacity(7)
        var dayIndexByKey: [String: Int] = [:]
        dayIndexByKey.reserveCapacity(7)
        for offset in Int32(-6)...Int32(0) {
            var dayTm = localTm
            dayTm.tm_hour = 12
            dayTm.tm_min = 0
            dayTm.tm_sec = 0
            dayTm.tm_isdst = -1
            dayTm.tm_mday += offset
            _ = mktime(&dayTm)
            let formatted = Self.formatDay(dayTm.tm_year + 1900, dayTm.tm_mon + 1, dayTm.tm_mday)
            dayIndexByKey[formatted.key] = dayKeys.count
            dayKeys.append(formatted.key)
            dayLabels.append(formatted.label)
        }
        let today = dayKeys.last ?? Self.formatDay(localTm.tm_year + 1900, localTm.tm_mon + 1, localTm.tm_mday).key
        var dayCalls = [Int](repeating: 0, count: dayKeys.count)
        var dayTokens = [Int](repeating: 0, count: dayKeys.count)
        var dayFailed = [Int](repeating: 0, count: dayKeys.count)

        @inline(__always) func add(_ lhs: Int, _ rhs: Int) -> Int {
            let (sum, overflow) = lhs.addingReportingOverflow(rhs)
            return overflow ? Int.max : sum
        }

        stats.totalCalls = raw.count
        for r in raw {
            if r.completed { stats.successCount += 1 } else { stats.failedCount += 1 }
            if r.date == today { stats.todayCalls += 1 }
            if r.durationMs > 0 { durations.append(r.durationMs) }

            stats.totalTokens = add(stats.totalTokens, r.totalTokens)
            stats.inputTokens = add(stats.inputTokens, r.inputTokens)
            stats.cachedInputTokens = add(stats.cachedInputTokens, r.cachedInputTokens)
            stats.outputTokens = add(stats.outputTokens, r.outputTokens)
            stats.reasoningOutputTokens = add(stats.reasoningOutputTokens, r.reasoningOutputTokens)

            if let dayIdx = dayIndexByKey[r.date] {
                dayCalls[dayIdx] += 1
                dayTokens[dayIdx] = add(dayTokens[dayIdx], r.totalTokens)
                if !r.completed { dayFailed[dayIdx] += 1 }
            }

            var mb = modelMap[r.model] ?? (0, 0, [:])
            mb.calls += 1
            mb.tokens = add(mb.tokens, r.totalTokens)
            if !r.effort.isEmpty { mb.efforts[r.effort, default: 0] += 1 }
            modelMap[r.model] = mb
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
        stats.daily7d = (0..<dayKeys.count).map { idx in
            DailyTrendItem(date: dayKeys[idx], label: dayLabels[idx], calls: dayCalls[idx], tokens: dayTokens[idx], failed: dayFailed[idx])
        }
        stats.byModel = modelMap.map { k, v in
            ModelBucket(model: k, calls: v.calls, totalTokens: v.tokens, efforts: v.efforts)
        }.sorted {
            if $0.calls != $1.calls { return $0.calls > $1.calls }
            if $0.totalTokens != $1.totalTokens { return $0.totalTokens > $1.totalTokens }
            return $0.model < $1.model
        }

        // Only deserialize full JSON objects for the trailing `cap` valid records shown in history.
        var hist: [JobRecord] = []
        hist.reserveCapacity(min(cap, raw.count))
        if readSucceeded && cap > 0 {
            for source in [records] + Array(projectRecords.values) {
                source.forEachTrailingValidLine(limit: cap) { lineData in
                    guard let r = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else { return }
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
                    let durMs = (r["duration_ms"] as? Int) ?? (r["duration_ms"] as? Double).map(GravdexFmt.nonnegativeInt) ?? 0
                    hist.append(
                        JobRecord(
                            job_id: jid,
                            binding_id: r["binding_id"] as? String,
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
                            elapsed_ms: durMs,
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
            }
            if !projectRecords.isEmpty {
                hist.sort { $0.started_at_ts > $1.started_at_ts }
                if hist.count > cap { hist.removeLast(hist.count - cap) }
            }
        }
        if readSucceeded {
            let bounds = Self.localDayBounds(for: localTm)
            let dirs = ProjectDirectorySnapshot()
            dirs.watchInput(filePath, stamp: readStamp)
            cached = (readStamp, dirs, bounds.start, bounds.end, nowSec, localTm.tm_year, localTm.tm_mon, localTm.tm_mday, cap, stats, hist)
        }
        return (stats, hist)
    }
}

// MARK: - Session Bindings & Bidirectional Bridge Store

final class BindingStore {
    private let lock = NSLock()
    let bindingsURL: URL
    let agySessionsURL: URL
    let runtimeCtxURL: URL
    let projectsDir: URL
    private let bindingsPath: String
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
        runtimeCtxURL: URL = GravdexPaths.runtimeCtxFile,
        projectsDir: URL = GravdexPaths.projectsDir,
        databaseURL: URL = GravdexPaths.agyDatabase,
        annotationsDir: URL = GravdexPaths.annotationsDir,
        syncEnabled: Bool = true,
        languageProvider: @escaping () -> AppLanguage = { GravdexL10n.current }
    ) {
        self.bindingsURL = bindingsURL
        self.bindingsPath = bindingsURL.path
        self.agySessionsURL = agySessionsURL
        sessionsPath = agySessionsURL.path
        self.runtimeCtxURL = runtimeCtxURL
        self.projectsDir = projectsDir
        self.syncEnabled = syncEnabled
        self.languageProvider = languageProvider
        projectIndex = StampedDirectory(projectsDir, extension: "json")
        catalog = AgyCatalog(database: databaseURL, annotations: annotationsDir)
        let initial = loadDocument()
        if initial.pendingRemoval != nil || initial.deferredRemovals != nil {
            do {
                try GravdexPaths.withFileLock(url: bindingsURL) {
                    var doc = try loadDocLocked()
                    var remaining: [WireHistory.Removal] = []
                    for item in (doc.deferredRemovals ?? []) + [doc.pendingRemoval].compactMap({ $0 }) {
                        guard !doc.bindings.contains(where: { $0.id == item.id }) else { continue }
                        do {
                            try history.remove(item)
                            if syncEnabled {
                                _ = GeminiSync.syncProject(cwd: item.cwd, bindings: doc.bindings,
                                                           disabledConversations: Set(doc.disabled_conversations))
                            }
                        } catch {
                            remaining.append(item)
                            NSLog("Gravdex: history cleanup deferred: %@", error.localizedDescription)
                        }
                    }
                    doc.pendingRemoval = nil
                    doc.deferredRemovals = remaining.isEmpty ? nil : remaining
                    try GravdexPaths.atomicWriteJSON(history.index(doc), to: bindingsURL)
                    cachedDoc = nil
                }
            } catch {
                NSLog("Gravdex: pending history cleanup failed: %@", error.localizedDescription)
            }
        }
    }

    func loadDocument() -> BindingsDocument {
        lock.lock()
        defer { lock.unlock() }
        return (try? readSnapshotLocked()) ?? BindingsDocument()
    }

    var activeIDs: Set<String> { Set(loadDocument().bindings.map(\.id)) }

    private var cachedDoc: (FileStamp, BindingsDocument)?
    private let history = WireHistory()

    // The index lock also serializes every project write against disconnect,
    // including CLI processes that have cached an older binding.
    func withHistory<T>(_ id: String, _ body: (WireHistory.Files) throws -> T) throws -> T {
        try lock.withLock {
            try GravdexPaths.withFileLock(url: bindingsURL) {
                guard let wire = try loadDocLocked().bindings.first(where: { $0.id == id }) else { throw POSIXError(.ENOENT) }
                guard let files = try history.files(wire) else { throw POSIXError(.ENOENT) }
                return try body(files)
            }
        }
    }

    func withHistories<T>(_ body: ([WireHistory.Files]) throws -> T) rethrows -> T {
        let files = lock.withLock {
            ((try? readSnapshotLocked())?.bindings ?? []).compactMap { try? history.files($0) }
        }
        return try body(files)
    }

    // A writer updates binding.json and then the routing index. A cache miss
    // must read both under the writer's lock, including in a new CLI process.
    private func readSnapshotLocked() throws -> BindingsDocument {
        guard let stamp = FileStamp(path: bindingsPath) else {
            cachedDoc = nil
            return BindingsDocument()
        }
        if let cachedDoc, cachedDoc.0 == stamp { return cachedDoc.1 }
        return try GravdexPaths.withFileLock(url: bindingsURL) { try loadDocLocked() }
    }

    private func loadDocLocked() throws -> BindingsDocument {
        let quick = FileStamp(path: bindingsPath)
        if let cachedDoc, cachedDoc.0 == quick { return cachedDoc.1 }
        guard quick != nil else {
            cachedDoc = nil
            return BindingsDocument()
        }
        do {
            guard let loaded = try GravdexPaths.readFileWithStamp(path: bindingsPath) else {
                cachedDoc = nil
                return BindingsDocument()
            }
            let doc = try history.restore(JSONDecoder().decode(BindingsDocument.self, from: loaded.data))
            cachedDoc = (loaded.stamp, doc)
            return doc
        } catch {
            cachedDoc = nil
            NSLog("Gravdex: failed to load bindings: %@", error.localizedDescription)
            throw error
        }
    }

    private func finishRemoval(_ doc: inout BindingsDocument) throws {
        guard let removal = doc.pendingRemoval else { return }
        guard !doc.bindings.contains(where: { $0.id == removal.id }) else { throw POSIXError(.EINVAL) }
        do {
            try history.remove(removal)
            doc.pendingRemoval = nil
            try GravdexPaths.atomicWriteJSON(history.index(doc), to: bindingsURL)
            cachedDoc = FileStamp(path: bindingsPath).map { ($0, doc) }
        } catch {
            cachedDoc = nil
            throw NSError(domain: "GravdexHistory", code: 500, userInfo: [NSLocalizedDescriptionKey:
                t("已断开，未能完成清理。重启后将重试。", "Disconnected. Cleanup will retry on restart.") +
                "\n" + removal.cwd + "/gravdex/" + removal.id])
        }
    }

    private func editDocument<T>(projects: ((BindingsDocument) -> [String])? = nil,
                                 didSync: ((String, GeminiSyncOutcome) -> Void)? = nil,
                                 _ changes: (inout BindingsDocument) throws -> T) throws -> T {
        try GravdexPaths.withFileLock(url: bindingsURL) {
            var doc = try loadDocLocked()
            if let pending = doc.pendingRemoval {
                doc.deferredRemovals = (doc.deferredRemovals ?? []) + [pending]
                doc.pendingRemoval = nil
            }
            let previous = projects?(doc) ?? []
            let before = doc.bindings
            let result = try changes(&doc)
            doc.updated_at = GravdexFmt.nowISO()
            let removed = before.first { old in !doc.bindings.contains { $0.id == old.id } }
            let changed = doc.bindings.filter { !before.contains($0) }
            doc.pendingRemoval = try removed.flatMap { try history.removal($0) }
            var saved: [SessionBinding] = []
            do {
                for wire in changed {
                    try history.save(wire, new: !before.contains { $0.id == wire.id })
                    saved.append(wire)
                }
                try GravdexPaths.atomicWriteJSON(history.index(doc), to: bindingsURL)
                for wire in saved { history.committed(wire) }
            } catch {
                cachedDoc = nil
                for wire in saved {
                    if let old = before.first(where: { $0.id == wire.id }) { try? history.save(old) }
                    else if let folder = try? history.directory(wire) { try? FileManager.default.removeItem(at: folder) }
                }
                throw error
            }
            if let postStamp = FileStamp(path: bindingsPath) {
                cachedDoc = (postStamp, doc)
            } else {
                cachedDoc = nil
            }
            var failed: [String] = []
            for cwd in Set(previous + (projects?(doc) ?? [])) {
                let outcome = syncEnabled ? GeminiSync.syncProject(cwd: cwd, bindings: doc.bindings,
                    disabledConversations: Set(doc.disabled_conversations)) : .skipped
                didSync?(cwd, outcome)
                if syncEnabled && outcome == .skipped && GravdexFmt.isProjectDirectory(cwd) { failed.append(cwd) }
            }
            try finishRemoval(&doc)
            if didSync == nil && !failed.isEmpty {
                throw NSError(domain: "GravdexGeminiSync", code: 500, userInfo: [NSLocalizedDescriptionKey:
                    t("连线变更已保存，但未能同步 GEMINI.md：" + failed.joined(separator: "、"),
                      "Wire saved, but failed to sync GEMINI.md: " + failed.joined(separator: ", "))])
            }
            return result
        }
    }

    // Background retries must not re-enable a paused session or change a newer wire.
    func checkAvailable(_ pair: WireProposal) throws {
        try validateProject(agyId: pair.agy.id, codexId: pair.codex.id,
                            cwd: pair.agy.workspace_path, codexCwd: pair.codex.cwd)
        try lock.withLock {
            try checkAvailable(agy: pair.agy.id, codex: pair.codex.id, in: readSnapshotLocked())
        }
    }

    private func checkAvailable(agy: String, codex: String, in doc: BindingsDocument) throws {
        guard !doc.disabled_conversations.contains(agy),
              !doc.bindings.contains(where: { $0.agy_conversation_id == agy || $0.codex_thread_id == codex }) else {
            throw Self.denied(t("会话状态已改变，请重新选择。", "Session changed. Please select it again."))
        }
    }

    private func validateProject(agyId: String, codexId: String, cwd: String, codexCwd: String?) throws {
        guard !agyId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !codexId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              GravdexFmt.isProjectDirectory(cwd) else {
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
        if let row = source.rows.first(where: { $0.id == agyId }) {
            let pid = row.projectId
            guard !["outside-of-project", "default-cli-project"].contains(pid) else {
                throw Self.denied(t("仅支持项目级会话连线。", "Only project-scoped sessions can be wired."))
            }
            let workspace = row.workspacePaths.first(where: GravdexFmt.isProjectDirectory)
                ?? loadProjects()[pid]?.path.nonempty.flatMap { GravdexFmt.isProjectDirectory($0) ? $0 : nil }
                ?? row.workspacePath.nonempty
            if let workspace, GravdexFmt.normPath(workspace) != GravdexFmt.normPath(cwd) {
                throw Self.denied(t(
                    "仅支持同项目连线：Antigravity 当前属于「\(workspace)」，所选目录为「\(cwd)」。请刷新后重新选择。",
                    "Same-project wiring only: Antigravity belongs to \"\(workspace)\", not \"\(cwd)\". Refresh and try again."
                ))
            }
        } else if let row = sessionRows().first(where: { $0["id"] as? String == agyId }) {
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
    }

    func upsertBinding(
        agyId: String,
        agyTitle: String,
        codexId: String,
        codexTitle: String,
        cwd: String,
        model: String?,
        effort: String?,
        enabled: Bool = true, codexCwd: String? = nil, serviceTier: String? = nil,
        permissionMode: CodexPermissionMode? = nil,
        rules: WireRules? = nil, commitNewWire: (() throws -> Void)? = nil
    ) throws -> SessionBinding {
        if let reason = rules?.validationError(languageProvider()) { throw Self.denied(reason) }
        try validateProject(agyId: agyId, codexId: codexId, cwd: cwd, codexCwd: codexCwd)
        lock.lock()
        defer { lock.unlock() }
        return try editDocument(projects: { $0.bindings.filter { $0.agy_conversation_id == agyId }.map(\.cwd) }) { doc in
            if commitNewWire != nil { try checkAvailable(agy: agyId, codex: codexId, in: doc) }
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
            if let other = doc.bindings.first(where: { $0.codex_thread_id == codexId && GravdexFmt.normPath($0.cwd) != GravdexFmt.normPath(cwd) }) {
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
                if let permissionMode { b.permission_mode = permissionMode.rawValue }
                if let rules { b.collaboration = rules }
                b.enabled = enabled
                b.updated_at = now
                doc.bindings[idx] = b
                result = b
            } else {
                result = SessionBinding(
                    id: "wire-\(UUID().uuidString.lowercased())",
                    agy_conversation_id: agyId,
                    agy_title: agyTitle.isEmpty ? String(agyId.prefix(8)) : agyTitle,
                    codex_thread_id: codexId,
                    codex_title: codexTitle.isEmpty ? String(codexId.prefix(8)) : codexTitle,
                    cwd: normCwd,
                    model: model?.isEmpty == true ? nil : model,
                    reasoning_effort: effort?.isEmpty == true ? nil : effort,
                    service_tier: serviceTier?.isEmpty == true ? nil : serviceTier,
                    permission_mode: permissionMode?.rawValue,
                    enabled: enabled,
                    created_at: now,
                    updated_at: now,
                    last_activity_at: nil,
                    message_count: 0, collaboration: rules ?? WireRules()
                )
                doc.bindings.insert(result, at: 0)
            }
            if enabled {
                doc.disabled_conversations.removeAll { $0 == agyId }
            }
            // The document is still a local copy. Only now do we hold the file
            // lock and know the new wire can commit without replacing another.
            try commitNewWire?()
            return result
        }
    }

    func updateRules(id: String, rules: WireRules) throws -> SessionBinding {
        if let reason = rules.validationError(languageProvider()) { throw Self.denied(reason) }
        return try lock.withLock {
            try editDocument(projects: { $0.bindings.filter { $0.id == id }.map(\.cwd) }) { doc in
                guard let i = doc.bindings.firstIndex(where: { $0.id == id }) else {
                    throw Self.denied(t("连线已断开。", "Wire is disconnected."))
                }
                doc.bindings[i].collaboration = rules
                doc.bindings[i].updated_at = GravdexFmt.nowISO()
                return doc.bindings[i]
            }
        }
    }

    @discardableResult
    func deleteBinding(id: String) throws -> SessionBinding {
        lock.lock()
        defer { lock.unlock() }
        return try editDocument(projects: { $0.bindings.filter { $0.id == id }.map(\.cwd) }) { doc in
            let matches = doc.bindings.filter { $0.id == id }
            guard matches.count == 1, let removed = matches.first else { throw POSIXError(.ENOENT) }
            doc.bindings.removeAll { $0.id == id }
            return removed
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
        let disabledSet = Set(doc.disabled_conversations)
        let active = doc.bindings.filter { $0.enabled && !disabledSet.contains($0.agy_conversation_id) }
        var groups: [String: [SessionBinding]] = [:]
        for wire in active {
            let norm = GravdexFmt.normPath(wire.cwd)
            guard !norm.isEmpty else { continue }
            groups[norm, default: []].append(wire)
        }
        return lock.withLock {
            syncCache = syncCache.filter { groups[$0.key] != nil }
            var synced = Set<String>()
            for (normPath, wires) in groups {
                let url = URL(fileURLWithPath: normPath).appendingPathComponent("GEMINI.md")
                // Use lstat-based stamp to match GeminiSync.isCurrent symlink rejection.
                let stamp = FileStamp(linkPath: url.path)
                let ok: Bool
                if let cached = syncCache[normPath], cached.0 == stamp && cached.1 == wires {
                    ok = cached.2
                } else {
                    ok = GeminiSync.isCurrent(file: url, active: wires)
                    syncCache[normPath] = (stamp, wires, ok)
                }
                if ok {
                    synced.insert(normPath)
                    for w in wires { synced.insert(w.cwd) }
                }
            }
            return synced
        }
    }

    func syncBinding(id: String) throws -> GeminiSyncOutcome {
        try lock.withLock {
            try GravdexPaths.withFileLock(url: bindingsURL) {
                let doc = try loadDocLocked()
                guard let wire = doc.bindings.first(where: { $0.id == id }) else { throw Self.denied(t("连线已断开。", "Wire is disconnected.")) }
                guard syncEnabled, wire.enabled, !doc.disabled_conversations.contains(wire.agy_conversation_id) else { return .skipped }
                try history.syncRules(wire)
                return GeminiSync.syncProject(cwd: wire.cwd, bindings: doc.bindings, disabledConversations: Set(doc.disabled_conversations))
            }
        }
    }

    func updateBindingConfig(id: String, model: String?, effort: String?, serviceTier: String?, permissionMode: CodexPermissionMode? = nil) throws -> (SessionBinding, GeminiSyncOutcome) {
        try lock.withLock {
            var outcome = GeminiSyncOutcome.skipped
            let wire = try editDocument(projects: { $0.bindings.filter { $0.id == id }.map(\.cwd) },
                                        didSync: { _, state in outcome = state }) { doc in
                guard let i = doc.bindings.firstIndex(where: { $0.id == id }) else { throw Self.denied(t("连线已断开。", "Wire is disconnected.")) }
                doc.bindings[i].model = model?.isEmpty == false ? model : nil
                doc.bindings[i].reasoning_effort = effort?.isEmpty == false ? effort : nil
                doc.bindings[i].service_tier = serviceTier?.isEmpty == false ? serviceTier : nil
                if let permissionMode { doc.bindings[i].permission_mode = permissionMode.rawValue }
                doc.bindings[i].updated_at = GravdexFmt.nowISO()
                return doc.bindings[i]
            }
            return (wire, outcome)
        }
    }

    func updateContextSettings(id: String, autoRotate: Bool? = nil, autoArchive: Bool? = nil, carryHandoff: Bool? = nil) throws -> SessionBinding {
        try lock.withLock {
            try editDocument { doc in
                guard let i = doc.bindings.firstIndex(where: { $0.id == id }) else { throw Self.denied(t("连线已断开。", "Wire is disconnected.")) }
                if let autoRotate { doc.bindings[i].auto_rotate_context = autoRotate }
                if let autoArchive { doc.bindings[i].auto_archive_rotated = autoArchive }
                if let carryHandoff { doc.bindings[i].carry_handoff_summary = carryHandoff }
                doc.bindings[i].updated_at = GravdexFmt.nowISO()
                return doc.bindings[i]
            }
        }
    }

    @discardableResult
    func updateCodexTitle(id: String, expectedThreadId: String, title: String) throws -> SessionBinding? {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        return try lock.withLock {
            try editDocument { doc in
                guard let i = doc.bindings.firstIndex(where: { $0.id == id }) else { return nil }
                guard doc.bindings[i].codex_thread_id == expectedThreadId else { return doc.bindings[i] }
                if doc.bindings[i].codex_title != clean {
                    doc.bindings[i].codex_title = clean
                    doc.bindings[i].updated_at = GravdexFmt.nowISO()
                }
                return doc.bindings[i]
            }
        }
    }

    @discardableResult
    func recordThreadMetrics(
        id: String,
        threadId: String,
        completedTurn: Bool,
        compactionsDelta: Int,
        lastContextTokens: Int?,
        contextWindowTokens: Int?,
        clearHandoff: Bool
    ) throws -> SessionBinding? {
        try lock.withLock {
            try editDocument { doc in
                guard let i = doc.bindings.firstIndex(where: { $0.id == id }) else { return nil }
                guard doc.bindings[i].codex_thread_id == threadId else { return doc.bindings[i] }
                if completedTurn {
                    doc.bindings[i].generation_turn_count = doc.bindings[i].generationTurnCount + 1
                }
                if compactionsDelta > 0 {
                    doc.bindings[i].compaction_count = doc.bindings[i].compactionCount + compactionsDelta
                }
                if let last = lastContextTokens, last > 0 {
                    doc.bindings[i].last_context_tokens = last
                }
                if let win = contextWindowTokens, win > 0 {
                    doc.bindings[i].context_window_tokens = win
                }
                if clearHandoff {
                    doc.bindings[i].pending_handoff = nil
                }
                doc.bindings[i].updated_at = GravdexFmt.nowISO()
                return doc.bindings[i]
            }
        }
    }

    /// Atomically swaps a wire's active Codex thread ID to a newly created thread while preserving
    /// wire identity, collaboration rules, settings, and historical ownership of previous threads.
    func rotateCodexThread(
        id: String,
        expectedOldThreadId: String,
        newThreadId: String,
        newTitle: String,
        handoffSummary: String?
    ) throws -> SessionBinding {
        guard !newThreadId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              newThreadId != expectedOldThreadId else {
            throw POSIXError(.EINVAL)
        }
        return try lock.withLock {
            try editDocument { doc in
                guard let i = doc.bindings.firstIndex(where: { $0.id == id }) else {
                    throw Self.denied(t("连线已断开。", "Wire is disconnected."))
                }
                guard doc.bindings[i].codex_thread_id == expectedOldThreadId else {
                    throw Self.denied(t("连线线程已更新，请重试。", "Wire thread changed concurrently; please retry."))
                }
                if let occupant = doc.bindings.first(where: { $0.id != id && $0.codex_thread_id == newThreadId }) {
                    throw Self.denied(t(
                        "目标 Codex 线程已被「\(occupant.agy_title)」占用。",
                        "Target Codex thread is already occupied by \"\(occupant.agy_title)\"."
                    ))
                }
                var prev = doc.bindings[i].previousThreadIds
                if !prev.contains(expectedOldThreadId) {
                    prev.append(expectedOldThreadId)
                }
                if prev.count > CodexContextPolicy.maxPreviousThreadIds {
                    prev.removeFirst(prev.count - CodexContextPolicy.maxPreviousThreadIds)
                }
                let now = GravdexFmt.nowISO()
                doc.bindings[i].previous_thread_ids = prev
                doc.bindings[i].codex_thread_id = newThreadId
                if !newTitle.isEmpty { doc.bindings[i].codex_title = newTitle }
                doc.bindings[i].thread_generation = doc.bindings[i].threadGeneration + 1
                doc.bindings[i].compaction_count = 0
                doc.bindings[i].generation_turn_count = 0
                doc.bindings[i].last_context_tokens = 0
                doc.bindings[i].pending_handoff = handoffSummary?.nonempty
                doc.bindings[i].last_rotated_at = now
                doc.bindings[i].updated_at = now
                return doc.bindings[i]
            }
        }
    }

    private static func denied(_ reason: String) -> NSError {
        NSError(domain: "GravdexBinding", code: 403, userInfo: [NSLocalizedDescriptionKey: "Gravdex: " + reason])
    }

    func resolveBinding(agyId: String? = nil, cwd: String? = nil, requireWire: Bool = true) throws -> SessionBinding? {
        let doc = try lock.withLock { try readSnapshotLocked() }
        return try resolveBinding(in: doc, agyId: agyId, cwd: cwd, requireWire: requireWire)
    }

    // Never infer identity from the working directory, a tool argument or recent activity.
    private func resolveBinding(in doc: BindingsDocument, agyId: String?, cwd: String?, requireWire: Bool = true) throws -> SessionBinding? {
        guard let cid = agyId?.trimmingCharacters(in: .whitespacesAndNewlines), !cid.isEmpty else {
            if !requireWire { return nil }
            throw Self.denied(t("缺少 Antigravity 会话 ID，已拒绝调用。", "Antigravity conversation ID is required."))
        }
        let matches = doc.bindings.filter { $0.agy_conversation_id == cid }
        guard matches.count == 1, let wire = matches.first, !wire.id.isEmpty, !wire.codex_thread_id.isEmpty,
              doc.bindings.filter({ $0.codex_thread_id == wire.codex_thread_id || $0.id == wire.id }).count == 1,
              wire.enabled, !doc.disabled_conversations.contains(cid),
              GravdexFmt.isProjectDirectory(wire.cwd),
              !doc.disabled_workspaces.map(GravdexFmt.normPath).contains(GravdexFmt.normPath(wire.cwd)),
              cwd.map({ GravdexFmt.normPath($0) == GravdexFmt.normPath(wire.cwd) }) ?? true else {
            if !requireWire { return nil }
            throw Self.denied(t("当前会话没有唯一且启用的同项目连线，请检查 Gravdex。",
                                "This conversation needs exactly one active wire in this project."))
        }
        return wire
    }

    // Run once when the desktop starts, including upgrades from shared rule
    // sections. Do not perform Git discovery on every model invocation.
    func syncProjectRules() {
        guard syncEnabled else { return }
        do {
            try lock.withLock {
                try GravdexPaths.withFileLock(url: bindingsURL) {
                    let doc = try loadDocLocked()
                    for wire in doc.bindings where wire.historyHash == nil {
                        do {
                            try history.syncRules(wire)
                        } catch { NSLog("Gravdex: unable to sync private rules: %@", error.localizedDescription) }
                    }
                    for cwd in Set(doc.bindings.map(\.cwd)) {
                        if GeminiSync.syncProject(cwd: cwd, bindings: doc.bindings,
                                                  disabledConversations: Set(doc.disabled_conversations)) == .skipped {
                            NSLog("Gravdex: project instructions require attention")
                        }
                    }
                }
            }
        } catch { NSLog("Gravdex: project migration failed: %@", error.localizedDescription) }
    }

    private var receiptCache: (FileStamp, [String: String])?

    private func instructionReceipts() throws -> [String: String] {
        guard let stamp = FileStamp(linkPath: runtimeCtxURL.path) else { receiptCache = nil; return [:] }
        if let (previous, sent) = receiptCache, previous == stamp { return sent }
        guard try WireHistory.check(runtimeCtxURL, directory: false) else { return [:] }
        let data = try Data(contentsOf: runtimeCtxURL)
        let sent = (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
        receiptCache = (stamp, sent)
        return sent
    }

    // A new session can resume after a previous hook lost its output.
    // Wait until PreInvocation to issue the current instructions.
    func beginSession(_ conversation: String) throws {
        try lock.withLock {
            try GravdexPaths.withFileLock(url: bindingsURL) {
                var sent = try instructionReceipts()
                let key = WireAccess.digest(conversation)
                guard sent[key] != nil else { return }
                sent[key] = "pending"
                try GravdexPaths.atomicWriteJSON(sent, to: runtimeCtxURL)
            }
        }
    }

    private func currentProjectBlock(_ wire: SessionBinding) -> Bool {
        guard syncEnabled else { return true }
        let file = URL(fileURLWithPath: wire.cwd).appendingPathComponent("GEMINI.md")
        let stamp = FileStamp(linkPath: file.path)
        if let entry = syncCache[wire.cwd], entry.0 == stamp { return entry.2 }
        let valid = GeminiSync.isCurrent(file: file, active: [wire])
        syncCache[wire.cwd] = (stamp, [wire], valid)
        return valid
    }

    // A model may have started thinking before a wire was edited or replaced.
    // Never re-target that pending call to a new wire.
    func preparedWire(conversation: String, cwd: String) throws -> SessionBinding {
        try lock.withLock {
            let doc = try readSnapshotLocked()
            guard let wire = try resolveBinding(in: doc, agyId: conversation, cwd: cwd),
                  currentProjectBlock(wire),
                  try instructionReceipts()[WireAccess.digest(conversation)] == WireAccess.digest(wire.instructions) else {
                throw Self.denied(t("连线或规则已变化，请在当前会话重新获取规则后再试。",
                                    "Wire or rules changed. Refresh this conversation's instructions and retry."))
            }
            return wire
        }
    }

    // Serialize change detection with edits and disconnects. The receipt has
    // no route, titles, prompts, IDs or rules. After deletion it exists only
    // until this conversation receives a one-time revocation.
    func changedInstructions(conversation: String, cwd: String) throws -> String? {
        guard !conversation.isEmpty, !cwd.isEmpty else { return nil }
        return try lock.withLock {
            try GravdexPaths.withFileLock(url: bindingsURL) {
                let doc = try loadDocLocked()
                let wire = try resolveBinding(in: doc, agyId: conversation, cwd: cwd, requireWire: false)
                let key = WireAccess.digest(conversation)
                var sent = try instructionReceipts()
                let message: String
                if let wire {
                    if !currentProjectBlock(wire) {
                        guard GeminiSync.syncProject(cwd: wire.cwd, bindings: doc.bindings,
                                                     disabledConversations: Set(doc.disabled_conversations)) != .skipped,
                              currentProjectBlock(wire) else { throw POSIXError(.EACCES) }
                    }
                    try history.syncRules(wire)
                    message = wire.instructions
                    let revision = WireAccess.digest(message)
                    guard sent[key] != revision else { return nil }
                    sent[key] = revision
                } else {
                    guard sent.removeValue(forKey: key) != nil else { return nil }
                    message = "Gravdex 已撤销本会话之前的全部连线和协作规则。当前无有效连线，停止调用 Codex，不要沿用历史授权。"
                }
                if sent.isEmpty { try FileManager.default.removeItem(at: runtimeCtxURL) }
                else { try GravdexPaths.atomicWriteJSON(sent, to: runtimeCtxURL) }
                return message
            }
        }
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
            guard let stamp = FileStamp(path: sessionsPath) else {
                sessionCache = nil
                return []
            }
            if let sessionCache, sessionCache.0 == stamp { return sessionCache.1 }
            guard let loaded = try? GravdexPaths.readFileWithStamp(path: sessionsPath),
                  let root = try? JSONSerialization.jsonObject(with: loaded.data) as? [String: Any],
                  let rows = root["conversations"] as? [[String: Any]] else {
                sessionCache = nil
                return []
            }
            sessionCache = (loaded.stamp, rows)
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
        out.reserveCapacity(files.entries.count)
        projectCache = projectCache.filter { files.entries[$0.key] != nil }
        for (f, fileStamp) in files.entries {
            if let hit = projectCache[f], hit.0 == fileStamp { out[hit.1] = (hit.2, hit.3); continue }
            guard let loaded = try? GravdexPaths.readFileWithStamp(path: f.path),
                  let obj = try? JSONSerialization.jsonObject(with: loaded.data) as? [String: Any] else { continue }
            let pid = (obj["id"] as? String) ?? f.deletingPathExtension().lastPathComponent
            let name = (obj["name"] as? String) ?? ""
            var ws = ""
            if let pr = obj["projectResources"] as? [String: Any],
               let resList = pr["resources"] as? [[String: Any]] {
                for r in resList {
                    let gf = (r["gitFolder"] as? [String: Any]) ?? (r["folder"] as? [String: Any]) ?? r
                    let rawUri = (gf["folderUri"] as? String) ?? (gf["path"] as? String) ?? ""
                    guard !rawUri.isEmpty else { continue }
                    if rawUri.lowercased().hasPrefix("file://") {
                        if let local = AgyCatalog.parseLocalFilePath(rawUri), !local.isEmpty {
                            ws = local
                            break
                        }
                        continue
                    } else if rawUri.contains("://") {
                        continue
                    } else {
                        ws = rawUri.removingPercentEncoding ?? rawUri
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
        byAgy.reserveCapacity(doc.bindings.count)
        for b in doc.bindings { byAgy[b.agy_conversation_id] = b }

        var seen = source.excluded
        for (id, note) in source.notes where note.archived { seen.insert(id) }

        var pinnedResults: [AgySession] = []
        var unpinnedResults: [AgySession] = []
        unpinnedResults.reserveCapacity(source.rows.count + doc.bindings.count)
        var projectNameCache: [String: String] = [:]
        @inline(__always) func cachedProjectName(_ ws: String) -> String {
            if let hit = projectNameCache[ws] { return hit }
            let name = GravdexFmt.projectName(ws)
            projectNameCache[ws] = name
            return name
        }

        for row in source.rows {
            let cid = row.id.trimmingCharacters(in: .whitespaces)
            if cid.isEmpty || !seen.insert(cid).inserted { continue }
            let pid = row.projectId
            guard pid != "outside-of-project" && pid != "default-cli-project" else { continue }
            let proj = projects[pid]
            let wire = byAgy[cid]
            var matchedWs: String?
            var matchedNorm: String?
            for candidate in row.workspacePaths {
                if let norm = directories.normalized(candidate) {
                    matchedWs = candidate
                    matchedNorm = norm
                    break
                }
            }
            if matchedWs == nil, let mapped = proj?.path.nonempty, let norm = directories.normalized(mapped) {
                matchedWs = mapped
                matchedNorm = norm
            }
            guard let ws = matchedWs, let normCwd = matchedNorm else { continue }
            let pname = proj?.name.nonempty ?? cachedProjectName(ws)
            let rawTitle = row.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let wireTitle = wire?.agy_title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let note = source.notes[cid]
            let title: String
            if let annotated = note?.title.nonempty { title = annotated }
            else if (rawTitle.isEmpty || rawTitle == pname), !wireTitle.isEmpty, wireTitle != pname {
                title = wireTitle
            } else {
                title = rawTitle.isEmpty ? row.summary.trimmingCharacters(in: .whitespacesAndNewlines) : rawTitle
            }
            let session = AgySession(
                pinned: note?.pinned == true, normCwd: normCwd, id: cid,
                title: title.isEmpty ? String(cid.prefix(8)) : title,
                summary: row.summary,
                project_id: pid,
                project_name: pname.isEmpty ? t("工作区", "Workspace") : pname,
                workspace_path: ws,
                run_state: row.runState,
                update_time: row.updateTime,
                disabled: disabledSet.contains(cid),
                binding_id: wire?.id,
                codex_thread_id: wire?.codex_thread_id
            )
            if session.pinned { pinnedResults.append(session) } else { unpinnedResults.append(session) }
        }

        // Hook rows accumulate worker IDs and outlive deleted conversations.
        // Only installations without a SQLite catalog need the legacy list.
        if key.legacy != nil, source.db == nil, FileStamp(catalog.database) == nil {
            for item in sessionRows() {
                let cid = ((item["id"] as? String) ?? "").trimmingCharacters(in: .whitespaces)
                if cid.isEmpty || !seen.insert(cid).inserted { continue }
                let pid = (item["project_id"] as? String) ?? ""
                guard pid != "outside-of-project" && pid != "default-cli-project" else { continue }
                let proj = projects[pid]
                let wire = byAgy[cid]
                var paths = (item["workspace_paths"] as? [String]) ?? [(item["workspace_path"] as? String)?.nonempty].compactMap { $0 }
                if let mapped = proj?.path.nonempty { paths.append(mapped) }
                if paths.isEmpty, let bound = wire?.cwd { paths.append(bound) }
                var matchedWs: String?
                var matchedNorm: String?
                for candidate in paths {
                    if let norm = directories.normalized(candidate) {
                        matchedWs = candidate
                        matchedNorm = norm
                        break
                    }
                }
                guard let ws = matchedWs, let normCwd = matchedNorm else { continue }
                let pname = (item["project_name"] as? String)?.nonempty ?? proj?.name.nonempty ?? GravdexFmt.projectName(ws)
                let rawTitle = (item["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let summary = item["summary"] as? String ?? ""
                let wireTitle = wire?.agy_title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let note = source.notes[cid]
                let title: String
                if let annotated = note?.title.nonempty { title = annotated }
                else if (rawTitle.isEmpty || rawTitle == pname), !wireTitle.isEmpty, wireTitle != pname {
                    title = wireTitle
                } else {
                    title = rawTitle.isEmpty ? summary.trimmingCharacters(in: .whitespacesAndNewlines) : rawTitle
                }
                let session = AgySession(
                    pinned: note?.pinned == true, normCwd: normCwd, id: cid,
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
                if session.pinned { pinnedResults.append(session) } else { unpinnedResults.append(session) }
            }
        }

        for b in doc.bindings where !seen.contains(b.agy_conversation_id) {
            guard let normCwd = directories.normalized(b.cwd) else { continue }
            seen.insert(b.agy_conversation_id)
            let note = source.notes[b.agy_conversation_id]
            let session = AgySession(
                pinned: note?.pinned == true, normCwd: normCwd, id: b.agy_conversation_id,
                title: note?.title.nonempty ?? b.agy_title,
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
            if session.pinned { pinnedResults.append(session) } else { unpinnedResults.append(session) }
        }
        let ordered = pinnedResults.isEmpty ? unpinnedResults : (pinnedResults + unpinnedResults)
        sessionList = (key, directories, ordered)
        return ordered
    }

    func appendMessage(
        bindingId: String,
        agyId: String,
        codexId: String,
        direction: String,
        content: String,
        status: String = "completed",
        jobId: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        durationMs: Int? = nil,
        changedFilesCount: Int = 0
    ) throws -> BridgeMessage {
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
            content: GravdexFmt.redactSensitive(content)
        )
        lock.lock()
        defer { lock.unlock() }
        do {
            try editDocument { doc in
                // Match both endpoints under the same lock as disconnect.
                guard let idx = doc.bindings.firstIndex(where: { $0.id == bindingId }) else { throw POSIXError(.ENOENT) }
                let wire = doc.bindings[idx]
                guard !agyId.isEmpty, !codexId.isEmpty, agyId == wire.agy_conversation_id,
                      wire.ownsThread(codexId) else { throw POSIXError(.EINVAL) }
                try history.append(msg, to: wire)
                doc.bindings[idx].last_activity_at = msg.ts
                let count = max(0, wire.message_count ?? 0)
                doc.bindings[idx].message_count = count == Int.max ? count : count + 1
            }
        } catch {
            NSLog("Gravdex: message not saved: %@", error.localizedDescription)
            throw error
        }
        return msg
    }

    func listMessages(bindingId: String, limit: Int = 100) -> [BridgeMessage] {
        guard limit > 0 else { return [] }
        return lock.withLock {
            do {
                return try GravdexPaths.withFileLock(url: bindingsURL) {
                    let doc = try loadDocLocked()
                    guard let wire = doc.bindings.first(where: { $0.id == bindingId }) else { return [] }
                    return try history.read(wire, limit: limit)
                }
            } catch {
                NSLog("Gravdex: cannot load messages: %@", error.localizedDescription)
                return []
            }
        }
    }
}
