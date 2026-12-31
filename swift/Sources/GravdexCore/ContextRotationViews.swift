// Gravdex — Unified Frosted Graphite Codex Context Popover (Manual Reset + Auto-Rotate + Auto-Archive)

import SwiftUI

struct WireContextButton: View {
    let wire: SessionBinding
    let isBusy: Bool
    let isRotating: Bool
    let disabled: Bool
    let palette: GravdexPalette
    let language: AppLanguage
    let onRotate: (Bool) -> Void
    let onToggleCarryHandoff: (Bool) -> Void
    let onToggleAutoRotate: (Bool) -> Void
    let onToggleAutoArchive: (Bool) -> Void

    @ViewState private var showingPopover = false
    @ViewState private var hoveredTrigger = false

    private var isLocked: Bool { disabled || !wire.enabled }
    private static let elevatedWindowRatio = 0.75
    private var isElevated: Bool {
        wire.compactionCount >= CodexContextPolicy.autoRotateCompactionThreshold
            || wire.contextUsageRatio >= Self.elevatedWindowRatio
    }

    private func t(_ zh: String, _ en: String) -> String {
        GravdexL10n.text(zh, en, lang: language)
    }

    private var compactLabel: String {
        if isRotating { return t("轮换中", "Rotating") }
        let base = t("上下文", "Context")
        if wire.compactionCount >= CodexContextPolicy.autoRotateCompactionThreshold {
            return "\(base) · \(t("压缩", "Cmp"))\(wire.compactionCount)"
        }
        if wire.contextWindowTokens > 0 && wire.contextUsageRatio >= 0.70 {
            return "\(base) \(Int((wire.contextUsageRatio * 100).rounded()))%"
        }
        if wire.threadGeneration > 1 {
            return "\(base) #\(wire.threadGeneration)"
        }
        return base
    }

    private var spokenAccessibilityValue: String {
        if isRotating { return t("正在轮换上下文", "Rotating context") }
        if wire.compactionCount >= CodexContextPolicy.autoRotateCompactionThreshold {
            return t("已压缩 \(wire.compactionCount) 次，第 \(wire.threadGeneration) 代线程",
                     "\(wire.compactionCount) compactions, generation \(wire.threadGeneration)")
        }
        if wire.contextWindowTokens > 0 && wire.contextUsageRatio >= 0.70 {
            let pct = Int((wire.contextUsageRatio * 100).rounded())
            return t("上下文窗口占用 \(pct)%，第 \(wire.threadGeneration) 代线程",
                     "\(pct)% context window used, generation \(wire.threadGeneration)")
        }
        return t("第 \(wire.threadGeneration) 代线程，自动轮换\(wire.autoRotateContext ? "已开启" : "已关闭")",
                 "Generation \(wire.threadGeneration), auto-rotate \(wire.autoRotateContext ? "on" : "off")")
    }

    private var triggerTint: Color {
        if isElevated { return palette.warn }
        if wire.autoRotateContext { return palette.accent }
        return palette.text
    }

    var body: some View {
        Button {
            if !isLocked {
                showingPopover.toggle()
            }
        } label: {
            HStack(spacing: 4) {
                if isRotating {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.72)
                        .frame(width: 11, height: 11)
                } else {
                    Image(systemName: "arrow.clockwise.circle")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                Text(compactLabel)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundColor(triggerTint)
            .padding(.horizontal, 7.5)
            .padding(.vertical, 3)
            .background {
                let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
                if isElevated {
                    ZStack {
                        if !palette.isDark { shape.fill(palette.surface) }
                        shape.fill(palette.warn.opacity(
                            hoveredTrigger
                                ? (palette.isDark ? 0.22 : 0.11)
                                : (palette.isDark ? 0.15 : 0.08)
                        ))
                    }
                } else if wire.autoRotateContext {
                    ZStack {
                        if !palette.isDark { shape.fill(palette.surface) }
                        shape.fill(palette.accent.opacity(
                            hoveredTrigger
                                ? (palette.isDark ? 0.20 : 0.11)
                                : (palette.isDark ? 0.12 : 0.07)
                        ))
                    }
                } else {
                    shape.fill(hoveredTrigger ? palette.surfaceElevated : palette.surfaceSoft)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(
                        isElevated
                            ? palette.warn.opacity(0.40)
                            : (wire.autoRotateContext ? palette.accent.opacity(0.30) : palette.border),
                        lineWidth: 1
                    )
            )
            .contentShape(Rectangle())
            .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(.plain)
        .opacity(isLocked ? 0.50 : 1.0)
        .disabled(isLocked)
        .onHover { over in hoveredTrigger = isLocked ? false : over }
        .onChange(of: isLocked) { locked in
            if locked {
                showingPopover = false
                hoveredTrigger = false
            }
        }
        .accessibilityLabel(t("Codex 上下文管理", "Codex context management"))
        .accessibilityValue(spokenAccessibilityValue)
        .help(t(
            "管理 Codex 侧上下文：一键无感换新线程、开启自动保鲜轮换与自动归档旧线程（Antigravity 连线与历史不受影响）。",
            "Manage Codex context: one-click seamless thread reset, auto-rotation, and auto-archiving without disrupting the Antigravity wire."
        ))
        .popover(isPresented: $showingPopover, arrowEdge: .top) {
            WireContextPopoverContent(
                wire: wire,
                isBusy: isBusy,
                isRotating: isRotating,
                palette: palette,
                language: language,
                onRotate: { carrySummary in
                    guard !isLocked && !isBusy && !isRotating else { return }
                    showingPopover = false
                    onRotate(carrySummary)
                },
                onToggleCarryHandoff: { enabled in
                    guard !isLocked else { return }
                    onToggleCarryHandoff(enabled)
                },
                onToggleAutoRotate: { enabled in
                    guard !isLocked else { return }
                    onToggleAutoRotate(enabled)
                },
                onToggleAutoArchive: { enabled in
                    guard !isLocked else { return }
                    onToggleAutoArchive(enabled)
                }
            )
        }
    }
}

struct WireContextPopoverContent: View {
    let wire: SessionBinding
    let isBusy: Bool
    let isRotating: Bool
    let palette: GravdexPalette
    let language: AppLanguage
    let onRotate: (Bool) -> Void
    let onToggleCarryHandoff: (Bool) -> Void
    let onToggleAutoRotate: (Bool) -> Void
    let onToggleAutoArchive: (Bool) -> Void

    private static let elevatedWindowRatio = 0.75

    private func t(_ zh: String, _ en: String) -> String {
        GravdexL10n.text(zh, en, lang: language)
    }

    private var secondaryInk: Color {
        palette.isDark ? palette.muted : palette.subtle
    }

    private var barColor: Color {
        if wire.contextUsageRatio >= Self.elevatedWindowRatio
            || wire.compactionCount >= CodexContextPolicy.autoRotateCompactionThreshold {
            return palette.warn
        }
        return palette.accent
    }

    private func compactTokens(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000.0) }
        if n >= 1_000 { return "\(n / 1_000)K" }
        return "\(n)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header
            HStack(spacing: 0) {
                Text(t("Codex 上下文保鲜", "Codex Context Health"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(palette.text)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                Text(t("第 \(wire.threadGeneration) 代线程", "Gen #\(wire.threadGeneration)"))
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(palette.accent)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background {
                        ZStack {
                            if !palette.isDark { Capsule().fill(palette.surface) }
                            Capsule().fill(palette.accent.opacity(palette.isDark ? 0.16 : 0.08))
                        }
                    }
                    .overlay(Capsule().strokeBorder(palette.accent.opacity(0.28), lineWidth: 0.75))
            }
            .padding(.horizontal, 2)

            // Live Zero-Traffic Context Metrics Card
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Label(
                        t("当前线程 \(wire.generationTurnCount) 轮", "\(wire.generationTurnCount) turn\(wire.generationTurnCount == 1 ? "" : "s")"),
                        systemImage: "bubble.left.and.bubble.right"
                    )
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(secondaryInk)
                    Spacer(minLength: 6)
                    let cmpColor = wire.compactionCount >= CodexContextPolicy.autoRotateCompactionThreshold ? palette.warn : secondaryInk
                    Text(t("已压缩 \(wire.compactionCount) 次", "\(wire.compactionCount) compact\(wire.compactionCount == 1 ? "" : "s")"))
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundColor(cmpColor)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }

                if wire.contextWindowTokens > 0 {
                    let pct = Int((wire.contextUsageRatio * 100).rounded())
                    VStack(alignment: .leading, spacing: 4) {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(palette.borderStrong)
                                Capsule()
                                    .fill(barColor)
                                    .frame(width: wire.contextUsageRatio > 0 ? max(4, geo.size.width * wire.contextUsageRatio) : 0)
                            }
                        }
                        .frame(height: 5)
                        .accessibilityHidden(true)
                        HStack {
                            Text(t("上下文窗口占用", "Window usage"))
                                .font(.system(size: 10.5))
                                .foregroundColor(palette.subtle)
                            Spacer()
                            Text("\(compactTokens(wire.lastContextTokens)) / \(compactTokens(wire.contextWindowTokens)) · \(pct)%")
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .foregroundColor(secondaryInk)
                        }
                    }
                }

                if wire.pending_handoff != nil {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 10.5))
                            .foregroundColor(palette.ok)
                            .accessibilityHidden(true)
                        Text(t("已备好精炼交接摘要，下轮调用自动带入", "Handoff summary armed for next turn"))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(palette.ok)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(palette.surfaceSoft))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.border, lineWidth: 1))

            // 1. Manual One-Click Seamless Reset
            VStack(alignment: .leading, spacing: 8) {
                let carryTitle = t("携带精炼交接摘要", "Carry handoff summary")
                let carrySubtitle = t("关闭则纯空白重开；开启零额外 Token 带入近期结论", "Off starts completely blank; on carries recent conclusions with zero extra tokens")
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(carryTitle)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(palette.text)
                        Text(carrySubtitle)
                            .font(.system(size: 10.5))
                            .foregroundColor(secondaryInk)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 6)
                    Toggle("", isOn: Binding(
                        get: { wire.carryHandoffSummary },
                        set: { onToggleCarryHandoff($0) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .disabled(isRotating)
                    .accessibilityLabel(carryTitle)
                    .accessibilityHint(carrySubtitle)
                }

                Button {
                    onRotate(wire.carryHandoffSummary)
                } label: {
                    HStack(spacing: 6) {
                        if isRotating {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.75)
                                .environment(\.colorScheme, .dark)
                        } else {
                            Image(systemName: "arrow.clockwise.circle")
                                .font(.system(size: 11.5, weight: .bold))
                                .accessibilityHidden(true)
                        }
                        Text(isRotating
                             ? t("正在无感切换至新线程…", "Switching to fresh thread…")
                             : t("立即重置上下文（换新线程）", "Reset Context (New Thread)"))
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(palette.primaryButton))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity((isBusy || isRotating) ? 0.55 : 1.0)
                .disabled(isBusy || isRotating)
                .accessibilityHint(
                    isBusy
                        ? t("当前有任务正在执行，完成后才可重置上下文。", "A task is running; wait for completion before resetting context.")
                        : t("创建全新的零上下文 Codex 线程并无缝切换连线。", "Creates a fresh zero-context Codex thread and seamlessly updates this wire.")
                )

                if isBusy {
                    Text(t("当前有任务正在执行，请等完成后再手动重置。", "A task is currently running; wait for it to finish before resetting."))
                        .font(.system(size: 10.5))
                        .foregroundColor(palette.warn)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(palette.surfaceSoft))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.border, lineWidth: 1))

            // 2. Autonomous Switches (Auto-Rotate + Auto-Archive)
            VStack(spacing: 0) {
                toggleRow(
                    icon: "sparkles",
                    iconColor: palette.accent,
                    title: t("自动无感轮换", "Auto-Rotate Context"),
                    subtitle: t(
                        "压缩 ≥ \(CodexContextPolicy.autoRotateCompactionThreshold) 次或窗口 ≥ \(Int(CodexContextPolicy.autoRotateWindowRatio * 100))% 时，空闲自动换新线程",
                        "Automatically rotate when idle after \(CodexContextPolicy.autoRotateCompactionThreshold) compacts or \(Int(CodexContextPolicy.autoRotateWindowRatio * 100))% window usage"
                    ),
                    isOn: Binding(
                        get: { wire.autoRotateContext },
                        set: { onToggleAutoRotate($0) }
                    )
                )

                Rectangle()
                    .fill(palette.border)
                    .frame(height: 1)
                    .padding(.leading, 34)

                toggleRow(
                    icon: "archivebox.fill",
                    iconColor: palette.purple,
                    title: t("自动归档旧线程", "Auto-Archive Retired Thread"),
                    subtitle: t(
                        "轮换后自动在 Codex 归档旧线程，保持侧边栏整洁",
                        "Archive retired Codex threads automatically to keep Codex sidebar clean"
                    ),
                    isOn: Binding(
                        get: { wire.autoArchiveRotated },
                        set: { onToggleAutoArchive($0) }
                    )
                )
            }
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(palette.surfaceSoft))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.border, lineWidth: 1))

            // Footer reassurance
            HStack(spacing: 5) {
                Image(systemName: "checkmark.shield")
                    .font(.system(size: 10.5))
                    .foregroundColor(palette.subtle)
                    .accessibilityHidden(true)
                Text(t(
                    "全程无感：Antigravity 连线、规则与历史记录保持不变，零 MCP 报错。",
                    "100% seamless: Antigravity wire, rules, and history stay intact with zero MCP errors."
                ))
                .font(.system(size: 10.5))
                .foregroundColor(palette.subtle)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 2)
        }
        .padding(12)
        .frame(width: 372)
        .background(palette.surface)
        .preferredColorScheme(palette.isDark ? .dark : .light)
    }

    private func toggleRow(
        icon: String,
        iconColor: Color,
        title: String,
        subtitle: String,
        isOn: Binding<Bool>
    ) -> some View {
        HStack(alignment: .center, spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundColor(iconColor)
                .frame(width: 18, alignment: .center)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(palette.text)
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundColor(secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .accessibilityLabel(title)
                .accessibilityHint(subtitle)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }
}
