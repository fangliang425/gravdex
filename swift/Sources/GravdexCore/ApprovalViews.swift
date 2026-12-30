// Gravdex — High-Craft Permission Mode Popover Picker & Interactive Approval Cards

import AppKit
import SwiftUI

// MARK: - Per-Wire Permission Mode Picker (Topology Bottom Bar)

struct PermissionModePicker: View {
    let mode: CodexPermissionMode
    let discussionOnly: Bool
    let disabled: Bool
    let palette: GravdexPalette
    let language: AppLanguage
    let onSelect: (CodexPermissionMode) -> Void

    @ViewState private var showingPopover = false
    @ViewState private var hoveredTrigger = false

    private var isLocked: Bool { disabled || discussionOnly }

    private func t(_ zh: String, _ en: String) -> String {
        GravdexL10n.text(zh, en, lang: language)
    }

    private var triggerTint: Color {
        if discussionOnly { return palette.purple }
        switch mode {
        case .ask: return palette.text
        case .autoReview: return palette.accent
        case .fullAccess: return palette.warn
        }
    }

    var body: some View {
        Button {
            if !isLocked {
                showingPopover.toggle()
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: discussionOnly ? "lock.fill" : mode.symbolName)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(discussionOnly ? t("只读锁定", "Read-only") : mode.compactTitle(lang: language))
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                if !discussionOnly {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .opacity(0.88)
                }
            }
            .foregroundColor(triggerTint)
            .padding(.horizontal, 7.5)
            .padding(.vertical, 3)
            .background {
                let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
                if discussionOnly {
                    ZStack {
                        if !palette.isDark { shape.fill(palette.surface) }
                        shape.fill(palette.purple.opacity(palette.isDark ? 0.14 : 0.08))
                    }
                } else if mode.isFullAccess {
                    ZStack {
                        if !palette.isDark { shape.fill(palette.surface) }
                        shape.fill(palette.warn.opacity(
                            hoveredTrigger
                                ? (palette.isDark ? 0.22 : 0.11)
                                : (palette.isDark ? 0.15 : 0.08)
                        ))
                    }
                } else {
                    shape.fill(hoveredTrigger ? palette.surfaceElevated : palette.surfaceSoft)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(
                        discussionOnly
                            ? palette.purple.opacity(0.32)
                            : (mode.isFullAccess ? palette.warn.opacity(0.42) : palette.border),
                        lineWidth: 1
                    )
            )
            .contentShape(Rectangle())
            .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(.plain)
        .opacity(disabled && !discussionOnly ? 0.50 : 1.0)
        .disabled(isLocked)
        .onHover { over in hoveredTrigger = isLocked ? false : over }
        .onChange(of: isLocked) { locked in
            if locked {
                showingPopover = false
                hoveredTrigger = false
            }
        }
        .accessibilityLabel(t("Codex 权限模式", "Codex permission mode"))
        .accessibilityValue(discussionOnly ? t("只读锁定", "Read-only") : mode.title(lang: language))
        .help(
            discussionOnly
                ? t("仅讨论连线始终锁定只读沙箱，不允许修改文件或执行写入命令。",
                    "Discussion-only wires are locked to read-only sandbox.")
                : "\(mode.title(lang: language)) — \(mode.subtitle(lang: language))"
        )
        .popover(isPresented: $showingPopover, arrowEdge: .top) {
            PermissionModePopoverContent(
                selected: mode,
                palette: palette,
                language: language,
                onSelect: { next in
                    showingPopover = false
                    guard !isLocked, next != mode else { return }
                    onSelect(next)
                }
            )
        }
    }
}

struct PermissionModePopoverContent: View {
    let selected: CodexPermissionMode
    let palette: GravdexPalette
    let language: AppLanguage
    let onSelect: (CodexPermissionMode) -> Void

    @ViewState private var hovered: CodexPermissionMode? = nil

    private func t(_ zh: String, _ en: String) -> String {
        GravdexL10n.text(zh, en, lang: language)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 0) {
                Text(t("应如何批准 Codex 操作？", "How should Codex actions be approved?"))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(palette.isDark ? palette.muted : palette.subtle)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                Text(t("仅对写任务生效", "Write turns only"))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(palette.subtle)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(palette.surfaceSoft))
            }
            .padding(.horizontal, 10)
            .padding(.top, 4)
            .padding(.bottom, 2)

            ForEach(CodexPermissionMode.allCases) { option in
                let isSelected = option == selected
                let isHovered = option == hovered
                let isFull = option.isFullAccess
                let titleColor: Color = isFull ? palette.warn : palette.text
                let subtitleColor: Color = isFull
                    ? (palette.isDark ? palette.warn.opacity(0.90) : palette.warn)
                    : (palette.isDark ? palette.muted : palette.subtle)

                Button {
                    onSelect(option)
                } label: {
                    HStack(alignment: .center, spacing: 10) {
                        Image(systemName: option.symbolName)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(isFull ? palette.warn : (isSelected ? palette.accent : palette.muted))
                            .frame(width: 20, alignment: .center)

                        VStack(alignment: .leading, spacing: 2.5) {
                            Text(option.title(lang: language))
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(titleColor)
                                .lineLimit(1)
                            Text(option.subtitle(lang: language))
                                .font(.system(size: 11.5))
                                .foregroundColor(subtitleColor)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Spacer(minLength: 8)

                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(isFull ? palette.warn : palette.accent)
                            .opacity(isSelected ? 1 : 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(
                                isSelected
                                    ? (isFull
                                        ? palette.warn.opacity(palette.isDark ? 0.14 : 0.08)
                                        : palette.accent.opacity(palette.isDark ? 0.14 : 0.08))
                                    : (isHovered ? palette.surfaceElevated : Color.clear)
                            )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(
                                isSelected
                                    ? (isFull ? palette.warn.opacity(0.36) : palette.accent.opacity(0.32))
                                    : Color.clear,
                                lineWidth: 1
                            )
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(option.title(lang: language))
                .accessibilityHint(option.subtitle(lang: language))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .onHover { over in hovered = over ? option : (hovered == option ? nil : hovered) }
            }

            Divider().opacity(0.5).padding(.vertical, 2)

            HStack(spacing: 5) {
                Image(systemName: "info.circle")
                    .font(.system(size: 10.5))
                    .foregroundColor(palette.subtle)
                Text(t("只读提问 (codex_ask) 与仅讨论连线始终保持只读隔离。",
                       "Read-only questions (codex_ask) and discussion-only wires always remain read-only."))
                    .font(.system(size: 10.5))
                    .foregroundColor(palette.subtle)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 4)
        }
        .padding(10)
        .frame(width: 392)
        .background(palette.surface)
        .preferredColorScheme(palette.isDark ? .dark : .light)
    }
}

// MARK: - Main Window Docked Approval Banner Stack

struct ApprovalBannerStack: View {
    let requests: [PendingApprovalRequest]
    let resolving: Set<String>
    let palette: GravdexPalette
    let language: AppLanguage
    let onDecide: (PendingApprovalRequest, ApprovalDecision) -> Void

    @ViewState private var expandedId: String? = nil

    private func t(_ zh: String, _ en: String) -> String {
        GravdexL10n.text(zh, en, lang: language)
    }

    private func needsExpand(_ req: PendingApprovalRequest) -> Bool {
        req.detail.count > 120 || req.detail.contains("\n") || (req.reason?.count ?? 0) > 100
    }

    var body: some View {
        if let current = requests.first {
            let busy = resolving.contains(current.id)
            let isExpanded = expandedId == current.id
            let secondaryInk = palette.isDark ? palette.muted : palette.subtle

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 7) {
                    Image(systemName: current.kind.symbolName)
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundColor(palette.warn)
                    Text(current.kind.badgeTitle(lang: language))
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(palette.text)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Text(current.projectName)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(secondaryInk)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(palette.surfaceElevated))
                    if requests.count > 1 {
                        Text(t("还有 \(requests.count - 1) 项待批", "+\(requests.count - 1) more"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundColor(palette.warn)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background {
                                ZStack {
                                    if !palette.isDark { Capsule().fill(palette.surface) }
                                    Capsule().fill(palette.warn.opacity(palette.isDark ? 0.16 : 0.08))
                                }
                            }
                            .overlay(Capsule().strokeBorder(palette.warn.opacity(0.30), lineWidth: 0.75))
                    }
                    Spacer(minLength: 8)
                    actionButtons(for: current, busy: busy)
                }

                VStack(alignment: .leading, spacing: 3) {
                    ScrollView(.vertical) {
                        Text(current.detail)
                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                            .foregroundColor(palette.text)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: isExpanded ? 140 : 38)
                    .help(current.detail)

                    if let reason = current.reason {
                        Text(reason)
                            .font(.system(size: 11))
                            .foregroundColor(secondaryInk)
                            .lineLimit(isExpanded ? nil : 1)
                            .fixedSize(horizontal: false, vertical: isExpanded)
                    }
                    if current.secondaryDetail != nil || needsExpand(current) {
                        HStack(spacing: 8) {
                            if let secondary = current.secondaryDetail {
                                Text(secondary)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundColor(palette.subtle)
                                    .lineLimit(isExpanded ? nil : 1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } else {
                                Spacer(minLength: 0)
                            }
                            if needsExpand(current) {
                                Button {
                                    expandedId = isExpanded ? nil : current.id
                                } label: {
                                    Text(isExpanded ? t("收起", "Compact") : t("展开完整内容", "Show full"))
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundColor(palette.accent)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background {
                ZStack {
                    if !palette.isDark { palette.surface }
                    palette.warn.opacity(palette.isDark ? 0.12 : 0.07)
                }
            }
            .overlay(alignment: .bottom) {
                Rectangle().fill(palette.warn.opacity(0.32)).frame(height: 1)
            }
        }
    }

    @ViewBuilder
    private func actionButtons(for req: PendingApprovalRequest, busy: Bool) -> some View {
        let secondaryInk = palette.isDark ? palette.muted : palette.subtle
        HStack(spacing: 6) {
            if req.canAccept {
                Button {
                    onDecide(req, .accept)
                } label: {
                    Text(t("允许本次", "Allow Once"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 10.5)
                        .padding(.vertical, 4.5)
                        .background(Capsule().fill(palette.primaryButton))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .opacity(busy ? 0.55 : 1)
                .disabled(busy)
            }
            if req.canAccept && req.canAcceptForSession {
                Button {
                    onDecide(req, .acceptForSession)
                } label: {
                    Text(t("本会话放行", "Allow Session"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundColor(palette.text)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 9.5)
                        .padding(.vertical, 4.5)
                        .background(Capsule().fill(palette.surfaceElevated))
                        .overlay(Capsule().strokeBorder(palette.borderStrong, lineWidth: 1))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .opacity(busy ? 0.55 : 1)
                .disabled(busy)
            }
            Button {
                onDecide(req, .decline)
            } label: {
                Text(t("拒绝", "Decline"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(palette.err)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 9.5)
                    .padding(.vertical, 4.5)
                    .background {
                        ZStack {
                            if !palette.isDark { Capsule().fill(palette.surface) }
                            Capsule().fill(palette.err.opacity(palette.isDark ? 0.16 : 0.06))
                        }
                    }
                    .overlay(Capsule().strokeBorder(palette.err.opacity(0.36), lineWidth: 1))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .opacity(busy ? 0.55 : 1)
            .disabled(busy)
            .help(t("拒绝本次操作，但允许 Codex 继续当前回合", "Deny this action while allowing Codex to continue the turn"))

            if req.canCancelTurn {
                Button {
                    onDecide(req, .cancel)
                } label: {
                    Text(t("中断回合", "Abort"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(secondaryInk)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4.5)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(busy ? 0.55 : 1)
                .disabled(busy)
                .help(t("拒绝操作并立即中断当前 Codex 回合", "Deny action and immediately interrupt the current Codex turn"))
            }
        }
    }
}

// MARK: - Menu Bar Popover Compact Approval Card

struct PopoverApprovalCard: View {
    let requests: [PendingApprovalRequest]
    let resolving: Set<String>
    let palette: GravdexPalette
    let language: AppLanguage
    let onDecide: (PendingApprovalRequest, ApprovalDecision) -> Void

    @ViewState private var expandedId: String? = nil

    private func t(_ zh: String, _ en: String) -> String {
        GravdexL10n.text(zh, en, lang: language)
    }

    private func needsExpand(_ req: PendingApprovalRequest) -> Bool {
        req.detail.count > 100 || req.detail.contains("\n")
    }

    var body: some View {
        if let current = requests.first {
            let busy = resolving.contains(current.id)
            let isExpanded = expandedId == current.id
            let secondaryInk = palette.isDark ? palette.muted : palette.subtle

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Image(systemName: current.kind.symbolName)
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundColor(palette.warn)
                    Text(current.kind.badgeTitle(lang: language))
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundColor(palette.text)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                    Spacer(minLength: 4)
                    Text(requests.count > 1 ? "\(current.projectName) · +\(requests.count - 1)" : current.projectName)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(secondaryInk)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                VStack(alignment: .leading, spacing: 4) {
                    if isExpanded {
                        ScrollView(.vertical) {
                            Text(current.detail)
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .foregroundColor(palette.text)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 140)
                    } else {
                        Text(current.detail)
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundColor(palette.text)
                            .lineLimit(3)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if needsExpand(current) {
                        Button {
                            expandedId = isExpanded ? nil : current.id
                        } label: {
                            Text(isExpanded ? t("收起", "Collapse") : t("展开完整命令", "Inspect full detail"))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(palette.accent)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(palette.border, lineWidth: 0.75))
                .help(current.detail)

                if let reason = current.reason {
                    Text(reason)
                        .font(.system(size: 10.5))
                        .foregroundColor(secondaryInk)
                        .lineLimit(isExpanded ? nil : 2)
                }

                if let secondary = current.secondaryDetail {
                    Text(secondary)
                        .font(.system(size: 10, design: current.canAccept ? .monospaced : .default))
                        .foregroundColor(palette.subtle)
                        .lineLimit(isExpanded || !current.canAccept ? nil : 1)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 6) {
                    if current.canAccept {
                        Button {
                            onDecide(current, .accept)
                        } label: {
                            Text(t("允许", "Allow"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(.white)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5)
                                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(palette.primaryButton))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .opacity(busy ? 0.55 : 1)
                        .disabled(busy)
                    }
                    if current.canAccept && current.canAcceptForSession {
                        Button {
                            onDecide(current, .acceptForSession)
                        } label: {
                            Text(t("会话放行", "Session"))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(palette.text)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5)
                                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(palette.surfaceElevated))
                                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(palette.borderStrong, lineWidth: 1))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .opacity(busy ? 0.55 : 1)
                        .disabled(busy)
                    }
                    Button {
                        onDecide(current, .decline)
                    } label: {
                        Text(t("拒绝", "Decline"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(palette.err)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .frame(maxWidth: current.canAccept ? nil : .infinity)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background {
                                let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
                                ZStack {
                                    if !palette.isDark { shape.fill(palette.surface) }
                                    shape.fill(palette.err.opacity(palette.isDark ? 0.16 : 0.06))
                                }
                            }
                            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(palette.err.opacity(0.36), lineWidth: 1))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .opacity(busy ? 0.55 : 1)
                    .disabled(busy)
                }
            }
            .padding(10)
            .background {
                let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
                ZStack {
                    if !palette.isDark { shape.fill(palette.surface) }
                    shape.fill(palette.warn.opacity(palette.isDark ? 0.13 : 0.07))
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.warn.opacity(0.38), lineWidth: 1)
            )
        }
    }
}
