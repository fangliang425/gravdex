// Gravdex — Official Antigravity Quota Service & Adaptive Dual-Engine Refresh Policy

import Darwin
import Foundation

// MARK: - Sleep-Inclusive Monotonic Clock

/// Uses `CLOCK_MONOTONIC_RAW` so TTLs, backoffs, and reset boundaries advance across macOS sleep.
enum QuotaClock {
    static func now() -> TimeInterval {
        Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000.0
    }
}

// MARK: - Antigravity CLI Discovery

enum AgyDiscovery {
    private static let lock = NSLock()
    private static var binary: (time: Double, value: String?)?

    static func findAgyBinary() -> String? {
        lock.withLock {
            let now = QuotaClock.now()
            if let binary, now - binary.time < 60 { return binary.value }
            let found = discoverBinary()
            binary = (now, found)
            return found
        }
    }

    private static func discoverBinary() -> String? {
        if let env = ProcessInfo.processInfo.environment["AGY_BIN"]?.trimmingCharacters(in: .whitespaces),
           !env.isEmpty, FileManager.default.isExecutableFile(atPath: env) {
            return env
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent(".local/bin/agy").path,
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            home.appendingPathComponent(".antigravity/bin/agy").path,
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for dir in pathEnv.split(separator: ":") {
            let p = "\(dir)/agy"
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }
}

// MARK: - Antigravity Quota Models

struct AgyQuotaBucket: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var window: String // "5h" | "weekly" | custom
    var remaining_percent: Int
    var used_percent: Int
    var window_minutes: Int
    var resets_at: Double?
    var detail: String?

    var isUnusedSentinel: Bool { resets_at == nil && remaining_percent >= 100 }

    var asQuotaWindow: QuotaWindow {
        QuotaWindow(
            used_percent: used_percent,
            remaining_percent: remaining_percent,
            window_minutes: window_minutes,
            resets_at: resets_at
        )
    }

    func toDict() -> [String: Any] {
        var d: [String: Any] = [
            "id": id,
            "name": name,
            "window": window,
            "remaining_percent": remaining_percent,
            "used_percent": used_percent,
            "window_minutes": window_minutes,
        ]
        if let r = resets_at { d["resets_at"] = r }
        if let det = detail { d["detail"] = det }
        return d
    }
}

struct AgyQuotaGroup: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var description: String?
    var buckets: [AgyQuotaBucket]

    var shortBucket: AgyQuotaBucket? {
        buckets.first { $0.window == "5h" }
            ?? buckets.first { $0.window_minutes > 0 && $0.window_minutes < 1440 }
    }

    var weeklyBucket: AgyQuotaBucket? {
        buckets.first { $0.window == "weekly" }
            ?? buckets.first { $0.window_minutes >= 1440 }
    }

    var isGeminiPrimary: Bool {
        let low = name.lowercased()
        if low.contains("gemini") { return true }
        return buckets.contains { $0.id.lowercased().hasPrefix("gemini") }
    }

    func shortTitle(lang: AppLanguage) -> String {
        let low = name.lowercased()
        if low.contains("gemini") {
            return GravdexL10n.text("Gemini 系列", "Gemini", lang: lang)
        }
        if low.contains("claude") && low.contains("gpt") {
            return "Claude / GPT"
        }
        if low.contains("claude") { return "Claude" }
        return name
    }

    func toDict() -> [String: Any] {
        var d: [String: Any] = [
            "id": id,
            "name": name,
            "buckets": buckets.map { $0.toDict() },
        ]
        if let desc = description { d["description"] = desc }
        return d
    }
}

struct AgyQuotaPayload: Codable, Equatable {
    var available: Bool
    var mode: String // "agy_cli" | "summary_only" | "unavailable"
    var summary: String?
    var groups: [AgyQuotaGroup]
    var fetched_at: Double?
    var reason: String?

    var primaryGroup: AgyQuotaGroup? {
        groups.first(where: \.isGeminiPrimary) ?? groups.first
    }

    var secondaryGroups: [AgyQuotaGroup] {
        guard let primary = primaryGroup else { return [] }
        return groups.filter { $0.id != primary.id }
    }

    /// Representative remaining percent for compact status readouts (5h preferred, else weekly).
    var primaryRemainingPercent: Int? {
        guard available, let group = primaryGroup else { return nil }
        let bucket = group.shortBucket ?? group.weeklyBucket ?? group.buckets.first
        return bucket.map { max(0, min(100, $0.remaining_percent)) }
    }

    /// Earliest reset timestamp across all active buckets.
    var allResetTimestamps: [Double] {
        groups.flatMap { $0.buckets.compactMap(\.resets_at) }
    }

    func toDict() -> [String: Any] {
        var d: [String: Any] = [
            "available": available,
            "mode": mode,
            "groups": groups.map { $0.toDict() },
        ]
        if let s = summary { d["summary"] = s }
        if let f = fetched_at { d["fetched_at"] = f }
        if let r = reason { d["reason"] = r }
        return d
    }

    /// Parses the JSON output of `agy usage --json`.
    static func parse(cliOutput data: Data, fetchedAt: Double = Date().timeIntervalSince1970) -> AgyQuotaPayload {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let reason = text.isEmpty
                ? GravdexL10n.text("Antigravity CLI 未返回额度数据", "Antigravity CLI returned no quota data")
                : String(GravdexFmt.redactSensitive(text).prefix(180))
            return AgyQuotaPayload(available: false, mode: "unavailable", summary: nil, groups: [], fetched_at: nil, reason: reason)
        }

        let status = (root["status"] as? String)?.uppercased() ?? ""
        let responseText = (root["response"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let command = root["command"] as? [String: Any]
        let payloadData = command?["data"] as? [String: Any]
        let rawGroups = payloadData?["groups"] as? [[String: Any]] ?? []
        let description = (payloadData?["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        if !status.isEmpty && status != "SUCCESS" && rawGroups.isEmpty {
            let errText = ((root["error"] as? String) ?? responseText ?? description)?.nonempty
                ?? GravdexL10n.text("Antigravity 额度查询失败", "Antigravity quota query failed")
            return AgyQuotaPayload(
                available: false,
                mode: "unavailable",
                summary: nil,
                groups: [],
                fetched_at: nil,
                reason: String(GravdexFmt.redactSensitive(errText).prefix(200))
            )
        }

        var groups: [AgyQuotaGroup] = []
        groups.reserveCapacity(rawGroups.count)
        for (idx, gObj) in rawGroups.enumerated() {
            let gName = (gObj["name"] as? String)?.nonempty ?? "Group \(idx + 1)"
            let gDesc = (gObj["description"] as? String)?.nonempty
            let rawBuckets = gObj["buckets"] as? [[String: Any]] ?? []
            var buckets: [AgyQuotaBucket] = []
            buckets.reserveCapacity(rawBuckets.count)

            for (bIdx, bObj) in rawBuckets.enumerated() {
                let rawFrac: Double?
                if let d = bObj["remaining_fraction"] as? Double, d.isFinite {
                    rawFrac = d
                } else if let i = bObj["remaining_fraction"] as? Int {
                    rawFrac = Double(i)
                } else {
                    rawFrac = nil
                }
                guard let frac = rawFrac else { continue }
                let clamped = max(0.0, min(1.0, frac))
                let remPct = max(0, min(100, Int(round(clamped * 100.0))))
                let usedPct = max(0, min(100, 100 - remPct))

                let windowRaw = ((bObj["window"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let minutes = windowMinutes(for: windowRaw, name: (bObj["name"] as? String) ?? "")
                let resetEpoch = parseResetTime(bObj["reset_time"])
                let bid = (bObj["id"] as? String)?.nonempty ?? "\(gName.lowercased())-\(windowRaw.isEmpty ? "\(bIdx)" : windowRaw)"
                let bName = (bObj["name"] as? String)?.nonempty ?? windowRaw
                let detail = (bObj["description"] as? String)?.nonempty

                buckets.append(AgyQuotaBucket(
                    id: bid,
                    name: bName,
                    window: windowRaw.isEmpty ? (minutes >= 1440 ? "weekly" : "5h") : windowRaw,
                    remaining_percent: remPct,
                    used_percent: usedPct,
                    window_minutes: minutes,
                    resets_at: resetEpoch,
                    detail: detail
                ))
            }

            // Order short-term windows before weekly windows so Antigravity aligns with Codex.
            buckets.sort { a, b in
                let aRank = a.window_minutes > 0 ? a.window_minutes : Int.max
                let bRank = b.window_minutes > 0 ? b.window_minutes : Int.max
                if aRank != bRank { return aRank < bRank }
                return a.id < b.id
            }

            if !buckets.isEmpty {
                let gid = buckets.first?.id.split(separator: "-").first.map(String.init)
                    ?? gName.lowercased().replacingOccurrences(of: " ", with: "-")
                groups.append(AgyQuotaGroup(id: "\(gid)-\(idx)", name: gName, description: gDesc, buckets: buckets))
            }
        }

        // Keep Gemini primary group first when present.
        groups.sort { a, b in
            if a.isGeminiPrimary != b.isGeminiPrimary { return a.isGeminiPrimary }
            return false
        }

        if !groups.isEmpty {
            return AgyQuotaPayload(
                available: true,
                mode: "agy_cli",
                summary: description,
                groups: groups,
                fetched_at: fetchedAt,
                reason: nil
            )
        }

        // Workspace Team / PAYG accounts may return a textual summary without consumer buckets.
        if let info = (responseText?.nonempty ?? description?.nonempty), status == "SUCCESS" || status.isEmpty {
            return AgyQuotaPayload(
                available: true,
                mode: "summary_only",
                summary: String(GravdexFmt.redactSensitive(info).prefix(260)),
                groups: [],
                fetched_at: fetchedAt,
                reason: nil
            )
        }

        return AgyQuotaPayload(
            available: false,
            mode: "unavailable",
            summary: nil,
            groups: [],
            fetched_at: nil,
            reason: GravdexL10n.text("当前账号未返回可用额度", "No quota data returned for this account")
        )
    }

    private static func windowMinutes(for window: String, name: String) -> Int {
        switch window {
        case "5h": return 300
        case "weekly", "7d": return 10080
        case "daily", "1d", "24h": return 1440
        default:
            if window.hasSuffix("h"), let hrs = Int(window.dropLast()), hrs > 0 { return hrs * 60 }
            if window.hasSuffix("d"), let days = Int(window.dropLast()), days > 0 { return days * 1440 }
            if window.hasSuffix("m"), let mins = Int(window.dropLast()), mins > 0 { return mins }
            let low = name.lowercased()
            if low.contains("five hour") || low.contains("5-hour") || low.contains("5 hour") { return 300 }
            if low.contains("weekly") || low.contains("7-day") || low.contains("7 day") { return 10080 }
            return 0
        }
    }

    private static func parseResetTime(_ value: Any?) -> Double? {
        if let raw = value as? String, let date = GravdexFmt.parseISO(raw) {
            let epoch = date.timeIntervalSince1970
            // Treat Unix epoch sentinel ("1970-01-01T00:00:00Z") as unused / no active countdown.
            return epoch > 86400 ? epoch : nil
        }
        if let num = value as? Double, num.isFinite, num > 86400 {
            return num > 1e12 ? num / 1000.0 : num
        }
        if let num = value as? Int, num > 86400 {
            let d = Double(num)
            return d > 1e12 ? d / 1000.0 : d
        }
        return nil
    }
}

// MARK: - Adaptive Dual-Engine Quota Refresh Policy

struct QuotaRefreshPolicy: Equatable {
    struct Context: Equatable {
        var nowMono: TimeInterval
        var nowEpoch: TimeInterval
        var isVisible: Bool
        var lowPowerMode: Bool
        var lastAttemptMono: TimeInterval?
        var lastSuccessMono: TimeInterval?
        var lastFetchedEpoch: TimeInterval?
        var consecutiveFailures: Int
        var missingBinary: Bool
        var resetTimestamps: [Double]
        var hadRecentActivity: Bool
        var codexRunning: Bool = true
    }

    /// Codex uses lightweight JSON-RPC over an existing pipe plus real-time `account/rateLimits/updated` push.
    static func shouldRefreshCodex(_ ctx: Context) -> Bool {
        let now = ctx.nowMono
        if ctx.missingBinary {
            guard let last = ctx.lastAttemptMono else { return true }
            return now - last >= 600
        }
        if ctx.consecutiveFailures > 0, let last = ctx.lastAttemptMono {
            let backoff: TimeInterval
            switch ctx.consecutiveFailures {
            case 1: backoff = 30
            case 2: backoff = 60
            case 3: backoff = 180
            default: backoff = 300
            }
            return now - last >= (ctx.lowPowerMode ? backoff * 2 : backoff)
        }
        guard let lastSuccess = ctx.lastSuccessMono else {
            if let lastAttempt = ctx.lastAttemptMono { return now - lastAttempt >= 15 }
            return true
        }
        let elapsed = now - lastSuccess
        // Refresh promptly once a rolling window reset timestamp has just elapsed.
        if resetJustElapsed(resetTimestamps: ctx.resetTimestamps, fetchedEpoch: ctx.lastFetchedEpoch, nowEpoch: ctx.nowEpoch, grace: 2) {
            return elapsed >= 15
        }
        // Post-turn activity fallback when server did not emit a push notification.
        if ctx.hadRecentActivity && elapsed >= 10 {
            return true
        }
        let baseTTL: TimeInterval = ctx.isVisible ? 90 : (ctx.codexRunning ? 300 : 600)
        let ttl = ctx.lowPowerMode ? baseTTL * 2 : baseTTL
        return elapsed >= ttl
    }

    /// Antigravity spawns `agy usage --json` (~0.5s CPU, ~6-9s wall), so keep cadence strictly low-overhead.
    static func shouldRefreshAntigravity(_ ctx: Context) -> Bool {
        let now = ctx.nowMono
        if ctx.missingBinary {
            guard let last = ctx.lastAttemptMono else { return true }
            return now - last >= 600
        }
        if ctx.consecutiveFailures > 0, let last = ctx.lastAttemptMono {
            let backoff: TimeInterval
            switch ctx.consecutiveFailures {
            case 1: backoff = 60
            case 2: backoff = 180
            default: backoff = 600
            }
            return now - last >= (ctx.lowPowerMode ? backoff * 2 : backoff)
        }
        // In Low Power Mode while hidden, avoid spawning the CLI binary altogether.
        if ctx.lowPowerMode && !ctx.isVisible {
            return false
        }
        guard let lastSuccess = ctx.lastSuccessMono else {
            if let lastAttempt = ctx.lastAttemptMono { return now - lastAttempt >= 30 }
            return true
        }
        let elapsed = now - lastSuccess
        if resetJustElapsed(resetTimestamps: ctx.resetTimestamps, fetchedEpoch: ctx.lastFetchedEpoch, nowEpoch: ctx.nowEpoch, grace: 5) {
            return elapsed >= 30
        }
        if ctx.isVisible {
            let ttl: TimeInterval = ctx.lowPowerMode ? 300 : (ctx.hadRecentActivity ? 120 : 180)
            return elapsed >= ttl
        }
        let bgTTL: TimeInterval = ctx.hadRecentActivity ? 600 : 900
        return elapsed >= bgTTL
    }

    private static func resetJustElapsed(resetTimestamps: [Double], fetchedEpoch: TimeInterval?, nowEpoch: TimeInterval, grace: TimeInterval) -> Bool {
        guard let fetched = fetchedEpoch, fetched.isFinite, nowEpoch.isFinite else { return false }
        for raw in resetTimestamps where raw.isFinite && raw > 86400 {
            let target = raw > 1e12 ? raw / 1000.0 : raw
            if target > fetched && nowEpoch >= target + grace {
                return true
            }
        }
        return false
    }
}

// MARK: - Antigravity Quota Service (Single-Flight, Disk-Cached, Timeout-Safe)

final class AgyQuotaService: @unchecked Sendable {
    private let cacheURL: URL
    private let binaryLookup: () -> String?
    private let timeoutSeconds: TimeInterval
    private let queue = DispatchQueue(label: "Gravdex.agy-quota", qos: .utility)
    private let lock = NSLock()

    private var cached: AgyQuotaPayload?
    private var lastAttemptMono: TimeInterval?
    private var lastSuccessMono: TimeInterval?
    private var consecutiveFailures = 0
    private var missingBinary = false
    private var refreshing: DispatchGroup?
    private var activePid: pid_t = 0
    private var shuttingDown = false

    var onUpdated: (() -> Void)?

    init(
        cacheURL: URL = GravdexPaths.agyQuotaCacheFile,
        binaryLookup: @escaping () -> String? = AgyDiscovery.findAgyBinary,
        timeoutSeconds: TimeInterval = 20.0
    ) {
        self.cacheURL = cacheURL
        self.binaryLookup = binaryLookup
        self.timeoutSeconds = timeoutSeconds
        loadDiskCache()
    }

    private func loadDiskCache() {
        guard let data = try? Data(contentsOf: cacheURL),
              let decoded = try? JSONDecoder().decode(AgyQuotaPayload.self, from: data),
              decoded.available else { return }
        let age = max(0.0, Date().timeIntervalSince1970 - (decoded.fetched_at ?? 0))
        let mono = QuotaClock.now() - age
        lock.withLock {
            cached = decoded
            lastSuccessMono = mono
            lastAttemptMono = mono
        }
    }

    func getCachedQuota() -> AgyQuotaPayload? {
        lock.withLock { cached }
    }

    func isRefreshing() -> Bool {
        lock.withLock { refreshing != nil }
    }

    func policyContext(isVisible: Bool, lowPowerMode: Bool, hadRecentActivity: Bool,
                       nowMono: TimeInterval = QuotaClock.now(),
                       nowEpoch: TimeInterval = Date().timeIntervalSince1970) -> QuotaRefreshPolicy.Context {
        lock.withLock {
            QuotaRefreshPolicy.Context(
                nowMono: nowMono,
                nowEpoch: nowEpoch,
                isVisible: isVisible,
                lowPowerMode: lowPowerMode,
                lastAttemptMono: lastAttemptMono,
                lastSuccessMono: lastSuccessMono,
                lastFetchedEpoch: cached?.fetched_at,
                consecutiveFailures: consecutiveFailures,
                missingBinary: missingBinary,
                resetTimestamps: cached?.allResetTimestamps ?? [],
                hadRecentActivity: hadRecentActivity
            )
        }
    }

    /// Triggers an asynchronous single-flight refresh if policy allows. Returns true when a refresh starts.
    @discardableResult
    func refreshIfNeeded(isVisible: Bool, lowPowerMode: Bool, hadRecentActivity: Bool, force: Bool = false) -> Bool {
        let group: DispatchGroup? = lock.withLock {
            guard !shuttingDown, refreshing == nil else { return nil }
            if !force {
                let ctx = QuotaRefreshPolicy.Context(
                    nowMono: QuotaClock.now(),
                    nowEpoch: Date().timeIntervalSince1970,
                    isVisible: isVisible,
                    lowPowerMode: lowPowerMode,
                    lastAttemptMono: lastAttemptMono,
                    lastSuccessMono: lastSuccessMono,
                    lastFetchedEpoch: cached?.fetched_at,
                    consecutiveFailures: consecutiveFailures,
                    missingBinary: missingBinary,
                    resetTimestamps: cached?.allResetTimestamps ?? [],
                    hadRecentActivity: hadRecentActivity
                )
                guard QuotaRefreshPolicy.shouldRefreshAntigravity(ctx) else { return nil }
            }
            let next = DispatchGroup()
            next.enter()
            refreshing = next
            return next
        }
        guard let group else { return false }
        queue.async { [weak self] in
            guard let self else {
                group.leave()
                return
            }
            self.performRefresh(group: group)
        }
        return true
    }

    private enum SyncClaim {
        case wait(DispatchGroup)
        case run(DispatchGroup)
        case skip
    }

    /// Synchronous refresh primarily for deterministic unit tests and explicit callers.
    @discardableResult
    func refreshSync(force: Bool = false) -> AgyQuotaPayload {
        let claim: SyncClaim = lock.withLock {
            if shuttingDown { return .skip }
            if let existing = refreshing { return .wait(existing) }
            if !force {
                let ctx = QuotaRefreshPolicy.Context(
                    nowMono: QuotaClock.now(),
                    nowEpoch: Date().timeIntervalSince1970,
                    isVisible: true,
                    lowPowerMode: false,
                    lastAttemptMono: lastAttemptMono,
                    lastSuccessMono: lastSuccessMono,
                    lastFetchedEpoch: cached?.fetched_at,
                    consecutiveFailures: consecutiveFailures,
                    missingBinary: missingBinary,
                    resetTimestamps: cached?.allResetTimestamps ?? [],
                    hadRecentActivity: false
                )
                if !QuotaRefreshPolicy.shouldRefreshAntigravity(ctx) {
                    return .skip
                }
            }
            let next = DispatchGroup()
            next.enter()
            refreshing = next
            return .run(next)
        }
        switch claim {
        case .wait(let group):
            group.wait()
            return lock.withLock { cached } ?? unavailablePayload(GravdexL10n.text("Antigravity 额度不可用", "Antigravity quota unavailable"))
        case .run(let group):
            return performRefresh(group: group)
        case .skip:
            return lock.withLock { cached } ?? unavailablePayload(GravdexL10n.text("Antigravity 额度不可用", "Antigravity quota unavailable"))
        }
    }

    func shutdown() {
        let (pid, group): (pid_t, DispatchGroup?) = lock.withLock {
            shuttingDown = true
            return (activePid, refreshing)
        }
        if pid > 0 {
            terminatePid(pid)
        }
        _ = group?.wait(timeout: .now() + 2.0)
    }

    private func terminatePid(_ pid: pid_t) {
        guard pid > 1 else { return }
        _ = kill(pid, SIGTERM)
        let deadline = QuotaClock.now() + 0.6
        while GravdexPaths.pidIsAlive(pid) && QuotaClock.now() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if GravdexPaths.pidIsAlive(pid) {
            _ = kill(pid, SIGKILL)
        }
    }

    private func unavailablePayload(_ reason: String) -> AgyQuotaPayload {
        AgyQuotaPayload(available: false, mode: "unavailable", summary: nil, groups: [], fetched_at: nil, reason: reason)
    }

    @discardableResult
    private func performRefresh(group: DispatchGroup) -> AgyQuotaPayload {
        defer {
            lock.withLock {
                if refreshing === group { refreshing = nil }
            }
            group.leave()
        }

        guard let exe = binaryLookup() else {
            let nowMono = QuotaClock.now()
            let payload = unavailablePayload(GravdexL10n.text("未检测到 agy CLI（安装后自动显示额度）", "agy CLI not found (install to show quota)"))
            let stopped: Bool = lock.withLock {
                if shuttingDown { return true }
                missingBinary = true
                lastAttemptMono = nowMono
                consecutiveFailures += 1
                if cached?.available != true { cached = payload }
                return false
            }
            if !stopped { onUpdated?() }
            return lock.withLock { cached } ?? payload
        }

        let (result, binaryMissing) = runCLI(executable: exe)
        let doneMono = QuotaClock.now()
        let shouldPersist: Bool
        let shouldNotify: Bool
        let finalPayload: AgyQuotaPayload

        lock.lock()
        if shuttingDown {
            shouldPersist = false
            shouldNotify = false
            finalPayload = cached ?? result
        } else {
            missingBinary = binaryMissing
            lastAttemptMono = doneMono
            if result.available {
                consecutiveFailures = 0
                lastSuccessMono = doneMono
                cached = result
                shouldPersist = true
                finalPayload = result
            } else {
                consecutiveFailures += 1
                // Keep previously fetched valid quota visible if a transient fetch fails, while recording backoff.
                if cached?.available != true {
                    cached = result
                }
                shouldPersist = false
                finalPayload = cached ?? result
            }
            shouldNotify = true
        }
        lock.unlock()

        if shouldPersist {
            try? GravdexPaths.atomicWriteJSON(result, to: cacheURL)
        }
        if shouldNotify {
            onUpdated?()
        }
        return finalPayload
    }

    private func runCLI(executable: String) -> (payload: AgyQuotaPayload, missingBinary: Bool) {
        if lock.withLock({ shuttingDown }) {
            return (unavailablePayload(GravdexL10n.text("已取消", "Cancelled")), false)
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = ["usage", "--json"]
        proc.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        var env = ProcessInfo.processInfo.environment
        let pathEnv = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        let homeBin = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path
        var extra: [String] = []
        if !pathEnv.contains(homeBin) { extra.append(homeBin) }
        if !pathEnv.contains("/opt/homebrew/bin") { extra.append("/opt/homebrew/bin") }
        if !pathEnv.contains("/usr/local/bin") { extra.append("/usr/local/bin") }
        if !extra.isEmpty {
            env["PATH"] = (extra + [pathEnv]).joined(separator: ":")
        }
        proc.environment = env

        do {
            try proc.run()
        } catch {
            try? outPipe.fileHandleForReading.close()
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForWriting.close()
            let missing = !FileManager.default.isExecutableFile(atPath: executable)
            return (unavailablePayload(error.localizedDescription), missing)
        }

        // Close parent write ends immediately so EOF is observed cleanly when the child exits.
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        let childPid = proc.processIdentifier
        let abortedAfterLaunch: Bool = lock.withLock {
            if shuttingDown { return true }
            activePid = childPid
            return false
        }
        if abortedAfterLaunch {
            terminatePid(childPid)
            proc.waitUntilExit()
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()
            return (unavailablePayload(GravdexL10n.text("已取消", "Cancelled")), false)
        }
        defer {
            lock.withLock {
                if activePid == childPid { activePid = 0 }
            }
        }

        let maxBytes = 1_048_576
        final class OutputBox: @unchecked Sendable {
            let lock = NSLock()
            var stdout = Data()
            var stderr = Data()
            var stopReading = false
        }
        let box = OutputBox()
        let readGroup = DispatchGroup()

        func drain(_ handle: FileHandle, isStdout: Bool) {
            readGroup.enter()
            Thread.detachNewThread {
                defer {
                    try? handle.close()
                    readGroup.leave()
                }
                let fd = handle.fileDescriptor
                guard fd >= 0 else { return }
                _ = fcntl(fd, F_SETFL, O_NONBLOCK)
                var buf = [UInt8](repeating: 0, count: 8192)
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                while true {
                    pfd.revents = 0
                    let rc = poll(&pfd, 1, 100)
                    if rc < 0 && errno == EINTR { continue }
                    if rc == 0 {
                        if box.lock.withLock({ box.stopReading }) { break }
                        continue
                    }
                    guard rc > 0 else { break }
                    var eof = false
                    while true {
                        let n = Darwin.read(fd, &buf, buf.count)
                        if n < 0 {
                            if errno == EINTR { continue }
                            if errno == EAGAIN || errno == EWOULDBLOCK { break }
                            eof = true
                            break
                        }
                        if n == 0 {
                            eof = true
                            break
                        }
                        box.lock.withLock {
                            if isStdout {
                                let room = maxBytes - box.stdout.count
                                if room > 0 { box.stdout.append(buf, count: min(n, room)) }
                            } else {
                                let room = maxBytes - box.stderr.count
                                if room > 0 { box.stderr.append(buf, count: min(n, room)) }
                            }
                        }
                    }
                    if eof || (pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 { break }
                    if box.lock.withLock({ box.stopReading }) { break }
                }
            }
        }

        drain(outPipe.fileHandleForReading, isStdout: true)
        drain(errPipe.fileHandleForReading, isStdout: false)

        let exitGroup = DispatchGroup()
        exitGroup.enter()
        Thread.detachNewThread {
            proc.waitUntilExit()
            exitGroup.leave()
        }

        let timedOut = exitGroup.wait(timeout: .now() + timeoutSeconds) == .timedOut
        if timedOut {
            terminatePid(childPid)
            _ = exitGroup.wait(timeout: .now() + 1.5)
            box.lock.withLock { box.stopReading = true }
            _ = readGroup.wait(timeout: .now() + 0.5)
            return (unavailablePayload(GravdexL10n.text("Antigravity 额度同步超时", "Antigravity quota sync timed out")), false)
        }

        // Wait briefly for buffered stdout/stderr flush; stop poll loop promptly if an orphaned grandchild holds pipes open.
        if readGroup.wait(timeout: .now() + 0.6) == .timedOut {
            box.lock.withLock { box.stopReading = true }
            _ = readGroup.wait(timeout: .now() + 0.5)
        }
        let (stdout, stderr) = box.lock.withLock { (box.stdout, box.stderr) }

        // Even on non-zero exit, agy may print a structured JSON error payload to stdout.
        if !stdout.isEmpty {
            let parsed = AgyQuotaPayload.parse(cliOutput: stdout)
            if parsed.available || proc.terminationStatus == 0 {
                return (parsed, false)
            }
            if let reason = parsed.reason, !reason.isEmpty {
                return (parsed, false)
            }
        }
        let errText = String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let msg = errText.isEmpty
            ? GravdexL10n.text("agy usage 退出异常（\(proc.terminationStatus)）", "agy usage exited with status \(proc.terminationStatus)")
            : String(GravdexFmt.redactSensitive(errText).prefix(180))
        return (unavailablePayload(msg), false)
    }
}
