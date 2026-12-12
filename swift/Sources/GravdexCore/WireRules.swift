import Foundation

/// Stored on each wire. An absent value in an older bindings file means delegation only.
struct WireRules: Codable, Equatable {
    var delegate = true
    var discuss = false
    var delegationText = defaultDelegation
    var discussionText = defaultDiscussion

    static let defaultDelegation = """
    - Antigravity 澄清目标，拆分任务，说明允许修改的范围、约束和验收标准。将已获授权的源码修改、测试执行和 Git/PR 操作交给 Codex。
    - 使用 `codex_start_task` 派发，在后台运行 `"/Applications/Gravdex.app/Contents/MacOS/Gravdex" --wait <job_id>` 等待完成。不要用 `schedule` 轮询。
    - Codex 返回改动、验证结果和未解决的问题。Antigravity 对照验收标准独立复核，向用户说明结论和风险，并报告实际的 model、reasoning_effort、service_tier、thread_id。
    """

    static let defaultDiscussion = """
    - 仅当 Antigravity 判断问题复杂（例如有重大取舍、高风险或关键假设不确定），或用户明确要求讨论时，才邀请 Codex。简单问题由 Antigravity 直接处理。
    - 讨论只用 `codex_ask`。Antigravity 给出目标、约束、初步方案及最不确定的假设。Codex 独立提出最有力的反例、依据和替代方案。双方都要说明什么证据会改变自己的判断。
    - 不限回合。每轮只处理会影响决策的分歧，更新共识和剩余问题。没有新证据时，停止重复争辩，改用可验证的条件、可逆方案或最小验证计划。缺少关键授权或偏好时，只向用户询问决定性问题，得到答复后继续。
    - 由 Antigravity 汇总同一版方案，请 Codex 明确确认。双方认可后，向用户交付方案、取舍、风险和验收标准。未达成共识时如实标出分歧，不得假称一致。
    """

    var discussionOnly: Bool { discuss && !delegate }

    func validationError(_ language: AppLanguage) -> String? {
        if !delegate && !discuss {
            return GravdexL10n.text("请至少选择一种协作方式。", "Select at least one mode.", lang: language)
        }
        for text in [delegate ? delegationText : nil, discuss ? discussionText : nil].compactMap({ $0 }) {
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return GravdexL10n.text("已选规则的内容不能为空。", "Selected rules need instructions.", lang: language)
            }
            if text.contains("<!-- GRAVDEX:") || text.contains("\0") {
                return GravdexL10n.text("请移除 Gravdex 保留标记或空字符。", "Remove reserved Gravdex markers or null characters.", lang: language)
            }
        }
        return nil
    }

    func title(_ language: AppLanguage) -> String {
        if discussionOnly { return GravdexL10n.text("仅讨论", "Discuss only", lang: language) }
        return discuss ? GravdexL10n.text("讨论与执行", "Discuss & delegate", lang: language)
                       : GravdexL10n.text("分工执行", "Delegate", lang: language)
    }

    var markdown: String {
        var sections: [String] = []
        if discuss {
            sections.append(discussionOnly
                ? "**仅讨论**。Codex 只提供意见，不派发执行任务，不修改文件、运行测试或执行 Git/PR 操作。后续实施由 Antigravity 按用户授权处理。"
                : "**讨论与执行**。按下方条件决定是否先讨论。讨论中不得执行任务。需讨论时先达成共识，仅在用户已授权实施时另行派发。用户只要求讨论时，交付方案即止。")
            sections += ["#### 对抗式讨论", discussionText]
        }
        if delegate { sections += ["#### 分工执行", delegationText] }
        return sections.joined(separator: "\n\n")
    }

    static var discussionRestriction: String {
        GravdexL10n.text("该连线仅用于讨论。请用 codex_ask 交换意见，不要派发任务。",
                         "This wire is for discussion only. Use codex_ask instead of dispatching tasks.")
    }
}

struct WireProposal: Identifiable {
    let id = UUID()
    let agy: AgySession
    let codex: CodexThreadInfo
}

enum WireEditor: Identifiable {
    case connect(WireProposal)
    case edit(SessionBinding)

    var id: String {
        switch self {
        case .connect(let pair): return pair.id.uuidString
        case .edit(let wire): return wire.id
        }
    }

    var rules: WireRules {
        if case .edit(let wire) = self { return wire.rules }
        return WireRules()
    }
}
