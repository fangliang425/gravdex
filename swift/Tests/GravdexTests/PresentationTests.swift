import AppKit
import Combine
import SwiftUI
import Testing
@testable import GravdexCore

@Suite struct PresentationTests {
    private func luminance(_ color: Color) throws -> Double {
        let rgb = try #require(NSColor(color).usingColorSpace(.sRGB))
        func linear(_ c: CGFloat) -> Double {
            c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
    }

    @Test(arguments: [true, false]) func semanticContrast(dark: Bool) throws {
        let p = GravdexPalette(isDark: dark)
        for background in [p.surface, p.surfaceSoft] {
            for color in [p.accent, p.cyan, p.ok, p.warn, p.err, p.purple, p.text, p.muted, p.subtle] {
                let a = try luminance(color), b = try luminance(background)
                #expect((max(a, b) + 0.05) / (min(a, b) + 0.05) >= 4.5)
            }
        }
    }

    @MainActor @Test func connectedWireAtMinimumWindowSize() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (vm, store) = isolatedModel(in: dir)
        let wire = try store.upsertBinding(agyId: "a", agyTitle: "核心服务", codexId: "b", codexTitle: "Codex",
                                           cwd: dir.path, model: nil, effort: nil)
        vm.activeTab = .topology
        vm.appearanceMode = "dark"
        vm.bindings = [wire]
        vm.agySessions = store.listAgySessions()
        vm.codexThreads = [CodexThreadInfo(id: "b", name: "Codex", preview: "", cwd: dir.path,
                                           project_name: "工作区", model: "test", reasoning_effort: "high",
                                           branch: "", updated_at: 1, active_in_memory: false)]

        var bounds: [String: CGRect] = [:]
        func capture(_ anchors: [String: Anchor<CGRect>], in geo: GeometryProxy) -> Color {
            bounds = anchors.mapValues { geo[$0] }
            return .clear
        }
        let root = GravdexRootView(vm: vm).frame(width: 940, height: 640)
            .overlayPreferenceValue(PortAnchorKey.self) { anchors in
                GeometryReader { geo in capture(anchors, in: geo) }
            }
        let renderer = ImageRenderer(content: root)
        renderer.scale = 2
        let rendered = try #require(renderer.cgImage)
        let left = try #require(bounds["leftViewport"]), right = try #require(bounds["rightViewport"])
        let start = try #require(bounds["agy:a"]), end = try #require(bounds["codex:b"])
        #expect(left.height >= 150 && right.height >= 150)
        let x = Int((start.midX + end.midX) * renderer.scale / 2)
        let y = Int((start.midY + end.midY) * renderer.scale / 2)
        // The symmetric cubic crosses halfway between the two visible port centers.
        func hasWirePixel(_ image: CGImage) -> Bool {
            let bitmap = NSBitmapImageRep(cgImage: image)
            let pixels = [y, image.height - 1 - y].flatMap { row in
                (row-2...row+2).compactMap { bitmap.colorAt(x: x, y: $0)?.usingColorSpace(.sRGB) }
            }
            return pixels.contains { $0.blueComponent > 0.7 && $0.blueComponent - $0.redComponent > 0.3 }
        }
        #expect(hasWirePixel(rendered))
        vm.bindings[0].enabled = false
        let pausedRenderer = ImageRenderer(content: root)
        pausedRenderer.scale = renderer.scale
        let paused = try #require(pausedRenderer.cgImage)
        #expect(!hasWirePixel(paused))
    }

    @Test func quotaWindowTitles() {
        for (minutes, expectedZh, expectedEn) in [
            (300, "5 小时额度", "5-Hour Limit"),
            (10080, "周额度 (7 天)", "Weekly Limit (7d)"),
            (1440, "1 天额度", "1-Day Limit"),
            (2880, "2 天额度", "2-Day Limit"),
            (45, "45 分钟额度", "45-Min Limit"),
            (90, "90 分钟额度", "90-Min Limit"),
            (0, "备用", "Fallback"),
            (-1, "备用", "Fallback"),
        ] {
            let win = QuotaWindow(used_percent: 22, remaining_percent: 78, window_minutes: minutes)
            #expect(GravdexFmt.quotaWindowTitle(win, fallback: "备用", lang: .zh) == expectedZh)
            #expect(GravdexFmt.quotaWindowTitle(win, fallback: "Fallback", lang: .en) == expectedEn)
        }
        #expect(GravdexFmt.quotaWindowTitle(nil, fallback: "备用", lang: .zh) == "备用")
        #expect(GravdexFmt.quotaWindowTitle(nil, fallback: "Fallback", lang: .en) == "Fallback")
    }

    @Test func secondaryQuotaAndProResetCredits() {
        let week = QuotaWindow(used_percent: 22, remaining_percent: 78, window_minutes: 10080)
        let short = QuotaWindow(used_percent: 0, remaining_percent: 100, window_minutes: 300)
        var quota = QuotaPayload(available: true, mode: "chatgpt_official", plan_type: "pro",
                                 primary: week, secondary: nil, reset_credits_available: 1)
        #expect(SecondaryQuotaCard(quota: quota, lang: .zh) == .resetCredits(1))
        #expect(SecondaryQuotaCard(quota: quota, lang: .en) == .resetCredits(1))
        quota.secondary = short
        #expect(SecondaryQuotaCard(quota: quota, lang: .zh) == .window("5 小时额度", short))
        #expect(SecondaryQuotaCard(quota: quota, lang: .en) == .window("5-Hour Limit", short))
        quota.secondary = nil
        quota.reset_credits_available = 0
        #expect(SecondaryQuotaCard(quota: quota, lang: .zh) == .window("短期额度", nil))
        #expect(SecondaryQuotaCard(quota: quota, lang: .en) == .window("Short-Term Limit", nil))
        quota.primary = short
        #expect(SecondaryQuotaCard(quota: quota, lang: .zh) == .window("周额度 (7 天)", nil))
        #expect(SecondaryQuotaCard(quota: quota, lang: .en) == .window("Weekly Limit (7d)", nil))
    }

    @Test func jobStatusLabels() {
        for (status, zh, en) in [
            ("running", "运行中", "Running"),
            ("completed", "已完成", "Completed"),
            ("failed", "失败", "Failed"),
            ("cancelled", "已取消", "Cancelled"),
            ("interrupted", "已中断", "Interrupted"),
            ("needs_input", "等待确认", "Needs Input"),
            ("custom", "custom", "custom"),
        ] {
            #expect(GravdexFmt.jobStatusLabel(status, lang: .zh) == zh)
            #expect(GravdexFmt.jobStatusLabel(status, lang: .en) == en)
        }
    }

    @Test func oneLineMarkdownPreviews() {
        let text = "  **完成** [检查](https://example.org/check)\r\n__更新__\n`job_id`  "
        #expect(GravdexFmt.plainPreview(text) == "完成 检查 更新 job_id")
        #expect(GravdexFmt.plainPreview("a_b  *  b\t c") == "a_b * b c")
        #expect(GravdexFmt.plainPreview("") == "")
    }

    @Test func tablePreviewsAndSpeedNames() throws {
        #expect(GravdexFmt.plainPreview("**验收完成**。\n\n| 模块 | 已验证的行为 |\n|:---:|---:|\n| 存储 | 通过 |") == "验收完成。")
        #expect(GravdexFmt.plainPreview("验收完成。 | 模块 | 行为 | |---|---| | 存储 | 通过 |") == "验收完成。")
        #expect(GravdexFmt.plainPreview("| 模块 | 行为 |\n|---|---|\n| 存储 | 通过 |") == "模块 行为 存储 通过")
        #expect(GravdexFmt.plainPreview("摘要 | 完成") == "摘要 完成")
        #expect(GravdexFmt.plainPreview("支持 a|b 与 a || b") == "支持 a|b 与 a || b")
        let options = try ["2x", "1.5x", ""].enumerated().map { index, multiplier in
            try #require(CodexModelOption.parse(["slug": "m\(index)", "service_tiers": [
                ["id": "priority", "name": "Fast", "description": "\(multiplier) speed"]]]))
        }
        for (id, model, zh, en) in [
            ("priority", "m0", "Fast (2x)", "Fast (2x)"),
            ("fast", "m1", "Fast (1.5x)", "Fast (1.5x)"),
            ("priority", "m2", "Fast", "Fast"),
            ("priority", "missing", "Fast", "Fast"),
            ("default", "m0", "标准", "Standard"),
            ("standard", "m0", "标准", "Standard"),
            ("ultrafast", "m1", "Ultrafast", "Ultrafast"),
        ] {
            #expect(CodexServiceTierOption.displayName(for: id, options: options, modelId: model, lang: .zh) == zh)
            #expect(CodexServiceTierOption.displayName(for: id, options: options, modelId: model, lang: .en) == en)
        }
    }

    @MainActor @Test func bilingualTabsAndLiveLanguageSwitch() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(MainTab.allCases.map { $0.title(lang: .zh) } == ["概览", "连线协作", "任务与历史", "宿主与进程"])
        #expect(MainTab.allCases.map { $0.title(lang: .en) } == ["Overview", "Wiring", "Jobs & History", "Host & Process"])
        #expect(AppLanguage.zh.toggleLabel == "EN" && AppLanguage.en.toggleLabel == "中文")
        let (vm, _) = isolatedModel(in: dir, language: .en)
        defer { vm.stopObserving() }
        #expect(vm.language == .en && vm.t("中文", "English") == "English")
        var observed: [AppLanguage] = []
        vm.onLanguageChanged = { observed.append($0) }
        vm.language = .zh
        #expect(vm.t("中文", "English") == "中文")
        vm.language = .en
        #expect(GravdexFmt.projectName("", lang: .en) == "General")
        #expect(GravdexFmt.projectName("", lang: .zh) == "通用")
        #expect(observed.isEmpty)
    }

    @MainActor @Test func firstLocalRefreshLoadsModelsAndBoundCardSelectsChannel() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (vm, store) = isolatedModel(in: dir)
        defer { vm.stopObserving() }
        let wire = try store.upsertBinding(agyId: "a", agyTitle: "旧名", codexId: "t", codexTitle: "开发", cwd: dir.path,
                                           model: "m", effort: "low", serviceTier: "priority")
        let options: [[String: Any]] = [["slug": "m", "display_name": "模型 M",
                                          "service_tiers": [["id": "priority", "name": "Fast", "description": "2x"]]]]
        try JSONSerialization.data(withJSONObject: ["models": options]).write(to: dir.appendingPathComponent("models_cache.json"))
        vm.refreshLocalState()
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        while vm.modelOptions.isEmpty && ProcessInfo.processInfo.systemUptime < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(vm.modelOptions.count == 1 && vm.configLabel(wire) == "模型 M · low · Fast (2x)")
        var session = try #require(vm.agySessions.first)
        session.title = "实时会话标题"
        vm.agySessions = [session]
        #expect(vm.agyTitle(for: wire) == "实时会话标题")
        vm.pairingAgyId = "other"
        vm.selectAgy(session)
        #expect(vm.activeBindingId == wire.id && vm.pairingAgyId == nil)
        vm.bindings[0].enabled = false
        #expect(vm.occupant(of: "t", except: "other")?.id == wire.id)
        session.id = "other"
        session.binding_id = nil
        vm.selectAgy(session)
        let occupied = CodexThreadInfo(id: "t", name: "开发", preview: "", cwd: dir.path, project_name: "项目",
                                       model: "m", reasoning_effort: "low", branch: "", updated_at: 0, active_in_memory: false)
        vm.connectWire(agy: session, codex: occupied)
        #expect(vm.pairingAgyId == "other" && vm.toastMessage?.contains("已被「实时会话标题」占用") == true)
    }

    @Test func wiredSessionDisplayTitle() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sessions = dir.appendingPathComponent("sessions.json")
        let store = BindingStore(bindingsURL: dir.appendingPathComponent("bindings.json"), agySessionsURL: sessions,
                                 messagesURL: dir.appendingPathComponent("messages"), runtimeCtxURL: dir.appendingPathComponent("ctx"),
                                 projectsDir: dir.appendingPathComponent("projects"), databaseURL: dir.appendingPathComponent("agy.db"), annotationsDir: dir.appendingPathComponent("annotations"))
        let project = "sample-workspace"
        let rows = [("project", project), ("blank", ""), ("custom", "独立会话"), ("unwired", project)]
        let data = rows.map { ["id": $0.0, "title": $0.1, "project_name": project, "workspace_path": dir.path, "summary": "最近消息"] }
        try JSONSerialization.data(withJSONObject: ["conversations": data]).write(to: sessions)
        for id in ["project", "blank", "custom"] {
            _ = try store.upsertBinding(agyId: id, agyTitle: "核心服务", codexId: id, codexTitle: "", cwd: dir.path, model: nil, effort: nil)
        }
        let loaded = Dictionary(uniqueKeysWithValues: store.listAgySessions().map { ($0.id, $0) })
        #expect(loaded["project"]?.title == "核心服务")
        #expect(loaded["project"]?.project_name == project)
        #expect(loaded["blank"]?.title == "核心服务")
        #expect(loaded["custom"]?.title == "独立会话")
        #expect(loaded["unwired"]?.title == project)
    }

    @Test func orbAnimationGates() {
        for phase: OrbPhase in [.connecting, .thinking, .coding, .executing, .waiting] {
            #expect(ParticleOrbView.animates(phase, visible: true, reduced: false, lowPower: false))
            #expect(!ParticleOrbView.animates(phase, visible: false, reduced: false, lowPower: false))
            #expect(!ParticleOrbView.animates(phase, visible: true, reduced: true, lowPower: false))
            #expect(!ParticleOrbView.animates(phase, visible: true, reduced: false, lowPower: true))
        }
        for phase: OrbPhase in [.idle, .completed, .failed] {
            #expect(!ParticleOrbView.animates(phase, visible: true, reduced: false, lowPower: false))
        }
    }

    @Test func barGeometry() {
        let palette = GravdexPalette(isDark: false)
        for width: CGFloat in [0, 1, 2, 3, 4, 27, 100, 4096] {
            let segments = TokenVialBar.widths(width: width, input: 200, cached: 50, output: 100)
            let gaps = max(0, segments.filter { $0 > 0 }.count - 1)
            #expect(segments.reduce(0, +) + 1.5 * CGFloat(gaps) <= width + 0.00001)
            let normal = DottedProgressBar.layout(width: width, progress: 0.55, terminal: false, idle: false)
            #expect(normal.pill + CGFloat(normal.dots) * 8 <= width)
            let failed = DottedProgressBar.layout(width: width, progress: 0.88, terminal: true, idle: false)
            #expect(failed.pill == width && failed.dots == 0)
        }
        #expect(DottedProgressBar(progress: 0.88, isCompleted: false, isIdle: false, palette: palette, isFailed: true).barColor == palette.err)
    }

    @MainActor private func isolatedModel(in dir: URL, language: AppLanguage = .zh) -> (GravdexViewModel, BindingStore) {
        let bindings = BindingStore(bindingsURL: dir.appendingPathComponent("b"), agySessionsURL: dir.appendingPathComponent("a"), messagesURL: dir.appendingPathComponent("m"), runtimeCtxURL: dir.appendingPathComponent("r"), projectsDir: dir, databaseURL: dir.appendingPathComponent("agy.db"), annotationsDir: dir.appendingPathComponent("annotations"), languageProvider: { language })
        let engine = CodexEngine(jobStore: JobFileStore(dir: dir), telemetryStore: TelemetryStore(fileURL: dir.appendingPathComponent("t")), bindingStore: bindings, quotaURL: dir.appendingPathComponent("q"), configURL: dir.appendingPathComponent("c"), binaryLookup: { nil })
        return (GravdexViewModel(engine: engine, language: language), bindings)
    }

    @MainActor @Test func refreshGates() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (vm, _) = isolatedModel(in: dir)
        vm.startRefreshTimer()
        defer { vm.stopObserving() }
        #expect(vm.scheduledRefreshInterval == 60)
        vm.isPopoverShown = true
        #expect(vm.scheduledRefreshInterval == 1)
        vm.isPopoverShown = false
        vm.isMainWindowVisible = true
        var rt = RuntimeSnapshot()
        rt.appUptimeSec = 120
        rt.appRssMb = 25
        let snapshot = UIStateSnapshot(stats: TelemetryStats(), jobs: [], quota: nil, sampledProcess: true, runtime: rt, bindings: [], sessions: [], messages: [])
        vm.apply(snapshot)
        #expect(vm.runtime.appUptimeSec == 0)
        vm.activeTab = .runtime
        vm.apply(snapshot)
        #expect(vm.runtime.appUptimeSec == 120)
        var changes = 0
        let subscription = vm.objectWillChange.sink { changes += 1 }
        withExtendedLifetime(subscription) { vm.apply(snapshot) }
        #expect(changes == 0)
        vm.isMainWindowVisible = false
        #expect(vm.scheduledRefreshInterval == 60)
        let job = try JSONDecoder().decode(JobRecord.self, from: Data(#"{"job_id":"busy","status":"running"}"#.utf8))
        vm.apply(UIStateSnapshot(stats: snapshot.stats, jobs: [job], quota: nil, sampledProcess: true, runtime: rt, bindings: [], sessions: [], messages: []))
        #expect(vm.scheduledRefreshInterval == 1)
    }
}
