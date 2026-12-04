import AppKit
import PuggleDBKit
import SwiftUI

// MARK: A formatted value

/// A value as the Format menu shows it: text, rendered Markdown, a tree (JSON and the serialization formats, with their
/// markers written readably), a date, or, when the bytes aren't in the format, the raw text with the reason.
struct RedisFormattedValueView: View {
    let value: RedisFormattedValue
    /// The settings timestamps are written with (Settings ▸ Results).
    let settings: AppSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let compression = value.decompressedFrom {
                RedisValueNote(symbol: "archivebox", text: "Shown decompressed from \(compression.displayName). Decompressed values can’t be edited.")
            }
            switch value.content {
            case .text(let text):
                RedisTextView(text: text)
            case .markdown(let text):
                RedisTextView(attributed: RedisMarkdown.render(text))
            case .tree(let node):
                RedisJSONTreeView(node: node)
            case .date(let timestamp):
                RedisDateView(timestamp: timestamp, settings: settings)
            case .failed(let failure):
                RedisValueNote(symbol: "exclamationmark.triangle", text: failure.message + " It’s shown as text instead.", isWarning: true)
                RedisTextView(text: failure.rawText)
            }
        }
    }
}

/// A line above a value: how it's shown, or why it isn't shown as asked.
struct RedisValueNote: View {
    let symbol: String
    let text: String
    var isWarning = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 11))
                .foregroundStyle(isWarning ? Theme.warning : Theme.textSecondary)
                .accessibilityHidden(true)
            Text(text)
                .font(.db(11.5))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(isWarning ? Theme.warning.opacity(0.08) : Theme.bar)
    }
}

/// A timestamp as a date, written as Settings says (its format and time zone), with what the number was read as.
struct RedisDateView: View {
    let timestamp: RedisTimestamp
    let settings: AppSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(settings.redisTimestamp(timestamp.date))
                .font(.db(17, .semibold))
                .foregroundStyle(Theme.textPrimary)
                .textSelection(.enabled)
            Text("\(timestamp.text): \(timestamp.unit.rawValue) since 1970, shown in \(settings.dateDisplay == .utc ? "UTC" : "this Mac’s time zone")")
                .font(.code(12))
                .foregroundStyle(Theme.textSecondary)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: Text

/// Read-only text in the code font, selectable, wrapping, fast for big values (an AppKit text view).
struct RedisTextView: NSViewRepresentable {
    var text: String?
    var attributed: NSAttributedString?

    init(text: String) {
        self.text = text
    }

    init(attributed: NSAttributedString) {
        self.attributed = attributed
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.clipsToBounds = true
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isSelectable = true
            view.drawsBackground = false
            view.textContainerInset = NSSize(width: 8, height: 8)
            view.isAutomaticLinkDetectionEnabled = false
            view.setAccessibilityLabel("Value")
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        let shown = attributed ?? NSAttributedString(string: text ?? "", attributes: [
            .font: Theme.codeFont(12), .foregroundColor: Theme.textPrimaryNS,
        ])
        if view.textStorage?.isEqual(to: shown) != true {
            view.textStorage?.setAttributedString(shown)
        }
    }
}

/// Editable text in the code font, with its own undo, for editing a value (an AppKit text view).
struct RedisTextEditor: NSViewRepresentable {
    @Binding var text: String
    var accessibilityLabel = "Value"

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.clipsToBounds = true
        scroll.borderType = .noBorder
        scroll.autohidesScrollers = true
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = true
            view.isRichText = false
            view.allowsUndo = true
            view.font = Theme.codeFont(12)
            view.textColor = Theme.textPrimaryNS
            view.backgroundColor = Theme.surfaceNS
            view.textContainerInset = NSSize(width: 6, height: 6)
            view.isAutomaticQuoteSubstitutionEnabled = false
            view.isAutomaticDashSubstitutionEnabled = false
            view.isAutomaticTextReplacementEnabled = false
            view.isAutomaticSpellingCorrectionEnabled = false
            view.isContinuousSpellCheckingEnabled = false
            view.string = text
            view.delegate = context.coordinator
            view.setAccessibilityLabel(accessibilityLabel)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, view.string != text else { return }
        view.string = text
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        let text: Binding<String>
        /// The editor's own undo: the window's would mix it with everything else.
        let undo = UndoManager()

        init(text: Binding<String>) {
            self.text = text
        }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            text.wrappedValue = view.string
        }

        func undoManager(for view: NSTextView) -> UndoManager? { undo }
    }
}

// MARK: Markdown

/// Markdown as styled text: headings, emphasis, code, lists, quotes and links as their text. Images show as their
/// description and are never loaded; HTML stays as written.
enum RedisMarkdown {
    static func render(_ source: String) -> NSAttributedString {
        let options = AttributedString.MarkdownParsingOptions(allowsExtendedAttributes: false, interpretedSyntax: .full,
                                                              failurePolicy: .returnPartiallyParsedIfPossible)
        guard let parsed = try? AttributedString(markdown: source, options: options) else {
            return NSAttributedString(string: source, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: Theme.textPrimaryNS])
        }
        let result = NSMutableAttributedString()
        var lastBlock: Int?
        for run in parsed.runs {
            let text = String(parsed[run.range].characters)
            let intent = run.presentationIntent
            let block = intent?.components.first?.identity
            if let lastBlock, block != lastBlock { result.append(NSAttributedString(string: "\n\n")) }
            var font = NSFont.systemFont(ofSize: 13)
            var color = Theme.textPrimaryNS
            var prefix = ""
            for component in intent?.components ?? [] {
                switch component.kind {
                case .header(let level):
                    font = NSFont.systemFont(ofSize: max(13, 22 - CGFloat(level) * 2), weight: .semibold)
                case .codeBlock:
                    font = Theme.codeFont(12)
                case .blockQuote:
                    color = Theme.textSecondaryNS
                case .listItem(let ordinal):
                    if block != lastBlock { prefix = ordinal > 0 && isOrdered(intent) ? "\(ordinal). " : "• " }
                default:
                    break
                }
            }
            if let inline = run.inlinePresentationIntent {
                if inline.contains(.code) { font = Theme.codeFont(12) }
                if inline.contains(.stronglyEmphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
                if inline.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            }
            var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            if let link = run.link { attributes[.link] = link }
            result.append(NSAttributedString(string: prefix + text, attributes: attributes))
            lastBlock = block
        }
        return result
    }

    private static func isOrdered(_ intent: PresentationIntent?) -> Bool {
        intent?.components.contains { if case .orderedList = $0.kind { true } else { false } } ?? false
    }
}

// MARK: Trees

/// A tree of values (JSON, and what MessagePack, Pickle, Protobuf, PHP, Java and the vector formats decode to) as an
/// outline: members by name, elements by index, values colored by kind. The markers formats use for what JSON can't
/// hold read as what they are: a class's name beside its object, binary data, a date, a reference.
struct RedisJSONTreeView: View {
    let rows: [RedisTreeRow]

    init(node: RedisJSONNode) {
        rows = RedisTreeRow.rows(for: node)
    }

    var body: some View {
        List(rows, children: \.children) { row in
            RedisTreeRowView(row: row)
        }
        .listStyle(.inset)
        .environment(\.defaultMinListRowHeight, 20)
    }
}

/// One line of a value's tree.
struct RedisTreeRow: Identifiable, Hashable {
    enum Kind: Hashable { case object, array, string, number, bool, null, marker }

    let id: String
    /// The member's name or the element's index; empty for a value at the top.
    let label: String
    let isIndex: Bool
    /// The value, or a summary of a container (“{3}”, “[12]”).
    let value: String
    let kind: Kind
    /// What a marker stands for, or an object's class: “java.util.Date”, “binary”, “timestamp”.
    let tag: String?
    var children: [RedisTreeRow]?

    /// The rows for a value: a container's members or elements (a scalar is one row of its own).
    static func rows(for node: RedisJSONNode) -> [RedisTreeRow] {
        if node.isContainer, readable(node) == nil {
            return childRows(of: node, path: "$")
        }
        return [row(label: "", isIndex: false, node: node, path: "$")]
    }

    private static func childRows(of node: RedisJSONNode, path: String) -> [RedisTreeRow] {
        switch node {
        case .object(let members):
            return members.enumerated().compactMap { index, member in
                // An object's class is shown beside it, not as a member.
                if index == 0, member.key == "@class" || member.key == "@reduce" { return nil }
                return row(label: member.key, isIndex: false, node: member.value, path: path + "/\(index)")
            }
        case .array(let elements):
            return elements.enumerated().map { index, element in row(label: String(index), isIndex: true, node: element, path: path + "/\(index)") }
        default:
            return []
        }
    }

    private static func row(label: String, isIndex: Bool, node: RedisJSONNode, path: String) -> RedisTreeRow {
        if let marker = readable(node) {
            return RedisTreeRow(id: path, label: label, isIndex: isIndex, value: marker.value, kind: .marker, tag: marker.tag, children: nil)
        }
        switch node {
        case .object(let members):
            let className = members.first.flatMap { $0.key == "@class" || $0.key == "@reduce" ? $0.value.stringValue : nil }
            let shown = members.count - (className == nil ? 0 : 1)
            let children = childRows(of: node, path: path)
            return RedisTreeRow(id: path, label: label, isIndex: isIndex, value: "{\(shown)}", kind: .object, tag: className,
                                children: children.isEmpty ? nil : children)
        case .array(let elements):
            let children = childRows(of: node, path: path)
            return RedisTreeRow(id: path, label: label, isIndex: isIndex, value: "[\(elements.count)]", kind: .array, tag: nil,
                                children: children.isEmpty ? nil : children)
        case .string(let text):
            return RedisTreeRow(id: path, label: label, isIndex: isIndex, value: RedisJSONNode.string(text).compactText, kind: .string, tag: nil, children: nil)
        case .number(let text):
            return RedisTreeRow(id: path, label: label, isIndex: isIndex, value: text, kind: .number, tag: nil, children: nil)
        case .bool(let flag):
            return RedisTreeRow(id: path, label: label, isIndex: isIndex, value: flag ? "true" : "false", kind: .bool, tag: nil, children: nil)
        case .null:
            return RedisTreeRow(id: path, label: label, isIndex: isIndex, value: "null", kind: .null, tag: nil, children: nil)
        }
    }

    /// A marker object written readably: its tag and its value; nil for an ordinary object.
    static func readable(_ node: RedisJSONNode) -> (tag: String, value: String)? {
        guard case .object(let members) = node, let first = members.first, first.key.hasPrefix("@") else { return nil }
        func text(_ value: RedisJSONNode) -> String { value.stringValue ?? value.numberText ?? value.oneLineText }
        switch (members.count, first.key) {
        case (1, "@bin"): return ("binary", text(first.value))
        case (1, "@bytes"): return ("bytes", text(first.value))
        case (1, "@timestamp"): return ("timestamp", text(first.value))
        case (1, "@enum"): return ("enum case", text(first.value))
        case (1, "@r"), (1, "@R"): return ("reference", "the value #\(text(first.value)) above")
        case (1, "@recursive"): return ("refers back", "to the \(text(first.value)) it’s inside")
        case (1, "@classDescription"): return ("class", text(first.value))
        case (1, "@persistent"): return ("persistent ID", text(first.value))
        case (1, "@extension"): return ("extension code", text(first.value))
        case (1, "@data"): return ("data", text(first.value))
        case (1, "@exception"): return ("exception", text(first.value))
        case (2, "@ext") where members[1].key == "@data": return ("extension \(text(first.value))", text(members[1].value))
        case (2, "@class") where members[1].key == "@serialized": return ("\(text(first.value)), custom-serialized", text(members[1].value))
        default: return nil
        }
    }
}

/// A row of the tree: the name or index, then the value colored by kind, with a marker's or class's tag.
private struct RedisTreeRowView: View {
    let row: RedisTreeRow

    var body: some View {
        HStack(spacing: 6) {
            if !row.label.isEmpty {
                Text(row.isIndex ? row.label : "\"\(row.label)\"")
                    .font(.code(12))
                    .foregroundStyle(row.isIndex ? Theme.textTertiary : Color(nsColor: Theme.keyNS))
                Text(":").font(.code(12)).foregroundStyle(Color(nsColor: Theme.punctuationNS))
            }
            if let tag = row.tag {
                Text(tag)
                    .font(.db(10.5, .semibold))
                    .foregroundStyle(Theme.accentText)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Theme.accent.opacity(0.12)))
            }
            Text(row.value)
                .font(.code(12))
                .foregroundStyle(color)
                .lineLimit(1)
                .truncationMode(.tail)
                .textSelection(.enabled)
        }
        .help(row.value)
    }

    private var color: Color {
        switch row.kind {
        case .string: Color(nsColor: Theme.stringNS)
        case .number: Color(nsColor: Theme.numberNS)
        case .bool: Color(nsColor: Theme.boolNS)
        case .null: Color(nsColor: Theme.nullNS)
        case .object, .array: Theme.textSecondary
        case .marker: Color(nsColor: Theme.binaryNS)
        }
    }
}
