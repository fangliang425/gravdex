// Gravdex v4.0 — Pure Swift Data Models, Helpers & Secret Redaction

import Foundation

enum GravdexMeta {
    static let appName = "Gravdex"
    static let version = "4.0.0"
    static let bundleId = "com.fangliang.gravdex"
    static let defaultPort: Int = {
        if let raw = ProcessInfo.processInfo.environment["CODEX_LIVE_PORT"]?.trimmingCharacters(in: .whitespaces),
           let p = Int(raw), p >= 1024, p <= 65535 {
            return p
        }
        return 18923
    }()
    static var baseURLString: String { "http://127.0.0.1:\(defaultPort)" }
    static var mcpURLString: String { "http://127.0.0.1:\(defaultPort)/mcp" }
    static let launchAgentLabel = "com.fangliang.gravdex"
    static var launchAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(launchAgentLabel).plist")
    }
    static let notifyPrefKey = "gravdex.notifications.enabled"
    static let themePrefKey = "gravdex.appearance.mode" // "system" | "dark" | "light"
}

// MARK: - Formatting & Redaction

enum GravdexFmt {
    static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone.current
        return f
    }()

    static func nowISO() -> String {
        isoFormatter.string(from: Date())
    }

    static func todayString() -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        df.timeZone = TimeZone.current
        return df.string(from: Date())
    }

    static func clockTime(_ iso: String) -> String {
        if let d = parseISO(iso) {
            let df = DateFormatter()
            df.dateFormat = "HH:mm:ss"
            df.timeZone = TimeZone.current
            return df.string(from: d)
        }
        if iso.count >= 19 {
            return String(iso.dropFirst(11).prefix(8))
        }
        return iso
    }

    static func parseISO(_ raw: String) -> Date? {
        if raw.isEmpty { return nil }
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: raw) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: raw)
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

    static func relativeTime(iso: String?, epoch: Double? = nil) -> String {
        var ts: TimeInterval? = nil
        if let e = epoch, e > 0 {
            ts = e > 1e12 ? e / 1000.0 : e
        } else if let s = iso, let d = parseISO(s) {
            ts = d.timeIntervalSince1970
        }
        guard let t = ts else { return "—" }
        let diff = max(0, Int(Date().timeIntervalSince1970 - t))
        if diff < 45 { return "刚刚" }
        if diff < 3600 { return "\(diff / 60) 分钟前" }
        if diff < 86400 { return "\(diff / 3600) 小时前" }
        return "\(diff / 86400) 天前"
    }

    static func resetCountdown(_ resetsAt: Double?) -> String {
        guard let r = resetsAt, r > 0 else { return "—" }
        let target = r > 1e12 ? r / 1000.0 : r
        let diff = max(0, Int(target - Date().timeIntervalSince1970))
        if diff <= 0 { return "即将重置" }
        let d = diff / 86400
        let h = (diff % 86400) / 3600
        let m = (diff % 3600) / 60
        if d > 0 { return "\(d)d \(h)h 后重置" }
        if h > 0 { return "\(h)h \(m)m 后重置" }
        return "\(m)m 后重置"
    }

    static func shortPath(_ path: String) -> String {
        if path.isEmpty { return "—" }
        let parts = path.split(separator: "/")
        if parts.count <= 2 { return path }
        return ".../" + parts.suffix(2).joined(separator: "/")
    }

    static func projectName(_ path: String) -> String {
        if path.isEmpty { return "通用" }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    static func normPath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }
        let expanded = (trimmed as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static let secretPatterns: [NSRegularExpression] = {
        let pats = [
            "(?i)(bearer\\s+)[^\\s\"'&;,]+",
            "(?i)((?:token|api[_-]?key|secret|password|passwd|authorization|signature)\\s*[:=]\\s*)[^\\s\"'&;,]+",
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
        return min(100, max(0, Int(round(Double(cached_input_tokens) * 100.0 / Double(input_tokens)))))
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
        let inp = (d["inputTokens"] as? Int) ?? (d["input_tokens"] as? Int) ?? 0
        let cac = (d["cachedInputTokens"] as? Int) ?? (d["cached_input_tokens"] as? Int) ?? 0
        let out = (d["outputTokens"] as? Int) ?? (d["output_tokens"] as? Int) ?? 0
        let rea = (d["reasoningOutputTokens"] as? Int) ?? (d["reasoning_output_tokens"] as? Int) ?? 0
        let tot = (d["totalTokens"] as? Int) ?? (d["total_tokens"] as? Int) ?? (inp + out)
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
    var id: String { "\(ts)-\(kind)-\(label.prefix(24))" }
    var ts: String
    var kind: String
    var label: String

    func toDict() -> [String: Any] {
        ["ts": ts, "kind": kind, "label": label]
    }
}

enum OrbPhase: String, Equatable {
    case idle, connecting, thinking, coding, executing, completed, failed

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
        OrbPhase.resolve(isRunning: status == "running", status: status, steps: steps)
    }

    func toDict() -> [String: Any] {
        var d: [String: Any] = [
            "job_id": job_id,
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
    var title: String {
        switch self {
        case .overview: return "概览"
        case .topology: return "连线协作"
        case .jobs: return "任务与历史"
        case .runtime: return "宿主与进程"
        }
    }
}
