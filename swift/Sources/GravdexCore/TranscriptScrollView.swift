import AppKit
import SwiftUI

// TextKit layout is confined to this pass. Only immutable text and heights are
// handed to AppKit; scrolling never parses Markdown or measures past messages.
private struct TranscriptRow {
    static let inset: CGFloat = 18
    static let bodyTop: CGFloat = 38
    let message: BridgeMessage
    let text: NSAttributedString
    let height: CGFloat
    let start: Int
    let last: Bool

    static func measure(_ message: BridgeMessage, width: CGFloat) -> [Self] {
        let body = NSMutableAttributedString(attributedString: NSAttributedString(MarkdownInlineCache.attributed(for: message.content)))
        let range = NSRange(location: 0, length: body.length)
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 3
        body.addAttributes([.font: NSFont.systemFont(ofSize: 13), .paragraphStyle: style], range: range)
        body.enumerateAttribute(.inlinePresentationIntent, in: range) { value, span, _ in
            guard let value = value as? NSNumber else { return }
            let intent = InlinePresentationIntent(rawValue: value.uintValue)
            if intent.contains(.code) {
                body.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), range: span)
            } else if intent.contains(.stronglyEmphasized) {
                body.addAttribute(.font, value: NSFont.boldSystemFont(ofSize: 13), range: span)
            } else if intent.contains(.emphasized) {
                body.applyFontTraits(.italicFontMask, range: span)
            }
        }
        let storage = NSTextStorage(attributedString: body)
        let manager = NSLayoutManager()
        manager.backgroundLayoutEnabled = false
        let container = NSTextContainer(size: NSSize(width: max(1, width - 2 * Self.inset), height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        // A single 4,000-character response can span many screens. Break only
        // at line boundaries. The header always copies the entire message.
        var parts: [Self] = []
        var start = 0
        var top: CGFloat = 0
        func append(until end: Int, bottom: CGFloat, last: Bool) {
            let text = body.attributedSubstring(from: NSRange(location: start, length: end - start))
            let height = ceil(bottom - top) + (start == 0 ? bodyTop : 0) + (last ? 16 : 0)
            parts.append(Self(message: message, text: text, height: height, start: start, last: last))
            start = end
            top = bottom
        }
        let total = manager.usedRect(for: container).height
        if total > 320 {
            manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(for: container)) { rect, _, _, glyphs, _ in
                if rect.minY - top >= 230 && total - rect.minY > 60 {
                    append(until: manager.characterIndexForGlyph(at: glyphs.location), bottom: rect.minY, last: false)
                }
            }
        }
        append(until: body.length, bottom: total, last: true)
        return parts
    }
}

final class TranscriptScrollView: NSScrollView, NSTableViewDataSource, NSTableViewDelegate {
    private let table = NSTableView()
    private let column = NSTableColumn(identifier: .init("message"))
    private var rows: [TranscriptRow] = []
    private var messages: [BridgeMessage] = []
    private var revision: Int?
    private var palette = GravdexPalette.dark
    private var language = AppLanguage.zh
    private var jump = 0
    private var reading = false
    private var restoring = false
    private var measuredWidth: CGFloat = 0
    private var renderedWidth: CGFloat = 0
    private var work: Task<Void, Never>?
    private var onPosition: ((Bool) -> Void)?
    private var copied: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        horizontalScrollElasticity = .none
        table.style = .plain
        table.usesAutomaticRowHeights = false
        table.backgroundColor = .clear
        table.headerView = nil
        table.intercellSpacing = .zero
        table.selectionHighlightStyle = .none
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.allowsColumnResizing = false
        table.addTableColumn(column)
        table.delegate = self
        table.dataSource = self
        documentView = table
        tile()
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: contentView)
    }

    required init?(coder: NSCoder) { nil }

    func configure(messages: [BridgeMessage], revision: Int, palette: GravdexPalette, language: AppLanguage,
                   jump: Int, position: @escaping (Bool) -> Void, copied: @escaping () -> Void) {
        onPosition = position
        self.copied = copied
        let themeChanged = self.palette != palette
        let languageChanged = self.language != language
        self.palette = palette
        self.language = language
        if themeChanged || languageChanged {
            // Neither color nor the localized header affects body layout.
            // Keep the current selection and let recycled cells pick up the new theme.
            table.enumerateAvailableRowViews { rowView, index in
                guard self.rows.indices.contains(index), let cell = rowView.view(atColumn: 0) as? MessageCell else { return }
                cell.restyle(self.rows[index], palette: palette, language: language,
                             themeChanged: themeChanged, languageChanged: languageChanged)
            }
        }
        if self.revision != revision {
            self.revision = revision
            if self.messages != messages {
                self.messages = messages
                prepare(reuse: true)
            }
        }
        if self.jump != jump {
            self.jump = jump
            scrollToEnd()
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let follow = !reading && !restoring && !rows.isEmpty && newSize.height != frame.height
        super.setFrameSize(newSize)
        if follow { scrollToEnd() }
    }

    override func layout() {
        super.layout()
        if !messages.isEmpty && floor(contentSize.width) != measuredWidth { prepare(reuse: false) }
    }

    func stop() {
        work?.cancel()
        onPosition = nil
        copied = nil
    }

    @objc private func scrolled() {
        guard !restoring, !rows.isEmpty else { return }
        let away = table.bounds.height - contentView.bounds.maxY > 22
        guard away != reading else { return }
        reading = away
        DispatchQueue.main.async { [weak self] in
            guard let self, self.reading == away else { return }
            self.onPosition?(away)
        }
    }

    private func scrollToEnd() {
        guard !rows.isEmpty else { return }
        contentView.scroll(to: NSPoint(x: 0, y: max(0, table.bounds.height - contentSize.height)))
        reflectScrolledClipView(contentView)
        scrolled()
    }

    private func prepare(reuse: Bool) {
        let width = floor(contentSize.width)
        guard width > 60 else { return }
        work?.cancel()
        let old = reuse && renderedWidth == width ? rows : []
        measuredWidth = width
        let items = messages
        work = Task.detached(priority: .userInitiated) { [weak self] in
            let cache = Dictionary(grouping: old, by: { $0.message.id })
            var ready: [TranscriptRow] = []
            ready.reserveCapacity(items.count)
            // Keep time to the first screen short, then double the batch.
            // Copying every prefix at a fixed interval is quadratic on long histories.
            var nextUpdate = 5
            for (index, message) in items.reversed().enumerated() {
                guard !Task.isCancelled else { return }
                if let hit = cache[message.id], hit.first?.message == message {
                    ready.append(contentsOf: hit.reversed())
                } else {
                    let parts = autoreleasepool { TranscriptRow.measure(message, width: width) }
                    ready.append(contentsOf: parts.reversed())
                }
                // Present the newest screen first. Backfill long histories without
                // making the user wait for the first message in the archive.
                if old.isEmpty && index + 1 == nextUpdate && nextUpdate < items.count {
                    await self?.present(Array(ready.reversed()), partial: true)
                    nextUpdate = max(80, nextUpdate * 2)
                }
            }
            await self?.present(Array(ready.reversed()), partial: false)
        }
    }

    private func present(_ next: [TranscriptRow], partial: Bool) {
        guard !Task.isCancelled, !partial || next.count > rows.count else { return }
        let y = contentView.bounds.minY
        let first = table.row(at: CGPoint(x: 1, y: max(0, y)))
        let anchor = reading && rows.indices.contains(first) ? rows[first] : nil
        let offset = anchor == nil ? 0 : y - table.rect(ofRow: first).minY
        let count = rows.count
        // At the history limit an incoming reply also evicts rows at the top.
        // Preserve the existing AppKit cells (including the text selection).
        let dropped = next.first.flatMap { head in rows.firstIndex { $0.text === head.text } } ?? count
        let retained = count - dropped
        let incremental = retained > 0 && retained <= next.count &&
            zip(rows.dropFirst(dropped), next).allSatisfy { $0.text === $1.text && $0.message.id == $1.message.id }
        var selection: (row: TranscriptRow, range: NSRange)?
        if !incremental || dropped > 0 {
            table.enumerateAvailableRowViews { view, index in
                guard self.rows.indices.contains(index), let cell = view.view(atColumn: 0) as? MessageCell,
                      cell.selection.length > 0 else { return }
                selection = (self.rows[index], cell.selection)
            }
        }
        restoring = true
        renderedWidth = measuredWidth
        rows = next
        if incremental {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                table.beginUpdates()
                if dropped > 0 { table.removeRows(at: IndexSet(integersIn: 0..<dropped), withAnimation: []) }
                if next.count > retained { table.insertRows(at: IndexSet(integersIn: retained..<next.count), withAnimation: []) }
                table.endUpdates()
            }
        } else {
            table.reloadData()
        }
        table.layoutSubtreeIfNeeded()
        if incremental && dropped == 0 && reading {
            contentView.scroll(to: CGPoint(x: 0, y: y))
            reflectScrolledClipView(contentView)
        } else if let anchor {
            let row = next.lastIndex { $0.message.id == anchor.message.id && $0.start <= anchor.start } ?? 0
            let rect = table.rect(ofRow: row)
            contentView.scroll(to: CGPoint(x: 0, y: rect.minY + min(rect.height - 1, offset)))
            reflectScrolledClipView(contentView)
        } else {
            scrollToEnd()
        }
        restoring = false
        scrolled()
        if let selection, let index = rows.firstIndex(where: {
            $0.start == selection.row.start && $0.message == selection.row.message && $0.text.isEqual(to: selection.row.text)
        }), let cell = table.view(atColumn: 0, row: index, makeIfNecessary: true) as? MessageCell {
            cell.selection = selection.range
        }
        // AppKit can tile a legacy scroller synchronously on reload without a
        // layout callback. Reflow now, not on the next incoming message.
        if floor(contentSize.width) != measuredWidth { prepare(reuse: false) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { rows[row].height }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = column.identifier
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? MessageCell ?? MessageCell()
        cell.identifier = id
        cell.apply(rows[row], palette: palette, language: language, copied: copied)
        return cell
    }
}

private final class MessageCell: NSTableCellView {
    private let sender = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let body = NSTextView(usingTextLayoutManager: false)
    private let copyButton = NSButton()
    private let marker = NSView()
    private let line = NSView()
    private var content = ""
    var selection: NSRange {
        get { body.selectedRange() }
        set { body.setSelectedRange(newValue) }
    }
    private var copied: (() -> Void)?
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        sender.font = .systemFont(ofSize: 12, weight: .semibold)
        detail.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        detail.alignment = .right
        detail.lineBreakMode = .byTruncatingHead
        body.layoutManager?.backgroundLayoutEnabled = false
        body.layoutManager?.allowsNonContiguousLayout = true
        body.wantsLayer = true
        body.layerContentsRedrawPolicy = .onSetNeedsDisplay
        body.isEditable = false
        body.isSelectable = true
        body.drawsBackground = false
        body.isVerticallyResizable = false
        body.textContainerInset = .zero
        body.textContainer?.lineFragmentPadding = 0
        body.textContainer?.widthTracksTextView = true
        body.textContainer?.heightTracksTextView = false
        copyButton.isBordered = false
        copyButton.title = ""
        copyButton.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        copyButton.target = self
        copyButton.action = #selector(copyText)
        copyButton.controlSize = .small
        marker.wantsLayer = true
        marker.layer?.cornerRadius = 3.5
        line.wantsLayer = true
        for item in [sender, detail, body, copyButton, marker, line] { addSubview(item) }
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let edge = TranscriptRow.inset
        let top: CGFloat = sender.isHidden ? 0 : TranscriptRow.bodyTop
        let width = max(0, bounds.width - 2 * edge)
        marker.frame = CGRect(x: edge, y: 19, width: 7, height: 7)
        sender.sizeToFit()
        sender.setFrameOrigin(CGPoint(x: edge + 12, y: 14))
        detail.frame = CGRect(x: sender.frame.maxX + 4, y: 15, width: max(0, edge + width - sender.frame.maxX - 27), height: 16)
        copyButton.frame = CGRect(x: edge + width - 19, y: 12, width: 20, height: 20)
        body.frame = CGRect(x: edge, y: top, width: width, height: max(0, bounds.height - top - (line.isHidden ? 0 : 8)))
        line.frame = CGRect(x: edge, y: bounds.height - 1, width: width, height: 1)
    }

    func apply(_ row: TranscriptRow, palette: GravdexPalette, language: AppLanguage, copied: (() -> Void)?) {
        body.textStorage?.setAttributedString(row.text)
        body.setSelectedRange(NSRange(location: 0, length: 0))
        content = row.message.content
        self.copied = copied
        for item in [marker, sender, copyButton, detail] { item.isHidden = row.start != 0 }
        line.isHidden = !row.last
        restyle(row, palette: palette, language: language)
        needsLayout = true
    }

    func restyle(_ row: TranscriptRow, palette: GravdexPalette, language: AppLanguage,
                 themeChanged: Bool = true, languageChanged: Bool = true) {
        let msg = row.message
        let direct = msg.direction == "user_to_codex", reply = msg.direction == "codex_to_agy"
        if themeChanged {
            body.textColor = NSColor(palette.text)
            if row.last { line.layer?.backgroundColor = NSColor(palette.border).cgColor }
            if row.start == 0 {
                let tint = NSColor(direct ? palette.purple : (reply ? palette.ok : palette.accent))
                sender.textColor = tint
                marker.layer?.backgroundColor = tint.cgColor
                detail.textColor = NSColor(msg.status == "failed" ? palette.err : (msg.status == "needs_input" ? palette.warn : palette.subtle))
                copyButton.contentTintColor = NSColor(palette.muted)
            }
        }
        guard languageChanged, row.start == 0 else { return }
        func t(_ zh: String, _ en: String) -> String { GravdexL10n.text(zh, en, lang: language) }
        let label = direct ? t("你 → Codex", "You → Codex") : (reply ? "Codex" : "Antigravity")
        if sender.stringValue != label {
            sender.stringValue = label
            needsLayout = true
        }
        var metadata: [String] = []
        if msg.status == "needs_input" { metadata.append(t("待确认", "Needs input")) }
        if msg.status == "failed" { metadata.append(t("失败", "Failed")) }
        if let files = msg.changed_files_count, files > 0 { metadata.append(t("\(files) 个文件", "\(files) files")) }
        if let ms = msg.duration_ms, ms > 0 { metadata.append(GravdexFmt.duration(ms)) }
        metadata.append(GravdexFmt.clockTime(msg.ts))
        let value = metadata.joined(separator: "  ·  ")
        if detail.stringValue != value {
            detail.stringValue = value
            detail.toolTip = value
        }
        let title = t("复制消息", "Copy message")
        copyButton.toolTip = title
        copyButton.setAccessibilityLabel(title)
    }

    @objc private func copyText() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(content, forType: .string)
        copied?()
    }
}
