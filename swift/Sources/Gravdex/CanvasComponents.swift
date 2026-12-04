// Gravdex v4.0 — Pure SwiftUI + Metal Canvas Components (Frosted Graphite Design System)

import SwiftUI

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
    var subtle: Color { isDark ? Color(red: 0.42, green: 0.49, blue: 0.58) : Color(red: 0.51, green: 0.57, blue: 0.65) }

    var accent: Color { Color(red: 0.184, green: 0.506, blue: 0.969) }     // #2f81f7 electric blue
    var cyan: Color { Color(red: 0.220, green: 0.741, blue: 0.973) }       // #38bdf8 ice cyan
    var ok: Color { Color(red: 0.063, green: 0.725, blue: 0.506) }         // #10b981 emerald
    var warn: Color { Color(red: 0.961, green: 0.620, blue: 0.043) }       // #f59e0b amber
    var err: Color { Color(red: 0.945, green: 0.345, blue: 0.345) }        // #f15858 coral
    var purple: Color { Color(red: 0.506, green: 0.549, blue: 0.973) }     // #818cf8 indigo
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

// MARK: - 120Hz Metal 3D Fibonacci Particle Orb (7-State Phase-Aware)

struct ParticleOrbView: View {
    let phase: OrbPhase
    var size: CGFloat = 42
    let palette: GravdexPalette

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
        phase != .completed && phase != .failed
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !shouldAnimate)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            Canvas { ctx, sz in
                let center = CGPoint(x: sz.width / 2, y: sz.height / 2)
                let radius = min(sz.width, sz.height) * 0.39

                if phase == .completed || phase == .failed {
                    let ringColor = phase == .completed ? palette.ok : palette.err
                    let dotCount = 24
                    for i in 0..<dotCount {
                        let ang = (Double(i) / Double(dotCount)) * Double.pi * 2.0
                        let px = center.x + CGFloat(cos(ang)) * radius
                        let py = center.y + CGFloat(sin(ang)) * radius
                        ctx.fill(Path(ellipseIn: CGRect(x: px - 1.15, y: py - 1.15, width: 2.3, height: 2.3)),
                                 with: .color(ringColor.opacity(0.65)))
                    }
                    var icon = Path()
                    if phase == .completed {
                        icon.move(to: CGPoint(x: center.x - radius * 0.34, y: center.y + radius * 0.02))
                        icon.addLine(to: CGPoint(x: center.x - radius * 0.06, y: center.y + radius * 0.30))
                        icon.addLine(to: CGPoint(x: center.x + radius * 0.38, y: center.y - radius * 0.24))
                    } else {
                        let d = radius * 0.28
                        icon.move(to: CGPoint(x: center.x - d, y: center.y - d))
                        icon.addLine(to: CGPoint(x: center.x + d, y: center.y + d))
                        icon.move(to: CGPoint(x: center.x + d, y: center.y - d))
                        icon.addLine(to: CGPoint(x: center.x - d, y: center.y + d))
                    }
                    ctx.stroke(icon, with: .color(ringColor), style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                    return
                }

                let speed: Double
                let primaryColor: Color
                let secondaryColor: Color
                switch phase {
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

                if phase == .connecting {
                    let ripple = (t.truncatingRemainder(dividingBy: 1.4)) / 1.4
                    let rr = radius * CGFloat(0.45 + ripple * 0.65)
                    ctx.stroke(Path(ellipseIn: CGRect(x: center.x - rr, y: center.y - rr, width: rr * 2, height: rr * 2)),
                               with: .color(palette.cyan.opacity(0.42 * (1.0 - ripple))), lineWidth: 1.2)
                }

                var proj: [(CGPoint, Double, CGFloat, Bool)] = []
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
                if phase != .idle {
                    let maxDist = radius * 0.72
                    for i in 0..<proj.count {
                        for j in (i + 1)..<proj.count {
                            let d = hypot(proj[i].0.x - proj[j].0.x, proj[i].0.y - proj[j].0.y)
                            if d < maxDist {
                                let depth = ((proj[i].1 + proj[j].1) * 0.5 + 1.0) * 0.5
                                var p = Path()
                                p.move(to: proj[i].0)
                                p.addLine(to: proj[j].0)
                                ctx.stroke(p, with: .color(primaryColor.opacity(0.26 * depth * Double(1 - d / maxDist))), lineWidth: 0.75)
                            }
                        }
                    }
                }

                for item in proj.sorted(by: { $0.1 < $1.1 }) {
                    let depth = (item.1 + 1.0) * 0.5
                    let col = item.3 ? secondaryColor : primaryColor
                    let r = item.2
                    ctx.fill(Path(ellipseIn: CGRect(x: item.0.x - r, y: item.0.y - r, width: r * 2, height: r * 2)),
                             with: .color(col.opacity(0.28 + 0.72 * depth)))
                }
            }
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

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let pillWidth = isCompleted ? w : max(28, w * CGFloat(isIdle ? 0.16 : min(0.88, max(0.18, progress))))
            HStack(spacing: 8) {
                Capsule()
                    .fill(isCompleted ? palette.ok : (isIdle ? palette.borderStrong : palette.accent))
                    .frame(width: pillWidth, height: 6)
                    .animation(.easeOut(duration: 0.3), value: pillWidth)

                if !isCompleted {
                    HStack {
                        ForEach(0..<11, id: \.self) { _ in
                            Spacer(minLength: 2)
                            Circle()
                                .fill(palette.borderStrong)
                                .frame(width: 3.5, height: 3.5)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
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

    var body: some View {
        GeometryReader { geo in
            let uncached = max(0, inputTokens - cachedTokens)
            let tot = max(1, uncached + cachedTokens + outputTokens)
            let w = geo.size.width
            HStack(spacing: 1.5) {
                if uncached > 0 {
                    Rectangle().fill(palette.accent)
                        .frame(width: max(3, w * CGFloat(uncached) / CGFloat(tot)))
                }
                if cachedTokens > 0 {
                    Rectangle().fill(palette.cyan.opacity(0.75))
                        .frame(width: max(3, w * CGFloat(cachedTokens) / CGFloat(tot)))
                }
                if outputTokens > 0 {
                    Rectangle().fill(palette.ok)
                        .frame(width: max(3, w * CGFloat(outputTokens) / CGFloat(tot)))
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
    @Binding var hoveredDate: String?
    let palette: GravdexPalette

    private var todayStr: String { GravdexFmt.todayString() }

    var body: some View {
        let maxVal = max(1, days.map { mode == "calls" ? $0.calls : $0.tokens }.max() ?? 1)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("近 7 天趋势", systemImage: "chart.bar.fill")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(palette.text)
                Spacer()
                HStack(spacing: 2) {
                    segButton("调用数", id: "calls")
                    segButton("Token 量", id: "tokens")
                }
                .padding(2)
                .background(RoundedRectangle(cornerRadius: 8).fill(palette.surfaceSoft))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.border, lineWidth: 1))
            }

            ZStack(alignment: .top) {
                // Subtle horizontal dashed gridlines
                VStack {
                    ForEach(0..<3, id: \.self) { _ in
                        Rectangle()
                            .fill(palette.border.opacity(0.65))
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
                        .overlay(alignment: .top) {
                            if isHovered {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(d.date).font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                    Text("调用 \(d.calls) 次 · \(GravdexFmt.tokens(d.tokens))")
                                        .font(.system(size: 10.5))
                                        .foregroundColor(palette.muted)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                                .background(RoundedRectangle(cornerRadius: 9).fill(palette.surface).shadow(color: .black.opacity(0.28), radius: 10, y: 4))
                                .overlay(RoundedRectangle(cornerRadius: 9).stroke(palette.borderStrong, lineWidth: 1))
                                .fixedSize()
                                .offset(y: -26)
                                .allowsHitTesting(false)
                            }
                        }
                    }
                }
            }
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
            Text(text)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(color)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(color.opacity(0.13)))
        .overlay(Capsule().stroke(color.opacity(0.32), lineWidth: 1))
    }
}
