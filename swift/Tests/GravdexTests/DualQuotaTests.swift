import AppKit
import Combine
import Foundation
import os
import SwiftUI
import Testing
@testable import GravdexCore

@Suite struct DualQuotaTests {
    @Test func agyQuotaParsingFullSentinelAndFallbacks() throws {
        let sample = #"""
        {
          "conversation_id": "",
          "status": "SUCCESS",
          "response": "Gemini Models\tWeekly Limit Remaining\t33%\t2026-12-19T22:02:42Z\n",
          "command": {
            "name": "usage",
            "data": {
              "description": "Within each group, models share a weekly limit and a 5-hour limit.",
              "groups": [
                {
                  "name": "Claude and GPT models",
                  "description": "Models within this group: Claude Opus 5.5, Claude Sonnet 5.5",
                  "buckets": [
                    {
                      "id": "3p-weekly",
                      "name": "Weekly Limit Remaining",
                      "window": "weekly",
                      "remaining_fraction": 0.941465,
                      "reset_time": "2026-12-19T15:13:09Z"
                    },
                    {
                      "id": "3p-5h",
                      "name": "Five Hour Limit Remaining",
                      "window": "5h",
                      "remaining_fraction": 1,
                      "reset_time": "1970-01-01T00:00:00Z"
                    }
                  ]
                },
                {
                  "name": "Gemini Models",
                  "description": "Models within this group: Gemini 4 Neon, Gemini 4 Carbon",
                  "buckets": [
                    {
                      "id": "gemini-weekly",
                      "name": "Weekly Limit Remaining",
                      "window": "weekly",
                      "remaining_fraction": 0.32614,
                      "reset_time": "2026-12-19T22:02:42Z"
                    },
                    {
                      "id": "gemini-5h",
                      "name": "Five Hour Limit Remaining",
                      "window": "5h",
                      "remaining_fraction": 0.98645,
                      "reset_time": "2026-12-17T11:50:46Z"
                    }
                  ]
                }
              ]
            }
          }
        }
        """#
        let parsed = AgyQuotaPayload.parse(cliOutput: Data(sample.utf8), fetchedAt: 1_800_000_000)
        #expect(parsed.available)
        #expect(parsed.mode == "agy_cli")
        #expect(parsed.groups.count == 2)

        // Gemini group is promoted first; buckets are sorted 5h before weekly.
        let primary = try #require(parsed.primaryGroup)
        #expect(primary.isGeminiPrimary)
        #expect(primary.buckets.map(\.window) == ["5h", "weekly"])
        #expect(primary.shortBucket?.remaining_percent == 99)
        #expect(primary.shortBucket?.used_percent == 1)
        #expect(primary.shortBucket?.window_minutes == 300)
        #expect(primary.shortBucket?.resets_at != nil)
        #expect(primary.weeklyBucket?.remaining_percent == 33)
        #expect(primary.weeklyBucket?.used_percent == 67)
        #expect(primary.weeklyBucket?.window_minutes == 10080)
        #expect(parsed.primaryRemainingPercent == 99)

        // Secondary pool handles 1970-01-01 sentinel as unused (resets_at == nil).
        let secondary = try #require(parsed.secondaryGroups.first)
        #expect(secondary.shortTitle(lang: .en) == "Claude / GPT")
        #expect(secondary.shortBucket?.remaining_percent == 100)
        #expect(secondary.shortBucket?.resets_at == nil)
        #expect(secondary.shortBucket?.isUnusedSentinel == true)
        #expect(secondary.weeklyBucket?.remaining_percent == 94)
        #expect(QuotaPresentation.countdownLabel(resetsAt: nil, remainingPercent: 100, lang: .zh) == "满额未使用")
        #expect(QuotaPresentation.countdownLabel(resetsAt: nil, remainingPercent: 100, lang: .en, compact: true) == "Full")

        // Workspace / PAYG textual summary fallback (no consumer buckets).
        let workspaceJSON = #"{"status":"SUCCESS","response":"Gemini Teams Quota · Active","command":{"name":"usage","data":{"groups":[]}}}"#
        let ws = AgyQuotaPayload.parse(cliOutput: Data(workspaceJSON.utf8), fetchedAt: 1_800_000_000)
        #expect(ws.available && ws.mode == "summary_only" && ws.summary == "Gemini Teams Quota · Active")

        // Error response and malformed output degrade cleanly.
        let errJSON = #"{"status":"ERROR","error":"Not signed in"}"#
        let err = AgyQuotaPayload.parse(cliOutput: Data(errJSON.utf8))
        #expect(!err.available && err.reason == "Not signed in")
        let malformed = AgyQuotaPayload.parse(cliOutput: Data("not-json".utf8))
        #expect(!malformed.available && malformed.reason == "not-json")
    }

    @Test func agyQuotaServiceCoalescingPersistenceBackoffAndShutdown() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cacheURL = dir.appendingPathComponent("agy-quota.json")
        let countFile = dir.appendingPathComponent("calls.txt")
        let failFlag = dir.appendingPathComponent("fail")
        let stub = dir.appendingPathComponent("agy-stub")
        let script = #"""
        #!/usr/bin/python3
        import json, pathlib, sys, time
        root = pathlib.Path(__file__).parent
        with (root / "calls.txt").open("a") as f:
            f.write("1\n")
        if (root / "slow").exists():
            time.sleep(10)
        if (root / "fail").exists():
            print(json.dumps({"status": "ERROR", "error": "temporary backend error"}))
            sys.exit(1)
        time.sleep(0.08)
        print(json.dumps({
            "status": "SUCCESS",
            "command": {
                "name": "usage",
                "data": {
                    "groups": [{
                        "name": "Gemini Models",
                        "buckets": [
                            {"id": "gemini-5h", "name": "5h", "window": "5h", "remaining_fraction": 0.88, "reset_time": "2026-12-19T10:00:00Z"},
                            {"id": "gemini-weekly", "name": "Weekly", "window": "weekly", "remaining_fraction": 0.62, "reset_time": "2026-12-23T10:00:00Z"}
                        ]
                    }]
                }
            }
        }))
        """#
        try Data(script.utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)

        let service = AgyQuotaService(cacheURL: cacheURL, binaryLookup: { stub.path }, timeoutSeconds: 5)
        defer { service.shutdown() }

        // 4 concurrent callers coalesce into exactly 1 CLI invocation.
        let group = DispatchGroup()
        let results = OSAllocatedUnfairLock<[Int]>(initialState: [])
        for _ in 0..<4 {
            group.enter()
            Thread.detachNewThread {
                defer { group.leave() }
                let q = service.refreshSync(force: true)
                results.withLock { $0.append(q.primaryRemainingPercent ?? -1) }
            }
        }
        try #require(group.wait(timeout: .now() + 10) == .success)
        #expect(results.withLock { $0 } == [88, 88, 88, 88])
        let callLines = try String(contentsOf: countFile).split(separator: "\n")
        #expect(callLines.count == 1)

        // Disk cache written with 0600 permissions and reloaded by a fresh service instance.
        let attrs = try FileManager.default.attributesOfItem(atPath: cacheURL.path)
        #expect((attrs[.posixPermissions] as? Int) == 0o600)
        let reloaded = AgyQuotaService(cacheURL: cacheURL, binaryLookup: { nil })
        #expect(reloaded.getCachedQuota()?.primaryRemainingPercent == 88)

        // Transient failure preserves previously valid cached quota and activates backoff.
        try Data("1".utf8).write(to: failFlag)
        let afterFail = service.refreshSync(force: true)
        #expect(afterFail.available && afterFail.primaryRemainingPercent == 88)
        let backedOff = service.refreshIfNeeded(isVisible: true, lowPowerMode: false, hadRecentActivity: true)
        #expect(!backedOff)

        // Timeout terminates hung subprocess cleanly without stalling.
        let slowService = AgyQuotaService(cacheURL: dir.appendingPathComponent("slow-cache.json"),
                                          binaryLookup: { stub.path }, timeoutSeconds: 0.2)
        try Data("1".utf8).write(to: dir.appendingPathComponent("slow"))
        let t0 = ProcessInfo.processInfo.systemUptime
        let timedOut = slowService.refreshSync(force: true)
        let elapsed = ProcessInfo.processInfo.systemUptime - t0
        #expect(!timedOut.available)
        #expect(elapsed < 3.0)
        slowService.shutdown()
    }

    @Test func codexRateLimitsUpdatedPushMergesSparseSnapshot() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let proj = dir.appendingPathComponent("proj", isDirectory: true)
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)

        let stub = dir.appendingPathComponent("codex-push-stub")
        let script = #"""
        #!/usr/bin/python3
        import json, pathlib, sys
        proj = str(pathlib.Path(__file__).parent / "proj")
        for raw in sys.stdin:
            req = json.loads(raw)
            if "id" not in req: continue
            method = req["method"]
            params = req.get("params") or {}
            if method == "account/read":
                print(json.dumps({"id": req["id"], "result": {"account": {"type": "chatgpt", "planType": "pro"}}}), flush=True)
            elif method == "account/rateLimits/read":
                print(json.dumps({"id": req["id"], "result": {
                    "rateLimits": {
                        "limitId": "codex",
                        "planType": "pro",
                        "primary": {"usedPercent": 20, "windowDurationMins": 300, "resetsAt": 1900000000},
                        "secondary": {"usedPercent": 10, "windowDurationMins": 10080, "resetsAt": 1900500000}
                    },
                    "rateLimitResetCredits": {"availableCount": 2}
                }}), flush=True)
            elif method in ("thread/start", "thread/resume"):
                print(json.dumps({"id": req["id"], "result": {"thread": {"id": "t1", "cwd": proj}}}), flush=True)
            elif method == "turn/start":
                tid = params["threadId"]
                turn_id = "turn-1"
                print(json.dumps({"id": req["id"], "result": {"turn": {"id": turn_id}}}), flush=True)
                # First emit a sparse primary push update (no secondary, no planType, no credits).
                print(json.dumps({"method": "account/rateLimits/updated", "params": {
                    "rateLimits": {
                        "limitId": "codex",
                        "primary": {"usedPercent": 35, "windowDurationMins": 300, "resetsAt": 1900000000}
                    }
                }}), flush=True)
                # Next emit an unrelated model-alias bucket that must NOT clobber the main codex bucket.
                print(json.dumps({"method": "account/rateLimits/updated", "params": {
                    "rateLimits": {
                        "limitId": "codex_spark",
                        "primary": {"usedPercent": 99, "windowDurationMins": 300, "resetsAt": 1900000000}
                    }
                }}), flush=True)
                print(json.dumps({"method": "item/agentMessage/delta", "params": {"threadId": tid, "turnId": turn_id, "delta": "done"}}), flush=True)
                print(json.dumps({"method": "turn/completed", "params": {"threadId": tid, "turn": {"id": turn_id, "status": "completed"}}}), flush=True)
            else:
                print(json.dumps({"id": req["id"], "result": {}}), flush=True)
        """#
        try Data(script.utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)

        let bindings = BindingStore(
            bindingsURL: dir.appendingPathComponent("b.json"),
            agySessionsURL: dir.appendingPathComponent("a.json"),
            runtimeCtxURL: dir.appendingPathComponent("r.json"),
            projectsDir: dir.appendingPathComponent("projects"),
            databaseURL: dir.appendingPathComponent("agy.db"),
            annotationsDir: dir.appendingPathComponent("annotations")
        )
        _ = try bindings.upsertBinding(agyId: "agy-1", agyTitle: "A", codexId: "t1", codexTitle: "C", cwd: proj.path, model: nil, effort: nil)
        let engine = CodexEngine(
            jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs")),
            telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("t.jsonl")),
            bindingStore: bindings,
            quotaURL: dir.appendingPathComponent("codex-quota.json"),
            configURL: dir.appendingPathComponent("config.toml"),
            binaryLookup: { stub.path },
            agyBinaryLookup: { nil }
        )
        defer { engine.shutdown() }

        let initial = engine.refreshQuota(force: true)
        #expect(initial.available)
        #expect(initial.primary?.remaining_percent == 80)
        #expect(initial.secondary?.remaining_percent == 90)
        #expect(initial.reset_credits_available == 2)
        #expect(initial.plan_type == "pro")
        #expect(!engine.isCodexQuotaLivePush())

        _ = try engine.ask(prompt: "hi", cwd: proj.path, model: nil, effort: nil, threadId: nil, agyId: "agy-1")
        let updated = try #require(engine.getCachedQuota())
        // Sparse push updated primary (35% used -> 65% remaining), preserved secondary/plan/credits, and ignored codex_spark alias.
        #expect(updated.primary?.remaining_percent == 65)
        #expect(updated.secondary?.remaining_percent == 90)
        #expect(updated.plan_type == "pro")
        #expect(updated.reset_credits_available == 2)
        #expect(engine.isCodexQuotaLivePush())
    }

    @Test func codexParseWindowRejectsMissingUsedAndClampsDoublesAndColdAliasRejected() throws {
        // Missing usedPercent returns nil instead of fabricating 100% remaining.
        #expect(CodexEngine.parseQuotaWindow(["windowDurationMins": 300, "resetsAt": 1_900_000_000]) == nil)
        // Out-of-range finite doubles clamp cleanly without trapping.
        let clamped = try #require(CodexEngine.parseQuotaWindow([
            "usedPercent": 1e30,
            "windowDurationMins": 1e30,
            "resetsAt": 1_900_000_000.0,
        ]))
        #expect(clamped.used_percent == 100 && clamped.remaining_percent == 0 && clamped.window_minutes > 0)
        let negative = try #require(CodexEngine.parseQuotaWindow([
            "usedPercent": -42.5,
            "windowDurationMins": -10.0,
            "resetsAt": 0.0,
        ]))
        #expect(negative.used_percent == 0 && negative.remaining_percent == 100 && negative.window_minutes == 0 && negative.resets_at == nil)

        // Cold-start non-primary alias push must never poison primary quota cache.
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let proj = dir.appendingPathComponent("proj", isDirectory: true)
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)
        let stub = dir.appendingPathComponent("codex-cold-alias")
        let script = #"""
        #!/usr/bin/python3
        import json, pathlib, sys
        proj = str(pathlib.Path(__file__).parent / "proj")
        for raw in sys.stdin:
            req = json.loads(raw)
            if "id" not in req: continue
            method = req["method"]
            params = req.get("params") or {}
            if method == "account/read":
                print(json.dumps({"id": req["id"], "result": {"account": {"type": "chatgpt"}}}), flush=True)
            elif method in ("thread/start", "thread/resume"):
                print(json.dumps({"id": req["id"], "result": {"thread": {"id": "t1", "cwd": proj}}}), flush=True)
            elif method == "turn/start":
                tid = params["threadId"]
                print(json.dumps({"id": req["id"], "result": {"turn": {"id": "turn-1"}}}), flush=True)
                print(json.dumps({"method": "account/rateLimits/updated", "params": {
                    "rateLimits": {
                        "limitId": "codex_spark",
                        "primary": {"usedPercent": 95, "windowDurationMins": 300, "resetsAt": 1900000000}
                    }
                }}), flush=True)
                print(json.dumps({"method": "item/agentMessage/delta", "params": {"threadId": tid, "turnId": "turn-1", "delta": "ok"}}), flush=True)
                print(json.dumps({"method": "turn/completed", "params": {"threadId": tid, "turn": {"id": "turn-1", "status": "completed"}}}), flush=True)
            else:
                print(json.dumps({"id": req["id"], "result": {}}), flush=True)
        """#
        try Data(script.utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)

        let bindings = BindingStore(
            bindingsURL: dir.appendingPathComponent("b.json"), agySessionsURL: dir.appendingPathComponent("a.json"),
            runtimeCtxURL: dir.appendingPathComponent("r.json"), projectsDir: dir.appendingPathComponent("p"),
            databaseURL: dir.appendingPathComponent("agy.db"), annotationsDir: dir.appendingPathComponent("ann")
        )
        _ = try bindings.upsertBinding(agyId: "a1", agyTitle: "A", codexId: "t1", codexTitle: "C", cwd: proj.path, model: nil, effort: nil)
        let engine = CodexEngine(
            jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs")),
            telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("t.jsonl")),
            bindingStore: bindings, quotaURL: dir.appendingPathComponent("q.json"),
            configURL: dir.appendingPathComponent("config.toml"),
            binaryLookup: { stub.path }, agyBinaryLookup: { nil }
        )
        defer { engine.shutdown() }
        _ = try engine.ask(prompt: "hi", cwd: proj.path, model: nil, effort: nil, threadId: nil, agyId: "a1")
        #expect(engine.getCachedQuota() == nil)
    }

    @Test func codexAutoRefreshPreservesValidQuotaOnFailureAndBacksOff() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let failFlag = dir.appendingPathComponent("fail")
        let stub = dir.appendingPathComponent("codex-auto-stub")
        let script = #"""
        #!/usr/bin/python3
        import json, pathlib, sys
        root = pathlib.Path(__file__).parent
        for raw in sys.stdin:
            req = json.loads(raw)
            if "id" not in req: continue
            method = req["method"]
            if method == "account/read":
                print(json.dumps({"id": req["id"], "result": {"account": {"type": "chatgpt", "planType": "plus"}}}), flush=True)
            elif method == "account/rateLimits/read":
                if (root / "fail").exists():
                    print(json.dumps({"id": req["id"], "error": {"code": -32000, "message": "transient error"}}), flush=True)
                else:
                    print(json.dumps({"id": req["id"], "result": {
                        "rateLimits": {
                            "planType": "plus",
                            "primary": {"usedPercent": 25, "windowDurationMins": 300, "resetsAt": 1900000000}
                        }
                    }}), flush=True)
            else:
                print(json.dumps({"id": req["id"], "result": {}}), flush=True)
        """#
        try Data(script.utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)

        let bindings = BindingStore(
            bindingsURL: dir.appendingPathComponent("b.json"), agySessionsURL: dir.appendingPathComponent("a.json"),
            runtimeCtxURL: dir.appendingPathComponent("r.json"), projectsDir: dir.appendingPathComponent("p"),
            databaseURL: dir.appendingPathComponent("agy.db"), annotationsDir: dir.appendingPathComponent("ann")
        )
        let engine = CodexEngine(
            jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs")),
            telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("t.jsonl")),
            bindingStore: bindings, quotaURL: dir.appendingPathComponent("q.json"),
            configURL: dir.appendingPathComponent("config.toml"),
            binaryLookup: { stub.path }, agyBinaryLookup: { nil }
        )
        defer { engine.shutdown() }

        // First auto-refresh fetches live quota asynchronously.
        #expect(engine.refreshCodexQuotaIfNeeded(isVisible: true, lowPowerMode: false))
        let deadline = QuotaClock.now() + 5
        while engine.getCachedQuota()?.available != true && QuotaClock.now() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(engine.getCachedQuota()?.primary?.remaining_percent == 75)
        // Immediately calling again is throttled by the 90s visible TTL.
        #expect(!engine.refreshCodexQuotaIfNeeded(isVisible: true, lowPowerMode: false))

        // Missing-binary engine fails once then backs off cleanly.
        let missingEngine = CodexEngine(
            jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs2")),
            telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("t2.jsonl")),
            bindingStore: bindings, quotaURL: dir.appendingPathComponent("q2.json"),
            configURL: dir.appendingPathComponent("config2.toml"),
            binaryLookup: { nil }, agyBinaryLookup: { nil }
        )
        defer { missingEngine.shutdown() }
        #expect(missingEngine.refreshCodexQuotaIfNeeded(isVisible: true, lowPowerMode: false))
        let missDeadline = QuotaClock.now() + 5
        while missingEngine.isQuotaSyncing() && QuotaClock.now() < missDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(!missingEngine.refreshCodexQuotaIfNeeded(isVisible: true, lowPowerMode: false))

        // Seed stale valid disk cache (200s old) and force a failing auto-refresh -> valid cache preserved!
        let staleCacheURL = dir.appendingPathComponent("stale-q.json")
        let seeded = QuotaPayload(
            available: true, mode: "chatgpt_official", plan_type: "plus",
            primary: QuotaWindow(used_percent: 12, remaining_percent: 88, window_minutes: 300, resets_at: Date().timeIntervalSince1970 + 3600),
            secondary: nil, reset_credits_available: 0,
            fetched_at: Date().timeIntervalSince1970 - 200, reason: nil
        )
        try GravdexPaths.atomicWriteJSON(seeded, to: staleCacheURL)
        try Data("1".utf8).write(to: failFlag)
        let staleEngine = CodexEngine(
            jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs3")),
            telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("t3.jsonl")),
            bindingStore: bindings, quotaURL: staleCacheURL,
            configURL: dir.appendingPathComponent("config3.toml"),
            binaryLookup: { stub.path }, agyBinaryLookup: { nil }
        )
        defer { staleEngine.shutdown() }
        #expect(staleEngine.refreshCodexQuotaIfNeeded(isVisible: true, lowPowerMode: false))
        let failDeadline = QuotaClock.now() + 5
        while staleEngine.isQuotaSyncing() && QuotaClock.now() < failDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(staleEngine.getCachedQuota()?.available == true)
        #expect(staleEngine.getCachedQuota()?.primary?.remaining_percent == 88)
        #expect(!staleEngine.refreshCodexQuotaIfNeeded(isVisible: true, lowPowerMode: false))
    }

    @MainActor @Test func viewModelAutoQuotaWiringActivityAndNoOpSnapshots() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let agyStub = dir.appendingPathComponent("agy-vm-stub")
        let script = #"""
        #!/usr/bin/python3
        import json
        print(json.dumps({
            "status": "SUCCESS",
            "command": {"name": "usage", "data": {"groups": [{
                "name": "Gemini Models",
                "buckets": [{"id": "g5", "name": "5h", "window": "5h", "remaining_fraction": 0.91, "reset_time": "2026-12-20T00:00:00Z"}]
            }]}}
        }))
        """#
        try Data(script.utf8).write(to: agyStub)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: agyStub.path)

        let bindings = BindingStore(
            bindingsURL: dir.appendingPathComponent("b"), agySessionsURL: dir.appendingPathComponent("a"),
            runtimeCtxURL: dir.appendingPathComponent("r"), projectsDir: dir,
            databaseURL: dir.appendingPathComponent("agy.db"), annotationsDir: dir.appendingPathComponent("annotations")
        )
        let engine = CodexEngine(
            jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs")),
            telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("t")),
            bindingStore: bindings, quotaURL: dir.appendingPathComponent("q"),
            configURL: dir.appendingPathComponent("c"), binaryLookup: { nil },
            agyQuotaURL: dir.appendingPathComponent("aq.json"), agyBinaryLookup: { agyStub.path }
        )
        let vm = GravdexViewModel(engine: engine, language: .en)
        defer { vm.stopObserving(); engine.shutdown() }

        // Surface visibility tracks popover and overview tab.
        #expect(!vm.isQuotaSurfaceVisible)
        vm.isMainWindowVisible = true
        vm.activeTab = .jobs
        #expect(!vm.isQuotaSurfaceVisible)
        vm.activeTab = .overview
        #expect(vm.isQuotaSurfaceVisible)
        vm.isMainWindowVisible = false
        vm.isPopoverShown = true
        #expect(vm.isQuotaSurfaceVisible)

        // Activity tracking detects session transitions after initial seed.
        vm.agySessions = [AgySession(id: "s1", title: "T", summary: "", project_id: "p", project_name: "P", workspace_path: dir.path, run_state: "RUN_STATE_RUNNING", update_time: "2026-12-17T01:00:00Z")]
        vm.agySessions = [AgySession(id: "s1", title: "T", summary: "", project_id: "p", project_name: "P", workspace_path: dir.path, run_state: "RUN_STATE_IDLE", update_time: "2026-12-17T01:01:00Z")]

        // Trigger auto-refresh via handleSystemWake while observing and confirm live Agy quota hydrates.
        vm.startObserving()
        vm.handleSystemWake()
        let deadline = QuotaClock.now() + 5
        while vm.agyQuota?.primaryRemainingPercent != 91 && QuotaClock.now() < deadline {
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        #expect(vm.agyQuota?.primaryRemainingPercent == 91)

        // Identical UIStateSnapshot emits zero objectWillChange notifications.
        let snap = UIStateSnapshot(
            stats: vm.stats, jobs: vm.jobs, quota: vm.quota, agyQuota: vm.agyQuota,
            codexQuotaLivePush: vm.codexQuotaLivePush, quotaSyncing: vm.quotaSyncing,
            sampledProcess: false, runtime: vm.runtime, bindings: vm.bindings,
            sessions: vm.agySessions, messages: vm.bridgeMessages, syncedProjects: vm.syncedProjects
        )
        vm.apply(snap)
        var changes = 0
        let sub = vm.objectWillChange.sink { changes += 1 }
        withExtendedLifetime(sub) { vm.apply(snap) }
        #expect(changes == 0)
    }

    @Test func quotaRefreshPolicyIntervalsBackoffAndLowPower() {
        let base = QuotaRefreshPolicy.Context(
            nowMono: 1000,
            nowEpoch: 1_800_000_000,
            isVisible: true,
            lowPowerMode: false,
            lastAttemptMono: 940,
            lastSuccessMono: 940,
            lastFetchedEpoch: 1_799_999_940,
            consecutiveFailures: 0,
            missingBinary: false,
            resetTimestamps: [1_800_010_000],
            hadRecentActivity: false,
            codexRunning: true
        )

        // Codex: 60s old is still fresh (<90s visible), 91s triggers refresh.
        #expect(!QuotaRefreshPolicy.shouldRefreshCodex(base))
        var codexVisibleStale = base; codexVisibleStale.nowMono = 1031
        #expect(QuotaRefreshPolicy.shouldRefreshCodex(codexVisibleStale))

        // Codex hidden: 91s is fresh (<300s), 301s triggers refresh; Low Power Mode doubles to 600s.
        var codexHidden = base; codexHidden.isVisible = false; codexHidden.nowMono = 1031
        #expect(!QuotaRefreshPolicy.shouldRefreshCodex(codexHidden))
        codexHidden.nowMono = 1241
        #expect(QuotaRefreshPolicy.shouldRefreshCodex(codexHidden))
        codexHidden.lowPowerMode = true
        #expect(!QuotaRefreshPolicy.shouldRefreshCodex(codexHidden))
        codexHidden.nowMono = 1541
        #expect(QuotaRefreshPolicy.shouldRefreshCodex(codexHidden))

        // Codex reset boundary triggers promptly once past grace (2s).
        var codexReset = base
        codexReset.resetTimestamps = [1_799_999_995]
        #expect(QuotaRefreshPolicy.shouldRefreshCodex(codexReset))

        // Codex failure backoff escalates cleanly.
        var codexFail = base; codexFail.consecutiveFailures = 2; codexFail.nowMono = 995
        #expect(!QuotaRefreshPolicy.shouldRefreshCodex(codexFail))
        codexFail.nowMono = 1001
        #expect(QuotaRefreshPolicy.shouldRefreshCodex(codexFail))

        // Antigravity: 120s with activity refreshes when visible, 180s when idle visible.
        var agy = base; agy.nowMono = 1061
        #expect(!QuotaRefreshPolicy.shouldRefreshAntigravity(agy))
        agy.hadRecentActivity = true
        #expect(QuotaRefreshPolicy.shouldRefreshAntigravity(agy))
        agy.hadRecentActivity = false; agy.nowMono = 1121
        #expect(QuotaRefreshPolicy.shouldRefreshAntigravity(agy))

        // Antigravity hidden pauses completely in Low Power Mode, otherwise 10m active / 15m idle.
        var agyHidden = base; agyHidden.isVisible = false; agyHidden.nowMono = 1541
        #expect(!QuotaRefreshPolicy.shouldRefreshAntigravity(agyHidden))
        agyHidden.hadRecentActivity = true
        #expect(QuotaRefreshPolicy.shouldRefreshAntigravity(agyHidden))
        agyHidden.lowPowerMode = true
        #expect(!QuotaRefreshPolicy.shouldRefreshAntigravity(agyHidden))

        // Missing binary enforces 10-minute cooldown.
        var missing = base; missing.missingBinary = true; missing.nowMono = 1200
        #expect(!QuotaRefreshPolicy.shouldRefreshAntigravity(missing))
        #expect(!QuotaRefreshPolicy.shouldRefreshCodex(missing))
        missing.nowMono = 1541
        #expect(QuotaRefreshPolicy.shouldRefreshAntigravity(missing))
        #expect(QuotaRefreshPolicy.shouldRefreshCodex(missing))
    }

    @Test func statusBarDualQuotaSummaryAndRenderer() throws {
        let now = Date().timeIntervalSince1970
        let agy = AgyQuotaPayload(
            available: true, mode: "agy_cli", summary: nil,
            groups: [
                AgyQuotaGroup(id: "g", name: "Gemini Models", description: nil, buckets: [
                    AgyQuotaBucket(id: "g5", name: "5h", window: "5h", remaining_percent: 95, used_percent: 5, window_minutes: 300, resets_at: now + 3600, detail: nil),
                    AgyQuotaBucket(id: "gw", name: "7d", window: "weekly", remaining_percent: 33, used_percent: 67, window_minutes: 10080, resets_at: now + 86400, detail: nil),
                ])
            ],
            fetched_at: now, reason: nil
        )
        let codex = QuotaPayload(
            available: true, mode: "chatgpt_official", plan_type: "pro",
            primary: QuotaWindow(used_percent: 40, remaining_percent: 60, window_minutes: 300, resets_at: now + 7200),
            secondary: QuotaWindow(used_percent: 34, remaining_percent: 66, window_minutes: 10080, resets_at: now + 200000),
            reset_credits_available: 0, fetched_at: now, reason: nil
        )
        let both = QuotaPresentation.statusBarSummary(codex: codex, agy: agy, lang: .zh)
        #expect(both.columns == [
            StatusBarQuotaColumn(group: 0, header: "AGY 5H", remainingPercent: 95),
            StatusBarQuotaColumn(group: 0, header: "AGY 7D", remainingPercent: 33),
            StatusBarQuotaColumn(group: 1, header: "CODEX", remainingPercent: 60),
        ])
        #expect(both.tooltip.contains("Antigravity") && both.tooltip.contains("Codex (PRO)"))

        // Healthy columns produce a native macOS template image; low-quota warning switches to semantic color.
        let healthyImg = try #require(StatusBarQuotaRenderer.makeImage(columns: both.columns))
        #expect(healthyImg.isTemplate)
        #expect(healthyImg.size.height == 22 && healthyImg.size.width > 95 && healthyImg.size.width < 160)

        let warnCols = [
            StatusBarQuotaColumn(group: 0, header: "AGY 5H", remainingPercent: 95),
            StatusBarQuotaColumn(group: 0, header: "AGY 7D", remainingPercent: 22),
            StatusBarQuotaColumn(group: 1, header: "CODEX", remainingPercent: 8),
        ]
        let warnImg = try #require(StatusBarQuotaRenderer.makeImage(columns: warnCols))
        #expect(!warnImg.isTemplate)

        let codexOnly = QuotaPresentation.statusBarSummary(codex: codex, agy: nil, lang: .en)
        #expect(codexOnly.columns == [
            StatusBarQuotaColumn(group: 1, header: "CODEX 5H", remainingPercent: 60),
            StatusBarQuotaColumn(group: 1, header: "CODEX 7D", remainingPercent: 66),
        ])

        let agyOnly = QuotaPresentation.statusBarSummary(codex: nil, agy: agy, lang: .en)
        #expect(agyOnly.columns == [
            StatusBarQuotaColumn(group: 0, header: "AGY 5H", remainingPercent: 95),
            StatusBarQuotaColumn(group: 0, header: "AGY 7D", remainingPercent: 33),
        ])

        #expect(StatusBarQuotaRenderer.makeImage(columns: []) == nil)

        // Optional Retina 2x visual preview dump on realistic Dark & Light macOS menu bar strips.
        if let dumpDir = ProcessInfo.processInfo.environment["GRAVDEX_RENDER_PREVIEW_DIR"] {
            let base = URL(fileURLWithPath: dumpDir, isDirectory: true)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            func renderStrip(columns: [StatusBarQuotaColumn], dark: Bool, filename: String) throws {
                let img = try #require(StatusBarQuotaRenderer.makeImage(columns: columns))
                let scale: CGFloat = 2
                let stripW = img.size.width + 48
                let stripH: CGFloat = 28
                let pxW = Int(stripW * scale), pxH = Int(stripH * scale)
                let rep = try #require(NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: pxW, pixelsHigh: pxH,
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0
                ))
                rep.size = NSSize(width: stripW, height: stripH)
                NSGraphicsContext.saveGraphicsState()
                let ctx = try #require(NSGraphicsContext(bitmapImageRep: rep))
                NSGraphicsContext.current = ctx
                let appearance = try #require(NSAppearance(named: dark ? .darkAqua : .aqua))
                appearance.performAsCurrentDrawingAppearance {
                    let bg = dark
                        ? NSColor(srgbRed: 0.22, green: 0.28, blue: 0.38, alpha: 1.0)
                        : NSColor(srgbRed: 0.87, green: 0.90, blue: 0.94, alpha: 1.0)
                    bg.setFill()
                    NSRect(x: 0, y: 0, width: stripW, height: stripH).fill()
                    // Draw template images in real menu-bar white/black just as NSStatusBarButton does.
                    if img.isTemplate {
                        let tinted = NSImage(size: img.size, flipped: false) { rect in
                            img.draw(in: rect)
                            (dark ? NSColor.white : NSColor.black).set()
                            rect.fill(using: .sourceAtop)
                            return true
                        }
                        tinted.draw(in: NSRect(x: 24, y: (stripH - img.size.height) * 0.5, width: img.size.width, height: img.size.height))
                    } else {
                        img.draw(in: NSRect(x: 24, y: (stripH - img.size.height) * 0.5, width: img.size.width, height: img.size.height))
                    }
                }
                NSGraphicsContext.restoreGraphicsState()
                if let png = rep.representation(using: .png, properties: [:]) {
                    try png.write(to: base.appendingPathComponent(filename))
                }
            }
            try renderStrip(columns: both.columns, dark: true, filename: "menubar-healthy-dark.png")
            try renderStrip(columns: both.columns, dark: false, filename: "menubar-healthy-light.png")
            try renderStrip(columns: warnCols, dark: true, filename: "menubar-alert-dark.png")
            try renderStrip(columns: warnCols, dark: false, filename: "menubar-alert-light.png")
        }
    }

    @MainActor @Test func dualQuotaViewsRenderCleanlyInDarkAndLight() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bindings = BindingStore(
            bindingsURL: dir.appendingPathComponent("b"), agySessionsURL: dir.appendingPathComponent("a"),
            runtimeCtxURL: dir.appendingPathComponent("r"), projectsDir: dir,
            databaseURL: dir.appendingPathComponent("agy.db"), annotationsDir: dir.appendingPathComponent("annotations")
        )
        let engine = CodexEngine(
            jobStore: JobFileStore(dir: dir.appendingPathComponent("jobs")),
            telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("t")),
            bindingStore: bindings, quotaURL: dir.appendingPathComponent("q"),
            configURL: dir.appendingPathComponent("c"), binaryLookup: { nil }, agyBinaryLookup: { nil }
        )
        let vm = GravdexViewModel(engine: engine, language: .zh)
        defer { vm.stopObserving() }

        let now = Date().timeIntervalSince1970
        vm.runtime.mcpListening = true
        vm.runtime.codexState = "running"
        vm.runtime.appUptimeSec = 7420
        vm.runtime.appRssMb = 68
        vm.quota = QuotaPayload(
            available: true, mode: "chatgpt_official", plan_type: "pro",
            primary: QuotaWindow(used_percent: 18, remaining_percent: 82, window_minutes: 300, resets_at: now + 9800),
            secondary: QuotaWindow(used_percent: 34, remaining_percent: 66, window_minutes: 10080, resets_at: now + 310000),
            reset_credits_available: 1, fetched_at: now - 15, reason: nil
        )
        vm.agyQuota = AgyQuotaPayload(
            available: true, mode: "agy_cli", summary: nil,
            groups: [
                AgyQuotaGroup(id: "gemini-0", name: "Gemini Models", description: "Gemini 4 Neon, Carbon, Hydrogen", buckets: [
                    AgyQuotaBucket(id: "gemini-5h", name: "5-Hour", window: "5h", remaining_percent: 99, used_percent: 1, window_minutes: 300, resets_at: now + 16140, detail: nil),
                    AgyQuotaBucket(id: "gemini-weekly", name: "Weekly", window: "weekly", remaining_percent: 33, used_percent: 67, window_minutes: 10080, resets_at: now + 223200, detail: nil),
                ]),
                AgyQuotaGroup(id: "3p-1", name: "Claude and GPT models", description: "Claude Opus 5.5, Sonnet 5.5", buckets: [
                    AgyQuotaBucket(id: "3p-5h", name: "5-Hour", window: "5h", remaining_percent: 100, used_percent: 0, window_minutes: 300, resets_at: nil, detail: nil),
                    AgyQuotaBucket(id: "3p-weekly", name: "Weekly", window: "weekly", remaining_percent: 94, used_percent: 6, window_minutes: 10080, resets_at: now + 198000, detail: nil),
                ]),
            ],
            fetched_at: now - 12, reason: nil
        )

        vm.notifyEnabled = true
        // Also test popover with a realistic long active wire to ensure capsules never wrap or clip.
        let longWire = SessionBinding(
            id: "w-long", agy_conversation_id: "a1",
            agy_title: "Refactor Distributed Telemetry Pipeline & Dual Quota Engine",
            codex_thread_id: "c1",
            codex_title: "Implement Adaptive Rate-Limit Sync With Zero Polling Overhead",
            cwd: dir.path, model: "gpt-6.2-astra", reasoning_effort: "xhigh",
            service_tier: "priority", enabled: true
        )
        vm.bindings = [longWire]
        vm.activeBindingId = longWire.id

        let dumpDir = ProcessInfo.processInfo.environment["GRAVDEX_RENDER_PREVIEW_DIR"]
        for mode in ["dark", "light"] {
            vm.appearanceMode = mode
            let palette = GravdexPalette(isDark: mode == "dark")
            for lang in [AppLanguage.zh, AppLanguage.en] {
                vm.language = lang
                let popRenderer = ImageRenderer(content: MenuBarPopoverView(vm: vm))
                popRenderer.scale = 2
                let popImg = try #require(popRenderer.cgImage)
                #expect(popImg.width > 600 && popImg.height > 700)

                let cardView = DualQuotaOverviewCard(
                    agyQuota: vm.agyQuota,
                    codexQuota: vm.quota,
                    codexLivePush: true,
                    syncing: false,
                    compact: false,
                    palette: palette,
                    language: lang
                )
                .padding(16)
                .frame(width: 960)
                .background(palette.bg)
                .preferredColorScheme(mode == "dark" ? .dark : .light)
                let cardRenderer = ImageRenderer(content: cardView)
                cardRenderer.scale = 2
                let cardImg = try #require(cardRenderer.cgImage)
                #expect(cardImg.width == 1920 && cardImg.height > 300)

                // Exercise compact, syncing, summary_only, unavailable, and resetCredits branches.
                let summaryAgy = AgyQuotaPayload(available: true, mode: "summary_only", summary: "Gemini Teams Quota · Active", groups: [], fetched_at: now, reason: nil)
                let creditsCodex = QuotaPayload(
                    available: true, mode: "chatgpt_official", plan_type: "pro",
                    primary: QuotaWindow(used_percent: 40, remaining_percent: 60, window_minutes: 10080, resets_at: now + 86400),
                    secondary: nil, reset_credits_available: 2, fetched_at: now, reason: nil
                )
                let compactDegraded = DualQuotaOverviewCard(
                    agyQuota: summaryAgy, codexQuota: creditsCodex,
                    codexLivePush: false, syncing: true, compact: true, palette: palette, language: lang
                ).frame(width: 520)
                #expect(ImageRenderer(content: compactDegraded).cgImage != nil)

                let asymmetricNil = DualQuotaOverviewCard(
                    agyQuota: nil, codexQuota: vm.quota,
                    codexLivePush: false, syncing: false, compact: false, palette: palette, language: lang
                ).frame(width: 960)
                #expect(ImageRenderer(content: asymmetricNil).cgImage != nil)

                let rootRenderer = ImageRenderer(content: GravdexRootView(vm: vm).frame(width: 1080, height: 760))
                rootRenderer.scale = 2
                let rootImg = try #require(rootRenderer.cgImage)
                #expect(rootImg.width == 2160 && rootImg.height == 1520)

                if let dumpDir, lang == .zh {
                    let base = URL(fileURLWithPath: dumpDir, isDirectory: true)
                    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
                    for (name, cg) in [("popover-\(mode).png", popImg), ("overview-card-\(mode).png", cardImg)] {
                        let rep = NSBitmapImageRep(cgImage: cg)
                        if let png = rep.representation(using: .png, properties: [:]) {
                            try png.write(to: base.appendingPathComponent(name))
                        }
                    }
                }
            }
        }
    }
}
