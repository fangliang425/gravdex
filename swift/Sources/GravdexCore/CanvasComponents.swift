// Gravdex — Pure SwiftUI + Metal Canvas Components (Frosted Graphite Design System)

import SwiftUI

// Select the SwiftUI.State property wrapper on SDKs that also publish a State macro.
typealias ViewState<Value> = SwiftUI.State<Value>

// MARK: - Frosted Graphite Color Tokens (Aligned with Codex Monitor Dark & Light)

struct GravdexPalette: Equatable {
    let isDark: Bool

    let bg: Color
    let surface: Color
    let surfaceSoft: Color
    let surfaceElevated: Color
    let border: Color
    let borderStrong: Color
    let text: Color
    let muted: Color
    let subtle: Color
    let accent: Color
    let cyan: Color
    let ok: Color
    let warn: Color
    let err: Color
    let purple: Color
    let primaryButton: Color

    static let dark = GravdexPalette(buildDark: true)
    static let light = GravdexPalette(buildDark: false)

    init(isDark: Bool) {
        self = isDark ? .dark : .light
    }

    private static func tone(_ isDark: Bool, _ dark: Int, _ light: Int) -> Color {
        let rgb = isDark ? dark : light
        return Color(.sRGB, red: Double(rgb >> 16) / 255.0, green: Double((rgb >> 8) & 255) / 255.0, blue: Double(rgb & 255) / 255.0)
    }

    private init(buildDark isDark: Bool) {
        self.isDark = isDark
        bg = isDark ? Color(red: 0.043, green: 0.055, blue: 0.082) : Color(red: 0.957, green: 0.965, blue: 0.980)
        surface = isDark ? Color(red: 0.071, green: 0.090, blue: 0.129) : Color.white
        surfaceSoft = isDark ? Color(red: 0.055, green: 0.071, blue: 0.106) : Color(red: 0.969, green: 0.976, blue: 0.988)
        surfaceElevated = isDark ? Color(red: 0.094, green: 0.118, blue: 0.169) : Color(red: 0.945, green: 0.957, blue: 0.976)
        border = isDark ? Color.white.opacity(0.085) : Color.black.opacity(0.085)
        borderStrong = isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.16)
        text = isDark ? Color(red: 0.92, green: 0.95, blue: 0.98) : Color(red: 0.07, green: 0.10, blue: 0.16)
        muted = isDark ? Color(red: 0.58, green: 0.65, blue: 0.74) : Color(red: 0.36, green: 0.42, blue: 0.51)
        subtle = Self.tone(isDark, 0x8c9aae, 0x475569)
        accent = Self.tone(isDark, 0x599cff, 0x1d4ed8)
        cyan = Self.tone(isDark, 0x38bdf8, 0x03699e)
        ok = Self.tone(isDark, 0x10b981, 0x04734f)
        warn = Self.tone(isDark, 0xf59e0b, 0xa74d08)
        err = Self.tone(isDark, 0xff7171, 0xc62222)
        purple = Self.tone(isDark, 0x999ffa, 0x6d28d9)
        primaryButton = isDark
            ? Color(.sRGB, red: 0.145, green: 0.388, blue: 0.922)
            : Color(.sRGB, red: 0.114, green: 0.306, blue: 0.847)
    }

    static func == (lhs: GravdexPalette, rhs: GravdexPalette) -> Bool {
        lhs.isDark == rhs.isDark
    }
}

// MARK: - Brand Logo Mark (Antigravity Master Apex -> Codex Hex Dot Matrix)

struct GravdexLogoMark: View {
    var size: CGFloat = 24

    var body: some View {
        Canvas { ctx, sz in
            let w = sz.width, h = sz.height
            let rect = CGRect(x: 0, y: 0, width: w, height: h)
            let bgPath = Path(roundedRect: rect, cornerRadius: w * 0.26)
            ctx.fill(bgPath, with: .linearGradient(
                Gradient(colors: [Color(red: 0.114, green: 0.141, blue: 0.196), Color(red: 0.043, green: 0.055, blue: 0.082)]),
                startPoint: CGPoint(x: w * 0.5, y: 0),
                endPoint: CGPoint(x: w * 0.5, y: h)
            ))
            ctx.stroke(bgPath, with: .color(Color.white.opacity(0.18)), lineWidth: 0.9)

            // Antigravity levitating apex
            var apex = Path()
            apex.move(to: CGPoint(x: w * 0.32, y: h * 0.42))
            apex.addLine(to: CGPoint(x: w * 0.50, y: h * 0.23))
            apex.addLine(to: CGPoint(x: w * 0.68, y: h * 0.42))
            ctx.stroke(apex, with: .linearGradient(
                Gradient(colors: [Color(red: 0.95, green: 0.98, blue: 1.0), Color(red: 0.23, green: 0.51, blue: 0.97)]),
                startPoint: CGPoint(x: w * 0.5, y: h * 0.22),
                endPoint: CGPoint(x: w * 0.5, y: h * 0.44)
            ), style: StrokeStyle(lineWidth: w * 0.085, lineCap: .round, lineJoin: .round))

            // Downward conduit stem
            var stem = Path()
            stem.move(to: CGPoint(x: w * 0.50, y: h * 0.43))
            stem.addLine(to: CGPoint(x: w * 0.50, y: h * 0.58))
            ctx.stroke(stem, with: .color(Color(red: 0.38, green: 0.65, blue: 0.98).opacity(0.85)),
                       style: StrokeStyle(lineWidth: max(1.1, w * 0.048), lineCap: .round))

            // Subordinate Codex dot-matrix cluster
            let dots: [(CGFloat, CGFloat, CGFloat, Color)] = [
                (0.50, 0.67, 0.064, Color(red: 0.23, green: 0.51, blue: 0.97)),
                (0.36, 0.61, 0.048, Color(red: 0.45, green: 0.52, blue: 0.63)),
                (0.36, 0.74, 0.048, Color(red: 0.45, green: 0.52, blue: 0.63)),
                (0.64, 0.61, 0.054, Color(red: 0.22, green: 0.74, blue: 0.97)),
                (0.64, 0.74, 0.058, Color(red: 0.063, green: 0.725, blue: 0.506)),
                (0.50, 0.80, 0.050, Color(red: 0.22, green: 0.74, blue: 0.97)),
            ]
            for (dx, dy, dr, col) in dots {
                let r = w * dr
                ctx.fill(Path(ellipseIn: CGRect(x: w * dx - r, y: h * dy - r, width: r * 2, height: r * 2)), with: .color(col))
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Adaptive Metal 3D Fibonacci Particle Orb (7-State Phase-Aware)

struct ParticleOrbView: View {
    let phase: OrbPhase
    var size: CGFloat = 42
    let palette: GravdexPalette

    var isVisible = true
    @Environment(\.isActiveGravdexPage) private var activePage
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    private static let points: [(x: Double, y: Double, z: Double, r: Double)] = {
        let count = 26
        let golden = Double.pi * (3.0 - sqrt(5.0))
        return (0..<count).map { i in
            let y = 1.0 - (Double(i) / Double(count - 1)) * 2.0
            let rr = sqrt(max(0.0, 1.0 - y * y))
            let theta = golden * Double(i)
            let r = (i % 5 == 0) ? 1.65 : ((i % 3 == 0) ? 1.25 : 0.92)
            return (cos(theta) * rr, y, sin(theta) * rr, r)
        }
    }()

    private var shouldAnimate: Bool {
        Self.animates(phase, visible: isVisible && activePage, reduced: reduceMotion, lowPower: lowPower)
    }

    static func animates(_ phase: OrbPhase, visible: Bool, reduced: Bool, lowPower: Bool) -> Bool {
        visible && !reduced && !lowPower && [.connecting, .thinking, .coding, .executing, .waiting].contains(phase)
    }

    struct ProjectedPoint {
        let x: Double
        let y: Double
        let z: Double
        let r: CGFloat
        let isSecondary: Bool
    }

    static func projectPoints(t: Double, center: CGPoint, radius: Double, speed: Double, isIdle: Bool) -> [ProjectedPoint] {
        let rotY = t * speed
        let rotX = 0.32 + sin(t * 0.6) * 0.16
        let cosY = cos(rotY), sinY = sin(rotY)
        let cosX = cos(rotX), sinX = sin(rotX)
        let cx = Double(center.x)
        let cy = Double(center.y)
        let scaleFactor: Double = isIdle ? 0.82 : 1.0
        var proj: [ProjectedPoint] = []
        proj.reserveCapacity(points.count)
        for (idx, pt) in points.enumerated() {
            let x1 = pt.x * cosY - pt.z * sinY
            let z1 = pt.x * sinY + pt.z * cosY
            let y2 = pt.y * cosX - z1 * sinX
            let z2 = pt.y * sinX + z1 * cosX
            let persp = 2.8 / (2.8 - z2 * 0.72)
            let px = cx + x1 * radius * persp
            let py = cy + y2 * radius * persp
            let pr = CGFloat(pt.r * persp * scaleFactor)
            proj.append(ProjectedPoint(x: px, y: py, z: z2, r: pr, isSecondary: idx % 3 == 0))
        }
        return proj
    }

    static func buildFilamentPaths(points proj: [ProjectedPoint], maxDist: Double) -> [Path] {
        let maxDistSq = maxDist * maxDist
        let invMaxDist = maxDist > 0 ? 1.0 / maxDist : 0.0
        var p0 = Path()
        var p1 = Path()
        var p2 = Path()
        let count = proj.count
        for i in 0..<count {
            let a = proj[i]
            let ax = a.x, ay = a.y, az = a.z
            let pa = CGPoint(x: CGFloat(ax), y: CGFloat(ay))
            for j in (i + 1)..<count {
                let b = proj[j]
                let dx = ax - b.x
                let dy = ay - b.y
                let distSq = dx * dx + dy * dy
                if distSq < maxDistSq {
                    let d = sqrt(distSq)
                    let depth = ((az + b.z) * 0.5 + 1.0) * 0.5
                    let intensity = depth * (1.0 - d * invMaxDist)
                    let pb = CGPoint(x: CGFloat(b.x), y: CGFloat(b.y))
                    if intensity >= 2.0 / 3.0 {
                        p2.move(to: pa)
                        p2.addLine(to: pb)
                    } else if intensity >= 1.0 / 3.0 {
                        p1.move(to: pa)
                        p1.addLine(to: pb)
                    } else {
                        p0.move(to: pa)
                        p0.addLine(to: pb)
                    }
                }
            }
        }
        return [p0, p1, p2]
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !shouldAnimate)) { timeline in
            let t = shouldAnimate ? timeline.date.timeIntervalSinceReferenceDate : 0.8
            Canvas { ctx, sz in
                let center = CGPoint(x: sz.width * 0.5, y: sz.height * 0.5)
                let radius = min(sz.width, sz.height) * 0.39

                let speed: Double
                let primaryColor: Color
                let secondaryColor: Color
                switch phase {
                case .completed, .failed:
                    speed = 0; primaryColor = phase == .failed ? palette.err : palette.ok; secondaryColor = palette.muted
                case .idle:
                    speed = 0.35; primaryColor = palette.muted; secondaryColor = palette.accent
                case .connecting:
                    speed = 0.85; primaryColor = palette.cyan; secondaryColor = palette.accent
                case .coding:
                    speed = 1.45; primaryColor = palette.cyan; secondaryColor = palette.ok
                case .executing:
                    speed = 2.1; primaryColor = palette.warn; secondaryColor = palette.cyan
                default:
                    speed = 1.05; primaryColor = palette.accent; secondaryColor = palette.purple
                }

                let shell = Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
                ctx.fill(shell, with: .radialGradient(Gradient(colors: [secondaryColor.opacity(0.23), primaryColor.opacity(0.045), primaryColor.opacity(0.16)]),
                    center: CGPoint(x: center.x - radius * 0.22, y: center.y - radius * 0.28), startRadius: 0, endRadius: radius * 1.3))

                var proj = Self.projectPoints(t: t, center: center, radius: Double(radius), speed: speed, isIdle: phase == .idle)

                // Subtle neural filaments batched into 3 intensity bands
                let paths = Self.buildFilamentPaths(points: proj, maxDist: Double(radius) * 0.72)
                for (index, path) in paths.enumerated() where !path.isEmpty {
                    ctx.stroke(path, with: .color(primaryColor.opacity(0.05 + 0.09 * Double(index))), lineWidth: 0.75)
                }

                proj.sort { $0.z < $1.z }
                for item in proj {
                    let depth = (item.z + 1.0) * 0.5
                    let col = item.isSecondary ? secondaryColor : primaryColor
                    let r = item.r
                    ctx.fill(Path(ellipseIn: CGRect(x: CGFloat(item.x) - r, y: CGFloat(item.y) - r, width: r * 2, height: r * 2)),
                             with: .color(col.opacity(0.28 + 0.72 * depth)))
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange).receive(on: DispatchQueue.main)) { _ in
            let next = ProcessInfo.processInfo.isLowPowerModeEnabled
            if lowPower != next { lowPower = next }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Codex Monitor Signature Dotted Progress Bar

struct DottedProgressBar: View {
    let progress: Double // 0.0 ... 1.0
    let isCompleted: Bool
    let isIdle: Bool
    let palette: GravdexPalette

    var isFailed = false

    static func layout(width: CGFloat, progress: Double, terminal: Bool, idle: Bool) -> (pill: CGFloat, dots: Int) {
        guard width.isFinite, width > 0 else { return (0, 0) }
        let safeProgress = progress.isFinite ? progress : 0.0
        let ratio = CGFloat(idle ? 0.16 : min(0.88, max(0.18, safeProgress)))
        let pill = terminal ? width : min(width, max(CGFloat(28), width * ratio))
        return (pill, Int(max(CGFloat(0), width - pill) / CGFloat(8)))
    }

    var barColor: Color { isFailed ? palette.err : (isCompleted ? palette.ok : (isIdle ? palette.borderStrong : palette.accent)) }

    var body: some View {
        Canvas { ctx, size in
            let parts = Self.layout(width: size.width, progress: progress, terminal: isCompleted || isFailed, idle: isIdle)
            if parts.pill > 0 {
                ctx.fill(Path(roundedRect: CGRect(x: 0, y: 1, width: parts.pill, height: 6), cornerRadius: 3), with: .color(barColor))
            }
            if parts.dots > 0 {
                var dotsPath = Path()
                for i in 0..<parts.dots {
                    dotsPath.addEllipse(in: CGRect(x: parts.pill + CGFloat(i * 8 + 4), y: 2, width: 3, height: 3))
                }
                ctx.fill(dotsPath, with: .color(palette.borderStrong))
            }
        }
        .frame(height: 8)
    }
}

// MARK: - 28px Official Quota Ring Gauge

struct QuotaRingGauge: View {
    let remainingPercent: Int
    var size: CGFloat = 28
    let palette: GravdexPalette
    var baseColor: Color? = nil
    var lineWidth: CGFloat = 2.6

    private var strokeColor: Color {
        let used = 100 - max(0, min(100, remainingPercent))
        if used >= 90 { return palette.err }
        if used >= 70 { return palette.warn }
        return baseColor ?? palette.accent
    }

    var body: some View {
        ZStack {
            Circle()
                .stroke(palette.borderStrong.opacity(0.65), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: CGFloat(max(0, min(100, remainingPercent))) / 100.0)
                .stroke(strokeColor, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeOut(duration: 0.35), value: remainingPercent)
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Segmented Token Vial Bar

struct TokenVialBar: View {
    let inputTokens: Int
    let cachedTokens: Int
    let outputTokens: Int
    let palette: GravdexPalette

    static func widths(width: CGFloat, input: Int, cached: Int, output: Int) -> [CGFloat] {
        guard width.isFinite, width > 0 else { return [0, 0, 0] }
        let safeInput = max(0, input)
        let hit = min(safeInput, max(0, cached))
        let uncached = CGFloat(safeInput - hit)
        let cachedVal = CGFloat(hit)
        let outVal = CGFloat(max(0, output))
        let total = max(CGFloat(1), uncached + cachedVal + outVal)
        let nonZero = (uncached > 0 ? 1 : 0) + (cachedVal > 0 ? 1 : 0) + (outVal > 0 ? 1 : 0)
        let gaps = max(0, nonZero - 1)
        let usable = max(CGFloat(0), width - CGFloat(gaps) * CGFloat(1.5))
        return [usable * (uncached / total), usable * (cachedVal / total), usable * (outVal / total)]
    }
    var body: some View {
        GeometryReader { geo in
            let widths = Self.widths(width: geo.size.width, input: inputTokens, cached: cachedTokens, output: outputTokens)
            HStack(spacing: 1.5) {
                if widths[0] > 0 { Rectangle().fill(palette.accent).frame(width: widths[0]) }
                if widths[1] > 0 { Rectangle().fill(palette.cyan).frame(width: widths[1]) }
                if widths[2] > 0 { Rectangle().fill(palette.ok).frame(width: widths[2]) }
            }
            .clipShape(Capsule())
        }
        .frame(height: 6)
        .background(Capsule().fill(palette.surfaceElevated))
    }
}

// MARK: - Effort Signal Bars (Codex Monitor Exact 4-Bar Micro-Indicator)

struct EffortSignalBars: View {
    let effort: String
    let palette: GravdexPalette

    static func barLevel(for effort: String) -> Int {
        switch effort.lowercased() {
        case "none": return 0
        case "minimal", "low": return 1
        case "medium": return 2
        case "high": return 3
        case "xhigh", "max", "ultra", "persistent": return 4
        default: return 1
        }
    }

    private var level: Int { Self.barLevel(for: effort) }

    var body: some View {
        HStack(spacing: 4) {
            Text(effort.isEmpty ? "low" : effort)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundColor(palette.muted)
            HStack(alignment: .bottom, spacing: 1.5) {
                ForEach(1...4, id: \.self) { idx in
                    RoundedRectangle(cornerRadius: 1)
                        .fill(idx <= level ? palette.accent : palette.borderStrong)
                        .frame(width: 2.5, height: CGFloat(3 + idx * 2))
                }
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(Capsule().fill(palette.surfaceElevated))
        .overlay(Capsule().stroke(palette.border, lineWidth: 1))
    }
}

// MARK: - Interactive 7-Day Trend Bar Chart (Codex Monitor Exact Aesthetic)

struct TrendBarChartView: View {
    let days: [DailyTrendItem]
    @Binding var mode: String // "calls" | "tokens"
    @ViewState private var hoveredDate: String?
    let palette: GravdexPalette
    var language: AppLanguage = GravdexL10n.current

    private func t(_ zh: String, _ en: String) -> String { GravdexL10n.text(zh, en, lang: language) }

    private struct HorizontalRule: Shape {
        func path(in rect: CGRect) -> Path {
            var p = Path()
            p.move(to: CGPoint(x: 0, y: rect.midY))
            p.addLine(to: CGPoint(x: rect.width, y: rect.midY))
            return p
        }
    }

    var body: some View {
        let todayStr = GravdexFmt.todayString()
        let isCallsMode = mode == "calls"
        let maxVal = days.reduce(1) { max($0, isCallsMode ? $1.calls : $1.tokens) }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(t("近 7 天趋势", "7-Day Activity"), systemImage: "chart.bar.fill")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(palette.text)
                Spacer()
                if let d = days.first(where: { $0.date == hoveredDate }) {
                    Text(language == .en
                         ? "\(d.label) · \(d.calls) calls · \(GravdexFmt.tokens(d.tokens)) tokens"
                         : "\(d.label) · \(d.calls) 次 · \(GravdexFmt.tokens(d.tokens)) tokens")
                        .font(.caption).foregroundColor(palette.muted)
                }
                HStack(spacing: 2) {
                    segButton(t("调用数", "Calls"), id: "calls")
                    segButton(t("Token 量", "Tokens"), id: "tokens")
                }
                .padding(2)
                .background(RoundedRectangle(cornerRadius: 8).fill(palette.surfaceSoft))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.border, lineWidth: 1))
            }

            ZStack(alignment: .top) {
                // Subtle horizontal dashed gridlines
                VStack {
                    ForEach(0..<3, id: \.self) { _ in
                        HorizontalRule()
                            .stroke(palette.border, style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
                            .frame(height: 1)
                        Spacer()
                    }
                }
                .padding(.top, 26)
                .padding(.bottom, 22)

                HStack(alignment: .bottom, spacing: 10) {
                    ForEach(days) { d in
                        let val = isCallsMode ? d.calls : d.tokens
                        let ratio = max(val > 0 ? 0.08 : 0.02, Double(val) / Double(maxVal))
                        let isToday = d.date == todayStr
                        let isHovered = hoveredDate == d.date

                        VStack(spacing: 6) {
                            Text(isCallsMode ? "\(d.calls)" : GravdexFmt.tokens(d.tokens))
                                .font(.system(size: 10.5, weight: isToday ? .bold : .regular, design: .monospaced))
                                .foregroundColor(isToday ? palette.text : palette.subtle)

                            GeometryReader { geo in
                                VStack {
                                    Spacer(minLength: 0)
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(
                                            LinearGradient(
                                                colors: isToday
                                                    ? [palette.accent, palette.accent.opacity(0.78)]
                                                    : [palette.accent.opacity(isHovered ? 0.72 : 0.48), palette.accent.opacity(isHovered ? 0.42 : 0.25)],
                                                startPoint: .top,
                                                endPoint: .bottom
                                            )
                                        )
                                        .frame(width: min(30, max(14, geo.size.width * 0.56)), height: max(4, geo.size.height * CGFloat(ratio)))
                                        .frame(maxWidth: .infinity)
                                        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: ratio)
                                }
                            }
                            .frame(height: 136)

                            Text(d.label)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundColor(isToday ? palette.text : palette.subtle)
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                        .onHover { inside in
                            hoveredDate = inside ? d.date : (hoveredDate == d.date ? nil : hoveredDate)
                        }
                    }
                }
            }
            .overlay { if days.allSatisfy({ $0.calls == 0 && $0.tokens == 0 }) { Text(t("暂无趋势数据", "No activity yet")).foregroundColor(palette.muted) } }
            .frame(minHeight: 196)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.border, lineWidth: 1))
    }

    private func segButton(_ label: String, id: String) -> some View {
        Button {
            mode = id
        } label: {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(mode == id ? palette.text : palette.muted)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6).fill(mode == id ? palette.surface : Color.clear))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Reusable Frosted Pill Badge

struct StatusPill: View {
    let text: String
    let color: Color
    var dot: Bool = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 5) {
            if dot {
                Circle().fill(color).frame(width: 6, height: 6)
            }
            Text(text).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(color)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background {
            if colorScheme == .light {
                ZStack {
                    Capsule().fill(Color.white)
                    Capsule().fill(color.opacity(0.08))
                }
            } else {
                Capsule().fill(color.opacity(0.13))
            }
        }
        .overlay(Capsule().strokeBorder(color.opacity(0.32), lineWidth: 1))
    }
}
