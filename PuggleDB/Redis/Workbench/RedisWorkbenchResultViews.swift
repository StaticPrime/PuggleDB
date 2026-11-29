import AppKit
import PuggleDBKit
import SwiftUI

// MARK: Text

/// A result's text: monospaced, selectable, not wrapped (long lines scroll sideways), as tall as its lines up to a limit
/// (or filling a full-screen card), never taking the keyboard from the editor.
struct RedisResultText: NSViewRepresentable {
    let text: String
    var color: NSColor = Theme.textPrimaryNS

    static let lineHeight: CGFloat = 15.5

    /// The height its lines need, up to `limit`.
    static func height(of text: String, limit: CGFloat) -> CGFloat {
        var lines = 1
        for unit in text.utf8 where unit == 0x0A {
            lines += 1
            if CGFloat(lines) * lineHeight > limit { break }
        }
        return min(CGFloat(lines) * lineHeight + 14, limit)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.clipsToBounds = true
        guard let textView = scroll.documentView as? NSTextView else { return scroll }
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.font = Theme.codeFont(12)
        textView.textContainerInset = NSSize(width: 8, height: 6)
        textView.usesFindBar = true
        textView.isHorizontallyResizable = true
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.setAccessibilityLabel("Result")
        textView.textColor = color
        textView.string = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView else { return }
        if textView.string != text { textView.string = text }
        textView.textColor = color
    }
}

// MARK: Grid

/// A table of text: a header row (click a header to sort by it, again to reverse), rows that scroll both ways, each
/// cell's whole text in its tooltip, and Copy on a cell's context menu. For search results, an index's attributes and
/// the client list.
struct RedisResultGrid: View {
    let columns: [String]
    let rows: [[String?]]
    var limit: CGFloat = 300
    var fillsHeight = false
    @State private var sortColumn: Int?
    @State private var ascending = true

    private static let rowHeight: CGFloat = 22

    private var widths: [CGFloat] {
        columns.indices.map { column in
            let longest = rows.prefix(200).map { ($0.indices.contains(column) ? $0[column] : nil)?.count ?? 0 }.max() ?? 0
            return min(max(CGFloat(max(longest, columns[column].count)) * 7.4 + 18, 70), 320)
        }
    }

    private var sortedRows: [[String?]] {
        guard let column = sortColumn else { return rows }
        let values = rows.map { $0.indices.contains(column) ? $0[column] : nil }
        let numeric = values.allSatisfy { $0 == nil || Double($0!) != nil }
        let order = rows.indices.sorted { lhs, rhs in
            let left = values[lhs] ?? "", right = values[rhs] ?? ""
            let before: Bool = numeric ? (Double(left) ?? -.infinity) < (Double(right) ?? -.infinity)
                : left.localizedStandardCompare(right) == .orderedAscending
            let after: Bool = numeric ? (Double(right) ?? -.infinity) < (Double(left) ?? -.infinity)
                : right.localizedStandardCompare(left) == .orderedAscending
            return ascending ? before : after
        }
        return order.map { rows[$0] }
    }

    var body: some View {
        let widths = widths
        let height = min(CGFloat(rows.count + 1) * Self.rowHeight + 4, limit)
        ScrollView([.horizontal, .vertical]) {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                Section {
                    ForEach(Array(sortedRows.enumerated()), id: \.offset) { index, row in
                        HStack(spacing: 0) {
                            ForEach(columns.indices, id: \.self) { column in
                                cell(row.indices.contains(column) ? row[column] : nil, width: widths[column])
                            }
                        }
                        .background(index % 2 == 1 ? Theme.hover.opacity(0.5) : Color.clear)
                    }
                } header: {
                    HStack(spacing: 0) {
                        ForEach(columns.indices, id: \.self) { column in
                            Button {
                                if sortColumn == column { ascending.toggle() } else { sortColumn = column; ascending = true }
                            } label: {
                                HStack(spacing: 3) {
                                    Text(columns[column]).font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                                    if sortColumn == column {
                                        Image(systemName: ascending ? "chevron.up" : "chevron.down").font(.system(size: 8, weight: .bold))
                                            .foregroundStyle(Theme.textSecondary)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .frame(width: widths[column], height: Self.rowHeight, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Sort by \(columns[column])")
                        }
                    }
                    .background(Theme.bar)
                    .overlay(alignment: .bottom) { Rectangle().fill(Theme.divider).frame(height: 1) }
                }
            }
        }
        .frame(height: fillsHeight ? nil : height)
        .frame(maxHeight: fillsHeight ? .infinity : nil)
    }

    private func cell(_ value: String?, width: CGFloat) -> some View {
        Text(value.map { $0.count > 200 ? String($0.prefix(200)) + "…" : $0 } ?? "—")
            .font(.code(11.5))
            .foregroundStyle(value == nil ? Theme.textTertiary : Theme.textPrimary)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.horizontal, 8)
            .frame(width: width, height: Self.rowHeight, alignment: .leading)
            .help(value ?? "")
            .contextMenu {
                if let value {
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(value, forType: .string)
                    }
                }
            }
    }
}

/// A search's results as a grid, with how many matched (and an aggregation's open cursor) above it.
struct RedisSearchTableView: View {
    let table: RedisSearchTable
    var fillsHeight = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                if let total = table.total { Text(total == 1 ? "1 match" : "\(total.formatted()) matches") }
                Text(table.rows.count == 1 ? "1 row shown" : "\(table.rows.count.formatted()) rows shown")
                if let cursor = table.cursor, cursor != 0 { Text("Cursor \(cursor)").textSelection(.enabled) }
                Spacer()
            }
            .font(.db(11))
            .foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            if table.rows.isEmpty {
                Text("Nothing matched.").font(.db(12)).foregroundStyle(Theme.textTertiary).padding(10)
            } else {
                RedisResultGrid(columns: table.columns.map(\.title),
                                rows: table.rows.indices.map { row in table.columns.indices.map { table.text(row: row, column: $0) } },
                                fillsHeight: fillsHeight)
            }
        }
    }
}

/// `FT.INFO` as a table: what the index reads, its options, its attributes, and its counts.
struct RedisIndexInfoView: View {
    let info: RedisIndexInfo
    var fillsHeight = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let kind = info.definition.keyType == .json ? "JSON documents" : "hashes"
            let prefixes = info.definition.prefixes.map { "“\($0)”" }
            Text(prefixes.isEmpty ? "Indexes every key holding \(kind)." : "Indexes \(kind) whose names start with \(ListFormatter.localizedString(byJoining: prefixes)).")
                .font(.db(12))
                .foregroundStyle(Theme.textPrimary)
                .textSelection(.enabled)
            RedisResultGrid(columns: ["Identifier", "Attribute", "Type", "Sortable", "Not Indexed"],
                            rows: info.fields.map { field in
                                [field.identifier, field.alias ?? field.identifier, field.type.rawValue, field.isSortable ? "Yes" : "No",
                                 field.isNotIndexed ? "Yes" : "No"]
                            }, fillsHeight: fillsHeight)
            HStack(spacing: 6) {
                Text("\(info.documentCount.formatted()) documents")
                Text("·")
                Text("\(info.recordCount.formatted()) records")
                Text("·")
                Text("\(info.termCount.formatted()) terms")
                if info.isIndexing {
                    Text("·")
                    Text("Indexing, \(Int(info.percentIndexed * 100))% done")
                }
                if info.hasIndexingErrors {
                    Text("·")
                    Text("\(info.indexingFailures.formatted()) failures").foregroundStyle(Theme.danger)
                }
            }
            .font(.db(11))
            .foregroundStyle(Theme.textSecondary)
        }
        .padding(10)
    }
}

// MARK: Plans and profiles

/// `FT.EXPLAIN`'s plan as a tree: each step with what it does (a colored tag), its field and what it matches.
struct RedisPlanTreeView: View {
    let root: RedisSearchPlanNode
    var fillsHeight = false

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            VStack(alignment: .leading, spacing: 3) {
                RedisPlanNodeRows(node: root, depth: 0)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: fillsHeight ? nil : min(CGFloat(root.allNodes.count) * 21 + 22, 320))
        .frame(maxHeight: fillsHeight ? .infinity : nil)
    }
}

private struct RedisPlanNodeRows: View {
    let node: RedisSearchPlanNode
    let depth: Int

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            RedisTreeTag(text: node.kind.rawValue.uppercased(), color: Self.color(node.kind))
            if let field = node.field { Text("@" + field).font(.code(11.5, .semibold)).foregroundStyle(Theme.keyNS.swiftUI) }
            // A step with steps under it is named by its tag (and field); a leaf shows what it matches.
            if node.children.isEmpty {
                Text(node.detail ?? node.text).font(.code(11.5)).foregroundStyle(Theme.textPrimary).textSelection(.enabled)
            }
            if let attributes = node.attributes { Text(attributes).font(.code(10.5)).foregroundStyle(Theme.textTertiary) }
        }
        .padding(.leading, CGFloat(depth) * 18)
        ForEach(node.children) { child in
            RedisPlanNodeRows(node: child, depth: depth + 1)
        }
    }

    static func color(_ kind: RedisSearchPlanNode.Kind) -> Color {
        switch kind {
        case .intersect, .union, .not, .optional: Theme.groupAll
        case .tag: Theme.groupAny
        case .numeric, .geo, .geoShape: Color(nsColor: Theme.numberNS)
        case .vector: Color(nsColor: Theme.binaryNS)
        default: Color(nsColor: Theme.stringNS)
        }
    }
}

/// A small capsule naming what a step of a plan or profile is.
private struct RedisTreeTag: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.12)))
    }
}

/// `FT.PROFILE`: where each shard spent its time, its result processors in order, and its tree of iterators, each
/// with its time and how many times it was read.
struct RedisProfileView: View {
    let profile: RedisSearchProfile
    var fillsHeight = false

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(profile.shards.enumerated()), id: \.offset) { index, shard in
                    shardView(shard, title: profile.shards.count > 1 ? (shard.name.map { "Shard \($0)" } ?? "Shard \(index + 1)") : nil)
                }
                if let coordinator = profile.coordinator, coordinator.totalTime != nil || coordinator.iterators != nil || !coordinator.resultProcessors.isEmpty || !coordinator.parts.isEmpty {
                    shardView(coordinator, title: "Coordinator")
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: fillsHeight ? nil : min(estimatedHeight, 340))
        .frame(maxHeight: fillsHeight ? .infinity : nil)
    }

    /// Roughly how tall the profile is: a line per figure, processor and iterator.
    private var estimatedHeight: CGFloat {
        func count(_ node: RedisSearchProfileNode) -> Int { 1 + node.children.reduce(0) { $0 + count($1) } }
        let lines = profile.shards.reduce(0) { total, shard in
            total + 4 + shard.warnings.count + shard.resultProcessors.count + (shard.iterators.map(count) ?? 0)
        }
        return CGFloat(lines) * 21 + 24
    }

    @ViewBuilder private func shardView(_ shard: RedisSearchProfileShard, title: String?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if let title { Text(title).font(.db(12, .semibold)).foregroundStyle(Theme.textPrimary) }
            HStack(spacing: 12) {
                if let total = shard.totalTime { figure("Total", total) }
                if let parsing = shard.parsingTime { figure("Parsing", parsing) }
                if let pipeline = shard.pipelineCreationTime { figure("Pipeline creation", pipeline) }
            }
            ForEach(shard.warnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle.fill").font(.db(11)).foregroundStyle(Theme.warning)
            }
            if !shard.resultProcessors.isEmpty {
                Text("Result processors").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                ForEach(Array(shard.resultProcessors.enumerated()), id: \.offset) { _, node in
                    RedisProfileNodeRows(node: node, depth: 0, showsChildren: false)
                }
            }
            if let iterators = shard.iterators {
                Text("Iterators").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                RedisProfileNodeRows(node: iterators, depth: 0, showsChildren: true)
            }
            ForEach(Array(shard.parts.enumerated()), id: \.offset) { _, part in
                AnyView(shardView(part, title: part.name ?? "Part"))
            }
        }
    }

    private func figure(_ name: String, _ milliseconds: Double) -> some View {
        HStack(spacing: 3) {
            Text(name + ":").foregroundStyle(Theme.textSecondary)
            Text(RedisWorkbenchFormat.milliseconds(milliseconds)).foregroundStyle(Theme.textPrimary)
        }
        .font(.db(11.5))
    }
}

private struct RedisProfileNodeRows: View {
    let node: RedisSearchProfileNode
    let depth: Int
    let showsChildren: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            RedisTreeTag(text: node.type.uppercased(), color: Theme.groupAll)
            if let term = node.term { Text(term).font(.code(11.5)).foregroundStyle(Theme.textPrimary).textSelection(.enabled) }
            if let time = node.time {
                Label(RedisWorkbenchFormat.milliseconds(time), systemImage: "clock").font(.db(10.5)).foregroundStyle(Theme.textSecondary)
            }
            if let counter = node.counter {
                Text("\(node.counterName ?? "Read"): \(counter.formatted())").font(.db(10.5)).foregroundStyle(Theme.textSecondary)
            }
            if let size = node.size { Text("Size: \(size.formatted())").font(.db(10.5)).foregroundStyle(Theme.textTertiary) }
        }
        .padding(.leading, CGFloat(depth) * 18)
        if showsChildren {
            ForEach(Array(node.children.enumerated()), id: \.offset) { _, child in
                RedisProfileNodeRows(node: child, depth: depth + 1, showsChildren: true)
            }
        }
    }
}

// MARK: JSON

/// A JSON reply as a tree (`JSON.GET`, each document of `JSON.MGET`, or a `GET` value that holds JSON): objects in their
/// order, duplicate members and all, and numbers with every digit they were written with. The first two levels start
/// open. Marker objects, which stand for values JSON has no type for (`{"@bin": …}`, `{"@class": …}`), show as what
/// they stand for. Text that isn't JSON shows as it is.
struct RedisJSONResultView: View {
    let card: RedisWorkbenchCard
    var fillsHeight = false
    @State private var expanded: Set<String>?

    private var documents: [RedisJSONDocument] { RedisJSONDocument.documents(in: card) }

    var body: some View {
        let documents = documents
        let open = expanded ?? RedisJSONRow.initiallyExpanded(documents)
        let rows = RedisJSONRow.rows(documents, expanded: open)
        // Vertical only: a lazy stack scrolling sideways takes its first row's width and cuts the others off.
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(rows) { row in
                    RedisJSONRowView(row: row, isExpanded: open.contains(row.id)) {
                        var next = open
                        if next.contains(row.id) { next.remove(row.id) } else { next.insert(row.id) }
                        expanded = next
                    }
                }
            }
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: fillsHeight ? nil : min(CGFloat(rows.count) * RedisJSONRowView.height + 14, 320))
        .frame(maxHeight: fillsHeight ? .infinity : nil)
    }
}

/// One document of a JSON reply: its tree, or its text when it isn't JSON.
struct RedisJSONDocument {
    var label: String?
    var tree: RedisJSONNode?
    var text: String

    /// The documents in a card's reply.
    static func documents(in card: RedisWorkbenchCard) -> [RedisJSONDocument] {
        guard let reply = card.result?.outcome.reply else { return [] }
        let keys = card.command.map { Array($0.arguments.dropFirst()) } ?? []
        func document(_ value: RedisValue, label: String?) -> RedisJSONDocument {
            guard let text = value.string else { return RedisJSONDocument(label: label, tree: .null, text: "null") }
            return RedisJSONDocument(label: label, tree: try? RedisJSONNode.parse(text), text: text)
        }
        if card.command?.name == "JSON.MGET", let elements = reply.elements {
            return elements.enumerated().map { index, value in
                document(value, label: keys.indices.contains(index) ? String(decoding: keys[index], as: UTF8.self) : nil)
            }
        }
        if let elements = reply.elements { return elements.map { document($0, label: nil) } }
        return [document(reply, label: nil)]
    }
}

/// A row of the JSON tree: a member, an element or a document, at its depth.
struct RedisJSONRow: Identifiable {
    /// Its path from the document (`0/$.owner/name`), which keeps its open or closed state.
    let id: String
    let depth: Int
    /// The member's name, the element's index, or the document's key.
    let label: String?
    let isIndex: Bool
    let node: RedisJSONNode?
    /// The text of a document that isn't JSON.
    let text: String?

    /// The documents' first two levels.
    static func initiallyExpanded(_ documents: [RedisJSONDocument]) -> Set<String> {
        var paths: Set<String> = []
        for (index, document) in documents.enumerated() {
            let root = "\(index)"
            paths.insert(root)
            for (offset, _) in (document.tree?.children ?? []).enumerated() { paths.insert(root + "/\(offset)") }
        }
        return paths
    }

    /// The rows showing, given which containers are open.
    static func rows(_ documents: [RedisJSONDocument], expanded: Set<String>) -> [RedisJSONRow] {
        var rows: [RedisJSONRow] = []
        func add(_ node: RedisJSONNode, path: String, depth: Int, label: String?, isIndex: Bool) {
            rows.append(RedisJSONRow(id: path, depth: depth, label: label, isIndex: isIndex, node: node, text: nil))
            guard node.isContainer, RedisJSONMarker(node) == nil, expanded.contains(path) else { return }
            let isArray: Bool = if case .array = node { true } else { false }
            for (offset, child) in node.children.enumerated() {
                add(child.node, path: path + "/\(offset)", depth: depth + 1, label: child.label, isIndex: isArray)
            }
        }
        for (index, document) in documents.enumerated() {
            if let tree = document.tree {
                add(tree, path: "\(index)", depth: 0, label: document.label, isIndex: false)
            } else {
                rows.append(RedisJSONRow(id: "\(index)", depth: 0, label: document.label, isIndex: false, node: nil, text: document.text))
            }
        }
        return rows
    }
}

/// A marker object: a value JSON has no type for, written as an object whose keys start with `@` (binary data,
/// a class instance, a timestamp…), shown as what it stands for.
struct RedisJSONMarker {
    /// What it is, in words: “Binary data”, “Instance of datetime.date”.
    var title: String
    /// Its value, on one line.
    var detail: String

    init?(_ node: RedisJSONNode) {
        guard case .object(let members) = node, let first = members.first, first.key.hasPrefix("@") else { return nil }
        func value(_ key: String) -> RedisJSONNode? { members.first { $0.key == key }?.value }
        func line(_ node: RedisJSONNode?) -> String { node.map { $0.stringValue ?? $0.oneLineText } ?? "" }
        switch first.key {
        case "@bin", "@bytes":
            title = "Binary data"
            detail = line(first.value)
        case "@class":
            title = "Instance of " + line(first.value)
            detail = line(value("@args") ?? value("@data") ?? value("@reduce"))
        case "@timestamp":
            title = "Timestamp"
            detail = line(first.value)
        case "@ext":
            title = "Extension type " + line(first.value)
            detail = line(value("@data"))
        case "@enum":
            title = "Enumeration value"
            detail = line(first.value)
        case "@recursive", "@r", "@R":
            title = "Reference to an object above"
            detail = line(first.value)
        case "@serialized":
            title = "Serialized object"
            detail = line(first.value)
        default:
            title = String(first.key.dropFirst()).capitalized
            detail = line(first.value)
        }
    }
}

/// One row of the JSON tree: a disclosure triangle for a container, its name or index, and its value (or how many
/// members or elements it holds), colored by kind.
private struct RedisJSONRowView: View {
    let row: RedisJSONRow
    let isExpanded: Bool
    let toggle: () -> Void

    static let height: CGFloat = 19

    var body: some View {
        HStack(spacing: 4) {
            if let node = row.node, node.isContainer, RedisJSONMarker(node) == nil {
                Button(action: toggle) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8.5, weight: .bold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .foregroundStyle(Theme.textTertiary)
                        .frame(width: 12, height: 12)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isExpanded ? "Close" : "Open")
            } else {
                Color.clear.frame(width: 12, height: 12)
            }
            if let label = row.label {
                HStack(spacing: 0) {
                    Text(row.isIndex ? label : "\"\(label)\"")
                        .foregroundStyle(row.isIndex ? Theme.textTertiary : Theme.keyNS.swiftUI)
                    Text(":").foregroundStyle(Theme.punctuationNS.swiftUI)
                }
            }
            value
        }
        .font(.code(11.5))
        .lineLimit(1)
        .truncationMode(.tail)
        .padding(.leading, 8 + CGFloat(row.depth) * 16)
        .padding(.trailing, 8)
        .frame(maxWidth: .infinity, minHeight: Self.height, maxHeight: Self.height, alignment: .leading)
        .contextMenu {
            Button("Copy Value") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(row.node.map { $0.stringValue ?? $0.text(indent: 2) } ?? row.text ?? "", forType: .string)
            }
        }
    }

    @ViewBuilder private var value: some View {
        if let text = row.text {
            Text(text).foregroundStyle(Theme.textPrimary)
        } else if let node = row.node {
            if let marker = RedisJSONMarker(node) {
                Text(marker.title)
                    .font(.db(10, .semibold))
                    .foregroundStyle(Theme.binaryNS.swiftUI)
                    .padding(.horizontal, 5)
                    .background(Capsule().fill(Theme.binaryNS.swiftUI.opacity(0.12)))
                Text(marker.detail).foregroundStyle(Theme.textPrimary)
            } else {
                switch node {
                case .object(let members):
                    Text(isExpanded ? "{" : (members.count == 1 ? "{1 member}" : "{\(members.count) members}")).foregroundStyle(Theme.textSecondary)
                case .array(let elements):
                    Text(isExpanded ? "[" : (elements.count == 1 ? "[1 element]" : "[\(elements.count) elements]")).foregroundStyle(Theme.textSecondary)
                case .string(let string):
                    Text("\"" + (string.count > 500 ? String(string.prefix(500)) + "…" : string) + "\"").foregroundStyle(Theme.stringNS.swiftUI)
                case .number(let digits):
                    Text(digits).foregroundStyle(Theme.numberNS.swiftUI)
                case .bool(let flag):
                    Text(flag ? "true" : "false").foregroundStyle(Theme.boolNS.swiftUI)
                case .null:
                    Text("null").foregroundStyle(Theme.nullNS.swiftUI)
                }
            }
        }
    }
}

// MARK: Clients

/// `CLIENT LIST` as a table, a row per connection: who it is, how long it's been connected and idle, its database, its
/// last command and its flags.
struct RedisClientsResultView: View {
    let clients: [RedisClientInfo]
    var fillsHeight = false

    var body: some View {
        if clients.isEmpty {
            Text("No connections.").font(.db(12)).foregroundStyle(Theme.textTertiary).padding(10)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                Text(clients.count == 1 ? "1 connection" : "\(clients.count) connections")
                    .font(.db(11)).foregroundStyle(Theme.textSecondary).padding(.horizontal, 10).padding(.vertical, 5)
                RedisResultGrid(columns: ["ID", "Address", "Name", "Age", "Idle", "DB", "Last Command", "User", "Flags", "Library"],
                                rows: clients.map { client in
                                    [String(client.id), client.address, client.name.isEmpty ? nil : client.name, client.age.map { RedisWorkbenchFormat.seconds($0) },
                                     client.idle.map { RedisWorkbenchFormat.seconds($0) }, client.database.map(String.init), client.lastCommand, client.user,
                                     client.rawFlags, client.libraryName.map { $0 + (client.libraryVersion.map { " " + $0 } ?? "") }]
                                }, fillsHeight: fillsHeight)
            }
        }
    }
}

// MARK: Places

/// A GEO command's places on a plain plot of longitude and latitude (no map, nothing fetched), each named, with a table
/// of their coordinates, distances and geohashes under it.
struct RedisPlacesView: View {
    let points: [RedisGeoPoint]
    var fillsHeight = false

    private var plotted: [RedisGeoPoint] { points.filter(\.hasCoordinates) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if plotted.isEmpty {
                Text("These places came without coordinates. Add WITHCOORD to plot them.")
                    .font(.db(11.5)).foregroundStyle(Theme.textSecondary).padding(10)
            } else {
                RedisPlacesPlot(points: plotted)
                    .frame(height: fillsHeight ? 360 : 220)
                    .padding(10)
            }
            RedisResultGrid(columns: ["Member", "Longitude", "Latitude", "Distance", "Geohash"],
                            rows: points.map { point in
                                [point.memberText, point.longitude.map { String(format: "%.6f", $0) }, point.latitude.map { String(format: "%.6f", $0) },
                                 point.distance.map { RedisArgument.text($0) }, point.hash.map(String.init)]
                            }, limit: 200, fillsHeight: fillsHeight)
        }
    }
}

/// The plot itself: the places scaled to fill it (a degree of longitude drawn shorter away from the equator), light
/// grid lines with their degrees, and a dot and name for each place.
private struct RedisPlacesPlot: View {
    let points: [RedisGeoPoint]

    var body: some View {
        Canvas { context, size in
            let longitudes = points.compactMap(\.longitude), latitudes = points.compactMap(\.latitude)
            guard let minLon = longitudes.min(), let maxLon = longitudes.max(), let minLat = latitudes.min(), let maxLat = latitudes.max() else { return }
            let middle = (minLat + maxLat) / 2
            let squeeze = max(cos(middle * .pi / 180), 0.05)
            var spanX = max((maxLon - minLon) * squeeze, 0.0005), spanY = max(maxLat - minLat, 0.0005)
            let inset: CGFloat = 26
            let area = CGSize(width: max(size.width - inset * 2, 10), height: max(size.height - inset * 2, 10))
            // Keep the proportions: the shorter side gets room around it.
            if spanX / spanY > Double(area.width / area.height) { spanY = spanX * Double(area.height / area.width) } else { spanX = spanY * Double(area.width / area.height) }
            let centerX = (minLon + maxLon) / 2 * squeeze, centerY = (minLat + maxLat) / 2
            func position(_ lon: Double, _ lat: Double) -> CGPoint {
                CGPoint(x: inset + area.width / 2 + CGFloat((lon * squeeze - centerX) / spanX) * area.width,
                        y: inset + area.height / 2 - CGFloat((lat - centerY) / spanY) * area.height)
            }
            let grid = Color(nsColor: Theme.dividerNS)
            for step in 0...4 {
                let fraction = Double(step) / 4
                let lon = (centerX - spanX / 2 + spanX * fraction) / squeeze
                let lat = centerY - spanY / 2 + spanY * fraction
                let x = position(lon, centerY).x, y = position(centerX / squeeze, lat).y
                var vertical = Path()
                vertical.move(to: CGPoint(x: x, y: inset / 2))
                vertical.addLine(to: CGPoint(x: x, y: size.height - inset / 2))
                context.stroke(vertical, with: .color(grid), lineWidth: 1)
                var horizontal = Path()
                horizontal.move(to: CGPoint(x: inset / 2, y: y))
                horizontal.addLine(to: CGPoint(x: size.width - inset / 2, y: y))
                context.stroke(horizontal, with: .color(grid), lineWidth: 1)
                context.draw(Text(String(format: "%.3f°", lon)).font(.system(size: 9)).foregroundStyle(Theme.textTertiary),
                             at: CGPoint(x: x, y: size.height - 6))
                context.draw(Text(String(format: "%.3f°", lat)).font(.system(size: 9)).foregroundStyle(Theme.textTertiary),
                             at: CGPoint(x: 4, y: y - 6), anchor: .leading)
            }
            for point in points {
                guard let lon = point.longitude, let lat = point.latitude else { continue }
                let center = position(lon, lat)
                context.fill(Path(ellipseIn: CGRect(x: center.x - 4.5, y: center.y - 4.5, width: 9, height: 9)), with: .color(Theme.accent))
                context.stroke(Path(ellipseIn: CGRect(x: center.x - 4.5, y: center.y - 4.5, width: 9, height: 9)), with: .color(.white.opacity(0.8)), lineWidth: 1)
                context.draw(Text(point.memberText).font(.system(size: 10.5, weight: .medium)).foregroundStyle(Theme.textPrimary),
                             at: CGPoint(x: center.x + 8, y: center.y), anchor: .leading)
            }
        }
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.canvas))
        .accessibilityElement()
        .accessibilityLabel("A plot of \(points.count) places: " + points.prefix(10).map(\.memberText).joined(separator: ", "))
    }
}

// MARK: Formats

/// How the Workbench writes times.
enum RedisWorkbenchFormat {
    /// "0.42 ms", "12.3 ms", "1.24 s".
    static func duration(_ duration: Duration) -> String {
        let milliseconds = Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        return Self.milliseconds(milliseconds)
    }

    static func milliseconds(_ value: Double) -> String {
        if value >= 1000 { return String(format: "%.2f s", value / 1000) }
        if value >= 100 { return String(format: "%.0f ms", value) }
        if value >= 10 { return String(format: "%.1f ms", value) }
        return String(format: "%.2f ms", value)
    }

    /// "42 s", "3 min", "2 h", "5 d".
    static func seconds(_ value: Int64) -> String {
        switch value {
        case ..<60: "\(value) s"
        case ..<3600: "\(value / 60) min"
        case ..<86_400: "\(value / 3600) h"
        default: "\(value / 86_400) d"
        }
    }
}

extension NSColor {
    /// The color, for SwiftUI.
    var swiftUI: Color { Color(nsColor: self) }
}
