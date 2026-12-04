// Gravdex v4.0 — Pure Swift Single-Binary Entry Point, Menu Bar, Main Window & Exit Confirmation Guard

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
final class GravdexAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, UNUserNotificationCenterDelegate {
    private let vm = GravdexViewModel()
    private let httpServer = LocalMCPHTTPServer(engine: CodexEngine.shared, port: GravdexMeta.defaultPort)
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var mainWindow: NSWindow?
    private var confirmedQuit = false
    private var clickMonitor: Any?
    private var bindRetryTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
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
        do {
            try httpServer.start()
            vm.serverBindError = nil
            bindRetryTimer?.invalidate()
            bindRetryTimer = nil
            vm.refreshLocalState()
        } catch {
            vm.serverBindError = "端口 127.0.0.1:\(GravdexMeta.defaultPort) 正被旧版 MCP 占用；请在 Antigravity 中对 codex 点一次 Restart，Gravdex 将自动接管。"
            CodexEngine.shared.recordDiag(source: "mcp", level: "warn", message: error.localizedDescription)
            if bindRetryTimer == nil {
                bindRetryTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.attemptBindMCPServer()
                    }
                }
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow(tab: nil)
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if confirmedQuit { return .terminateNow }

        let running = vm.runningJobs.count
        let alert = NSAlert()
        if running > 0 {
            alert.alertStyle = .critical
            alert.messageText = "当前有 \(running) 个 Codex 任务正在运行"
            alert.informativeText = "退出 Gravdex 将立即停止内置的本地 MCP 服务（\(GravdexMeta.mcpURLString)）并中断运行中的任务。建议点击「保持后台运行」退回顶部菜单栏。"
            alert.addButton(withTitle: "保持后台运行")
            alert.addButton(withTitle: "强行退出并停止服务")
        } else {
            alert.alertStyle = .warning
            alert.messageText = "确定要退出 Gravdex 并停止服务吗？"
            alert.informativeText = "Gravdex 与本地 Codex MCP 服务合二为一，退出后将同时关闭 \(GravdexMeta.mcpURLString)，Antigravity 将暂时无法调用 Codex，直到再次打开 Gravdex。"
            alert.addButton(withTitle: "保持后台运行")
            alert.addButton(withTitle: "确认退出并停止服务")
        }

        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if response == .alertSecondButtonReturn {
            confirmedQuit = true
            cleanupBeforeExit()
            return .terminateNow
        }
        return .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        cleanupBeforeExit()
    }

    private func cleanupBeforeExit() {
        bindRetryTimer?.invalidate()
        bindRetryTimer = nil
        vm.stopObserving()
        httpServer.stop()
        CodexEngine.shared.shutdown()
    }

    // MARK: - Window & Menu Bar Management

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let btn = statusItem.button {
            btn.image = makeGravdexStatusIcon(running: false, offline: false)
            btn.imagePosition = .imageLeading
            btn.title = " Gravdex"
            btn.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            btn.target = self
            btn.action = #selector(togglePopover(_:))
        }

        let hosting = NSHostingController(rootView: MenuBarPopoverView(vm: vm))
        popover.contentViewController = hosting
        popover.behavior = .transient
        popover.animates = true

        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            if let pop = self?.popover, pop.isShown {
                pop.performClose(nil)
            }
        }
    }

    private func wireCallbacks() {
        vm.onMenuBarNeedsUpdate = { [weak self] in
            self?.updateStatusBar()
        }
        vm.onOpenMainWindow = { [weak self] tab in
            self?.popover.performClose(nil)
            self?.showMainWindow(tab: tab)
        }
        vm.onQuitRequested = { [weak self] in
            self?.popover.performClose(nil)
            NSApp.terminate(nil)
        }
        MCPDispatcher.onBringWindowToFront = { [weak self] in
            Task { @MainActor in self?.showMainWindow(tab: nil) }
        }
        CodexEngine.shared.onJobTerminal = { [weak self] job in
            Task { @MainActor in self?.maybePostNotification(job) }
        }
        if Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().delegate = self
        }
    }

    private func updateStatusBar() {
        guard let btn = statusItem?.button else { return }
        let isRunning = !vm.runningJobs.isEmpty
        let offline = !vm.runtime.mcpListening
        btn.image = makeGravdexStatusIcon(running: isRunning, offline: offline)
        if offline {
            btn.title = " 端口占用"
        } else if let active = vm.runningJobs.first {
            let sec = active.elapsed_ms / 1000
            let m = sec / 60, s = sec % 60
            btn.title = m > 0 ? " \(m)m\(String(format: "%02d", s))s" : " \(s)s"
        } else if let rem = vm.quota?.primary?.remaining_percent {
            btn.title = " \(rem)%"
        } else {
            btn.title = ""
        }
    }

    func showMainWindow(tab: MainTab?) {
        if let t = tab {
            vm.activeTab = t
            if t == .topology && vm.codexThreads.isEmpty {
                vm.refreshTopology(force: false)
            }
        }
        if mainWindow == nil {
            let hosting = NSHostingController(rootView: GravdexRootView(vm: vm))
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1220, height: 820),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            win.title = "Gravdex"
            win.titleVisibility = .hidden
            win.titlebarAppearsTransparent = true
            win.isMovableByWindowBackground = true
            win.minSize = NSSize(width: 940, height: 640)
            win.contentViewController = hosting
            win.delegate = self
            win.center()
            win.setFrameAutosaveName("GravdexMainWindowV4")
            mainWindow = win
        }
        NSApp.setActivationPolicy(.regular)
        mainWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        // Apple menu-bar app ergonomics: closing the window hides back to menu bar while MCP stays online
        NSApp.setActivationPolicy(.accessory)
    }

    private func maybePostNotification(_ job: JobRecord) {
        guard UserDefaults.standard.bool(forKey: GravdexMeta.notifyPrefKey),
              Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        let proj = GravdexFmt.projectName(job.cwd)
        content.title = job.status == "completed" ? "Codex 已完成 · \(proj)" : "Codex 任务异常 · \(proj)"
        content.body = job.changed_files.isEmpty
            ? "点击打开 Gravdex 查看结果摘要。"
            : "共改动 \(job.changed_files.count) 个文件，点击查看 Diff 与摘要。"
        content.sound = .default
        let req = UNNotificationRequest(identifier: "gravdex-\(job.job_id)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        Task { @MainActor in self.showMainWindow(tab: .jobs) }
        completionHandler()
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let btn = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            vm.refreshLocalState()
            popover.show(relativeTo: btn.bounds, of: btn, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func setupAppMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "Gravdex")
        appMenu.addItem(withTitle: "打开主控制台", action: #selector(menuOpenWindow), keyEquivalent: "o")
        appMenu.addItem(withTitle: "刷新数据", action: #selector(menuRefresh), keyEquivalent: "r")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 Gravdex", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "视图")
        viewMenu.addItem(withTitle: "概览", action: #selector(menuTab1), keyEquivalent: "1")
        viewMenu.addItem(withTitle: "连线协作", action: #selector(menuTab2), keyEquivalent: "2")
        viewMenu.addItem(withTitle: "任务与历史", action: #selector(menuTab3), keyEquivalent: "3")
        viewMenu.addItem(withTitle: "宿主与进程", action: #selector(menuTab4), keyEquivalent: "4")
        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: "隐藏到菜单栏（保持服务运行）", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        NSApp.mainMenu = mainMenu
    }

    @objc private func menuOpenWindow() { showMainWindow(tab: nil) }
    @objc private func menuRefresh() {
        vm.refreshLocalState()
        if vm.activeTab == .topology { vm.refreshTopology(force: true) }
    }
    @objc private func menuTab1() { showMainWindow(tab: .overview) }
    @objc private func menuTab2() { showMainWindow(tab: .topology) }
    @objc private func menuTab3() { showMainWindow(tab: .jobs) }
    @objc private func menuTab4() { showMainWindow(tab: .runtime) }
}

// MARK: - Single-Binary @main Entry

@main
struct GravdexEntry {
    static func main() {
        // 1. Instant native CLI subcommands (--wait, --hook-sync, --hook-no-poll, --doctor, --mcp-stdio)
        if let exitCode = CLISubcommands.handleIfNeeded(args: CommandLine.arguments) {
            Darwin.exit(exitCode)
        }

        // 2. Single-instance guard: if Gravdex GUI is already running, activate it instead of duplicating
        let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: GravdexMeta.bundleId)
        let myPid = ProcessInfo.processInfo.processIdentifier
        if let other = runningApps.first(where: { $0.processIdentifier != myPid }) {
            other.activate(options: [.activateIgnoringOtherApps])
            Darwin.exit(0)
        }

        // 3. Boot unified Pure Swift macOS Menu Bar + Main Window + MCP Server app
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let delegate = GravdexAppDelegate()
            app.delegate = delegate
            app.run()
        }
    }
}
