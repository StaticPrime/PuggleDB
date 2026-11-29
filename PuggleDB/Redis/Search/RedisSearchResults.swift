import AppKit
import PuggleDBKit
import SwiftUI

/// The query page's results: a card for each command run, newest first. A card shows its command, how long it took and
/// a summary, and its reply in the Workbench's views (a table, with JSON and the reply's text a click away; a plan or
/// profile tree; an index's attributes) or as a list; it can be run again, copied, collapsed and removed.
struct RedisSearchResults: View {
    let model: RedisSearchModel

    private var query: RedisSearchQueryModel { model.query }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("Results").font(.db(12, .semibold)).foregroundStyle(Theme.textPrimary)
                if query.isRunning { ProgressView().controlSize(.mini) }
                Spacer()
                Toggle("Raw", isOn: Binding(get: { query.rawOutput }, set: { query.rawOutput = $0 }))
                    .toggleStyle(.checkbox)
                    .font(.db(11.5))
                    .help("Show text replies as the server sent them (UTF-8 as it is) rather than escaped (Query ▸ Raw Output)")
                Button("Clear") { query.clearResults() }
                    .controlSize(.small)
                    .disabled(query.cards.isEmpty)
                    .help("Clear the Results")
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(Theme.bar)
            Divider()
            if query.cards.isEmpty {
                EmptyStateView(symbol: "text.magnifyingglass", title: "Run a Search",
                               message: "Type a search above (or build one in the visual query builder, ⌘B) and run it (⌘↩). Each result appears here as a card.")
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(query.cards) { card in
                            RedisSearchCardView(card: card, query: query)
                        }
                    }
                    .padding(10)
                }
                .background(Theme.canvas)
            }
        }
    }
}

/// One result.
struct RedisSearchCardView: View {
    let card: RedisSearchCard
    let query: RedisSearchQueryModel

    var body: some View {
        VStack(spacing: 0) {
            header
            if !card.isCollapsed {
                Divider()
                content
            }
        }
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.surface))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Theme.divider))
    }

    private var symbol: String {
        if card.error != nil { return "xmark.octagon.fill" }
        switch card.kind {
        case .run: return "play.circle"
        case .explain: return "list.bullet.indent"
        case .profile: return "stopwatch"
        }
    }

    private var header: some View {
        HStack(spacing: 7) {
            Button {
                card.isCollapsed.toggle()
            } label: {
                Image(systemName: card.isCollapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Theme.textTertiary)
                    .frame(width: 14)
            }
            .buttonStyle(.plain)
            .help(card.isCollapsed ? "Expand" : "Collapse")
            .accessibilityLabel(card.isCollapsed ? "Expand the result" : "Collapse the result")
            if card.isRunning {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: symbol)
                    .foregroundStyle(card.error == nil ? Theme.accent : Theme.danger)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(card.title)
                    .font(.code(11.5, .medium))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(card.title)
                Text(subtitle)
                    .font(.db(10.5))
                    .foregroundStyle(card.error == nil ? Theme.textTertiary : Theme.danger)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            if card.views.count > 1, !card.isCollapsed {
                Picker("View", selection: Binding(get: { card.view }, set: { card.chosenView = $0 })) {
                    ForEach(card.views, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
                .help("How the result is shown")
            }
            Menu {
                Button("Copy Command") { RedisSearchStyle.copy(card.command.description) }
                Button("Copy Result as Text") { RedisSearchStyle.copy(card.text(raw: query.rawOutput)) }
                    .disabled(card.reply == nil)
                if let table = card.table {
                    Button("Copy Result as JSON") { RedisSearchStyle.copy(RedisSearchJSON.text(for: card, table: table)) }
                    Button("Copy Result as Tab-Separated Text") { RedisSearchStyle.copy(RedisSearchJSON.tabSeparated(table)) }
                }
                Divider()
                Button("Put Command in Editor") { query.replaceText(card.command.description) }
                Button("Run Again") { query.rerun(card) }
                    .disabled(query.isRunning)
                Divider()
                Button("Remove") { query.remove(card) }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Copy, run again or remove")
            .accessibilityLabel("The result’s commands")
            IconButton(symbol: "arrow.clockwise", help: "Run Again", size: 22, iconSize: 11, isDisabled: query.isRunning) { query.rerun(card) }
            IconButton(symbol: "xmark", help: "Remove the Result", size: 22, iconSize: 10) { query.remove(card) }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private var subtitle: String {
        var parts = [card.summary]
        if let duration = card.duration { parts.append(RedisSearchFormat.duration(duration)) }
        parts.append(card.ranAt.formatted(date: .omitted, time: .standard))
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var content: some View {
        if card.isRunning {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Running…").font(.db(12)).foregroundStyle(Theme.textSecondary)
                Spacer()
            }
            .padding(12)
        } else if let error = card.error {
            Text(error)
                .font(.db(12))
                .foregroundStyle(Theme.textPrimary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(Theme.danger.opacity(0.06))
        } else {
            switch card.view {
            case .table:
                if let table = card.table {
                    VStack(spacing: 0) {
                        RedisSearchTableView(table: table)
                        if card.cursor != nil || card.moreError != nil {
                            Divider()
                            readMore
                        }
                    }
                }
            case .json:
                if let table = card.table {
                    let json = RedisSearchJSON.text(for: card, table: table)
                    RedisResultText(text: json).frame(height: RedisResultText.height(of: json, limit: 320))
                }
            case .plan:
                if case .plan(let plan)? = card.shown { RedisPlanTreeView(root: plan) }
            case .profile:
                if case .profile(let profile)? = card.shown { RedisProfileView(profile: profile) }
            case .details:
                if case .info(let info)? = card.shown { RedisIndexInfoView(info: info) }
            case .list:
                RedisSearchListView(items: listItems)
            case .text:
                let text = card.text(raw: query.rawOutput)
                RedisResultText(text: text).frame(height: RedisResultText.height(of: text, limit: 320))
            }
        }
    }

    /// Under an aggregation's rows while its cursor has more: Read More (or why reading failed).
    private var readMore: some View {
        HStack(spacing: 8) {
            if let error = card.moreError {
                Text(error).font(.db(11.5)).foregroundStyle(Theme.danger).lineLimit(2)
            } else {
                Text("The cursor has more rows.").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            if card.cursor != nil {
                if card.isReadingMore { ProgressView().controlSize(.mini) }
                Button("Read More") { query.readMore(card) }
                    .controlSize(.small)
                    .disabled(card.isReadingMore)
                    .help("Read the next rows from the aggregation’s cursor (FT.CURSOR READ)")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var listItems: [String] {
        switch card.shown {
        case .indexNames(let names)?: names
        case .tagValues(let values)?: values.map { String(decoding: $0, as: UTF8.self) }
        default: []
        }
    }
}

/// A list of names or values, each copyable.
private struct RedisSearchListView: View {
    let items: [String]

    var body: some View {
        if items.isEmpty {
            Text("None.").font(.db(12)).foregroundStyle(Theme.textTertiary).padding(12).frame(maxWidth: .infinity, alignment: .leading)
        } else {
            ScrollView {
                RedisSearchFlow(spacing: 5) {
                    ForEach(items, id: \.self) { item in
                        RedisSearchChip(text: item)
                            .contextMenu { Button("Copy") { RedisSearchStyle.copy(item) } }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 200)
        }
    }
}

// MARK: JSON and text

/// Results written as JSON (each document an object of its fields, a JSON document's `$` read as JSON) and as
/// tab-separated text.
enum RedisSearchJSON {
    /// A value as text: strings as they are, lists in brackets.
    static func display(_ value: RedisValue) -> String {
        switch value {
        case .bulk(let data): String(decoding: data, as: UTF8.self)
        case .simple(let text): text
        case .integer(let number): String(number)
        case .double(let number): RedisArgument.text(number)
        case .null: "nil"
        default: RedisReplyText.format(value, mode: .raw)
        }
    }

    /// The card's results as JSON: an array of objects, one per row.
    static func text(for card: RedisSearchCard, table: RedisSearchTable) -> String {
        var lines = ["["]
        for (rowIndex, row) in table.rows.enumerated() {
            var members: [String] = []
            for (index, column) in table.columns.enumerated() where index < row.count {
                guard let value = row[index] else { continue }
                members.append("    " + quoted(column.title) + ": " + json(value, indent: "    "))
            }
            lines.append("  {\n" + members.joined(separator: ",\n") + "\n  }" + (rowIndex == table.rows.count - 1 ? "" : ","))
        }
        lines.append("]")
        return lines.joined(separator: "\n")
    }

    /// A value as JSON: JSON text as it is (laid out), numbers as numbers, lists as arrays, the rest as strings.
    private static func json(_ value: RedisValue, indent: String) -> String {
        switch value {
        case .bulk(let data):
            if let first = data.first, first == UInt8(ascii: "{") || first == UInt8(ascii: "["),
               let object = try? JSONSerialization.jsonObject(with: data),
               let pretty = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .withoutEscapingSlashes]) {
                return String(decoding: pretty, as: UTF8.self).replacingOccurrences(of: "\n", with: "\n" + indent)
            }
            let text = String(decoding: data, as: UTF8.self)
            if let number = Double(text), number.isFinite, text.first != "+", !text.hasPrefix("0") || text == "0" || text.hasPrefix("0.") { return text }
            return quoted(text)
        case .integer(let number): return String(number)
        case .double(let number): return number.isFinite ? RedisArgument.text(number) : quoted(RedisArgument.text(number))
        case .array(let items), .set(let items):
            return "[" + items.map { json($0, indent: indent) }.joined(separator: ", ") + "]"
        case .null: return "null"
        case .boolean(let flag): return flag ? "true" : "false"
        default: return quoted(display(value))
        }
    }

    private static func quoted(_ text: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [text], options: [.withoutEscapingSlashes]) else { return "\"\"" }
        let array = String(decoding: data, as: UTF8.self)
        return String(array.dropFirst().dropLast())
    }

    /// The table as tab-separated text, with its header.
    static func tabSeparated(_ table: RedisSearchTable) -> String {
        func clean(_ text: String) -> String { text.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }
        var lines = [table.columns.map { clean($0.title) }.joined(separator: "\t")]
        for row in table.rows {
            lines.append(row.map { $0.map { clean(display($0)) } ?? "" }.joined(separator: "\t"))
        }
        return lines.joined(separator: "\n")
    }
}
