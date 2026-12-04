import AppKit
import PuggleDBKit

/// A small borderless panel that floats over a window without taking the keyboard from the editor under it: the
/// completion list and the argument hint.
@MainActor
private func makeAssistPanel() -> (NSPanel, NSVisualEffectView) {
    let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 100), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: true)
    panel.hasShadow = true
    panel.backgroundColor = .clear
    panel.isOpaque = false
    panel.isReleasedWhenClosed = false
    panel.hidesOnDeactivate = true
    let effect = NSVisualEffectView()
    effect.material = .popover
    effect.state = .active
    effect.wantsLayer = true
    effect.layer?.cornerRadius = 7
    effect.layer?.masksToBounds = true
    effect.layer?.borderWidth = 0.5
    effect.layer?.borderColor = NSColor.separatorColor.cgColor
    panel.contentView = effect
    return (panel, effect)
}

/// Puts a panel over its window, as a child window, so it moves with it.
@MainActor
private func present(_ panel: NSPanel, frame: NSRect, over window: NSWindow) {
    panel.setFrame(frame, display: true)
    if panel.parent !== window {
        panel.parent?.removeChildWindow(panel)
        window.addChildWindow(panel, ordered: .above)
    }
    panel.orderFront(nil)
}

/// Where a panel of a size fits beside a caret's line (screen coordinates): below it, else above it, kept on the screen.
@MainActor
private func placement(for size: NSSize, near line: NSRect, preferAbove: Bool, on screen: NSScreen?) -> NSRect {
    let visible = screen?.visibleFrame ?? NSRect(x: -10_000, y: -10_000, width: 20_000, height: 20_000)
    var origin = NSPoint(x: line.minX, y: preferAbove ? line.maxY + 4 : line.minY - size.height - 2)
    if !preferAbove, origin.y < visible.minY { origin.y = line.maxY + 4 }
    if preferAbove, origin.y + size.height > visible.maxY { origin.y = line.minY - size.height - 2 }
    origin.x = min(max(origin.x, visible.minX + 4), visible.maxX - size.width - 4)
    return NSRect(origin: origin, size: size)
}

// MARK: Completions

/// The completions for the word at the caret, under it: each with what it is, its syntax, and the chosen one's summary
/// beneath the list. The editor keeps the keyboard: it sends ↑, ↓, Return, Tab and Esc here while the list shows.
@MainActor
final class RedisCompletionList: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private let panel: NSPanel
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let summary = NSTextField(wrappingLabelWithString: "")
    private(set) var items: [RedisCompletionItem] = []
    /// Called with the completion clicked, or chosen with Return or Tab.
    var onChoose: ((RedisCompletionItem) -> Void)?

    static let rowHeight: CGFloat = 22
    static let width: CGFloat = 470

    override init() {
        let (panel, effect) = makeAssistPanel()
        self.panel = panel
        super.init()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("item"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.rowHeight = Self.rowHeight
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        table.refusesFirstResponder = true
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)
        table.setAccessibilityLabel("Completions")
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        summary.font = .systemFont(ofSize: 11)
        summary.textColor = .secondaryLabelColor
        summary.maximumNumberOfLines = 3
        summary.lineBreakMode = .byTruncatingTail
        for view in [scroll, summary] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            effect.addSubview(view)
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: effect.topAnchor, constant: 3),
            scroll.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: summary.topAnchor, constant: -5),
            summary.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 10),
            summary.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -10),
            summary.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -6),
            summary.heightAnchor.constraint(equalToConstant: 40),
        ])
    }

    var isVisible: Bool { panel.isVisible }

    var selectedItem: RedisCompletionItem? {
        items.indices.contains(table.selectedRow) ? items[table.selectedRow] : nil
    }

    /// Shows completions under a caret's line (in screen coordinates), the first one chosen.
    func show(_ items: [RedisCompletionItem], under line: NSRect, over window: NSWindow) {
        guard !items.isEmpty else { return hide() }
        self.items = items
        table.reloadData()
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        table.scrollRowToVisible(0)
        let rows = CGFloat(min(items.count, 9))
        let size = NSSize(width: Self.width, height: rows * Self.rowHeight + 6 + 50)
        let frame = placement(for: size, near: NSRect(x: line.minX - 26, y: line.minY, width: line.width, height: line.height),
                              preferAbove: false, on: window.screen)
        present(panel, frame: frame, over: window)
        updateSummary()
    }

    func hide() {
        guard panel.isVisible || panel.parent != nil else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    /// Moves the choice up or down the list.
    func move(_ offset: Int) {
        guard !items.isEmpty else { return }
        let row = min(max((table.selectedRow < 0 ? 0 : table.selectedRow) + offset, 0), items.count - 1)
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    func chooseSelected() {
        guard let item = selectedItem else { return }
        onChoose?(item)
    }

    @objc private func clicked() {
        guard table.clickedRow >= 0 else { return }
        table.selectRowIndexes(IndexSet(integer: table.clickedRow), byExtendingSelection: false)
        chooseSelected()
    }

    private func updateSummary() {
        guard let item = selectedItem else { summary.stringValue = ""; return }
        var text = item.summary ?? ""
        if item.isDeprecated { text = (text.isEmpty ? "" : text + " ") + "It’s deprecated." }
        if text.isEmpty, let detail = item.detail { text = detail }
        summary.stringValue = text
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let view = (tableView.makeView(withIdentifier: RedisCompletionRow.identifier, owner: nil) as? RedisCompletionRow) ?? RedisCompletionRow()
        view.show(items[row])
        return view
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateSummary() }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        RedisCompletionRowView()
    }
}

/// A completion's row: chosen, it's filled with the accent color and its text turns white, whether or not the panel
/// has the keyboard (the editor keeps it).
private final class RedisCompletionRowView: NSTableRowView {
    override var isEmphasized: Bool {
        get { true }
        set {}
    }

    override func drawSelection(in dirtyRect: NSRect) {
        Theme.accentNS.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 1), xRadius: 4, yRadius: 4).fill()
    }
}

/// One completion: a letter for what it is (Command, Subcommand, Keyword, Key, Index, Field), its text, and its syntax.
private final class RedisCompletionRow: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("RedisCompletionRow")
    private let badge = NSTextField(labelWithString: "")
    private let label = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: RedisCompletionList.width, height: RedisCompletionList.rowHeight))
        identifier = Self.identifier
        badge.font = .systemFont(ofSize: 9.5, weight: .bold)
        badge.alignment = .center
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 3
        label.font = Theme.codeFont(12)
        label.lineBreakMode = .byTruncatingTail
        detail.font = Theme.codeFont(10.5)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        for view in [badge, label, detail] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            badge.widthAnchor.constraint(equalToConstant: 15),
            badge.heightAnchor.constraint(equalToConstant: 14),
            label.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 7),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            detail.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 10),
            detail.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            detail.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private var item: RedisCompletionItem?

    /// On the accent color of a chosen row, the text turns white.
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { if let item { show(item) } }
    }

    func show(_ item: RedisCompletionItem) {
        self.item = item
        let emphasized = backgroundStyle == .emphasized
        let (letter, color): (String, NSColor) = switch item.kind {
        case .command: ("C", Theme.accentFillNS)
        case .subcommand: ("S", Theme.accentFillNS)
        case .keyword: ("K", Theme.keyNS)
        case .key: ("k", Theme.stringNS)
        case .index: ("I", Theme.objectIdNS)
        case .field: ("F", Theme.numberNS)
        }
        badge.stringValue = letter
        badge.textColor = Theme.onAccentNS
        badge.layer?.backgroundColor = color.cgColor
        let textColor: NSColor = emphasized ? .white : item.isDeprecated ? .secondaryLabelColor : .labelColor
        var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: textColor, .font: Theme.codeFont(12)]
        if item.isDeprecated { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        label.attributedStringValue = NSAttributedString(string: item.label, attributes: attributes)
        detail.stringValue = item.detail ?? ""
        detail.textColor = emphasized ? NSColor.white.withAlphaComponent(0.8) : .secondaryLabelColor
        setAccessibilityLabel(item.label + (item.detail.map { ", " + $0 } ?? ""))
    }
}

// MARK: Argument hints

/// The syntax of the command being typed, above its line, with the argument the caret is at in bold and the accent
/// color, and the command's summary under it.
@MainActor
final class RedisSignatureHint {
    private let panel: NSPanel
    private let label = NSTextField(wrappingLabelWithString: "")
    /// The hint showing, to skip redrawing the same one.
    private var shown: RedisSignatureHelp?

    init() {
        let (panel, effect) = makeAssistPanel()
        self.panel = panel
        label.translatesAutoresizingMaskIntoConstraints = false
        label.maximumNumberOfLines = 5
        effect.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: effect.topAnchor, constant: 6),
            label.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -10),
            label.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -6),
        ])
    }

    var isVisible: Bool { panel.isVisible }

    /// The hint's text: the syntax, the current argument highlighted, then the summary.
    static func text(for help: RedisSignatureHelp) -> NSAttributedString {
        let text = NSMutableAttributedString(string: help.syntax, attributes: [.font: Theme.codeFont(11.5), .foregroundColor: NSColor.labelColor])
        if let active = help.activeRange, NSMaxRange(active) <= text.length {
            text.addAttributes([.font: Theme.codeFont(11.5, .bold), .foregroundColor: Theme.accentTextNS], range: active)
        }
        if !help.summary.isEmpty {
            text.append(NSAttributedString(string: "\n" + help.summary, attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
        }
        return text
    }

    /// Shows a hint above a caret's line (in screen coordinates).
    func show(_ help: RedisSignatureHelp, above line: NSRect, over window: NSWindow) {
        if help != shown {
            shown = help
            label.attributedStringValue = Self.text(for: help)
        }
        let width = min(max(label.attributedStringValue.size().width + 24, 220), 620)
        label.preferredMaxLayoutWidth = width - 20
        let height = label.attributedStringValue.boundingRect(with: NSSize(width: width - 20, height: 400),
                                                              options: [.usesLineFragmentOrigin, .usesFontLeading]).height + 14
        let frame = placement(for: NSSize(width: width, height: ceil(height)), near: line, preferAbove: true, on: window.screen)
        present(panel, frame: frame, over: window)
    }

    func hide() {
        shown = nil
        guard panel.isVisible || panel.parent != nil else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }
}
