import AppKit
import GravdexCore

@main
struct GravdexEntry {
    static func main() {
        Darwin.signal(SIGPIPE, SIG_IGN)
        // 1. Instant native CLI subcommands (--wait, --hook-sync, --hook-no-poll, --doctor, --mcp-stdio)
        if let exitCode = CLISubcommands.handleIfNeeded(args: CommandLine.arguments) {
            Darwin.exit(exitCode)
        }

        // 2. Single-instance guard: if Gravdex GUI is already running, activate it instead of duplicating
        let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: GravdexMeta.bundleId)
        let myPid = ProcessInfo.processInfo.processIdentifier
        if let other = runningApps.first(where: { $0.processIdentifier != myPid && !$0.isTerminated }) {
            DistributedNotificationCenter.default().postNotificationName(GravdexMeta.reopenNotificationName, object: nil, userInfo: nil, deliverImmediately: true)
            other.activate(options: [.activateIgnoringOtherApps])
            Darwin.exit(0)
        }

        // 3. Boot unified Pure Swift macOS Menu Bar + Main Window + MCP Server app
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            let delegate = GravdexAppDelegate()
            app.delegate = delegate
            withExtendedLifetime(delegate) {
                app.run()
            }
        }
    }
}
