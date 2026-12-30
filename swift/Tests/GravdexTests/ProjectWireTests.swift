import Foundation
import SQLite3
import Testing
@testable import GravdexCore

@Suite struct ProjectWireTests {
    private func store(_ dir: URL, language: AppLanguage = .zh) -> BindingStore {
        BindingStore(bindingsURL: dir.appendingPathComponent("bindings.json"), agySessionsURL: dir.appendingPathComponent("sessions.json"),
                     runtimeCtxURL: dir.appendingPathComponent("ctx"),
                     projectsDir: dir.appendingPathComponent("projects"), databaseURL: dir.appendingPathComponent("sessions.db"),
                     annotationsDir: dir.appendingPathComponent("annotations"), languageProvider: { language })
    }

    @discardableResult private func bind(_ store: BindingStore, _ cwd: URL, agy: String = "a", codex: String = "t") throws -> SessionBinding {
        try store.upsertBinding(agyId: agy, agyTitle: "项目验收", codexId: codex, codexTitle: "项目开发",
                                cwd: cwd.path, model: "gpt-6.2-sol", effort: "high", codexCwd: cwd.path, serviceTier: "ultrafast")
    }

    private func denied(_ operation: () throws -> Void) {
        do { try operation(); Issue.record("预期 403") }
        catch { #expect((error as NSError).code == 403) }
    }

    @Test func catalogWithLiveWALAndAnnotations() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let project = dir.appendingPathComponent("示例 项目"), notes = dir.appendingPathComponent("annotations")
        let store = store(dir)
        for path in [project, notes, store.projectsDir] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
        let mapping: [String: Any] = ["id": "p", "name": "演示项目", "projectResources": ["resources": [["folder": ["folderUri": project.absoluteString]]]]]
        try JSONSerialization.data(withJSONObject: mapping).write(to: store.projectsDir.appendingPathComponent("p.json"))
        var db: OpaquePointer?
        try #require(sqlite3_open(dir.appendingPathComponent("sessions.db").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        func sql(_ query: String) throws {
            try #require(sqlite3_exec(db, query, nil, nil, nil) == SQLITE_OK)
        }
        try sql("PRAGMA journal_mode=WAL")
        try sql("CREATE TABLE conversation_summaries(conversation_id TEXT,title TEXT,preview TEXT,last_modified_time TEXT,workspace_uris TEXT,status TEXT,project_id TEXT,not_fully_idle INTEGER,nesting_depth INTEGER)")
        let uris = String(decoding: try JSONEncoder().encode([project.absoluteString]), as: UTF8.self).replacingOccurrences(of: "'", with: "''")
        func insert(_ id: String, _ pid: String, _ workspace: String, depth: Int = 0, busy: Int = 0, status: String = "IDLE") throws {
            try sql("INSERT INTO conversation_summaries VALUES ('\(id)','数据库标题','预览','2026-12-04T10:00:00Z','\(workspace)','\(status)','\(pid)',\(busy),\(depth))")
        }
        try insert("primary", "p", uris, busy: 1)
        try insert("fallback", "p", "[]", status: "CASCADE_RUN_STATUS_RUNNING")
        try insert("archived", "p", uris)
        try insert("outside", "outside-of-project", uris)
        try insert("default", "default-cli-project", uris)
        try insert("nested", "p", uris, depth: 1)
        try insert("invalid", "", "[\"file:///tmp\"]")
        try Data("archived: true".utf8).write(to: notes.appendingPathComponent("archived.pbtxt"))
        let annotation = notes.appendingPathComponent("primary.pbtxt")
        try Data(#"""
        title: "旧标题"
        pinned: true
        title: "项目「中文」\"A\""
        """#.utf8).write(to: annotation)
        let rows = ["archived", "outside", "default", "nested", "primary", "legacy"].map {
            ["id": $0, "project_name": "旧名字", "title": "旧缓存", "workspace_path": project.path]
        }
        try JSONSerialization.data(withJSONObject: ["conversations": rows]).write(to: store.agySessionsURL)
        denied { _ = try bind(store, dir, agy: "primary") }
        denied { _ = try bind(store, project, agy: "archived") }
        _ = try bind(store, project, agy: "wired-only")
        let sessions = store.listAgySessions()
        #expect(Set(sessions.map(\.id)) == ["primary", "fallback", "wired-only"])
        let first = try #require(sessions.first)
        #expect(first.id == "primary" && first.pinned && first.title == "项目「中文」\"A\"")
        #expect(GravdexFmt.normPath(first.workspace_path) == GravdexFmt.normPath(project.path))
        #expect(first.project_name == "演示项目" && first.run_state == "RUN_STATE_RUNNING")
        #expect(sessions.first { $0.id == "fallback" }?.run_state == "RUN_STATE_RUNNING")
        try insert("new-wal", "p", uris)
        try Data("archived: true".utf8).write(to: annotation, options: .atomic)
        let updated = store.listAgySessions()
        #expect(updated.contains { $0.id == "new-wal" } && !updated.contains { $0.id == "primary" })
        try Data("title: \"原地改名\"".utf8).write(to: annotation)
        #expect(store.listAgySessions().first { $0.id == "primary" }?.title == "原地改名")
        var renamedProject = mapping
        renamedProject["name"] = "新项目名"
        try JSONSerialization.data(withJSONObject: renamedProject).write(to: store.projectsDir.appendingPathComponent("p.json"))
        #expect(store.listAgySessions().first { $0.id == "primary" }?.project_name == "新项目名")
        try FileManager.default.removeItem(at: project)
        #expect(store.listAgySessions().isEmpty && !GravdexFmt.isProjectDirectory(project.path))
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        #expect(store.listAgySessions().contains { $0.id == "primary" && $0.normCwd == GravdexFmt.normPath(project.path) })
        let probe = dir.appendingPathComponent("orca-agent-check01")
        try FileManager.default.createDirectory(at: probe, withIntermediateDirectories: true)
        for bad in ["", "/", "/tmp", "/private/tmp", "/Users", "/Library", "/System", "/Applications",
                    FileManager.default.homeDirectoryForCurrentUser.path, probe.path, dir.appendingPathComponent("missing").path] {
            #expect(!GravdexFmt.isProjectDirectory(bad))
        }
    }

    @Test func projectListUsesMainConversationsAndNeverMergesStaleHookRows() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let project = dir.appendingPathComponent("Project")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let store = store(dir)
        let cache = ["old", "review", "self", "nested", "parent", "first"].map {
            ["id": $0, "title": "same", "workspace_path": project.path]
        }
        let bytes = try JSONSerialization.data(withJSONObject: ["conversations": cache])
        try bytes.write(to: store.agySessionsURL)
        // Legacy installations with no SQLite catalog still need their hook data.
        #expect(store.listAgySessions().count == cache.count)

        let file = dir.appendingPathComponent("sessions.db")
        do {
            var db: OpaquePointer?
            try #require(sqlite3_open(file.path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            func sql(_ query: String) throws {
                try #require(sqlite3_exec(db, query, nil, nil, nil) == SQLITE_OK)
            }
            try sql("PRAGMA journal_mode=WAL")
            try sql("""
            CREATE TABLE conversation_summaries(conversation_id TEXT,title TEXT,preview TEXT,last_modified_time TEXT,
              workspace_uris TEXT,status TEXT,project_id TEXT,not_fully_idle INTEGER,nesting_depth INTEGER,
              agent_name TEXT,parent_conversation_id TEXT)
            """)
            #expect(store.listAgySessions().isEmpty)
            for (id, agent, parent, depth) in [("first","","",0),("second","","",0),("review","code-reviewer","",0),
                                               ("self","self","",0),("parent","","first",0),("nested","","",1)] {
                let title = agent.isEmpty ? "same" : ""
                try sql("""
                INSERT INTO conversation_summaries VALUES ('\(id)','\(title)','same','2026-12-01',
                    '["\(project.absoluteString)"]','IDLE','project',0,\(depth),'\(agent)','\(parent)')
                """)
            }
            let sessions = store.listAgySessions()
            #expect(Set(sessions.map(\.id)) == ["first", "second"])
            #expect(sessions.allSatisfy { $0.title == "same" })
            for id in ["review", "self", "parent", "nested"] {
                denied { _ = try bind(store, project, agy: id) }
            }
            try sql("DELETE FROM conversation_summaries WHERE conversation_id='first'")
            #expect(store.listAgySessions().map(\.id) == ["second"])
        }
        // Closing the last writer checkpoints WAL. macOS may reject a normal
        // read-only open in this state until the writer creates sidecars again.
        #expect(self.store(dir).listAgySessions().map(\.id) == ["second"])
        #expect(try Data(contentsOf: store.agySessionsURL) == bytes)
        try Data("temporarily unreadable".utf8).write(to: file, options: .atomic)
        #expect(self.store(dir).listAgySessions().isEmpty)
    }

    @Test func eachConnectionHasItsOwnHistoryAndReconnectStartsEmpty() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = store(dir)
        let project = dir.appendingPathComponent("同一项目")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try #require(GitAudit.runGit(["init", "-q"], cwd: project.path).0 == 0)
        let first = try bind(store, project)
        let folder = project.appendingPathComponent("gravdex/\(first.id)")
        let metadata = folder.appendingPathComponent("binding.json")
        let log = folder.appendingPathComponent("messages.jsonl")
        let fm = FileManager.default
        #expect(fm.fileExists(atPath: metadata.path) && fm.fileExists(atPath: log.path))
        _ = try store.appendMessage(bindingId: first.id, agyId: "a", codexId: "t", direction: "agy_to_codex", content: "question")
        _ = try store.appendMessage(bindingId: first.id, agyId: "a", codexId: "t", direction: "codex_to_agy", content: "answer")
        #expect(!fm.fileExists(atPath: dir.appendingPathComponent("gravdex-messages.jsonl").path))
        try store.setConversationDisabled(agyId: "a", disabled: true)
        let snapshot = try JSONDecoder().decode(SessionBinding.self, from: Data(contentsOf: metadata))
        #expect(snapshot.id == first.id && !snapshot.enabled && snapshot.message_count == 2)
        #expect(try Data(contentsOf: log).split(separator: 10).count == 2)
        #expect(GitAudit.runGit(["check-ignore", "-q", "--", "gravdex/\(first.id)/messages.jsonl"], cwd: project.path).0 == 0)
        #expect(self.store(dir).listMessages(bindingId: first.id).map(\.content) == ["question", "answer"])
        let sibling = try bind(store, project, agy: "b", codex: "other")
        try Data("keep".utf8).write(to: project.appendingPathComponent("gravdex/user.txt"))
        try store.deleteBinding(id: first.id)
        #expect(!fm.fileExists(atPath: folder.path))
        #expect(fm.fileExists(atPath: project.appendingPathComponent("gravdex/\(sibling.id)/binding.json").path))
        #expect(try String(contentsOf: project.appendingPathComponent("gravdex/user.txt")) == "keep")
        let next = try bind(store, project)
        #expect(next.id != first.id)
        #expect(throws: Error.self) { try store.appendMessage(bindingId: first.id, agyId: "a", codexId: "t", direction: "codex_to_agy", content: "late") }
        #expect(!fm.fileExists(atPath: folder.path))
        #expect(store.listMessages(bindingId: next.id).isEmpty)
        #expect(store.listMessages(bindingId: first.id).isEmpty)
    }

    @Test func missingProjectAndReplacedCleanupDoNotBlockOtherWires() throws {
        let dir = try tempDir(), fm = FileManager.default
        defer { try? fm.removeItem(at: dir) }
        let project = dir.appendingPathComponent("deleted")
        try fm.createDirectory(at: project, withIntermediateDirectories: false)
        let store = store(dir)
        let old = try bind(store, project)
        try fm.removeItem(at: project)
        try store.deleteBinding(id: old.id)
        #expect(!fm.fileExists(atPath: project.path))
        let first = try bind(store, dir)
        let folder = dir.appendingPathComponent("gravdex/\(first.id)")
        var index = try JSONDecoder().decode(BindingsDocument.self, from: Data(contentsOf: store.bindingsURL))
        index.pendingRemoval = try WireHistory().removal(first)
        index.bindings = []
        try GravdexPaths.atomicWriteJSON(index, to: store.bindingsURL)
        try fm.moveItem(at: folder, to: dir.appendingPathComponent("moved"))
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("keep".utf8).write(to: folder.appendingPathComponent("marker"))
        let reopened = self.store(dir)
        let next = try bind(reopened, dir, agy: "new", codex: "new")
        try reopened.deleteBinding(id: next.id)
        #expect(try String(contentsOf: folder.appendingPathComponent("marker")) == "keep")
        #expect(reopened.loadDocument().bindings.isEmpty)
    }

    @Test func staleHookCannotReachEvenTheSameEndpointsAfterReconnecting() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = store(dir)
        let old = try bind(store, dir)
        let args: [String: Any] = ["ServerName": "codex", "ToolName": "codex_ask", "Arguments": ["prompt": "old"]]
        _ = try store.changedInstructions(conversation: "a", cwd: dir.path)
        let hook = CLISubcommands.handlePreToolAutoWire(payload: ["conversationId": "a", "cwd": dir.path,
            "toolCall": ["name": "call_mcp_tool", "args": args]], store: store)
        let params = try #require((hook["overwrite"] as? [String: Any])?["Arguments"] as? [String: String])
        #expect(params["binding_id"] == old.id)
        try store.deleteBinding(id: old.id)
        let new = try bind(store, dir)
        let engine = CodexEngine(jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs")),
                                 telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("stats")),
                                 bindingStore: store, quotaURL: dir.appendingPathComponent("q"),
                                 configURL: dir.appendingPathComponent("config"), binaryLookup: { nil })
        defer { engine.shutdown() }
        for tool in ["codex_ask", "codex_run_task", "codex_start_task"] {
            let res = MCPDispatcher.handleMessage(engine: engine, message: [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool, "arguments": params] as [String: Any]
            ]).response
            #expect((res?["result"] as? [String: Any])?["isError"] as? Bool == true)
        }
        #expect(store.listMessages(bindingId: new.id).isEmpty)
    }

    @Test func interruptedMetadataWriteRecoversOnlyCommittedSettings() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = store(dir)
        let wire = try bind(store, dir)
        let index = try JSONDecoder().decode(BindingsDocument.self, from: Data(contentsOf: store.bindingsURL))
        let writer = WireHistory()
        _ = writer.restore(index)
        var changed = wire
        changed.model = "never-committed"
        try writer.save(changed)
        let recovered = self.store(dir)
        #expect(try recovered.resolveBinding(agyId: "a", cwd: dir.path) == wire)
        try recovered.setConversationDisabled(agyId: "a", disabled: true)
        #expect(recovered.loadDocument().bindings.first?.enabled == false)
    }

    @Test func unsignedRoutesAndSharedMessagesCannotRecreateAWire() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = store(dir)
        let wire = try bind(store, dir)
        let folder = dir.appendingPathComponent("gravdex/\(wire.id)")
        try FileManager.default.removeItem(at: folder)
        try GravdexPaths.atomicWriteJSON(BindingsDocument(bindings: [wire]), to: store.bindingsURL)
        let shared = dir.appendingPathComponent("gravdex-messages.jsonl")
        let msg = BridgeMessage(id: "old", ts: "old", ts_ms: 1, binding_id: wire.id, agy_conversation_id: "a",
                                codex_thread_id: "t", direction: "agy_to_codex", status: "sent", content: "history")
        try GravdexPaths.appendJSONLine(JSONEncoder().encode(msg), to: shared)
        let fresh = self.store(dir)
        #expect(fresh.listMessages(bindingId: wire.id).isEmpty)
        #expect(try fresh.resolveBinding(agyId: "a", cwd: dir.path, requireWire: false) == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        let second = try bind(fresh, dir)
        #expect(second.id != wire.id && fresh.listMessages(bindingId: second.id).isEmpty)
    }

    @Test func restartFinishesOnlyTheInterruptedDisconnect() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = store(dir)
        let first = try bind(store, dir)
        let sibling = try bind(store, dir, agy: "b", codex: "second")
        let folder = dir.appendingPathComponent("gravdex/\(first.id)")
        let other = dir.appendingPathComponent("gravdex/\(sibling.id)")
        var index = try JSONDecoder().decode(BindingsDocument.self, from: Data(contentsOf: store.bindingsURL))
        index.pendingRemoval = try WireHistory().removal(first)
        #expect(index.pendingRemoval != nil)
        index.bindings.removeAll { $0.id == first.id }
        try GravdexPaths.atomicWriteJSON(index, to: store.bindingsURL)
        let reopened = self.store(dir)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(FileManager.default.fileExists(atPath: other.path))
        #expect(reopened.loadDocument().pendingRemoval == nil)
        #expect(reopened.loadDocument().bindings == [sibling])
        #expect(try !String(contentsOf: store.bindingsURL).contains(first.id))
        let meta = other.appendingPathComponent("binding.json")
        var altered = sibling
        altered.model = "untrusted"
        try GravdexPaths.atomicWriteJSON(altered, to: meta)
        let fresh = self.store(dir)
        #expect(throws: Error.self) { try fresh.resolveBinding(agyId: "b", cwd: dir.path) }
    }

    @Test func interruptedLogAndUnsafeDirectoryDoNotLoseOrRedirectMessages() throws {
        let dir = try tempDir(), external = try tempDir()
        defer { for d in [dir, external] { try? FileManager.default.removeItem(at: d) } }
        let store = store(dir), fm = FileManager.default
        let wire = try bind(store, dir)
        let root = dir.appendingPathComponent("gravdex")
        let file = root.appendingPathComponent("\(wire.id)/messages.jsonl")
        try Data("{partial".utf8).write(to: file)
        _ = try store.appendMessage(bindingId: wire.id, agyId: "a", codexId: "t", direction: "agy_to_codex", content: "saved")
        #expect(self.store(dir).listMessages(bindingId: wire.id).map(\.content) == ["saved"])
        try fm.removeItem(at: file)
        let engine = CodexEngine(jobStore: JobFileStore(dir: dir.appendingPathComponent("unbound")),
                                 telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("t")),
                                 bindingStore: store, quotaURL: dir.appendingPathComponent("q"),
                                 configURL: dir.appendingPathComponent("config"), binaryLookup: { nil })
        defer { engine.shutdown() }
        #expect(throws: Error.self) { try engine.sendDirectMessage(bindingId: wire.id, prompt: "unsaved", sandbox: "read-only") }
        #expect(engine.listActiveJobs().isEmpty)
        let moved = external.appendingPathComponent("moved")
        try fm.moveItem(at: root, to: moved)
        try fm.createSymbolicLink(at: root, withDestinationURL: moved)
        #expect(throws: Error.self) { try store.deleteBinding(id: wire.id) }
        #expect(fm.fileExists(atPath: moved.appendingPathComponent(wire.id).path))
        #expect(store.loadDocument().bindings.count == 1)
    }

    @Test func oneToOneIncludingPausedWires() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = store(dir), second = store(dir)
        let wire = try bind(first, dir)
        try first.setConversationDisabled(agyId: "a", disabled: true)
        let original = try Data(contentsOf: first.bindingsURL)
        for (agy, codex, message) in [("a", "t2", "左侧「项目验收」已连线至「项目开发」"),
                                      ("b", "t", "右侧 Codex「项目开发」已被「项目验收」占用")] {
            do {
                _ = try bind(second, dir, agy: agy, codex: codex)
                Issue.record("占用的端点不应允许重连")
            } catch {
                #expect((error as NSError).code == 403 && error.localizedDescription.contains(message))
            }
        }
        let englishStore = store(dir, language: .en)
        do {
            _ = try bind(englishStore, dir, agy: "b", codex: "t")
            Issue.record("Expected English 1-to-1 conflict error")
        } catch {
            #expect((error as NSError).code == 403 && error.localizedDescription.contains("already occupied"))
        }
        #expect(try Data(contentsOf: first.bindingsURL) == original)
        let updated = try second.upsertBinding(agyId: "a", agyTitle: "新标题", codexId: "t", codexTitle: "线程",
                                               cwd: dir.path, model: "new", effort: "low", serviceTier: "priority")
        #expect(updated.id == wire.id && updated.model == "new" && first.loadDocument().bindings == [updated])
        try first.deleteBinding(id: wire.id)
        let next = try bind(second, dir, agy: "b")
        #expect(next.agy_conversation_id == "b" && next.codex_thread_id == "t")
    }

    @Test func symlinkedProjectAndManualSync() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let repo = dir.appendingPathComponent("repo"), alias = dir.appendingPathComponent("alias")
        let project = repo.appendingPathComponent("项目")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try #require(GitAudit.runGit(["init", "-q"], cwd: repo.path).0 == 0)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: project)
        let store = store(dir)
        let rows = [["id": "alias-session", "workspace_path": alias.path]]
        try JSONSerialization.data(withJSONObject: ["conversations": rows]).write(to: store.agySessionsURL)
        let wire = try bind(store, alias, agy: "alias-session")
        #expect(store.listAgySessions().first?.normCwd == GravdexFmt.normPath(project.path))
        #expect(GitAudit.runGit(["check-ignore", "-q", "--", "项目/GEMINI.md"], cwd: repo.path).0 == 0)
        let original = try Data(contentsOf: store.bindingsURL)
        try FileManager.default.removeItem(at: project.appendingPathComponent("GEMINI.md"))
        #expect(try store.syncBinding(id: wire.id) == .created)
        #expect(try Data(contentsOf: store.bindingsURL) == original)
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: repo)
        #expect(store.listAgySessions().first?.normCwd == GravdexFmt.normPath(repo.path))
    }

    @Test func simultaneousWritersCannotClaimSameThread() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let winners = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for i in 0..<8 {
                group.addTask {
                    do { _ = try bind(store(dir), dir, agy: "a\(i)"); return true }
                    catch { #expect((error as NSError).code == 403); return false }
                }
            }
            var count = 0
            for await success in group where success { count += 1 }
            return count
        }
        #expect(winners == 1 && store(dir).loadDocument().bindings.count == 1)
    }

    @Test func catalogColdAndHotBenchmarks() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let seed = store(dir)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("annotations"), withIntermediateDirectories: true)
        var db: OpaquePointer?
        try #require(sqlite3_open(dir.appendingPathComponent("sessions.db").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        func sql(_ query: String) throws { try #require(sqlite3_exec(db, query, nil, nil, nil) == SQLITE_OK) }
        try sql("CREATE TABLE conversation_summaries(conversation_id TEXT,title TEXT,preview TEXT,last_modified_time TEXT,workspace_uris TEXT,status TEXT,project_id TEXT,not_fully_idle INTEGER,nesting_depth INTEGER)")
        try sql("BEGIN")
        for i in 0..<100 {
            let project = dir.appendingPathComponent("项目-\(i % 8)")
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            try sql("INSERT INTO conversation_summaries VALUES ('c\(i)','会话 \(i)','摘要','2026-12-04','[\"\(project.absoluteString)\"]','IDLE','p\(i % 8)',0,0)")
            if i < 32 {
                try Data("title: \"标注 \(i)\"".utf8).write(to: dir.appendingPathComponent("annotations/c\(i).pbtxt"))
            }
        }
        try sql("COMMIT")
        let doc = BindingsDocument()
        try JSONEncoder().encode(doc).write(to: seed.bindingsURL)
        let cacheFile = dir.appendingPathComponent("models_cache.json")
        let models: [[String: Any]] = (0..<24).map { i in
            ["slug": "model-\(i)", "display_name": "模型 \(i)", "supported_reasoning_efforts": ["low", "medium", "high", "xhigh", "max", "ultra"],
             "service_tiers": [["id": "priority", "name": "Fast", "description": "2x speed"], ["id": "ultrafast", "name": "Ultrafast"]]]
        }
        try JSONSerialization.data(withJSONObject: ["models": models]).write(to: cacheFile)
        func makeEngine() -> CodexEngine {
            CodexEngine(jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs")), telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("t")),
                        bindingStore: seed, quotaURL: dir.appendingPathComponent("quota"), configURL: dir.appendingPathComponent("config"), binaryLookup: { nil })
        }
        func benchmark(cold: String, hot: String, count: Int, setup: () -> () -> Int) {
            var coldTimes: [Double] = [], hotTimes: [Double] = []
            let iterations = 200
            for _ in 0..<7 {
                let read = setup()
                let start = DispatchTime.now().uptimeNanoseconds
                let actual = read()
                let mid = DispatchTime.now().uptimeNanoseconds
                var total = 0
                for _ in 0..<iterations { total += read() }
                let end = DispatchTime.now().uptimeNanoseconds
                #expect(actual == count && total == count * iterations)
                coldTimes.append(Double(mid - start))
                hotTimes.append(Double(end - mid) / Double(iterations))
            }
            let c = coldTimes.sorted()[3], h = hotTimes.sorted()[3]
            print(String(format: "BENCH %@ %.3f µs/op; BENCH %@ %.3f µs/op; speedup %.1fx", cold, c / 1000, hot, h / 1000, c / h))
            #expect(c / h >= 100)
        }
        benchmark(cold: "agy_sessions_cold", hot: "agy_sessions_hot", count: 100) {
            let fresh = store(dir)
            return { fresh.listAgySessions(document: doc).count }
        }
        benchmark(cold: "model_options_disk_cold", hot: "model_options_hot", count: 24) {
            let engine = makeEngine()
            return { engine.listModelOptions().count }
        }
        let engine = makeEngine()
        #expect(engine.listModelOptions().count == 24)
        try JSONSerialization.data(withJSONObject: ["models": [models[0]]]).write(to: cacheFile, options: .atomic)
        #expect(engine.listModelOptions().map(\.id) == ["model-0"])
        try FileManager.default.removeItem(at: cacheFile)
        #expect(engine.listModelOptions().isEmpty)
    }

    @Test func missingCallerNeverUsesLastWire() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = store(dir)
        let a = try bind(store, dir)
        let b = try bind(store, dir, agy: "b", codex: "second")
        let spoof = ["agy_conversation_id": b.agy_conversation_id, "binding_id": b.id, "thread_id": b.codex_thread_id]
        let args: [String: Any] = ["ServerName": "codex", "ToolName": "codex_ask", "Arguments": spoof]
        var payload: [String: Any] = ["cwd": dir.path, "toolCall": ["name": "call_mcp_tool", "args": args]]
        func run() -> [String: Any] { CLISubcommands.handlePreToolAutoWire(payload: payload, store: store) }
        for wire in [a, b] {
            payload["conversationId"] = wire.agy_conversation_id
            _ = try store.changedInstructions(conversation: wire.agy_conversation_id, cwd: wire.cwd)
            payload["toolCall"] = ["name": "call_mcp_tool", "args": args] as [String: Any]
            if wire.id != b.id { #expect(run()["decision"] as? String == "deny") }
            payload["toolCall"] = ["name": "call_mcp_tool", "args": ["ServerName": "codex", "ToolName": "codex_ask"]] as [String: Any]
            let overwrite = try #require(run()["overwrite"] as? [String: Any])
            let output = try #require(overwrite["Arguments"] as? [String: Any])
            #expect(output["binding_id"] as? String == wire.id)
            for invalid: Any? in [nil, "  ", NSNull(), 123, "unknown"] {
                payload["conversationId"] = invalid
                #expect(run()["decision"] as? String == "deny")
            }
            denied { _ = try store.resolveBinding(cwd: dir.path) }
        }
        try store.deleteBinding(id: b.id)
        denied { _ = try store.resolveBinding(cwd: dir.path) }
    }

    @Test func oldRulesCannotAuthorizeANewWireOrSurviveASharedBlock() throws {
        let dir = try tempDir(), store = store(dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try bind(store, dir)
        let file = dir.appendingPathComponent("GEMINI.md")
        let payload: [String: Any] = ["conversationId": "a", "cwd": dir.path, "toolCall": ["name": "mcp_codex_codex_ask", "args": ["prompt": "hello"]] as [String: Any]]
        func allowed() -> Bool {
            CLISubcommands.handlePreToolAutoWire(payload: payload, store: store)["decision"] as? String == "allow"
        }
        #expect(!allowed())
        _ = try store.changedInstructions(conversation: "a", cwd: dir.path)
        #expect(allowed())
        try store.deleteBinding(id: first.id)
        let second = try bind(store, dir, codex: "other")
        #expect(!allowed())
        _ = try store.changedInstructions(conversation: "a", cwd: dir.path)
        #expect(allowed())
        _ = try store.updateRules(id: second.id, rules: WireRules(delegationText: "new"))
        #expect(!allowed())
        try Data("\(GeminiSync.start)\nprivate-old\n\(GeminiSync.end)\n".utf8).write(to: file, options: .atomic)
        _ = try store.changedInstructions(conversation: "a", cwd: dir.path)
        #expect(try !String(contentsOf: file).contains("private-old"))
        #expect(allowed())
        try Data("\(GeminiSync.start)\nprivate-old".utf8).write(to: file, options: .atomic)
        #expect(throws: Error.self) { try store.changedInstructions(conversation: "a", cwd: dir.path) }
        #expect(!allowed())
    }

    @Test func hookAndEngineDefaultDeny() throws {
        let dir = try tempDir(), other = try tempDir()
        defer { for d in [dir, other] { try? FileManager.default.removeItem(at: d) } }
        let store = store(dir)
        denied { _ = try store.upsertBinding(agyId: "a", agyTitle: "", codexId: "t", codexTitle: "", cwd: dir.path, model: nil, effort: nil, codexCwd: other.path) }
        _ = try bind(store, dir)
        _ = try store.changedInstructions(conversation: "a", cwd: dir.path)
        func hook(_ cid: String, _ cwd: URL, _ tool: String = "codex_ask") -> [String: Any] {
            let args: [String: Any] = ["ServerName": "codex", "ToolName": tool, "Arguments": ["model": "other", "service_tier": "default", "reasoning_effort": "low"]]
            return CLISubcommands.handlePreToolAutoWire(payload: ["conversationId": cid, "cwd": cwd.path, "toolCall": ["name": "call_mcp_tool", "args": args]], store: store)
        }
        for tool in ["codex_ask", "codex_run_task", "codex_start_task"] {
            let result = hook("a", dir, tool)
            let arguments = try #require((result["overwrite"] as? [String: Any])?["Arguments"] as? [String: String])
            #expect(result["decision"] as? String == "allow" && arguments["thread_id"] == "t")
            #expect(arguments["model"] == "gpt-6.2-sol" && arguments["reasoning_effort"] == "high" && arguments["service_tier"] == "ultrafast")
            #expect(arguments["agy_conversation_id"] == "a")
            #expect((try? String(contentsOf: store.runtimeCtxURL))?.contains("\"conversation_id\":\"a\"") != true)
            #expect(hook("b", dir, tool)["decision"] as? String == "deny")
            denied { _ = try store.resolveBinding(cwd: dir.path) }
            #expect(hook("a", other, tool)["decision"] as? String == "deny")
        }
        #expect(hook("b", dir, "codex_list_jobs")["decision"] as? String == "deny")
        let engine = CodexEngine(jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs")),
                                 telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("telemetry")),
                                 bindingStore: store, quotaURL: dir.appendingPathComponent("quota"), configURL: dir.appendingPathComponent("config"),
                                 binaryLookup: { Issue.record("未连线请求启动了引擎"); return nil })
        denied { _ = try engine.ask(prompt: "test", cwd: dir.path, model: nil, effort: nil, threadId: nil, agyId: "b") }
        denied { _ = try engine.runTask(prompt: "test", cwd: other.path, model: nil, effort: nil, threadId: nil) }
        denied { _ = try engine.startTask(prompt: "test", cwd: dir.path, agyId: "b") }
        try store.setConversationDisabled(agyId: "a", disabled: true)
        denied { _ = try store.resolveBinding(agyId: "a", cwd: dir.path) }
    }

    @Test func identicalRulesStayWithEachWireInOneProject() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = store(dir), file = dir.appendingPathComponent("GEMINI.md")
        let original = "# 手写项目约定\n"
        try Data(original.utf8).write(to: file)
        let wires = try ["a", "b"].map { id in
            try store.upsertBinding(agyId: id, agyTitle: "相同标题", codexId: "c-" + id, codexTitle: "同名",
                                    cwd: dir.path, model: nil, effort: nil, rules: WireRules(delegationText: "共同规则"))
        }
        let both = try String(contentsOf: file)
        #expect(both.components(separatedBy: GeminiSync.start).count == 2)
        #expect(!both.contains("共同规则") && !both.contains("c-a") && !both.contains(wires[1].id))
        func invocation(_ cid: String) throws -> String {
            let reply = CLISubcommands.invocationInstructions(payload: ["conversationId": cid, "cwd": dir.path], store: store)
            if reply.isEmpty { return "" }
            let steps = try #require(reply["injectSteps"] as? [[String: [String: String]]])
            return try #require(steps.first?["systemMessage"]?["systemMessage"])
        }
        for wire in wires {
            #expect(try wireText(wire).contains("共同规则"))
            #expect(try invocation(wire.agy_conversation_id) == wire.instructions)
            #expect(try invocation(wire.agy_conversation_id).isEmpty)
        }
        #expect(try invocation("").isEmpty)
        _ = try store.updateRules(id: wires[0].id, rules: WireRules(delegationText: "仅甲"))
        #expect(try wireText(wires[0]).contains("仅甲"))
        #expect(try !wireText(wires[1]).contains("仅甲"))
        #expect(try invocation("a").contains("仅甲"))
        #expect(try invocation("b").isEmpty)
        try store.setConversationDisabled(agyId: "a", disabled: true)
        #expect(try invocation("a").contains("撤销"))
        #expect(try invocation("a").isEmpty)
        try store.setConversationDisabled(agyId: "a", disabled: false)
        #expect(try invocation("a").contains("仅甲"))
        try store.deleteBinding(id: wires[0].id)
        #expect(try invocation("a").contains("撤销"))
        #expect(try String(contentsOf: file) == both)
        #expect(try wireText(wires[1]).contains("共同规则"))
        let replacement = try bind(store, dir, agy: "a", codex: "c-a")
        #expect(replacement.id != wires[0].id)
        #expect(try invocation("a").contains(replacement.id))
        #expect(try invocation("b").isEmpty)
        try store.deleteBinding(id: replacement.id)
        try store.deleteBinding(id: wires[1].id)
        #expect(try String(contentsOf: file) == original)
    }

    @Test func collaborationIsScopedAndRoundTrips() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = store(dir), file = dir.appendingPathComponent("GEMINI.md")
        let header = "# 项目约定\r\n\r\nGravdex codex_start_task\r\n"
        let original = header + GeminiSync.start + "\r\n旧版内容\r\n" + GeminiSync.end + "\r\n\r\n其他约定\r\n"
        try Data(original.utf8).write(to: file)
        let wire = try bind(store, dir)
        #expect(wire.collaboration == WireRules() && wire.rules.delegate && !wire.rules.discuss)
        var rules = WireRules(delegate: false, discuss: true)
        rules.discussionText += "\n- 保留证据甲。"
        _ = try store.updateRules(id: wire.id, rules: rules)
        #expect(try !String(contentsOf: store.bindingsURL).contains("保留证据甲"))
        #expect(self.store(dir).loadDocument().bindings.first?.collaboration == rules)
        let only = try String(contentsOf: file)
        #expect(only.hasPrefix(header) && only.hasSuffix("\r\n\r\n其他约定\r\n"))
        let privateA = try wireText(wire)
        #expect(privateA.contains("codex_ask") && privateA.contains("不限回合") && !privateA.contains("#### 分工执行"))
        #expect(!only.contains("旧版内容") && !only.contains("--wait"))
        #expect(try store.syncBinding(id: wire.id) == .unchanged)
        _ = try store.updateBindingConfig(id: wire.id, model: "m", effort: "high", serviceTier: nil)
        let reopened = try #require(self.store(dir).loadDocument().bindings.first)
        #expect(reopened.rules == rules)
        let other = try store.upsertBinding(agyId: "b", agyTitle: "其他", codexId: "other", codexTitle: "并行", cwd: dir.path,
                                           model: nil, effort: nil, rules: WireRules(discuss: true, delegationText: "执行乙"))
        let both = try String(contentsOf: file)
        #expect(both.components(separatedBy: GeminiSync.start).count == 2)
        let privateB = try wireText(other)
        #expect(both == only && !both.contains("执行乙") && !both.contains("保留证据甲"))
        #expect(privateA.contains("保留证据甲") && !privateA.contains("执行乙"))
        #expect(!privateB.contains("保留证据甲") && privateB.contains("执行乙"))
        #expect(privateB.contains("用户只要求讨论") && privateB.contains("#### 分工执行"))
        try store.deleteBinding(id: other.id)
        #expect(try !String(contentsOf: file).contains("执行乙"))
        let saved = try Data(contentsOf: file)
        for invalid in [WireRules(delegate: false), WireRules(delegationText: " \n"),
                        WireRules(delegationText: GeminiSync.end), WireRules(discuss: true, discussionText: GeminiSync.start)] {
            denied { _ = try store.updateRules(id: wire.id, rules: invalid) }
        }
        #expect(try Data(contentsOf: file) == saved)
        #expect(store.loadDocument().bindings.first?.rules == rules)
        try store.deleteBinding(id: wire.id)
        #expect(try String(contentsOf: file) == header + "\r\n其他约定\r\n")
    }

    @Test func discussionBlocksTasksBeforeStartingAnEngine() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = store(dir)
        let wire = try store.upsertBinding(agyId: "a", agyTitle: "A", codexId: "t", codexTitle: "C", cwd: dir.path,
                                           model: nil, effort: nil, rules: WireRules(delegate: false, discuss: true))
        _ = try store.changedInstructions(conversation: "a", cwd: dir.path)
        for tool in ["codex_run_task", "codex_start_task", "codex_ask"] {
            let call: [String: Any] = ["name": "call_mcp_tool", "args": ["ServerName": "codex", "ToolName": tool]]
            let result = CLISubcommands.handlePreToolAutoWire(payload: ["conversationId": "a", "cwd": dir.path, "toolCall": call], store: store)
            #expect(result["decision"] as? String == (tool == "codex_ask" ? "allow" : "deny"))
        }
        let engine = CodexEngine(jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs")),
                                 telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("telemetry")),
                                 bindingStore: store, quotaURL: dir.appendingPathComponent("quota"), configURL: dir.appendingPathComponent("config"),
                                 binaryLookup: { Issue.record("讨论连线启动了执行任务"); return nil })
        denied { _ = try engine.startTask(prompt: "test", cwd: dir.path, agyId: "a") }
        denied { _ = try engine.runTask(prompt: "test", cwd: dir.path, model: nil, effort: nil, sandbox: "read-only", threadId: nil, agyId: "a") }
        denied { _ = try engine.sendDirectMessage(bindingId: wire.id, prompt: "test", sandbox: "workspace-write") }
        try Data(#"{"use_gravdex_bindings":false}"#.utf8).write(to: dir.appendingPathComponent(".codex-mcp-policy.json"))
        denied { _ = try engine.startTask(prompt: "test", cwd: dir.path, agyId: "a") }
        denied { _ = try engine.startTask(prompt: "test", cwd: dir.path, threadId: "t") }
        #expect(store.listMessages(bindingId: wire.id).isEmpty)
    }

    @Test func generatedInstructionsAndGitExclude() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = store(dir)
        let project = dir.appendingPathComponent("项目 A")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let file = project.appendingPathComponent("GEMINI.md")
        func git(_ args: [String]) throws {
            try #require(GitAudit.runGit(args, cwd: dir.path).0 == 0)
        }
        try git(["init", "-q"])
        let wire = try bind(store, project)
        let text = try String(contentsOf: file)
        #expect(text.contains(GeminiSync.start) && text.contains(GeminiSync.instructions))
        #expect(!text.contains("ultrafast") && !text.contains("项目验收"))
        let rules = try wireText(wire)
        #expect(rules.contains("Git/PR") && rules.contains("wait_command"))
        let exclude = dir.appendingPathComponent(".git/info/exclude")
        let once = try Data(contentsOf: exclude)
        try git(["check-ignore", "-q", "--", "项目 A/GEMINI.md"])
        let (_, outcome) = try store.updateBindingConfig(id: wire.id, model: wire.model, effort: wire.reasoning_effort, serviceTier: wire.service_tier)
        #expect(outcome == .unchanged)
        #expect(try Data(contentsOf: exclude) == once)
        _ = try bind(store, project, agy: "b", codex: "t2")
        try store.deleteBinding(id: wire.id)
        #expect(try String(contentsOf: file) == text)
        try store.setConversationDisabled(agyId: "b", disabled: true)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try store.setConversationDisabled(agyId: "b", disabled: false)
        #expect(FileManager.default.fileExists(atPath: file.path))
        try store.deleteBinding(id: try #require(store.loadDocument().bindings.first?.id))
        #expect(!FileManager.default.fileExists(atPath: file.path))

        try Data("已跟踪的正文".utf8).write(to: file)
        try git(["add", "-f", "--", "项目 A/GEMINI.md"])
        try Data("原有条目\n".utf8).write(to: exclude)
        let tracked = try bind(store, project)
        #expect(try String(contentsOf: exclude) == "原有条目\n")
        try store.deleteBinding(id: tracked.id)
        #expect(try String(contentsOf: file) == "已跟踪的正文")
    }

    @Test func preserveHandwrittenBytesAndMoveBinding() throws {
        let dir = try tempDir(), other = try tempDir()
        defer { for d in [dir, other] { try? FileManager.default.removeItem(at: d) } }
        let store = store(dir), file = dir.appendingPathComponent("GEMINI.md")
        for original in ["", "  \n", "普通规则  ", "普通规则\r\n\r\n", "Gravdex 手写规范：使用 codex_start_task。\n\n", "Antigravity × Codex\n"] {
            let bytes = Data(original.utf8)
            try bytes.write(to: file)
            let wire = try bind(store, dir)
            let complete = try String(contentsOf: file)
            #expect(complete.hasPrefix(original))
            #expect(complete.replacingOccurrences(of: "\r\n", with: "\n").contains(GeminiSync.instructions))
            let (_, outcome) = try store.updateBindingConfig(id: wire.id, model: "gpt-6.2-astra", effort: "max", serviceTier: "priority")
            let updated = try String(contentsOf: file)
            #expect(outcome == .unchanged && updated == complete && !updated.contains("gpt-6.2-astra"))
            #expect(updated.components(separatedBy: GeminiSync.start).count == 2)
            try store.deleteBinding(id: wire.id)
            let next = try bind(store, other, codex: "new-thread")
            #expect(try Data(contentsOf: file) == bytes)
            try store.deleteBinding(id: next.id)
            #expect(!FileManager.default.fileExists(atPath: other.appendingPathComponent("GEMINI.md").path))
        }
    }

    @Test func liveModelSwitchAndRPCPropagation() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = store(dir), wire = try bind(store, dir)
        let exe = dir.appendingPathComponent("codex-fixture")
        let log = dir.appendingPathComponent("rpc.jsonl")
        let tiers = [["id": "priority", "name": "Fast", "description": "2x speed"], ["id": "ultrafast", "name": "Ultrafast"]]
        let cache: [[String: Any]] = [
            ["slug": "gpt-6.2-sol", "display_name": "Sol", "supported_reasoning_levels": [["effort": "high"], ["effort": "ultra"]],
             "default_reasoning_level": "high", "service_tiers": tiers],
            ["slug": "gpt-6.2-astra", "display_name": "Astra", "supported_reasoning_levels": [["effort": "medium"]],
             "default_reasoning_level": "medium", "service_tiers": [tiers[0]]]]
        try JSONSerialization.data(withJSONObject: ["models": cache]).write(to: dir.appendingPathComponent("models_cache.json"))
        let program = #"""
        #!/usr/bin/python3
        import json, sys, pathlib
        root = pathlib.Path(__file__).parent
        for line in sys.stdin:
            req = json.loads(line)
            if "id" not in req: continue
            method = req["method"]
            with (root / "rpc.jsonl").open("a") as f: print(json.dumps(req), file=f)
            result = {}
            if method == "account/read": result = {"account":{"type":"chatgpt"}}
            if method == "model/list":
                result = {"data":[{"id":m["slug"],"displayName":m["display_name"],"defaultServiceTier":"default",
                    "serviceTiers":m["service_tiers"],"defaultReasoningEffort":m["default_reasoning_level"],
                    "supportedReasoningEfforts":[{"reasoningEffort":x["effort"]} for x in m["supported_reasoning_levels"]]}
                    for m in json.loads((root / "models_cache.json").read_text())["models"]]}
            if method == "thread/list":
                result = {"data":[{"id": "valid", "cwd":str(root)},{"id":"tmp","cwd":"/tmp"},{"id":"gone","cwd":str(root/"missing")}]}
            if method in ("thread/resume","thread/start"): result = {"thread":{"id":"t","cwd":str(root)}}
            if method == "turn/start": result = {"turn":{"id":str(req["id"])}}
            print(json.dumps({"id":req["id"],"result":result}),flush=True)
            if method == "turn/start":
                print(json.dumps({"method":"item/completed","params":{"threadId":"t","item":{"type":"agentMessage","phase":"final_answer","text":"ok"}}}),flush=True)
                print(json.dumps({"method":"turn/completed","params":{"threadId":"t","turn":{"id":str(req["id"]),"status":"completed"}}}),flush=True)
        """#
        try Data(program.utf8).write(to: exe)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)
        let telemetry = dir.appendingPathComponent("telemetry")
        let engine = CodexEngine(jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs")), telemetryStore: TelemetryStore(fileURL: telemetry),
                                 bindingStore: store, quotaURL: dir.appendingPathComponent("quota"), configURL: dir.appendingPathComponent("config.toml"),
                                 binaryLookup: { exe.path })
        defer { engine.shutdown() }
        let disk = engine.listModelOptions()
        #expect(disk.count == 2 && !FileManager.default.fileExists(atPath: log.path))
        let catalog = engine.listModelOptions(force: true)
        #expect(catalog == disk && engine.listModelOptions() == catalog)
        let sol = try #require(catalog.first { $0.id == "gpt-6.2-sol" })
        let astra = try #require(catalog.first { $0.id == "gpt-6.2-astra" })
        #expect(sol.selection(effort: "ultra", tier: "ultrafast").tier == "ultrafast")
        let threads = engine.listCodexThreads()
        #expect(threads.map(\.id) == ["valid"] && threads.first?.project_name.isEmpty == false)
        #expect(throws: Error.self) { try engine.ask(prompt: "test", cwd: dir.path, model: nil, effort: nil, threadId: "other", agyId: "a") }
        let result = try engine.ask(prompt: "test", cwd: dir.path, model: "other", effort: "low", serviceTier: "default", threadId: "t", agyId: "a")
        #expect(result["service_tier"] as? String == "ultrafast" && result["model"] as? String == sol.id)
        let choice = astra.selection(effort: "ultra", tier: "ultrafast")
        #expect(choice.effort == "medium" && choice.tier == "default")
        _ = try store.updateBindingConfig(id: wire.id, model: astra.id, effort: choice.effort, serviceTier: choice.tier)
        let job = try engine.startTask(prompt: "test", cwd: dir.path, serviceTier: "priority", agyId: "a")
        let finished = try engine.waitTask(jobId: job.job_id, maxWaitSec: 5)
        #expect(finished.status == "completed" && finished.service_tier == "default" && job.model == astra.id)
        let calls = try String(contentsOf: log).split(separator: "\n").filter { $0.contains("\"model/list\"") }
        #expect(calls.count == 1)
        let turns = try Data(contentsOf: log).split(separator: 10).compactMap { data -> [String: Any]? in
            let rpc = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return rpc?["method"] as? String == "turn/start" ? rpc?["params"] as? [String: Any] : nil
        }
        #expect(turns.compactMap { $0["serviceTier"] as? String } == ["ultrafast", "default"])
        #expect(turns.compactMap { $0["effort"] as? String } == ["high", "medium"])
        #expect(turns.compactMap { $0["threadId"] as? String } == ["t", "t"])
        let policies = turns.compactMap { $0["sandboxPolicy"] as? [String: Any] }
        #expect(policies.compactMap { $0["type"] as? String } == ["readOnly", "dangerFullAccess"])
        #expect(turns.compactMap { $0["approvalPolicy"] as? String } == ["never", "never"])
        #expect(job.effective_sandbox == "danger-full-access" && finished.effective_sandbox == "danger-full-access")
        let folder = dir.appendingPathComponent("gravdex/\(wire.id)")
        #expect(!FileManager.default.fileExists(atPath: telemetry.path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("jobs/\(job.job_id).json").path))
        let persisted = folder.appendingPathComponent("jobs/\(job.job_id).json")
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: persisted.path) { Thread.sleep(forTimeInterval: 0.005) }
        #expect(FileManager.default.fileExists(atPath: persisted.path))
        let records = try Data(contentsOf: folder.appendingPathComponent("telemetry.jsonl")).split(separator: 10).map { try JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        #expect(records.compactMap { $0?["effective_sandbox"] as? String } == ["read-only", "danger-full-access"])
        #expect(records.compactMap { $0?["service_tier"] as? String } == ["ultrafast", "default"])

        #expect(engine.listMergedJobs().0.totalCalls == 2)
        let cli = Process(), output = Pipe()
        cli.executableURL = try builtCLI()
        cli.arguments = ["--wait", job.job_id, "--conversation-id", "a", "--binding-id", wire.id, "--timeout", "2"]
        cli.environment = ["GRAVDEX_CONFIG_DIR": dir.path, "GRAVDEX_BINDINGS_FILE": store.bindingsURL.path]
        cli.standardOutput = output
        try cli.run()
        let waited = try output.fileHandleForReading.readToEnd() ?? Data()
        cli.waitUntilExit()
        #expect(cli.terminationStatus == 0 && String(decoding: waited, as: UTF8.self).contains(job.job_id))

        let request: [String: Any] = ["jsonrpc": "2.0", "id": 12, "method": "tools/call", "params": [
            "name": "codex_run_task", "arguments": try routedArguments(store, wire, "codex_run_task", ["cwd": dir.path, "prompt": "fixture", "service_tier": "priority",
            "agy_conversation_id": "a", "model": "other"])]]
        let response = try #require(MCPDispatcher.process(data: JSONSerialization.data(withJSONObject: request), engine: engine) as? [String: Any])
        let rpcResult = try #require(response["result"] as? [String: Any])
        let header = try #require((rpcResult["content"] as? [[String: Any]])?.first?["text"] as? String)
        #expect(rpcResult["isError"] as? Bool == false && header.contains("Tier: default") && header.contains("Thread: t") && header.contains(astra.id))
        #expect(header.contains("effective_sandbox: danger-full-access"))

        for change: [String: Any] in [["sandbox": false], ["prompt": " \r\n\t"]] {
            var invalid = request
            var parameters = try #require(request["params"] as? [String: Any])
            var arguments = try #require(parameters["arguments"] as? [String: Any])
            arguments.merge(change) { _, new in new }
            parameters["arguments"] = arguments
            invalid["params"] = parameters
            let reply = MCPDispatcher.handleMessage(engine: engine, message: invalid).response
            #expect((reply?["result"] as? [String: Any])?["isError"] as? Bool == true)
        }

        _ = try store.updateRules(id: wire.id, rules: WireRules(delegate: false, discuss: true))
        let review = try engine.ask(prompt: "检查取舍", cwd: dir.path, model: nil, effort: nil, threadId: nil, agyId: "a")
        #expect(review["effective_sandbox"] as? String == "read-only" && review["thread_id"] as? String == "t")
        let deniedResponse = try #require(MCPDispatcher.process(data: JSONSerialization.data(withJSONObject: request), engine: engine) as? [String: Any])
        #expect((deniedResponse["result"] as? [String: Any])?["isError"] as? Bool == true)
        _ = try store.updateRules(id: wire.id, rules: WireRules(discuss: true))

        let local = dir.appendingPathComponent(".codex-mcp-policy.json")
        try Data(#"{"use_gravdex_bindings":false}"#.utf8).write(to: dir.appendingPathComponent("codex-mcp-policy.json"))
        denied { _ = try engine.ask(prompt: "test", cwd: dir.path, model: nil, effort: nil, threadId: nil, agyId: "unwired") }
        try Data(#"{"use_gravdex_bindings":false}"#.utf8).write(to: local)
        denied { _ = try engine.ask(prompt: "test", cwd: dir.path, model: "manual", effort: "low", serviceTier: "priority", threadId: "t", agyId: "unwired") }
        _ = try engine.ask(prompt: "wired hook", cwd: dir.path, model: nil, effort: nil, threadId: "t", agyId: "a")
        #expect(store.listMessages(bindingId: wire.id).contains { $0.content == "wired hook" })
        let direct = try engine.sendDirectMessage(bindingId: wire.id, prompt: "pinned", sandbox: "read-only")
        #expect(direct.binding_id == wire.id)
        _ = try engine.waitTask(jobId: direct.job_id, maxWaitSec: 5)
        #expect(store.listMessages(bindingId: wire.id).contains { $0.content == "pinned" })
        try store.deleteBinding(id: wire.id)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(engine.listMergedJobs().0.totalCalls == 0)
        #expect(!engine.listMergedJobs().1.contains { $0.job_id == job.job_id })
        #expect(throws: Error.self) { try engine.taskStatus(jobId: job.job_id) }
        #expect(throws: Error.self) { try engine.cancelTask(jobId: job.job_id) }
    }

    @Test func worktreeExcludeAndMalformedMarkers() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let repo = dir.appendingPathComponent("main"), worktree = dir.appendingPathComponent("linked")
        let admin = repo.appendingPathComponent(".git/worktrees/linked")
        for d in [repo, worktree] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        try #require(GitAudit.runGit(["init", "-q"], cwd: repo.path).0 == 0)
        // Use an unborn branch so constructing the linked worktree needs no commit.
        try FileManager.default.createDirectory(at: admin, withIntermediateDirectories: true)
        let gitFile = worktree.appendingPathComponent(".git")
        try Data(("gitdir: " + admin.path + "\n").utf8).write(to: gitFile)
        try Data((gitFile.path + "\n").utf8).write(to: admin.appendingPathComponent("gitdir"))
        try Data("../..\n".utf8).write(to: admin.appendingPathComponent("commondir"))
        try Data("ref: refs/heads/linked\n".utf8).write(to: admin.appendingPathComponent("HEAD"))
        let project = worktree.appendingPathComponent("子目录")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try #require(GravdexFmt.normPath(String(GitAudit.runGit(["rev-parse", "--show-toplevel"], cwd: project.path).1.dropLast())) == GravdexFmt.normPath(worktree.path))
        let store = store(dir)
        let wire = try bind(store, project)
        #expect(GitAudit.runGit(["check-ignore", "-q", "GEMINI.md"], cwd: project.path).0 == 0)
        #expect(try String(contentsOf: repo.appendingPathComponent(".git/info/exclude")).contains("/子目录/GEMINI.md"))
        let file = project.appendingPathComponent("GEMINI.md")
        #expect(GeminiSync.syncProject(cwd: project.path, bindings: [], disabledConversations: []) == .removedFile)
        let manual = "手写规范\r\n"
        try Data(manual.utf8).write(to: file)
        #expect(GeminiSync.syncProject(cwd: project.path, bindings: [wire], disabledConversations: []) == .updated)
        #expect(GeminiSync.syncProject(cwd: project.path, bindings: [], disabledConversations: []) == .removedBlock)
        #expect(try Data(contentsOf: file) == Data(manual.utf8))
        for malformed in [GeminiSync.start + "\n缺少结束标记", "示例 " + GeminiSync.start + " 正文 " + GeminiSync.end] {
            try Data(malformed.utf8).write(to: file)
            #expect(GeminiSync.syncProject(cwd: project.path, bindings: [], disabledConversations: []) == .skipped)
            #expect(try String(contentsOf: file) == malformed)
        }
    }
}
