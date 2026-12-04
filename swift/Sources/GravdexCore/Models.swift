// Gravdex — Pure Swift Data Models, Helpers & Secret Redaction

import Foundation

public enum GravdexMeta {
    static var supportsUserNotifications: Bool { Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil }
    static let appName = "Gravdex"
    static let version = "4.2.0"
    public static let bundleId: String = {
        if Bundle.main.bundleURL.pathExtension == "app", let id = Bundle.main.bundleIdentifier, !id.isEmpty {
            return id
        }
        return "com.fangliang.gravdex"
    }()
    public static var reopenNotificationName: Notification.Name { Notification.Name("\(bundleId).reopen") }
    static let defaultPort: Int = {
        if let raw = ProcessInfo.processInfo.environment["CODEX_LIVE_PORT"]?.trimmingCharacters(in: .whitespaces),
           let p = Int(raw), p >= 1024, p <= 65535 {
            return p
        }
        return 18923
    }()
    static var baseURLString: String { "http://127.0.0.1:\(defaultPort)" }
    static var mcpURLString: String { "http://127.0.0.1:\(defaultPort)/mcp" }
    static var launchAgentLabel: String { bundleId }
    static var launchAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(launchAgentLabel).plist")
    }
    static let notifyPrefKey = "gravdex.notifications.enabled"
    static let themePrefKey = "gravdex.appearance.mode" // "system" | "dark" | "light"
    static let languagePrefKey = "gravdex.language.code" // "zh" | "en"
}

// MARK: - Formatting & Redaction

enum GravdexFmt {
    static func quotaWindowTitle(_ win: QuotaWindow?, fallback: String, lang: AppLanguage = GravdexL10n.current) -> String {
        guard let minutes = win?.window_minutes, minutes > 0 else { return fallback }
        if minutes.isMultiple(of: 1440) {
            let days = minutes / 1440
            if lang == .en { return days == 7 ? "Weekly Limit (7d)" : "\(days)-Day Limit" }
            return days == 7 ? "周额度 (7 天)" : "\(days) 天额度"
        }
        if minutes.isMultiple(of: 60) {
            let hours = minutes / 60
            return lang == .en ? "\(hours)-Hour Limit" : "\(hours) 小时额度"
        }
        return lang == .en ? "\(minutes)-Min Limit" : "\(minutes) 分钟额度"
    }

    static func jobStatusLabel(_ status: String, lang: AppLanguage = GravdexL10n.current) -> String {
        switch status {
        case "running": return GravdexL10n.text("运行中", "Running", lang: lang)
        case "completed": return GravdexL10n.text("已完成", "Completed", lang: lang)
        case "failed": return GravdexL10n.text("失败", "Failed", lang: lang)
        case "cancelled": return GravdexL10n.text("已取消", "Cancelled", lang: lang)
        case "interrupted": return GravdexL10n.text("已中断", "Interrupted", lang: lang)
        case "needs_input": return GravdexL10n.text("等待确认", "Needs Input", lang: lang)
        default: return status
        }
    }

    private static let tableDivider = try! NSRegularExpression(pattern: #"\|?[ \t]*:?-{3,}:?[ \t]*(?:\|[ \t]*:?-{3,}:?[ \t]*)+\|?"#)

    static func plainPreview(_ input: String) -> String {
        var text = input
        if text.contains("|") {
            let ns = text as NSString
            if let divider = tableDivider.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) {
                let before = ns.substring(to: divider.range.location).trimmingCharacters(in: .whitespacesAndNewlines)
                let prefix: String?
                if let newline = before.lastIndex(where: \.isNewline) {
                    prefix = String(before[..<newline]).nonempty
                } else if !ns.substring(to: divider.range.location).hasSuffix("\n"),
                          let pipe = before.firstIndex(of: "|") {
                    // The engine can send a preview with the whole table on one line.
                    prefix = String(before[..<pipe]).nonempty
                } else {
                    prefix = nil
                }
                if let prefix { text = prefix }
                else {
                    text = tableDivider.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: ns.length), withTemplate: " ")
                        .replacingOccurrences(of: "|", with: " ")
                }
            }
            text = text.replacingOccurrences(of: #"(?<!\S)\|(?!\S)"#, with: " ", options: .regularExpression)
        }
        let plain: String
        if text.contains(where: { "[*_`".contains($0) }),
           let parsed = try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            plain = String(parsed.characters)
        } else {
            plain = text
        }
        return plain.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func stableID(_ data: Data) -> String {
        String(data.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }, radix: 16)
    }

    private static func formatted(_ date: Date, _ format: String) -> String {
        var seconds = time_t(floor(date.timeIntervalSince1970))
        var local = tm()
        localtime_r(&seconds, &local)
        return withUnsafeTemporaryAllocation(of: CChar.self, capacity: 40) { buffer in
            _ = strftime(buffer.baseAddress!, buffer.count, format, &local)
            return String(cString: buffer.baseAddress!)
        }
    }

    static func nowISO() -> String {
        let raw = formatted(Date(), "%Y-%m-%dT%H:%M:%S%z")
        return String(raw.dropLast(2)) + ":" + raw.suffix(2)
    }

    static func todayString(_ date: Date = Date()) -> String { formatted(date, "%Y-%m-%d") }

    private static let clockLock = NSLock()
    private static var clocks: [String: String] = [:]
    private static let dateLock = NSLock()
    private static var dates: [String: Date] = [:]

    static func clockTime(_ iso: String) -> String {
        if let hit = clockLock.withLock({ clocks[iso] }) { return hit }
        guard let date = parseISO(iso) else { return iso.count >= 19 ? String(iso.dropFirst(11).prefix(8)) : iso }
        let value = formatted(date, "%H:%M:%S")
        clockLock.withLock {
            if clocks.count >= 1024 { clocks.removeAll(keepingCapacity: true) }
            clocks[iso] = value
        }
        return value
    }

    static func parseISO(_ raw: String) -> Date? {
        if let hit = dateLock.withLock({ dates[raw] }) { return hit }
        var it = raw.utf8.makeIterator()
        func number(_ count: Int) -> Int? {
            var value = 0
            for _ in 0..<count {
                guard let byte = it.next(), (48...57).contains(byte) else { return nil }
                value = value * 10 + Int(byte - 48)
            }
            return value
        }
        guard let year = number(4), it.next() == 45, let month = number(2), (1...12).contains(month),
              it.next() == 45, let day = number(2), (1...31).contains(day), it.next() == 84,
              let hour = number(2), hour < 24, it.next() == 58, let minute = number(2), minute < 60,
              it.next() == 58, let second = number(2), second < 60 else { return nil }
        var zone = it.next()
        var fraction = 0.0
        if zone == 46 {
            var scale = 0.1
            zone = it.next()
            guard let byte = zone, (48...57).contains(byte) else { return nil }
            while let b = zone, (48...57).contains(b) {
                fraction += Double(b - 48) * scale
                scale *= 0.1
                zone = it.next()
            }
        }
        var offset = 0
        if zone != 90 {
            guard zone == 43 || zone == 45, let h = number(2), h <= 23 else { return nil }
            var peek = it
            if peek.next() == 58 { it = peek }
            guard let m = number(2), m < 60 else { return nil }
            offset = (h * 3600 + m * 60) * (zone == 45 ? -1 : 1)
        }
        guard it.next() == nil else { return nil }
        var utc = tm()
        utc.tm_year = Int32(year - 1900)
        utc.tm_mon = Int32(month - 1)
        utc.tm_mday = Int32(day)
        utc.tm_hour = Int32(hour)
        utc.tm_min = Int32(minute)
        utc.tm_sec = Int32(second)
        let epoch = timegm(&utc)
        guard utc.tm_mday == day else { return nil }
        let date = Date(timeIntervalSince1970: Double(epoch - offset) + fraction)
        dateLock.withLock {
            if dates.count >= 1024 { dates.removeAll(keepingCapacity: true) }
            dates[raw] = date
        }
        return date
    }

    static func duration(_ ms: Int) -> String {
        let clamped = max(0, ms)
        if clamped < 1000 { return "\(clamped)ms" }
        let sec = Double(clamped) / 1000.0
        if sec < 60 { return String(format: "%.1fs", sec) }
        let totalSec = Int(sec)
        let m = totalSec / 60
        let s = totalSec % 60
        if m < 60 { return "\(m)m \(s)s" }
        return "\(m / 60)h \(m % 60)m"
    }

    static func uptime(_ seconds: Int) -> String {
        let s = max(0, seconds)
        if s < 60 { return "\(s)s" }
        let m = s / 60
        if m < 60 { return "\(m)m \(s % 60)s" }
        let h = m / 60
        if h < 24 { return "\(h)h \(m % 60)m" }
        return "\(h / 24)d \(h % 24)h"
    }

    static func tokens(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.2fM", Double(n) / 1_000_000.0) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000.0) }
        return "\(n)"
    }

    static func nonnegativeInt(_ value: Double) -> Int {
        guard value.isFinite, value > 0 else { return 0 }
        return value >= Double(Int.max) ? Int.max : Int(value)
    }

    static func relativeTime(iso: String?, epoch: Double? = nil, lang: AppLanguage = GravdexL10n.current) -> String {
        var ts: TimeInterval? = nil
        if let e = epoch, e > 0 {
            ts = e > 1e12 ? e / 1000.0 : e
        } else if let s = iso, let d = parseISO(s) {
            ts = d.timeIntervalSince1970
        }
        guard let t = ts else { return "—" }
        let diff = nonnegativeInt(Date().timeIntervalSince1970 - t)
        if diff < 45 { return GravdexL10n.text("刚刚", "Just now", lang: lang) }
        if diff < 3600 { return lang == .en ? "\(diff / 60)m ago" : "\(diff / 60) 分钟前" }
        if diff < 86400 { return lang == .en ? "\(diff / 3600)h ago" : "\(diff / 3600) 小时前" }
        return lang == .en ? "\(diff / 86400)d ago" : "\(diff / 86400) 天前"
    }

    static func resetCountdown(_ resetsAt: Double?, lang: AppLanguage = GravdexL10n.current) -> String {
        guard let r = resetsAt, r > 0 else { return "—" }
        let target = r > 1e12 ? r / 1000.0 : r
        let diff = nonnegativeInt(target - Date().timeIntervalSince1970)
        if diff <= 0 { return GravdexL10n.text("即将重置", "Resetting soon", lang: lang) }
        if diff < 60 { return lang == .en ? "Resets in <1m" : "<1m 后重置" }
        let d = diff / 86400
        let h = (diff % 86400) / 3600
        let m = (diff % 3600) / 60
        if d > 0 { return lang == .en ? "Resets in \(d)d \(h)h" : "\(d)d \(h)h 后重置" }
        if h > 0 { return lang == .en ? "Resets in \(h)h \(m)m" : "\(h)h \(m)m 后重置" }
        return lang == .en ? "Resets in \(m)m" : "\(m)m 后重置"
    }

    static func shortPath(_ path: String) -> String {
        if path.isEmpty { return "—" }
        let parts = path.split(separator: "/")
        if parts.count <= 2 { return path }
        return ".../" + parts.suffix(2).joined(separator: "/")
    }

    static func projectName(_ path: String, lang: AppLanguage = GravdexL10n.current) -> String {
        let path = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.isEmpty { return GravdexL10n.text("通用", "General", lang: lang) }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    private static let pathLock = NSLock()
    private static var paths: [String: (dev_t, ino_t, String)] = [:]

    private static let excludedProjects: Set<String> = {
        let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        return ["/", "/private/tmp", "/tmp", "/Applications", "/Users", "/System", "/Library",
                normPath(home), normPath(NSHomeDirectory())]
    }()
    private static var projectPaths: [String: (device: dev_t, inode: ino_t, canonical: String, allowed: Bool)] = [:]

    static func isProjectDirectory(_ path: String) -> Bool { normalizedProjectDirectory(path) != nil }

    static func normalizedProjectDirectory(_ path: String) -> String? {
        let raw = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.hasPrefix("/") || raw.hasPrefix("~/"), !raw.contains("orca-agent-check") else { return nil }
        let expanded = raw.hasPrefix("~") ? (raw as NSString).expandingTildeInPath : raw
        var info = stat()
        guard stat(expanded, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            _ = pathLock.withLock { projectPaths.removeValue(forKey: expanded) }
            return nil
        }
        if let hit = pathLock.withLock({ projectPaths[expanded] }), hit.device == info.st_dev && hit.inode == info.st_ino {
            var target = stat()
            if hit.canonical == expanded || (lstat(hit.canonical, &target) == 0 && target.st_dev == hit.device && target.st_ino == hit.inode) {
                return hit.allowed ? hit.canonical : nil
            }
        }
        let canonical = normPath(expanded)
        let allowed = !excludedProjects.contains(canonical) && !canonical.contains("orca-agent-check")
        pathLock.withLock {
            if projectPaths.count >= 2048 { projectPaths.removeAll(keepingCapacity: true) }
            projectPaths[expanded] = (info.st_dev, info.st_ino, canonical, allowed)
        }
        return allowed ? canonical : nil
    }

    static func normPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }
        let expanded = (trimmed as NSString).expandingTildeInPath
        var info = stat()
        let exists = stat(expanded, &info) == 0
        if exists, let hit = pathLock.withLock({ paths[expanded] }), hit.0 == info.st_dev && hit.1 == info.st_ino {
            var canonical = stat()
            if lstat(hit.2, &canonical) == 0 && canonical.st_dev == hit.0 && canonical.st_ino == hit.1 { return hit.2 }
        }
        guard let resolved = realpath(expanded, nil) else {
            // realpath(3) requires an existing leaf. Resolve the parent of a future file as well.
            var ancestor = URL(fileURLWithPath: expanded)
            var suffix: [String] = []
            while !ancestor.path.isEmpty && ancestor.path != "/" {
                suffix.append(ancestor.lastPathComponent)
                ancestor.deleteLastPathComponent()
                if let prefix = realpath(ancestor.path, nil) {
                    defer { free(prefix) }
                    var parts = String(cString: prefix).split(separator: "/").map(String.init)
                    for component in suffix.reversed() {
                        if component == ".." { if !parts.isEmpty { parts.removeLast() } }
                        else if component != "." { parts.append(component) }
                    }
                    return "/" + parts.joined(separator: "/")
                }
            }
            return expanded
        }
        defer { free(resolved) }
        let value = String(cString: resolved)
        if exists {
            pathLock.withLock {
                if paths.count >= 512 { paths.removeAll(keepingCapacity: true) }
                paths[expanded] = (info.st_dev, info.st_ino, value)
            }
        }
        return value
    }

    private static let secretPatterns: [NSRegularExpression] = {
        let pats = [
            "(?i)(bearer\\s+)[^\\s\"'&;,]+",
            #"(?i)((?:csrf_token|token|api[_-]?key|secret|password|passwd|authorization|signature)["']?\s*[:=]\s*)(?:"[^"]*"|'[^']*'|[^\s&;,]+)"#,
            #"eyJ[A-Za-z0-9_-]*\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+"#,
            #"AKIA[A-Z0-9]{16}"#,
            #"(?i)(?<=://)[^/@\s]+:[^/@\s]+(?=@)"#,
            "(?i)sk-[a-z0-9_-]{12,}",
            "(?i)gh[pousr]_[a-z0-9_]{16,}",
        ]
        return pats.compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    static func redactSensitive(_ input: String) -> String {
        guard !input.isEmpty else { return "" }
        var out = input
        for (idx, re) in secretPatterns.enumerated() {
            let range = NSRange(out.startIndex..., in: out)
            if idx == 0 || idx == 1 {
                out = re.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: "$1***")
            } else {
                out = re.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: "***")
            }
        }
        return out
    }
}

// MARK: - Core Telemetry & Job Models (100% JSON Compatible with ~/.gemini/config/)

struct TokenUsage: Codable, Equatable {
    var input_tokens: Int
    var cached_input_tokens: Int
    var output_tokens: Int
    var reasoning_output_tokens: Int
    var total_tokens: Int

    var cacheHitPercent: Int {
        guard input_tokens > 0 else { return 0 }
        return Int(max(0, min(100, round(Double(cached_input_tokens) * 100 / Double(input_tokens)))))
    }

    func toDict() -> [String: Any] {
        [
            "input_tokens": input_tokens,
            "cached_input_tokens": cached_input_tokens,
            "output_tokens": output_tokens,
            "reasoning_output_tokens": reasoning_output_tokens,
            "total_tokens": total_tokens,
        ]
    }

    static func fromAny(_ raw: Any?) -> TokenUsage? {
        guard let d = raw as? [String: Any] else { return nil }
        func count(_ camel: String, _ snake: String) -> Int? {
            let value = d[camel] ?? d[snake]
            if let i = value as? Int { return max(0, i) }
            if let str = value as? String, let i = Int(str) { return max(0, i) }
            return nil
        }
        let inp = count("inputTokens", "input_tokens") ?? 0
        let cac = count("cachedInputTokens", "cached_input_tokens") ?? 0
        let out = count("outputTokens", "output_tokens") ?? 0
        let rea = count("reasoningOutputTokens", "reasoning_output_tokens") ?? 0
        let tot = count("totalTokens", "total_tokens") ?? (inp.addingReportingOverflow(out).overflow ? Int.max : inp + out)
        return TokenUsage(input_tokens: inp, cached_input_tokens: cac, output_tokens: out, reasoning_output_tokens: rea, total_tokens: tot)
    }
}

struct ChangedFile: Codable, Equatable, Identifiable {
    var id: String { "\(status):\(path)" }
    var path: String
    var status: String

    func toDict() -> [String: Any] {
        ["path": path, "status": status]
    }
}

struct JobStep: Codable, Equatable, Identifiable {
    var step_id: String = UUID().uuidString
    var id: String { step_id }
    var ts: String
    var kind: String
    var label: String

    func toDict() -> [String: Any] {
        ["step_id": step_id, "ts": ts, "kind": kind, "label": label]
    }
}

enum OrbPhase: String, Equatable {
    case idle, connecting, thinking, coding, executing, waiting, completed, failed

    static func resolve(isRunning: Bool, status: String?, steps: [JobStep]) -> OrbPhase {
        if !isRunning {
            guard let st = status, !st.isEmpty else { return .idle }
            return st == "completed" ? .completed : .failed
        }
        guard let last = steps.last else { return .connecting }
        switch last.kind {
        case "fileChange": return .coding
        case "commandExecution", "mcpToolCall", "dynamicToolCall", "webSearch": return .executing
        default: return .thinking
        }
    }
}

struct JobRecord: Codable, Equatable, Identifiable {
    var id: String { job_id }
    var job_id: String
    var status: String // running | completed | failed | cancelled | interrupted | orphaned
    var phase: String
    var cwd: String
    var sandbox: String
    var effective_sandbox: String? = nil
    var model: String
    var reasoning_effort: String
    var service_tier: String?
    var thread_id: String?
    var turn_id: String?
    var prompt_preview: String
    var progress_note: String
    var summary_text: String
    var started_at_ts: Double
    var started_at_iso: String
    var updated_at_ts: Double
    var elapsed_ms: Int
    var server_pid: Int
    var steps: [JobStep]
    var changed_files: [ChangedFile]
    var diff_stat: String
    var token_usage: TokenUsage?
    var error: String?
    var wait_command: String
    var live_url: String
    var from_telemetry: Bool?

    var isTerminal: Bool {
        ["completed", "failed", "cancelled", "interrupted", "orphaned"].contains(status)
    }

    var orbPhase: OrbPhase {
        if status == "running", phase == "waiting" { return .waiting }
        return OrbPhase.resolve(isRunning: status == "running", status: status, steps: steps)
    }

    func toDict() -> [String: Any] {
        var d: [String: Any] = [
            "job_id": job_id,
            "effective_sandbox": effective_sandbox ?? (sandbox == "read-only" ? "read-only" : "danger-full-access"),
            "status": status,
            "phase": phase,
            "cwd": cwd,
            "sandbox": sandbox,
            "model": model,
            "reasoning_effort": reasoning_effort,
            "prompt_preview": prompt_preview,
            "progress_note": progress_note,
            "started_at_ts": started_at_ts,
            "started_at_iso": started_at_iso,
            "updated_at_ts": updated_at_ts,
            "elapsed_ms": elapsed_ms,
            "server_pid": server_pid,
            "steps": steps.map { $0.toDict() },
            "changed_files": changed_files.map { $0.toDict() },
            "diff_stat": diff_stat,
            "wait_command": wait_command,
            "live_url": live_url,
        ]
        if let tier = service_tier { d["service_tier"] = tier }
        if let tid = thread_id { d["thread_id"] = tid }
        if let turn = turn_id { d["turn_id"] = turn }
        if let tok = token_usage { d["token_usage"] = tok.toDict() }
        if let err = error { d["error"] = err }
        if !summary_text.isEmpty || status == "completed" {
            var res: [String: Any] = [
                "status": status,
                "model": model,
                "reasoning_effort": reasoning_effort,
                "sandbox": sandbox,
                "cwd": cwd,
                "duration_ms": elapsed_ms,
                "text": summary_text,
                "changed_files": changed_files.map { $0.toDict() },
                "diff_stat": diff_stat,
            ]
            if let tier = service_tier { res["service_tier"] = tier }
            if let tid = thread_id { res["thread_id"] = tid }
            if let turn = turn_id { res["turn_id"] = turn }
            if let tok = token_usage { res["token_usage"] = tok.toDict() }
            d["result"] = res
        }
        return d
    }
}

struct QuotaWindow: Codable, Equatable {
    var used_percent: Int
    var remaining_percent: Int
    var window_minutes: Int
    var resets_at: Double?

    func toDict() -> [String: Any] {
        var d: [String: Any] = [
            "used_percent": used_percent,
            "remaining_percent": remaining_percent,
            "window_minutes": window_minutes,
        ]
        if let r = resets_at { d["resets_at"] = r }
        return d
    }
}

struct QuotaPayload: Codable, Equatable {
    var available: Bool
    var mode: String
    var plan_type: String?
    var primary: QuotaWindow?
    var secondary: QuotaWindow?
    var reset_credits_available: Int
    var fetched_at: Double?
    var reason: String?

    func toDict() -> [String: Any] {
        var d: [String: Any] = [
            "available": available,
            "mode": mode,
            "reset_credits_available": reset_credits_available,
        ]
        if let p = plan_type { d["plan_type"] = p }
        if let w = primary { d["primary"] = w.toDict() }
        if let w = secondary { d["secondary"] = w.toDict() }
        if let f = fetched_at { d["fetched_at"] = f }
        if let r = reason { d["reason"] = r }
        return d
    }
}

struct DailyTrendItem: Equatable, Identifiable {
    var id: String { date }
    var date: String
    var label: String
    var calls: Int
    var tokens: Int
    var failed: Int
}

struct ModelBucket: Equatable, Identifiable {
    var id: String { model }
    var model: String
    var calls: Int
    var totalTokens: Int
    var efforts: [String: Int]
}

struct TelemetryStats: Equatable {
    var todayCalls: Int = 0
    var totalCalls: Int = 0
    var successCount: Int = 0
    var failedCount: Int = 0
    var avgDurationMs: Int = 0
    var p95DurationMs: Int = 0
    var totalTokens: Int = 0
    var inputTokens: Int = 0
    var cachedInputTokens: Int = 0
    var outputTokens: Int = 0
    var reasoningOutputTokens: Int = 0
    var cacheHitRate: Double = 0
    var daily7d: [DailyTrendItem] = []
    var byModel: [ModelBucket] = []
}

// MARK: - Session Wiring & Bidirectional Bridge Models

struct SessionBinding: Codable, Equatable, Identifiable {
    var id: String
    var agy_conversation_id: String
    var agy_title: String
    var codex_thread_id: String
    var codex_title: String
    var cwd: String
    var model: String?
    var reasoning_effort: String?
    var service_tier: String? = nil
    var enabled: Bool
    var created_at: String?
    var updated_at: String?
    var last_activity_at: String?
    var message_count: Int?
}

struct BindingsDocument: Codable {
    var version: Int = 1
    var bindings: [SessionBinding] = []
    var disabled_conversations: [String] = []
    var disabled_workspaces: [String] = []
    var updated_at: String?
}

struct AgySession: Codable, Equatable, Identifiable {
    var pinned: Bool = false
    var normCwd: String? = nil
    var id: String
    var title: String
    var summary: String
    var project_id: String
    var project_name: String
    var workspace_path: String
    var run_state: String
    var update_time: String
    var disabled: Bool = false
    var binding_id: String? = nil
    var codex_thread_id: String? = nil
}

struct CodexThreadInfo: Codable, Equatable, Identifiable {
    var normCwd: String? = nil
    var id: String
    var name: String
    var preview: String
    var cwd: String
    var project_name: String
    var model: String
    var reasoning_effort: String
    var branch: String
    var updated_at: Double
    var active_in_memory: Bool
}

struct BridgeMessage: Codable, Equatable, Identifiable {
    var id: String
    var ts: String
    var ts_ms: Int
    var binding_id: String?
    var agy_conversation_id: String?
    var codex_thread_id: String?
    var direction: String // agy_to_codex | codex_to_agy | user_to_codex
    var status: String // sent | completed | needs_input | failed
    var job_id: String?
    var model: String?
    var reasoning_effort: String?
    var duration_ms: Int?
    var changed_files_count: Int?
    var content: String
}

// MARK: - Runtime & Process Heartbeat Models

struct ActiveWriterLock: Equatable, Identifiable {
    var id: String { cwd }
    var cwd: String
    var ownerId: String
    var elapsedSec: Int
}

struct PersistentThreadMeta: Equatable, Identifiable {
    var id: String { threadId }
    var threadId: String
    var model: String
    var reasoningEffort: String
    var cwd: String
    var turnCount: Int
}

struct DiagLogEntry: Equatable, Identifiable {
    var id: String
    var ts: String
    var source: String // mcp | codex | codex_stderr | job | bridge
    var level: String  // info | warn | error | stderr
    var message: String
}

struct RuntimeSnapshot: Equatable {
    var appPid: Int = Int(getpid())
    var appUptimeSec: Int = 0
    var appRssMb: Double = 0
    var mcpEndpoint: String = GravdexMeta.mcpURLString
    var mcpListening: Bool = false
    var mcpRequestsServed: Int = 0
    var codexState: String = "standby" // running | standby | exited
    var codexPid: Int? = nil
    var codexUptimeSec: Int = 0
    var codexRssMb: Double? = nil
    var codexLastExitCode: Int32? = nil
    var codexExe: String = ""
    var authMode: String = "chatgpt_official"
    var planType: String? = nil
    var defaultModel: String = "gpt-6.2-astra"
    var defaultEffort: String = "low"
    var serviceTier: String = "priority"
    var activeWriters: [ActiveWriterLock] = []
    var persistentThreads: [PersistentThreadMeta] = []
    var logs: [DiagLogEntry] = []
}

struct WorkspacePolicy: Codable {
    var use_gravdex_bindings: Bool?
    var codex_disabled: Bool?
    var pinned_thread_id: String?
    var enforce_pinned_thread: Bool?
    var default_model: String?
    var default_reasoning_effort: String?
    var allow_sandbox: [String]?
    var prevent_concurrent_writers: Bool?
}

struct CodexDefaults {
    var model: String = "gpt-6.2-astra"
    var reasoningEffort: String = "low"
    var serviceTier: String = "priority"
}

enum MainTab: String, CaseIterable, Identifiable {
    case overview = "overview"
    case topology = "topology"
    case jobs = "jobs"
    case runtime = "runtime"

    var id: String { rawValue }
    func title(lang: AppLanguage = GravdexL10n.current) -> String {
        switch self {
        case .overview: return GravdexL10n.text("概览", "Overview", lang: lang)
        case .topology: return GravdexL10n.text("连线协作", "Wiring", lang: lang)
        case .jobs: return GravdexL10n.text("任务与历史", "Jobs & History", lang: lang)
        case .runtime: return GravdexL10n.text("宿主与进程", "Host & Process", lang: lang)
        }
    }
    var title: String { title() }
}

extension JobRecord {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        job_id = try fields.decodeIfPresent(String.self, forKey: .job_id) ?? ""
        status = try fields.decodeIfPresent(String.self, forKey: .status) ?? ""
        phase = try fields.decodeIfPresent(String.self, forKey: .phase) ?? ""
        cwd = try fields.decodeIfPresent(String.self, forKey: .cwd) ?? ""
        sandbox = try fields.decodeIfPresent(String.self, forKey: .sandbox) ?? ""
        effective_sandbox = try fields.decodeIfPresent(String.self, forKey: .effective_sandbox)
        model = try fields.decodeIfPresent(String.self, forKey: .model) ?? ""
        reasoning_effort = try fields.decodeIfPresent(String.self, forKey: .reasoning_effort) ?? ""
        service_tier = try fields.decodeIfPresent(String.self, forKey: .service_tier)
        thread_id = try fields.decodeIfPresent(String.self, forKey: .thread_id)
        turn_id = try fields.decodeIfPresent(String.self, forKey: .turn_id)
        prompt_preview = try fields.decodeIfPresent(String.self, forKey: .prompt_preview) ?? ""
        progress_note = try fields.decodeIfPresent(String.self, forKey: .progress_note) ?? ""
        struct Legacy: Decodable { struct Result: Decodable { let text: String? }; let result: Result? }
        summary_text = try fields.decodeIfPresent(String.self, forKey: .summary_text) ?? Legacy(from: decoder).result?.text ?? ""
        started_at_ts = try fields.decodeIfPresent(Double.self, forKey: .started_at_ts) ?? 0
        started_at_iso = try fields.decodeIfPresent(String.self, forKey: .started_at_iso) ?? ""
        updated_at_ts = try fields.decodeIfPresent(Double.self, forKey: .updated_at_ts) ?? 0
        elapsed_ms = try fields.decodeIfPresent(Int.self, forKey: .elapsed_ms) ?? 0
        server_pid = try fields.decodeIfPresent(Int.self, forKey: .server_pid) ?? 0
        steps = try fields.decodeIfPresent([JobStep].self, forKey: .steps) ?? []
        changed_files = try fields.decodeIfPresent([ChangedFile].self, forKey: .changed_files) ?? []
        diff_stat = try fields.decodeIfPresent(String.self, forKey: .diff_stat) ?? ""
        token_usage = try fields.decodeIfPresent(TokenUsage.self, forKey: .token_usage)
        error = try fields.decodeIfPresent(String.self, forKey: .error)
        wait_command = try fields.decodeIfPresent(String.self, forKey: .wait_command) ?? ""
        live_url = try fields.decodeIfPresent(String.self, forKey: .live_url) ?? ""
        from_telemetry = try fields.decodeIfPresent(Bool.self, forKey: .from_telemetry)
    }
}

extension BindingsDocument {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        version = try fields.decodeIfPresent(Int.self, forKey: .version) ?? 1
        bindings = try fields.decodeIfPresent([SessionBinding].self, forKey: .bindings) ?? []
        disabled_conversations = try fields.decodeIfPresent([String].self, forKey: .disabled_conversations) ?? []
        disabled_workspaces = try fields.decodeIfPresent([String].self, forKey: .disabled_workspaces) ?? []
        updated_at = try fields.decodeIfPresent(String.self, forKey: .updated_at)
    }
}

extension SessionBinding {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decodeIfPresent(String.self, forKey: .id) ?? ""
        agy_conversation_id = try fields.decodeIfPresent(String.self, forKey: .agy_conversation_id) ?? ""
        agy_title = try fields.decodeIfPresent(String.self, forKey: .agy_title) ?? ""
        codex_thread_id = try fields.decodeIfPresent(String.self, forKey: .codex_thread_id) ?? ""
        codex_title = try fields.decodeIfPresent(String.self, forKey: .codex_title) ?? ""
        cwd = try fields.decodeIfPresent(String.self, forKey: .cwd) ?? ""
        model = try fields.decodeIfPresent(String.self, forKey: .model)
        reasoning_effort = try fields.decodeIfPresent(String.self, forKey: .reasoning_effort)
        service_tier = try fields.decodeIfPresent(String.self, forKey: .service_tier)
        enabled = try fields.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        created_at = try fields.decodeIfPresent(String.self, forKey: .created_at)
        updated_at = try fields.decodeIfPresent(String.self, forKey: .updated_at)
        last_activity_at = try fields.decodeIfPresent(String.self, forKey: .last_activity_at)
        message_count = try fields.decodeIfPresent(Int.self, forKey: .message_count)
    }
}

extension AgySession {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        pinned = try fields.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        id = try fields.decodeIfPresent(String.self, forKey: .id) ?? ""
        title = try fields.decodeIfPresent(String.self, forKey: .title) ?? ""
        summary = try fields.decodeIfPresent(String.self, forKey: .summary) ?? ""
        project_id = try fields.decodeIfPresent(String.self, forKey: .project_id) ?? ""
        project_name = try fields.decodeIfPresent(String.self, forKey: .project_name) ?? ""
        workspace_path = try fields.decodeIfPresent(String.self, forKey: .workspace_path) ?? ""
        run_state = try fields.decodeIfPresent(String.self, forKey: .run_state) ?? ""
        update_time = try fields.decodeIfPresent(String.self, forKey: .update_time) ?? ""
        disabled = try fields.decodeIfPresent(Bool.self, forKey: .disabled) ?? false
        binding_id = try fields.decodeIfPresent(String.self, forKey: .binding_id)
        codex_thread_id = try fields.decodeIfPresent(String.self, forKey: .codex_thread_id)
    }
}

extension BridgeMessage {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decodeIfPresent(String.self, forKey: .id) ?? ""
        ts = try fields.decodeIfPresent(String.self, forKey: .ts) ?? ""
        ts_ms = try fields.decodeIfPresent(Int.self, forKey: .ts_ms) ?? 0
        binding_id = try fields.decodeIfPresent(String.self, forKey: .binding_id)
        agy_conversation_id = try fields.decodeIfPresent(String.self, forKey: .agy_conversation_id)
        codex_thread_id = try fields.decodeIfPresent(String.self, forKey: .codex_thread_id)
        direction = try fields.decodeIfPresent(String.self, forKey: .direction) ?? ""
        status = try fields.decodeIfPresent(String.self, forKey: .status) ?? ""
        job_id = try fields.decodeIfPresent(String.self, forKey: .job_id)
        model = try fields.decodeIfPresent(String.self, forKey: .model)
        reasoning_effort = try fields.decodeIfPresent(String.self, forKey: .reasoning_effort)
        duration_ms = try fields.decodeIfPresent(Int.self, forKey: .duration_ms)
        changed_files_count = try fields.decodeIfPresent(Int.self, forKey: .changed_files_count)
        content = try fields.decodeIfPresent(String.self, forKey: .content) ?? ""
    }
}

extension JobStep {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        ts = try fields.decodeIfPresent(String.self, forKey: .ts) ?? ""
        kind = try fields.decodeIfPresent(String.self, forKey: .kind) ?? ""
        label = try fields.decodeIfPresent(String.self, forKey: .label) ?? ""
        step_id = try fields.decodeIfPresent(String.self, forKey: .step_id) ?? GravdexFmt.stableID(Data((decoder.codingPath.map(\.stringValue).joined() + ts + kind + label).utf8))
    }
}
