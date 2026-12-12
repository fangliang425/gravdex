import AppKit

/// A snapshot of one running desktop app. A confirmation never transfers to
/// a replacement process, a CLI, or the app-server owned by Gravdex.
@MainActor
struct CodexDesktop {
    let name: String
    let requestQuit: () -> Bool
    let hasQuit: () -> Bool
    let reopen: () async throws -> Void

    static func running(identifier: String = "com.openai.codex") -> Self? {
        func instances() -> [NSRunningApplication] {
            NSRunningApplication.runningApplications(withBundleIdentifier: identifier).filter { !$0.isTerminated }
        }
        let apps = instances()
        guard apps.count == 1, let app = apps.first, app.isFinishedLaunching,
              let url = app.bundleURL, url.pathExtension == "app",
              Bundle(url: url)?.bundleIdentifier == identifier else { return nil }
        return Self(name: app.localizedName ?? url.deletingPathExtension().lastPathComponent, requestQuit: {
            let current = instances()
            guard current.count == 1, current.first == app, !app.isTerminated, app.bundleURL == url else { return false }
            return app.terminate()
        }, hasQuit: { app.isTerminated }, reopen: {
            if !instances().isEmpty { return }
            guard Bundle(url: url)?.bundleIdentifier == identifier else { throw CocoaError(.fileNoSuchFile) }
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            let opened = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
            guard opened.bundleIdentifier == identifier, !opened.isTerminated else { throw CocoaError(.executableLoad) }
        })
    }

    func quit(timeout: Duration = .seconds(20)) async -> Bool {
        guard requestQuit() else { return false }
        let deadline = ContinuousClock.now + timeout
        while !hasQuit() {
            guard ContinuousClock.now < deadline else { return false }
            do { try await Task.sleep(for: min(.milliseconds(150), ContinuousClock.now.duration(to: deadline))) }
            catch { return hasQuit() }
        }
        return true
    }
}
