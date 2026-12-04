// Gravdex v4.0 — Pure SwiftUI + Metal Canvas Session Wiring Studio & Bidirectional Bridge
// Apple 2-click simplicity: Click left Antigravity session -> Click right Codex session -> Instant luminous wire.

import AppKit
import SwiftUI

// MARK: - Live Port Anchor Coordinate PreferenceKey

struct PortAnchorKey: PreferenceKey {
    static var defaultValue: [String: CGPoint] = [:]
    static func reduce(value: inout [String: CGPoint], nextValue: () -> [String: CGPoint]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct PortAnchorReporter: View {
    let key: String
    var body: some View {
        GeometryReader { geo in
            Color.clear.preference(
                key: PortAnchorKey.self,
                value: [key: CGPoint(x: geo.frame(in: .named("topoStage")).midX, y: geo.frame(in: .named("topoStage")).midY)]
            )
        }
    }
}

// MARK: - Main Session Wiring & Bidirectional Bridge View

struct TopologyStudioView: View {
    @ObservedObject var vm: GravdexViewModel
    let palette: GravdexPalette

    private var filteredAgy: [AgySession] {
        let q = vm.agySearch.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return vm.agySessions }
        return vm.agySessions.filter {
            $0.title.lowercased().contains(q) || $0.project_name.lowercased().contains(q) || $0.id.lowercased().contains(q)
        }
    }

    private var filteredCodex: [CodexThreadInfo] {
        let q = vm.codexSearch.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return vm.codexThreads }
        return vm.codexThreads.filter {
            $0.name.lowercased().contains(q) || $0.project_name.lowercased().contains(q) || $0.preview.lowercased().contains(q) || $0.id.lowercased().contains(q)
        }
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
            $0.binding_id == b.id || $0.codex_thread_id == b.codex_thread_id
        }
    }

    var body: some View {
        VStack(spacing: 14) {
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
                        }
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
                                let isRunning = vm.runningThreadIds.contains(wire.codex_thread_id)
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(!wire.enabled ? palette.warn : (isRunning ? palette.warn : palette.ok))
                                        .frame(width: 6.5, height: 6.5)
                                    Text(wire.agy_title)
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundColor(palette.text)
                                    Image(systemName: "arrow.right")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundColor(palette.accent)
                                    Text(wire.codex_title)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundColor(palette.text)
                                    Button {
                                        vm.deleteBinding(wire.id)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9, weight: .bold))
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

                // 2. Three-Column Visual Wiring Stage + 120Hz Metal Bezier Conduits
                ZStack {
                    HStack(alignment: .top, spacing: 0) {
                        leftAgyColumn
                            .frame(maxWidth: .infinity)
                        Spacer()
                            .frame(width: 136)
                        rightCodexColumn
                            .frame(maxWidth: .infinity)
                    }

                    // Luminous Animated Bezier Wire Overlay (Metal GPU Canvas)
                    TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { timeline in
                        let t = timeline.date.timeIntervalSinceReferenceDate
                        Canvas { ctx, sz in
                            for wire in vm.bindings where wire.enabled {
                                guard let p1 = vm.portPoints["agy:\(wire.agy_conversation_id)"],
                                      let p2 = vm.portPoints["codex:\(wire.codex_thread_id)"] else { continue }
                                // Clip gracefully inside stage vertical bounds
                                if p1.y < 52 || p1.y > sz.height - 8 || p2.y < 52 || p2.y > sz.height - 8 { continue }

                                let dx = max(46, abs(p2.x - p1.x) * 0.48)
                                let c1 = CGPoint(x: p1.x + dx, y: p1.y)
                                let c2 = CGPoint(x: p2.x - dx, y: p2.y)

                                var path = Path()
                                path.move(to: p1)
                                path.addCurve(to: p2, control1: c1, control2: c2)

                                let isBusy = vm.runningThreadIds.contains(wire.codex_thread_id)
                                let isActive = activeBinding?.id == wire.id
                                let grad = Gradient(colors: isBusy ? [palette.cyan, palette.ok] : [palette.accent, palette.cyan])
                                let shading = GraphicsContext.Shading.linearGradient(grad, startPoint: p1, endPoint: p2)

                                // Soft outer neon glass halo
                                ctx.opacity = isActive || isBusy ? 0.24 : 0.12
                                ctx.stroke(path, with: shading, style: StrokeStyle(lineWidth: isActive || isBusy ? 8 : 5, lineCap: .round))
                                ctx.opacity = 1.0

                                // Crisp core conduit line
                                ctx.stroke(path, with: shading, style: StrokeStyle(lineWidth: isActive || isBusy ? 2.6 : 1.9, lineCap: .round))

                                // Smooth animated energy pulse bead gliding along cubic Bezier B(u)
                                let period = isBusy ? 1.35 : 2.9
                                let u = CGFloat((t.truncatingRemainder(dividingBy: period)) / period)
                                let bead = cubicBezier(p0: p1, c1: c1, c2: c2, p3: p2, t: u)
                                let beadR: CGFloat = isBusy ? 4.4 : 3.3
                                let beadColor = isBusy ? palette.ok : palette.cyan
                                ctx.fill(Path(ellipseIn: CGRect(x: bead.x - beadR * 2.1, y: bead.y - beadR * 2.1, width: beadR * 4.2, height: beadR * 4.2)),
                                         with: .color(beadColor.opacity(0.28)))
                                ctx.fill(Path(ellipseIn: CGRect(x: bead.x - beadR, y: bead.y - beadR, width: beadR * 2, height: beadR * 2)),
                                         with: .color(beadColor))
                            }
                        }
                    }
                    .allowsHitTesting(false)
                }
                .coordinateSpace(name: "topoStage")
                .onPreferenceChange(PortAnchorKey.self) { pts in
                    if vm.portPoints != pts {
                        vm.portPoints = pts
                    }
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
                    .font(.system(size: 13.5, weight: .semibold))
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

                ScrollView {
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
                                let sender = msg.direction == "user_to_codex"
                                    ? "Gravdex 直发 → Codex"
                                    : (fromCodex ? "Codex → Antigravity" : "Antigravity → Codex")

                                HStack {
                                    if fromCodex { Spacer(minLength: 48) }
                                    VStack(alignment: .leading, spacing: 5) {
                                        HStack(spacing: 8) {
                                            Text(sender)
                                                .font(.system(size: 11, weight: .bold))
                                                .foregroundColor(fromCodex ? palette.ok : palette.accent)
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
                                            Text(GravdexFmt.clockTime(msg.ts))
                                                .font(.system(size: 10.5, design: .monospaced))
                                                .foregroundColor(palette.subtle)
                                        }
                                        Text(msg.content)
                                            .font(.system(size: 12.5))
                                            .foregroundColor(palette.text)
                                            .textSelection(.enabled)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 9)
                                    .background(
                                        RoundedRectangle(cornerRadius: 11)
                                            .fill(fromCodex ? palette.ok.opacity(0.09) : palette.accent.opacity(0.09))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 11)
                                            .stroke(
                                                msg.status == "needs_input"
                                                    ? palette.warn.opacity(0.55)
                                                    : (fromCodex ? palette.ok.opacity(0.28) : palette.accent.opacity(0.28)),
                                                lineWidth: 1
                                            )
                                    )
                                    if !fromCodex { Spacer(minLength: 48) }
                                }
                            }
                        }
                        .padding(10)
                    }
                }
                .frame(minHeight: 150, maxHeight: 240)
                .background(RoundedRectangle(cornerRadius: 11).fill(palette.surfaceSoft))
                .overlay(RoundedRectangle(cornerRadius: 11).stroke(palette.border, lineWidth: 1))

                if let wire = activeBinding {
                    HStack(spacing: 8) {
                        TextField("直接给已连线的「\(wire.codex_title)」发消息或指令…", text: $vm.composerText)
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
                        .disabled(vm.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.surface))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.border, lineWidth: 1))
        }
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
            TextField("搜索 Antigravity 会话或项目…", text: $vm.agySearch)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8).fill(palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.border, lineWidth: 1))

            ScrollView {
                LazyVStack(spacing: 8) {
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
            .frame(height: 316)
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
                        vm.toggleAgyDisabled(agy.id, disabled: !agy.disabled)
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
                    .background(PortAnchorReporter(key: "agy:\(agy.id)"))
                    .offset(x: 5)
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
                Button("+ 新建") {
                    vm.newCodexCwd = selectedAgy?.workspace_path.isEmpty == false
                        ? selectedAgy!.workspace_path
                        : (activeBinding?.cwd ?? "")
                    vm.newCodexName = ""
                    vm.showNewCodexSheet.toggle()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            if vm.showNewCodexSheet {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("会话名称（如：亮仔策略优化）", text: $vm.newCodexName)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                    TextField("项目目录路径", text: $vm.newCodexCwd)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                    HStack {
                        Button("创建并就绪") {
                            vm.createCodexThread(name: vm.newCodexName, cwd: vm.newCodexCwd)
                            vm.showNewCodexSheet = false
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .tint(palette.accent)
                        Button("取消") { vm.showNewCodexSheet = false }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
                .padding(9)
                .background(RoundedRectangle(cornerRadius: 9).fill(palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(palette.accent.opacity(0.6), lineWidth: 1))
            }

            TextField("搜索 Codex 会话、项目或分支…", text: $vm.codexSearch)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8).fill(palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.border, lineWidth: 1))

            ScrollView {
                LazyVStack(spacing: 8) {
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
            .frame(height: vm.showNewCodexSheet ? 210 : 316)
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
            && GravdexFmt.normPath(selectedAgy!.workspace_path) == GravdexFmt.normPath(cx.cwd)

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
                vm.pairingAgyId = nil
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
                .background(PortAnchorReporter(key: "codex:\(cx.id)"))
                .offset(x: -5)
        }
    }

    private func sendComposer(bindingId: String) {
        let prompt = vm.composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        vm.composerText = ""
        vm.sendDirectMessage(bindingId: bindingId, prompt: prompt, sandbox: vm.composerSandbox)
    }

    private func cubicBezier(p0: CGPoint, c1: CGPoint, c2: CGPoint, p3: CGPoint, t: CGFloat) -> CGPoint {
        let u = 1.0 - t
        let tt = t * t, uu = u * u
        let uuu = uu * u, ttt = tt * t
        let x = uuu * p0.x + 3 * uu * t * c1.x + 3 * u * tt * c2.x + ttt * p3.x
        let y = uuu * p0.y + 3 * uu * t * c1.y + 3 * u * tt * c2.y + ttt * p3.y
        return CGPoint(x: x, y: y)
    }
}
