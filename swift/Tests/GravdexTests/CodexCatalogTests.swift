import Foundation
import SQLite3
import Testing
@testable import GravdexCore

@Suite struct CodexCatalogTests {
    private func makeSQLite(_ url: URL, statements: [String]) throws {
        var db: OpaquePointer?
        try #require(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        for sql in statements {
            try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        }
    }

    private func sqlEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "'", with: "''")
    }

    private func jsonString(_ object: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private func makeStore(_ dir: URL) -> BindingStore {
        BindingStore(
            bindingsURL: dir.appendingPathComponent("bindings.json"),
            agySessionsURL: dir.appendingPathComponent("sessions.json"),
            messagesURL: dir.appendingPathComponent("messages"),
            runtimeCtxURL: dir.appendingPathComponent("ctx"),
            projectsDir: dir.appendingPathComponent("projects"),
            databaseURL: dir.appendingPathComponent("sessions.db"),
            annotationsDir: dir.appendingPathComponent("annotations")
        )
    }

    @Test func codexCatalogResolvesReassignedRenamedAndProjectlessThreads() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let codexHome = dir.appendingPathComponent("codex-home", isDirectory: true)
        let scratchDir = dir.appendingPathComponent("Documents/Codex", isDirectory: true)
        let scratchChat1 = scratchDir.appendingPathComponent("2026-09-30/mac-mini-ip-192-168-101", isDirectory: true)
        let scratchChat2 = scratchDir.appendingPathComponent("2026-11-18/trekly-thread", isDirectory: true)
        let scratchChat3 = scratchDir.appendingPathComponent("2026-12-01/unlisted-scratch", isDirectory: true)

        let transcribeDir = dir.appendingPathComponent("PROJ/transcribe_app", isDirectory: true)
        let treklyDir = dir.appendingPathComponent("PROJ/trekly_app", isDirectory: true)
        let qwenNewDir = dir.appendingPathComponent("PROJ/qwen3-tts-macmini-local", isDirectory: true)
        let qwenOldMissing = dir.appendingPathComponent("PROJ/qwen3-tts", isDirectory: true)
        let workDir = dir.appendingPathComponent("PROJ/work-and-cv", isDirectory: true)
        let obsidianDir = dir.appendingPathComponent("Documents/Obsidian", isDirectory: true)

        for d in [codexHome, scratchChat1, scratchChat2, scratchChat3, transcribeDir, treklyDir, qwenNewDir, workDir, obsidianDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        // Populate state_5.sqlite with WAL mode enabled.
        let stateURL = codexHome.appendingPathComponent("state_5.sqlite")
        try makeSQLite(stateURL, statements: [
            "PRAGMA journal_mode=WAL;",
            "CREATE TABLE projects(id TEXT PRIMARY KEY, name TEXT, position INTEGER);",
            "CREATE TABLE project_roots(project_id TEXT, position INTEGER, path TEXT);",
            "CREATE TABLE threads(id TEXT PRIMARY KEY, cwd TEXT, project_id TEXT, archived INTEGER, attached_thread_parent_id TEXT, updated_at INTEGER);",
            "INSERT INTO projects VALUES ('p-trekly','trekly_app',0);",
            "INSERT INTO projects VALUES ('p-transcribe','transcribe_app',1);",
            "INSERT INTO projects VALUES ('p-qwen','qwen3-tts-macmini-local',2);",
            "INSERT INTO projects VALUES ('p-work','work-and-cv',3);",
            "INSERT INTO project_roots VALUES ('p-trekly',0,'\(sqlEscape(treklyDir.path))');",
            "INSERT INTO project_roots VALUES ('p-transcribe',0,'\(sqlEscape(transcribeDir.path))');",
            "INSERT INTO project_roots VALUES ('p-transcribe',1,'\(sqlEscape(treklyDir.path))');",
            "INSERT INTO project_roots VALUES ('p-qwen',0,'\(sqlEscape(qwenNewDir.path))');",
            "INSERT INTO project_roots VALUES ('p-work',0,'\(sqlEscape(workDir.path))');",
            "INSERT INTO project_roots VALUES ('p-work',1,'\(sqlEscape(obsidianDir.path))');",
            "INSERT INTO threads VALUES ('t-transcribe','\(sqlEscape(transcribeDir.path))',NULL,0,NULL,300);",
            "INSERT INTO threads VALUES ('t-qwen','\(sqlEscape(qwenOldMissing.path))',NULL,0,NULL,400);",
            "INSERT INTO threads VALUES ('t-projectless','\(sqlEscape(scratchChat2.path))',NULL,0,NULL,500);",
            "INSERT INTO threads VALUES ('t-scratch-unlisted','\(sqlEscape(scratchChat3.path))',NULL,0,NULL,450);",
            "INSERT INTO threads VALUES ('t-archived','\(sqlEscape(treklyDir.path))',NULL,1,NULL,600);",
            "INSERT INTO threads VALUES ('t-attached','\(sqlEscape(transcribeDir.path))',NULL,0,'t-transcribe',700);",
            "INSERT INTO threads VALUES ('t-obsidian','\(sqlEscape(obsidianDir.path))',NULL,0,NULL,250);",
            "INSERT INTO threads VALUES ('t-unassigned-trekly','\(sqlEscape(treklyDir.path))',NULL,0,NULL,200);",
        ])

        // Populate .codex-global-state.sqlite with legacy project IDs & thread assignments.
        let globalSQLiteURL = codexHome.appendingPathComponent(".codex-global-state.sqlite")
        let localProjects: [String: Any] = [
            "legacy-transcribe": ["id": "legacy-transcribe", "name": "transcribe_app", "rootPaths": [transcribeDir.path, treklyDir.path]],
            "legacy-qwen": ["id": "legacy-qwen", "name": "qwen3-tts-macmini-local", "rootPaths": [qwenNewDir.path]],
            "legacy-work": ["id": "legacy-work", "name": "work-and-cv", "rootPaths": [workDir.path, obsidianDir.path]],
        ]
        let legacyMap: [String: Any] = [
            "local:" + codexHome.path: [
                "legacy-transcribe": "p-transcribe",
                "legacy-qwen": "p-qwen",
                "legacy-work": "p-work",
            ],
        ]
        let assignments: [String: Any] = [
            "t-transcribe": ["projectKind": "local", "projectId": "legacy-transcribe"],
            "t-qwen": ["projectKind": "local", "projectId": "legacy-qwen"],
            "t-obsidian": ["projectKind": "local", "projectId": "legacy-work"],
            "t-cloud": ["projectKind": "chatgpt", "projectId": "g-p-cloud"],
        ]
        let projectless = ["t-projectless"]

        try makeSQLite(globalSQLiteURL, statements: [
            "CREATE TABLE settings(scope TEXT, key TEXT, value TEXT);",
            "INSERT INTO settings VALUES ('global','local-projects','\(sqlEscape(try jsonString(localProjects)))');",
            "INSERT INTO settings VALUES ('global','app-server-project-id-by-legacy-project-id-by-host','\(sqlEscape(try jsonString(legacyMap)))');",
            "INSERT INTO settings VALUES ('global','thread-project-assignments','\(sqlEscape(try jsonString(assignments)))');",
            "INSERT INTO settings VALUES ('global','projectless-thread-ids','\(sqlEscape(try jsonString(projectless)))');",
        ])

        let catalog = CodexCatalog(codexHome: codexHome, projectlessScratchDir: scratchDir)

        // 1. Stale rollout cwd (treklyDir) for t-transcribe resolves to transcribeDir + transcribe_app.
        let rTranscribe = try #require(catalog.resolveThread(
            id: "t-transcribe", rpcCwd: treklyDir.path, rpcProjectId: nil, rpcProjectName: nil, rpcUpdatedAt: 100, agyProjectsByNormPath: [:]
        ))
        #expect(rTranscribe.normCwd == GravdexFmt.normPath(transcribeDir.path))
        #expect(rTranscribe.projectName == "transcribe_app")
        #expect(rTranscribe.cwdChangedFromRPC == true)
        #expect(rTranscribe.updatedAt == 300)

        // 2. Renamed/deleted cwd for t-qwen resolves to assigned qwen3-tts-macmini-local root.
        let rQwen = try #require(catalog.resolveThread(
            id: "t-qwen", rpcCwd: scratchChat1.path, rpcProjectId: nil, rpcProjectName: nil, rpcUpdatedAt: 350, agyProjectsByNormPath: [:]
        ))
        #expect(rQwen.normCwd == GravdexFmt.normPath(qwenNewDir.path))
        #expect(rQwen.projectName == "qwen3-tts-macmini-local")
        #expect(rQwen.cwdChangedFromRPC == true)
        #expect(rQwen.updatedAt == 400)

        // 3. Projectless, scratch, archived, and attached threads are excluded.
        #expect(catalog.resolveThread(id: "t-projectless", rpcCwd: scratchChat2.path, rpcProjectId: nil, rpcProjectName: nil, rpcUpdatedAt: 500, agyProjectsByNormPath: [:]) == nil)
        #expect(catalog.resolveThread(id: "t-scratch-unlisted", rpcCwd: scratchChat3.path, rpcProjectId: nil, rpcProjectName: nil, rpcUpdatedAt: 450, agyProjectsByNormPath: [:]) == nil)
        #expect(catalog.resolveThread(id: "t-archived", rpcCwd: treklyDir.path, rpcProjectId: nil, rpcProjectName: nil, rpcUpdatedAt: 600, agyProjectsByNormPath: [:]) == nil)
        #expect(catalog.resolveThread(id: "t-attached", rpcCwd: transcribeDir.path, rpcProjectId: nil, rpcProjectName: nil, rpcUpdatedAt: 700, agyProjectsByNormPath: [:]) == nil)

        // 4. Unclaimed secondary root (Obsidian under work-and-cv) stays valid under work-and-cv.
        let rObsidian = try #require(catalog.resolveThread(
            id: "t-obsidian", rpcCwd: obsidianDir.path, rpcProjectId: nil, rpcProjectName: nil, rpcUpdatedAt: 250, agyProjectsByNormPath: [:]
        ))
        #expect(rObsidian.normCwd == GravdexFmt.normPath(obsidianDir.path))
        #expect(rObsidian.projectName == "work-and-cv")
        #expect(rObsidian.cwdChangedFromRPC == false)

        // 5. Unassigned thread in treklyDir maps to trekly_app (primary root), NOT transcribe_app (secondary root).
        let rUnassignedTrekly = try #require(catalog.resolveThread(
            id: "t-unassigned-trekly", rpcCwd: treklyDir.path, rpcProjectId: nil, rpcProjectName: nil, rpcUpdatedAt: 200, agyProjectsByNormPath: [:]
        ))
        #expect(rUnassignedTrekly.normCwd == GravdexFmt.normPath(treklyDir.path))
        #expect(rUnassignedTrekly.projectName == "trekly_app")

        // 6. matchThreadProject allows transcribeDir for t-transcribe, rejects treklyDir (owned as primary by trekly_app).
        #expect(catalog.matchThreadProject(threadId: "t-transcribe", targetNormCwd: GravdexFmt.normPath(transcribeDir.path)).match == .assignedMatch)
        #expect(catalog.matchThreadProject(threadId: "t-transcribe", targetNormCwd: GravdexFmt.normPath(treklyDir.path)).match == .assignedMismatch)
        #expect(catalog.matchThreadProject(threadId: "t-qwen", targetNormCwd: GravdexFmt.normPath(qwenNewDir.path)).match == .assignedMatch)
        #expect(catalog.matchThreadProject(threadId: "t-qwen", targetNormCwd: GravdexFmt.normPath(treklyDir.path)).match == .assignedMismatch)

        // 7. If transcribeDir (roots[0]) is deleted on disk, t-transcribe must NOT hijack treklyDir (roots[1], owned by trekly_app).
        try FileManager.default.removeItem(at: transcribeDir)
        #expect(catalog.matchThreadProject(threadId: "t-transcribe", targetNormCwd: GravdexFmt.normPath(treklyDir.path)).match == .unassigned)
        // Re-create transcribeDir and verify live SQLite global-state mutation invalidates cache immediately.
        try FileManager.default.createDirectory(at: transcribeDir, withIntermediateDirectories: true)
        let updatedAssignments: [String: Any] = [
            "t-transcribe": ["projectKind": "local", "projectId": "legacy-qwen"],
            "t-qwen": ["projectKind": "local", "projectId": "legacy-qwen"],
            "t-obsidian": ["projectKind": "local", "projectId": "legacy-work"],
        ]
        try makeSQLite(globalSQLiteURL, statements: [
            "UPDATE settings SET value='\(sqlEscape(try jsonString(updatedAssignments)))' WHERE scope='global' AND key='thread-project-assignments';",
        ])
        let moved = try #require(catalog.resolveThread(
            id: "t-transcribe", rpcCwd: transcribeDir.path, rpcProjectId: nil, rpcProjectName: nil, rpcUpdatedAt: 300, agyProjectsByNormPath: [:]
        ))
        #expect(moved.normCwd == GravdexFmt.normPath(qwenNewDir.path) && moved.projectName == "qwen3-tts-macmini-local")
    }

    @Test func codexCatalogLegacyJsonFallbackAndStateVersionDiscovery() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let codexHome = dir.appendingPathComponent("codex-home", isDirectory: true)
        let projectV6 = dir.appendingPathComponent("PROJ/project-v6", isDirectory: true)
        let projectLegacy = dir.appendingPathComponent("PROJ/project-legacy", isDirectory: true)
        for d in [codexHome, projectV6, projectLegacy] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        // state_5.sqlite has old project name; state_6.sqlite has newer schema version and must win.
        try makeSQLite(codexHome.appendingPathComponent("state_5.sqlite"), statements: [
            "CREATE TABLE projects(id TEXT PRIMARY KEY, name TEXT, position INTEGER);",
            "CREATE TABLE project_roots(project_id TEXT, position INTEGER, path TEXT);",
            "CREATE TABLE threads(id TEXT PRIMARY KEY, cwd TEXT, project_id TEXT, archived INTEGER, updated_at INTEGER);",
            "INSERT INTO projects VALUES ('p6','old-v5-name',0);",
            "INSERT INTO project_roots VALUES ('p6',0,'\(sqlEscape(projectV6.path))');",
            "INSERT INTO threads VALUES ('t-v6','\(sqlEscape(projectV6.path))','p6',0,100);",
        ])
        try makeSQLite(codexHome.appendingPathComponent("state_6.sqlite"), statements: [
            "CREATE TABLE projects(id TEXT PRIMARY KEY, name TEXT, position INTEGER);",
            "CREATE TABLE project_roots(project_id TEXT, position INTEGER, path TEXT);",
            "CREATE TABLE threads(id TEXT PRIMARY KEY, cwd TEXT, project_id TEXT, archived INTEGER, updated_at INTEGER);",
            "INSERT INTO projects VALUES ('p6','new-v6-name',0);",
            "INSERT INTO project_roots VALUES ('p6',0,'\(sqlEscape(projectV6.path))');",
            "INSERT INTO threads VALUES ('t-v6','\(sqlEscape(projectV6.path))','p6',0,200);",
        ])

        // Legacy .codex-global-state.json without .sqlite.
        let legacyJSON: [String: Any] = [
            "local-projects": [
                "lp-1": ["id": "lp-1", "name": "legacy-project", "rootPaths": [projectLegacy.path]],
            ],
            "thread-project-assignments": [
                "t-legacy": ["projectKind": "local", "projectId": "lp-1"],
            ],
            "projectless-thread-ids": ["t-dropped"],
        ]
        try JSONSerialization.data(withJSONObject: legacyJSON)
            .write(to: codexHome.appendingPathComponent(".codex-global-state.json"))

        let catalog = CodexCatalog(codexHome: codexHome)
        let r6 = try #require(catalog.resolveThread(
            id: "t-v6", rpcCwd: projectV6.path, rpcProjectId: nil, rpcProjectName: nil, rpcUpdatedAt: 100, agyProjectsByNormPath: [:]
        ))
        #expect(r6.projectName == "new-v6-name" && r6.updatedAt == 200)

        let rLegacy = try #require(catalog.resolveThread(
            id: "t-legacy", rpcCwd: "/nonexistent/old-dir", rpcProjectId: nil, rpcProjectName: nil, rpcUpdatedAt: 50, agyProjectsByNormPath: [:]
        ))
        #expect(rLegacy.normCwd == GravdexFmt.normPath(projectLegacy.path) && rLegacy.projectName == "legacy-project")

        #expect(catalog.resolveThread(
            id: "t-dropped", rpcCwd: projectLegacy.path, rpcProjectId: nil, rpcProjectName: nil, rpcUpdatedAt: 50, agyProjectsByNormPath: [:]
        ) == nil)

        // Once .codex-global-state.sqlite exists with a settings table (even empty), stale .codex-global-state.json must NOT be resurrected.
        try makeSQLite(codexHome.appendingPathComponent(".codex-global-state.sqlite"), statements: [
            "CREATE TABLE settings(scope TEXT, key TEXT, value TEXT);",
        ])
        #expect(catalog.resolveThread(
            id: "t-legacy", rpcCwd: "/nonexistent/old-dir", rpcProjectId: nil, rpcProjectName: nil, rpcUpdatedAt: 50, agyProjectsByNormPath: [:]
        ) == nil)
        #expect(catalog.resolveThread(
            id: "t-dropped", rpcCwd: projectLegacy.path, rpcProjectId: nil, rpcProjectName: nil, rpcUpdatedAt: 50, agyProjectsByNormPath: [:]
        )?.normCwd == GravdexFmt.normPath(projectLegacy.path))
    }

    @Test func codexEngineFallbackDedupAndAssignedResumeCwd() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let codexHome = dir.appendingPathComponent("codex-home", isDirectory: true)
        let scratchDir = dir.appendingPathComponent("Documents/Codex", isDirectory: true)
        let scratchOld = scratchDir.appendingPathComponent("2026-09-30/mac-mini", isDirectory: true)
        let qwenNew = dir.appendingPathComponent("PROJ/qwen3-tts-macmini-local", isDirectory: true)
        let qwenOldMissing = dir.appendingPathComponent("PROJ/qwen3-tts", isDirectory: true)
        let treklyDir = dir.appendingPathComponent("PROJ/trekly_app", isDirectory: true)
        for d in [codexHome, scratchOld, qwenNew, treklyDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }

        try makeSQLite(codexHome.appendingPathComponent("state_5.sqlite"), statements: [
            "CREATE TABLE projects(id TEXT PRIMARY KEY, name TEXT, position INTEGER);",
            "CREATE TABLE project_roots(project_id TEXT, position INTEGER, path TEXT);",
            "CREATE TABLE threads(id TEXT PRIMARY KEY, cwd TEXT, project_id TEXT, archived INTEGER, attached_thread_parent_id TEXT, updated_at INTEGER);",
            "INSERT INTO projects VALUES ('p-qwen','qwen3-tts-macmini-local',0);",
            "INSERT INTO projects VALUES ('p-trekly','trekly_app',1);",
            "INSERT INTO project_roots VALUES ('p-qwen',0,'\(sqlEscape(qwenNew.path))');",
            "INSERT INTO project_roots VALUES ('p-trekly',0,'\(sqlEscape(treklyDir.path))');",
            "INSERT INTO threads VALUES ('t-qwen','\(sqlEscape(qwenOldMissing.path))',NULL,0,NULL,900);",
            "INSERT INTO threads VALUES ('t-trekly','\(sqlEscape(treklyDir.path))',NULL,0,NULL,950);",
        ])
        try makeSQLite(codexHome.appendingPathComponent(".codex-global-state.sqlite"), statements: [
            "CREATE TABLE settings(scope TEXT, key TEXT, value TEXT);",
            "INSERT INTO settings VALUES ('global','local-projects','\(sqlEscape(try jsonString(["leg-qwen": ["id": "leg-qwen", "name": "qwen3-tts-macmini-local", "rootPaths": [qwenNew.path]]])))');",
            "INSERT INTO settings VALUES ('global','thread-project-assignments','\(sqlEscape(try jsonString(["t-qwen": ["projectKind": "local", "projectId": "leg-qwen"]])))');",
            "INSERT INTO settings VALUES ('global','projectless-thread-ids','[\"t-pless\"]');",
        ])

        let exe = dir.appendingPathComponent("codex-legacy-fixture")
        let log = dir.appendingPathComponent("rpc.jsonl")
        let program = """
        #!/usr/bin/python3
        import json, sys, pathlib
        root = pathlib.Path(__file__).parent
        for line in sys.stdin:
            req = json.loads(line)
            if "id" not in req: continue
            method = req["method"]
            params = req.get("params") or {}
            with (root / "rpc.jsonl").open("a") as f: print(json.dumps(req), file=f)
            if method == "account/read":
                print(json.dumps({"id": req["id"], "result": {"account": {"type": "chatgpt"}}}), flush=True)
            elif method == "thread/list":
                if params.get("useStateDbOnly"):
                    print(json.dumps({"id": req["id"], "error": {"code": -32602, "message": "unknown field useStateDbOnly"}}), flush=True)
                else:
                    print(json.dumps({"id": req["id"], "result": {"data": [
                        {"id": "t-trekly", "name": "Trekly-Old", "cwd": "\(treklyDir.path)", "updatedAt": 100, "gitInfo": {"branch": "old"}},
                        {"id": "t-trekly", "name": "Trekly", "cwd": "\(treklyDir.path)", "updatedAt": 800, "gitInfo": {"branch": "main"}},
                        {"id": "t-qwen", "name": "Qwen", "cwd": "\(scratchOld.path)", "updatedAt": 700, "gitInfo": {"branch": "stale-branch"}},
                        {"id": "t-pless", "name": "Chat", "cwd": "\(scratchOld.path)", "updatedAt": 950},
                    ]}}), flush=True)
            elif method == "thread/resume":
                resumed_cwd = params.get("cwd") or "\(qwenOldMissing.path)"
                print(json.dumps({"id": req["id"], "result": {"thread": {"id": params["threadId"], "cwd": resumed_cwd}}}), flush=True)
            elif method == "turn/start":
                print(json.dumps({"id": req["id"], "result": {"turn": {"id": "turn-1"}}}), flush=True)
                print(json.dumps({"method":"item/completed","params":{"threadId":params["threadId"],"item":{"type":"agentMessage","phase":"final_answer","text":"ok"}}}),flush=True)
                print(json.dumps({"method": "turn/completed", "params": {"threadId": params["threadId"], "turn": {"id": "turn-1", "status": "completed"}}}), flush=True)
            else:
                print(json.dumps({"id": req["id"], "result": {}}), flush=True)
        """
        try Data(program.utf8).write(to: exe)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)

        let store = makeStore(dir)
        let engine = CodexEngine(
            jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs")),
            telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("telemetry.jsonl")),
            bindingStore: store,
            quotaURL: dir.appendingPathComponent("quota.json"),
            configURL: codexHome.appendingPathComponent("config.toml"),
            codexCatalog: CodexCatalog(codexHome: codexHome, projectlessScratchDir: scratchDir),
            binaryLookup: { exe.path }
        )
        defer { engine.shutdown() }

        // 1. Legacy thread/list fallback works, deduplicates t-trekly picking newer RPC shard even when state_5.updated_at is higher, resolves t-qwen to qwenNew, clears stale branch, excludes t-pless.
        let threads = engine.listCodexThreads(limit: 20, force: true)
        #expect(threads.map(\.id) == ["t-trekly", "t-qwen"])
        let qwen = try #require(threads.first { $0.id == "t-qwen" })
        #expect(qwen.normCwd == GravdexFmt.normPath(qwenNew.path))
        #expect(qwen.project_name == "qwen3-tts-macmini-local")
        #expect(qwen.branch == "")
        let trekly = try #require(threads.first { $0.id == "t-trekly" })
        #expect(trekly.name == "Trekly" && trekly.branch == "main" && trekly.updated_at == 950)

        // 2. Wire t-qwen to qwenNew and execute ask(): thread/resume must receive cwd=qwenNew and succeed.
        _ = try store.upsertBinding(
            agyId: "agy-qwen", agyTitle: "Qwen", codexId: "t-qwen", codexTitle: "Qwen",
            cwd: qwenNew.path, model: "gpt-6.2-sol", effort: "low", codexCwd: qwen.cwd
        )
        let askResult = try engine.ask(prompt: "ping", cwd: qwenNew.path, model: nil, effort: nil, threadId: nil, agyId: "agy-qwen")
        #expect(askResult["thread_id"] as? String == "t-qwen")

        let resumeCalls = try Data(contentsOf: log).split(separator: 10).compactMap { line -> [String: Any]? in
            let obj = try JSONSerialization.jsonObject(with: line) as? [String: Any]
            return obj?["method"] as? String == "thread/resume" ? obj?["params"] as? [String: Any] : nil
        }
        #expect(resumeCalls.count == 1)
        #expect(GravdexFmt.normPath(resumeCalls.first?["cwd"] as? String ?? "") == GravdexFmt.normPath(qwenNew.path))

        // 3. Tampered binding pointing t-qwen to treklyDir must be denied with 403 before calling thread/resume.
        try store.deleteBinding(id: try #require(store.loadDocument().bindings.first?.id))
        _ = try store.upsertBinding(
            agyId: "agy-bad", agyTitle: "Bad", codexId: "t-qwen", codexTitle: "Qwen",
            cwd: treklyDir.path, model: "gpt-6.2-sol", effort: "low", codexCwd: nil
        )
        do {
            _ = try engine.ask(prompt: "ping", cwd: treklyDir.path, model: nil, effort: nil, threadId: nil, agyId: "agy-bad")
            Issue.record("Expected 403 for cross-project thread assignment mismatch")
        } catch {
            #expect((error as NSError).code == 403)
        }
        let resumeCallsAfter = try Data(contentsOf: log).split(separator: 10).compactMap { line -> [String: Any]? in
            let obj = try JSONSerialization.jsonObject(with: line) as? [String: Any]
            return obj?["method"] as? String == "thread/resume" ? obj?["params"] as? [String: Any] : nil
        }
        #expect(resumeCallsAfter.count == 1)
    }
}
