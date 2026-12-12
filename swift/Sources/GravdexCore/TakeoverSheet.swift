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
    private var guidance: String {
        switch request.conflict {
        case .local(.some):
            return t("旧连线的任务仍在运行。可以等它结束后自动连线，也可以只停止这条会话的上一轮任务。",
                     "The previous wire still has a running turn. Wait for it to finish or stop just that turn.")
        case .local(nil):
            return t("Gravdex 还在处理这条会话。选择「等待接管」后，会在它空闲时自动连线。",
                     "Gravdex is still using this thread. Choose Wait to connect when it’s free.")
        case .external:
            return t("请在另一个应用中关闭这条会话。选择「等待接管」后，Gravdex 会在后台自动重试。为避免打断其他对话，这里无法强制关闭。",
                     "Close just this thread in the other app. Choose Wait to connect automatically when it’s free. Gravdex can’t safely force this thread to close.")
        }
    }
    private var blocked: Bool { request.phase == .blocked }
    private var title: String {
        switch request.phase {
        case .checking: return t("正在接管 Codex 会话", "Connecting to Codex")
        case .blocked: return t("这条 Codex 会话正在使用中", "This Codex thread is in use")
        case .interrupting: return t("正在停止这条会话的上一轮任务", "Stopping the previous turn")
        case .waiting: return t("等待接管", "Waiting to connect")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                if blocked {
                    Image(systemName: "lock.fill").foregroundColor(palette.warn).font(.title2)
                } else { ProgressView().controlSize(.small) }
                Text(title).font(.system(size: 19, weight: .bold))
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(request.pair.agy.title + "  ↔  " + request.pair.codex.name)
                    .fontWeight(.medium).lineLimit(2).truncationMode(.middle)
                Text(request.pair.codex.id).font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled).foregroundColor(palette.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            .background(RoundedRectangle(cornerRadius: 9).fill(palette.surfaceSoft))
            if blocked {
                Text(guidance)
                    .foregroundColor(palette.muted).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack(spacing: 10) {
                if blocked && request.turn != nil {
                    Button(t("强制接管", "Force takeover"), role: .destructive) { confirming = true }
                        .foregroundColor(palette.err)
                } else if blocked, let url = request.desktopURL {
                    Link(destination: url) { Label(t("在 Codex 中定位", "Show in Codex"), systemImage: "arrow.up.right") }
                        .foregroundColor(palette.accent)
                }
                Spacer()
                Button(t("取消连线", "Cancel")) { vm.cancelTakeover(request.id) }
                    .keyboardShortcut(.cancelAction).disabled(request.phase == .interrupting)
                if blocked {
                    Button(t("立即重试", "Retry")) { vm.retryTakeover(request.id) }
                    Button(t("等待接管", "Wait")) { vm.waitForTakeover(request.id) }
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24).frame(width: 548).background(palette.surface).foregroundColor(palette.text)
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
