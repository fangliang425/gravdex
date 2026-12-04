// Gravdex — Pure SwiftUI + Metal Canvas Components (Frosted Graphite Design System)

import SwiftUI

// Select the SwiftUI.State property wrapper on SDKs that also publish a State macro.
typealias ViewState<Value> = SwiftUI.State<Value>

// MARK: - Frosted Graphite Color Tokens (Aligned with Codex Monitor Dark & Light)

struct GravdexPalette {
    let isDark: Bool

    var bg: Color { isDark ? Color(red: 0.043, green: 0.055, blue: 0.082) : Color(red: 0.957, green: 0.965, blue: 0.980) }
    var surface: Color { isDark ? Color(red: 0.071, green: 0.090, blue: 0.129) : Color.white }
    var surfaceSoft: Color { isDark ? Color(red: 0.055, green: 0.071, blue: 0.106) : Color(red: 0.969, green: 0.976, blue: 0.988) }
    var surfaceElevated: Color { isDark ? Color(red: 0.094, green: 0.118, blue: 0.169) : Color(red: 0.945, green: 0.957, blue: 0.976) }
    var border: Color { isDark ? Color.white.opacity(0.085) : Color.black.opacity(0.085) }
    var borderStrong: Color { isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.16) }
    var text: Color { isDark ? Color(red: 0.92, green: 0.95, blue: 0.98) : Color(red: 0.07, green: 0.10, blue: 0.16) }
    var muted: Color { isDark ? Color(red: 0.58, green: 0.65, blue: 0.74) : Color(red: 0.36, green: 0.42, blue: 0.51) }
    private func tone(_ dark: Int, _ light: Int) -> Color {
        let rgb = isDark ? dark : light
        return Color(.sRGB, red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }
    var subtle: Color { tone(0x8c9aae, 0x475569) }
    var accent: Color { tone(0x599cff, 0x1d4ed8) }
    var cyan: Color { tone(0x38bdf8, 0x03699e) }
    var ok: Color { tone(0x10b981, 0x04734f) }
    var warn: Color { tone(0xf59e0b, 0xa74d08) }
    var err: Color { tone(0xff7171, 0xc62222) }
    var purple: Color { tone(0x999ffa, 0x6d28d9) }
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
        Self.animates(phase, visible: isVisible, reduced: reduceMotion, lowPower: lowPower)
    }

    static func animates(_ phase: OrbPhase, visible: Bool, reduced: Bool, lowPower: Bool) -> Bool {
        visible && !reduced && !lowPower && [.connecting, .thinking, .coding, .executing, .waiting].contains(phase)
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !shouldAnimate)) { timeline in
            let t = shouldAnimate ? timeline.date.timeIntervalSinceReferenceDate : 0.8
            Canvas { ctx, sz in
                let center = CGPoint(x: sz.width / 2, y: sz.height / 2)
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

                let rotY = t * speed
                let rotX = 0.32 + sin(t * 0.6) * 0.16
                let cosY = cos(rotY), sinY = sin(rotY)
                let cosX = cos(rotX), sinX = sin(rotX)

                let shell = Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
                ctx.fill(shell, with: .radialGradient(Gradient(colors: [secondaryColor.opacity(0.23), primaryColor.opacity(0.045), primaryColor.opacity(0.16)]),
                    center: CGPoint(x: center.x - radius * 0.22, y: center.y - radius * 0.28), startRadius: 0, endRadius: radius * 1.3))

                var proj: [(CGPoint, Double, CGFloat, Bool)] = []
                proj.reserveCapacity(Self.points.count)
                for (idx, pt) in Self.points.enumerated() {
                    let x1 = pt.x * cosY - pt.z * sinY
                    let z1 = pt.x * sinY + pt.z * cosY
                    let y2 = pt.y * cosX - z1 * sinX
                    let z2 = pt.y * sinX + z1 * cosX
                    let persp = 2.8 / (2.8 - z2 * 0.72)
                    let px = center.x + CGFloat(x1 * Double(radius) * persp)
                    let py = center.y + CGFloat(y2 * Double(radius) * persp)
                    let pr = CGFloat(pt.r * persp * (phase == .idle ? 0.82 : 1.0))
                    proj.append((CGPoint(x: px, y: py), z2, pr, idx % 3 == 0))
                }

                // Subtle neural filaments when thinking/coding
                do {
                    let maxDist = radius * 0.72
                    var paths = [Path(), Path(), Path()]
                    for i in 0..<proj.count {
                        for j in (i + 1)..<proj.count {
                            let d = hypot(proj[i].0.x - proj[j].0.x, proj[i].0.y - proj[j].0.y)
                            if d < maxDist {
                                let depth = ((proj[i].1 + proj[j].1) * 0.5 + 1.0) * 0.5
                                let intensity = depth * Double(1 - d / maxDist)
                                let band = min(2, max(0, Int(intensity * 3)))
                                paths[band].move(to: proj[i].0)
                                paths[band].addLine(to: proj[j].0)
                            }
                        }
                    }
                    for (index, path) in paths.enumerated() {
                        ctx.stroke(path, with: .color(primaryColor.opacity(0.05 + 0.09 * Double(index))), lineWidth: 0.75)
                    }
                }

                proj.sort { $0.1 < $1.1 }
                for item in proj {
                    let depth = (item.1 + 1.0) * 0.5
                    let col = item.3 ? secondaryColor : primaryColor
                    let r = item.2
                    ctx.fill(Path(ellipseIn: CGRect(x: item.0.x - r, y: item.0.y - r, width: r * 2, height: r * 2)),
                             with: .color(col.opacity(0.28 + 0.72 * depth)))
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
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
        let w = max(0, width)
        let pill = terminal ? w : min(w, max(28, w * (idle ? 0.16 : min(0.88, max(0.18, progress)))))
        return (pill, Int(max(0, w - pill) / 8))
    }

    var barColor: Color { isFailed ? palette.err : (isCompleted ? palette.ok : (isIdle ? palette.borderStrong : palette.accent)) }

    var body: some View {
        Canvas { ctx, size in
            let parts = Self.layout(width: size.width, progress: progress, terminal: isCompleted || isFailed, idle: isIdle)
            ctx.fill(Path(roundedRect: CGRect(x: 0, y: 1, width: parts.pill, height: 6), cornerRadius: 3), with: .color(barColor))
            for i in 0..<parts.dots {
                ctx.fill(Path(ellipseIn: CGRect(x: parts.pill + CGFloat(i * 8 + 4), y: 2, width: 3, height: 3)), with: .color(palette.borderStrong))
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

    private var strokeColor: Color {
        let used = 100 - max(0, min(100, remainingPercent))
        if used >= 90 { return palette.err }
        if used >= 70 { return palette.warn }
        return palette.accent
    }

    var body: some View {
        ZStack {
            Circle()
                .stroke(palette.borderStrong.opacity(0.7), lineWidth: 2.6)
            Circle()
                .trim(from: 0, to: CGFloat(max(0, min(100, remainingPercent))) / 100.0)
                .stroke(strokeColor, style: StrokeStyle(lineWidth: 2.6, lineCap: .round))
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
        let hit = min(max(0, input), max(0, cached))
        let counts = [max(0, input) - hit, hit, max(0, output)].map { CGFloat($0) }
        let gaps = max(0, counts.filter { $0 > 0 }.count - 1)
        let usable = max(0, width - CGFloat(gaps) * 1.5)
        return counts.map { usable * ($0 / max(1, counts.reduce(0, +))) }
    }
    var body: some View {
        GeometryReader { geo in
            let widths = Self.widths(width: geo.size.width, input: inputTokens, cached: cachedTokens, output: outputTokens)
            HStack(spacing: 1.5) {
                ForEach(0..<3) { i in
                    if widths[i] > 0 {
                        Rectangle().fill([palette.accent, palette.cyan, palette.ok][i]).frame(width: widths[i])
                    }
                }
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

    private var level: Int {
        switch effort.lowercased() {
        case "low": return 1
        case "medium": return 2
        case "high": return 3
        case "xhigh", "max", "ultra": return 4
        default: return 1
        }
    }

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

    var body: some View {
        let todayStr = GravdexFmt.todayString()
        let maxVal = max(1, days.map { mode == "calls" ? $0.calls : $0.tokens }.max() ?? 1)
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
                        Path { p in p.move(to: .zero); p.addLine(to: CGPoint(x: 2000, y: 0)) }
                            .stroke(palette.border, style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
                            .clipped()
                            .frame(height: 1)
                        Spacer()
                    }
                }
                .padding(.top, 26)
                .padding(.bottom, 22)

                HStack(alignment: .bottom, spacing: 10) {
                    ForEach(days) { d in
                        let val = mode == "calls" ? d.calls : d.tokens
                        let ratio = max(val > 0 ? 0.08 : 0.02, Double(val) / Double(maxVal))
                        let isToday = d.date == todayStr
                        let isHovered = hoveredDate == d.date

                        VStack(spacing: 6) {
                            Text(mode == "calls" ? "\(d.calls)" : GravdexFmt.tokens(d.tokens))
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
        .background(Capsule().fill(color.opacity(0.13)))
        .overlay(Capsule().strokeBorder(color.opacity(0.32), lineWidth: 1))
    }
}
