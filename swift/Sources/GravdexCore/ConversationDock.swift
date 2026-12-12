import AppKit
import SwiftUI

struct ConversationDock: View {
    @ObservedObject var vm: GravdexViewModel
    let wire: SessionBinding
    let palette: GravdexPalette

    private func t(_ zh: String, _ en: String) -> String { vm.t(zh, en) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "bubble.left.and.bubble.right.fill").foregroundColor(palette.accent)
                Text(t("协作对话", "Conversation")).font(.system(size: 15, weight: .bold))
                Spacer()
                if let job = vm.runningJob(for: wire) {
                    StatusPill(text: "\(job.orbPhase.activityLabel(vm.language)) · \(GravdexFmt.elapsedClock(job.elapsed_ms))",
                               color: palette.ok, dot: true).monospacedDigit()
                } else if !wire.enabled {
                    StatusPill(text: t("已暂停", "Paused"), color: palette.warn)
                } else if vm.runtime.persistentThreads.contains(where: { $0.threadId == wire.codex_thread_id }) {
                    Label(t("连线占用", "Held by wire"), systemImage: "lock.fill")
                        .font(.caption).foregroundColor(palette.accent)
                        .help(t("断开连线后可在 Codex 输入。", "Disconnect to type in Codex again."))
                } else {
                    StatusPill(text: t("等待接管", "Waiting for Codex"), color: palette.warn)
                        .help(t("若其他窗口占用这条会话，请在那里关闭它。Gravdex 会自动重试。", "Close the thread in the other app. Gravdex will retry."))
                }
                Button { vm.wireEditor = .edit(wire) } label: {
                    Image(systemName: "slider.horizontal.3").frame(width: 24, height: 24)
                }.buttonStyle(.plain).foregroundColor(palette.muted)
                    .accessibilityLabel(t("协作方式", "Collaboration")).help(wire.rules.title(vm.language))
            }
            .padding(.horizontal, 16).padding(.top, 14)
            Menu {
                ForEach(vm.bindings) { item in
                    Button {
                        vm.activeBindingId = item.id
                        vm.pairingAgyId = nil
                    } label: {
                        let name = "\(vm.projectName(for: item)) · \(vm.agyTitle(for: item)) ↔ \(item.codex_title)"
                        if item.id == wire.id { Label(name, systemImage: "checkmark") } else { Text(name) }
                    }
                }
            } label: {
                Text("\(vm.projectName(for: wire)) · \(vm.agyTitle(for: wire)) ↔ \(wire.codex_title)")
                    .lineLimit(1).truncationMode(.middle)
            }
            .menuStyle(.borderlessButton)
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(palette.muted)
            .padding(.horizontal, 16).padding(.vertical, 11)
            .help("\(vm.agyTitle(for: wire)) ↔ \(wire.codex_title)")
            Divider()
            ConversationFeed(vm: vm, wire: wire, palette: palette, revision: vm.feedRevision,
                             loading: vm.loadingConversation, language: vm.language)
                .equatable()
                .id(wire.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            Composer(vm: vm, wire: wire, palette: palette)
                .id(wire.id)
        }
        .foregroundColor(palette.text)
    }
}

private struct Composer: View {
    @ObservedObject var vm: GravdexViewModel
    let wire: SessionBinding
    let palette: GravdexPalette
    @ViewState private var draft: String

    init(vm: GravdexViewModel, wire: SessionBinding, palette: GravdexPalette) {
        self.vm = vm
        self.wire = wire
        self.palette = palette
        _draft = ViewState(initialValue: vm.conversationDrafts[wire.id] ?? "")
    }

    private var canSend: Bool {
        wire.enabled && !vm.isSendingMessage && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField(vm.t("发给 Codex…", "Message Codex…"), text: $draft, axis: .vertical)
                .lineLimit(1...5).textFieldStyle(.plain).font(.system(size: 13))
                .onChange(of: draft) { vm.conversationDrafts[wire.id] = $0 }
                .disabled(!wire.enabled).onSubmit(send)
            HStack(spacing: 6) {
                if wire.rules.discussionOnly {
                    Label(vm.t("仅讨论 · 只读", "Discuss only · Read-only"), systemImage: "lock")
                        .font(.system(size: 11.5, weight: .medium)).foregroundColor(palette.purple)
                } else {
                    Picker(vm.t("权限", "Access"), selection: $vm.composerSandbox) {
                        Text(vm.t("只读", "Read-only")).tag("read-only")
                        Text(vm.t("执行", "Write")).tag("workspace-write")
                    }.labelsHidden().pickerStyle(.segmented).controlSize(.small).fixedSize()
                }
                Spacer()
                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 25))
                        .foregroundColor(canSend ? palette.accent : palette.subtle.opacity(0.45))
                }.buttonStyle(.plain).disabled(!canSend).accessibilityLabel(vm.t("发送", "Send"))
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 13).fill(palette.surfaceSoft))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(palette.borderStrong))
        .padding(13)
    }

    private func send() {
        guard canSend else { return }
        let text = draft
        let id = wire.id
        vm.sendDirectMessage(bindingId: id, prompt: text.trimmingCharacters(in: .whitespacesAndNewlines),
                             sandbox: wire.rules.discussionOnly ? "read-only" : vm.composerSandbox) {
            if vm.conversationDrafts[id] == text { vm.conversationDrafts[id] = nil }
            if draft == text { draft = "" }
        }
    }
}

private struct ConversationFeed: View, Equatable {
    let vm: GravdexViewModel
    let wire: SessionBinding
    let palette: GravdexPalette
    let revision: Int
    let loading: Bool
    let language: AppLanguage
    @ViewState private var jump = 0
    @ViewState private var reading = false
    @ViewState private var unread = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.wire == rhs.wire && lhs.palette == rhs.palette && lhs.revision == rhs.revision &&
            lhs.language == rhs.language && lhs.loading == rhs.loading
    }

    var body: some View {
        let messages = TopologyFiltering.filterMessages(vm.bridgeMessages, activeBinding: wire)
        ZStack(alignment: .bottom) {
            if loading {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if messages.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "bubble.left.and.bubble.right").font(.system(size: 26)).foregroundColor(palette.accent)
                    Text(vm.t("还没有对话", "No messages yet")).font(.headline)
                    Text(vm.t("从 Antigravity 开始，或在下方直接提问。", "Start in Antigravity or ask Codex below."))
                        .font(.callout).foregroundColor(palette.muted).multilineTextAlignment(.center)
                }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                MessageTable(messages: messages, revision: revision, palette: palette, language: language, jump: jump,
                             position: { away in
                                 reading = away
                                 if !away { unread = false }
                             }, copied: { vm.showToast(vm.t("已复制消息", "Message copied")) })
                .onChange(of: messages.last?.id) { _ in if reading { unread = true } }
                if reading {
                    Button { jump &+= 1 } label: {
                        Label(unread ? vm.t("有新消息", "New messages") : vm.t("回到最新", "Latest"), systemImage: "arrow.down")
                            .font(.system(size: 12, weight: .medium))
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .background(Capsule().fill(palette.surfaceElevated))
                            .overlay(Capsule().strokeBorder(palette.borderStrong))
                    }.buttonStyle(.plain).foregroundColor(palette.accent).shadow(color: .black.opacity(0.14), radius: 6, y: 2)
                        .padding(.bottom, 10)
                }
            }
        }
    }
}

private struct MessageTable: NSViewRepresentable {
    let messages: [BridgeMessage]
    let revision: Int
    let palette: GravdexPalette
    let language: AppLanguage
    let jump: Int
    let position: (Bool) -> Void
    let copied: () -> Void

    func makeNSView(context: Context) -> TranscriptScrollView { TranscriptScrollView() }
    func updateNSView(_ view: TranscriptScrollView, context: Context) {
        view.configure(messages: messages, revision: revision, palette: palette, language: language,
                       jump: jump, position: position, copied: copied)
    }
    static func dismantleNSView(_ view: TranscriptScrollView, coordinator: ()) { view.stop() }
}
