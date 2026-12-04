import AppKit
import PuggleDBKit

/// One row of a SQL window's explorer: a connection, a node of its tree, a row that says something (connecting, an
/// error with Retry, an empty folder), or, while searching, a connection's heading and the nodes found. Rows are kept by
/// key between reloads, so the outline keeps what's expanded and selected.
final class RelationalExplorerItem: NSObject {
    enum Kind {
        case connection(ConnectionProfile.ID)
        case node(ConnectionProfile.ID, RelationalExplorerNode)
        /// A row that says something: connecting, an error (with Retry when there's something to try again), nothing in
        /// a folder.
        case message(ConnectionProfile.ID, String, isError: Bool, retry: (() -> Void)?)
        /// A connection's heading over what the search found on it.
        case searchGroup(ConnectionProfile.ID)
        /// A node the search found.
        case result(ConnectionProfile.ID, RelationalExplorerNode)
    }

    let key: String
    var kind: Kind
    /// The node, or one above it, matched the connection's filter, so what's under it isn't filtered.
    var isUnfiltered = false

    init(key: String, kind: Kind) {
        self.key = key
        self.kind = kind
    }

    var connectionID: ConnectionProfile.ID {
        switch kind {
        case .connection(let id), .node(let id, _), .message(let id, _, _, _), .searchGroup(let id), .result(let id, _): id
        }
    }

    /// The node it shows (a tree node or a search result).
    var node: RelationalExplorerNode? {
        switch kind {
        case .node(_, let node), .result(_, let node): node
        default: nil
        }
    }

    /// What the window's commands act on when the row is selected; nil for rows that say something and headings.
    var selection: RelationalTreeSelection? {
        switch kind {
        case .connection(let id): .connection(id)
        case .node(let id, let node), .result(let id, let node): .node(id, node)
        case .message, .searchGroup: nil
        }
    }

    // MARK: Keys

    /// Parts of a key are joined by a character no name holds.
    private static let separator = "\u{1F}"

    static func connectionKey(_ id: ConnectionProfile.ID) -> String { "c" + separator + id.rawValue.uuidString }

    static func nodeKey(_ id: ConnectionProfile.ID, _ nodeID: String) -> String { "n" + separator + id.rawValue.uuidString + separator + nodeID }

    static func messageKey(under parent: String, _ what: String) -> String { "m" + separator + parent + separator + what }

    static func groupKey(_ id: ConnectionProfile.ID) -> String { "g" + separator + id.rawValue.uuidString }

    static func resultKey(_ id: ConnectionProfile.ID, _ nodeID: String) -> String { "r" + separator + id.rawValue.uuidString + separator + nodeID }
}

extension RelationalExplorerNode {
    /// A folder: it holds nodes by kind (Tables, Columns), rather than standing for something.
    var isFolder: Bool { target == nil && kind != RelationalExplorerKinds.database && kind != RelationalExplorerKinds.schema }

    /// It holds what the explorer's filter filters (a folder, a database, a schema), so it shows while what's under it
    /// hasn't been read, and once read, when something under it matches.
    var isContainer: Bool { isFolder || kind == RelationalExplorerKinds.database || kind == RelationalExplorerKinds.schema }

    /// Its rows can be opened in a table tab: a table or a view (or another table-like object with rows).
    var opensAsTable: Bool {
        guard let object, case .object(let ref, let objectKind)? = target, ref == object else { return false }
        return objectKind.hasRows && objectKind != .synonym
    }

    /// The SF Symbol for it, or a neutral one when the kind's symbol isn't one macOS has.
    var symbolImage: NSImage? {
        NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage(systemSymbolName: "circle.dashed", accessibilityDescription: nil)
    }
}

// MARK: The row's view

/// A row of the explorer, in the sidebar's style: an icon (a connection's color dot), the name, a lock for read-only
/// connections, a red shield for production ones (whose tabs' headers say “Production”), a funnel for a filtered
/// connection, badges ("Offline", "System-Versioned"), and the detail on the right
/// (a folder's count, a column's type, a table's rows) or a spinner while its children are read. Dimmed nodes (an
/// offline database, a disabled login) are drawn in a lighter color.
final class RelationalExplorerCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("RelationalExplorerCell")
    let icon = NSImageView()
    let dot = NSView()
    let label = NSTextField(labelWithString: "")
    let detail = NSTextField(labelWithString: "")
    let spinner = NSProgressIndicator()
    private let lock = NSImageView()
    private let shield = NSImageView()
    private let funnel = NSImageView()
    private let line = NSStackView()
    private var badgeViews: [RelationalExplorerBadgeView] = []

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.symbolConfiguration = .init(pointSize: 13, weight: .regular)
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 5
        dot.layer?.borderWidth = 0.5
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        lock.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "read-only")
        lock.symbolConfiguration = .init(pointSize: 10, weight: .regular)
        lock.contentTintColor = .secondaryLabelColor
        shield.image = NSImage(systemSymbolName: "exclamationmark.shield.fill", accessibilityDescription: "production")
        shield.symbolConfiguration = .init(pointSize: 10, weight: .regular)
        shield.contentTintColor = Theme.dangerNS
        funnel.image = NSImage(systemSymbolName: "line.3.horizontal.decrease.circle.fill", accessibilityDescription: "filtered")
        funnel.symbolConfiguration = .init(pointSize: 10, weight: .regular)
        funnel.contentTintColor = Theme.accentNS
        for view in [lock, shield, funnel] {
            view.setContentCompressionResistancePriority(.required, for: .horizontal)
            view.setContentHuggingPriority(.required, for: .horizontal)
        }
        line.orientation = .horizontal
        line.spacing = 4
        line.alignment = .centerY
        line.detachesHiddenViews = true
        line.translatesAutoresizingMaskIntoConstraints = false
        line.setHuggingPriority(.defaultHigh, for: .horizontal)
        for view in [label, lock, shield, funnel] as [NSView] { line.addArrangedSubview(view) }
        detail.translatesAutoresizingMaskIntoConstraints = false
        detail.textColor = .secondaryLabelColor
        detail.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        detail.alignment = .right
        detail.lineBreakMode = .byTruncatingTail
        detail.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        for view in [icon, dot, line, detail, spinner] { addSubview(view) }
        textField = label
        imageView = icon
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            dot.centerXAnchor.constraint(equalTo: icon.centerXAnchor),
            dot.centerYAnchor.constraint(equalTo: centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 10),
            dot.heightAnchor.constraint(equalToConstant: 10),
            line.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5),
            line.centerYAnchor.constraint(equalTo: centerYAnchor),
            detail.leadingAnchor.constraint(greaterThanOrEqualTo: line.trailingAnchor, constant: 6),
            detail.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            detail.centerYAnchor.constraint(equalTo: centerYAnchor),
            line.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            spinner.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Clears what the row showed before it was reused.
    private func reset() {
        dot.isHidden = true
        icon.isHidden = false
        icon.image = nil
        icon.contentTintColor = Theme.accentNS
        lock.isHidden = true
        shield.isHidden = true
        funnel.isHidden = true
        spinner.stopAnimation(nil)
        detail.stringValue = ""
        detail.isHidden = false
        label.textColor = .labelColor
        label.font = .systemFont(ofSize: NSFont.systemFontSize)
        toolTip = nil
        setBadges([])
    }

    /// Shows a connection: its color, its name, whether it's read-only or filtered, and a spinner while it connects or
    /// reads what's at its top.
    func showConnection(_ connection: RelationalOpenConnection?, name: String, isFiltered: Bool, isBusy: Bool) {
        reset()
        label.stringValue = name
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        icon.isHidden = true
        dot.isHidden = false
        dot.layer?.backgroundColor = Theme.connectionColorNS(connection?.color ?? .default).cgColor
        dot.layer?.borderColor = NSColor.separatorColor.cgColor
        lock.isHidden = connection?.isReadOnly != true
        shield.isHidden = connection?.isProduction != true
        funnel.isHidden = !isFiltered
        if isBusy { spinner.startAnimation(nil) }
        toolTip = connection?.serverDescription
        if connection?.isProduction == true { toolTip = (toolTip.map { $0 + "\n" } ?? "") + "Production: changes are confirmed before they’re made" }
        var spoken = name
        if connection?.isReadOnly == true { spoken += ", read-only" }
        if connection?.isProduction == true { spoken += ", production" }
        if isFiltered { spoken += ", filtered" }
        setAccessibilityLabel(spoken)
    }

    /// Shows a node: its symbol, title, badges, and its detail (or `count`, for a folder whose children are read), with
    /// a spinner while its children are read. `location` replaces the detail for a search result ("pugshop · Tables").
    func showNode(_ node: RelationalExplorerNode, count: String?, isLoading: Bool, location: String? = nil) {
        reset()
        label.stringValue = node.title
        icon.image = node.symbolImage
        if node.isFolder {
            icon.contentTintColor = .secondaryLabelColor
        } else if node.symbol == "key.fill" {
            icon.contentTintColor = Theme.objectIdNS
        }
        if node.isDimmed {
            label.textColor = .secondaryLabelColor
            icon.contentTintColor = .secondaryLabelColor
        }
        detail.stringValue = location ?? count ?? node.detail ?? ""
        if isLoading {
            detail.isHidden = true
            spinner.startAnimation(nil)
        }
        setBadges(Array(node.badges.prefix(2)))
        var tip = node.title
        if let detail = node.detail, !detail.isEmpty { tip += " " + detail }
        if !node.badges.isEmpty { tip += "\n" + node.badges.map(\.text).joined(separator: " · ") }
        if let location { tip += "\n" + location }
        toolTip = tip
        var spoken = node.title
        if let location { spoken += ", in " + location } else if let detail = count ?? node.detail, !detail.isEmpty { spoken += ", " + detail }
        for badge in node.badges { spoken += ", " + badge.text }
        if node.isDimmed, node.badges.isEmpty { spoken += ", unavailable" }
        setAccessibilityLabel(spoken)
    }

    /// Shows a row that says something: grayed, red with an icon for an error, with "Double-click to try again" when it
    /// can be tried again, and a spinner while something's going on ("Connecting…").
    func showMessage(_ text: String, isError: Bool, canRetry: Bool) {
        reset()
        label.stringValue = text + (canRetry ? " — Double-click to try again" : "")
        label.textColor = isError ? Theme.dangerNS : .secondaryLabelColor
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        icon.image = isError ? NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil) : nil
        icon.contentTintColor = Theme.dangerNS
        if text.hasSuffix("…") { spinner.startAnimation(nil) }
        toolTip = text
        setAccessibilityLabel(text)
    }

    /// Shows a search heading: the connection's name and how many nodes were found on it.
    func showGroup(_ name: String, color: ConnectionColor?, count: String) {
        reset()
        label.stringValue = name
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold)
        label.textColor = .secondaryLabelColor
        icon.isHidden = true
        dot.isHidden = false
        dot.layer?.backgroundColor = Theme.connectionColorNS(color ?? .default).cgColor
        dot.layer?.borderColor = NSColor.separatorColor.cgColor
        detail.stringValue = count
        setAccessibilityLabel("\(name), \(count)")
    }

    /// The badges shown, in order (for the self-test).
    var badgeTexts: [String] { badgeViews.map(\.badge.text) }

    /// Whether the connection's funnel (a filter is on) shows.
    var showsFilterFunnel: Bool { !funnel.isHidden }

    /// Whether the connection's shield (it's a production one) shows.
    var showsProductionShield: Bool { !shield.isHidden }

    /// Keeps the whole name in a cell `width` wide: the badges and the detail show when they fit beside it, the badges
    /// first (they say what state something is in); what doesn't fit is left out (the tooltip, the inspector and
    /// VoiceOver still say it).
    func fitDetail(within width: CGFloat) {
        for view in badgeViews { view.isHidden = false }
        let available = width - 25 - 4
        let name = label.intrinsicContentSize.width + (lock.isHidden ? 0 : 14) + (shield.isHidden ? 0 : 14) + (funnel.isHidden ? 0 : 14)
        let badges = badgeViews.reduce(0) { $0 + $1.fittingSize.width + line.spacing }
        let detailWidth = detail.stringValue.isEmpty || detail.isHidden ? 0 : detail.intrinsicContentSize.width + 6
        if name + badges + detailWidth <= available { return }
        if name + badges <= available {
            detail.isHidden = true
            return
        }
        for view in badgeViews { view.isHidden = true }
        if name + detailWidth > available { detail.isHidden = true }
    }

    private func setBadges(_ badges: [RelationalExplorerBadge]) {
        for view in badgeViews { view.removeFromSuperview() }
        badgeViews = badges.map { RelationalExplorerBadgeView(badge: $0) }
        for view in badgeViews { line.addArrangedSubview(view) }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        // The dot's colors are fixed when they're set: give them the new appearance's.
        effectiveAppearance.performAsCurrentDrawingAppearance {
            dot.layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }
}

/// A short label beside a node's name, in its style's color on a tint of it.
final class RelationalExplorerBadgeView: NSView {
    let badge: RelationalExplorerBadge
    private let text = NSTextField(labelWithString: "")

    init(badge: RelationalExplorerBadge) {
        self.badge = badge
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 7
        text.stringValue = badge.text
        text.font = .systemFont(ofSize: 10, weight: .medium)
        text.textColor = Self.color(badge.style)
        text.translatesAutoresizingMaskIntoConstraints = false
        addSubview(text)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .horizontal)
        text.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            text.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            text.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
        ])
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Self.color(badge.style).withAlphaComponent(0.14).cgColor
        }
    }

    /// Each style's color: gray, blue, orange, red, or the app's accent.
    static func color(_ style: RelationalExplorerBadge.Style) -> NSColor {
        switch style {
        case .neutral: .secondaryLabelColor
        case .info: Theme.dynamicNS(light: 0x1557B0, dark: 0x8CBDFF)
        case .warning: Theme.warningNS
        case .critical: Theme.dangerNS
        case .accent: Theme.accentTextNS
        }
    }
}
