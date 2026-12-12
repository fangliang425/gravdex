import Darwin
import Foundation
import SQLite3
import Testing
@testable import GravdexCore

@Suite struct StoreAuditPerfTests {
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

    private func makeStore(_ dir: URL, syncEnabled: Bool = true) -> BindingStore {
        BindingStore(
            bindingsURL: dir.appendingPathComponent("bindings.json"),
            agySessionsURL: dir.appendingPathComponent("sessions.json"),
            messagesURL: dir.appendingPathComponent("messages.jsonl"),
            runtimeCtxURL: dir.appendingPathComponent("runtime-ctx.json"),
            projectsDir: dir.appendingPathComponent("projects"),
            databaseURL: dir.appendingPathComponent("agy.db"),
            annotationsDir: dir.appendingPathComponent("annotations"),
            syncEnabled: syncEnabled
        )
    }

    // MARK: - FileIO Regression Tests

    @Test func projectDirectorySnapshotHandlesMultiLevelMissingSubtreeWithoutPoisoningKqueue() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let existing = dir.appendingPathComponent("real-proj", isDirectory: true)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        let missingNested = dir.appendingPathComponent("missing-a/missing-b/proj", isDirectory: true)

        let snap = ProjectDirectorySnapshot()
        #expect(snap.normalized(existing.path) == GravdexFmt.normPath(existing.path))
        // Querying a path with multiple missing parent levels must NOT fail open() and disable kqueue.
        #expect(snap.normalized(missingNested.path) == nil)
        #expect(snap.unchanged() == true)

        // Creating the missing subtree must immediately invalidate the snapshot.
        try FileManager.default.createDirectory(at: missingNested, withIntermediateDirectories: true)
        #expect(snap.unchanged() == false)
    }

    @Test func vnodeChangesDeduplicatesInodeAndUpgradesWriteFlags() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("target.txt")
        try Data("v1".utf8).write(to: file)

        let vnode = VnodeChanges()
        // First watch metadata only, then upgrade the same inode to watch contents.
        vnode.watch(file.path, contents: false)
        vnode.watch(file.path, contents: true)
        #expect(vnode.complete == true)
        #expect(vnode.changed() == false)

        // In-place write must trigger NOTE_WRITE after the in-place flag upgrade.
        let fd = open(file.path, O_WRONLY | O_APPEND)
        try #require(fd >= 0)
        defer { close(fd) }
        var byte: UInt8 = 65
        #expect(Darwin.write(fd, &byte, 1) == 1)
        #expect(vnode.changed() == true)
    }

    @Test func stampedDirectoryClearsEntriesWhenDirectoryVanishes() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let watched = dir.appendingPathComponent("notes", isDirectory: true)
        try FileManager.default.createDirectory(at: watched, withIntermediateDirectories: true)
        try Data("title: \"A\"".utf8).write(to: watched.appendingPathComponent("a.pbtxt"))

        let stamped = StampedDirectory(watched, extension: "pbtxt")
        let s1 = stamped.snapshot()
        #expect(s1.entries.count == 1)
        #expect(stamped.filesUnchanged(since: s1.revision) == true)

        try FileManager.default.removeItem(at: watched)
        #expect(stamped.filesUnchanged(since: s1.revision) == false)
        let s2 = stamped.snapshot()
        #expect(s2.entries.isEmpty && s2.revision != s1.revision)
    }

    @Test func lineCacheHandlesUnterminatedLinesPartialCompletionAndCorruptCompaction() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("log.jsonl")
        let cache = LineCache<Int> { data in
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return obj["v"] as? Int
        }

        // Start with an unterminated line (no trailing newline).
        try Data(#"{"v":1}"#.utf8).write(to: file)
        #expect(try cache.read(file).isEmpty)

        // Appending a new line must insert a separating newline so line 1 and line 2 are both intact.
        try cache.append(Data(#"{"v":2}"#.utf8), to: file, maximum: 10)
        #expect(try cache.read(file) == [1, 2])

        // Partial trailing line completes on subsequent write.
        try GravdexPaths.appendLine(Data(#"{"v":3"#.utf8), to: file)
        #expect(try cache.read(file) == [1, 2])
        try GravdexPaths.appendLine(Data("}\n".utf8), to: file)
        #expect(try cache.read(file) == [1, 2, 3])

        // Interspersed corrupt lines survive compaction with exact valid values preserved.
        try GravdexPaths.appendLine(Data("{bad json\n".utf8), to: file)
        try cache.append(Data(#"{"v":4}"#.utf8), to: file, maximum: 3)
        // Last 3 raw lines are: {"v":3}, {bad json, {"v":4} -> valid values [3, 4].
        #expect(try cache.read(file) == [3, 4])

        // Fresh reader sees identical compacted content.
        let fresh = LineCache<Int> { data in
            (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["v"] as? Int
        }
        #expect(try fresh.read(file) == [3, 4])

        // In-place truncation resets cache.
        try Data(#"{"v":9}"#.utf8 + Data([10])).write(to: file)
        #expect(try cache.read(file) == [9])

        // Deletion resets cache.
        try FileManager.default.removeItem(at: file)
        #expect(try cache.read(file).isEmpty)
    }

    @Test func jobDirectoryWatcherCoalescesRapidEventsAndClampsTimeouts() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let watcher = try JobDirectoryWatcher(dir: dir)
        for i in 0..<8 {
            try Data("x".utf8).write(to: dir.appendingPathComponent("f\(i).json"))
        }
        // First wait consumes the coalesced wakeup immediately.
        let t0 = DispatchTime.now().uptimeNanoseconds
        watcher.wait(seconds: 1.0)
        let firstMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        #expect(firstMs < 100.0)

        // Second wait with no new writes must actually block until timeout (proving EV_CLEAR coalesced all 8 writes).
        let tIdle = DispatchTime.now().uptimeNanoseconds
        watcher.wait(seconds: 0.06)
        let idleMs = Double(DispatchTime.now().uptimeNanoseconds - tIdle) / 1e6
        #expect(idleMs >= 30.0)

        // Live concurrent write wakes a blocked wait() promptly (proving EV_CLEAR stays armed, unlike EV_ONESHOT).
        let writeDone = DispatchGroup()
        writeDone.enter()
        let liveFile = dir.appendingPathComponent("live-wakeup.json")
        Thread.detachNewThread {
            defer { writeDone.leave() }
            Thread.sleep(forTimeInterval: 0.025)
            try? Data("ok".utf8).write(to: liveFile)
        }
        let tLive = DispatchTime.now().uptimeNanoseconds
        watcher.wait(seconds: 2.0)
        let liveMs = Double(DispatchTime.now().uptimeNanoseconds - tLive) / 1e6
        #expect(writeDone.wait(timeout: .now() + 2) == .success)
        #expect(liveMs < 500.0)

        // Zero, negative, NaN, and infinite timeouts must all clamp and return promptly without trapping.
        let tClamp = DispatchTime.now().uptimeNanoseconds
        watcher.wait(seconds: 0)
        watcher.wait(seconds: -5)
        watcher.wait(seconds: .nan)
        watcher.wait(seconds: .infinity)
        watcher.wait(seconds: -.infinity)
        let clampMs = Double(DispatchTime.now().uptimeNanoseconds - tClamp) / 1e6
        #expect(clampMs < 100.0)

        // Missing directory must throw ENOENT and regular file path must throw ENOTDIR without leaking descriptors.
        do {
            _ = try JobDirectoryWatcher(dir: dir.appendingPathComponent("does-not-exist"))
            Issue.record("Expected ENOENT for missing watch directory")
        } catch {
            #expect((error as? POSIXError)?.code == .ENOENT)
        }
        do {
            _ = try JobDirectoryWatcher(dir: liveFile)
            Issue.record("Expected ENOTDIR for non-directory path")
        } catch {
            #expect((error as? POSIXError)?.code == .ENOTDIR)
        }
    }

    // MARK: - GeminiSync Regression Tests

    @Test func geminiSyncHandlesCRLFConvertedBlocksBareCRAndPermissions() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("GEMINI.md")
        let wire = SessionBinding(
            id: "wire-1",
            agy_conversation_id: "agy-1",
            agy_title: "Plan",
            codex_thread_id: "t-1",
            codex_title: "Dev",
            cwd: dir.path,
            model: "gpt-6.2-sol",
            reasoning_effort: "high",
            service_tier: "priority",
            enabled: true
        )

        // 1. Bare CR at end of manual content must round-trip byte-for-byte without grapheme fusion bugs.
        let bareCR = Data("manual rule\r".utf8)
        try bareCR.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(GeminiSync.syncProject(cwd: dir.path, bindings: [wire], disabledConversations: []) == .updated)
        var st = stat()
        #expect(lstat(file.path, &st) == 0 && (st.st_mode & 0o777) == 0o600)
        #expect(GeminiSync.syncProject(cwd: dir.path, bindings: [], disabledConversations: []) == .removedBlock)
        #expect(try Data(contentsOf: file) == bareCR)
        #expect(lstat(file.path, &st) == 0 && (st.st_mode & 0o777) == 0o600)

        // 2. Editor converting entire GEMINI.md (including appended marker block) to CRLF still cleans up cleanly.
        try Data("user notes\r\n".utf8).write(to: file)
        #expect(GeminiSync.syncProject(cwd: dir.path, bindings: [wire], disabledConversations: []) == .updated)
        let lfText = try String(contentsOf: file, encoding: .utf8)
        let crlfText = lfText.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
        try Data(crlfText.utf8).write(to: file)
        #expect(GeminiSync.syncProject(cwd: dir.path, bindings: [], disabledConversations: []) == .removedBlock)
        #expect(try String(contentsOf: file, encoding: .utf8) == "user notes\r\n")

        // 3. Symlink GEMINI.md is always skipped and never follows or overwrites the target.
        let target = dir.appendingPathComponent("secret.txt")
        try Data("untouched".utf8).write(to: target)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        #expect(GeminiSync.syncProject(cwd: dir.path, bindings: [wire], disabledConversations: []) == .skipped)
        #expect(GeminiSync.isCurrent(file: file, active: [wire]) == false)
        #expect(try String(contentsOf: target, encoding: .utf8) == "untouched")
    }

    // MARK: - AgyCatalog Regression Tests

    @Test func agyCatalogPbtxtScannerAndFileURIEdgeCases() throws {
        // Nested message fields must NOT clobber top-level title/archived/pinned;
        // Protobuf octal UTF-8 escapes, single quotes, hex/unicode escapes, and adjacent literals must decode.
        let pbtxt = #"""
        # top-level comment with "quotes" and {braces}
        title: "\344\270\255\346\226\207" ' \x41\u0042'
        step {
          title: "nested-wrong"
          archived: true
          pinned: true
        }
        metadata: {
          title: "nested-colon-wrong"
          archived: true
        }
        pinned: true
        archived: false
        """#
        let note = AgyCatalog.parseAnnotation(Data(pbtxt.utf8))
        #expect(note.title == "中文 AB")
        #expect(note.pinned == true)
        #expect(note.archived == false)

        // File URI parsing: local percent-encoded, unencoded spaces/CJK, localhost, and remote-host rejection.
        #expect(AgyCatalog.parseLocalFilePath("/Users/a/proj") == "/Users/a/proj")
        #expect(AgyCatalog.parseLocalFilePath("file:///Users/a/%E7%A4%BA%E4%BE%8B%20%E9%A1%B9%E7%9B%AE/") == "/Users/a/示例 项目")
        #expect(AgyCatalog.parseLocalFilePath("file:///Users/a/示例 项目") == "/Users/a/示例 项目")
        #expect(AgyCatalog.parseLocalFilePath("file://localhost/Users/a/proj") == "/Users/a/proj")
        #expect(AgyCatalog.parseLocalFilePath("file://evil.example/Users/a/proj") == nil)
        #expect(AgyCatalog.parseLocalFilePath("https://example.com/proj") == nil)

        // Fast JSON string array parsing with escapes, unterminated strings, and fallback.
        #expect(AgyCatalog.parseWorkspaceURIs(#"["file:///a/b","file:///c\/d\"\u0020e"]"#) == ["file:///a/b", "file:///c/d\" e"])
        #expect(AgyCatalog.parseWorkspaceURIs("file:///plain/path") == ["file:///plain/path"])
        let unterminatedEscaped = #"["a\nb"#
        #expect(AgyCatalog.parseWorkspaceURIs(unterminatedEscaped) == [unterminatedEscaped])
        let danglingBackslash = #"["a\"#
        #expect(AgyCatalog.parseWorkspaceURIs(danglingBackslash) == [danglingBackslash])
    }

    // MARK: - CodexCatalog Regression Tests

    @Test func codexCatalogEmptyNameOwnershipCorruptJsonRecoveryAndStateDirGuard() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let codexHome = dir.appendingPathComponent("codex-home", isDirectory: true)
        let projA = dir.appendingPathComponent("proj-a", isDirectory: true)
        let projB = dir.appendingPathComponent("proj-b", isDirectory: true)
        let fakeStateDir = codexHome.appendingPathComponent("state_99.sqlite", isDirectory: true)
        for d in [codexHome, projA, projB, fakeStateDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        // Negative version filename must also be ignored.
        try Data().write(to: codexHome.appendingPathComponent("state_-1.sqlite"))

        // state_5.sqlite has project A with EMPTY name owning projA as primary, and project B claiming projA as secondary.
        try makeSQLite(codexHome.appendingPathComponent("state_5.sqlite"), statements: [
            "CREATE TABLE projects(id TEXT PRIMARY KEY, name TEXT, position INTEGER);",
            "CREATE TABLE project_roots(project_id TEXT, position INTEGER, path TEXT);",
            "CREATE TABLE threads(id TEXT PRIMARY KEY, cwd TEXT, project_id TEXT, archived INTEGER, attached_thread_parent_id TEXT, updated_at INTEGER);",
            "INSERT INTO projects VALUES ('p-a','',0);",
            "INSERT INTO projects VALUES ('p-b','ProjB',1);",
            "INSERT INTO project_roots VALUES ('p-a',0,'\(sqlEscape(projA.path))');",
            "INSERT INTO project_roots VALUES ('p-b',0,'\(sqlEscape(projB.path))');",
            "INSERT INTO project_roots VALUES ('p-b',1,'\(sqlEscape(projA.path))');",
            "INSERT INTO threads VALUES ('t-b','\(sqlEscape(projB.path))','p-b',0,NULL,100);",
        ])

        let jsonURL = codexHome.appendingPathComponent(".codex-global-state.json")
        try Data(#"{"local-projects":{"lp":{"id":"lp","name":"Legacy","rootPaths":["\#(projA.path)",null,123]}},"projectless-thread-ids":["t-drop",null]}"#.utf8)
            .write(to: jsonURL)

        let catalog = CodexCatalog(codexHome: codexHome)
        let snap1 = catalog.snapshot()
        // Fake directory state_99.sqlite must be skipped; state_5.sqlite must load.
        #expect(snap1.stateProjects["p-a"] != nil && snap1.stateProjects["p-b"] != nil)
        // Mixed null/number entries in JSON arrays must not drop valid entries.
        #expect(snap1.localProjects["lp"]?.roots == [projA.path])
        #expect(snap1.projectlessThreadIds.contains("t-drop"))

        // Even though p-a has an empty name, it owns projA as primary root, so p-b must NOT match projA.
        #expect(catalog.matchThreadProject(threadId: "t-b", targetNormCwd: GravdexFmt.normPath(projA.path)).match == .assignedMismatch)
        #expect(catalog.matchThreadProject(threadId: "t-b", targetNormCwd: GravdexFmt.normPath(projB.path)).match == .assignedMatch)

        // Transiently corrupt .codex-global-state.json must NOT cache empty state or bump revision.
        try Data("{partial-write".utf8).write(to: jsonURL)
        let snapCorrupt = catalog.snapshot()
        #expect(snapCorrupt.revision == snap1.revision)
        #expect(snapCorrupt.projectlessThreadIds.contains("t-drop"))

        // Once repaired, snapshot immediately updates.
        try Data(#"{"projectless-thread-ids":["t-new-drop"]}"#.utf8).write(to: jsonURL)
        let snapRecovered = catalog.snapshot()
        #expect(snapRecovered.revision > snap1.revision)
        #expect(snapRecovered.projectlessThreadIds == ["t-new-drop"])
    }

    // MARK: - Stores Regression Tests (TOML, Policy, GitAudit, Jobs, Telemetry, Bindings)

    @Test func codexDiscoveryTOMLEdgeCases() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let toml = dir.appendingPathComponent("config.toml")
        let content = "\u{FEFF}" + """
        # UTF-8 BOM + multiline strings + multiline arrays + quoted keys + escapes
        note = \"\"\"
        [fake_table]
        model = "wrong-multiline"
        \"\"\"
        lit = '''
        [fake_table_2]
        service_tier = "wrong-literal"
        '''
        extra_args = [
          "--flag",
          "[not-a-table]",
        ]
        "model" = "gpt-6.2-\\"pro\\"" # inline comment
        'model_reasoning_effort' = 'xhigh'
        service_tier = "ultrafast"

        [profiles.work]
        model = "table-should-be-ignored"
        service_tier = "default"
        """
        try Data(content.replacingOccurrences(of: "\n", with: "\r\n").utf8).write(to: toml)
        let defs = CodexDiscovery.readCodexDefaults(url: toml)
        #expect(defs.model == #"gpt-6.2-"pro""#)
        #expect(defs.reasoningEffort == "xhigh")
        #expect(defs.serviceTier == "ultrafast")

        // Transiently unreadable config.toml must not cache empty defaults under its FileStamp.
        let transient = dir.appendingPathComponent("transient.toml")
        try Data("model = \"recovered-model\"\n".utf8).write(to: transient)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: transient.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: transient.path) }
        if geteuid() != 0 {
            let failed = CodexDiscovery.readCodexDefaults(url: transient)
            #expect(failed.model == CodexDefaults().model)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: transient.path)
            let recovered = CodexDiscovery.readCodexDefaults(url: transient)
            #expect(recovered.model == "recovered-model")
        }
    }

    @Test func policyEngineIgnoresWhitespaceCwdAndRegularFileAncestor() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let global = dir.appendingPathComponent("global.json")
        try Data(#"{"default_model":"global-m","use_gravdex_bindings":false}"#.utf8).write(to: global)

        // Whitespace-only cwd must not traverse the process's current working directory.
        let pol = try #require(try PolicyEngine.loadPolicy(cwd: "   \t ", globalURL: global))
        #expect(pol.default_model == "global-m" && pol.use_gravdex_bindings == nil)

        // Ancestor that is a regular file (ENOTDIR) must not fail policy loading.
        let file = dir.appendingPathComponent("not-a-dir")
        try Data("x".utf8).write(to: file)
        let polFileAncestor = try #require(try PolicyEngine.loadPolicy(cwd: file.appendingPathComponent("sub").path, globalURL: global))
        #expect(polFileAncestor.default_model == "global-m")

        // Explicit null in local policy clears global default_model.
        try Data(#"{"default_model":null}"#.utf8).write(to: dir.appendingPathComponent(".codex-mcp-policy.json"))
        let merged = try #require(try PolicyEngine.loadPolicy(cwd: dir.path, globalURL: global))
        #expect(merged.default_model == nil)
    }

    @Test func failedJobCreationDoesNotStartWorkOrReserveTheProject() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = makeStore(dir, syncEnabled: false)
        let wire = try store.upsertBinding(agyId: "a", agyTitle: "", codexId: "c", codexTitle: "",
                                           cwd: dir.path, model: nil, effort: nil)
        let jobs = dir.appendingPathComponent("gravdex/\(wire.id)/jobs")
        try Data().write(to: jobs) // A file blocking the directory.
        let engine = CodexEngine(jobStore: JobFileStore(dir: dir.appendingPathComponent("unbound-jobs")),
                                 telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("t")),
                                 bindingStore: store, quotaURL: dir.appendingPathComponent("q"),
                                 configURL: dir.appendingPathComponent("c"), binaryLookup: { nil })
        defer { engine.shutdown() }
        #expect(throws: Error.self) { try engine.startTask(prompt: "test", cwd: dir.path, agyId: "a") }
        #expect(engine.listActiveJobs().isEmpty)
        #expect(engine.buildRuntimeSnapshot().activeWriters.isEmpty)
        #expect(store.listMessages().isEmpty)
    }

    @Test func runningJobSurvivesHistoryLimitAndExternalUpdates() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = JobFileStore(dir: dir)
        let live = dir.appendingPathComponent("live.json")
        try Data(#"{"job_id":"live","status":"running","server_pid":\#(getpid()),"started_at_ts":1}"#.utf8).write(to: live)
        for i in 2...150 {
            try Data(#"{"job_id":"job\#(i)","status":"completed","started_at_ts":\#(i)}"#.utf8)
                .write(to: dir.appendingPathComponent("job\(i).json"))
        }
        #expect(store.listJobs(limit: 1).first?.job_id == "live")
        let start = DispatchTime.now().uptimeNanoseconds
        var total = 0
        for _ in 0..<200 { total += store.listJobs(limit: 60).count }
        print("BENCH job_list_150_running ns/op=\((DispatchTime.now().uptimeNanoseconds - start) / 200)")
        #expect(total == 12_000)
        try Data(#"{"job_id":"live","status":"completed","started_at_ts":1}"#.utf8).write(to: live, options: .atomic)
        #expect(store.listJobs(limit: 1).first?.job_id == "job150")
    }

    @Test func jobFileStoreOrphanStampExternalDirCreationAndHiddenPrune() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let jobsDir = dir.appendingPathComponent("jobs", isDirectory: true)
        let store = JobFileStore(dir: jobsDir)

        // Initially missing directory returns empty, then immediately sees externally created directory + job.
        #expect(store.listJobs().isEmpty)
        try FileManager.default.createDirectory(at: jobsDir, withIntermediateDirectories: true)
        let orphanJob = JobRecord(
            job_id: "job_orphan_1",
            status: "running",
            phase: "running",
            cwd: dir.path,
            sandbox: "read-only",
            model: "m",
            reasoning_effort: "low",
            service_tier: nil,
            thread_id: nil,
            turn_id: nil,
            prompt_preview: "p",
            progress_note: "",
            summary_text: "",
            started_at_ts: 100,
            started_at_iso: "",
            updated_at_ts: 100,
            elapsed_ms: 0,
            server_pid: 999999,
            steps: [],
            changed_files: [],
            diff_stat: "",
            token_usage: nil,
            error: nil,
            wait_command: "",
            live_url: ""
        )
        try GravdexPaths.atomicWriteJSON(orphanJob, to: jobsDir.appendingPathComponent("job_orphan_1.json"))

        let listed = store.listJobs()
        #expect(listed.count == 1 && listed.first?.status == "orphaned")
        // Second read hits terminalCache with updated post-orphan stamp.
        #expect(store.readJob("job_orphan_1")?.status == "orphaned")

        // Hidden dotfile ending in .json must not be listed or removed by pruneOld.
        let hidden = jobsDir.appendingPathComponent(".keep.json")
        try Data("{}".utf8).write(to: hidden)
        #expect(store.listJobs().count == 1)
    }

    @Test func telemetryStoreScannerParityLimitSlicingAndLiveInvalidation() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("telemetry.jsonl")
        let today = GravdexFmt.todayString()

        // Mix escaped keys, escaped status, float duration_ms, camelCase/snake_case/string/float token counts, and corrupt lines.
        let lines = [
            #"{"job_id":"j1","status":"compl\u0065ted","date":"\#(today)","duration_ms":150.9,"mod\u0065l":"  alpha  ","reasoning_effort":"high","token_usage":{"inputTokens":"100","cached_input_tokens":50.0,"outputTokens":20}}"#,
            #"{corrupt json line"#,
            #"["not-an-object"]"#,
            #"{"job_id":"j2","status":"failed","timestamp":"\#(today)T12:00:00Z","duration_ms":300,"model":"beta","reasoning_effort":"low","token_usage":{"input_tokens":200,"cachedInputTokens":100,"output_tokens":40,"reasoning_output_tokens":10,"total_tokens":250}}"#,
        ]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)

        let store = TelemetryStore(fileURL: url)
        let (stats, hist) = store.computeStatsAndHistory(limit: 10)
        #expect(stats.totalCalls == 2)
        #expect(stats.successCount == 1 && stats.failedCount == 1)
        #expect(stats.todayCalls == 2)
        #expect(stats.avgDurationMs == 225)
        #expect(stats.p95DurationMs == 300)
        #expect(stats.inputTokens == 300 && stats.cachedInputTokens == 150)
        #expect(stats.outputTokens == 60 && stats.reasoningOutputTokens == 10)
        #expect(stats.totalTokens == 370) // 120 (100+20 fallback) + 250
        #expect(abs(stats.cacheHitRate - 0.5) < 1e-9)
        // Deterministic byModel tie-breaker (both 1 call, beta has more tokens).
        #expect(stats.byModel.map(\.model) == ["beta", "alpha"])
        #expect(hist.map(\.job_id) == ["j2", "j1"])
        #expect(hist.last?.elapsed_ms == 150)

        // Smaller limit slices cached history cleanly.
        let (statsSmall, histSmall) = store.computeStatsAndHistory(limit: 1)
        #expect(statsSmall == stats && histSmall.map(\.job_id) == ["j2"])

        // External append invalidates vnode-backed hot cache immediately.
        try GravdexPaths.appendLine(
            Data(#"{"job_id":"j3","status":"completed","date":"\#(today)","duration_ms":50,"model":"alpha","reasoning_effort":"low"}"#.utf8 + Data([10])),
            to: url
        )
        let (statsUpdated, histUpdated) = store.computeStatsAndHistory(limit: 10)
        #expect(statsUpdated.totalCalls == 3 && histUpdated.first?.job_id == "j3")

        #expect(store.clear() == 3)
        #expect(store.computeStatsAndHistory(limit: 10).0.totalCalls == 0)

        // Huge finite float duration_ms must clamp to Int.max without trapping during history decoding.
        try Data(#"{"job_id":"j-huge","status":"completed","date":"\#(today)","duration_ms":1e30,"model":"alpha"}"#.utf8 + Data([10])).write(to: url)
        let (hugeStats, hugeHist) = store.computeStatsAndHistory(limit: 10)
        #expect(hugeStats.totalCalls == 1 && hugeStats.p95DurationMs == Int.max)
        #expect(hugeHist.first?.job_id == "j-huge" && hugeHist.first?.elapsed_ms == Int.max)
    }

    @Test func bindingStoreAuditEdgeCases() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let realProj = dir.appendingPathComponent("real-proj", isDirectory: true)
        let aliasProj = dir.appendingPathComponent("alias-proj")
        try FileManager.default.createDirectory(at: realProj, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: aliasProj, withDestinationURL: realProj)

        let store = makeStore(dir, syncEnabled: true)

        // Reject whitespace-only IDs.
        do {
            _ = try store.upsertBinding(agyId: "   ", agyTitle: "", codexId: "t1", codexTitle: "", cwd: realProj.path, model: nil, effort: nil)
            Issue.record("Expected 403 for whitespace-only agyId")
        } catch {
            #expect((error as NSError).code == 403)
        }

        // Project JSON with remote URI first, local unencoded file:// URI second must pick the local path.
        try FileManager.default.createDirectory(at: store.projectsDir, withIntermediateDirectories: true)
        let projJSON: [String: Any] = [
            "id": "p1",
            "name": "LocalProj",
            "projectResources": [
                "resources": [
                    ["folder": ["folderUri": "file://remote-host/opt/nope"]],
                    ["folder": ["folderUri": "ssh://example.com/repo"]],
                    ["folder": ["folderUri": "file://" + realProj.path]],
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: projJSON).write(to: store.projectsDir.appendingPathComponent("p1.json"))
        #expect(store.loadProjects()["p1"]?.path == realProj.path)

        // syncedProjects groups normalized cwds and returns raw binding cwds (including symlink aliases).
        let wire = try store.upsertBinding(agyId: "a1", agyTitle: "A1", codexId: "t1", codexTitle: "T1", cwd: realProj.path, model: nil, effort: nil)
        var legacyDoc = store.loadDocument()
        legacyDoc.bindings[0].cwd = aliasProj.path
        let synced = store.syncedProjects(legacyDoc)
        #expect(synced.contains(aliasProj.path) && synced.contains(GravdexFmt.normPath(realProj.path)))

        // Deleting bindings file invalidates cachedDoc.
        try FileManager.default.removeItem(at: store.bindingsURL)
        #expect(store.loadDocument().bindings.isEmpty)

        // Empty last_activity_at must not shadow a valid updated_at when choosing the latest wire.
        let rows: [[String: Any]] = [
            ["id": "w1", "agy_conversation_id": "a1", "codex_thread_id": "t1", "cwd": realProj.path, "last_activity_at": "", "updated_at": "2026-05-01T00:00:00Z"],
            ["id": "w2", "agy_conversation_id": "a2", "codex_thread_id": "t2", "cwd": realProj.path, "updated_at": "2026-01-01T00:00:00Z"],
        ]
        try JSONSerialization.data(withJSONObject: ["bindings": rows]).write(to: store.bindingsURL)
        #expect(try store.resolveBinding(cwd: realProj.path)?.id == "w1")
        _ = wire
    }

    // MARK: - Reproducible Storage & Catalog Micro-Benchmarks

    @Test func storageAndCatalogPerformanceBenchmarks() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. CodexCatalog large threads table benchmark (2,500 rows including archived & attached).
        let codexHome = dir.appendingPathComponent("codex-home", isDirectory: true)
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        var projectDirs: [URL] = []
        for i in 0..<8 {
            let p = dir.appendingPathComponent("proj-\(i)", isDirectory: true)
            try FileManager.default.createDirectory(at: p, withIntermediateDirectories: true)
            projectDirs.append(p)
        }
        let stateDB = codexHome.appendingPathComponent("state_5.sqlite")
        do {
            var db: OpaquePointer?
            try #require(sqlite3_open(stateDB.path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            func exec(_ sql: String) throws { try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK) }
            try exec("PRAGMA journal_mode=WAL;")
            try exec("CREATE TABLE projects(id TEXT PRIMARY KEY, name TEXT, position INTEGER);")
            try exec("CREATE TABLE project_roots(project_id TEXT, position INTEGER, path TEXT);")
            try exec("CREATE TABLE threads(id TEXT PRIMARY KEY, cwd TEXT, project_id TEXT, archived INTEGER, attached_thread_parent_id TEXT, updated_at INTEGER);")
            try exec("BEGIN;")
            for (idx, p) in projectDirs.enumerated() {
                try exec("INSERT INTO projects VALUES ('p\(idx)','Project-\(idx)',\(idx));")
                try exec("INSERT INTO project_roots VALUES ('p\(idx)',0,'\(sqlEscape(p.path))');")
            }
            for i in 0..<2500 {
                let pIdx = i % projectDirs.count
                let archived = (i % 5 == 0) ? 1 : 0
                let parent = (i % 7 == 0) ? "'t0'" : "NULL"
                let pid = (i % 3 == 0) ? "'p\(pIdx)'" : "NULL"
                try exec("INSERT INTO threads VALUES ('t\(i)','\(sqlEscape(projectDirs[pIdx].path))',\(pid),\(archived),\(parent),\(1_700_000_000 + i));")
            }
            try exec("COMMIT;")
        }

        let coldStart = DispatchTime.now().uptimeNanoseconds
        let catalog = CodexCatalog(codexHome: codexHome)
        let snap = catalog.snapshot()
        let coldUs = Double(DispatchTime.now().uptimeNanoseconds - coldStart) / 1000.0
        #expect(snap.stateThreads.count == 2500)

        let hotIters = 1000
        let hotStart = DispatchTime.now().uptimeNanoseconds
        var revSum: UInt64 = 0
        for _ in 0..<hotIters { revSum &+= catalog.snapshot().revision }
        let hotUs = Double(DispatchTime.now().uptimeNanoseconds - hotStart) / Double(hotIters) / 1000.0
        #expect(revSum > 0 && hotUs < 200.0)
        print(String(format: "BENCH codex_catalog_2500_cold %.1f µs/op; BENCH codex_catalog_hot %.3f µs/op; speedup %.1fx", coldUs, hotUs, coldUs / max(0.001, hotUs)))

        // 2. JobFileStore.listJobs cold vs hot benchmark (100 terminal jobs).
        let jobsDir = dir.appendingPathComponent("jobs", isDirectory: true)
        try FileManager.default.createDirectory(at: jobsDir, withIntermediateDirectories: true)
        let seedJobs = JobFileStore(dir: jobsDir)
        for i in 0..<100 {
            try seedJobs.writeJob(JobRecord(
                job_id: "job_\(i)", status: "completed", phase: "completed", cwd: projectDirs[0].path,
                sandbox: "read-only", model: "gpt-6.2-astra", reasoning_effort: "low", service_tier: "priority",
                thread_id: "t\(i)", turn_id: "turn-\(i)", prompt_preview: "prompt \(i)", progress_note: "done",
                summary_text: "summary \(i)", started_at_ts: Double(1000 + i), started_at_iso: "2026-12-07T00:00:00Z",
                updated_at_ts: Double(1000 + i), elapsed_ms: 42, server_pid: 0, steps: [], changed_files: [],
                diff_stat: "", token_usage: nil, error: nil, wait_command: "", live_url: ""
            ))
        }
        let freshJobs = JobFileStore(dir: jobsDir)
        let jColdStart = DispatchTime.now().uptimeNanoseconds
        let jCold = freshJobs.listJobs(limit: 60)
        let jColdUs = Double(DispatchTime.now().uptimeNanoseconds - jColdStart) / 1000.0
        #expect(jCold.count == 60)

        let jHotStart = DispatchTime.now().uptimeNanoseconds
        var jCount = 0
        for _ in 0..<500 { jCount += freshJobs.listJobs(limit: 60).count }
        let jHotUs = Double(DispatchTime.now().uptimeNanoseconds - jHotStart) / 500.0 / 1000.0
        #expect(jCount == 60 * 500)
        print(String(format: "BENCH job_list_100_cold %.1f µs/op; BENCH job_list_100_hot %.3f µs/op; speedup %.1fx", jColdUs, jHotUs, jColdUs / max(0.001, jHotUs)))

        // 3. AgyCatalog .pbtxt byte scanner benchmark (1,000 parses).
        let samplePbtxt = Data(#"""
        # conversation annotation
        pinned: true
        archived: false
        step {
          title: "nested ignored"
        }
        title: "\344\270\255\346\226\207 Title \"A\""
        """#.utf8)
        let pbStart = DispatchTime.now().uptimeNanoseconds
        var pbHits = 0
        for _ in 0..<1000 {
            if AgyCatalog.parseAnnotation(samplePbtxt).pinned { pbHits += 1 }
        }
        let pbNs = Double(DispatchTime.now().uptimeNanoseconds - pbStart) / 1000.0
        #expect(pbHits == 1000)
        print(String(format: "BENCH pbtxt_parse count=1000 ns/op=%.0f", pbNs))
    }
}
