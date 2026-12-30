import AppKit
import Combine
import Foundation
import SwiftUI
import Testing
@testable import GravdexCore

@Suite struct PermissionApprovalTests {
    private func waitUntil(timeout: TimeInterval = 5, _ condition: () throws -> Bool) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while try !condition() {
            try #require(ProcessInfo.processInfo.systemUptime < deadline)
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    private func makeStore(in dir: URL, language: AppLanguage = .zh) -> BindingStore {
        BindingStore(
            bindingsURL: dir.appendingPathComponent("bindings"),
            agySessionsURL: dir.appendingPathComponent("sessions"),
            runtimeCtxURL: dir.appendingPathComponent("receipts"),
            projectsDir: dir,
            databaseURL: dir.appendingPathComponent("db"),
            annotationsDir: dir.appendingPathComponent("notes"),
            languageProvider: { language }
        )
    }

    private func makeEngine(
        in dir: URL,
        store: BindingStore,
        exe: URL? = nil,
        interactiveApprovalsEnabled: Bool = true
    ) -> CodexEngine {
        CodexEngine(
            jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs")),
            telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("stats")),
            bindingStore: store,
            quotaURL: dir.appendingPathComponent("q"),
            configURL: dir.appendingPathComponent("defaults"),
            binaryLookup: { exe?.path },
            agyBinaryLookup: { nil },
            interactiveApprovalsEnabled: interactiveApprovalsEnabled
        )
    }

    @Test func permissionModesPolicyClampAndApprovalProtocolMatrix() throws {
        #expect(CodexPermissionMode.defaultMode == .fullAccess)
        #expect(CodexPermissionMode(canonical: "ask") == .ask)
        #expect(CodexPermissionMode(canonical: "auto_review") == .autoReview)
        #expect(CodexPermissionMode(canonical: "full_access") == .fullAccess)
        #expect(CodexPermissionMode(canonical: "unknown") == nil)

        // Write turns follow the chosen wire permission mode and report true effective_sandbox.
        let ask = CodexPermissionMode.ask.turnStartOverrides(sandbox: "workspace-write")
        #expect(ask.sandboxPolicy["type"] as? String == "workspaceWrite")
        #expect(ask.sandboxPolicy["networkAccess"] as? Bool == false)
        #expect(ask.approvalPolicy == "on-request")
        #expect(ask.approvalsReviewer == "user")
        #expect(ask.effectiveSandbox == "workspace-write")

        let auto = CodexPermissionMode.autoReview.turnStartOverrides(sandbox: "workspace-write")
        #expect(auto.sandboxPolicy["type"] as? String == "workspaceWrite")
        #expect(auto.sandboxPolicy["networkAccess"] as? Bool == false)
        #expect(auto.approvalPolicy == "on-request")
        #expect(auto.approvalsReviewer == "auto_review")
        #expect(auto.effectiveSandbox == "workspace-write")

        let full = CodexPermissionMode.fullAccess.turnStartOverrides(sandbox: "workspace-write")
        #expect(full.sandboxPolicy["type"] as? String == "dangerFullAccess")
        #expect(full.approvalPolicy == "never")
        #expect(full.approvalsReviewer == nil)
        #expect(full.effectiveSandbox == "danger-full-access")

        // Fail-closed: read-only turns and unrecognized sandboxes ALWAYS lock to readOnly + never.
        for mode in CodexPermissionMode.allCases {
            for sb in ["read-only", "other", ""] {
                let ro = mode.turnStartOverrides(sandbox: sb)
                #expect(ro.sandboxPolicy["type"] as? String == "readOnly")
                #expect(ro.approvalPolicy == "never")
                #expect(ro.approvalsReviewer == nil)
                #expect(ro.effectiveSandbox == "read-only")
            }
        }

        // Workspace policy allow_sandbox clamps fullAccess down to ask when danger-full-access is omitted.
        let wsOnlyPolicy = WorkspacePolicy(allow_sandbox: ["read-only", "workspace-write"])
        let clamped = try PolicyEngine.apply(policy: wsOnlyPolicy, model: nil, effort: nil, sandbox: "workspace-write", threadId: "t", permissionMode: .fullAccess)
        #expect(clamped.permissionMode == .ask && clamped.effectiveSandbox == "workspace-write")

        let fullAllowedPolicy = WorkspacePolicy(allow_sandbox: ["read-only", "workspace-write", "danger-full-access"])
        let fullAllowed = try PolicyEngine.apply(policy: fullAllowedPolicy, model: nil, effort: nil, sandbox: "workspace-write", threadId: "t", permissionMode: .fullAccess)
        #expect(fullAllowed.permissionMode == .fullAccess && fullAllowed.effectiveSandbox == "danger-full-access")

        let roOnlyPolicy = WorkspacePolicy(allow_sandbox: ["read-only"])
        #expect(throws: Error.self) {
            _ = try PolicyEngine.apply(policy: roOnlyPolicy, model: nil, effort: nil, sandbox: "workspace-write", threadId: "t", permissionMode: .fullAccess)
        }

        // RequestId parses both Int and String while rejecting booleans and non-integers.
        #expect(RPCRequestID(42) == .int(42))
        #expect(RPCRequestID("req-1") == .string("req-1"))
        #expect(RPCRequestID(true) == nil)
        #expect(RPCRequestID(false) == nil)
        #expect(RPCRequestID(3.14) == nil)

        // Direct unit matrix for PendingApprovalEntry.parse + responseResult + allows across all 6 methods.
        let dummyProc = Process()

        // 1. commandExecution: availableDecisions, networkApprovalContext, additionalPermissions & redaction.
        let cmdEntry = try #require(PendingApprovalEntry.parse(
            rpcId: .string("c1"),
            method: "item/commandExecution/requestApproval",
            params: [
                "threadId": "t",
                "command": "curl -H 'Bearer sk-cmdsecret1234567890' https://api.example.com",
                "cwd": "/tmp/sk-cwdsecret1234567890/repo",
                "reason": "Token sk-reasonsecret1234567890 needed",
                "networkApprovalContext": ["host": "sk-hostsecret1234567890.example.com", "protocol": "https"],
                "availableDecisions": ["accept", "decline"],
                "additionalPermissions": ["network": ["enabled": true]],
            ],
            process: dummyProc,
            bindingId: "w",
            fallbackCwd: "/tmp"
        ))
        #expect(cmdEntry.request.canAccept == true)
        #expect(cmdEntry.request.canAcceptForSession == false)
        #expect(cmdEntry.request.canCancelTurn == false)
        #expect(cmdEntry.request.allows(.accept) == true && cmdEntry.request.allows(.decline) == true)
        #expect(cmdEntry.request.allows(.acceptForSession) == false && cmdEntry.request.allows(.cancel) == false)
        #expect(!cmdEntry.request.detail.contains("sk-cmdsecret1234567890"))
        #expect(cmdEntry.request.detail.contains("curl"))
        #expect(!(cmdEntry.request.reason ?? "").contains("sk-reasonsecret1234567890"))
        #expect(!cmdEntry.request.cwd.contains("sk-cwdsecret1234567890"))
        #expect(!cmdEntry.request.title.contains("sk-hostsecret1234567890"))
        #expect((cmdEntry.request.secondaryDetail ?? "").contains("network") || (cmdEntry.request.secondaryDetail ?? "").contains("Network"))
        #expect(cmdEntry.responseResult(for: .accept)["decision"] as? String == "accept")
        #expect(cmdEntry.responseResult(for: .acceptForSession)["decision"] as? String == "acceptForSession")
        #expect(cmdEntry.responseResult(for: .decline)["decision"] as? String == "decline")
        #expect(cmdEntry.responseResult(for: .cancel)["decision"] as? String == "cancel")

        // 2. fileChange: with and without grantRoot.
        let fcNoRoot = try #require(PendingApprovalEntry.parse(
            rpcId: .int(2),
            method: "item/fileChange/requestApproval",
            params: ["threadId": "t"],
            process: dummyProc,
            bindingId: "w",
            fallbackCwd: "/tmp/proj"
        ))
        #expect(fcNoRoot.request.detail.contains("/tmp/proj"))
        #expect(fcNoRoot.responseResult(for: .accept)["decision"] as? String == "accept")
        #expect(fcNoRoot.responseResult(for: .acceptForSession)["decision"] as? String == "acceptForSession")
        #expect(fcNoRoot.responseResult(for: .cancel)["decision"] as? String == "cancel")

        // 3. permissions: entries (>4 truncation indicator), special string/object paths, unknown-key stripping.
        let entriesList: [[String: Any]] = [
            ["access": "read", "path": ["type": "path", "path": "/tmp/a"]],
            ["access": "write", "path": ["type": "glob_pattern", "pattern": "*.swift"]],
            ["access": "read", "path": ["type": "special", "value": "tmpdir"]],
            ["access": "read", "path": ["type": "special", "value": ["kind": "project_roots"]]],
            ["access": "write", "path": ["type": "path", "path": "/tmp/fifth"]],
        ]
        let permEntry = try #require(PendingApprovalEntry.parse(
            rpcId: .int(3),
            method: "item/permissions/requestApproval",
            params: [
                "threadId": "t",
                "permissions": [
                    "network": ["enabled": true],
                    "fileSystem": ["read": ["/tmp/r"], "write": ["/tmp/w"], "entries": entriesList],
                    "unknownExtraKey": ["should": "be-stripped"],
                ],
            ],
            process: dummyProc,
            bindingId: "w",
            fallbackCwd: "/tmp"
        ))
        #expect(permEntry.request.canCancelTurn == false && permEntry.request.allows(.cancel) == false)
        #expect(permEntry.request.detail.contains("tmpdir") && permEntry.request.detail.contains("project_roots"))
        #expect(permEntry.request.detail.contains("+1") || permEntry.request.detail.contains("另 1"))
        let permSession = permEntry.responseResult(for: .acceptForSession)
        #expect(permSession["scope"] as? String == "session")
        let grantedProfile = try #require(permSession["permissions"] as? [String: Any])
        #expect(grantedProfile["unknownExtraKey"] == nil)
        #expect(((grantedProfile["fileSystem"] as? [String: Any])?["write"] as? [String]) == ["/tmp/w"])
        let permDecline = permEntry.responseResult(for: .decline)
        #expect(permDecline["scope"] as? String == "turn")
        #expect((permDecline["permissions"] as? [String: Any])?.isEmpty == true)

        // 4. mcpElicitation: fail-closed matrix across empty form, form with fields, url, and openai modes.
        let mcpEmptyForm = try #require(PendingApprovalEntry.parse(
            rpcId: .string("m1"),
            method: "mcpServer/elicitation/request",
            params: [
                "threadId": "t", "serverName": "github", "mode": "form",
                "message": "Confirm tool execution",
                "requestedSchema": ["type": "object", "properties": [:] as [String: Any]],
            ],
            process: dummyProc, bindingId: "w", fallbackCwd: "/tmp"
        ))
        #expect(mcpEmptyForm.request.canAccept == true && mcpEmptyForm.request.canAcceptForSession == false)
        let mcpEmptyAccept = mcpEmptyForm.responseResult(for: .accept)
        #expect(mcpEmptyAccept["action"] as? String == "accept")
        #expect((mcpEmptyAccept["content"] as? [String: Any])?.isEmpty == true)
        #expect(mcpEmptyForm.responseResult(for: .decline)["action"] as? String == "decline")
        #expect(mcpEmptyForm.responseResult(for: .cancel)["action"] as? String == "cancel")

        for (modeName, extra) in [
            ("form", ["requestedSchema": ["type": "object", "properties": ["token": ["type": "string"]], "required": ["token"]]] as [String: Any]),
            ("form", ["requestedSchema": ["type": "object", "properties": ["note": ["type": "string"]]]] as [String: Any]),
            ("url", ["url": "https://example.com/auth", "elicitationId": "e1"] as [String: Any]),
            ("openai/form", ["requestedSchema": [:]] as [String: Any]),
            ("openai/userVerification", [:] as [String: Any]),
        ] {
            var p: [String: Any] = ["threadId": "t", "serverName": "srv", "mode": modeName, "message": "Prompt"]
            p.merge(extra) { _, new in new }
            let entry = try #require(PendingApprovalEntry.parse(
                rpcId: .string("m-\(modeName)"),
                method: "mcpServer/elicitation/request",
                params: p,
                process: dummyProc, bindingId: "w", fallbackCwd: "/tmp"
            ))
            #expect(entry.request.canAccept == false && entry.request.allows(.accept) == false)
            #expect(entry.request.allows(.decline) == true)
            #expect(entry.request.secondaryDetail != nil)
        }

        // 5. Legacy v1 execCommandApproval & applyPatchApproval (conversationId fallback + ReviewDecision::Denied object).
        let legacyExec = try #require(PendingApprovalEntry.parse(
            rpcId: .int(5),
            method: "execCommandApproval",
            params: ["conversationId": "t-legacy", "command": ["echo", "sk-legacysecret1234567890"]],
            process: dummyProc, bindingId: "w", fallbackCwd: "/tmp"
        ))
        #expect(legacyExec.request.threadId == "t-legacy")
        #expect(!legacyExec.request.detail.contains("sk-legacysecret1234567890"))
        #expect(legacyExec.responseResult(for: .accept)["decision"] as? String == "approved")
        #expect(legacyExec.responseResult(for: .acceptForSession)["decision"] as? String == "approved_for_session")
        let legacyDenied = try #require((legacyExec.responseResult(for: .decline)["decision"] as? [String: Any])?["denied"] as? [String: Any])
        #expect((legacyDenied["rejection"] as? String)?.isEmpty == false)
        #expect(legacyExec.responseResult(for: .cancel)["decision"] as? String == "abort")

        let legacyPatch = try #require(PendingApprovalEntry.parse(
            rpcId: .int(6),
            method: "applyPatchApproval",
            params: [
                "conversationId": "t-legacy",
                "fileChanges": [
                    "/tmp/a.swift": [:], "/tmp/b.swift": [:], "/tmp/c.swift": [:],
                    "/tmp/d.swift": [:], "/tmp/e.swift": [:], "/tmp/sk-pathsecret1234567890.swift": [:],
                ],
            ],
            process: dummyProc, bindingId: "w", fallbackCwd: "/tmp"
        ))
        #expect(!legacyPatch.request.detail.contains("sk-pathsecret1234567890"))
        #expect(legacyPatch.request.detail.contains("+1") || legacyPatch.request.detail.contains("另 1"))
        #expect(legacyPatch.responseResult(for: .accept)["decision"] as? String == "approved")
    }

    @Test func permissionHotSwapColdReloadsFromDiskAndKeepsHooksWireAccessAndInlineCardsSeamless() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let exe = dir.appendingPathComponent("codex-hotswap-stub")
        let stub = #"""
        #!/usr/bin/python3
        import json, pathlib, sys
        root = pathlib.Path(__file__).parent
        for raw in sys.stdin:
            req = json.loads(raw)
            if "method" not in req or "id" not in req:
                continue
            m = req["method"]
            if m == "account/read":
                res = {"account": {"type": "chatgpt"}}
            elif m in ("thread/resume", "thread/start"):
                res = {"thread": {"id": "t", "cwd": str(root)}}
            elif m == "turn/start":
                tid = "turn-" + str(req["id"])
                print(json.dumps({"id": req["id"], "result": {"turn": {"id": tid}}}), flush=True)
                print(json.dumps({"method": "item/completed", "params": {"threadId": "t", "turnId": tid, "item": {"type": "agentMessage", "phase": "final_answer", "text": "seamless-ok"}}}), flush=True)
                print(json.dumps({"method": "turn/completed", "params": {"threadId": "t", "turn": {"id": tid, "status": "completed"}}}), flush=True)
                continue
            else:
                res = {}
            print(json.dumps({"id": req["id"], "result": res}), flush=True)
        """#
        try Data(stub.utf8).write(to: exe)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)

        let store = makeStore(in: dir)
        let engine = makeEngine(in: dir, store: store, exe: exe)
        defer { engine.shutdown() }

        let wire = try store.upsertBinding(
            agyId: "a", agyTitle: "A", codexId: "t", codexTitle: "T",
            cwd: dir.path, model: "gpt-6.3-astra", effort: "high", serviceTier: "default"
        )
        #expect(wire.permissionMode == .fullAccess)
        let initialInstructions = try store.changedInstructions(conversation: "a", cwd: dir.path)
        #expect(initialInstructions != nil)

        // Legacy binding.json without permission_mode (and with an invalid value) must decode cleanly to fullAccess.
        let legacyJSON = Data(#"{"id":"legacy-1","agy_conversation_id":"a","agy_title":"A","codex_thread_id":"t","codex_title":"T","cwd":"/tmp","enabled":true}"#.utf8)
        let decodedLegacy = try JSONDecoder().decode(SessionBinding.self, from: legacyJSON)
        #expect(decodedLegacy.permission_mode == nil && decodedLegacy.permissionMode == .fullAccess)
        let invalidJSON = Data(#"{"id":"legacy-2","agy_conversation_id":"a","agy_title":"A","codex_thread_id":"t","codex_title":"T","cwd":"/tmp","permission_mode":"bogus","enabled":true}"#.utf8)
        let decodedInvalid = try JSONDecoder().decode(SessionBinding.self, from: invalidJSON)
        #expect(decodedInvalid.permissionMode == .fullAccess)

        // Switch through all 3 modes: verify COLD reload from disk with a brand-new BindingStore AND direct JSON decode.
        for mode in [CodexPermissionMode.ask, .autoReview, .fullAccess] {
            let (updated, _) = try store.updateBindingConfig(
                id: wire.id, model: wire.model, effort: wire.reasoning_effort,
                serviceTier: wire.service_tier, permissionMode: mode
            )
            #expect(updated.permissionMode == mode)

            // Cold reload via fresh BindingStore (no warm cache) + direct gravdex/<wire.id>/binding.json decode.
            let freshStore = makeStore(in: dir)
            let coldLoaded = try #require(freshStore.loadDocument().bindings.first(where: { $0.id == wire.id }))
            #expect(coldLoaded.permission_mode == mode.rawValue && coldLoaded.permissionMode == mode)
            let rawBindingURL = dir.appendingPathComponent("gravdex/\(wire.id)/binding.json")
            let rawDecoded = try JSONDecoder().decode(SessionBinding.self, from: Data(contentsOf: rawBindingURL))
            #expect(rawDecoded.permission_mode == mode.rawValue && rawDecoded.permissionMode == mode)

            #expect(try store.changedInstructions(conversation: "a", cwd: dir.path) == nil)
        }

        // Updating model/effort/tier with permissionMode == nil preserves saved permission_mode across cold reload.
        _ = try store.updateBindingConfig(id: wire.id, model: wire.model, effort: wire.reasoning_effort, serviceTier: wire.service_tier, permissionMode: .autoReview)
        let (preserved, _) = try store.updateBindingConfig(id: wire.id, model: "gpt-6.2-sol", effort: "low", serviceTier: "priority")
        #expect(preserved.permissionMode == .autoReview)
        #expect(makeStore(in: dir).loadDocument().bindings.first(where: { $0.id == wire.id })?.permissionMode == .autoReview)

        // PreToolUse mints a wire_proof -> hot-swap permissionMode BEFORE MCP call -> WireAccess.verified + InlineCards MUST still succeed!
        let hook = CLISubcommands.handlePreToolAutoWire(
            payload: [
                "conversationId": "a",
                "cwd": dir.path,
                "toolCall": ["name": "mcp_codex_codex_ask", "args": ["prompt": "verify-hotswap"]],
            ],
            store: store
        )
        #expect(hook["decision"] as? String == "allow")
        let signedArgs = try #require(hook["overwrite"] as? [String: Any])

        _ = try store.updateBindingConfig(id: wire.id, model: preserved.model, effort: preserved.reasoning_effort, serviceTier: preserved.service_tier, permissionMode: .ask)
        let workers = DispatchGroup()
        let cards = InlineCards(engine: engine, workers: workers)
        let rpcReq: [String: Any] = [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": "codex_ask", "arguments": signedArgs],
        ]
        let rpcReply = try #require(MCPDispatcher.process(data: JSONSerialization.data(withJSONObject: rpcReq), engine: engine, cards: cards) as? [String: Any])
        let rpcResult = try #require(rpcReply["result"] as? [String: Any])
        #expect(rpcResult["isError"] as? Bool == false)
        workers.wait()
    }

    @Test func interactiveApprovalsAutoReviewTimeoutPauseCancellationAndQueuedTurns() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let exe = dir.appendingPathComponent("codex-approval-stub")
        let turnsLog = dir.appendingPathComponent("turns.jsonl")
        let repliesLog = dir.appendingPathComponent("approval-replies.jsonl")
        let resolveBarrier = dir.appendingPathComponent("trigger-server-resolve")
        let program = #"""
        #!/usr/bin/python3
        import json, pathlib, sys, time
        root = pathlib.Path(__file__).parent
        def emit(obj):
            print(json.dumps(obj), flush=True)
        def read_reply(expected_id):
            for raw in sys.stdin:
                msg = json.loads(raw)
                if msg.get("id") == expected_id and "method" not in msg:
                    with (root / "approval-replies.jsonl").open("a") as f:
                        print(json.dumps(msg), file=f)
                    return msg
                if msg.get("method") == "turn/interrupt":
                    emit({"id": msg["id"], "result": {}})
            return None

        for raw in sys.stdin:
            req = json.loads(raw)
            if "method" not in req or "id" not in req:
                continue
            method = req["method"]
            result = {}
            if method == "account/read":
                result = {"account": {"type": "chatgpt"}}
            elif method in ("thread/resume", "thread/start"):
                result = {"thread": {"id": "t", "cwd": str(root)}}
            elif method == "turn/start":
                params = req["params"]
                with (root / "turns.jsonl").open("a") as f:
                    print(json.dumps(params), file=f)
                prompt = params["input"][0]["text"]
                turn_id = "turn-" + str(req["id"])
                emit({"id": req["id"], "result": {"turn": {"id": turn_id}}})

                if prompt == "cmd-and-permissions":
                    # 1. Command execution approval (string RequestId + secret in command + explicit availableDecisions).
                    emit({
                        "id": "srv-cmd-1",
                        "method": "item/commandExecution/requestApproval",
                        "params": {
                            "threadId": "t",
                            "turnId": turn_id,
                            "itemId": "item-1",
                            "command": "curl -H 'Authorization: Bearer sk-secret1234567890abcdef' https://api.example.com",
                            "cwd": str(root),
                            "reason": "Need network access",
                            "networkApprovalContext": {"host": "api.example.com", "protocol": "https"},
                            "availableDecisions": ["accept", "acceptForSession", "decline", "cancel"],
                            "startedAtMs": 1700000000000,
                        },
                    })
                    _ = read_reply("srv-cmd-1")

                    # 2. Additional permissions approval (int RequestId).
                    emit({
                        "id": 902,
                        "method": "item/permissions/requestApproval",
                        "params": {
                            "threadId": "t",
                            "turnId": turn_id,
                            "itemId": "item-2",
                            "cwd": str(root),
                            "reason": "Need write outside workspace",
                            "permissions": {
                                "network": {"enabled": True},
                                "fileSystem": {"write": ["/tmp/out"]},
                            },
                            "startedAtMs": 1700000000001,
                        },
                    })
                    _ = read_reply(902)

                    # 3. File change approval (decline).
                    emit({
                        "id": 903,
                        "method": "item/fileChange/requestApproval",
                        "params": {
                            "threadId": "t",
                            "turnId": turn_id,
                            "itemId": "item-3",
                            "grantRoot": "/etc/hosts",
                            "reason": "Edit external file",
                            "startedAtMs": 1700000000002,
                        },
                    })
                    _ = read_reply(903)

                    # 4. MCP elicitation empty-schema form approval (accept with content={}).
                    emit({
                        "id": "srv-mcp-4",
                        "method": "mcpServer/elicitation/request",
                        "params": {
                            "threadId": "t",
                            "turnId": turn_id,
                            "serverName": "github",
                            "mode": "form",
                            "message": "Confirm tool execution",
                            "requestedSchema": {"type": "object", "properties": {}},
                        },
                    })
                    _ = read_reply("srv-mcp-4")

                    # 5. Unowned thread approval request MUST receive -32601 and never queue.
                    emit({
                        "id": 998,
                        "method": "item/commandExecution/requestApproval",
                        "params": {"threadId": "foreign-thread", "command": "whoami"},
                    })
                    _ = read_reply(998)

                    # 6. Unsupported ServerRequest MUST receive -32601 cleanly.
                    emit({"id": 999, "method": "attestation/generate", "params": {}})
                    _ = read_reply(999)

                    emit({"method": "item/completed", "params": {"threadId": "t", "turnId": turn_id, "item": {"type": "agentMessage", "phase": "final_answer", "text": "approved-flow-done"}}})
                    emit({"method": "turn/completed", "params": {"threadId": "t", "turn": {"id": turn_id, "status": "completed"}}})

                elif prompt == "auto-review-and-server-resolve":
                    emit({"method": "item/autoApprovalReview/started", "params": {"threadId": "t", "turnId": turn_id, "reviewId": "rev-1", "startedAtMs": 1, "action": {"type": "command"}, "review": {"status": "inProgress"}}})
                    emit({"method": "autoApprovalReview/strictReviewRequired", "params": {"threadId": "t", "turnId": turn_id, "startedAtMs": 2}})
                    emit({"method": "item/autoApprovalReview/completed", "params": {"threadId": "t", "turnId": turn_id, "reviewId": "rev-1", "startedAtMs": 1, "completedAtMs": 3, "decisionSource": "agent", "action": {"type": "command"}, "review": {"status": "approved"}}})
                    # Deterministic file-barrier test for serverRequest/resolved BEFORE turn/completed.
                    emit({
                        "id": "srv-stale-1",
                        "method": "item/fileChange/requestApproval",
                        "params": {"threadId": "t", "turnId": turn_id, "itemId": "item-s", "reason": "transient", "startedAtMs": 1},
                    })
                    while not (root / "trigger-server-resolve").exists():
                        time.sleep(0.01)
                    emit({"method": "serverRequest/resolved", "params": {"threadId": "t", "requestId": "srv-stale-1"}})
                    while not (root / "finish-server-resolve").exists():
                        time.sleep(0.01)
                    emit({"method": "item/completed", "params": {"threadId": "t", "turnId": turn_id, "item": {"type": "agentMessage", "phase": "final_answer", "text": "auto-review-done"}}})
                    emit({"method": "turn/completed", "params": {"threadId": "t", "turn": {"id": turn_id, "status": "completed"}}})

                elif prompt == "slow-approval-no-timeout":
                    emit({
                        "id": 910,
                        "method": "item/commandExecution/requestApproval",
                        "params": {"threadId": "t", "turnId": turn_id, "itemId": "item-slow", "command": "echo hi", "cwd": str(root), "startedAtMs": 1},
                    })
                    _ = read_reply(910)
                    emit({"method": "item/completed", "params": {"threadId": "t", "turnId": turn_id, "item": {"type": "agentMessage", "phase": "final_answer", "text": "waited-ok"}}})
                    emit({"method": "turn/completed", "params": {"threadId": "t", "turn": {"id": turn_id, "status": "completed"}}})

                elif prompt == "cancel-while-waiting":
                    emit({
                        "id": 920,
                        "method": "item/commandExecution/requestApproval",
                        "params": {"threadId": "t", "turnId": turn_id, "itemId": "item-cancel", "command": "rm -rf /tmp/demo", "cwd": str(root), "startedAtMs": 1},
                    })
                    _ = read_reply(920)
                    emit({"method": "turn/completed", "params": {"threadId": "t", "turn": {"id": turn_id, "status": "interrupted"}}})

                elif prompt == "hold-for-queued-test":
                    emit({
                        "id": 930,
                        "method": "item/commandExecution/requestApproval",
                        "params": {"threadId": "t", "turnId": turn_id, "itemId": "item-hold", "command": "echo hold", "cwd": str(root), "startedAtMs": 1},
                    })
                    _ = read_reply(930)
                    emit({"method": "item/completed", "params": {"threadId": "t", "turnId": turn_id, "item": {"type": "agentMessage", "phase": "final_answer", "text": "holder-done"}}})
                    emit({"method": "turn/completed", "params": {"threadId": "t", "turn": {"id": turn_id, "status": "completed"}}})

                else:
                    emit({"method": "item/completed", "params": {"threadId": "t", "turnId": turn_id, "item": {"type": "agentMessage", "phase": "final_answer", "text": "plain-ok"}}})
                    emit({"method": "turn/completed", "params": {"threadId": "t", "turn": {"id": turn_id, "status": "completed"}}})
                continue
            elif method == "turn/interrupt":
                result = {}
            emit({"id": req["id"], "result": result})
        """#
        try Data(program.utf8).write(to: exe)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)

        let store = makeStore(in: dir)
        let engine = makeEngine(in: dir, store: store, exe: exe)
        defer { engine.shutdown() }

        let wire = try store.upsertBinding(
            agyId: "a", agyTitle: "A", codexId: "t", codexTitle: "T",
            cwd: dir.path, model: "gpt-6.3-astra", effort: "high", serviceTier: "default",
            permissionMode: .ask
        )

        let seenLock = NSLock()
        var seenApprovals: [PendingApprovalRequest] = []
        engine.onApprovalRequested = { req in
            seenLock.withLock { seenApprovals.append(req) }
        }

        // 1. Exercise all 4 approval types + secret redaction + unowned/unsupported -32601 + phase restoration.
        let job1 = try engine.startTask(prompt: "cmd-and-permissions", cwd: dir.path, sandbox: "workspace-write", agyId: "a")
        #expect(job1.effective_sandbox == "workspace-write")
        try waitUntil { engine.listPendingApprovals().first?.kind == .commandExecution }
        let apr1 = try #require(engine.listPendingApprovals().first)
        #expect(!apr1.detail.contains("sk-secret1234567890abcdef"))
        #expect(apr1.detail.contains("curl") && apr1.detail.contains("***"))
        #expect(apr1.title.contains("api.example.com"))
        #expect(try engine.taskStatus(jobId: job1.job_id).phase == OrbPhase.waiting.rawValue)
        #expect(engine.resolveApproval(id: apr1.id, decision: .acceptForSession) == true)
        #expect(engine.resolveApproval(id: apr1.id, decision: .accept) == false)

        try waitUntil { engine.listPendingApprovals().first?.kind == .permissions }
        let apr2 = try #require(engine.listPendingApprovals().first)
        #expect(apr2.detail.contains("/tmp/out"))
        // Engine-layer decision guard must reject disallowed .cancel on permissions without consuming the entry.
        #expect(engine.resolveApproval(id: apr2.id, decision: .cancel) == false)
        #expect(engine.listPendingApprovals().first?.id == apr2.id)
        #expect(engine.resolveApproval(id: apr2.id, decision: .accept) == true)

        try waitUntil { engine.listPendingApprovals().first?.kind == .fileChange }
        let apr3 = try #require(engine.listPendingApprovals().first)
        #expect(apr3.detail.contains("/etc/hosts"))
        #expect(engine.resolveApproval(id: apr3.id, decision: .decline) == true)

        try waitUntil { engine.listPendingApprovals().first?.kind == .mcpElicitation }
        let apr4 = try #require(engine.listPendingApprovals().first)
        #expect(apr4.canAccept == true && apr4.canAcceptForSession == false)
        #expect(engine.resolveApproval(id: apr4.id, decision: .acceptForSession) == false)
        #expect(engine.resolveApproval(id: apr4.id, decision: .accept) == true)

        let done1 = try engine.waitTask(jobId: job1.job_id, maxWaitSec: 5)
        #expect(done1.status == "completed" && done1.summary_text == "approved-flow-done")
        #expect(done1.effective_sandbox == "workspace-write")
        #expect(engine.listPendingApprovals().isEmpty)

        func readReplyLines() throws -> [[String: Any]] {
            try Data(contentsOf: repliesLog).split(separator: 10).compactMap {
                try JSONSerialization.jsonObject(with: $0) as? [String: Any]
            }
        }
        let replies1 = try readReplyLines()
        try #require(replies1.count == 6)
        #expect(replies1[0]["id"] as? String == "srv-cmd-1")
        #expect((replies1[0]["result"] as? [String: Any])?["decision"] as? String == "acceptForSession")
        #expect(replies1[1]["id"] as? Int == 902)
        let permRes = try #require(replies1[1]["result"] as? [String: Any])
        #expect(permRes["scope"] as? String == "turn")
        #expect(((permRes["permissions"] as? [String: Any])?["network"] as? [String: Any])?["enabled"] as? Bool == true)
        #expect(((permRes["permissions"] as? [String: Any])?["fileSystem"] as? [String: Any])?["write"] as? [String] == ["/tmp/out"])
        #expect(replies1[2]["id"] as? Int == 903)
        #expect((replies1[2]["result"] as? [String: Any])?["decision"] as? String == "decline")
        #expect(replies1[3]["id"] as? String == "srv-mcp-4")
        #expect((replies1[3]["result"] as? [String: Any])?["action"] as? String == "accept")
        #expect(((replies1[3]["result"] as? [String: Any])?["content"] as? [String: Any])?.isEmpty == true)
        #expect(replies1[4]["id"] as? Int == 998)
        #expect((replies1[4]["error"] as? [String: Any])?["code"] as? Int == -32601)
        #expect(replies1[5]["id"] as? Int == 999)
        #expect((replies1[5]["error"] as? [String: Any])?["code"] as? Int == -32601)

        // 2. autoReview: deterministic barrier proving serverRequest/resolved clears queue AND restores phase BEFORE turn/completed with zero client reply.
        _ = try store.updateBindingConfig(id: wire.id, model: wire.model, effort: wire.reasoning_effort, serviceTier: wire.service_tier, permissionMode: .autoReview)
        let job2 = try engine.startTask(prompt: "auto-review-and-server-resolve", cwd: dir.path, sandbox: "workspace-write", agyId: "a")
        try waitUntil { engine.listPendingApprovals().first?.kind == .fileChange }
        #expect(try engine.taskStatus(jobId: job2.job_id).phase == OrbPhase.waiting.rawValue)
        try Data().write(to: resolveBarrier)
        try waitUntil { engine.listPendingApprovals().isEmpty }
        // While turn is still running (before finish-server-resolve), phase must no longer be trapped in "waiting".
        #expect(try engine.taskStatus(jobId: job2.job_id).phase != OrbPhase.waiting.rawValue)
        try Data().write(to: dir.appendingPathComponent("finish-server-resolve"))
        let done2 = try engine.waitTask(jobId: job2.job_id, maxWaitSec: 5)
        #expect(done2.status == "completed" && done2.summary_text == "auto-review-done")
        #expect(done2.steps.filter { $0.kind == "auto_review" }.count >= 3)
        #expect(try readReplyLines().count == 6) // Zero client reply emitted for srv-stale-1.

        // 3. Idle timeout MUST NOT fire while waiting for user approval (timeoutSec=1.0s, user waits 1.35s).
        _ = try store.updateBindingConfig(id: wire.id, model: wire.model, effort: wire.reasoning_effort, serviceTier: wire.service_tier, permissionMode: .ask)
        let job3 = try engine.startTask(prompt: "slow-approval-no-timeout", cwd: dir.path, sandbox: "workspace-write", timeoutSec: 1.0, agyId: "a")
        try waitUntil { !engine.listPendingApprovals().isEmpty }
        let slowApr = try #require(engine.listPendingApprovals().first)
        Thread.sleep(forTimeInterval: 1.35)
        #expect(engine.resolveApproval(id: slowApr.id, decision: .accept) == true)
        let done3 = try engine.waitTask(jobId: job3.job_id, maxWaitSec: 5)
        #expect(done3.status == "completed" && done3.summary_text == "waited-ok")

        // 4. Cancelling the active job while awaiting approval auto-cancels the approval and unblocks cleanly.
        let job4 = try engine.startTask(prompt: "cancel-while-waiting", cwd: dir.path, sandbox: "workspace-write", agyId: "a")
        try waitUntil { !engine.listPendingApprovals().isEmpty }
        let cancelled = try engine.cancelTask(jobId: job4.job_id)
        #expect(cancelled.status == "cancelled")
        try waitUntil { engine.listPendingApprovals().isEmpty && engine.buildRuntimeSnapshot().activeWriters.isEmpty }

        // Verify exact reply payloads for job3 (910 -> accept) and job4 (920 -> cancel).
        let repliesAfter4 = try readReplyLines()
        try #require(repliesAfter4.count == 8)
        #expect(repliesAfter4[6]["id"] as? Int == 910)
        #expect((repliesAfter4[6]["result"] as? [String: Any])?["decision"] as? String == "accept")
        #expect(repliesAfter4[7]["id"] as? Int == 920)
        #expect((repliesAfter4[7]["result"] as? [String: Any])?["decision"] as? String == "cancel")

        // 5. Queued job safety: cancelling a queued job must NOT abort the active job's approval.
        _ = try store.updateBindingConfig(id: wire.id, model: wire.model, effort: wire.reasoning_effort, serviceTier: wire.service_tier, permissionMode: .ask)
        let holder = try engine.startTask(prompt: "hold-for-queued-test", cwd: dir.path, sandbox: "workspace-write", agyId: "a")
        try waitUntil { engine.listPendingApprovals().first?.kind == .commandExecution }
        let holderApr = try #require(engine.listPendingApprovals().first)
        // Queue a read-only job on the same thread (blocked on threadLock) and cancel it.
        let queuedRead = try engine.startTask(prompt: "queued-ro", cwd: dir.path, sandbox: "read-only", agyId: "a", bridgeDirection: "user_to_codex")
        let cancelledQueued = try engine.cancelTask(jobId: queuedRead.job_id)
        #expect(cancelledQueued.status == "cancelled")
        // Holder's pending approval MUST still be alive.
        #expect(engine.listPendingApprovals().first?.id == holderApr.id)
        #expect(engine.resolveApproval(id: holderApr.id, decision: .accept) == true)
        let holderDone = try engine.waitTask(jobId: holder.job_id, maxWaitSec: 5)
        #expect(holderDone.status == "completed" && holderDone.summary_text == "holder-done")

        // 6. Switch back to fullAccess: verify dangerFullAccess + never + effective_sandbox="danger-full-access", and readOnly on codex_ask.
        _ = try store.updateBindingConfig(id: wire.id, model: wire.model, effort: wire.reasoning_effort, serviceTier: wire.service_tier, permissionMode: .fullAccess)
        let fullJob = try engine.startTask(prompt: "plain-full", cwd: dir.path, sandbox: "workspace-write", agyId: "a")
        let fullDone = try engine.waitTask(jobId: fullJob.job_id, maxWaitSec: 5)
        #expect(fullDone.status == "completed" && fullDone.effective_sandbox == "danger-full-access")
        let askRes = try engine.ask(prompt: "plain-ro", cwd: dir.path, model: nil, effort: nil, threadId: "t", agyId: "a")
        #expect(askRes["permission_mode"] as? String == "full_access" && askRes["effective_sandbox"] as? String == "read-only")

        // 7. Discussion-only wire locks direct read-only to readOnly even under fullAccess, and blocks write turns.
        _ = try store.updateRules(id: wire.id, rules: WireRules(delegate: false, discuss: true))
        #expect(throws: Error.self) {
            _ = try engine.sendDirectMessage(bindingId: wire.id, prompt: "write-denied", sandbox: "workspace-write")
        }
        let discussJob = try engine.sendDirectMessage(bindingId: wire.id, prompt: "discuss-ro", sandbox: "read-only")
        let discussDone = try engine.waitTask(jobId: discussJob.job_id, maxWaitSec: 5)
        #expect(discussDone.status == "completed" && discussDone.effective_sandbox == "read-only")

        let turns = try Data(contentsOf: turnsLog).split(separator: 10).compactMap {
            try JSONSerialization.jsonObject(with: $0) as? [String: Any]
        }
        try #require(turns.count == 8)
        // Turn 0 (ask)
        #expect((turns[0]["sandboxPolicy"] as? [String: Any])?["type"] as? String == "workspaceWrite")
        #expect((turns[0]["sandboxPolicy"] as? [String: Any])?["networkAccess"] as? Bool == false)
        #expect(turns[0]["approvalPolicy"] as? String == "on-request")
        #expect(turns[0]["approvalsReviewer"] as? String == "user")
        // Turn 1 (autoReview)
        #expect((turns[1]["sandboxPolicy"] as? [String: Any])?["type"] as? String == "workspaceWrite")
        #expect((turns[1]["sandboxPolicy"] as? [String: Any])?["networkAccess"] as? Bool == false)
        #expect(turns[1]["approvalPolicy"] as? String == "on-request")
        #expect(turns[1]["approvalsReviewer"] as? String == "auto_review")
        // Turn 5 (fullAccess write)
        #expect((turns[5]["sandboxPolicy"] as? [String: Any])?["type"] as? String == "dangerFullAccess")
        #expect((turns[5]["sandboxPolicy"] as? [String: Any])?["networkAccess"] == nil)
        #expect(turns[5]["approvalPolicy"] as? String == "never")
        #expect(turns[5]["approvalsReviewer"] == nil)
        // Turn 6 (fullAccess codex_ask) & Turn 7 (discussionOnly direct read-only)
        for idx in [6, 7] {
            #expect((turns[idx]["sandboxPolicy"] as? [String: Any])?["type"] as? String == "readOnly")
            #expect(turns[idx]["approvalPolicy"] as? String == "never")
            #expect(turns[idx]["approvalsReviewer"] == nil)
        }

        // Exact approval callback count: 4 (job1) + 1 (job2) + 1 (job3) + 1 (job4) + 1 (holder) == 8.
        #expect(seenLock.withLock { seenApprovals.count == 8 })
    }

    @Test func approvalLifecycleDisconnectCrashThreadClosedHeadlessAndQueuedDowngrade() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        // Disable concurrent writer lock so we can queue two write jobs on the same thread to test live permission downgrade.
        try Data(#"{"prevent_concurrent_writers":false}"#.utf8).write(to: dir.appendingPathComponent(".codex-mcp-policy.json"))

        let exe = dir.appendingPathComponent("codex-lifecycle-stub")
        let turnsLog = dir.appendingPathComponent("lifecycle-turns.jsonl")
        let repliesLog = dir.appendingPathComponent("lifecycle-replies.jsonl")
        let program = #"""
        #!/usr/bin/python3
        import json, os, pathlib, sys, time
        root = pathlib.Path(__file__).parent
        def emit(obj):
            print(json.dumps(obj), flush=True)
        def read_reply(expected_id):
            for raw in sys.stdin:
                msg = json.loads(raw)
                if msg.get("id") == expected_id and "method" not in msg:
                    with (root / "lifecycle-replies.jsonl").open("a") as f:
                        print(json.dumps(msg), file=f)
                    return msg
                if msg.get("method") == "turn/interrupt":
                    emit({"id": msg["id"], "result": {}})
            return None

        for raw in sys.stdin:
            req = json.loads(raw)
            if "method" not in req or "id" not in req:
                continue
            m = req["method"]
            if m == "account/read":
                emit({"id": req["id"], "result": {"account": {"type": "chatgpt"}}})
            elif m in ("thread/resume", "thread/start"):
                tid = req.get("params", {}).get("threadId", "t")
                emit({"id": req["id"], "result": {"thread": {"id": tid, "cwd": str(root)}}})
            elif m == "thread/unsubscribe":
                emit({"id": req["id"], "result": {}})
            elif m == "turn/start":
                params = req["params"]
                with (root / "lifecycle-turns.jsonl").open("a") as f:
                    print(json.dumps(params), file=f)
                prompt = params["input"][0]["text"]
                tid = params["threadId"]
                turn_id = "turn-" + str(req["id"])
                emit({"id": req["id"], "result": {"turn": {"id": turn_id}}})

                if prompt == "wait-disconnect":
                    emit({"id": "disc-1", "method": "item/commandExecution/requestApproval",
                          "params": {"threadId": tid, "turnId": turn_id, "command": "echo disc", "cwd": str(root)}})
                    _ = read_reply("disc-1")
                    emit({"method": "item/completed", "params": {"threadId": tid, "turnId": turn_id, "item": {"type": "agentMessage", "phase": "final_answer", "text": "after-disconnect"}}})
                    emit({"method": "turn/completed", "params": {"threadId": tid, "turn": {"id": turn_id, "status": "completed"}}})

                elif prompt == "trigger-thread-closed":
                    emit({"id": "closed-1", "method": "item/commandExecution/requestApproval",
                          "params": {"threadId": tid, "turnId": turn_id, "command": "echo closed", "cwd": str(root)}})
                    while not (root / "emit-thread-closed").exists():
                        time.sleep(0.01)
                    emit({"method": "thread/closed", "params": {"threadId": tid}})

                elif prompt == "trigger-crash":
                    emit({"id": "crash-1", "method": "item/commandExecution/requestApproval",
                          "params": {"threadId": tid, "turnId": turn_id, "command": "echo crash", "cwd": str(root)}})
                    while not (root / "emit-crash").exists():
                        time.sleep(0.01)
                    os._exit(1)

                elif prompt == "headless-approval":
                    emit({"id": "hl-1", "method": "item/commandExecution/requestApproval",
                          "params": {"threadId": tid, "turnId": turn_id, "command": "echo headless", "cwd": str(root)}})
                    _ = read_reply("hl-1")
                    emit({"method": "turn/completed", "params": {"threadId": tid, "turn": {"id": turn_id, "status": "interrupted"}}})

                elif prompt == "hold-then-downgrade":
                    emit({"id": "dg-1", "method": "item/commandExecution/requestApproval",
                          "params": {"threadId": tid, "turnId": turn_id, "command": "echo first", "cwd": str(root)}})
                    _ = read_reply("dg-1")
                    emit({"method": "item/completed", "params": {"threadId": tid, "turnId": turn_id, "item": {"type": "agentMessage", "phase": "final_answer", "text": "first-ok"}}})
                    emit({"method": "turn/completed", "params": {"threadId": tid, "turn": {"id": turn_id, "status": "completed"}}})

                else:
                    emit({"method": "item/completed", "params": {"threadId": tid, "turnId": turn_id, "item": {"type": "agentMessage", "phase": "final_answer", "text": "second-ok"}}})
                    emit({"method": "turn/completed", "params": {"threadId": tid, "turn": {"id": turn_id, "status": "completed"}}})
            else:
                emit({"id": req["id"], "result": {}})
        """#
        try Data(program.utf8).write(to: exe)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)

        let store = makeStore(in: dir)
        let engine = makeEngine(in: dir, store: store, exe: exe)
        defer { engine.shutdown() }

        // 1. Queued permission downgrade: jobB queued while wire is fullAccess, downgraded to ask before jobA finishes -> jobB MUST run as ask (workspaceWrite)!
        let wire0 = try store.upsertBinding(agyId: "a0", agyTitle: "A0", codexId: "t0", codexTitle: "T0", cwd: dir.path, model: "m", effort: "low", permissionMode: .fullAccess)
        let jobA = try engine.startTask(prompt: "hold-then-downgrade", cwd: dir.path, sandbox: "workspace-write", agyId: "a0")
        try waitUntil { engine.listPendingApprovals().first?.threadId == "t0" }
        let aprA = try #require(engine.listPendingApprovals().first)
        // Queue jobB while wire0 is still fullAccess.
        let jobB = try engine.startTask(prompt: "queued-after-downgrade", cwd: dir.path, sandbox: "workspace-write", agyId: "a0")
        // Downgrade wire0 from fullAccess -> ask BEFORE releasing jobA!
        _ = try store.updateBindingConfig(id: wire0.id, model: wire0.model, effort: wire0.reasoning_effort, serviceTier: wire0.service_tier, permissionMode: .ask)
        #expect(engine.resolveApproval(id: aprA.id, decision: .accept) == true)
        let doneA = try engine.waitTask(jobId: jobA.job_id, maxWaitSec: 5)
        let doneB = try engine.waitTask(jobId: jobB.job_id, maxWaitSec: 5)
        #expect(doneA.status == "completed" && doneB.status == "completed")
        #expect(doneB.effective_sandbox == "workspace-write")

        let dgTurns = try Data(contentsOf: turnsLog).split(separator: 10).compactMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        try #require(dgTurns.count == 2)
        #expect((dgTurns[1]["sandboxPolicy"] as? [String: Any])?["type"] as? String == "workspaceWrite")
        #expect(dgTurns[1]["approvalPolicy"] as? String == "on-request")

        // 2. disconnectWire declines awaiting approval and lets the turn complete cleanly.
        try engine.disconnectWire(wire0)
        let wire1 = try store.upsertBinding(agyId: "a1", agyTitle: "A1", codexId: "t1", codexTitle: "T1", cwd: dir.path, model: "m", effort: "low", permissionMode: .ask)
        let discJob = try engine.startTask(prompt: "wait-disconnect", cwd: dir.path, sandbox: "workspace-write", agyId: "a1")
        try waitUntil { engine.listPendingApprovals().first?.threadId == "t1" }
        try engine.disconnectWire(wire1)
        try waitUntil {
            engine.listPendingApprovals().isEmpty &&
                ((try? String(contentsOf: repliesLog))?.contains("\"disc-1\"") == true)
        }
        let discReplies = try Data(contentsOf: repliesLog).split(separator: 10).compactMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let discReply = try #require(discReplies.first(where: { $0["id"] as? String == "disc-1" }))
        #expect((discReply["result"] as? [String: Any])?["decision"] as? String == "decline")
        _ = discJob

        // 3. thread/closed clears pending approvals for that thread cleanly.
        let wire2 = try store.upsertBinding(agyId: "a2", agyTitle: "A2", codexId: "t2", codexTitle: "T2", cwd: dir.path, model: "m", effort: "low", permissionMode: .ask)
        let closedJob = try engine.startTask(prompt: "trigger-thread-closed", cwd: dir.path, sandbox: "workspace-write", agyId: "a2")
        try waitUntil { engine.listPendingApprovals().first?.threadId == "t2" }
        try Data().write(to: dir.appendingPathComponent("emit-thread-closed"))
        let closedDone = try engine.waitTask(jobId: closedJob.job_id, maxWaitSec: 5)
        #expect(closedDone.status == "failed")
        #expect(engine.listPendingApprovals().isEmpty)
        try engine.disconnectWire(wire2)

        // 4. Child process crash clears pending approvals, fails job cleanly, and stale resolveApproval returns false.
        let wire3 = try store.upsertBinding(agyId: "a3", agyTitle: "A3", codexId: "t3", codexTitle: "T3", cwd: dir.path, model: "m", effort: "low", permissionMode: .ask)
        let crashJob = try engine.startTask(prompt: "trigger-crash", cwd: dir.path, sandbox: "workspace-write", agyId: "a3")
        try waitUntil { engine.listPendingApprovals().first?.threadId == "t3" }
        let staleApr = try #require(engine.listPendingApprovals().first)
        try Data().write(to: dir.appendingPathComponent("emit-crash"))
        let crashDone = try engine.waitTask(jobId: crashJob.job_id, maxWaitSec: 5)
        #expect(crashDone.status == "failed")
        #expect(engine.listPendingApprovals().isEmpty)
        #expect(engine.resolveApproval(id: staleApr.id, decision: .accept) == false)

        // 5. Headless CLI mode (interactiveApprovalsEnabled == false) auto-cancels approvals immediately instead of hanging forever.
        engine.setInteractiveApprovalsEnabled(false)
        let hlJob = try engine.startTask(prompt: "headless-approval", cwd: dir.path, sandbox: "workspace-write", agyId: "a3")
        let hlDone = try engine.waitTask(jobId: hlJob.job_id, maxWaitSec: 5)
        #expect(hlDone.status == "failed")
        #expect(engine.listPendingApprovals().isEmpty)
        let hlReplies = try Data(contentsOf: repliesLog).split(separator: 10).compactMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let hlReply = try #require(hlReplies.first(where: { $0["id"] as? String == "hl-1" }))
        #expect((hlReply["result"] as? [String: Any])?["decision"] as? String == "cancel")
        _ = wire3
    }

    @MainActor @Test func permissionUIApprovalViewsMinimumWindowLayoutAndViewModelGates() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(in: dir)
        let engine = makeEngine(in: dir, store: store)
        let vm = GravdexViewModel(engine: engine, language: .en)
        vm.startRefreshTimer()
        defer { vm.stopObserving() }

        let wire = try store.upsertBinding(
            agyId: "a", agyTitle: "Core Service", codexId: "b", codexTitle: "Codex",
            cwd: dir.path, model: "gpt-5.3-codex-spark", effort: "high", serviceTier: "priority",
            permissionMode: .fullAccess
        )
        let longCmd = String(repeating: "curl -s https://api.example.com/v1/resource && ", count: 6) + "echo done"
        let sample1 = PendingApprovalRequest(
            id: "apr-ui-1",
            method: "item/commandExecution/requestApproval",
            kind: .commandExecution,
            threadId: "b",
            turnId: "turn-1",
            bindingId: wire.id,
            cwd: dir.path,
            projectName: "gravdex-very-long-workspace-name-for-wrapping-check",
            title: "curl https://api.example.com",
            detail: longCmd,
            reason: "Check remote health endpoint",
            secondaryDetail: "~/demo",
            canAccept: true,
            canAcceptForSession: true,
            canCancelTurn: true,
            receivedAtTs: 1_700_000_000
        )
        let sample2 = PendingApprovalRequest(
            id: "apr-ui-2",
            method: "mcpServer/elicitation/request",
            kind: .mcpElicitation,
            threadId: "b",
            turnId: "turn-1",
            bindingId: wire.id,
            cwd: dir.path,
            projectName: "demo",
            title: "MCP server \"github\" requests confirmation",
            detail: "Please authorize in Codex client",
            reason: nil,
            secondaryDetail: "Requires form input (token); decline here or handle in Codex.",
            canAccept: false,
            canAcceptForSession: false,
            canCancelTurn: true,
            receivedAtTs: 1_700_000_001
        )

        // 1. Render all individual components in Dark/Light & zh/en (normal + discussionOnly + non-acceptable elicitation).
        for dark in [true, false] {
            let palette = GravdexPalette(isDark: dark)
            for lang in [AppLanguage.zh, .en] {
                for disc in [false, true] {
                    let trigger = PermissionModePicker(mode: .fullAccess, discussionOnly: disc, disabled: false, palette: palette, language: lang, onSelect: { _ in })
                    let triggerImg = ImageRenderer(content: trigger).cgImage
                    #expect(triggerImg != nil && (triggerImg?.width ?? 0) > 40)
                }

                let popover = PermissionModePopoverContent(selected: .fullAccess, palette: palette, language: lang, onSelect: { _ in })
                let popoverImg = ImageRenderer(content: popover).cgImage
                #expect(popoverImg != nil && (popoverImg?.width ?? 0) >= 380)

                let banner = ApprovalBannerStack(requests: [sample1, sample2], resolving: [], palette: palette, language: lang, onDecide: { _, _ in })
                    .frame(width: 940)
                let bannerImg = ImageRenderer(content: banner).cgImage
                #expect(bannerImg != nil && (bannerImg?.height ?? 0) > 50 && (bannerImg?.height ?? 999) < 150)

                for cardReq in [sample1, sample2] {
                    let pop = PopoverApprovalCard(requests: [cardReq], resolving: [], palette: palette, language: lang, onDecide: { _, _ in })
                        .frame(width: 340)
                    let popImg = ImageRenderer(content: pop).cgImage
                    #expect(popImg != nil && (popImg?.height ?? 0) > 75)
                }
            }
        }

        // 2. Render full GravdexRootView at minimum window size 940x640 with ConversationDock open AND ApprovalBannerStack active!
        vm.activeTab = .topology
        vm.bindings = [wire]
        vm.agySessions = store.listAgySessions()
        vm.codexThreads = [CodexThreadInfo(id: "b", name: "Codex", preview: "", cwd: dir.path,
                                           project_name: "Workspace", model: "gpt-5.3-codex-spark", reasoning_effort: "high",
                                           branch: "", updated_at: 1, active_in_memory: false)]
        vm.pendingApprovals = [sample1, sample2]
        #expect(vm.scheduledRefreshInterval == 1)

        for dark in [true, false] {
            vm.appearanceMode = dark ? "dark" : "light"
            for lang in [AppLanguage.en, .zh] {
                vm.language = lang
                var bounds: [String: CGRect] = [:]
                let root = GravdexRootView(vm: vm).frame(width: 940, height: 640)
                    .overlayPreferenceValue(PortAnchorKey.self) { anchors in
                        GeometryReader { geo in
                            bounds = anchors.mapValues { geo[$0] }
                            return Color.clear
                        }
                    }
                let renderer = ImageRenderer(content: root)
                renderer.scale = 1
                let img = try #require(renderer.cgImage)
                #expect(img.width == 940 && img.height == 640)
                let left = try #require(bounds["leftViewport"])
                let right = try #require(bounds["rightViewport"])
                #expect(left.height >= 96 && right.height >= 96)
                #expect(left.maxY <= 640 && right.maxY <= 640)
            }
        }

        // 3. ViewModel refresh gate, resolvingApprovals pruning, configurePermission, and expired resolveApproval toast.
        let emptySnap = UIStateSnapshot(stats: TelemetryStats(), jobs: [], quota: nil, sampledProcess: false, runtime: RuntimeSnapshot(), bindings: [wire], sessions: [], messages: [], pendingApprovals: [])
        vm.apply(emptySnap)
        #expect(vm.pendingApprovals.isEmpty && vm.scheduledRefreshInterval == 60)

        vm.configurePermission(wire, mode: .ask)
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        while vm.savingConfiguration && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(vm.bindings.first?.permissionMode == .ask)
        #expect(makeStore(in: dir).loadDocument().bindings.first?.permissionMode == .ask)

        vm.pendingApprovals = [sample1]
        vm.resolveApproval(sample1, decision: .accept)
        let resolveDeadline = ProcessInfo.processInfo.systemUptime + 4
        while !vm.resolvingApprovals.isEmpty && ProcessInfo.processInfo.systemUptime < resolveDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(vm.pendingApprovals.isEmpty && vm.resolvingApprovals.isEmpty)
        #expect(vm.toastMessage?.contains("expired") == true || vm.toastMessage?.contains("失效") == true)
    }
}
