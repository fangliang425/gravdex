// Gravdex — Unified Dual-Platform Quota Components & Refined Menu Bar Control Deck

import SwiftUI
import UserNotifications

// MARK: - Bespoke Brand Micro-Marks (Echoing GravdexLogoMark)

struct AgyBrandMark: View {
    var size: CGFloat = 18
    let palette: GravdexPalette

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(palette.accent.opacity(palette.isDark ? 0.16 : 0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                        .strokeBorder(palette.accent.opacity(palette.isDark ? 0.34 : 0.26), lineWidth: 0.9)
                )
            Canvas { ctx, sz in
                let w = sz.width, h = sz.height
                var apex = Path()
                apex.move(to: CGPoint(x: w * 0.27, y: h * 0.63))
                apex.addLine(to: CGPoint(x: w * 0.50, y: h * 0.31))
                apex.addLine(to: CGPoint(x: w * 0.73, y: h * 0.63))
                ctx.stroke(apex, with: .color(palette.accent),
                           style: StrokeStyle(lineWidth: max(1.4, w * 0.115), lineCap: .round, lineJoin: .round))
                let dotR = max(1.0, w * 0.068)
                ctx.fill(Path(ellipseIn: CGRect(x: w * 0.50 - dotR, y: h * 0.70 - dotR, width: dotR * 2, height: dotR * 2)),
                         with: .color(palette.cyan))
            }
        }
        .frame(width: size, height: size)
    }
}

struct CodexBrandMark: View {
    var size: CGFloat = 18
    let palette: GravdexPalette

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(palette.ok.opacity(palette.isDark ? 0.16 : 0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                        .strokeBorder(palette.ok.opacity(palette.isDark ? 0.34 : 0.26), lineWidth: 0.9)
                )
            Canvas { ctx, sz in
                let w = sz.width, h = sz.height
                let r = max(1.2, w * 0.095)
                let pts: [(CGFloat, CGFloat, Color)] = [
                    (0.50, 0.34, palette.ok),
                    (0.32, 0.65, palette.cyan),
                    (0.68, 0.65, palette.ok),
                ]
                var links = Path()
                links.move(to: CGPoint(x: w * 0.50, y: h * 0.34))
                links.addLine(to: CGPoint(x: w * 0.32, y: h * 0.65))
                links.move(to: CGPoint(x: w * 0.50, y: h * 0.34))
                links.addLine(to: CGPoint(x: w * 0.68, y: h * 0.65))
                ctx.stroke(links, with: .color(palette.ok.opacity(0.45)), lineWidth: max(0.9, w * 0.055))
                for (dx, dy, col) in pts {
                    ctx.fill(Path(ellipseIn: CGRect(x: w * dx - r, y: h * dy - r, width: r * 2, height: r * 2)), with: .color(col))
                }
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Shared Quota Presentation Helpers

enum QuotaPresentation {
    static func barColor(usedPercent: Int, base: Color, palette: GravdexPalette) -> Color {
        if usedPercent >= 90 { return palette.err }
        if usedPercent >= 70 { return palette.warn }
        return base
    }

    static func countdownLabel(resetsAt: Double?, remainingPercent: Int?, lang: AppLanguage, compact: Bool = false) -> String {
        if let r = resetsAt, r.isFinite, r > 86400 {
            return compact ? shortResetCountdown(r, lang: lang) : GravdexFmt.resetCountdown(r, lang: lang)
        }
        if let rem = remainingPercent, rem >= 100 {
            return GravdexL10n.text(compact ? "满额" : "满额未使用", compact ? "Full" : "Full · Unused", lang: lang)
        }
        return "—"
    }

    static func shortResetCountdown(_ resetsAt: Double, lang: AppLanguage) -> String {
        let target = resetsAt > 1e12 ? resetsAt / 1000.0 : resetsAt
        let diff = GravdexFmt.nonnegativeInt(target - Date().timeIntervalSince1970)
        if diff <= 0 { return GravdexL10n.text("即将重置", "Resetting", lang: lang) }
        if diff < 60 { return "<1m" }
        let d = diff / 86400
        let h = (diff % 86400) / 3600
        let m = (diff % 3600) / 60
        if d > 0 { return "\(d)d \(h)h" }
        if h > 0 { return "\(h)h \(m)m" }
        return "\(m)m"
    }

    static func latestSyncEpoch(codex: QuotaPayload?, agy: AgyQuotaPayload?) -> Double? {
        let vals = [codex?.fetched_at, agy?.fetched_at].compactMap { $0 }.filter { $0.isFinite && $0 > 0 }
        return vals.max()
    }

    static func autoSyncTooltip(lang: AppLanguage) -> String {
        GravdexL10n.text(
            "智能低耗自动同步：Codex 优先接收官方实时推送（活跃 90s / 后台 5m）；Antigravity 按活跃度与重置窗口按需同步（活跃 2–3m / 后台 15m，低电量模式暂停后台唤醒）。",
            "Smart low-overhead auto-sync: Codex receives live push updates (90s active / 5m idle); Antigravity refreshes on activity & reset boundaries (2–3m active / 15m idle, paused in background Low Power Mode).",
            lang: lang
        )
    }

    static func statusBarColumns(codex: QuotaPayload?, agy: AgyQuotaPayload?) -> [StatusBarQuotaColumn] {
        var cols: [StatusBarQuotaColumn] = []
        if let agy, agy.available, let primary = agy.primaryGroup {
            if let short = primary.shortBucket {
                cols.append(StatusBarQuotaColumn(
                    group: 0,
                    header: "AGY 5H",
                    remainingPercent: max(0, min(100, short.remaining_percent))
                ))
            }
            if let week = primary.weeklyBucket {
                cols.append(StatusBarQuotaColumn(
                    group: 0,
                    header: "AGY 7D",
                    remainingPercent: max(0, min(100, week.remaining_percent))
                ))
            }
            if cols.isEmpty, let first = primary.buckets.first {
                cols.append(StatusBarQuotaColumn(
                    group: 0,
                    header: "AGY",
                    remainingPercent: max(0, min(100, first.remaining_percent))
                ))
            }
        }
        if let codex, codex.available {
            let primaryRem = codex.primary.map { max(0, min(100, $0.remaining_percent)) }
            let secondaryRem = codex.secondary.map { max(0, min(100, $0.remaining_percent)) }
            if cols.isEmpty, let p = primaryRem, let s = secondaryRem {
                let pTag = (codex.primary?.window_minutes ?? 300) >= 1440 ? "CODEX 7D" : "CODEX 5H"
                let sTag = (codex.secondary?.window_minutes ?? 10080) >= 1440 ? "CODEX 7D" : "CODEX 5H"
                cols.append(StatusBarQuotaColumn(group: 1, header: pTag, remainingPercent: p))
                cols.append(StatusBarQuotaColumn(group: 1, header: sTag, remainingPercent: s))
            } else if let rem = primaryRem ?? secondaryRem {
                cols.append(StatusBarQuotaColumn(group: 1, header: "CODEX", remainingPercent: rem))
            }
        }
        return cols
    }

    static func statusBarSummary(codex: QuotaPayload?, agy: AgyQuotaPayload?, lang: AppLanguage) -> (columns: [StatusBarQuotaColumn], tooltip: String) {
        let columns = statusBarColumns(codex: codex, agy: agy)

        var lines: [String] = []
        if let agy, agy.available {
            if let primary = agy.primaryGroup {
                var parts: [String] = []
                if let s = primary.shortBucket { parts.append("5h \(s.remaining_percent)%") }
                if let w = primary.weeklyBucket { parts.append("7d \(w.remaining_percent)%") }
                if !parts.isEmpty {
                    lines.append("Antigravity (\(primary.shortTitle(lang: lang))): " + parts.joined(separator: " · "))
                }
            }
            for sec in agy.secondaryGroups {
                var parts: [String] = []
                if let s = sec.shortBucket { parts.append("5h \(s.remaining_percent)%") }
                if let w = sec.weeklyBucket { parts.append("7d \(w.remaining_percent)%") }
                if !parts.isEmpty {
                    lines.append("  \(sec.shortTitle(lang: lang)): " + parts.joined(separator: " · "))
                }
            }
        }
        if let codex, codex.available {
            var parts: [String] = []
            if let p = codex.primary { parts.append("5h \(p.remaining_percent)%") }
            if let s = codex.secondary { parts.append("7d \(s.remaining_percent)%") }
            else if codex.reset_credits_available > 0 {
                parts.append(GravdexL10n.text("重置券 \(codex.reset_credits_available)", "\(codex.reset_credits_available) reset credits", lang: lang))
            }
            if !parts.isEmpty {
                let plan = codex.plan_type.map { " (\($0.uppercased()))" } ?? ""
                lines.append("Codex\(plan): " + parts.joined(separator: " · "))
            }
        }
        let tip = lines.isEmpty
            ? GravdexL10n.text("Gravdex · 双引擎配额自动同步", "Gravdex · Dual-Engine Auto Quota Sync", lang: lang)
            : lines.joined(separator: "\n")
        return (columns, tip)
    }
}

// MARK: - Swiss-Style Dual-Row macOS Menu Bar Renderer

struct StatusBarQuotaColumn: Equatable {
    let group: Int // 0 = Antigravity, 1 = Codex
    let header: String
    let remainingPercent: Int

    var isCritical: Bool { remainingPercent <= 10 }
    var isWarning: Bool { remainingPercent > 10 && remainingPercent <= 30 }
}

enum StatusBarQuotaRenderer {
    static let barHeight: CGFloat = 22

    static func makeImage(columns: [StatusBarQuotaColumn]) -> NSImage? {
        guard !columns.isEmpty else { return nil }
        let hasAlertColor = columns.contains { $0.isWarning || $0.isCritical }

        let headerFont = NSFont.systemFont(ofSize: 6.8, weight: .semibold)
        let digitFont = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        let pctFont = NSFont.systemFont(ofSize: 7.8, weight: .medium)
        let headerKern: CGFloat = 0.45

        let outerPad: CGFloat = 3
        let intraGap: CGFloat = 10
        let dividerGap: CGFloat = 8
        let dividerWidth: CGFloat = 1

        struct LayoutSlot {
            let column: StatusBarQuotaColumn
            let x: CGFloat
            let width: CGFloat
            let dividerBeforeX: CGFloat?
        }

        func measureHeader(_ text: String) -> CGSize {
            let s = NSAttributedString(string: text, attributes: [.font: headerFont, .kern: headerKern])
            return s.size()
        }

        func measureValue(_ percent: Int) -> CGSize {
            let s = NSMutableAttributedString(string: "\(percent)", attributes: [.font: digitFont])
            s.append(NSAttributedString(string: "%", attributes: [.font: pctFont, .kern: 0.2]))
            return s.size()
        }

        var slots: [LayoutSlot] = []
        slots.reserveCapacity(columns.count)
        var cursor = outerPad
        var prevGroup: Int?
        for col in columns {
            var divX: CGFloat?
            if let prev = prevGroup {
                if prev != col.group {
                    cursor += dividerGap
                    divX = cursor
                    cursor += dividerWidth + dividerGap
                } else {
                    cursor += intraGap
                }
            }
            let hSize = measureHeader(col.header)
            let vSize = measureValue(col.remainingPercent)
            let w = ceil(max(hSize.width, vSize.width))
            slots.append(LayoutSlot(column: col, x: cursor, width: w, dividerBeforeX: divX))
            cursor += w
            prevGroup = col.group
        }
        let totalWidth = ceil(cursor + outerPad)
        let size = NSSize(width: totalWidth, height: barHeight)

        let image = NSImage(size: size, flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldSmoothFonts(true)

            let match = NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .vibrantDark, .aqua, .vibrantLight])
            let isDark = match == .darkAqua || match == .vibrantDark
            let primaryColor: NSColor = hasAlertColor
                ? (isDark ? NSColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 1.0)
                          : NSColor(srgbRed: 0.08, green: 0.10, blue: 0.14, alpha: 1.0))
                : NSColor.labelColor
            let headerColor = primaryColor.withAlphaComponent(isDark ? 0.62 : 0.56)
            let dividerColor = primaryColor.withAlphaComponent(isDark ? 0.26 : 0.22)
            let warnColor = isDark
                ? NSColor(srgbRed: 0.985, green: 0.745, blue: 0.140, alpha: 1.0)
                : NSColor(srgbRed: 0.706, green: 0.325, blue: 0.035, alpha: 1.0)
            let critColor = isDark
                ? NSColor(srgbRed: 1.000, green: 0.445, blue: 0.445, alpha: 1.0)
                : NSColor(srgbRed: 0.780, green: 0.133, blue: 0.133, alpha: 1.0)

            for slot in slots {
                if let divX = slot.dividerBeforeX {
                    ctx.setFillColor(dividerColor.cgColor)
                    let divRect = CGRect(x: divX, y: 4.5, width: dividerWidth, height: barHeight - 9.0)
                    ctx.addPath(CGPath(roundedRect: divRect, cornerWidth: 0.5, cornerHeight: 0.5, transform: nil))
                    ctx.fillPath()
                }

                let headerAttr = NSAttributedString(
                    string: slot.column.header,
                    attributes: [
                        .font: headerFont,
                        .foregroundColor: headerColor,
                        .kern: headerKern,
                    ]
                )
                let hSize = headerAttr.size()
                let hx = slot.x + (slot.width - hSize.width) * 0.5
                headerAttr.draw(at: NSPoint(x: hx, y: 1.5))

                let valColor: NSColor
                if slot.column.isCritical {
                    valColor = critColor
                } else if slot.column.isWarning {
                    valColor = warnColor
                } else {
                    valColor = primaryColor
                }
                let valAttr = NSMutableAttributedString(
                    string: "\(slot.column.remainingPercent)",
                    attributes: [.font: digitFont, .foregroundColor: valColor]
                )
                valAttr.append(NSAttributedString(
                    string: "%",
                    attributes: [
                        .font: pctFont,
                        .foregroundColor: valColor.withAlphaComponent(0.76),
                        .kern: 0.2,
                    ]
                ))
                let vSize = valAttr.size()
                let vx = slot.x + (slot.width - vSize.width) * 0.5
                valAttr.draw(at: NSPoint(x: vx, y: 8.8))
            }
            return true
        }
        // Use native macOS template vibrancy whenever all quotas are healthy; switch to adaptive semantic color only on warnings.
        image.isTemplate = !hasAlertColor
        return image
    }
}

// MARK: - Auto-Sync Live Pill (Zero Manual Button)

private struct AutoSyncIndicator: View {
    let syncing: Bool
    let fetchedAt: Double?
    let palette: GravdexPalette
    let language: AppLanguage
    var compact: Bool = false

    private func t(_ zh: String, _ en: String) -> String { GravdexL10n.text(zh, en, lang: language) }

    var body: some View {
        HStack(spacing: 5) {
            if syncing {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(compact ? 0.55 : 0.62)
                    .frame(width: compact ? 10 : 12, height: compact ? 10 : 12)
            } else {
                Circle()
                    .fill(fetchedAt != nil ? palette.ok : palette.subtle)
                    .frame(width: compact ? 5 : 5.5, height: compact ? 5 : 5.5)
            }
            Text(labelText)
                .font(.system(size: compact ? 10 : 11, weight: .medium))
                .monospacedDigit()
                .foregroundColor(palette.muted)
                .lineLimit(1)
        }
        .padding(.horizontal, compact ? 7 : 9)
        .padding(.vertical, compact ? 2.5 : 3.5)
        .background(Capsule().fill(palette.surfaceSoft))
        .overlay(Capsule().strokeBorder(palette.border, lineWidth: 1))
        .help(QuotaPresentation.autoSyncTooltip(lang: language))
    }

    private var labelText: String {
        if syncing {
            return t("自动同步中…", "Syncing…")
        }
        guard let fetchedAt else {
            return t("自动同步", "Auto-sync")
        }
        let rel = GravdexFmt.relativeTime(iso: nil, epoch: fetchedAt, lang: language)
        return compact ? rel : t("自动同步 · \(rel)", "Auto · \(rel)")
    }
}

// MARK: - Overview Tab: Unified Dual-Platform Quota Card

struct DualQuotaOverviewCard: View {
    let agyQuota: AgyQuotaPayload?
    let codexQuota: QuotaPayload?
    let codexLivePush: Bool
    let syncing: Bool
    let compact: Bool
    let palette: GravdexPalette
    let language: AppLanguage

    private func t(_ zh: String, _ en: String) -> String { GravdexL10n.text(zh, en, lang: language) }

    var body: some View {
        let latest = QuotaPresentation.latestSyncEpoch(codex: codexQuota, agy: agyQuota)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Label(t("双端官方额度", "Live Quotas"), systemImage: "gauge.with.dots.needle.67percent")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(palette.text)
                Spacer()
                AutoSyncIndicator(syncing: syncing, fetchedAt: latest, palette: palette, language: language)
            }

            let layout = compact
                ? AnyLayout(VStackLayout(spacing: 11))
                : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
            layout {
                antigravityColumn
                codexColumn
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.border, lineWidth: 1))
    }

    // MARK: Antigravity Overview Column

    private var antigravityColumn: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                AgyBrandMark(size: 20, palette: palette)
                Text("Antigravity")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(palette.text)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                if let primary = agyQuota?.primaryGroup, agyQuota?.available == true {
                    Text(primary.shortTitle(lang: language))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(palette.accent)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(palette.accent.opacity(palette.isDark ? 0.14 : 0.10)))
                        .help(primary.description ?? primary.name)
                }
                Spacer(minLength: 4)
                agyStatusBadge
            }

            if let agy = agyQuota, agy.available {
                if agy.mode == "summary_only", let summary = agy.summary {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .font(.system(size: 13))
                            .foregroundColor(palette.accent)
                            .padding(.top, 1)
                        Text(summary)
                            .font(.system(size: 12))
                            .foregroundColor(palette.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(palette.surface))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
                } else if let primary = agy.primaryGroup {
                    let shortWin = primary.shortBucket?.asQuotaWindow
                    let weekWin = primary.weeklyBucket?.asQuotaWindow
                    VStack(spacing: 8) {
                        overviewWindowRow(
                            title: GravdexFmt.quotaWindowTitle(shortWin, fallback: t("5 小时额度", "5-Hour Limit"), lang: language),
                            window: shortWin,
                            baseColor: palette.accent
                        )
                        overviewWindowRow(
                            title: GravdexFmt.quotaWindowTitle(weekWin, fallback: t("周额度 (7 天)", "Weekly Limit (7d)"), lang: language),
                            window: weekWin,
                            baseColor: palette.accent
                        )
                    }

                    Spacer(minLength: 0)
                    VStack(spacing: 8) {
                        Rectangle().fill(palette.border).frame(height: 1)
                        if !agy.secondaryGroups.isEmpty {
                            VStack(spacing: 6) {
                                ForEach(agy.secondaryGroups) { group in
                                    secondaryPoolStrip(group)
                                }
                            }
                        } else {
                            providerFooter(
                                dot: palette.accent,
                                left: t("官方 CLI 同步 · 0 Token 消耗", "Official CLI · Zero token cost"),
                                fetchedAt: agy.fetched_at
                            )
                        }
                    }
                }
            } else {
                unavailablePlaceholder(
                    icon: "terminal",
                    color: palette.accent,
                    title: agyQuota == nil ? t("正在获取 Antigravity 额度…", "Fetching Antigravity quota…") : t("暂未获取到 Antigravity 额度", "Antigravity quota unavailable"),
                    detail: agyQuota?.reason ?? t("安装并登录 agy CLI 后自动显示", "Shown automatically once agy CLI is signed in")
                )
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [palette.accent.opacity(palette.isDark ? 0.06 : 0.045), palette.surfaceSoft],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.border, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var agyStatusBadge: some View {
        if let agy = agyQuota {
            if agy.available {
                StatusPill(text: t("官方 CLI", "Official CLI"), color: palette.accent)
            } else {
                let reason = agy.reason?.nonempty ?? t("不可用", "Unavailable")
                StatusPill(text: t("未连接", "Offline"), color: palette.warn).help(reason)
            }
        } else {
            StatusPill(text: t("同步中", "Syncing"), color: palette.muted)
        }
    }

    private func secondaryPoolStrip(_ group: AgyQuotaGroup) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Circle().fill(palette.purple).frame(width: 5.5, height: 5.5)
                Text(group.shortTitle(lang: language))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(palette.muted)
                    .lineLimit(1)
            }
            .help(group.description ?? group.name)
            Spacer(minLength: 4)
            HStack(spacing: 10) {
                if let short = group.shortBucket {
                    inlineMicroMeter(label: "5h", bucket: short, baseColor: palette.purple)
                }
                if let week = group.weeklyBucket {
                    inlineMicroMeter(label: "7d", bucket: week, baseColor: palette.purple)
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(palette.surface.opacity(palette.isDark ? 0.72 : 0.9)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
    }

    private func inlineMicroMeter(label: String, bucket: AgyQuotaBucket, baseColor: Color) -> some View {
        let fill = QuotaPresentation.barColor(usedPercent: bucket.used_percent, base: baseColor, palette: palette)
        let tip = "\(label) · \(bucket.remaining_percent)% · " +
            QuotaPresentation.countdownLabel(resetsAt: bucket.resets_at, remainingPercent: bucket.remaining_percent, lang: language)
        return HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundColor(palette.subtle)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            ZStack(alignment: .leading) {
                Capsule().fill(palette.surfaceElevated)
                Capsule().fill(fill)
                    .frame(width: max(3, 30 * CGFloat(max(0, min(100, bucket.remaining_percent))) / 100.0))
            }
            .frame(width: 30, height: 4.5)
            Text("\(bucket.remaining_percent)%")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundColor(palette.text)
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .help(tip)
    }

    // MARK: Codex Overview Column

    private var codexColumn: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                CodexBrandMark(size: 20, palette: palette)
                Text("Codex")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(palette.text)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                if let plan = codexQuota?.plan_type?.nonempty {
                    Text(plan.uppercased())
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(palette.ok)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(palette.ok.opacity(palette.isDark ? 0.14 : 0.10)))
                }
                Spacer(minLength: 4)
                codexStatusBadge
            }

            if let quota = codexQuota, quota.available {
                VStack(spacing: 8) {
                    let primary = quota.primary
                    overviewWindowRow(
                        title: GravdexFmt.quotaWindowTitle(primary, fallback: t("5 小时额度", "5-Hour Limit"), lang: language),
                        window: primary,
                        baseColor: palette.ok
                    )
                    switch SecondaryQuotaCard(quota: quota, lang: language) {
                    case let .window(title, window):
                        overviewWindowRow(title: title, window: window, baseColor: palette.ok)
                    case let .resetCredits(credits):
                        resetCreditsRow(credits: credits)
                    }
                }
                Spacer(minLength: 0)
                VStack(spacing: 8) {
                    Rectangle().fill(palette.border).frame(height: 1)
                    providerFooter(
                        dot: palette.ok,
                        left: quota.reset_credits_available > 0
                            ? t("可用重置券 \(quota.reset_credits_available) 次", "\(quota.reset_credits_available) reset credits available")
                            : (codexLivePush
                               ? t("官方实时推送已接入", "Live push updates active")
                               : t("官方 RPC · 5h / 7d 滑动窗口", "Official RPC · Rolling windows")),
                        fetchedAt: quota.fetched_at
                    )
                }
            } else {
                unavailablePlaceholder(
                    icon: "bolt.shield",
                    color: palette.ok,
                    title: codexQuota == nil ? t("正在获取 Codex 额度…", "Fetching Codex quota…") : t("暂未获取到 Codex 额度", "Codex quota unavailable"),
                    detail: codexQuota?.reason ?? t("登录官方 ChatGPT / Codex CLI 后自动同步", "Synced automatically via official Codex CLI")
                )
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [palette.ok.opacity(palette.isDark ? 0.06 : 0.045), palette.surfaceSoft],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.border, lineWidth: 1)
        )
    }

    @ViewBuilder
    private var codexStatusBadge: some View {
        if let quota = codexQuota {
            if quota.available {
                StatusPill(
                    text: codexLivePush ? t("实时推送", "Live Push") : t("官方 RPC", "Official RPC"),
                    color: palette.ok,
                    dot: codexLivePush
                )
            } else {
                let reason = quota.reason?.nonempty ?? t("暂无数据", "Unavailable")
                StatusPill(text: t("同步异常", "Sync Issue"), color: palette.warn).help(reason)
            }
        } else {
            StatusPill(text: t("同步中", "Syncing"), color: palette.muted)
        }
    }

    private func overviewWindowRow(title: String, window: QuotaWindow?, baseColor: Color) -> some View {
        let rem = window?.remaining_percent ?? 0
        let used = window?.used_percent ?? 0
        let fill = QuotaPresentation.barColor(usedPercent: used, base: baseColor, palette: palette)
        return HStack(spacing: 11) {
            QuotaRingGauge(remainingPercent: window != nil ? rem : 0, size: 30, palette: palette, baseColor: baseColor, lineWidth: 2.8)
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(palette.muted)
                        .lineLimit(1)
                    Spacer()
                    Text(window != nil ? "\(rem)%" : "—")
                        .font(.system(size: 15, weight: .bold, design: .monospaced))
                        .foregroundColor(palette.text)
                        .monospacedDigit()
                }
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(palette.surfaceElevated)
                        if window != nil {
                            let clamped = max(0, min(100, rem))
                            if clamped > 0 {
                                Capsule().fill(fill)
                                    .frame(width: min(g.size.width, max(CGFloat(4), g.size.width * CGFloat(clamped) / 100.0)))
                            }
                        }
                    }
                }
                .frame(height: 5)
                HStack {
                    Text(window != nil ? t("已用 \(used)%", "\(used)% used") : t("暂无数据", "No data"))
                    Spacer()
                    Text(QuotaPresentation.countdownLabel(resetsAt: window?.resets_at, remainingPercent: window?.remaining_percent, lang: language))
                        .lineLimit(1)
                }
                .font(.system(size: 10.5))
                .foregroundColor(palette.subtle)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
    }

    private func resetCreditsRow(credits: Int) -> some View {
        HStack(spacing: 11) {
            ZStack {
                Circle().fill(palette.ok.opacity(0.14)).frame(width: 30, height: 30)
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(palette.ok)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(t("额外重置额度", "Reset Credits"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(palette.muted)
                    Spacer()
                    Text(t("\(credits) 次", "\(credits)"))
                        .font(.system(size: 15, weight: .bold, design: .monospaced))
                        .foregroundColor(palette.text)
                }
                Text(t("官方可用重置次数", "Official reset passes available"))
                    .font(.system(size: 10.5))
                    .foregroundColor(palette.subtle)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
    }

    private func providerFooter(dot: Color, left: String, fetchedAt: Double?) -> some View {
        HStack(spacing: 6) {
            Circle().fill(dot.opacity(0.85)).frame(width: 5.5, height: 5.5)
            Text(left)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(palette.muted)
                .lineLimit(1)
            Spacer(minLength: 4)
            if let fetchedAt {
                Text(GravdexFmt.relativeTime(iso: nil, epoch: fetchedAt, lang: language))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(palette.subtle)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(palette.surface.opacity(palette.isDark ? 0.72 : 0.9)))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
    }

    private func unavailablePlaceholder(icon: String, color: Color, title: String, detail: String) -> some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(color.opacity(0.12))
                    .frame(width: 32, height: 32)
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(color)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(palette.text)
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundColor(palette.muted)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 86, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
    }
}

// MARK: - Menu Bar Popover: Unified Dual-Platform Quota Panel

struct PopoverQuotaPanel: View {
    let agyQuota: AgyQuotaPayload?
    let codexQuota: QuotaPayload?
    let codexLivePush: Bool
    let syncing: Bool
    let palette: GravdexPalette
    let language: AppLanguage

    private func t(_ zh: String, _ en: String) -> String { GravdexL10n.text(zh, en, lang: language) }

    var body: some View {
        let latest = QuotaPresentation.latestSyncEpoch(codex: codexQuota, agy: agyQuota)
        VStack(alignment: .leading, spacing: 9) {
            // Subtle header bar with live auto-sync indicator (no manual button)
            HStack(spacing: 6) {
                Text(t("双端实时额度", "Live Quotas"))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(palette.muted)
                Spacer()
                AutoSyncIndicator(syncing: syncing, fetchedAt: latest, palette: palette, language: language, compact: true)
            }

            // Section 1: Antigravity
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    AgyBrandMark(size: 15, palette: palette)
                    Text("Antigravity")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundColor(palette.text)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    if let primary = agyQuota?.primaryGroup, agyQuota?.available == true {
                        Text(primary.shortTitle(lang: language))
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundColor(palette.accent)
                            .lineLimit(1)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(palette.accent.opacity(palette.isDark ? 0.14 : 0.10)))
                    }
                    Spacer()
                    if let agy = agyQuota, !agy.available {
                        Text(t("未连接", "Offline"))
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(palette.warn)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .help(agy.reason ?? "")
                    }
                }

                if let agy = agyQuota, agy.available {
                    if agy.mode == "summary_only", let summary = agy.summary {
                        Text(summary)
                            .font(.system(size: 10.5))
                            .foregroundColor(palette.muted)
                            .lineLimit(2)
                    } else if let primary = agy.primaryGroup {
                        let shortWin = primary.shortBucket?.asQuotaWindow
                        let weekWin = primary.weeklyBucket?.asQuotaWindow
                        HStack(spacing: 7) {
                            compactMetricTile(
                                title: t("5 小时", "5-Hour"),
                                window: shortWin,
                                baseColor: palette.accent
                            )
                            compactMetricTile(
                                title: t("周额度", "Weekly"),
                                window: weekWin,
                                baseColor: palette.accent
                            )
                        }
                        ForEach(agy.secondaryGroups.prefix(2)) { secondary in
                            compactSecondaryRow(secondary)
                        }
                    }
                } else {
                    Text(agyQuota == nil ? t("正在自动同步…", "Syncing automatically…") : (agyQuota?.reason ?? t("未检测到 agy CLI", "agy CLI unavailable")))
                        .font(.system(size: 10.5))
                        .foregroundColor(palette.subtle)
                        .lineLimit(1)
                        .padding(.vertical, 2)
                }
            }

            Rectangle().fill(palette.border).frame(height: 1)

            // Section 2: Codex
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    CodexBrandMark(size: 15, palette: palette)
                    Text("Codex")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundColor(palette.text)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    if let plan = codexQuota?.plan_type?.nonempty {
                        Text(plan.uppercased())
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundColor(palette.ok)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(palette.ok.opacity(palette.isDark ? 0.14 : 0.10)))
                    }
                    Spacer()
                    if codexLivePush && codexQuota?.available == true {
                        HStack(spacing: 3) {
                            Circle().fill(palette.ok).frame(width: 4.5, height: 4.5)
                            Text(t("实时", "Live"))
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundColor(palette.ok)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    } else if let q = codexQuota, !q.available {
                        Text(t("异常", "Issue"))
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(palette.warn)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .help(q.reason ?? "")
                    }
                }

                if let quota = codexQuota, quota.available {
                    HStack(spacing: 7) {
                        let primary = quota.primary
                        compactMetricTile(
                            title: compactWindowTitle(primary, fallback: t("5 小时", "5-Hour")),
                            window: primary,
                            baseColor: palette.ok
                        )
                        switch SecondaryQuotaCard(quota: quota, lang: language) {
                        case let .window(_, window):
                            compactMetricTile(
                                title: compactWindowTitle(window, fallback: t("周额度", "Weekly")),
                                window: window,
                                baseColor: palette.ok
                            )
                        case let .resetCredits(credits):
                            compactResetCreditsTile(credits: credits)
                        }
                    }
                } else {
                    Text(codexQuota == nil ? t("正在自动同步…", "Syncing automatically…") : (codexQuota?.reason ?? t("暂无数据", "Unavailable")))
                        .font(.system(size: 10.5))
                        .foregroundColor(palette.subtle)
                        .lineLimit(1)
                        .padding(.vertical, 2)
                }
            }
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
    }

    private func compactWindowTitle(_ win: QuotaWindow?, fallback: String) -> String {
        guard let mins = win?.window_minutes, mins > 0 else { return fallback }
        if mins == 300 { return t("5 小时", "5-Hour") }
        if mins == 10080 { return t("周额度", "Weekly") }
        if mins.isMultiple(of: 1440) { return language == .en ? "\(mins / 1440)d" : "\(mins / 1440) 天" }
        if mins.isMultiple(of: 60) { return language == .en ? "\(mins / 60)h" : "\(mins / 60) 小时" }
        return "\(mins)m"
    }

    private func compactMetricTile(title: String, window: QuotaWindow?, baseColor: Color) -> some View {
        let rem = window?.remaining_percent ?? 0
        return HStack(spacing: 8) {
            QuotaRingGauge(remainingPercent: window != nil ? rem : 0, size: 24, palette: palette, baseColor: baseColor, lineWidth: 2.4)
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(title)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundColor(palette.muted)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    Text(window != nil ? "\(rem)%" : "—")
                        .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                        .foregroundColor(palette.text)
                        .monospacedDigit()
                }
                Text(QuotaPresentation.countdownLabel(
                    resetsAt: window?.resets_at,
                    remainingPercent: window?.remaining_percent,
                    lang: language,
                    compact: true
                ))
                .font(.system(size: 9.5))
                .foregroundColor(palette.subtle)
                .lineLimit(1)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(palette.surfaceSoft))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
    }

    private func compactResetCreditsTile(credits: Int) -> some View {
        HStack(spacing: 8) {
            ZStack {
                Circle().fill(palette.ok.opacity(0.14)).frame(width: 24, height: 24)
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundColor(palette.ok)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(t("重置券", "Credits"))
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundColor(palette.muted)
                Text(t("\(credits) 次可用", "\(credits) left"))
                    .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                    .foregroundColor(palette.text)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(palette.surfaceSoft))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
    }

    private func compactSecondaryRow(_ group: AgyQuotaGroup) -> some View {
        HStack(spacing: 6) {
            Circle().fill(palette.purple).frame(width: 4.5, height: 4.5)
            Text(group.shortTitle(lang: language))
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(palette.muted)
                .lineLimit(1)
            Spacer(minLength: 4)
            if let short = group.shortBucket {
                popoverMiniPill("5h", bucket: short)
            }
            if let week = group.weeklyBucket {
                popoverMiniPill("7d", bucket: week)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4.5)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(palette.surfaceSoft))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
        .help(group.description ?? group.name)
    }

    private func popoverMiniPill(_ label: String, bucket: AgyQuotaBucket) -> some View {
        let fill = QuotaPresentation.barColor(usedPercent: bucket.used_percent, base: palette.purple, palette: palette)
        return HStack(spacing: 3.5) {
            Text(label)
                .font(.system(size: 9, weight: .medium, design: .monospaced))
                .foregroundColor(palette.subtle)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            ZStack(alignment: .leading) {
                Capsule().fill(palette.surfaceElevated)
                Capsule().fill(fill)
                    .frame(width: max(2.5, 18 * CGFloat(max(0, min(100, bucket.remaining_percent))) / 100.0))
            }
            .frame(width: 18, height: 3.5)
            Text("\(bucket.remaining_percent)%")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundColor(palette.text)
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .help("\(label) · \(bucket.remaining_percent)% · " +
              QuotaPresentation.countdownLabel(resetsAt: bucket.resets_at, remainingPercent: bucket.remaining_percent, lang: language))
    }
}

// MARK: - Menu Bar Popover: Refined Control Deck (Sculpted CTA + Native Switch Card + Utility Dock)

struct PopoverControlDeck: View {
    @ObservedObject var vm: GravdexViewModel
    let isDark: Bool
    let palette: GravdexPalette

    @ViewState private var hoverPrimary = false
    @ViewState private var hoverLang = false
    @ViewState private var hoverTheme = false
    @ViewState private var hoverReload = false
    @ViewState private var hoverQuit = false

    private func t(_ zh: String, _ en: String) -> String { vm.t(zh, en) }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let error = vm.serverBindError {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(palette.warn)
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundColor(palette.text)
                        .lineLimit(2)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(palette.warn.opacity(0.13)))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(palette.warn.opacity(0.32), lineWidth: 1))
            }

            // 1. Sculpted Primary Console CTA (WCAG AA >= 4.5:1 white text contrast in both Dark & Light)
            let ctaTop = palette.isDark
                ? Color(.sRGB, red: hoverPrimary ? 0.165 : 0.145, green: hoverPrimary ? 0.420 : 0.388, blue: hoverPrimary ? 0.945 : 0.922)
                : Color(.sRGB, red: hoverPrimary ? 0.125 : 0.114, green: hoverPrimary ? 0.335 : 0.306, blue: hoverPrimary ? 0.875 : 0.847)
            let ctaBottom = palette.isDark
                ? Color(.sRGB, red: hoverPrimary ? 0.125 : 0.114, green: hoverPrimary ? 0.335 : 0.306, blue: hoverPrimary ? 0.875 : 0.847)
                : Color(.sRGB, red: hoverPrimary ? 0.105 : 0.094, green: hoverPrimary ? 0.275 : 0.247, blue: hoverPrimary ? 0.745 : 0.710)
            Button {
                vm.onOpenMainWindow?(.overview)
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "macwindow")
                        .font(.system(size: 12.5, weight: .semibold))
                    Text(t("打开 Gravdex 主控制台", "Open Gravdex Console"))
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10.5, weight: .bold))
                        .opacity(0.86)
                }
                .foregroundColor(.white)
                .padding(.horizontal, 13)
                .frame(maxWidth: .infinity)
                .frame(height: 35)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(LinearGradient(colors: [ctaTop, ctaBottom], startPoint: .top, endPoint: .bottom))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.white.opacity(hoverPrimary ? 0.28 : 0.16), lineWidth: 1)
                )
                .shadow(color: ctaTop.opacity(palette.isDark ? 0.28 : 0.20), radius: hoverPrimary ? 8 : 4, y: 2)
            }
            .buttonStyle(.plain)
            .onHover { hoverPrimary = $0 }

            // 2. Frosted Native-Switch Preferences Card
            VStack(spacing: 0) {
                preferenceRow(
                    icon: "bell.badge.fill",
                    iconColor: palette.accent,
                    title: t("完成通知", "Completion Alerts"),
                    isOn: Binding(
                        get: { vm.notifyEnabled },
                        set: { on in
                            if on {
                                guard GravdexMeta.supportsUserNotifications else {
                                    vm.notifyEnabled = false
                                    UserDefaults.standard.set(false, forKey: GravdexMeta.notifyPrefKey)
                                    vm.showToast(t("请从 App 打开以启用通知", "Open Gravdex.app to enable notifications"))
                                    return
                                }
                                vm.notifyEnabled = true
                                UserDefaults.standard.set(true, forKey: GravdexMeta.notifyPrefKey)
                                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
                                    if !granted {
                                        DispatchQueue.main.async {
                                            guard vm.notifyEnabled else { return }
                                            UserDefaults.standard.set(false, forKey: GravdexMeta.notifyPrefKey)
                                            vm.notifyEnabled = false
                                            vm.showToast(t("通知权限未开启", "Notification permission denied"))
                                        }
                                    }
                                }
                            } else {
                                vm.notifyEnabled = false
                                UserDefaults.standard.set(false, forKey: GravdexMeta.notifyPrefKey)
                            }
                        }
                    ),
                    disabled: false
                )

                Rectangle()
                    .fill(palette.border)
                    .frame(height: 1)
                    .padding(.leading, 38)

                preferenceRow(
                    icon: "arrow.up.forward.app.fill",
                    iconColor: palette.ok,
                    title: t("开机自启", "Launch at Login"),
                    isOn: Binding(get: { vm.launchAtLogin }, set: vm.setLaunchAtLogin),
                    disabled: vm.updatingLogin
                )
            }
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.border, lineWidth: 1))

            if let toast = vm.toastMessage {
                HStack(spacing: 6) {
                    Circle().fill(palette.accent).frame(width: 5, height: 5)
                    Text(toast)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(palette.text)
                        .lineLimit(2)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(palette.surfaceElevated))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(palette.borderStrong, lineWidth: 1))
                .allowsHitTesting(false)
            }

            // 3. Refined Bottom Utility Dock (Locale + Theme | Reload Codex | Quiet Quit)
            HStack(spacing: 5) {
                Button {
                    vm.toggleLanguage()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "globe")
                            .font(.system(size: 10.5, weight: .medium))
                        Text(vm.language.toggleLabel)
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundColor(hoverLang ? palette.text : palette.muted)
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(hoverLang ? palette.surfaceElevated : palette.surface.opacity(0.7))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(hoverLang ? palette.borderStrong : palette.border, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .onHover { hoverLang = $0 }
                .help(t("切换为 English", "Switch to 简体中文"))

                Button {
                    vm.toggleAppearance(currentlyDark: isDark)
                } label: {
                    Image(systemName: isDark ? "sun.max.fill" : "moon.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(hoverTheme ? palette.text : palette.muted)
                        .frame(width: 28, height: 26)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(hoverTheme ? palette.surfaceElevated : palette.surface.opacity(0.7))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(hoverTheme ? palette.borderStrong : palette.border, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .onHover { hoverTheme = $0 }
                .help(t("切换深浅主题", "Toggle dark/light theme"))
                .accessibilityLabel(t("切换深浅主题", "Toggle theme"))

                Spacer(minLength: 4)

                Button {
                    vm.resetCodexEngine()
                } label: {
                    HStack(spacing: 4.5) {
                        if vm.resetting {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.55)
                                .frame(width: 11, height: 11)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        Text(t("重载 Codex", "Reload"))
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundColor(hoverReload ? palette.text : palette.muted)
                    .padding(.horizontal, 9)
                    .frame(height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(hoverReload ? palette.surfaceElevated : Color.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(hoverReload ? palette.borderStrong : Color.clear, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .disabled(vm.resetting)
                .opacity(vm.resetting ? 0.55 : 1)
                .onHover { hoverReload = $0 }
                .help(t("重启内置 codex app-server 进程", "Restart built-in codex app-server"))

                Rectangle()
                    .fill(palette.borderStrong.opacity(0.75))
                    .frame(width: 1, height: 13)
                    .padding(.horizontal, 1)

                Button {
                    vm.onQuitRequested?()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "power")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(t("退出", "Quit"))
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundColor(hoverQuit ? palette.err : palette.muted)
                    .padding(.horizontal, 9)
                    .frame(height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(hoverQuit ? palette.err.opacity(palette.isDark ? 0.14 : 0.10) : Color.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(hoverQuit ? palette.err.opacity(0.32) : Color.clear, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .onHover { hoverQuit = $0 }
                .help(t("退出 Gravdex 并停止内置 MCP 服务", "Quit Gravdex and stop built-in MCP server"))
            }
            .padding(.top, 1)
        }
    }

    private func preferenceRow(icon: String, iconColor: Color, title: String, isOn: Binding<Bool>, disabled: Bool) -> some View {
        PreferenceSwitchRow(
            icon: icon,
            iconColor: iconColor,
            title: title,
            isOn: isOn,
            disabled: disabled,
            palette: palette,
            language: vm.language
        )
    }
}

private struct PreferenceSwitchRow: View {
    let icon: String
    let iconColor: Color
    let title: String
    @Binding var isOn: Bool
    let disabled: Bool
    let palette: GravdexPalette
    let language: AppLanguage
    @ViewState private var hovered = false

    var body: some View {
        Button {
            guard !disabled else { return }
            withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                isOn.toggle()
            }
        } label: {
            HStack(spacing: 9) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(iconColor.opacity(palette.isDark ? 0.16 : 0.12))
                        .frame(width: 22, height: 22)
                    Image(systemName: icon)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(iconColor)
                }
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundColor(palette.text)
                    .lineLimit(1)
                Spacer()
                FrostedSwitch(isOn: isOn, tint: iconColor, palette: palette)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6.5)
            .background(hovered && !disabled ? palette.surfaceElevated.opacity(0.65) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.55 : 1)
        .onHover { hovered = $0 }
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(GravdexL10n.text(isOn ? "已开启" : "已关闭", isOn ? "On" : "Off", lang: language))
    }
}

private struct FrostedSwitch: View {
    let isOn: Bool
    let tint: Color
    let palette: GravdexPalette

    private var offTrack: Color {
        palette.isDark
            ? Color.white.opacity(0.14)
            : Color(.sRGB, red: 0.76, green: 0.80, blue: 0.87)
    }

    private var offBorder: Color {
        palette.isDark
            ? palette.borderStrong
            : Color(.sRGB, red: 0.64, green: 0.70, blue: 0.78)
    }

    var body: some View {
        ZStack(alignment: isOn ? .trailing : .leading) {
            Capsule(style: .continuous)
                .fill(isOn ? tint : offTrack)
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(isOn ? tint.opacity(0.65) : offBorder, lineWidth: 0.9)
                )
            Circle()
                .fill(Color.white)
                .shadow(color: Color.black.opacity(palette.isDark ? 0.35 : 0.24), radius: 1.8, y: 0.8)
                .frame(width: 12, height: 12)
                .padding(2)
        }
        .frame(width: 28, height: 16)
        .animation(.spring(response: 0.24, dampingFraction: 0.82), value: isOn)
    }
}
