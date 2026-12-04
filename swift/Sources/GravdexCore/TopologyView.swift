// Gravdex v4.0 — Pure SwiftUI + Metal Canvas Session Wiring Studio & Bidirectional Bridge
// Apple 2-click simplicity: Click left Antigravity session -> Click right Codex session -> Instant luminous wire.

import AppKit
import SwiftUI

// MARK: - Live Port Anchor Coordinate PreferenceKey

struct PortAnchorKey: PreferenceKey {
    static let defaultValue: [String: Anchor<CGRect>] = [:]
    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue()) { _, new in new }
    }
}

private extension View {
    func portAnchor(_ key: String) -> some View {
        transformAnchorPreference(key: PortAnchorKey.self, value: .bounds) { anchors, bounds in
            anchors[key] = bounds
        }
    }
}

private struct WireCurve: Shape {
    let start: CGPoint
    let end: CGPoint
    private var reach: CGFloat { max(1, abs(end.x - start.x) * 0.48) }
    func point(_ t: CGFloat) -> CGPoint {
        let u = 1 - t
        return CGPoint(x: u*u*u*start.x + 3*u*u*t*(start.x + reach) + 3*u*t*t*(end.x - reach) + t*t*t*end.x,
                       y: (u*u*u + 3*u*u*t)*start.y + (3*u*t*t + t*t*t)*end.y)
    }
    func path(in rect: CGRect) -> Path {
        Path { p in
            p.move(to: start)
            p.addCurve(to: end, control1: CGPoint(x: start.x + reach, y: start.y), control2: CGPoint(x: end.x - reach, y: end.y))
        }
    }
}

// MARK: - Main Session Wiring & Bidirectional Bridge View

struct TopologyStudioView: View {
    @ObservedObject var vm: GravdexViewModel
    let palette: GravdexPalette

    @ViewState private var agySearch = ""
    @ViewState private var codexSearch = ""
    @ViewState private var showNewCodexSheet = false
    @ViewState private var newCodexName = ""
    @ViewState private var newCodexCwd = ""
    @ViewState private var validatedDirectory: String?
    @ViewState private var drafts: [String: String] = [:]
    @ViewState private var sameProjectOnly = false
    @ViewState private var hoveredWire: String?
    @ViewState private var pointer: CGPoint?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    private var filteredAgy: [AgySession] {
        let q = agySearch.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return vm.agySessions }
        return vm.agySessions.filter {
            $0.title.lowercased().contains(q) || $0.project_name.lowercased().contains(q) || $0.id.lowercased().contains(q)
        }
    }

    private var filteredCodex: [CodexThreadInfo] {
        let q = codexSearch.trimmingCharacters(in: .whitespaces).lowercased()
        let project = selectedAgy?.normCwd ?? ""
        let rows = vm.codexThreads.filter { q.isEmpty ||
            $0.name.lowercased().contains(q) || $0.project_name.lowercased().contains(q) || $0.preview.lowercased().contains(q) || $0.id.lowercased().contains(q)
        }
        guard !project.isEmpty else { return rows }
        let matches = rows.filter { $0.normCwd == project }
        return sameProjectOnly ? matches : matches + rows.filter { $0.normCwd != project }
    }

    private var selectedAgy: AgySession? {
        guard let pid = vm.pairingAgyId else { return nil }
        return vm.agySessions.first { $0.id == pid }
    }

    private var activeBinding: SessionBinding? {
        if let aid = vm.activeBindingId, let found = vm.bindings.first(where: { $0.id == aid }) {
            return found
        }
        return vm.bindings.first
    }

    private var activeMessages: [BridgeMessage] {
        guard let b = activeBinding else { return Array(vm.bridgeMessages.suffix(20)) }
        return vm.bridgeMessages.filter {
            $0.binding_id == b.id || ($0.binding_id == nil && $0.codex_thread_id == b.codex_thread_id)
        }
    }

    var body: some View {
        let runningThreadIds = vm.runningThreadIds
        return VStack(spacing: 14) {
            // 1. Calm 1-Line Apple Guidance & Active Wires Ribbon
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    if let sel = selectedAgy {
                        Image(systemName: "link.badge.plus").foregroundColor(palette.accent)
                        Text("已选中主控「\(sel.title)」— 点击右侧任意 Codex 会话即刻完成连线（同项目已自动高亮）")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundColor(palette.text)
                        Spacer()
                        Button("取消选择") { vm.pairingAgyId = nil }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    } else {
                        Image(systemName: "point.3.connected.trianglepath.dotted").foregroundColor(palette.accent)
                        Text("两步极简连线：① 点左侧 Antigravity 主控会话 → ② 点右侧 Codex 从属会话，即刻生效，再也不用改 GEMINI.md 写 ID。")
                            .font(.system(size: 12))
                            .foregroundColor(palette.muted)
                        Spacer()
                        Button {
                            vm.refreshTopology(force: true)
                        } label: {
                            Label("刷新两端", systemImage: "arrow.clockwise")
                        }.disabled(vm.loadingTopology)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(selectedAgy != nil ? palette.accent.opacity(0.12) : palette.surfaceSoft)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(selectedAgy != nil ? palette.accent.opacity(0.42) : palette.border, lineWidth: 1)
                )

                if !vm.bindings.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(vm.bindings) { wire in
                                let isAct = activeBinding?.id == wire.id
                                let isRunning = runningThreadIds.contains(wire.codex_thread_id)
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(!wire.enabled ? palette.subtle : (isRunning ? palette.warn : palette.ok))
                                        .frame(width: 6.5, height: 6.5)
                                    if !wire.enabled { Text("已暂停").font(.caption2).foregroundColor(palette.subtle) }
                                    Text(wire.agy_title).lineLimit(1).frame(maxWidth: 150)
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundColor(palette.text)
                                    Image(systemName: "arrow.right")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundColor(palette.accent)
                                    Text(wire.codex_title).lineLimit(1).frame(maxWidth: 150)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundColor(palette.text)
                                    Button {
                                        vm.deleteBinding(wire.id)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9, weight: .bold)).frame(width: 18, height: 18).contentShape(Rectangle())
                                            .foregroundColor(palette.subtle)
                                    }
                                    .buttonStyle(.plain)
                                    .help("断开此连线")
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(isAct ? palette.accent.opacity(0.14) : palette.surfaceSoft))
                                .overlay(Capsule().stroke(isAct ? palette.accent : palette.border, lineWidth: 1))
                                .onTapGesture {
                                    vm.activeBindingId = wire.id
                                    vm.pairingAgyId = nil
                                }
                            }
                        }
                    }
                }

                // 2. Session columns and their shared wire overlay
                ZStack {
                    HStack(alignment: .top, spacing: 0) {
                        leftAgyColumn
                            .frame(maxWidth: .infinity)
                        Spacer()
                            .frame(width: 136)
                        rightCodexColumn
                            .frame(maxWidth: .infinity)
                    }

                }
                .overlayPreferenceValue(PortAnchorKey.self) { anchors in
                    GeometryReader { geo in wires(anchors: anchors, geo: geo) }
                }
                .onContinuousHover { phase in
                    guard vm.pairingAgyId != nil else { return }
                    if case .active(let location) = phase { pointer = location } else { pointer = nil }
                }
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.border, lineWidth: 1))

            // 3. Bidirectional Communication Feed + Direct Composer
            VStack(alignment: .leading, spacing: 11) {
                HStack {
                    Label(
                        activeBinding != nil
                            ? "双向对话信道 · \(activeBinding!.agy_title) ⇄ \(activeBinding!.codex_title)"
                            : "双向对话信道",
                        systemImage: "arrow.left.arrow.right.circle.fill"
                    )
                    .lineLimit(1).font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(palette.text)

                    Spacer()
                    if let wire = activeBinding {
                        Button("复制 Codex ID") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(wire.codex_thread_id, forType: .string)
                            vm.showToast("已复制 Codex Thread ID")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button("断开连线") {
                            vm.deleteBinding(wire.id)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .tint(palette.err)
                    }
                }

                ScrollViewReader { proxy in ScrollView {
                    if activeMessages.isEmpty {
                        VStack(spacing: 6) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 20))
                                .foregroundColor(palette.subtle)
                            Text(activeBinding != nil
                                 ? "连线已就绪。从 Antigravity 派发任务，或直接在下方发一句话给「\(activeBinding!.codex_title)」，双方对话将实时汇总在这里。"
                                 : "在上方先点左再点右建立一条会话连线，即可开启零轮询双向协作。")
                                .font(.system(size: 12))
                                .foregroundColor(palette.muted)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 480)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 28)
                    } else {
                        LazyVStack(spacing: 9) {
                            ForEach(activeMessages) { msg in
                                let fromCodex = msg.direction == "codex_to_agy"
                                let direct = msg.direction == "user_to_codex"
                                let tint = direct ? palette.purple : (fromCodex ? palette.ok : palette.accent)
                                let sender = msg.direction == "user_to_codex"
                                    ? "Gravdex 直发 → Codex"
                                    : (fromCodex ? "Codex → Antigravity" : "Antigravity → Codex")

                                HStack {
                                    if direct { Spacer(minLength: 48) }
                                    VStack(alignment: .leading, spacing: 5) {
                                        HStack(spacing: 8) {
                                            Text(sender)
                                                .font(.system(size: 11, weight: .bold))
                                                .foregroundColor(tint)
                                            if msg.status == "needs_input" {
                                                StatusPill(text: "等待确认", color: palette.warn)
                                            } else if msg.status == "failed" {
                                                StatusPill(text: "异常", color: palette.err)
                                            }
                                            if let files = msg.changed_files_count, files > 0 {
                                                Text("改 \(files) 文件").font(.system(size: 10.5)).foregroundColor(palette.muted)
                                            }
                                            Spacer()
                                            if let dur = msg.duration_ms, dur > 0 {
                                                Text(GravdexFmt.duration(dur))
                                                    .font(.system(size: 10.5, design: .monospaced))
                                                    .foregroundColor(palette.subtle)
                                            }
                                            Button {
                                                NSPasteboard.general.clearContents()
                                                NSPasteboard.general.setString(msg.content, forType: .string)
                                                vm.showToast("已复制消息")
                                            } label: {
                                                Image(systemName: "doc.on.doc")
                                            }.buttonStyle(.plain).help("复制消息")
                                            Text(GravdexFmt.clockTime(msg.ts))
                                                .font(.system(size: 10.5, design: .monospaced))
                                                .foregroundColor(palette.subtle)
                                        }
                                        let body = try? AttributedString(markdown: msg.content, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
                                        Text(body ?? AttributedString(msg.content))
                                            .font(.system(size: 12.5))
                                            .foregroundColor(palette.text)
                                            .textSelection(.enabled)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 9)
                                    .background(
                                        RoundedRectangle(cornerRadius: 11)
                                            .fill(tint.opacity(0.09))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 11)
                                            .stroke(
                                                msg.status == "needs_input"
                                                    ? palette.warn.opacity(0.55)
                                                    : tint.opacity(0.28),
                                                lineWidth: 1
                                            )
                                    )
                                    if !direct { Spacer(minLength: 48) }
                                }
                            }
                        }
                        .padding(10)
                    }
                }
                .onChange(of: activeMessages.last?.id) { if let id = $0 { proxy.scrollTo(id, anchor: .top) } }
                .onAppear { if let id = activeMessages.last?.id { proxy.scrollTo(id, anchor: .top) } } }
                .frame(minHeight: 72, maxHeight: 165)
                .background(RoundedRectangle(cornerRadius: 11).fill(palette.surfaceSoft))
                .overlay(RoundedRectangle(cornerRadius: 11).stroke(palette.border, lineWidth: 1))

                if let wire = activeBinding {
                    HStack(spacing: 8) {
                        TextField("直接给已连线的「\(wire.codex_title)」发消息或指令…", text: Binding(get: { drafts[wire.id] ?? "" }, set: { drafts[wire.id] = $0 }), axis: .vertical).lineLimit(1...4)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12.5))
                            .padding(.horizontal, 11)
                            .padding(.vertical, 8)
                            .background(RoundedRectangle(cornerRadius: 9).fill(palette.surfaceSoft))
                            .overlay(RoundedRectangle(cornerRadius: 9).stroke(palette.borderStrong, lineWidth: 1))
                            .onSubmit { sendComposer(bindingId: wire.id) }

                        Picker("", selection: $vm.composerSandbox) {
                            Text("只读询问").tag("read-only")
                            Text("编码执行").tag("workspace-write")
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 158)

                        Button {
                            sendComposer(bindingId: wire.id)
                        } label: {
                            Text("发送")
                                .font(.system(size: 12.5, weight: .semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(palette.accent)
                        .disabled(vm.isSendingMessage || !wire.enabled || (drafts[wire.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.border, lineWidth: 1))
        }
        .frame(maxHeight: .infinity)
        .onExitCommand { if showNewCodexSheet { showNewCodexSheet = false } else { vm.pairingAgyId = nil } }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled }
        .task(id: newCodexCwd) {
            validatedDirectory = nil
            let path = newCodexCwd
            let valid = await Task.detached {
                var directory: ObjCBool = false
                return !path.isEmpty && FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
            }.value
            if !Task.isCancelled { validatedDirectory = valid ? path : nil }
        }
    }

    @ViewBuilder private func wires(anchors: [String: Anchor<CGRect>], geo: GeometryProxy) -> some View {
        if let left = anchors["leftViewport"], let right = anchors["rightViewport"] {
            let leftRect = geo[left], rightRect = geo[right]
            let running = vm.runningThreadIds
            let selected = activeBinding?.id
            let wires = vm.activeWires
            let curves: [WireDrawing] = wires.compactMap { wire in
                guard let a = anchors["agy:" + wire.agy_conversation_id], let b = anchors["codex:" + wire.codex_thread_id] else { return nil }
                let start = endpoint(geo[a], inside: leftRect), end = endpoint(geo[b], inside: rightRect)
                let overshoot = abs(start.y - geo[a].midY) + abs(end.y - geo[b].midY)
                return WireDrawing(id: wire.id, curve: WireCurve(start: start, end: end),
                                   busy: running.contains(wire.codex_thread_id), opacity: max(0.28, 1 - overshoot / 90))
            }
            let busy = curves.filter(\.busy)
            let moving = vm.isMainWindowVisible && !reduceMotion && !lowPower && !busy.isEmpty
            ZStack {
                ForEach(curves) { wire in
                    wireControl(wire, selected: selected == wire.id)
                }
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !moving)) { clock in
                    if moving {
                        let t = clock.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.5) / 1.5
                        Canvas { ctx, _ in
                            for wire in busy {
                                let p = wire.curve.point(t)
                                ctx.fill(Path(ellipseIn: CGRect(x: p.x - 3.5, y: p.y - 3.5, width: 7, height: 7)), with: .color(palette.ok.opacity(wire.opacity)))
                            }
                        }
                    }
                }.allowsHitTesting(false)
                if let id = vm.pairingAgyId, let a = anchors["agy:" + id], let pointer {
                    WireCurve(start: endpoint(geo[a], inside: leftRect), end: pointer)
                        .stroke(palette.accent, style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])).allowsHitTesting(false)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .mask {
                Path { path in
                    path.addRect(leftRect)
                    path.addRect(rightRect)
                    let top = min(leftRect.minY, rightRect.minY)
                    path.addRect(CGRect(x: leftRect.maxX, y: top, width: max(0, rightRect.minX - leftRect.maxX),
                                        height: max(leftRect.maxY, rightRect.maxY) - top))
                }
            }
        }
    }

    private struct WireDrawing: Identifiable {
        let id: String
        let curve: WireCurve
        let busy: Bool
        let opacity: Double
    }

    private func wireControl(_ wire: WireDrawing, selected: Bool) -> some View {
        let highlighted = selected || hoveredWire == wire.id
        let tint = wire.busy ? palette.ok : palette.accent
        return ZStack {
            wire.curve.stroke(tint.opacity(0.18), lineWidth: highlighted ? 8 : 5)
            wire.curve.stroke(LinearGradient(colors: [tint, palette.cyan], startPoint: .leading, endPoint: .trailing), lineWidth: highlighted ? 3 : 2)
                .contentShape(wire.curve.stroke(lineWidth: 22))
                .onTapGesture { vm.activeBindingId = wire.id; vm.pairingAgyId = nil }
            if hoveredWire == wire.id {
                Button { vm.deleteBinding(wire.id) } label: {
                    Image(systemName: "xmark.circle.fill").frame(width: 20, height: 20)
                }.buttonStyle(.plain).help("断开此连线").position(wire.curve.point(0.5))
            }
        }
        .opacity(wire.opacity)
        .contentShape(wire.curve.stroke(lineWidth: 22))
        .onHover { inside in
            if inside { hoveredWire = wire.id } else if hoveredWire == wire.id { hoveredWire = nil }
        }
    }

    private func endpoint(_ rect: CGRect, inside viewport: CGRect) -> CGPoint {
        CGPoint(x: rect.midX, y: min(viewport.maxY - 3, max(viewport.minY + 3, rect.midY)))
    }

    // MARK: - Left Column (Antigravity Master Sessions)

    private var leftAgyColumn: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                StatusPill(text: "主控", color: palette.accent)
                Text("Antigravity 会话")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundColor(palette.text)
                Spacer()
                Text("\(filteredAgy.count)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(palette.subtle)
            }
            TextField("搜索 Antigravity 会话或项目…", text: $agySearch)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8).fill(palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.border, lineWidth: 1))

            ScrollView {
                VStack(spacing: 8) {
                    if filteredAgy.isEmpty {
                        Text("暂无已发现的 Antigravity 会话")
                            .font(.system(size: 11.5))
                            .foregroundColor(palette.subtle)
                            .padding(.vertical, 24)
                    } else {
                        ForEach(filteredAgy) { agy in
                            agySessionCard(agy)
                        }
                    }
                }
                .padding(.trailing, 8)
            }
            .portAnchor("leftViewport").frame(minHeight: 150, maxHeight: .infinity)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(palette.surfaceSoft))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(palette.border, lineWidth: 1))
    }

    private func agySessionCard(_ agy: AgySession) -> some View {
        let isSelected = vm.pairingAgyId == agy.id || (vm.pairingAgyId == nil && activeBinding?.agy_conversation_id == agy.id)
        let isWired = agy.binding_id != nil && !agy.disabled
        let isRunning = agy.run_state == "RUN_STATE_RUNNING"

        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(agy.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundColor(palette.text)
                        .lineLimit(1)
                    Spacer()
                    StatusPill(
                        text: agy.disabled ? "已关闭" : (isRunning ? "运行中" : (isWired ? "已连线" : "待连线")),
                        color: agy.disabled ? palette.subtle : (isRunning ? palette.warn : (isWired ? palette.ok : palette.muted))
                    )
                }
                HStack {
                    Text(agy.project_name)
                        .font(.system(size: 11))
                        .foregroundColor(palette.muted)
                        .lineLimit(1)
                    Spacer()
                    Text(GravdexFmt.relativeTime(iso: agy.update_time))
                        .font(.system(size: 10.5))
                        .foregroundColor(palette.subtle)
                    Button(agy.disabled ? "启用" : "停用") {
                        vm.toggleAgyDisabled(agyId: agy.id, disabled: !agy.disabled)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(palette.surface))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(
                        isSelected ? palette.accent : (isWired ? palette.ok.opacity(0.45) : palette.border),
                        lineWidth: isSelected ? 1.8 : 1
                    )
            )
            .opacity(agy.disabled ? 0.58 : 1.0)
            .contentShape(Rectangle())
            .onTapGesture {
                if vm.pairingAgyId == agy.id {
                    vm.pairingAgyId = nil
                } else {
                    vm.pairingAgyId = agy.id
                    if let wid = agy.binding_id { vm.activeBindingId = wid }
                }
            }
            .overlay(alignment: .trailing) {
                Circle()
                    .fill(isSelected ? palette.accent : (isWired ? palette.ok : palette.borderStrong))
                    .frame(width: 10, height: 10)
                    .overlay(Circle().stroke(palette.surface, lineWidth: 2))
                    .portAnchor("agy:\(agy.id)")
                    .alignmentGuide(.trailing) { $0[HorizontalAlignment.center] }
            }
        }
    }

    // MARK: - Right Column (Codex Worker Threads)

    private var rightCodexColumn: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                StatusPill(text: "从属", color: palette.ok)
                Text("Codex 会话")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundColor(palette.text)
                Spacer()
                if selectedAgy != nil { Button("仅看同项目") { sameProjectOnly.toggle() }.buttonStyle(.bordered).controlSize(.mini).tint(sameProjectOnly ? palette.accent : palette.muted) }
                Button("+ 新建") {
                    newCodexCwd = selectedAgy?.workspace_path.isEmpty == false
                        ? selectedAgy!.workspace_path
                        : (activeBinding?.cwd ?? "")
                    newCodexName = ""
                    showNewCodexSheet.toggle()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            if showNewCodexSheet {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("会话名称（如：亮仔策略优化）", text: $newCodexName)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                    TextField("项目目录路径", text: $newCodexCwd)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                    HStack {
                        Button("选择目录…") {
                            let panel = NSOpenPanel()
                            panel.canChooseDirectories = true
                            panel.canChooseFiles = false
                            if panel.runModal() == .OK, let url = panel.url { newCodexCwd = url.path }
                        }
                        Button("创建并就绪") {
                            vm.createCodexThread(name: newCodexName, cwd: newCodexCwd)
                            showNewCodexSheet = false
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .tint(palette.accent).disabled(validatedDirectory != newCodexCwd)
                        Button("取消") { showNewCodexSheet = false }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
                .padding(9)
                .background(RoundedRectangle(cornerRadius: 9).fill(palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(palette.accent.opacity(0.6), lineWidth: 1))
            }

            TextField("搜索 Codex 会话、项目或分支…", text: $codexSearch)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8).fill(palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.border, lineWidth: 1))

            ScrollView {
                VStack(spacing: 8) {
                    if filteredCodex.isEmpty {
                        Text(vm.loadingTopology ? "正在拉取本机 Codex 会话…" : "暂无 Codex 会话，点击上方「刷新两端」拉取")
                            .font(.system(size: 11.5))
                            .foregroundColor(palette.subtle)
                            .padding(.vertical, 24)
                    } else {
                        ForEach(filteredCodex) { cx in
                            codexThreadCard(cx)
                        }
                    }
                }
                .padding(.leading, 8)
            }
            .portAnchor("rightViewport").frame(minHeight: 150, maxHeight: .infinity)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(palette.surfaceSoft))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(palette.border, lineWidth: 1))
    }

    private func codexThreadCard(_ cx: CodexThreadInfo) -> some View {
        let wiredBinding = vm.bindings.first { $0.codex_thread_id == cx.id && $0.enabled }
        let isWired = wiredBinding != nil
        let isSelected = vm.pairingAgyId == nil && activeBinding?.codex_thread_id == cx.id
        let isRecommended = selectedAgy != nil && !selectedAgy!.workspace_path.isEmpty
            && selectedAgy?.normCwd == cx.normCwd

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(cx.name)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(palette.text)
                    .lineLimit(1)
                Spacer()
                if isRecommended {
                    StatusPill(text: "同项目推荐", color: palette.accent)
                } else if isWired {
                    StatusPill(text: "已连线", color: palette.ok)
                }
            }
            Text(cx.preview.isEmpty ? GravdexFmt.shortPath(cx.cwd) : cx.preview)
                .font(.system(size: 11))
                .foregroundColor(palette.muted)
                .lineLimit(1)
            HStack {
                Text(cx.project_name + (cx.branch.isEmpty ? "" : " · \(cx.branch)"))
                    .font(.system(size: 10.5))
                    .foregroundColor(palette.subtle)
                    .lineLimit(1)
                Spacer()
                Text("\(cx.model.isEmpty ? "default" : cx.model) · \(GravdexFmt.relativeTime(iso: nil, epoch: cx.updated_at))")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(palette.subtle)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(isRecommended ? palette.accent.opacity(0.08) : palette.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(
                    isRecommended || isSelected ? palette.accent : (isWired ? palette.ok.opacity(0.45) : palette.border),
                    lineWidth: (isRecommended || isSelected) ? 1.8 : 1
                )
        )
        .contentShape(Rectangle())
        .onTapGesture {
            if let agy = selectedAgy {
                vm.connectWire(agy: agy, codex: cx)
            } else if let wb = wiredBinding {
                vm.activeBindingId = wb.id
            } else {
                vm.showToast("请先点选左侧一个 Antigravity 会话，再点此处完成连线")
            }
        }
        .overlay(alignment: .leading) {
            Circle()
                .fill(isRecommended || isSelected ? palette.accent : (isWired ? palette.ok : palette.borderStrong))
                .frame(width: 10, height: 10)
                .overlay(Circle().stroke(palette.surface, lineWidth: 2))
                .portAnchor("codex:\(cx.id)")
                .alignmentGuide(.leading) { $0[HorizontalAlignment.center] }
        }
    }

    private func sendComposer(bindingId: String) {
        guard !vm.isSendingMessage, activeBinding?.enabled == true else { return }
        let draft = drafts[bindingId] ?? ""
        let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        vm.sendDirectMessage(bindingId: bindingId, prompt: prompt, sandbox: vm.composerSandbox) {
            if drafts[bindingId] == draft { drafts[bindingId] = nil }
        }
    }

}
