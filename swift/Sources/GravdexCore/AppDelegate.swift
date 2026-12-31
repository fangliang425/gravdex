// Gravdex — Native Swift Entry Point, Menu Bar, Main Window & Exit Confirmation Guard

import AppKit
import Foundation
import SwiftUI
import UserNotifications

// MARK: - Bespoke Adaptive macOS Menu Bar Icon (Antigravity Apex -> Codex 3-Dot Core)

func makeGravdexStatusIcon(running: Bool, offline: Bool) -> NSImage {
    let size = NSSize(width: 18, height: 18)
    let img = NSImage(size: size, flipped: false) { _ in
        guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
        ctx.setAllowsAntialiasing(true)
        ctx.setStrokeColor(NSColor.labelColor.cgColor)
        ctx.setFillColor(NSColor.labelColor.cgColor)

        ctx.setLineWidth(1.85)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.move(to: CGPoint(x: 4.5, y: 10.6))
        ctx.addLine(to: CGPoint(x: 9.0, y: 15.2))
        ctx.addLine(to: CGPoint(x: 13.5, y: 10.6))
        ctx.strokePath()

        if offline {
            ctx.setLineWidth(1.3)
            ctx.setLineDash(phase: 0, lengths: [2, 2])
            ctx.move(to: CGPoint(x: 4.5, y: 4.2))
            ctx.addLine(to: CGPoint(x: 13.5, y: 4.2))
            ctx.strokePath()
        } else {
            ctx.setLineWidth(1.25)
            ctx.move(to: CGPoint(x: 9.0, y: 11.2))
            ctx.addLine(to: CGPoint(x: 9.0, y: 7.4))
            ctx.strokePath()

            let r: CGFloat = running ? 1.65 : 1.45
            let dots = [CGPoint(x: 9.0, y: 6.4), CGPoint(x: 5.5, y: 3.4), CGPoint(x: 12.5, y: 3.4)]
            for pt in dots {
                ctx.fillEllipse(in: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2))
            }
        }
        return true
    }
    img.isTemplate = true
    return img
}

// MARK: - App Delegate (Single-Process Unified Lifecycle + Mandatory Quit Alert)

@MainActor
public final class GravdexAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSPopoverDelegate, UNUserNotificationCenterDelegate {
    private let vm = GravdexViewModel()
    private let httpServer = LocalMCPHTTPServer(engine: CodexEngine.shared, port: GravdexMeta.defaultPort)
    private let stdioRelay = StdioRelay(engine: .shared)
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var mainWindow: NSWindow?
    private var confirmedQuit = false
    private var clickMonitor: Any?
    private var localMonitor: Any?
    private var lastClose = -Double.infinity
    private var didCleanup = false
    private var quitAlertVisible = false
    private var retryIndex = 0
    private var lastBindError: String?
    private var icons: [Int: NSImage] = [:]
    private var lastIcon: Int?
    private var lastQuotaColumns: [StatusBarQuotaColumn]?
    private var cachedQuotaImage: NSImage?
    private var bindRetryTimer: Timer?
    private var presentationToken: UInt64 = 0
    private var regularPolicyReadyAt: TimeInterval = 0
    private var hideAfterFullScreenExit = false

    static let mainWindowCollectionBehavior: NSWindow.CollectionBehavior = [.managed, .participatesInCycle, .fullScreenPrimary]

    static func configureMainWindowBehavior(_ window: NSWindow) {
        if window.level != .normal { window.level = .normal }
        if !window.styleMask.contains(.fullScreen) {
            window.collectionBehavior = mainWindowCollectionBehavior
        }
    }

    static func presentationDelay(
        wasRegular: Bool,
        now: TimeInterval,
        readyAt: inout TimeInterval,
        settleSeconds: TimeInterval = 0.05
    ) -> TimeInterval {
        if !wasRegular {
            readyAt = now + settleSeconds
        }
        return max(0, readyAt - now)
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(reopenWindow(_:)), name: GravdexMeta.reopenNotificationName, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(powerOff(_:)), name: NSWorkspace.willPowerOffNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(systemDidWake(_:)), name: NSWorkspace.didWakeNotification, object: nil)
        setupAppMenu()
        setupStatusBar()
        wireCallbacks()

        // Boot the built-in pure Swift MCP Streamable HTTP server right inside this single process!
        attemptBindMCPServer()

        vm.startObserving()
        updateStatusBar()
        showMainWindow(tab: .overview)
    }

    private func attemptBindMCPServer() {
        bindRetryTimer?.invalidate()
        bindRetryTimer = nil
        do {
            try httpServer.start()
            DispatchQueue.global(qos: .utility).async { CodexEngine.shared.bindingStore.syncProjectRules() }
            do {
                try stdioRelay.start { [weak self] in
                    guard let self, !self.didCleanup, !self.quitAlertVisible, self.vm.requestDesktopRestart() else { return false }
                    self.showMainWindow(tab: nil)
                    return true
                }
            }
            catch { CodexEngine.shared.recordDiag(source: "mcp", level: "warn", message: "Stdio relay: \(error.localizedDescription)") }
            CodexEngine.shared.scheduleOwnershipRecovery(after: 0)
            retryIndex = 0
            lastBindError = nil
            if vm.serverBindError != nil { vm.serverBindError = nil }
            if !vm.runtime.mcpListening { vm.runtime.mcpListening = true }
            vm.refreshLocalState()
        } catch {
            if vm.runtime.mcpListening { vm.runtime.mcpListening = false }
            let message = error.localizedDescription
            if lastBindError != message {
                lastBindError = message
                vm.serverBindError = message
                CodexEngine.shared.recordDiag(source: "mcp", level: "warn", message: message)
            }
            let delay: [TimeInterval] = [2, 5, 10, 30]
            let interval = delay[retryIndex]
            let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.didCleanup else { return }
                    self.bindRetryTimer = nil
                    self.attemptBindMCPServer()
                }
            }
            timer.tolerance = interval * 0.1
            bindRetryTimer = timer
            retryIndex = min(retryIndex + 1, delay.count - 1)
        }
    }

    @objc private func reopenWindow(_ note: Notification) { showMainWindow(tab: nil) }
    @objc private func systemDidWake(_ note: Notification) { vm.handleSystemWake() }
    @objc private func powerOff(_ note: Notification) {
        confirmedQuit = true
        if quitAlertVisible { NSApp.abortModal() }
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow(tab: nil)
        return true
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if confirmedQuit { return .terminateNow }
        if vm.isRestartingDesktop {
            showMainWindow(tab: nil)
            return .terminateCancel
        }
        if quitAlertVisible {
            NSApp.activate(ignoringOtherApps: true)
            return .terminateCancel
        }

        presentationToken &+= 1
        popover.animates = false
        popover.performClose(nil)
        popover.animates = true
        let running = vm.runningJobs.count
        let lang = vm.language
        let alert = NSAlert()
        if running > 0 {
            alert.alertStyle = .critical
            alert.messageText = GravdexL10n.text(
                "当前有 \(running) 个 Codex 任务正在运行",
                "\(running) Codex task\(running == 1 ? "" : "s") currently running",
                lang: lang
            )
            alert.informativeText = GravdexL10n.text(
                "退出 Gravdex 将立即停止内置的本地 MCP 服务（\(GravdexMeta.mcpURLString)）并中断运行中的任务。建议点击「保持后台运行」退回顶部菜单栏。",
                "Quitting Gravdex will stop the built-in local MCP server (\(GravdexMeta.mcpURLString)) and interrupt running tasks. Keep it running in the menu bar instead.",
                lang: lang
            )
            alert.addButton(withTitle: GravdexL10n.text("保持后台运行", "Keep Running in Background", lang: lang))
            alert.addButton(withTitle: GravdexL10n.text("强行退出并停止服务", "Force Quit & Stop Server", lang: lang))
        } else {
            alert.alertStyle = .warning
            alert.messageText = GravdexL10n.text(
                "确定要退出 Gravdex 并停止服务吗？",
                "Quit Gravdex and stop the MCP server?",
                lang: lang
            )
            alert.informativeText = GravdexL10n.text(
                "Gravdex 与本地 Codex MCP 服务合二为一，退出后将同时关闭 \(GravdexMeta.mcpURLString)，Antigravity 将暂时无法调用 Codex，直到再次打开 Gravdex。",
                "Gravdex hosts the local Codex MCP server at \(GravdexMeta.mcpURLString). Quitting will close the endpoint until Gravdex is opened again.",
                lang: lang
            )
            alert.addButton(withTitle: GravdexL10n.text("保持后台运行", "Keep Running in Background", lang: lang))
            alert.addButton(withTitle: GravdexL10n.text("确认退出并停止服务", "Quit & Stop Server", lang: lang))
        }

        alert.buttons[0].keyEquivalent = "\u{1b}"
        alert.buttons[1].hasDestructiveAction = true
        NSApp.activate(ignoringOtherApps: true)
        quitAlertVisible = true
        let response = alert.runModal()
        quitAlertVisible = false
        if confirmedQuit || response == .alertSecondButtonReturn {
            confirmedQuit = true
            cleanupBeforeExit()
            return .terminateNow
        }
        if mainWindow?.isVisible != true && NSApp.activationPolicy() == .regular {
            regularPolicyReadyAt = 0
            NSApp.setActivationPolicy(.accessory)
        }
        return .terminateCancel
    }

    public func applicationWillTerminate(_ notification: Notification) {
        cleanupBeforeExit()
    }

    private func cleanupBeforeExit() {
        guard !didCleanup else { return }
        didCleanup = true
        presentationToken &+= 1
        hideAfterFullScreenExit = false
        regularPolicyReadyAt = 0
        removePopoverMonitors()
        DistributedNotificationCenter.default().removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        bindRetryTimer?.invalidate()
        bindRetryTimer = nil
        MCPDispatcher.onBringWindowToFront = nil
        CodexEngine.shared.onJobTerminal = nil
        CodexEngine.shared.onApprovalRequested = nil
        vm.onMenuBarNeedsUpdate = nil
        vm.onOpenMainWindow = nil
        vm.onQuitRequested = nil
        vm.onLanguageChanged = nil
        mainWindow?.delegate = nil
        if GravdexMeta.supportsUserNotifications {
            UNUserNotificationCenter.current().delegate = nil
        }
        vm.stopObserving()
        stdioRelay.stop()
        httpServer.stop()
        CodexEngine.shared.shutdown()
    }

    // MARK: - Window & Menu Bar Management

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = statusItem.button {
            btn.imagePosition = .imageLeading
            btn.title = " Gravdex"
            btn.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            btn.target = self
            btn.action = #selector(togglePopover(_:))
        }

        let hosting = NSHostingController(rootView: MenuBarPopoverView(vm: vm))
        popover.contentViewController = hosting
        popover.delegate = self
        popover.behavior = .transient
        popover.animates = true
    }

    public func popoverDidShow(_ notification: Notification) {
        if !vm.isPopoverShown { vm.isPopoverShown = true; vm.refreshLocalState() }
        removePopoverMonitors()
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.popover.performClose(nil)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                if event.keyCode == 53 { self.popover.performClose(nil); return nil }
            } else if event.window !== self.popover.contentViewController?.view.window && event.window !== self.statusItem.button?.window {
                self.popover.performClose(nil)
            }
            return event
        }
    }

    public func popoverDidClose(_ notification: Notification) {
        lastClose = ProcessInfo.processInfo.systemUptime
        if vm.isPopoverShown { vm.isPopoverShown = false }
        removePopoverMonitors()
    }

    private func removePopoverMonitors() {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor); self.clickMonitor = nil }
        if let localMonitor { NSEvent.removeMonitor(localMonitor); self.localMonitor = nil }
    }

    private func wireCallbacks() {
        vm.onMenuBarNeedsUpdate = { [weak self] in
            self?.updateStatusBar()
        }
        vm.onOpenMainWindow = { [weak self] tab in
            self?.showMainWindow(tab: tab)
        }
        vm.onQuitRequested = {
            NSApp.terminate(nil)
        }
        vm.onLanguageChanged = { [weak self] _ in
            self?.setupAppMenu()
            self?.updateStatusBar()
        }
        MCPDispatcher.onBringWindowToFront = { [weak self] in
            Task { @MainActor in self?.showMainWindow(tab: nil) }
        }
        CodexEngine.shared.onJobTerminal = { [weak self] job in
            Task { @MainActor in
                self?.maybePostNotification(job)
                self?.vm.scheduleAutoQuotaRefresh()
            }
        }
        CodexEngine.shared.onApprovalRequested = { [weak self] request in
            Task { @MainActor in
                self?.maybePostApprovalNotification(request)
                self?.vm.refreshLocalState()
            }
        }
        if GravdexMeta.supportsUserNotifications {
            UNUserNotificationCenter.current().delegate = self
        }
    }

    private func updateStatusBar() {
        guard let btn = statusItem?.button else { return }
        let active = vm.foregroundJob
        let pendingApprovalCount = vm.pendingApprovals.count
        let isRunning = active != nil || pendingApprovalCount > 0
        let offline = !vm.runtime.mcpListening
        let summary = QuotaPresentation.statusBarSummary(codex: vm.quota, agy: vm.agyQuota, lang: vm.language)

        if !offline && !isRunning && !summary.columns.isEmpty {
            if lastQuotaColumns != summary.columns || lastIcon != 3 {
                let img = StatusBarQuotaRenderer.makeImage(columns: summary.columns)
                cachedQuotaImage = img
                lastQuotaColumns = summary.columns
                lastIcon = 3
                btn.image = img
                btn.imagePosition = .imageOnly
            }
            if !btn.title.isEmpty { btn.title = "" }
        } else {
            let key = offline ? 2 : (isRunning ? 1 : 0)
            if lastIcon != key {
                if icons[key] == nil { icons[key] = makeGravdexStatusIcon(running: isRunning, offline: offline) }
                btn.image = icons[key]
                btn.imagePosition = .imageLeading
                lastIcon = key
            }
            let title: String
            if offline {
                title = GravdexL10n.text(" 端口占用", " Port Busy", lang: vm.language)
            } else if pendingApprovalCount > 0 {
                title = GravdexL10n.text(" 待批 \(pendingApprovalCount)", " Approve \(pendingApprovalCount)", lang: vm.language)
            } else if let active {
                let sec = max(0, active.elapsed_ms) / 1000
                let m = sec / 60, s = sec % 60
                title = m > 0 ? (s < 10 ? " \(m)m0\(s)s" : " \(m)m\(s)s") : " \(s)s"
            } else {
                title = ""
            }
            if btn.title != title { btn.title = title }
        }
        let tip = pendingApprovalCount > 0
            ? GravdexL10n.text("Codex 有 \(pendingApprovalCount) 项操作等待批准 — 点击查看",
                               "\(pendingApprovalCount) Codex action\(pendingApprovalCount == 1 ? "" : "s") awaiting approval — click to review",
                               lang: vm.language)
            : summary.tooltip
        if btn.toolTip != tip { btn.toolTip = tip }
    }

    func showMainWindow(tab: MainTab?) {
        guard !didCleanup && !quitAlertVisible else { return }
        if let t = tab {
            vm.selectTab(t)
        }
        hideAfterFullScreenExit = false
        if popover.isShown {
            popover.animates = false
            popover.performClose(nil)
            popover.animates = true
        }
        presentationToken &+= 1
        let token = presentationToken
        let now = ProcessInfo.processInfo.systemUptime
        let wasRegular = NSApp.activationPolicy() == .regular
        if !wasRegular {
            // Switch to `.regular` BEFORE instantiating or ordering `mainWindow` so WindowServer
            // never tags the console with accessory-app overlay semantics atop full-screen Spaces.
            NSApp.setActivationPolicy(.regular)
        }
        let delay = Self.presentationDelay(wasRegular: wasRegular, now: now, readyAt: &regularPolicyReadyAt)
        let present: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, !self.didCleanup, !self.quitAlertVisible, self.presentationToken == token else { return }
            if self.mainWindow == nil {
                let hosting = NSHostingController(rootView: GravdexRootView(vm: self.vm))
                let win = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 1220, height: 820),
                    styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                    backing: .buffered,
                    defer: false
                )
                // CRITICAL: prevent AppKit from over-releasing NSWindow on close under ARC
                win.isReleasedWhenClosed = false
                win.title = "Gravdex"
                win.titleVisibility = .hidden
                win.titlebarAppearsTransparent = true
                win.isMovableByWindowBackground = false
                Self.configureMainWindowBehavior(win)
                win.minSize = NSSize(width: 940, height: 640)
                win.contentViewController = hosting
                win.delegate = self
                if !win.setFrameUsingName("GravdexMainWindowV4") { win.center() }
                let bounds = win.frame
                let screen = NSScreen.screens.max { a, b in
                    let x = a.visibleFrame.intersection(bounds), y = b.visibleFrame.intersection(bounds)
                    return x.width * x.height < y.width * y.height
                }
                if let visible = screen?.visibleFrame {
                    let w = min(bounds.width, visible.width), h = min(bounds.height, visible.height)
                    let x = max(visible.minX, min(bounds.minX, visible.maxX - w))
                    let y = max(visible.minY, min(bounds.minY, visible.maxY - h))
                    win.setFrame(NSRect(x: x, y: y, width: w, height: h), display: false)
                }
                win.setFrameAutosaveName("GravdexMainWindowV4")
                self.mainWindow = win
            }
            guard let win = self.mainWindow else { return }
            Self.configureMainWindowBehavior(win)
            if win.isMiniaturized { win.deminiaturize(nil) }
            win.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            self.syncVisibility(win)
        }
        if delay <= 0 {
            present()
        } else {
            // Allow WindowServer a brief settle tick after `.accessory -> .regular` before ordering
            // the window so it joins the normal desktop Space and yields behind other apps cleanly.
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: present)
        }
    }

    private func hideMainWindowToMenuBar(_ window: NSWindow) {
        hideAfterFullScreenExit = false
        window.orderOut(nil)
        syncVisibility(window)
        regularPolicyReadyAt = 0
        NSApp.setActivationPolicy(.accessory)
    }

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        // Hide back to menu bar without tearing down NSWindow/SwiftUI hierarchy (zero crash, instant reopen)
        presentationToken &+= 1
        if sender.styleMask.contains(.fullScreen) {
            hideAfterFullScreenExit = true
            sender.toggleFullScreen(nil)
            return false
        }
        hideMainWindowToMenuBar(sender)
        return false
    }

    public func windowWillClose(_ notification: Notification) {
        if let closing = notification.object as? NSWindow, closing === mainWindow {
            presentationToken &+= 1
            hideAfterFullScreenExit = false
            regularPolicyReadyAt = 0
            if vm.isMainWindowVisible { vm.isMainWindowVisible = false }
            mainWindow?.delegate = nil
            mainWindow = nil
            NSApp.setActivationPolicy(.accessory)
        }
    }

    private func syncVisibility(_ window: NSWindow?) {
        let visible = window.map { $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) } ?? false
        if vm.isMainWindowVisible != visible { vm.isMainWindowVisible = visible; if visible { vm.refreshLocalState() } }
    }
    public func windowDidMiniaturize(_ notification: Notification) { syncVisibility(mainWindow) }
    public func windowDidDeminiaturize(_ notification: Notification) { syncVisibility(mainWindow) }
    public func windowDidChangeOcclusionState(_ notification: Notification) { syncVisibility(mainWindow) }
    public func windowDidEnterFullScreen(_ notification: Notification) { if !vm.fullScreen { vm.fullScreen = true } }
    public func windowDidExitFullScreen(_ notification: Notification) {
        if vm.fullScreen { vm.fullScreen = false }
        if hideAfterFullScreenExit, let win = mainWindow {
            hideMainWindowToMenuBar(win)
        }
    }

    public nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    private func maybePostNotification(_ job: JobRecord) {
        guard vm.notifyEnabled,
              GravdexMeta.supportsUserNotifications else { return }
        let lang = vm.language
        let content = UNMutableNotificationContent()
        let proj = GravdexFmt.projectName(job.cwd, lang: lang)
        content.title = job.status == "completed"
            ? GravdexL10n.text("Codex 已完成 · \(proj)", "Codex Completed · \(proj)", lang: lang)
            : GravdexL10n.text("Codex 任务异常 · \(proj)", "Codex Task Issue · \(proj)", lang: lang)
        content.body = job.changed_files.isEmpty
            ? GravdexL10n.text("点击打开 Gravdex 查看结果摘要。", "Click to open Gravdex and inspect the summary.", lang: lang)
            : GravdexL10n.text(
                "共改动 \(job.changed_files.count) 个文件，点击查看 Diff 与摘要。",
                "\(job.changed_files.count) file\(job.changed_files.count == 1 ? "" : "s") changed. Click to inspect diff & summary.",
                lang: lang
            )
        content.sound = .default
        let req = UNNotificationRequest(identifier: "gravdex-\(job.job_id)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    private func maybePostApprovalNotification(_ request: PendingApprovalRequest) {
        guard GravdexMeta.supportsUserNotifications else { return }
        let lang = vm.language
        let identifier = "gravdex-approval-\(request.id)"
        let title = GravdexL10n.text(
            "Codex 请求批准 · \(request.projectName)",
            "Codex Approval Needed · \(request.projectName)",
            lang: lang
        )
        let body = request.summaryLine(lang: lang)
        @Sendable func deliver() {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let req = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
            UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
        }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional:
                deliver()
            case .notDetermined:
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
                    if granted { deliver() }
                }
            default:
                break
            }
        }
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let isApproval = response.notification.request.identifier.hasPrefix("gravdex-approval-")
        Task { @MainActor in self.showMainWindow(tab: isApproval ? nil : .jobs) }
        completionHandler()
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let btn = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            guard ProcessInfo.processInfo.systemUptime - lastClose >= 0.15 else { return }
            let mainVisible = mainWindow.map { $0.isVisible && !$0.isMiniaturized } ?? false
            if !mainVisible {
                NSApp.activate(ignoringOtherApps: true)
            }
            popover.show(relativeTo: btn.bounds, of: btn, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func setupAppMenu() {
        let lang = vm.language
        func t(_ zh: String, _ en: String) -> String { GravdexL10n.text(zh, en, lang: lang) }
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "Gravdex")
        appMenu.addItem(withTitle: t("打开主控制台", "Open Console"), action: #selector(menuOpenWindow), keyEquivalent: "o")
        appMenu.addItem(withTitle: t("刷新数据", "Refresh Data"), action: #selector(menuRefresh), keyEquivalent: "r")
        appMenu.addItem(withTitle: t("切换为 English", "Switch to 简体中文"), action: #selector(menuToggleLanguage), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: t("退出 Gravdex", "Quit Gravdex"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: t("视图", "View"))
        viewMenu.addItem(withTitle: MainTab.overview.title(lang: lang), action: #selector(menuTab1), keyEquivalent: "1")
        viewMenu.addItem(withTitle: MainTab.topology.title(lang: lang), action: #selector(menuTab2), keyEquivalent: "2")
        viewMenu.addItem(withTitle: MainTab.jobs.title(lang: lang), action: #selector(menuTab3), keyEquivalent: "3")
        viewMenu.addItem(withTitle: MainTab.runtime.title(lang: lang), action: #selector(menuTab4), keyEquivalent: "4")
        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: t("隐藏到菜单栏（保持服务运行）", "Hide to Menu Bar (Keep Server Running)"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: t("编辑", "Edit"))
        editMenu.addItem(withTitle: t("撤销", "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: t("重做", "Redo"), action: Selector(("redo:")), keyEquivalent: "z").keyEquivalentModifierMask = [.shift, .command]
        editMenu.addItem(withTitle: t("剪切", "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: t("拷贝", "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: t("粘贴", "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: t("全选", "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: t("窗口", "Window"))
        windowMenu.addItem(withTitle: t("最小化", "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)
        NSApp.windowsMenu = windowMenu
        NSApp.mainMenu = mainMenu
    }

    @objc private func menuOpenWindow() { showMainWindow(tab: nil) }
    @objc private func menuToggleLanguage() { vm.toggleLanguage() }
    @objc private func menuRefresh() {
        vm.showToast(vm.t("正在刷新数据…", "Refreshing data…"))
        vm.refreshLocalState()
        if vm.activeTab == .topology { vm.refreshTopology(force: true) }
    }
    @objc private func menuTab1() { showMainWindow(tab: .overview) }
    @objc private func menuTab2() { showMainWindow(tab: .topology) }
    @objc private func menuTab3() { showMainWindow(tab: .jobs) }
    @objc private func menuTab4() { showMainWindow(tab: .runtime) }
}
