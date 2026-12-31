// Gravdex — Pure Swift Data Models, Helpers & Secret Redaction

import Foundation
import os

// Lightweight non-movable os_unfair_lock wrapper for hot-path synchronization.
final class UnfairLock: @unchecked Sendable {
    private let raw: UnsafeMutablePointer<os_unfair_lock>

    init() {
        raw = .allocate(capacity: 1)
        raw.initialize(to: os_unfair_lock())
    }

    deinit {
        raw.deinitialize(count: 1)
        raw.deallocate()
    }

    @inline(__always) func lock() { os_unfair_lock_lock(raw) }
    @inline(__always) func unlock() { os_unfair_lock_unlock(raw) }

    @inline(__always) func withLock<T>(_ body: () throws -> T) rethrows -> T {
        os_unfair_lock_lock(raw)
        defer { os_unfair_lock_unlock(raw) }
        return try body()
    }
}

public enum GravdexMeta {
    static var supportsUserNotifications: Bool { Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil }
    static let appName = "Gravdex"
    static let version = "4.6.0"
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
    private static let standalonePipe = try! NSRegularExpression(pattern: #"(?<!\S)\|(?!\S)"#)

    static func plainPreview(_ input: String) -> String {
        guard !input.isEmpty else { return "" }
        var text = input
        if text.utf8.contains(124) {
            let ns = text as NSString
            if let divider = tableDivider.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) {
                let rawBefore = ns.substring(to: divider.range.location)
                let before = rawBefore.trimmingCharacters(in: .whitespacesAndNewlines)
                let hadTrailingNewline = rawBefore.reversed().prefix(while: \.isWhitespace).contains(where: \.isNewline)
                let prefix: String?
                if let newline = before.lastIndex(where: \.isNewline) {
                    prefix = String(before[..<newline]).nonempty
                } else if !hadTrailingNewline,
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
            if text.utf8.contains(124) {
                let nsText = text as NSString
                text = standalonePipe.stringByReplacingMatches(in: text, options: [], range: NSRange(location: 0, length: nsText.length), withTemplate: " ")
            }
        }
        let hasMarkdownMarker: Bool = text.utf8.withContiguousStorageIfAvailable { buf in
            guard let base = buf.baseAddress else { return false }
            var i = 0
            let n = buf.count
            while i < n {
                let b = base[i]
                if b == 91 || b == 42 || b == 95 || b == 96 { return true }
                i &+= 1
            }
            return false
        } ?? text.utf8.contains(where: { $0 == 91 || $0 == 42 || $0 == 95 || $0 == 96 })
        let plain: String
        if hasMarkdownMarker,
           let parsed = try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            plain = String(parsed.characters)
        } else {
            plain = text
        }
        return collapseWhitespace(plain)
    }

    private static func collapseWhitespace(_ s: String) -> String {
        if case let .some(.some(fast)) = s.utf8.withContiguousStorageIfAvailable({ buf -> String? in
            guard let base = buf.baseAddress else { return "" }
            let n = buf.count
            if n == 0 { return "" }
            // Fast scan: check if string is pure ASCII and already collapsed.
            var needsRewrite = false
            var inSpace = true
            var i = 0
            while i < n {
                let b = base[i]
                if b >= 128 { return nil }
                if b == 32 {
                    if inSpace { needsRewrite = true }
                    inSpace = true
                } else if b >= 9 && b <= 13 {
                    needsRewrite = true
                    inSpace = true
                } else {
                    inSpace = false
                }
                i &+= 1
            }
            if inSpace { needsRewrite = true }
            if !needsRewrite { return s }
            var out: [UInt8] = []
            out.reserveCapacity(n)
            var pendingSpace = false
            var started = false
            i = 0
            while i < n {
                let b = base[i]
                if b == 32 || (b >= 9 && b <= 13) {
                    if started { pendingSpace = true }
                } else {
                    if pendingSpace {
                        out.append(32)
                        pendingSpace = false
                    }
                    out.append(b)
                    started = true
                }
                i &+= 1
            }
            return String(decoding: out, as: UTF8.self)
        }) {
            return fast
        }
        return s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func stableID(_ data: Data) -> String {
        let hash: UInt64 = data.withUnsafeBytes { raw in
            var h: UInt64 = 14695981039346656037
            if let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                let count = raw.count
                var i = 0
                let limit4 = count &- 3
                while i < limit4 {
                    h = (h ^ UInt64(base[i])) &* 1099511628211
                    h = (h ^ UInt64(base[i &+ 1])) &* 1099511628211
                    h = (h ^ UInt64(base[i &+ 2])) &* 1099511628211
                    h = (h ^ UInt64(base[i &+ 3])) &* 1099511628211
                    i &+= 4
                }
                while i < count {
                    h = (h ^ UInt64(base[i])) &* 1099511628211
                    i &+= 1
                }
            }
            return h
        }
        return String(hash, radix: 16)
    }

    @inline(__always)
    private static func digit(_ value: Int) -> UInt8 {
        UInt8(truncatingIfNeeded: 48 &+ value)
    }

    private static func formatHMS(hour: Int, minute: Int, second: Int) -> String {
        var bytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (
            digit(hour / 10), digit(hour % 10), 58,
            digit(minute / 10), digit(minute % 10), 58,
            digit(second / 10), digit(second % 10)
        )
        return withUnsafeBytes(of: &bytes) { String(decoding: $0, as: UTF8.self) }
    }

    private static func formatYMD(year: Int, month: Int, day: Int) -> String {
        let y = max(0, min(9999, year))
        var bytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (
            digit(y / 1000), digit((y / 100) % 10), digit((y / 10) % 10), digit(y % 10), 45,
            digit(month / 10), digit(month % 10), 45,
            digit(day / 10), digit(day % 10)
        )
        return withUnsafeBytes(of: &bytes) { String(decoding: $0, as: UTF8.self) }
    }

    static func nowISO() -> String {
        var seconds = time_t(floor(Date().timeIntervalSince1970))
        var local = tm()
        localtime_r(&seconds, &local)
        let y = max(0, min(9999, Int(local.tm_year) + 1900))
        let mon = Int(local.tm_mon) + 1
        let day = Int(local.tm_mday)
        let hr = Int(local.tm_hour)
        let min = Int(local.tm_min)
        let sec = Int(local.tm_sec)
        let gmtoff = Int(local.tm_gmtoff)
        let sign: UInt8 = gmtoff < 0 ? 45 : 43
        let absOff = abs(gmtoff)
        let offH = absOff / 3600
        let offM = (absOff % 3600) / 60
        var bytes: (
            UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8,
            UInt8, UInt8
        ) = (
            digit(y / 1000), digit((y / 100) % 10), digit((y / 10) % 10), digit(y % 10), 45,
            digit(mon / 10), digit(mon % 10), 45,
            digit(day / 10), digit(day % 10), 84,
            digit(hr / 10), digit(hr % 10), 58,
            digit(min / 10), digit(min % 10), 58,
            digit(sec / 10), digit(sec % 10), sign,
            digit(offH / 10), digit(offH % 10), 58,
            digit(offM / 10), digit(offM % 10)
        )
        return withUnsafeBytes(of: &bytes) { String(decoding: $0, as: UTF8.self) }
    }

    static func todayString(_ date: Date = Date()) -> String {
        var seconds = time_t(floor(date.timeIntervalSince1970))
        var local = tm()
        localtime_r(&seconds, &local)
        return formatYMD(year: Int(local.tm_year) + 1900, month: Int(local.tm_mon) + 1, day: Int(local.tm_mday))
    }

    private static let clockRawLock: UnsafeMutablePointer<os_unfair_lock> = {
        let ptr = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        ptr.initialize(to: os_unfair_lock())
        return ptr
    }()
    private static var lastClockKey = ""
    private static var lastClockVal: String?
    private static var clocks: [String: String] = [:]

    static func clockTime(_ iso: String) -> String {
        os_unfair_lock_lock(clockRawLock)
        if let hit = lastClockVal, iso == lastClockKey {
            os_unfair_lock_unlock(clockRawLock)
            return hit
        }
        if let hit = clocks[iso] {
            lastClockKey = iso
            lastClockVal = hit
            os_unfair_lock_unlock(clockRawLock)
            return hit
        }
        os_unfair_lock_unlock(clockRawLock)

        guard let date = parseISO(iso) else { return iso.count >= 19 ? String(iso.dropFirst(11).prefix(8)) : iso }
        var seconds = time_t(floor(date.timeIntervalSince1970))
        var local = tm()
        localtime_r(&seconds, &local)
        let value = formatHMS(hour: Int(local.tm_hour), minute: Int(local.tm_min), second: Int(local.tm_sec))

        os_unfair_lock_lock(clockRawLock)
        if clocks.count >= 1024 { clocks.removeAll(keepingCapacity: true) }
        clocks[iso] = value
        lastClockKey = iso
        lastClockVal = value
        os_unfair_lock_unlock(clockRawLock)
        return value
    }

    private static func parseISOBytes(_ base: UnsafePointer<UInt8>, count n: Int) -> Date? {
        guard n >= 20 else { return nil }
        guard base[4] == 45 && base[7] == 45 && (base[10] == 84 || base[10] == 116)
                && base[13] == 58 && base[16] == 58 else { return nil }
        let d0 = Int(base[0]) &- 48, d1 = Int(base[1]) &- 48, d2 = Int(base[2]) &- 48, d3 = Int(base[3]) &- 48
        let m0 = Int(base[5]) &- 48, m1 = Int(base[6]) &- 48
        let day0 = Int(base[8]) &- 48, day1 = Int(base[9]) &- 48
        let h0 = Int(base[11]) &- 48, h1 = Int(base[12]) &- 48
        let min0 = Int(base[14]) &- 48, min1 = Int(base[15]) &- 48
        let s0 = Int(base[17]) &- 48, s1 = Int(base[18]) &- 48
        guard (d0 | d1 | d2 | d3 | m0 | m1 | day0 | day1 | h0 | h1 | min0 | min1 | s0 | s1) >= 0,
              d0 <= 9 && d1 <= 9 && d2 <= 9 && d3 <= 9 && m0 <= 9 && m1 <= 9
                && day0 <= 9 && day1 <= 9 && h0 <= 9 && h1 <= 9
                && min0 <= 9 && min1 <= 9 && s0 <= 9 && s1 <= 9 else { return nil }
        let year = ((d0 &* 10 &+ d1) &* 10 &+ d2) &* 10 &+ d3
        let month = m0 &* 10 &+ m1
        guard month >= 1 && month <= 12 else { return nil }
        let day = day0 &* 10 &+ day1
        let maxDay: Int
        if month == 2 {
            maxDay = ((year & 3) == 0 && (year % 100 != 0 || year % 400 == 0)) ? 29 : 28
        } else if month == 4 || month == 6 || month == 9 || month == 11 {
            maxDay = 30
        } else {
            maxDay = 31
        }
        guard day >= 1 && day <= maxDay else { return nil }
        let hour = h0 &* 10 &+ h1
        let minute = min0 &* 10 &+ min1
        let second = s0 &* 10 &+ s1
        guard hour < 24 && minute < 60 && second < 60 else { return nil }

        var i = 19
        var fraction = 0.0
        if base[i] == 46 {
            i &+= 1
            guard i < n else { return nil }
            let first = Int(base[i]) &- 48
            guard first >= 0 && first <= 9 else { return nil }
            var fracNum = first
            var fracDiv = 10
            i &+= 1
            while i < n {
                let d = Int(base[i]) &- 48
                if d < 0 || d > 9 { break }
                if fracDiv < 1_000_000_000 {
                    fracNum = fracNum &* 10 &+ d
                    fracDiv = fracDiv &* 10
                }
                i &+= 1
            }
            fraction = Double(fracNum) / Double(fracDiv)
        }
        guard i < n else { return nil }
        var offset = 0
        let zone = base[i]
        if zone == 90 || zone == 122 {
            i &+= 1
        } else if zone == 43 || zone == 45 {
            i &+= 1
            guard i &+ 2 <= n else { return nil }
            let th0 = Int(base[i]) &- 48, th1 = Int(base[i &+ 1]) &- 48
            guard (th0 | th1) >= 0 && th0 <= 9 && th1 <= 9 else { return nil }
            let tzH = th0 &* 10 &+ th1
            guard tzH <= 23 else { return nil }
            i &+= 2
            if i < n && base[i] == 58 { i &+= 1 }
            guard i &+ 2 <= n else { return nil }
            let tm0 = Int(base[i]) &- 48, tm1 = Int(base[i &+ 1]) &- 48
            guard (tm0 | tm1) >= 0 && tm0 <= 9 && tm1 <= 9 else { return nil }
            let tzM = tm0 &* 10 &+ tm1
            guard tzM < 60 else { return nil }
            i &+= 2
            offset = (tzH &* 3600 &+ tzM &* 60) &* (zone == 45 ? -1 : 1)
        } else {
            return nil
        }
        guard i == n else { return nil }

        // Howard Hinnant proleptic Gregorian days-from-civil algorithm (zero libc/mutex overhead).
        let y = month <= 2 ? year &- 1 : year
        let era = (y >= 0 ? y : y &- 399) / 400
        let yoe = y &- era &* 400
        let doy = (153 &* (month &+ (month > 2 ? -3 : 9)) &+ 2) / 5 &+ day &- 1
        let doe = yoe &* 365 &+ yoe / 4 &- yoe / 100 &+ doy
        let days = era &* 146097 &+ doe &- 719468
        let epoch = days &* 86400 &+ hour &* 3600 &+ minute &* 60 &+ second &- offset
        return Date(timeIntervalSince1970: Double(epoch) + fraction)
    }

    private static let dateRawLock: UnsafeMutablePointer<os_unfair_lock> = {
        let ptr = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        ptr.initialize(to: os_unfair_lock())
        return ptr
    }()
    private static var lastISOKey = ""
    private static var lastISODate: Date?

    static func parseISO(_ raw: String) -> Date? {
        os_unfair_lock_lock(dateRawLock)
        if let hit = lastISODate, raw == lastISOKey {
            os_unfair_lock_unlock(dateRawLock)
            return hit
        }
        os_unfair_lock_unlock(dateRawLock)

        let parsed: Date?
        if let result = raw.utf8.withContiguousStorageIfAvailable({ buf -> Date? in
            guard let base = buf.baseAddress else { return nil }
            return parseISOBytes(base, count: buf.count)
        }) {
            parsed = result
        } else {
            let bytes = Array(raw.utf8)
            parsed = bytes.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return nil }
                return parseISOBytes(base, count: buf.count)
            }
        }
        if let parsed {
            os_unfair_lock_lock(dateRawLock)
            lastISOKey = raw
            lastISODate = parsed
            os_unfair_lock_unlock(dateRawLock)
        }
        return parsed
    }

    static func elapsedClock(_ ms: Int) -> String {
        let seconds = max(0, ms) / 1000
        let minutes = String(format: "%02d:%02d", (seconds / 60) % 60, seconds % 60)
        return seconds < 3600 ? minutes : "\(seconds / 3600):\(minutes)"
    }

    static func duration(_ ms: Int) -> String {
        let clamped = max(0, ms)
        if clamped < 1000 { return "\(clamped)ms" }
        let sec = Double(clamped) / 1000.0
        if sec < 60 {
            let tenths = Int((sec * 10.0).rounded(.toNearestOrEven))
            return "\(tenths / 10).\(tenths % 10)s"
        }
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
        if let e = epoch, e.isFinite, e > 0 {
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
        guard let r = resetsAt, r.isFinite, r > 0 else { return "—" }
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
        guard let clean = path.nonempty else { return GravdexL10n.text("通用", "General", lang: lang) }
        var end = clean.endIndex
        while end > clean.startIndex && clean[clean.index(before: end)] == "/" {
            end = clean.index(before: end)
        }
        if end == clean.startIndex { return "/" }
        let trimmed = clean[..<end]
        if let slash = trimmed.lastIndex(of: "/") {
            return String(trimmed[trimmed.index(after: slash)...])
        }
        return String(trimmed)
    }

    private static let pathLock = UnfairLock()
    private static var paths: [String: (dev_t, ino_t, String)] = [:]

    private static let excludedProjects: Set<String> = {
        let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        return ["/", "/private/tmp", "/tmp", "/Applications", "/Users", "/System", "/Library",
                normPath(home), normPath(NSHomeDirectory())]
    }()
    private static var projectPaths: [String: (device: dev_t, inode: ino_t, canonical: String, allowed: Bool)] = [:]

    private static let orcaProbeBytes: [UInt8] = Array("orca-agent-check".utf8)

    private static func containsOrcaProbe(_ s: String) -> Bool {
        if let hit = s.utf8.withContiguousStorageIfAvailable({ buf -> Bool in
            guard buf.count >= 16, let base = buf.baseAddress else { return false }
            return orcaProbeBytes.withUnsafeBytes { needle in
                Darwin.memmem(base, buf.count, needle.baseAddress, needle.count) != nil
            }
        }) {
            return hit
        }
        return s.contains("orca-agent-check")
    }

    static func isProjectDirectory(_ path: String) -> Bool { normalizedProjectDirectory(path) != nil }

    static func normalizedProjectDirectory(_ path: String) -> String? {
        guard let raw = path.nonempty else { return nil }
        let firstByte = raw.utf8.first
        guard firstByte == 47 || (firstByte == 126 && raw.hasPrefix("~/")),
              !containsOrcaProbe(raw) else { return nil }
        let expanded = firstByte == 126 ? (raw as NSString).expandingTildeInPath : raw
        var info = stat()
        guard lstat(expanded, &info) == 0 else {
            _ = pathLock.withLock { projectPaths.removeValue(forKey: expanded) }
            return nil
        }
        let isSymlink = (info.st_mode & S_IFMT) == S_IFLNK
        if isSymlink {
            guard stat(expanded, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                _ = pathLock.withLock { projectPaths.removeValue(forKey: expanded) }
                return nil
            }
        } else if (info.st_mode & S_IFMT) != S_IFDIR {
            _ = pathLock.withLock { projectPaths.removeValue(forKey: expanded) }
            return nil
        }

        if let hit = pathLock.withLock({ projectPaths[expanded] }), hit.device == info.st_dev && hit.inode == info.st_ino {
            if !isSymlink && hit.canonical == expanded {
                return hit.allowed ? hit.canonical : nil
            }
            var target = stat()
            if lstat(hit.canonical, &target) == 0 && target.st_dev == hit.device && target.st_ino == hit.inode {
                return hit.allowed ? hit.canonical : nil
            }
        }
        let canonical = normPath(expanded)
        let allowed = !excludedProjects.contains(canonical) && !containsOrcaProbe(canonical)
        pathLock.withLock {
            if projectPaths.count >= 2048 { projectPaths.removeAll(keepingCapacity: true) }
            projectPaths[expanded] = (info.st_dev, info.st_ino, canonical, allowed)
        }
        return allowed ? canonical : nil
    }

    static func normPath(_ path: String) -> String {
        guard let trimmed = path.nonempty else { return "" }
        let expanded = trimmed.utf8.first == 126 ? (trimmed as NSString).expandingTildeInPath : trimmed
        var info = stat()
        var exists = false
        if lstat(expanded, &info) == 0 {
            let isSymlink = (info.st_mode & S_IFMT) == S_IFLNK
            if isSymlink {
                exists = stat(expanded, &info) == 0
            } else {
                exists = true
            }
            if exists, let hit = pathLock.withLock({ paths[expanded] }), hit.0 == info.st_dev && hit.1 == info.st_ino {
                if !isSymlink && hit.2 == expanded { return hit.2 }
                var canonical = stat()
                if lstat(hit.2, &canonical) == 0 && canonical.st_dev == hit.0 && canonical.st_ino == hit.1 { return hit.2 }
            }
        }
        guard let resolved = realpath(expanded, nil) else {
            // realpath(3) requires an existing leaf. Walk path components upward
            // strictly by length (avoiding URL.deleteLastPathComponent which loops on "..").
            let absolute = expanded.utf8.first == 47
                ? expanded
                : FileManager.default.currentDirectoryPath + "/" + expanded
            var components = absolute.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            var suffix: [String] = []
            while !components.isEmpty {
                suffix.append(components.removeLast())
                let candidate = components.isEmpty ? "/" : "/" + components.joined(separator: "/")
                if let prefix = realpath(candidate, nil) {
                    defer { free(prefix) }
                    var parts = String(cString: prefix).split(separator: "/", omittingEmptySubsequences: true).map(String.init)
                    for component in suffix.reversed() {
                        if component == ".." {
                            if !parts.isEmpty { parts.removeLast() }
                        } else if component != "." {
                            parts.append(component)
                        }
                    }
                    return parts.isEmpty ? "/" : "/" + parts.joined(separator: "/")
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

    private static let secretPatterns: [(regex: NSRegularExpression, template: String)] = {
        let specs: [(String, String)] = [
            ("(?i)(bearer\\s+)[^\\s\"'&;,]+", "$1***"),
            (#"(?i)((?:csrf_token|token|api[_-]?key|secret|password|passwd|authorization|signature)["']?\s*[:=]\s*)(?:"[^"]*"|'[^']*'|[^\s&;,]+)"#, "$1***"),
            (#"eyJ[A-Za-z0-9_-]*\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+"#, "***"),
            (#"AKIA[A-Z0-9]{16}"#, "***"),
            (#"(?i)(?<=://)[^/@\s]+:[^/@\s]+(?=@)"#, "***"),
            ("(?i)sk-[a-z0-9_-]{12,}", "***"),
            ("(?i)gh[pousr]_[a-z0-9_]{16,}", "***"),
        ]
        return specs.compactMap { pattern, template in
            (try? NSRegularExpression(pattern: pattern)).map { ($0, template) }
        }
    }()

    // 256-entry lookup table marking bytes that can trigger any secret pattern:
    // 1 = punctuation/token trigger (:, =, @, ., -, _, A, e, b/B, t/T, a, s/S, p/P) or non-ASCII (>=128).
    private static let secretTriggerTable: [UInt8] = {
        var t = [UInt8](repeating: 0, count: 256)
        for b in [58, 61, 64, 46, 45, 95, 65, 97, 66, 98, 101, 80, 112, 83, 115, 84, 116] {
            t[b] = 1
        }
        for b in 128..<256 { t[b] = 1 }
        return t
    }()

    // Sound UTF-8 trigger pre-filter: returns a bitmask of patterns that could possibly match.
    private static func secretCandidateMask(_ bytes: UnsafePointer<UInt8>, count n: Int) -> UInt8 {
        var hasColonOrEq = false
        var hasAt = false
        var hasSchemeSep = false
        var hasNonASCII = false
        var hasPat1Keyword = false
        var hasEyJ = false
        var dotCount = 0
        var mask: UInt8 = 0
        secretTriggerTable.withUnsafeBufferPointer { tblBuf in
            guard let tbl = tblBuf.baseAddress else { return }
            var i = 0
            while i < n {
                let b = bytes[i]
                if tbl[Int(b)] != 0 {
                    if b >= 128 {
                        hasNonASCII = true
                    } else if b == 58 { // ':'
                        hasColonOrEq = true
                        if i &+ 2 < n && bytes[i &+ 1] == 47 && bytes[i &+ 2] == 47 { hasSchemeSep = true }
                    } else if b == 61 { // '='
                        hasColonOrEq = true
                    } else if b == 64 { // '@'
                        hasAt = true
                    } else if b == 46 { // '.'
                        if dotCount < 2 { dotCount &+= 1 }
                    } else if b == 45 { // '-' -> sk-
                        if i >= 2 && i &+ 12 < n && (hasNonASCII || ((bytes[i &- 2] | 0x20) == 115 && (bytes[i &- 1] | 0x20) == 107)) {
                            mask |= 1 << 5
                        }
                    } else if b == 95 { // '_' -> gh[pousr]_
                        if i >= 3 && i &+ 16 < n && (bytes[i &- 3] | 0x20) == 103 && (bytes[i &- 2] | 0x20) == 104 {
                            mask |= 1 << 6
                        }
                    } else if b == 101 { // 'e' -> eyJ
                        if i &+ 3 < n && bytes[i &+ 1] == 121 && bytes[i &+ 2] == 74 { hasEyJ = true }
                    } else {
                        if b == 65 && i &+ 20 <= n && bytes[i &+ 1] == 75 && bytes[i &+ 2] == 73 && bytes[i &+ 3] == 65 {
                            mask |= 1 << 3
                        }
                        let low = b | 0x20
                        if low == 98 && (mask & 1) == 0 && i &+ 6 < n
                            && (bytes[i &+ 1] | 0x20) == 101 && (bytes[i &+ 2] | 0x20) == 97
                            && (bytes[i &+ 3] | 0x20) == 114 && (bytes[i &+ 4] | 0x20) == 101
                            && (bytes[i &+ 5] | 0x20) == 114 {
                            mask |= 1 << 0
                        } else if !hasPat1Keyword && i &+ 3 <= n {
                            let c1 = bytes[i &+ 1] | 0x20
                            let c2 = bytes[i &+ 2] | 0x20
                            if (low == 116 && c1 == 111 && c2 == 107)
                                || (low == 97 && ((c1 == 112 && c2 == 105) || (c1 == 117 && c2 == 116)))
                                || (low == 115 && ((c1 == 101 && c2 == 99) || (c1 == 105 && c2 == 103)))
                                || (low == 112 && c1 == 97 && c2 == 115) {
                                hasPat1Keyword = true
                            }
                        }
                    }
                }
                i &+= 1
            }
        }
        if hasColonOrEq && (hasPat1Keyword || hasNonASCII) { mask |= 1 << 1 }
        if hasEyJ && dotCount >= 2 { mask |= 1 << 2 }
        if hasSchemeSep && hasAt { mask |= 1 << 4 }
        if hasNonASCII && (mask & (1 << 5)) == 0 {
            var j = 0
            while j &+ 12 < n {
                if bytes[j] == 45 { mask |= 1 << 5; break }
                j &+= 1
            }
        }
        return mask
    }

    static func redactSensitive(_ input: String) -> String {
        guard !input.isEmpty else { return "" }
        let mask: UInt8 = input.utf8.withContiguousStorageIfAvailable { buf in
            guard let base = buf.baseAddress else { return 0 }
            return secretCandidateMask(base, count: buf.count)
        } ?? 0x7F
        guard mask != 0 else { return input }
        var out = input
        for (idx, entry) in secretPatterns.enumerated() {
            guard (mask & (1 << idx)) != 0 else { continue }
            let ns = out as NSString
            out = entry.regex.stringByReplacingMatches(in: out, options: [], range: NSRange(location: 0, length: ns.length), withTemplate: entry.template)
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
            if let f = value as? Double, f.isFinite { return GravdexFmt.nonnegativeInt(f) }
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

    func activityLabel(_ language: AppLanguage) -> String {
        switch self {
        case .coding: return GravdexL10n.text("编辑文件", "Editing Files", lang: language)
        case .executing: return GravdexL10n.text("运行命令", "Running Command", lang: language)
        case .waiting: return GravdexL10n.text("等待响应", "Waiting", lang: language)
        case .connecting: return GravdexL10n.text("正在连接", "Connecting", lang: language)
        default: return GravdexL10n.text("深度思考", "Thinking", lang: language)
        }
    }

    static func resolve(isRunning: Bool, status: String?, steps: [JobStep]) -> OrbPhase {
        if !isRunning {
            guard let st = status, !st.isEmpty else { return .idle }
            return st == "completed" ? .completed : .failed
        }
        guard let last = steps.last else { return .connecting }
        return phase(for: last.kind)
    }

    static func phase(for kind: String) -> OrbPhase {
        switch kind {
        case "fileChange": return .coding
        case "commandExecution", "mcpToolCall", "dynamicToolCall", "webSearch": return .executing
        default: return .thinking
        }
    }
}

struct JobRecord: Codable, Equatable, Identifiable {
    var id: String { job_id }
    var job_id: String
    var binding_id: String? = nil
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

    // Only the engine that owns a background task can interrupt it.
    var isSynchronous: Bool { job_id.hasPrefix("sync-") }
    var canCancel: Bool { status == "running" && !isSynchronous && server_pid == Int(getpid()) }

    func updatingElapsed(at now: TimeInterval) -> Self {
        guard status == "running" else { return self }
        var copy = self
        copy.elapsed_ms = GravdexFmt.nonnegativeInt((now - started_at_ts) * 1000)
        return copy
    }

    // A detached task can still be stopped and must count towards quit warnings.
    var withoutHistory: Self {
        var copy = self
        copy.binding_id = nil
        copy.thread_id = nil
        copy.turn_id = nil
        copy.cwd = ""
        copy.prompt_preview = ""
        copy.progress_note = GravdexL10n.text("连线已断开", "Wire disconnected")
        copy.summary_text = ""
        copy.steps = []
        copy.changed_files = []
        copy.diff_stat = ""
        copy.error = nil
        copy.wait_command = ""
        return copy
    }

    static func runningFirst(_ a: Self, _ b: Self) -> Bool {
        if (a.status == "running") != (b.status == "running") { return a.status == "running" }
        if a.started_at_ts == b.started_at_ts { return a.job_id < b.job_id }
        return a.started_at_ts > b.started_at_ts
    }

    var orbPhase: OrbPhase {
        if status == "running", isSynchronous, let current = OrbPhase(rawValue: phase) { return current }
        if status == "running", steps.isEmpty, phase == "thinking" { return .thinking }
        if status == "running", phase == "waiting" { return .waiting }
        return OrbPhase.resolve(isRunning: status == "running", status: status, steps: steps)
    }

    func toDict() -> [String: Any] {
        var d: [String: Any] = [
            "job_id": job_id,
            "effective_sandbox": effective_sandbox ?? (sandbox == "read-only" ? "read-only" : "unknown"),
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
        if isSynchronous { d["synchronous"] = true }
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
    var permission_mode: String? = nil
    var previous_thread_ids: [String]? = nil
    var thread_generation: Int? = nil
    var auto_rotate_context: Bool? = nil
    var auto_archive_rotated: Bool? = nil
    var carry_handoff_summary: Bool? = nil
    var compaction_count: Int? = nil
    var generation_turn_count: Int? = nil
    var last_context_tokens: Int? = nil
    var context_window_tokens: Int? = nil
    var pending_handoff: String? = nil
    var last_rotated_at: String? = nil
    var enabled: Bool
    var created_at: String?
    var updated_at: String?
    var last_activity_at: String?
    var message_count: Int?
    var collaboration: WireRules? = nil
    var historyHash: Data? = nil

    func ownsThread(_ tid: String) -> Bool {
        let clean = tid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        return codex_thread_id == clean || (previous_thread_ids?.contains(clean) ?? false)
    }

    func sameConnection(as other: Self) -> Bool {
        id == other.id && cwd == other.cwd && agy_conversation_id == other.agy_conversation_id &&
            (ownsThread(other.codex_thread_id) || other.ownsThread(codex_thread_id))
    }

    var rules: WireRules { collaboration ?? WireRules() }
    var permissionMode: CodexPermissionMode { CodexPermissionMode(canonical: permission_mode) ?? .defaultMode }
    var previousThreadIds: [String] { previous_thread_ids ?? [] }
    var threadGeneration: Int { max(1, thread_generation ?? 1) }
    var autoRotateContext: Bool { auto_rotate_context ?? true }
    var autoArchiveRotated: Bool { auto_archive_rotated ?? true }
    var carryHandoffSummary: Bool { carry_handoff_summary ?? true }
    var compactionCount: Int { max(0, compaction_count ?? 0) }
    var generationTurnCount: Int { max(0, generation_turn_count ?? 0) }
    var lastContextTokens: Int { max(0, last_context_tokens ?? 0) }
    var contextWindowTokens: Int { max(0, context_window_tokens ?? 0) }

    var contextUsageRatio: Double {
        guard contextWindowTokens > 0, lastContextTokens > 0 else { return 0 }
        return min(1.0, Double(lastContextTokens) / Double(contextWindowTokens))
    }

    var shouldAutoRotate: Bool {
        guard enabled && autoRotateContext else { return false }
        if compactionCount >= CodexContextPolicy.autoRotateCompactionThreshold { return true }
        if contextWindowTokens > 0 && contextUsageRatio >= CodexContextPolicy.autoRotateWindowRatio { return true }
        if generationTurnCount >= CodexContextPolicy.autoRotateTurnThreshold { return true }
        return false
    }
}

struct BindingsDocument: Codable {
    var version: Int = 1
    var bindings: [SessionBinding] = []
    var pendingRemoval: WireHistory.Removal? = nil
    var deferredRemovals: [WireHistory.Removal]? = nil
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
    var activeThreadIds = Set<String>()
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
        binding_id = try fields.decodeIfPresent(String.self, forKey: .binding_id)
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
        summary_text = try fields.decodeIfPresent(String.self, forKey: .summary_text) ?? ""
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
        pendingRemoval = try fields.decodeIfPresent(WireHistory.Removal.self, forKey: .pendingRemoval)
        deferredRemovals = try fields.decodeIfPresent([WireHistory.Removal].self, forKey: .deferredRemovals)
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
        permission_mode = try fields.decodeIfPresent(String.self, forKey: .permission_mode)
        previous_thread_ids = try fields.decodeIfPresent([String].self, forKey: .previous_thread_ids)
        thread_generation = try fields.decodeIfPresent(Int.self, forKey: .thread_generation)
        auto_rotate_context = try fields.decodeIfPresent(Bool.self, forKey: .auto_rotate_context)
        auto_archive_rotated = try fields.decodeIfPresent(Bool.self, forKey: .auto_archive_rotated)
        carry_handoff_summary = try fields.decodeIfPresent(Bool.self, forKey: .carry_handoff_summary)
        compaction_count = try fields.decodeIfPresent(Int.self, forKey: .compaction_count)
        generation_turn_count = try fields.decodeIfPresent(Int.self, forKey: .generation_turn_count)
        last_context_tokens = try fields.decodeIfPresent(Int.self, forKey: .last_context_tokens)
        context_window_tokens = try fields.decodeIfPresent(Int.self, forKey: .context_window_tokens)
        pending_handoff = try fields.decodeIfPresent(String.self, forKey: .pending_handoff)
        last_rotated_at = try fields.decodeIfPresent(String.self, forKey: .last_rotated_at)
        enabled = try fields.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        created_at = try fields.decodeIfPresent(String.self, forKey: .created_at)
        updated_at = try fields.decodeIfPresent(String.self, forKey: .updated_at)
        last_activity_at = try fields.decodeIfPresent(String.self, forKey: .last_activity_at)
        message_count = try fields.decodeIfPresent(Int.self, forKey: .message_count)
        collaboration = try fields.decodeIfPresent(WireRules.self, forKey: .collaboration)
        historyHash = try fields.decodeIfPresent(Data.self, forKey: .historyHash)
    }
}

extension AgySession {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        pinned = try fields.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        normCwd = try fields.decodeIfPresent(String.self, forKey: .normCwd)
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
