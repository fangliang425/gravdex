// Gravdex — Per-Wire Codex Permission Modes & Interactive ServerRequest Approval Models

import Foundation

// MARK: - Per-Wire Permission Mode (Matches Official Codex App & App-Server v2)

enum CodexPermissionMode: String, Codable, CaseIterable, Equatable, Identifiable, Sendable {
    case ask = "ask"
    case autoReview = "auto_review"
    case fullAccess = "full_access"

    var id: String { rawValue }

    static let defaultMode: Self = .fullAccess

    init?(canonical raw: String?) {
        guard let clean = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !clean.isEmpty else {
            return nil
        }
        switch clean {
        case "ask", "user", "on-request", "request_approval":
            self = .ask
        case "auto_review", "auto-review", "auto", "guardian", "guardian_subagent":
            self = .autoReview
        case "full_access", "full-access", "full", "danger-full-access", "dangerfullaccess":
            self = .fullAccess
        default:
            return nil
        }
    }

    func title(lang: AppLanguage = GravdexL10n.current) -> String {
        switch self {
        case .ask:
            return GravdexL10n.text("请求批准", "Ask for approval", lang: lang)
        case .autoReview:
            return GravdexL10n.text("帮我批准", "Auto-approve", lang: lang)
        case .fullAccess:
            return GravdexL10n.text("完全访问权限", "Full access", lang: lang)
        }
    }

    func compactTitle(lang: AppLanguage = GravdexL10n.current) -> String {
        switch self {
        case .ask:
            return GravdexL10n.text("请求批准", "Ask", lang: lang)
        case .autoReview:
            return GravdexL10n.text("帮我批准", "Auto", lang: lang)
        case .fullAccess:
            return GravdexL10n.text("完全访问", "Full Access", lang: lang)
        }
    }

    func subtitle(lang: AppLanguage = GravdexL10n.current) -> String {
        switch self {
        case .ask:
            return GravdexL10n.text("编辑外部文件和使用互联网时始终询问", "Always ask before editing external files or accessing the internet", lang: lang)
        case .autoReview:
            return GravdexL10n.text("仅对检测到的风险操作请求批准", "Ask for approval only when risky actions are detected", lang: lang)
        case .fullAccess:
            return GravdexL10n.text("可不受限制地访问互联网和你电脑上的任何文件", "Unrestricted access to the internet and any file on your Mac", lang: lang)
        }
    }

    var symbolName: String {
        switch self {
        case .ask: return "shield.lefthalf.filled"
        case .autoReview: return "checkmark.shield.fill"
        case .fullAccess: return "exclamationmark.shield.fill"
        }
    }

    var isFullAccess: Bool { self == .fullAccess }

    /// Computes the true effective sandbox identifier recorded in jobs, telemetry, and MCP headers.
    /// Fail-closed: anything other than `"workspace-write"` is strictly `"read-only"`.
    func effectiveSandbox(for requestedSandbox: String) -> String {
        guard requestedSandbox == "workspace-write" else { return "read-only" }
        return self == .fullAccess ? "danger-full-access" : "workspace-write"
    }

    /// Computes exact Codex app-server v2 `turn/start` overrides.
    /// Fail-closed: read-only turns (`codex_ask`, discussion-only wires, read-only direct messages)
    /// and any non-`workspace-write` sandbox are strictly locked to `readOnly` + `never`.
    func turnStartOverrides(sandbox: String) -> (
        sandboxPolicy: [String: Any],
        approvalPolicy: String,
        approvalsReviewer: String?,
        effectiveSandbox: String
    ) {
        guard sandbox == "workspace-write" else {
            return (["type": "readOnly"], "never", nil, "read-only")
        }
        switch self {
        case .ask:
            return (["type": "workspaceWrite", "networkAccess": false], "on-request", "user", "workspace-write")
        case .autoReview:
            return (["type": "workspaceWrite", "networkAccess": false], "on-request", "auto_review", "workspace-write")
        case .fullAccess:
            return (["type": "dangerFullAccess"], "never", nil, "danger-full-access")
        }
    }
}

// MARK: - JSON-RPC Request ID (Int or String per Codex RequestId Schema)

enum RPCRequestID: Hashable, Sendable {
    case int(Int)
    case string(String)

    init?(_ raw: Any?) {
        guard let raw else { return nil }
        if let s = raw as? String {
            self = .string(s)
            return
        }
        if let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
            let d = num.doubleValue
            if d.isFinite && floor(d) == d, let i = Int(exactly: num) {
                self = .int(i)
                return
            }
        }
        return nil
    }

    var jsonValue: Any {
        switch self {
        case .int(let i): return i
        case .string(let s): return s
        }
    }

    var stableKey: String {
        switch self {
        case .int(let i): return "i:\(i)"
        case .string(let s): return "s:\(s)"
        }
    }
}

// MARK: - Interactive Approval Request & Decision Models

enum ApprovalKind: String, Codable, Equatable, Sendable {
    case commandExecution
    case fileChange
    case permissions
    case mcpElicitation
    case legacyExecCommand
    case legacyApplyPatch

    func badgeTitle(lang: AppLanguage = GravdexL10n.current) -> String {
        switch self {
        case .commandExecution, .legacyExecCommand:
            return GravdexL10n.text("命令执行审批", "Command Approval", lang: lang)
        case .fileChange, .legacyApplyPatch:
            return GravdexL10n.text("文件修改审批", "File Change Approval", lang: lang)
        case .permissions:
            return GravdexL10n.text("扩展权限审批", "Permission Approval", lang: lang)
        case .mcpElicitation:
            return GravdexL10n.text("MCP 工具审批", "MCP Approval", lang: lang)
        }
    }

    var symbolName: String {
        switch self {
        case .commandExecution, .legacyExecCommand: return "terminal.fill"
        case .fileChange, .legacyApplyPatch: return "doc.badge.gearshape.fill"
        case .permissions: return "lock.shield.fill"
        case .mcpElicitation: return "puzzlepiece.extension.fill"
        }
    }

    static func from(method: String) -> Self? {
        switch method {
        case "item/commandExecution/requestApproval": return .commandExecution
        case "item/fileChange/requestApproval": return .fileChange
        case "item/permissions/requestApproval": return .permissions
        case "mcpServer/elicitation/request": return .mcpElicitation
        case "execCommandApproval": return .legacyExecCommand
        case "applyPatchApproval": return .legacyApplyPatch
        default: return nil
        }
    }
}

enum ApprovalDecision: String, Equatable, Sendable {
    case accept
    case acceptForSession
    case decline
    case cancel
}

struct PendingApprovalRequest: Identifiable, Equatable, Sendable {
    let id: String
    let method: String
    let kind: ApprovalKind
    let threadId: String
    let turnId: String?
    let bindingId: String?
    let cwd: String
    let projectName: String
    let title: String
    let detail: String
    let reason: String?
    let secondaryDetail: String?
    let canAccept: Bool
    let canAcceptForSession: Bool
    let canCancelTurn: Bool
    let receivedAtTs: TimeInterval

    func summaryLine(lang: AppLanguage = GravdexL10n.current) -> String {
        let base = title.nonempty ?? kind.badgeTitle(lang: lang)
        return String(base.prefix(100))
    }

    func allows(_ decision: ApprovalDecision) -> Bool {
        switch decision {
        case .accept: return canAccept
        case .acceptForSession: return canAccept && canAcceptForSession
        case .decline: return true
        case .cancel: return canCancelTurn
        }
    }
}

/// Internal engine record holding process affinity and raw profile needed to
/// build an exact Codex app-server JSON-RPC response without exposing raw objects to SwiftUI.
final class PendingApprovalEntry: @unchecked Sendable {
    let id: String
    let rpcId: RPCRequestID
    let method: String
    let kind: ApprovalKind
    let process: Process
    let request: PendingApprovalRequest
    let requestedPermissionsProfile: [String: Any]?
    let elicitationIsForm: Bool

    init(
        id: String,
        rpcId: RPCRequestID,
        method: String,
        kind: ApprovalKind,
        process: Process,
        request: PendingApprovalRequest,
        requestedPermissionsProfile: [String: Any]? = nil,
        elicitationIsForm: Bool = false
    ) {
        self.id = id
        self.rpcId = rpcId
        self.method = method
        self.kind = kind
        self.process = process
        self.request = request
        self.requestedPermissionsProfile = requestedPermissionsProfile
        self.elicitationIsForm = elicitationIsForm
    }

    func responseResult(for decision: ApprovalDecision) -> [String: Any] {
        switch kind {
        case .commandExecution, .fileChange:
            switch decision {
            case .accept: return ["decision": "accept"]
            case .acceptForSession: return ["decision": "acceptForSession"]
            case .decline: return ["decision": "decline"]
            case .cancel: return ["decision": "cancel"]
            }
        case .permissions:
            switch decision {
            case .accept:
                return ["permissions": requestedPermissionsProfile ?? [:], "scope": "turn"]
            case .acceptForSession:
                return ["permissions": requestedPermissionsProfile ?? [:], "scope": "session"]
            case .decline, .cancel:
                return ["permissions": [:] as [String: Any], "scope": "turn"]
            }
        case .mcpElicitation:
            switch decision {
            case .accept, .acceptForSession:
                if elicitationIsForm {
                    return ["action": "accept", "content": [:] as [String: Any]]
                }
                return ["action": "accept"]
            case .decline:
                return ["action": "decline"]
            case .cancel:
                return ["action": "cancel"]
            }
        case .legacyExecCommand, .legacyApplyPatch:
            switch decision {
            case .accept: return ["decision": "approved"]
            case .acceptForSession: return ["decision": "approved_for_session"]
            case .decline: return ["decision": ["denied": ["rejection": "Denied by user"]]]
            case .cancel: return ["decision": "abort"]
            }
        }
    }

    static func parse(
        rpcId: RPCRequestID,
        method: String,
        params: [String: Any],
        process: Process,
        bindingId: String?,
        fallbackCwd: String
    ) -> PendingApprovalEntry? {
        guard let kind = ApprovalKind.from(method: method) else { return nil }
        let threadId = (params["threadId"] as? String ?? params["conversationId"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !threadId.isEmpty else { return nil }
        let turnId = (params["turnId"] as? String)?.nonempty
        let rawCwd = (params["cwd"] as? String)?.nonempty ?? fallbackCwd
        let safeCwd = GravdexFmt.redactSensitive(rawCwd)
        let shortSafeCwd = GravdexFmt.shortPath(safeCwd)
        let projectName = GravdexFmt.projectName(rawCwd)
        let reason = (params["reason"] as? String)?.nonempty.map { GravdexFmt.redactSensitive($0) }

        var title = ""
        var detail = ""
        var secondary: String? = nil
        var canAccept = true
        var canAcceptForSession = true
        var canCancelTurn = true
        var permissionsProfile: [String: Any]? = nil
        var elicitationIsForm = false

        switch kind {
        case .commandExecution:
            let cmd = (params["command"] as? String)?.nonempty.map { GravdexFmt.redactSensitive($0) }
            let netCtx = params["networkApprovalContext"] as? [String: Any]
            let netHost = (netCtx?["host"] as? String)?.nonempty.map { GravdexFmt.redactSensitive($0) }
            let netProto = (netCtx?["protocol"] as? String)?.nonempty.map { GravdexFmt.redactSensitive($0) }

            if let available = params["availableDecisions"] as? [Any] {
                let stringDecisions = Set(available.compactMap { $0 as? String })
                canAccept = stringDecisions.contains("accept")
                canAcceptForSession = stringDecisions.contains("acceptForSession")
                canCancelTurn = stringDecisions.contains("cancel")
            } else if netCtx != nil {
                // Managed network approvals may omit session-wide caching unless explicitly offered.
                canAcceptForSession = false
            }

            let extraParts = (params["additionalPermissions"] as? [String: Any]).map { describePermissionsProfile($0) } ?? []
            let extraSummary = extraParts.isEmpty ? nil : (GravdexL10n.text("附加权限：", "Additional permissions: ") + extraParts.joined(separator: " · "))

            if let netHost {
                let target = netProto.map { "\($0)://\(netHost)" } ?? netHost
                title = GravdexL10n.text("请求访问网络：\(target)", "Network request: \(target)")
                detail = cmd ?? target
                secondary = [extraSummary, shortSafeCwd.nonempty].compactMap { $0 }.joined(separator: " · ")
            } else if let cmd {
                title = String(cmd.prefix(80))
                detail = cmd
                secondary = [extraSummary, shortSafeCwd.nonempty].compactMap { $0 }.joined(separator: " · ")
            } else {
                title = GravdexL10n.text("请求执行终端命令", "Approve shell command")
                detail = extraSummary ?? shortSafeCwd
                secondary = extraSummary != nil ? shortSafeCwd.nonempty : nil
            }

        case .fileChange:
            let grantRoot = (params["grantRoot"] as? String)?.nonempty.map { GravdexFmt.redactSensitive($0) }
            if let grantRoot {
                title = GravdexL10n.text("请求修改目录：\(GravdexFmt.shortPath(grantRoot))", "Write access: \(GravdexFmt.shortPath(grantRoot))")
                detail = grantRoot
            } else {
                title = GravdexL10n.text("请求修改工作区外文件", "Approve file changes")
                detail = shortSafeCwd
            }

        case .permissions:
            let profile = params["permissions"] as? [String: Any] ?? [:]
            permissionsProfile = sanitizeGrantedPermissions(profile)
            let parts = describePermissionsProfile(profile)
            title = parts.first ?? GravdexL10n.text("请求扩展沙箱权限", "Additional sandbox permissions")
            detail = parts.isEmpty ? shortSafeCwd : parts.joined(separator: "\n")
            secondary = shortSafeCwd.nonempty
            canCancelTurn = false

        case .mcpElicitation:
            let server = (params["serverName"] as? String)?.nonempty.map { GravdexFmt.redactSensitive($0) } ?? "MCP"
            let rawMode = (params["mode"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let mode = rawMode.lowercased()
            let isStandardForm = (mode == "form")
            elicitationIsForm = isStandardForm
            let msg = (params["message"] as? String)?.nonempty.map { GravdexFmt.redactSensitive($0) }
            let url = (params["url"] as? String)?.nonempty.map { GravdexFmt.redactSensitive($0) }
            let reqSchema = params["requestedSchema"] as? [String: Any]
            let requiredFields = reqSchema?["required"] as? [String] ?? []
            let schemaProps = reqSchema?["properties"] as? [String: Any] ?? [:]

            // Fail-closed: only accept empty-schema standard "form" confirmations in one click.
            // Forms with input fields, URL out-of-band flows, and OpenAI custom/verification modes
            // require interactive UI input not collected by Gravdex's banner.
            canAccept = isStandardForm && requiredFields.isEmpty && schemaProps.isEmpty
            canAcceptForSession = false
            title = GravdexL10n.text("MCP 服务「\(server)」请求确认", "MCP server \"\(server)\" requests confirmation")
            detail = [msg, url].compactMap { $0 }.joined(separator: "\n")
            if detail.isEmpty { detail = server }
            if !canAccept {
                if isStandardForm {
                    let fields = !requiredFields.isEmpty ? requiredFields : schemaProps.keys.sorted()
                    let fieldList = fields.prefix(6).joined(separator: ", ")
                    secondary = GravdexL10n.text(
                        "该请求需要填写自定义表单字段（\(fieldList)），请在 Codex 客户端处理或在此拒绝。",
                        "Requires form input (\(fieldList)); decline here or handle in Codex."
                    )
                } else if mode == "url" {
                    secondary = GravdexL10n.text(
                        "该请求需要打开外部链接完成验证，请在 Codex 客户端处理或在此拒绝。",
                        "Requires out-of-band URL verification; decline here or handle in Codex."
                    )
                } else {
                    let modeLabel = rawMode.isEmpty ? "unknown" : GravdexFmt.redactSensitive(rawMode)
                    secondary = GravdexL10n.text(
                        "该请求使用交互模式「\(modeLabel)」，暂不支持一键放行，请在 Codex 客户端处理或在此拒绝。",
                        "Uses interactive mode \"\(modeLabel)\" not supported for one-click accept; decline here or handle in Codex."
                    )
                }
            }

        case .legacyExecCommand:
            let argv = (params["command"] as? [String] ?? []).map { GravdexFmt.redactSensitive($0) }
            let cmd = argv.joined(separator: " ")
            title = cmd.nonempty.map { String($0.prefix(80)) } ?? GravdexL10n.text("请求执行命令", "Approve command")
            detail = cmd.nonempty ?? shortSafeCwd
            secondary = shortSafeCwd.nonempty

        case .legacyApplyPatch:
            let grantRoot = (params["grantRoot"] as? String)?.nonempty.map { GravdexFmt.redactSensitive($0) }
            let changes = params["fileChanges"] as? [String: Any] ?? [:]
            let sortedKeys = changes.keys.sorted()
            var paths = sortedKeys.prefix(5).map { GravdexFmt.shortPath(GravdexFmt.redactSensitive($0)) }
            if sortedKeys.count > 5 {
                paths.append(GravdexL10n.text("另 \(sortedKeys.count - 5) 个文件", "+\(sortedKeys.count - 5) more files"))
            }
            title = grantRoot.map { GravdexL10n.text("请求修改目录：\(GravdexFmt.shortPath($0))", "Write access: \(GravdexFmt.shortPath($0))") }
                ?? GravdexL10n.text("请求应用补丁（\(changes.count) 个文件）", "Apply patch (\(changes.count) file\(changes.count == 1 ? "" : "s"))")
            detail = paths.isEmpty ? (grantRoot ?? shortSafeCwd) : paths.joined(separator: "\n")
        }

        let uniqueId = "apr-\(rpcId.stableKey)-\(UUID().uuidString.prefix(8).lowercased())"
        let req = PendingApprovalRequest(
            id: uniqueId,
            method: method,
            kind: kind,
            threadId: threadId,
            turnId: turnId,
            bindingId: bindingId,
            cwd: safeCwd,
            projectName: projectName,
            title: title,
            detail: detail,
            reason: reason,
            secondaryDetail: secondary?.nonempty,
            canAccept: canAccept,
            canAcceptForSession: canAcceptForSession,
            canCancelTurn: canCancelTurn,
            receivedAtTs: Date().timeIntervalSince1970
        )
        return PendingApprovalEntry(
            id: uniqueId,
            rpcId: rpcId,
            method: method,
            kind: kind,
            process: process,
            request: req,
            requestedPermissionsProfile: permissionsProfile,
            elicitationIsForm: elicitationIsForm
        )
    }

    private static func describePermissionsProfile(_ profile: [String: Any]) -> [String] {
        var parts: [String] = []
        if let net = profile["network"] as? [String: Any], net["enabled"] as? Bool == true {
            parts.append(GravdexL10n.text("网络访问 (network)", "Network access"))
        }
        if let fs = profile["fileSystem"] as? [String: Any] {
            if let writes = fs["write"] as? [String], !writes.isEmpty {
                parts.append(GravdexL10n.text("写入: ", "Write: ") + writes.map { GravdexFmt.shortPath(GravdexFmt.redactSensitive($0)) }.joined(separator: ", "))
            }
            if let reads = fs["read"] as? [String], !reads.isEmpty {
                parts.append(GravdexL10n.text("读取: ", "Read: ") + reads.map { GravdexFmt.shortPath(GravdexFmt.redactSensitive($0)) }.joined(separator: ", "))
            }
            if let entries = fs["entries"] as? [[String: Any]], !entries.isEmpty {
                var labels = entries.prefix(4).compactMap { entry -> String? in
                    let mode = (entry["access"] as? String) ?? "access"
                    let pathObj = entry["path"] as? [String: Any]
                    let target = (pathObj?["path"] as? String)
                        ?? (pathObj?["pattern"] as? String)
                        ?? (pathObj?["value"] as? String)
                        ?? ((pathObj?["value"] as? [String: Any])?["kind"] as? String)
                    guard let target else { return nil }
                    return "\(mode): \(GravdexFmt.shortPath(GravdexFmt.redactSensitive(target)))"
                }
                if entries.count > 4 {
                    labels.append(GravdexL10n.text("另 \(entries.count - 4) 项", "+\(entries.count - 4) more"))
                }
                if !labels.isEmpty {
                    parts.append(labels.joined(separator: " · "))
                }
            }
        }
        return parts
    }

    /// Keep only schema-defined GrantedPermissionProfile keys (`fileSystem`, `network`).
    static func sanitizeGrantedPermissions(_ raw: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        if let fs = raw["fileSystem"] { out["fileSystem"] = fs }
        if let net = raw["network"] { out["network"] = net }
        return out
    }
}
