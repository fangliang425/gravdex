// Gravdex — Pure SwiftUI + Metal Canvas Session Wiring Studio & Bidirectional Bridge

import AppKit
import os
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

// MARK: - Bounded Inline Markdown Cache & Single-Pass Session Filtering

enum MarkdownInlineCache {
    private static let maxEntries = 256
    private static let cache = OSAllocatedUnfairLock(initialState: [String: AttributedString]())

    private static func hasMarkdownSyntax(_ text: String) -> Bool {
        for byte in text.utf8 {
            switch byte {
            case 38, 42, 60, 91, 92, 95, 96, 126: // & * < [ \ _ ` ~
                return true
            default:
                continue
            }
        }
        return false
    }

    static func attributed(for content: String) -> AttributedString {
        guard !content.isEmpty else { return AttributedString() }
        if let hit = cache.withLock({ $0[content] }) { return hit }
        let parsed: AttributedString
        if hasMarkdownSyntax(content) {
            parsed = (try? AttributedString(markdown: content, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                ?? AttributedString(content)
        } else {
            parsed = AttributedString(content)
        }
        cache.withLock { entries in
            if entries.count >= maxEntries { entries.removeAll(keepingCapacity: true) }
            entries[content] = parsed
        }
        return parsed
    }

    static func reset() {
        cache.withLock { $0.removeAll(keepingCapacity: false) }
    }
}

enum FastTextSearch {
    struct Query {
        let raw: String
        private let asciiLowerNeedle: [UInt8]?

        init(_ query: String) {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            self.raw = trimmed
            if trimmed.isEmpty {
                self.asciiLowerNeedle = []
            } else if trimmed.utf8.allSatisfy({ $0 < 128 }) {
                self.asciiLowerNeedle = trimmed.utf8.map { ($0 >= 65 && $0 <= 90) ? ($0 &+ 32) : $0 }
            } else {
                self.asciiLowerNeedle = nil
            }
        }

        var isEmpty: Bool { raw.isEmpty }

        @inline(__always)
        func matches(_ haystack: String) -> Bool {
            guard !raw.isEmpty else { return true }
            guard let needle = asciiLowerNeedle else {
                return haystack.range(of: raw, options: .caseInsensitive) != nil
            }
            let nCount = needle.count
            guard nCount > 0 else { return true }
            var copy = haystack
            return copy.withUTF8 { buf in
                let hCount = buf.count
                guard hCount >= nCount else { return false }
                let first = needle[0]
                let limit = hCount - nCount
                var i = 0
                while i <= limit {
                    var b = buf[i]
                    if b >= 65 && b <= 90 { b &+= 32 }
                    if b == first {
                        var j = 1
                        while j < nCount {
                            var c = buf[i &+ j]
                            if c >= 65 && c <= 90 { c &+= 32 }
                            if c != needle[j] { break }
                            j &+= 1
                        }
                        if j == nCount { return true }
                    }
                    i &+= 1
                }
                return false
            }
        }
    }
}

enum TopologyFiltering {
    static func filterAgy(_ sessions: [AgySession], query: String) -> [AgySession] {
        let q = FastTextSearch.Query(query)
        guard !q.isEmpty else { return sessions }
        return sessions.filter {
            q.matches($0.title) || q.matches($0.project_name) || q.matches($0.id)
        }
    }

    static func filterCodex(
        _ threads: [CodexThreadInfo],
        query: String,
        selectedAgy: AgySession?,
        bindingsByCodexId: [String: SessionBinding],
        sameProjectOnly: Bool
    ) -> [CodexThreadInfo] {
        let q = FastTextSearch.Query(query)
        let project = selectedAgy?.normCwd ?? ""
        let selectedId = selectedAgy?.id

        if project.isEmpty {
            guard !q.isEmpty else { return threads }
            return threads.filter { matchesCodex($0, query: q) }
        }

        var unoccupied: [CodexThreadInfo] = []
        var occupied: [CodexThreadInfo] = []
        var others: [CodexThreadInfo] = []
        for thread in threads {
            if !q.isEmpty && !matchesCodex(thread, query: q) { continue }
            if thread.normCwd == project {
                if let bound = bindingsByCodexId[thread.id], bound.agy_conversation_id != selectedId {
                    occupied.append(thread)
                } else {
                    unoccupied.append(thread)
                }
            } else if !sameProjectOnly {
                others.append(thread)
            }
        }
        var result: [CodexThreadInfo] = []
        result.reserveCapacity(unoccupied.count + occupied.count + others.count)
        result.append(contentsOf: unoccupied)
        result.append(contentsOf: occupied)
        if !sameProjectOnly { result.append(contentsOf: others) }
        return result
    }

    @inline(__always)
    private static func matchesCodex(_ thread: CodexThreadInfo, query q: FastTextSearch.Query) -> Bool {
        q.matches(thread.name) || q.matches(thread.project_name) || q.matches(thread.preview) || q.matches(thread.id) || q.matches(thread.branch)
    }

    static func filterMessages(_ messages: [BridgeMessage], activeBinding: SessionBinding?) -> [BridgeMessage] {
        guard let b = activeBinding else { return [] }
        return messages.filter { $0.binding_id == b.id }
    }
}

private struct WireCurve: Shape, Equatable {
    let start: CGPoint
    let end: CGPoint
    private var reach: CGFloat { max(CGFloat(1), abs(end.x - start.x) * CGFloat(0.48)) }
    func point(_ t: CGFloat) -> CGPoint {
        let u = CGFloat(1) - t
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

// The compositor moves the highlight without a SwiftUI update on every frame.
// Keep a shared time origin when a port moves during scrolling or resizing.
private struct WirePulse: NSViewRepresentable {
    let curve: WireCurve
    let dark: Bool
    @Environment(\.isActiveGravdexPage) private var active

    final class Surface: NSView {
        let dot = CALayer()
        var curve: WireCurve?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Surface {
        let view = Surface()
        view.wantsLayer = true
        let dot = view.dot
        dot.bounds = CGRect(x: 0, y: 0, width: 7, height: 7)
        dot.cornerRadius = 3.5
        dot.shadowRadius = 4
        dot.shadowOffset = .zero
        dot.shadowOpacity = 1
        dot.shadowColor = NSColor.systemMint.cgColor
        view.layer?.addSublayer(dot)
        return view
    }

    func updateNSView(_ view: Surface, context: Context) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        view.dot.backgroundColor = dark ? NSColor.white.cgColor : NSColor.systemTeal.cgColor
        view.dot.isHidden = !active
        if !active {
            view.dot.removeAnimation(forKey: "flow")
            view.curve = nil
            return
        }
        guard view.curve != curve else { return }
        view.curve = curve
        let flow = CAKeyframeAnimation(keyPath: "position")
        flow.path = curve.path(in: .zero).cgPath
        flow.calculationMode = .paced
        flow.duration = 1.5
        flow.repeatCount = .infinity
        flow.timeOffset = CACurrentMediaTime().truncatingRemainder(dividingBy: flow.duration)
        view.dot.position = curve.start
        view.dot.add(flow, forKey: "flow")
    }
}

/// Isolates high-frequency pointer hover and wire hover state so 120Hz mouse motion never re-evaluates session lists or chat markdown.
private struct PairingColumnsSurface<Content: View>: View {
    let pairingAgyId: String?
    let activeBindingId: String?
    let activeWires: [SessionBinding]
    let runningThreadIds: Set<String>
    let isMainWindowVisible: Bool
    let lowPower: Bool
    let palette: GravdexPalette
    let language: AppLanguage
    let onSelectWire: (String) -> Void
    let onDeleteWire: (String) -> Void
    let content: Content

    @ViewState private var hoveredWire: String?
    @ViewState private var pointer: CGPoint?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        pairingAgyId: String?,
        activeBindingId: String?,
        activeWires: [SessionBinding],
        runningThreadIds: Set<String>,
        isMainWindowVisible: Bool,
        lowPower: Bool,
        palette: GravdexPalette,
        language: AppLanguage,
        onSelectWire: @escaping (String) -> Void,
        onDeleteWire: @escaping (String) -> Void,
        @ViewBuilder content: () -> Content
    ) {
        self.pairingAgyId = pairingAgyId
        self.activeBindingId = activeBindingId
        self.activeWires = activeWires
        self.runningThreadIds = runningThreadIds
        self.isMainWindowVisible = isMainWindowVisible
        self.lowPower = lowPower
        self.palette = palette
        self.language = language
        self.onSelectWire = onSelectWire
        self.onDeleteWire = onDeleteWire
        self.content = content()
    }

    private func t(_ zh: String, _ en: String) -> String { GravdexL10n.text(zh, en, lang: language) }

    var body: some View {
        ZStack {
            content
        }
        .overlayPreferenceValue(PortAnchorKey.self) { anchors in
            GeometryReader { geo in wires(anchors: anchors, geo: geo) }
        }
        .onContinuousHover { phase in
            guard pairingAgyId != nil else { return }
            if case .active(let location) = phase {
                if let prev = pointer,
                   abs(prev.x - location.x) < 0.5 && abs(prev.y - location.y) < 0.5 {
                    return
                }
                pointer = location
            } else if pointer != nil {
                pointer = nil
            }
        }
        .onChange(of: pairingAgyId) { next in
            if next == nil && pointer != nil { pointer = nil }
        }
        .onChange(of: activeWires) { next in
            if let hw = hoveredWire, !next.contains(where: { $0.id == hw }) {
                hoveredWire = nil
            }
        }
    }

    private struct WireDrawing: Identifiable {
        let id: String
        let curve: WireCurve
        let busy: Bool
        let opacity: Double
    }

    @ViewBuilder private func wires(anchors: [String: Anchor<CGRect>], geo: GeometryProxy) -> some View {
        if let left = anchors["leftViewport"], let right = anchors["rightViewport"] {
            let leftRect = geo[left], rightRect = geo[right]
            let curves: [WireDrawing] = activeWires.compactMap { wire in
                guard let a = anchors["agy:" + wire.agy_conversation_id], let b = anchors["codex:" + wire.codex_thread_id] else { return nil }
                let aRect = geo[a], bRect = geo[b]
                let start = endpoint(aRect, inside: leftRect), end = endpoint(bRect, inside: rightRect)
                let overshoot = Double(abs(start.y - aRect.midY) + abs(end.y - bRect.midY))
                return WireDrawing(id: wire.id, curve: WireCurve(start: start, end: end),
                                   busy: runningThreadIds.contains(wire.codex_thread_id), opacity: max(0.28, 1.0 - overshoot / 90.0))
            }
            let busy = curves.filter(\.busy)
            let moving = isMainWindowVisible && !reduceMotion && !lowPower && !busy.isEmpty
            ZStack {
                ForEach(curves) { wire in
                    wireControl(wire, selected: activeBindingId == wire.id)
                }
                if moving {
                    ForEach(busy) { wire in
                        WirePulse(curve: wire.curve, dark: palette.isDark)
                            .opacity(wire.opacity).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                if let id = pairingAgyId, let a = anchors["agy:" + id], let pointer {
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
                    path.addRect(CGRect(x: leftRect.maxX, y: top, width: max(CGFloat(0), rightRect.minX - leftRect.maxX),
                                        height: max(leftRect.maxY, rightRect.maxY) - top))
                }
            }
        }
    }

    private func wireControl(_ wire: WireDrawing, selected: Bool) -> some View {
        let highlighted = selected || hoveredWire == wire.id
        let tint = wire.busy ? palette.ok : palette.accent
        return ZStack {
            wire.curve.stroke(tint.opacity(0.18), lineWidth: highlighted ? 8 : 5)
                .allowsHitTesting(false)
            wire.curve.stroke(LinearGradient(colors: [tint, palette.cyan], startPoint: .leading, endPoint: .trailing), lineWidth: highlighted ? 3 : 2)
                .contentShape(wire.curve.stroke(lineWidth: 22))
                .onTapGesture { onSelectWire(wire.id) }
            if hoveredWire == wire.id {
                Button {
                    hoveredWire = nil
                    onDeleteWire(wire.id)
                } label: {
                    Image(systemName: "xmark.circle.fill").frame(width: 20, height: 20)
                }.buttonStyle(.plain).help(t("断开此连线", "Disconnect wire")).position(wire.curve.point(0.5))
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
}

// MARK: - Main Session Wiring & Bidirectional Bridge View

struct TopologyStudioView: View, Equatable {
    let vm: GravdexViewModel
    let palette: GravdexPalette

    // Snapshot only what the canvas consumes. Elapsed job time, diagnostics,
    // composer input and message contents cannot invalidate the session trees.
    private struct Inputs: Equatable {
        let sessions: [AgySession]
        let threads: [CodexThreadInfo]
        let bindings: [SessionBinding]
        let running: Set<String>
        let language: AppLanguage
        let active: String?
        let pairing: String?
        let defaultModel, defaultEffort, tier: String
        let visible, loading, creating, saving, docked: Bool
        let models: [CodexModelOption]
        let synced: Set<String>
        let rotating: Set<String>
    }
    private let inputs: Inputs

    init(vm: GravdexViewModel, palette: GravdexPalette) {
        self.vm = vm
        self.palette = palette
        inputs = Inputs(sessions: vm.agySessions, threads: vm.codexThreads, bindings: vm.bindings,
                        running: vm.runningThreadIds, language: vm.language,
                        active: vm.activeBindingId, pairing: vm.pairingAgyId, defaultModel: vm.runtime.defaultModel,
                        defaultEffort: vm.runtime.defaultEffort, tier: vm.runtime.serviceTier,
                        visible: vm.isMainWindowVisible, loading: vm.loadingTopology,
                        creating: vm.creatingThread, saving: vm.savingConfiguration, docked: vm.showsConversation,
                        models: vm.modelOptions, synced: vm.syncedProjects, rotating: vm.rotatingWires)
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.vm === rhs.vm && lhs.palette == rhs.palette && lhs.inputs == rhs.inputs
    }

    @ViewState private var agySearch = ""
    @ViewState private var codexSearch = ""
    @ViewState private var showNewCodexSheet = false
    @ViewState private var newCodexName = ""
    @ViewState private var newCodexCwd = ""
    @ViewState private var validatedDirectory: String?
    @ViewState private var sameProjectOnly = false
    @ViewState private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    private func t(_ zh: String, _ en: String) -> String { vm.t(zh, en) }

    var body: some View {
        let runningThreadIds = vm.runningThreadIds
        let selected: AgySession? = vm.pairingAgyId.flatMap { vm.agySession(for: $0) }
        let active: SessionBinding? = vm.selectedWire
        let agyList = TopologyFiltering.filterAgy(vm.agySessions, query: agySearch)
        let codexList = TopologyFiltering.filterCodex(
            vm.codexThreads,
            query: codexSearch,
            selectedAgy: selected,
            bindingsByCodexId: vm.bindingsByCodexId,
            sameProjectOnly: sameProjectOnly
        )

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                if let sel = selected {
                    Image(systemName: "link.badge.plus").foregroundColor(palette.accent)
                    Text(t("已选「\(sel.title)」，请在右侧选择同项目会话", "Pick a thread for \"\(sel.title)\""))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundColor(palette.text)
                    Spacer()
                    Button(t("取消选择", "Cancel")) { vm.pairingAgyId = nil }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                } else {
                    Image(systemName: "point.3.connected.trianglepath.dotted").foregroundColor(palette.accent)
                    Text(t("先选左侧会话，再选右侧同项目会话，最后设置协作方式。", "Pair sessions in the same project, then choose how to collaborate."))
                        .font(.system(size: 12))
                        .foregroundColor(palette.muted)
                    Spacer()
                    Button {
                        vm.refreshTopology(force: true)
                    } label: {
                        Label(t("刷新两端", "Refresh Both"), systemImage: "arrow.clockwise")
                    }.disabled(vm.loadingTopology)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .lineLimit(1)
            .padding(.horizontal, 13)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(selected != nil ? palette.accent.opacity(0.12) : palette.surfaceSoft)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(selected != nil ? palette.accent.opacity(0.42) : palette.border, lineWidth: 1)
            )

            if !vm.bindings.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 8) {
                        ForEach(vm.bindings) { wire in
                            let isAct = active?.id == wire.id
                            let isRunning = runningThreadIds.contains(wire.codex_thread_id)
                            let project = vm.projectName(for: wire)
                            let title = vm.agyTitle(for: wire)
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(!wire.enabled ? palette.subtle : (isRunning ? palette.warn : palette.ok))
                                    .frame(width: 6.5, height: 6.5)
                                if !wire.enabled { Text(t("已暂停", "Paused")).font(.caption2).foregroundColor(palette.subtle) }
                                if project != title {
                                    Text(project).font(.caption2).foregroundColor(palette.muted).lineLimit(1)
                                    Text("·").foregroundColor(palette.subtle)
                                }
                                Text(title).lineLimit(1).frame(maxWidth: 150)
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundColor(palette.text)
                                Image(systemName: "arrow.right")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundColor(palette.accent)
                                Text(wire.codex_title).lineLimit(1).frame(maxWidth: 150)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundColor(palette.text)
                                Button {
                                    vm.requestDisconnect(wire.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .bold)).frame(width: 18, height: 18).contentShape(Rectangle())
                                        .foregroundColor(palette.subtle)
                                }
                                .buttonStyle(.plain)
                                .help(t("断开此连线", "Disconnect wire"))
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
                }.frame(height: 32)
            }

            PairingColumnsSurface(
                pairingAgyId: vm.pairingAgyId,
                activeBindingId: active?.id,
                activeWires: vm.activeWires,
                runningThreadIds: runningThreadIds,
                isMainWindowVisible: inputs.visible,
                lowPower: lowPower,
                palette: palette,
                language: vm.language,
                onSelectWire: { wireId in
                    vm.activeBindingId = wireId
                    vm.pairingAgyId = nil
                },
                onDeleteWire: { wireId in
                    vm.requestDisconnect(wireId)
                }
            ) {
                HStack(alignment: .top, spacing: 0) {
                    leftAgyColumn(sessions: agyList, active: active)
                        .frame(maxWidth: .infinity)
                    Spacer()
                        .frame(width: vm.showsConversation ? 50 : 106)
                    rightCodexColumn(threads: codexList, selected: selected, active: active)
                        .frame(maxWidth: .infinity)
                }
            }
            if let active { configurationBar(active) }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.surface))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.border, lineWidth: 1))
        .frame(maxHeight: .infinity)
        .onExitCommand {
            guard vm.activeTab == .topology else { return }
            if showNewCodexSheet { showNewCodexSheet = false } else { vm.pairingAgyId = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange).receive(on: DispatchQueue.main)) { _ in
            let next = ProcessInfo.processInfo.isLowPowerModeEnabled
            if lowPower != next { lowPower = next }
        }
        .task(id: showNewCodexSheet ? newCodexCwd : nil) {
            validatedDirectory = nil
            guard showNewCodexSheet else { return }
            let path = newCodexCwd
            let valid = await Task.detached {
                GravdexFmt.isProjectDirectory(path)
            }.value
            if !Task.isCancelled { validatedDirectory = valid ? path : nil }
        }
    }

    // MARK: - Left Column (Antigravity Master Sessions)

    private func leftAgyColumn(sessions: [AgySession], active: SessionBinding?) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Circle().fill(palette.accent).frame(width: 7, height: 7)
                Text("Antigravity")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundColor(palette.text)
                Spacer()
                Text("\(sessions.count)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(palette.subtle)
            }
            TextField(t("搜索 Antigravity 会话或项目…", "Search Antigravity sessions or projects…"), text: $agySearch)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8).fill(palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.border, lineWidth: 1))

            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 8) {
                        if sessions.isEmpty {
                            Text(t("暂无已发现的 Antigravity 会话", "No Antigravity project sessions found"))
                                .font(.system(size: 11.5))
                                .foregroundColor(palette.subtle)
                                .padding(.vertical, 24)
                        } else {
                            ForEach(sessions) { agy in
                                agySessionCard(agy, active: active)
                            }
                        }
                    }
                    .padding(.trailing, 8)
                }
                .portAnchor("leftViewport").frame(minHeight: 96, maxHeight: .infinity)
                .onChange(of: active?.agy_conversation_id) { id in
                    if let id { reader.scrollTo(id, anchor: .center) }
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(palette.surfaceSoft))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(palette.border, lineWidth: 1))
    }

    private func projectBadge(_ name: String, highlighted: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "folder.fill").foregroundColor(highlighted ? palette.accent : palette.muted)
            Text(name).lineLimit(1).foregroundColor(palette.muted)
        }
        .font(.system(size: 10.5, weight: .medium)).padding(.horizontal, 7).padding(.vertical, 2)
        .background(Capsule().fill(palette.surfaceElevated))
        .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.5))
    }

    private var configDivider: some View {
        Rectangle().fill(palette.border).frame(width: 1, height: 14)
    }

    private func configGroup<Content: View>(_ label: String, @ViewBuilder picker: () -> Content) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(palette.muted)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            picker().labelsHidden().fixedSize()
        }
    }

    private func configurationBar(_ wire: SessionBinding) -> some View {
        let primaryRow = modelSettingsPrimary(wire).disabled(!wire.enabled || vm.savingConfiguration)
        let secondaryRow = modelSettingsSecondary(wire).disabled(!wire.enabled || vm.savingConfiguration)
        let singleRow = HStack(spacing: 8) {
            primaryRow
            configDivider
            secondaryRow
        }
        let actions = wireActions(wire)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                singleRow
                Spacer(minLength: 4)
                actions
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack { singleRow; Spacer(minLength: 0) }
                actions
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) { primaryRow; Spacer(minLength: 0) }
                HStack(spacing: 8) { secondaryRow; Spacer(minLength: 4); actions }
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) { primaryRow; Spacer(minLength: 0) }
                HStack(spacing: 8) { secondaryRow; Spacer(minLength: 0) }
                actions
            }
        }
        .pickerStyle(.menu).controlSize(.small)
        .padding(.horizontal, 5).padding(.vertical, 3)
    }

    private func modelSettingsPrimary(_ wire: SessionBinding) -> some View {
        let model = wire.model ?? vm.runtime.defaultModel
        let option = vm.modelOption(for: model)
        let effort = wire.reasoning_effort ?? vm.runtime.defaultEffort
        let tier = CodexServiceTierOption.canonicalID(wire.service_tier ?? vm.runtime.serviceTier)
        return HStack(spacing: 8) {
            configGroup(t("模型", "Model")) {
                Picker(t("模型", "Model"), selection: Binding(get: { model }, set: { id in
                    if let next = vm.modelOption(for: id) { vm.configure(wire, model: next, effort: effort, tier: tier) }
                })) {
                    if option == nil { Text(model).tag(model) }
                    ForEach(vm.modelOptions) { Text($0.display_name).tag($0.id) }
                }
            }
            configDivider
            configGroup(t("思考", "Effort")) {
                Picker(t("思考", "Effort"), selection: Binding(get: { effort }, set: { value in
                    if let option { vm.configure(wire, model: option, effort: value, tier: tier) }
                })) {
                    let values = option?.supported_reasoning_efforts ?? []
                    if !values.contains(effort) { Text(effort).tag(effort) }
                    ForEach(values, id: \.self) { Text($0).tag($0) }
                }
            }
        }
    }

    private func modelSettingsSecondary(_ wire: SessionBinding) -> some View {
        let model = wire.model ?? vm.runtime.defaultModel
        let option = vm.modelOption(for: model)
        let effort = wire.reasoning_effort ?? vm.runtime.defaultEffort
        let tier = CodexServiceTierOption.canonicalID(wire.service_tier ?? vm.runtime.serviceTier)
        return HStack(spacing: 8) {
            configGroup(t("速度", "Speed")) {
                Picker(t("速度", "Speed"), selection: Binding(get: { tier }, set: { value in
                    if let option { vm.configure(wire, model: option, effort: effort, tier: value) }
                })) {
                    let values = option?.service_tiers ?? []
                    if !values.contains(where: { $0.id == tier }) { Text(vm.speedLabel(tier, model: model)).tag(tier) }
                    ForEach(values) { Text($0.label(lang: vm.language)).tag($0.id) }
                }
            }
            configDivider
            configGroup(t("权限", "Access")) {
                PermissionModePicker(
                    mode: wire.permissionMode,
                    discussionOnly: wire.rules.discussionOnly,
                    disabled: !wire.enabled || vm.savingConfiguration,
                    palette: palette,
                    language: vm.language,
                    onSelect: { mode in vm.configurePermission(wire, mode: mode) }
                )
            }
        }
    }

    private func wireActions(_ wire: SessionBinding) -> some View {
        HStack(spacing: 8) {
            if !wire.enabled {
                Text(t("已暂停", "Paused")).foregroundColor(palette.muted)
            } else if vm.syncedProjects.contains(wire.cwd) {
                Label("GEMINI.md", systemImage: "checkmark.circle.fill").foregroundColor(palette.ok)
                    .help(t("规则已同步", "Rules synced"))
            } else {
                Button { vm.syncGemini(wire) } label: {
                    Label("GEMINI.md", systemImage: "arrow.triangle.2.circlepath")
                }.help(t("同步规则", "Sync rules"))
            }
            Button { vm.wireEditor = .edit(wire) } label: {
                Label(wire.rules.title(vm.language), systemImage: "slider.horizontal.3")
            }.help(t("编辑协作方式和规则", "Edit collaboration rules"))
            WireContextButton(
                wire: wire,
                isBusy: vm.runningJob(for: wire) != nil || vm.runningThreadIds.contains(wire.codex_thread_id),
                isRotating: vm.rotatingWires.contains(wire.id),
                disabled: !wire.enabled,
                palette: palette,
                language: vm.language,
                onRotate: { carrySummary in vm.rotateWireContext(wire, carrySummary: carrySummary) },
                onToggleCarryHandoff: { enabled in vm.updateContextSettings(wire, carryHandoff: enabled) },
                onToggleAutoRotate: { enabled in vm.updateContextSettings(wire, autoRotate: enabled) },
                onToggleAutoArchive: { enabled in vm.updateContextSettings(wire, autoArchive: enabled) }
            )
            Menu {
                Button(t("复制 Codex ID", "Copy Codex ID")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(wire.codex_thread_id, forType: .string)
                    vm.showToast(t("已复制 Codex ID", "Codex ID copied"))
                }
                Button(t("断开连线", "Disconnect"), role: .destructive) { vm.requestDisconnect(wire.id) }
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel(t("连线操作", "Wire actions"))
        }
        .font(.system(size: 11.5, weight: .medium))
    }

    private func agySessionCard(_ agy: AgySession, active: SessionBinding?) -> some View {
        let isSelected = vm.pairingAgyId == agy.id || (vm.pairingAgyId == nil && active?.agy_conversation_id == agy.id)
        let isWired = agy.binding_id != nil && !agy.disabled
        let isRunning = agy.run_state == "RUN_STATE_RUNNING"

        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    projectBadge(agy.project_name, highlighted: isSelected)
                    Spacer()
                    StatusPill(
                        text: agy.disabled ? t("已关闭", "Disabled") : (isRunning ? t("运行中", "Running") : (isWired ? t("已连线", "Wired") : t("待连线", "Unwired"))),
                        color: agy.disabled ? palette.subtle : (isRunning ? palette.warn : (isWired ? palette.ok : palette.muted))
                    )
                }
                HStack {
                    Text(agy.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(palette.text)
                        .lineLimit(1)
                    Spacer()
                    Text(GravdexFmt.relativeTime(iso: agy.update_time, lang: vm.language))
                        .font(.system(size: 10.5))
                        .foregroundColor(palette.subtle)
                    Button(agy.disabled ? t("启用", "Enable") : t("停用", "Disable")) {
                        vm.toggleAgyDisabled(agyId: agy.id, disabled: !agy.disabled)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }
            .padding(11)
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
            .onTapGesture { vm.selectAgy(agy) }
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

    private func rightCodexColumn(threads: [CodexThreadInfo], selected: AgySession?, active: SessionBinding?) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Circle().fill(palette.ok).frame(width: 7, height: 7)
                Text("Codex")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundColor(palette.text)
                Spacer()
                if selected != nil { Button(t("同项目", "Match")) { sameProjectOnly.toggle() }.buttonStyle(.bordered).controlSize(.mini).tint(sameProjectOnly ? palette.accent : palette.muted) }
                Button(t("+ 新建", "+ New")) {
                    newCodexCwd = selected?.workspace_path.isEmpty == false
                        ? selected!.workspace_path
                        : (active?.cwd ?? "")
                    newCodexName = ""
                    showNewCodexSheet.toggle()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            if showNewCodexSheet {
                VStack(alignment: .leading, spacing: 6) {
                    TextField(t("会话名称（如：接口重构与单测）", "Thread name (e.g. API refactor & tests)"), text: $newCodexName)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                    TextField(t("项目目录路径", "Project directory path"), text: $newCodexCwd)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                    HStack {
                        Button(t("选择目录…", "Browse…")) {
                            let panel = NSOpenPanel()
                            panel.canChooseDirectories = true
                            panel.canChooseFiles = false
                            if panel.runModal() == .OK, let url = panel.url { newCodexCwd = url.path }
                        }
                        Button(t("创建并就绪", "Create Thread")) {
                            vm.createCodexThread(name: newCodexName, cwd: newCodexCwd, connectTo: selected)
                            showNewCodexSheet = false
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .tint(palette.accent).disabled(vm.creatingThread || validatedDirectory != newCodexCwd)
                        Button(t("取消", "Cancel")) { showNewCodexSheet = false }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
                .padding(9)
                .background(RoundedRectangle(cornerRadius: 9).fill(palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(palette.accent.opacity(0.6), lineWidth: 1))
            }

            TextField(t("搜索 Codex 会话、项目或分支…", "Search Codex threads, projects, or branches…"), text: $codexSearch)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8).fill(palette.surface))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.border, lineWidth: 1))

            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(spacing: 8) {
                        if let agy = selected, let agyProject = agy.normCwd, !agyProject.isEmpty, !vm.loadingTopology,
                           !vm.codexThreads.contains(where: { $0.normCwd == agyProject && vm.occupant(of: $0.id, except: agy.id) == nil }) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(t("「\(agy.project_name)」暂无空闲 Codex 会话", "No idle Codex thread in \"\(agy.project_name)\"")).lineLimit(1)
                                Button(t("新建同项目 Codex", "Create Same-Project Thread")) {
                                    vm.createCodexThread(name: agy.title, cwd: agy.workspace_path, connectTo: agy)
                                }.buttonStyle(.borderedProminent).controlSize(.small).tint(palette.accent)
                                .disabled(vm.creatingThread || agy.disabled).help(t("在此项目创建 Codex 会话并完成配对", "Create and wire a new Codex thread in this project"))
                            }.font(.caption).padding(9).frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 9).fill(palette.accent.opacity(0.08)))
                            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(palette.accent.opacity(0.28), lineWidth: 1))
                        }
                        if threads.isEmpty {
                            Text(vm.loadingTopology ? t("正在拉取本机 Codex 会话…", "Loading local Codex threads…") : t("暂无 Codex 会话，点击上方「刷新两端」拉取", "No Codex threads yet. Click \"Refresh Both\" above."))
                                .font(.system(size: 11.5))
                                .foregroundColor(palette.subtle)
                                .padding(.vertical, 24)
                        } else {
                            ForEach(threads) { cx in
                                codexThreadCard(cx, selected: selected, active: active)
                            }
                        }
                    }
                    .padding(.leading, 8)
                }
                .portAnchor("rightViewport").frame(minHeight: 96, maxHeight: .infinity)
                .onChange(of: active?.codex_thread_id) { id in
                    if let id { reader.scrollTo(id, anchor: .center) }
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(palette.surfaceSoft))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(palette.border, lineWidth: 1))
    }

    private func codexThreadCard(_ cx: CodexThreadInfo, selected: AgySession?, active: SessionBinding?) -> some View {
        let wiredBinding = vm.binding(forCodex: cx.id)
        let occupied = selected.flatMap { vm.occupant(of: cx.id, except: $0.id) }
        let isWired = wiredBinding != nil
        let isSelected = vm.pairingAgyId == nil && active?.codex_thread_id == cx.id
        let isRecommended = occupied == nil && selected?.normCwd != nil && selected?.normCwd == cx.normCwd

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                projectBadge(cx.project_name + (cx.branch.isEmpty ? "" : " · " + cx.branch), highlighted: isSelected || isRecommended)
                Spacer()
                if let occupied {
                    let owner = vm.agyTitle(for: occupied)
                    StatusPill(text: t("已被占用", "Occupied"), color: palette.muted)
                        .help(t("已被「\(owner)」占用，仅支持 1 对 1", "Wired to \"\(owner)\" (1-to-1 only)"))
                } else if isRecommended {
                    StatusPill(text: t("同项目可连", "Match"), color: palette.accent)
                } else if selected != nil {
                    StatusPill(text: t("不同项目", "Other Repo"), color: palette.subtle)
                } else if isWired {
                    let held = vm.runtime.persistentThreads.contains { $0.threadId == cx.id }
                    if wiredBinding?.enabled != true {
                        StatusPill(text: t("已暂停", "Paused"), color: palette.subtle)
                    } else {
                        StatusPill(text: held ? t("连线占用", "Held by wire") : t("等待接管", "Waiting for Codex"),
                                   color: held ? palette.ok : palette.warn)
                    }
                }
            }
            Text(cx.name).font(.system(size: 13, weight: .semibold)).foregroundColor(palette.text).lineLimit(1)
            Text(cx.preview.isEmpty ? GravdexFmt.shortPath(cx.cwd) : cx.preview)
                .font(.system(size: 11))
                .foregroundColor(palette.muted)
                .lineLimit(1)
            HStack {
                Text("\(cx.model.isEmpty ? "default" : cx.model) · \(GravdexFmt.relativeTime(iso: nil, epoch: cx.updated_at, lang: vm.language))")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundColor(palette.subtle)
            }
        }
        .padding(11)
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
        .opacity(selected != nil && !isRecommended ? 0.45 : 1)
        .onTapGesture {
            if let agy = selected {
                vm.connectWire(agy: agy, codex: cx)
            } else if let wb = wiredBinding {
                vm.activeBindingId = wb.id
            } else {
                vm.showToast(t("请先点选左侧一个 Antigravity 会话，再点此处完成连线", "Select an Antigravity session on the left first, then click here to connect"))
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
}
