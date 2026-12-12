import SwiftUI

struct WireRulesSheet: View {
    let editor: WireEditor
    let palette: GravdexPalette
    let language: AppLanguage
    let save: (WireRules) -> Void
    @Environment(\.dismiss) private var dismiss
    @ViewState private var rules: WireRules
    @ViewState private var editing: Mode?
    private enum Mode { case delegation, discussion }

    init(editor: WireEditor, palette: GravdexPalette, language: AppLanguage, save: @escaping (WireRules) -> Void) {
        self.editor = editor
        self.palette = palette
        self.language = language
        self.save = save
        _rules = ViewState(initialValue: editor.rules)
    }

    private func t(_ zh: String, _ en: String) -> String { GravdexL10n.text(zh, en, lang: language) }

    private var pair: (String, String) {
        switch editor {
        case .connect(let proposal): return (proposal.agy.title, proposal.codex.name)
        case .edit(let wire): return (wire.agy_title, wire.codex_title)
        }
    }

    private var saveTitle: String {
        switch editor {
        case .connect: return t("确认连线", "Connect")
        case .edit: return t("保存更改", "Save changes")
        }
    }

    private var summary: String {
        if rules.discussionOnly {
            return t("只交换意见。Codex 不接执行任务，直发消息也只读。",
                     "Advice only. Tasks are blocked and direct messages are read-only.")
        }
        if rules.discuss {
            return t("需要讨论时先达成共识。只要求讨论时，交付方案即止。",
                     "Agree first when discussion is needed. Stop at a plan for advice-only requests.")
        }
        return t("Antigravity 制定计划并验收，Codex 执行已授权的任务。",
                 "Antigravity plans and verifies. Codex carries out authorized tasks.")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(alignment: .firstTextBaseline) {
                Text(t("协作方式", "Collaboration")).font(.system(size: 21, weight: .bold))
                Spacer()
                Text(t("可多选", "Select one or both")).font(.callout).foregroundColor(palette.muted)
            }
            HStack(spacing: 8) {
                Circle().fill(palette.accent).frame(width: 7, height: 7)
                Text(pair.0).help(pair.0)
                Image(systemName: "arrow.left.arrow.right").foregroundColor(palette.subtle)
                Circle().fill(palette.ok).frame(width: 7, height: 7)
                Text(pair.1).help(pair.1)
            }
            .lineLimit(1).font(.system(size: 12, weight: .medium)).foregroundColor(palette.muted)
            VStack(spacing: 9) {
                option(.delegation, enabled: $rules.delegate, title: t("分工执行", "Delegate work"),
                       detail: t("Antigravity 拆解需求，Codex 完成开发和测试。", "Antigravity breaks down the work. Codex implements and tests."))
                option(.discussion, enabled: $rules.discuss, title: t("对抗式讨论", "Challenge the plan"),
                       detail: t("复杂问题或你明确要求时，双方用反例检验方案，直至达成共识。",
                                 "For complex questions or on request, challenge assumptions and agree on a plan."))
            }
            if let editing {
                let delegate = editing == .delegation
                VStack(spacing: 8) {
                    HStack {
                        Text(delegate ? t("分工执行规则", "Delegation rules") : t("讨论规则", "Discussion rules"))
                            .font(.system(size: 12, weight: .semibold))
                        Spacer()
                        Button(t("恢复默认", "Restore default")) {
                            if delegate { rules.delegationText = WireRules.defaultDelegation }
                            else { rules.discussionText = WireRules.defaultDiscussion }
                        }.buttonStyle(.plain).foregroundColor(palette.accent)
                    }
                    TextEditor(text: delegate ? $rules.delegationText : $rules.discussionText)
                        .font(.system(size: 13)).lineSpacing(3).scrollContentBackground(.hidden)
                        .padding(8).frame(height: 130)
                        .background(RoundedRectangle(cornerRadius: 10).fill(palette.surfaceSoft))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(palette.borderStrong))
                        .accessibilityLabel(t("规则内容", "Rule text"))
                        .id(editing)
                }
            }
            let error = rules.validationError(language)
            Label(error ?? summary, systemImage: error == nil ? "info.circle" : "exclamationmark.circle")
                .font(.system(size: 12)).foregroundColor(error == nil ? palette.muted : palette.warn)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack(spacing: 10) {
                Text(t("规则独立保存在当前连线中，下一次思考时生效。", "These rules apply only to this wire, starting with the next model call."))
                    .font(.system(size: 11.5)).foregroundColor(palette.subtle)
                Spacer()
                Button(t("取消", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(saveTitle) { save(rules) }.keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent).disabled(error != nil)
            }
        }
        .padding(24).frame(width: 574).background(palette.surface)
        .foregroundColor(palette.text)
        .preferredColorScheme(palette.isDark ? .dark : .light)
    }

    private func option(_ mode: Mode, enabled: Binding<Bool>, title: String, detail: String) -> some View {
        let selected = enabled.wrappedValue
        let tint = mode == .delegation ? palette.accent : palette.purple
        return HStack(spacing: 10) {
            Button { enabled.wrappedValue.toggle() } label: {
                HStack(spacing: 11) {
                    Image(systemName: selected ? "checkmark.square.fill" : "square")
                        .font(.system(size: 17, weight: .medium)).foregroundColor(selected ? tint : palette.subtle)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(title).font(.system(size: 14, weight: .semibold))
                        Text(detail).font(.system(size: 12)).foregroundColor(palette.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(selected ? t("已选", "Selected") : t("未选", "Unselected"))
            Button {
                editing = editing == mode ? nil : mode
            } label: {
                Label(editing == mode ? t("收起", "Close") : t("编辑", "Edit"),
                      systemImage: editing == mode ? "chevron.up" : "pencil")
            }
            .controlSize(.small)
            .accessibilityLabel(title + " " + t("编辑", "Edit"))
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(selected ? tint.opacity(0.09) : palette.surfaceSoft))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(selected ? tint.opacity(0.65) : palette.borderStrong))
    }
}
