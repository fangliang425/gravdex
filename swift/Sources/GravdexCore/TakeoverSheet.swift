import SwiftUI

struct WireEditorFlow: View {
    @ObservedObject var vm: GravdexViewModel
    let editor: WireEditor
    let palette: GravdexPalette

    var body: some View {
        if let request = vm.takeovers.first(where: { $0.id == editor.id }) {
            TakeoverSheet(vm: vm, request: request, palette: palette)
                .interactiveDismissDisabled()
        } else {
            WireRulesSheet(editor: editor, palette: palette, language: vm.language) { rules in
                vm.saveRules(rules, for: editor)
            }
        }
    }
}

struct TakeoverSheet: View {
    @ObservedObject var vm: GravdexViewModel
    let request: WireTakeover
    let palette: GravdexPalette
    @ViewState private var confirming = false

    private func t(_ zh: String, _ en: String) -> String { vm.t(zh, en) }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var blocked: Bool { request.phase == .blocked }
    private var isConfirmingRestart: Bool { request.phase == .confirmRestart }
    private var header: (title: String, detail: String) {
        switch request.phase {
        case .checking:
            return (t("正在接管会话", "Connecting to Codex"), t("正在检查所选会话是否可用。", "Checking whether this thread is available."))
        case .blocked:
            let heading = t("Codex 会话正在使用中", "This Codex thread is in use")
            switch request.conflict {
            case .local(.some):
                return (heading, t("旧连线的任务还在执行。可以等待结束，或只停止这一轮。", "Wait for the previous wire’s turn to finish or stop just that turn."))
            case .local(nil):
                return (heading, t("Gravdex 还在处理这条会话，可以等待它空闲后自动连线。", "Gravdex is still using this thread. Wait to connect when it’s free."))
            case .external:
                return (heading, t("选择「等待接管」后，会话一旦释放就会自动连线，不影响其他任务。",
                                   "Choose Wait to connect automatically when the thread is free. Other tasks can keep running."))
            }
        case .interrupting:
            return (t("正在停止上一轮任务", "Stopping the previous turn"), t("只会停止下方会话的当前任务。", "Only the selected turn will stop."))
        case .waiting:
            return (t("等待接管", "Waiting to connect"), t("会话释放后将自动连线。", "Gravdex will connect when the thread is free."))
        case .confirmRestart:
            return (t("重启 Codex 并接管？", "Restart Codex and connect?"),
                    t("先检查会话是否空闲。如果已释放，将直接连线，跳过重启。", "If the thread is already free, Gravdex will connect without restarting."))
        case .restarting(let step):
            let activity: String
            switch step {
            case .verifying: activity = t("再次检查会话", "Checking the thread again")
            case .quitting: activity = t("等待 \(vm.restartAppName) 退出", "Waiting for \(vm.restartAppName) to quit")
            case .claiming: activity = t("优先接管所选会话", "Connecting to the selected thread")
            case .reopening: activity = t("正在重新打开 \(vm.restartAppName)", "Reopening \(vm.restartAppName)")
            }
            return (activity, t("请先处理桌面端的保存提示。重启结束后可退出 Gravdex。", "Respond to any save prompts. You can quit Gravdex after the restart."))
        }
    }

    private var restartHint: String {
        switch request.restartIssue {
        case nil:
            return t("如果 Codex 一直占用会话，可以重启整个桌面端。", "If Codex keeps the thread open, try restarting it.")
        case .unknownApp:
            return t("无法确认唯一运行的 Codex 桌面端。请检查其他应用，或选择等待接管。",
                     "Couldn’t identify a single running Codex desktop app. Check other clients or choose Wait.")
        case .quitRejected:
            return t("无法请求退出，桌面端可能已更换。请重试连线。", "Couldn’t request a quit. The app may have changed. Retry the connection.")
        case .slowQuit:
            return t("还会等待最多 100 秒。如果停止等待后桌面端才退出，需要手动重开。",
                     "Waiting up to 100 more seconds. If the app quits after you stop waiting, reopen it manually.")
        case .stoppedWaiting:
            return t("已停止等待。如果桌面端稍后退出，请手动重开。", "Stopped waiting. If the app quits later, reopen it manually.")
        case .stillBusy:
            let busy = t("会话仍被占用。请检查其他客户端或等待接管。", "Still in use. Check other clients or choose Wait.")
            return [vm.desktopWarning, busy].compactMap { $0 }.joined(separator: " ")
        }
    }

    private func stepTitle(_ step: WireTakeover.RestartStep) -> String {
        switch step {
        case .verifying: return t("复查", "Check")
        case .quitting: return t("退出", "Quit")
        case .claiming: return t("接管", "Connect")
        case .reopening: return t("重开", "Reopen")
        }
    }

    private func endpoint(_ app: String, title: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle().fill(tint).frame(width: 7, height: 7)
                Text(app).font(.system(size: 12, weight: .medium)).foregroundColor(palette.muted)
            }
            Text(title).font(.system(size: 14, weight: .semibold)).lineLimit(1).truncationMode(.middle).help(title)
        }.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }

    private var pair: some View {
        VStack(spacing: 12) {
            HStack(spacing: 18) {
                endpoint("Antigravity", title: request.pair.agy.title, tint: palette.purple)
                Image(systemName: "arrow.left.arrow.right").foregroundColor(palette.subtle).accessibilityHidden(true)
                endpoint("Codex", title: request.pair.codex.name, tint: palette.accent)
            }
            Rectangle().fill(palette.border).frame(height: 1)
            HStack(spacing: 9) {
                Text("ID").font(.system(size: 11, weight: .semibold))
                Text(request.pair.codex.id).font(.system(size: 11.5, design: .monospaced))
                    .textSelection(.enabled).lineLimit(1).truncationMode(.middle).help(request.pair.codex.id)
                Spacer(minLength: 0)
                if blocked, let url = request.desktopURL {
                    Link(destination: url) { Label(t("在 Codex 中定位", "Show in Codex"), systemImage: "arrow.up.right") }
                        .font(.callout).foregroundColor(palette.accent).fixedSize()
                }
            }.foregroundColor(palette.muted)
        }.padding(15).background(RoundedRectangle(cornerRadius: 12).fill(palette.surfaceSoft))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(palette.border))
    }

    @ViewBuilder private var restartOptions: some View {
        if isConfirmingRestart {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(palette.warn)
                VStack(alignment: .leading, spacing: 5) {
                    Text(t("将退出整个 \(vm.restartAppName) 桌面端", "All \(vm.restartAppName) windows will close")).fontWeight(.semibold)
                    Text(t("其他对话的任务可能中断，请先保存工作。Gravdex 会先尝试接管，再重开桌面端。若其他客户端也在占用，重启可能无效。",
                           "Save your work first. Other tasks may be interrupted. Gravdex will try to connect, then reopen the app. Another client may still hold the thread."))
                        .foregroundColor(palette.muted).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(13)
                .background(RoundedRectangle(cornerRadius: 10).fill(palette.warn.opacity(0.09)))
        } else if blocked && request.conflict == .external {
            HStack(spacing: 12) {
                Text(restartHint)
                    .font(.callout).foregroundColor(request.restartIssue == nil ? palette.muted : palette.warn)
                    .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button { vm.requestDesktopRestart() } label: {
                    Label(t("重启 Codex…", "Restart Codex…"), systemImage: "arrow.clockwise")
                }.fixedSize()
            }
        } else if case .restarting(let step) = request.phase {
            HStack(spacing: 6) {
                ForEach(WireTakeover.RestartStep.allCases, id: \.self) { item in
                    VStack(alignment: .leading, spacing: 8) {
                        Capsule().fill(item.rawValue <= step.rawValue ? palette.accent : palette.borderStrong).frame(height: 3)
                        Text(stepTitle(item)).font(.callout).foregroundColor(item == step ? palette.text : palette.muted)
                    }
                }
            }.accessibilityElement(children: .ignore).accessibilityLabel(header.title)
            if request.restartIssue == .slowQuit {
                HStack(spacing: 12) {
                    Text(restartHint).foregroundColor(palette.warn).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button(t("停止等待", "Stop waiting")) { vm.stopWaitingForQuit(request.id) }.fixedSize()
                }
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 10) {
            if blocked, request.turn != nil {
                Button(t("强制接管", "Force takeover"), role: .destructive) { confirming = true }
            }
            Spacer()
            if isConfirmingRestart {
                Button(t("返回", "Back")) { vm.dismissDesktopRestart(request.id) }.keyboardShortcut(.cancelAction)
                Button(t("重启并接管", "Restart and connect"), role: .destructive) {
                    vm.confirmDesktopRestart(request.id)
                }.buttonStyle(.borderedProminent).tint(.red)
            } else {
                Button(t("取消连线", "Cancel")) { vm.cancelTakeover(request.id) }
                    .keyboardShortcut(.cancelAction).disabled(request.phase == .interrupting)
                if blocked {
                    Button(t("立即重试", "Retry")) { vm.retryTakeover(request.id) }
                    Button(t("等待接管", "Wait")) { vm.waitForTakeover(request.id) }
                        .buttonStyle(.borderedProminent).tint(palette.accent).keyboardShortcut(.defaultAction)
                }
            }
        }.controlSize(.large)
    }

    var body: some View {
        let copy = header
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 13) {
                Group {
                    if blocked || isConfirmingRestart {
                        Image(systemName: isConfirmingRestart ? "arrow.clockwise" : "lock.fill")
                            .font(.system(size: 18, weight: .semibold)).foregroundColor(palette.warn)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }.frame(width: 40, height: 40)
                    .background(Circle().fill((blocked || isConfirmingRestart ? palette.warn : palette.accent).opacity(0.12)))
                VStack(alignment: .leading, spacing: 6) {
                    Text(copy.title).font(.system(size: 20, weight: .bold)).accessibilityAddTraits(.isHeader)
                    Text(copy.detail).foregroundColor(palette.muted).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                }
            }
            pair
            restartOptions
            if !request.phase.restarting {
                Rectangle().fill(palette.border).frame(height: 1)
                actions
            }
        }
        .font(.system(size: 13)).padding(24).frame(width: 576)
        .background(palette.surface).foregroundColor(palette.text)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: request.phase)
        .preferredColorScheme(palette.isDark ? .dark : .light)
        .alert(t("停止上一轮任务并接管？", "Stop the previous turn and connect?"), isPresented: $confirming) {
            Button(t("取消", "Cancel"), role: .cancel) {}
            Button(t("停止并接管", "Stop and connect"), role: .destructive) { vm.forceTakeover(request.id) }
        } message: {
            Text(request.pair.codex.name + "\n" + request.pair.codex.id + "\n\n" +
                t("这条会话的任务会中断，已经写入的文件会保留。其他会话继续运行。",
                  "This interrupts only this turn. Existing file changes are kept. Other threads continue running."))
        }
    }
}

struct WaitingWires: View {
    @ObservedObject var vm: GravdexViewModel
    let requests: [WireTakeover]
    let palette: GravdexPalette

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(requests) { request in
                    HStack(spacing: 12) {
                        Label(vm.t("等待接管", "Waiting"), systemImage: "clock").foregroundColor(palette.warn)
                        Text(request.pair.agy.title + "  ↔  " + request.pair.codex.name)
                            .lineLimit(1).truncationMode(.middle)
                        Text(request.pair.codex.id.suffix(8)).font(.system(size: 11, design: .monospaced))
                            .foregroundColor(palette.muted).help(request.pair.codex.id)
                        Spacer()
                        if let url = request.desktopURL {
                            Link(vm.t("在 Codex 中定位", "Show in Codex"), destination: url).foregroundColor(palette.accent)
                        }
                        Button(vm.t("取消等待", "Cancel")) { vm.cancelTakeover(request.id) }
                    }.padding(.horizontal, 18).frame(height: 38)
                }
            }
        }
        .frame(height: CGFloat(min(3, requests.count)) * 38).font(.system(size: 12))
        .foregroundColor(palette.text).background(palette.warn.opacity(0.08))
    }
}
