import AppKit
import PuggleDBKit
import SwiftUI

// MARK: Numbers

/// How the Redis tools write their numbers: memory in the units memory is counted in (1 KB is 1,024 bytes), counts with
/// their digits grouped, short counts where room is tight ("12.4K"), rates, durations and times.
enum RedisToolFormat {
    /// "1.2 MB", counted as memory is.
    static func bytes(_ value: Int64) -> String {
        value == 0 ? "0 bytes" : ByteCountFormatter.string(fromByteCount: value, countStyle: .memory)
    }

    static func bytes(_ value: Double) -> String { bytes(Int64(value.rounded())) }

    /// "12,345".
    static func count(_ value: Int64) -> String { value.formatted(.number.grouping(.automatic)) }

    static func count(_ value: Int) -> String { count(Int64(value)) }

    /// "312", "12.4K", "3.1M": for the overview and other tight places.
    static func compact(_ value: Double) -> String {
        guard abs(value) >= 1_000 else {
            return value.rounded() == value ? Int64(value).formatted() : value.formatted(.number.precision(.fractionLength(0...1)))
        }
        return value.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)))
    }

    /// Commands per second: a decimal under 10, whole numbers above.
    static func rate(_ value: Double) -> String {
        value < 10 ? value.formatted(.number.precision(.fractionLength(0...1))) : Int64(value.rounded()).formatted()
    }

    /// Network traffic, which INFO reports in kilobits per second: "12.3 kb/s", "1.4 Mb/s".
    static func kilobits(_ value: Double) -> String {
        if value >= 1_000 { return (value / 1_000).formatted(.number.precision(.fractionLength(0...1))) + " Mb/s" }
        return value.formatted(.number.precision(.fractionLength(value < 10 ? 0...2 : 0...1))) + " kb/s"
    }

    /// Traffic in and out with one unit: "66.9 / 133.8 kb/s", "1.2 / 3.4 Mb/s".
    static func kilobits(in input: Double, out output: Double) -> String {
        let mega = max(input, output) >= 1_000
        func number(_ value: Double) -> String {
            let shown = mega ? value / 1_000 : value
            return shown.formatted(.number.precision(.fractionLength(shown < 10 ? 0...2 : 0...1)))
        }
        return number(input) + " / " + number(output) + (mega ? " Mb/s" : " kb/s")
    }

    /// "3.2%", "48%", "120%".
    static func percent(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(value < 10 ? 0...1 : 0...0))) + "%"
    }

    /// "3d 4h", "12m 5s", "now" under a second.
    static func duration(seconds: Int64) -> String {
        guard seconds > 0 else { return "0s" }
        return Duration.seconds(seconds).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2))
    }

    /// A slow log duration in a unit: "12.5 ms", "12,500 µs".
    static func duration(microseconds: Int64, unit: RedisSlowLogUnit) -> String {
        switch unit {
        case .milliseconds:
            let value = Double(microseconds) / 1000
            return value.formatted(.number.precision(.fractionLength(0...3)).grouping(.automatic)) + " ms"
        case .microseconds:
            return count(microseconds) + " µs"
        }
    }

    /// A key's time to live: "No expiry", "3h 20m", "Gone".
    static func ttl(_ ttl: RedisTTL) -> String {
        switch ttl {
        case .persistent: "No expiry"
        case .missing: "Gone"
        case .expires(let milliseconds): duration(seconds: max(1, (milliseconds + 999) / 1000))
        }
    }

    /// The prefix PuggleDB's own connections' names start with, as the client names them (`CLIENT SETNAME` takes
    /// printable characters without spaces): the connection's client name, or "PuggleDB".
    static func clientNamePrefix(_ profile: RedisProfile) -> String {
        let trimmed = (profile.clientName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "PuggleDB" }
        return String(trimmed.unicodeScalars.map { (0x21...0x7E).contains($0.value) ? Character($0) : "-" })
    }

    /// What the names of PuggleDB's own connections start with, ignoring case: the connection's client name (its shared
    /// connections', and the tools'), and "puggledb" (the Workbench's and the CLI's).
    static func ownClientPrefixes(_ profile: RedisProfile) -> [String] {
        let name = clientNamePrefix(profile)
        return name.lowercased() == "puggledb" ? [name] : [name, "puggledb"]
    }

    /// Text for bytes that may not be text: UTF-8 as it is, else every byte in hex.
    static func text(_ data: Data, hex: Bool) -> String {
        if !hex, let text = String(data: data, encoding: .utf8) { return text }
        return data.map { String(format: "%02x", $0) }.joined(separator: " ")
    }
}

extension AppSettings {
    /// Changes whenever the way Redis timestamps are written does (the format, or UTC or this Mac's time zone): part of
    /// the ID of a table column that shows them, so the column is drawn again.
    var redisTimestampStyle: String { redisTimestampFormat.rawValue + "-" + dateDisplay.rawValue }

    /// How wide a column of timestamps written this way needs to be, in the tables' own font.
    var redisTimestampWidth: CGFloat {
        switch redisTimestampFormat {
        case .system: 178
        case .iso: 160
        case .timeFirst: 140
        case .dayFirst: 132
        }
    }
}

// MARK: Colors

/// The colors the tools' charts give key types: each type keeps its color in every chart and report, in a fixed order
/// (Redis's own types, then JSON and time series); the rest share a gray, as "Other types". The eight colors keep apart
/// for color-blind readers next to each other in this order, so charts lay types out in it, not by size.
enum RedisChartColors {
    /// The eight series colors, light and dark.
    static let series: [Color] = [
        Theme.dynamic(light: 0x2A78D6, dark: 0x3987E5), Theme.dynamic(light: 0xEB6834, dark: 0xD95926),
        Theme.dynamic(light: 0x1BAF7A, dark: 0x199E70), Theme.dynamic(light: 0xEDA100, dark: 0xC98500),
        Theme.dynamic(light: 0xE87BA4, dark: 0xD55181), Theme.dynamic(light: 0x008300, dark: 0x0CA30C),
        Theme.dynamic(light: 0x6250D6, dark: 0x9085E9), Theme.dynamic(light: 0xE34948, dark: 0xE66767),
    ]
    /// Every type without a color of its own.
    static let other = Theme.dynamic(light: 0x9AA0A7, dark: 0x6F757C)

    /// The types with colors of their own, in chart order.
    static let order: [RedisKeyType] = [.string, .hash, .list, .set, .sortedSet, .stream, .json, .timeSeries]

    static func color(for type: RedisKeyType) -> Color {
        order.firstIndex(of: type).map { series[$0] } ?? other
    }

    /// Where a type goes in a chart: in `order`, the rest after them.
    static func rank(_ type: RedisKeyType) -> Int {
        order.firstIndex(of: type) ?? order.count
    }

    /// Whether a type is drawn as one of "Other types".
    static func isOther(_ type: RedisKeyType) -> Bool { !order.contains(type) }
}

/// A key type as a small colored capsule: its color's dot and its name.
struct RedisTypeBadge: View {
    let type: RedisKeyType

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(RedisChartColors.color(for: type)).frame(width: 7, height: 7)
            Text(type.displayName).font(.db(11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

/// Round values for a chart's axis, so its labels read cleanly: bytes in the unit the largest value needs (0, 2 KB,
/// 4 KB, 6 KB), counts in steps of 1, 2, 2.5 or 5 times a power of ten.
enum RedisChartAxis {
    /// Ticks from 0 to at least `maximum`, about `count` steps apart, for bytes: whole numbers of the unit (1, 2 or 5
    /// times a power of ten of it), so no label is rounded.
    static func byteTicks(upTo maximum: Double, count: Int = 4) -> [Double] {
        var unit = 1.0
        while maximum / unit >= 1024 { unit *= 1024 }
        return ticks(upTo: maximum, step: max(niceStep(maximum / unit / Double(count), allowsHalves: false), 1) * unit)
    }

    /// Ticks from 0 to at least `maximum`, about `count` steps apart, for counts and rates.
    static func countTicks(upTo maximum: Double, count: Int = 4) -> [Double] {
        ticks(upTo: maximum, step: niceStep(maximum / Double(count)))
    }

    /// A byte axis label: "0", "2 KB", "1.5 MB".
    static func bytes(_ value: Double) -> String {
        value == 0 ? "0" : RedisToolFormat.bytes(value)
    }

    private static func ticks(upTo maximum: Double, step: Double) -> [Double] {
        guard maximum > 0, step > 0, step.isFinite else { return [0, 1] }
        var ticks: [Double] = [0]
        while let last = ticks.last, last < maximum, ticks.count < 50 { ticks.append(last + step) }
        return ticks
    }

    /// 1, 2, 2.5 (unless not wanted) or 5 times a power of ten, the nearest at or above `raw`.
    static func niceStep(_ raw: Double, allowsHalves: Bool = true) -> Double {
        guard raw > 0, raw.isFinite else { return 1 }
        let magnitude = pow(10, floor(log10(raw)))
        let fraction = raw / magnitude
        let nice: Double = fraction <= 1 ? 1 : fraction <= 2 ? 2 : allowsHalves && fraction <= 2.5 ? 2.5 : fraction <= 5 ? 5 : 10
        return nice * magnitude
    }
}

// MARK: Polling

/// Whether a window is on screen: polls wait while it's minimized, behind other windows or on another Space, and carry
/// on once it shows. Automated runs (screenshots and self-tests, perhaps on a locked screen) always count as on screen.
enum RedisWindowVisibility {
    static func isVisible(_ window: NSWindow?) -> Bool {
        #if DEBUG
        if DebugLaunchOptions.isAutomated { return true }
        #endif
        guard let window else { return true }
        return window.occlusionState.contains(.visible)
    }
}

/// The refresh intervals the tools offer, in seconds.
enum RedisRefreshInterval {
    static let choices: [TimeInterval] = [1, 2, 5, 10, 30]

    /// "Every 5 Seconds", "Every Second".
    static func title(_ seconds: TimeInterval) -> String {
        seconds == 1 ? "Every Second" : "Every \(Int(seconds)) Seconds"
    }

    /// "5 s", for a picker.
    static func short(_ seconds: TimeInterval) -> String { "\(Int(seconds)) s" }
}

/// Runs something again and again at an interval while it's on: a tool's auto-refresh. A round is skipped while its
/// window is hidden.
final class RedisRepeater {
    private var task: Task<Void, Never>?

    var isRunning: Bool { task != nil }

    /// Starts over: `body` runs after `interval`, then every `interval` (read each round, so a change takes at once).
    func start(interval: @escaping () -> TimeInterval, window: @escaping () -> NSWindow?, _ body: @escaping () async -> Void) {
        task?.cancel()
        task = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval()))
                guard !Task.isCancelled else { return }
                if RedisWindowVisibility.isVisible(window()) { await body() }
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }
}

// MARK: Confirming

extension RedisTabModel {
    /// The Redis window the tab is in.
    var windowController: RedisWindowController? { hostWindow?.windowController as? RedisWindowController }

    /// Asks before a change as the connection's environment wants (`RedisWindowController.confirm`).
    func confirmChange(_ risk: RedisChangeRisk, title: String, message: String, action: String) async -> Bool {
        if let controller = windowController {
            return await controller.confirm(risk, on: connection, title: title, message: message, action: action)
        }
        return await ask(title, message, action: action, destructive: risk != .edit, over: hostWindow)
    }
}

/// What went wrong, as a sentence for a notice: the server's own words for its errors, PuggleDB's for the rest.
enum RedisToolError {
    static func message(_ error: any Error) -> String {
        if let error = error as? RedisError { return error.message }
        return OpenConnection.message(error)
    }
}

// MARK: Sections

/// A titled card in a tool's report: a heading with its controls on the right, and what it shows below.
struct RedisReportCard<Accessory: View, Content: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder var accessory: () -> Accessory
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Text(title).font(.db(13, .semibold)).foregroundStyle(Theme.textPrimary).fixedSize()
                if let subtitle {
                    Text(subtitle).font(.db(11)).foregroundStyle(Theme.textTertiary).lineLimit(1).layoutPriority(-1)
                }
                Spacer(minLength: 8)
                accessory().fixedSize()
            }
            content()
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.divider))
    }
}

extension RedisReportCard where Accessory == EmptyView {
    init(title: String, subtitle: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, subtitle: subtitle, accessory: { EmptyView() }, content: content)
    }
}

/// A headline number: a label, the value and a line of detail.
struct RedisStatTile: View {
    let label: String
    let value: String
    var detail: String?
    var symbol: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                if let symbol {
                    Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(Theme.accent).accessibilityHidden(true)
                }
                Text(label).font(.db(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            Text(value).font(.db(20, .semibold)).foregroundStyle(Theme.textPrimary).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
            Text(detail ?? " ").font(.db(11)).foregroundStyle(Theme.textTertiary).lineLimit(1).truncationMode(.tail).help(detail ?? "")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.divider))
        .accessibilityElement(children: .combine)
    }
}

/// A switch for scaling a report section's numbers up from the sample to the whole database, shown with "~".
struct RedisExtrapolationToggle: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle("Estimate All Keys", isOn: $isOn)
            .toggleStyle(.switch)
            .controlSize(.mini)
            .font(.db(11))
            .help("Scale the sample’s numbers up to every key in the database; estimates start with “~”.")
    }
}

// MARK: A table for streams of rows

/// A column of a `RedisRowTable`.
struct RedisRowTableColumn<Row> {
    let id: String
    let title: String
    var width: CGFloat
    var minWidth: CGFloat = 40
    var isMonospaced = false
    var isNumeric = false
    let text: (Row) -> String
    var color: ((Row) -> NSColor)?
    var tooltip: ((Row) -> String)?
    /// Sorts by the column when its header is clicked; nil leaves it unsortable.
    var ascending: ((Row, Row) -> Bool)?
}

/// A command of a `RedisRowTable`'s context menu, for the rows selected (or the row clicked).
struct RedisRowTableAction<Row> {
    let title: String
    var isEnabled: ([Row]) -> Bool = { !$0.isEmpty }
    let perform: ([Row]) -> Void
}

/// A table for rows that come in numbers or keep arriving: the Profiler's lines, Pub/Sub's messages, the slow log and
/// the client list. Columns sort from their headers where they can; selected rows copy with ⌘C or the context menu,
/// which can have commands of its own. A table that `sticksToBottom` keeps to its last row while scrolled to the bottom,
/// and stays where it is once scrolled up (or sorted by a column).
struct RedisRowTable<Row: Identifiable>: NSViewRepresentable {
    let rows: [Row]
    let columns: [RedisRowTableColumn<Row>]
    /// Changes whenever the rows do, so the table reloads only then.
    let revision: Int
    /// A row as a line of text, for copying.
    let copyText: (Row) -> String
    var rowHeight: CGFloat = 18
    var sticksToBottom = true
    var accessibilityLabel: String
    var actions: [RedisRowTableAction<Row>] = []
    var doubleClick: ((Row) -> Void)?
    /// Told the selected rows' IDs whenever the selection changes.
    var onSelect: ((Set<Row.ID>) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let table = RedisRowTableView()
        table.usesAlternatingRowBackgroundColors = true
        table.style = .plain
        table.rowHeight = rowHeight
        table.intercellSpacing = NSSize(width: 8, height: 0)
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked(_:))
        table.setAccessibilityLabel(accessibilityLabel)
        table.copyRows = { [weak coordinator = context.coordinator] in coordinator?.copySelection() }
        let menu = NSMenu()
        menu.delegate = context.coordinator
        table.menu = menu
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.clipsToBounds = true
        context.coordinator.table = table
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard let table = coordinator.table else { return }
        let ids = columns.map(\.id)
        if ids != coordinator.columnIDs {
            coordinator.columnIDs = ids
            for column in table.tableColumns { table.removeTableColumn(column) }
            for column in columns {
                let tableColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.id))
                tableColumn.title = column.title
                tableColumn.width = column.width
                tableColumn.minWidth = column.minWidth
                tableColumn.headerCell.alignment = column.isNumeric ? .right : .left
                if column.ascending != nil { tableColumn.sortDescriptorPrototype = NSSortDescriptor(key: column.id, ascending: true) }
                table.addTableColumn(tableColumn)
            }
            coordinator.revision = -1
        }
        guard revision != coordinator.revision else { return }
        coordinator.revision = revision
        let clip = scroll.contentView
        let wasAtBottom = clip.bounds.maxY >= table.frame.height - rowHeight
        coordinator.reload()
        if sticksToBottom, wasAtBottom, table.sortDescriptors.isEmpty, table.numberOfRows > 0 {
            table.scrollRowToVisible(table.numberOfRows - 1)
        }
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        var parent: RedisRowTable?
        weak var table: RedisRowTableView?
        var columnIDs: [String] = []
        var revision = -1
        private var shown: [Row] = []
        private var selected: Set<Row.ID> = []
        private var isReloading = false

        /// Shows the rows again (sorted as the headers say), keeping the selected ones selected.
        func reload() {
            guard let parent, let table else { return }
            if let descriptor = table.sortDescriptors.first, let key = descriptor.key,
               let column = parent.columns.first(where: { $0.id == key }), let ascending = column.ascending {
                shown = parent.rows.sorted { descriptor.ascending ? ascending($0, $1) : ascending($1, $0) }
            } else {
                shown = parent.rows
            }
            isReloading = true
            table.reloadData()
            if !selected.isEmpty {
                let indexes = IndexSet(shown.indices.filter { selected.contains(shown[$0].id) })
                table.selectRowIndexes(indexes, byExtendingSelection: false)
                if indexes.count != selected.count {
                    selected = Set(indexes.map { shown[$0].id })
                    parent.onSelect?(selected)
                }
            }
            isReloading = false
        }

        func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let parent, let tableColumn, row < shown.count,
                  let column = parent.columns.first(where: { $0.id == tableColumn.identifier.rawValue }) else { return nil }
            let identifier = NSUserInterfaceItemIdentifier("cell-" + column.id)
            let field = tableView.makeView(withIdentifier: identifier, owner: nil) as? NSTextField ?? {
                let field = NSTextField(labelWithString: "")
                field.identifier = identifier
                field.lineBreakMode = .byTruncatingTail
                field.cell?.truncatesLastVisibleLine = true
                return field
            }()
            let item = shown[row]
            field.stringValue = column.text(item)
            field.font = column.isMonospaced ? Theme.codeFont(11) : .systemFont(ofSize: 11.5)
            field.alignment = column.isNumeric ? .right : .left
            field.textColor = column.color?(item) ?? Theme.textPrimaryNS
            field.toolTip = column.tooltip?(item)
            return field
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            reload()
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isReloading, let table else { return }
            selected = Set(table.selectedRowIndexes.compactMap { $0 < shown.count ? shown[$0].id : nil })
            parent?.onSelect?(selected)
        }

        @objc func doubleClicked(_ sender: Any?) {
            guard let table, let parent, let doubleClick = parent.doubleClick, table.clickedRow >= 0, table.clickedRow < shown.count else { return }
            doubleClick(shown[table.clickedRow])
        }

        /// The rows a command acts on: the selected ones, or the one clicked for the context menu when it isn't selected.
        private var targetRows: [Row] {
            guard let table else { return [] }
            var indexes = table.selectedRowIndexes
            if table.clickedRow >= 0, !indexes.contains(table.clickedRow) { indexes = IndexSet(integer: table.clickedRow) }
            return indexes.compactMap { $0 < shown.count ? shown[$0] : nil }
        }

        /// Copies the rows a command acts on, one line each.
        @objc func copySelection() {
            guard let parent else { return }
            let lines = targetRows.map(parent.copyText)
            guard !lines.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            let rows = targetRows
            let copy = NSMenuItem(title: "Copy", action: rows.isEmpty ? nil : #selector(copySelection), keyEquivalent: "")
            copy.target = self
            menu.addItem(copy)
            guard let actions = parent?.actions, !actions.isEmpty else { return }
            menu.addItem(.separator())
            for (index, action) in actions.enumerated() {
                let item = NSMenuItem(title: action.title, action: action.isEnabled(rows) ? #selector(performAction(_:)) : nil, keyEquivalent: "")
                item.target = self
                item.tag = index
                menu.addItem(item)
            }
        }

        @objc func performAction(_ sender: NSMenuItem) {
            guard let actions = parent?.actions, actions.indices.contains(sender.tag) else { return }
            actions[sender.tag].perform(targetRows)
        }
    }
}

/// The stream table's table view: it copies its selected rows (Edit ▸ Copy, ⌘C).
final class RedisRowTableView: NSTableView {
    var copyRows: (() -> Void)?

    @objc func copy(_ sender: Any?) {
        copyRows?()
    }
}
