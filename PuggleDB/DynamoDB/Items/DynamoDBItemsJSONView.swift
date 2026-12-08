import AppKit
import PuggleDBKit
import SwiftUI

/// The JSON View of a table tab's items, or of a `DynamoDBItemList`'s: the items in DynamoDB JSON (or plain JSON, when
/// `plain`), each under a "/* 1 */" heading, names and values in their colors, with line numbers and the find bar (⌘F).
/// Numbers keep their exact text. Double-clicking an item opens it (in the item editor for a tab, read-only for a list);
/// the context menu acts on the items the selection touches.
struct DynamoDBItemsJSONView: NSViewRepresentable {
    let source: any DynamoDBItemsSource
    let plain: Bool

    func makeCoordinator() -> DynamoDBItemsJSONController { DynamoDBItemsJSONController(source: source) }

    func makeNSView(context: Context) -> NSScrollView { context.coordinator.scrollView }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.reloadIfNeeded(revision: source.revision, plain: plain)
    }
}

@MainActor
final class DynamoDBItemsJSONController: NSObject, NSTextViewDelegate {
    let source: any DynamoDBItemsSource
    let scrollView: NSScrollView
    private let textView: DynamoDBItemsTextView
    private var revision = -1
    private var plain = false
    /// Each row's range in the text, in order.
    private var ranges: [NSRange] = []
    private var rowIDs: [String] = []

    init(source: any DynamoDBItemsSource) {
        self.source = source
        scrollView = NSTextView.scrollableTextView()
        textView = DynamoDBItemsTextView(frame: .zero)
        super.init()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.font = Theme.codeFont(12)
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.backgroundColor = Theme.surfaceNS
        textView.delegate = self
        textView.controller = self
        textView.setAccessibilityLabel("Items, JSON")
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .noBorder
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true
        scrollView.verticalRulerView = LineNumberRuler(textView: textView)
    }

    func reloadIfNeeded(revision: Int, plain: Bool) {
        guard revision != self.revision || plain != self.plain else { return }
        self.revision = revision
        self.plain = plain
        let (text, ranges) = Self.attributedText(of: source.rows, plain: plain)
        self.ranges = ranges
        rowIDs = source.rows.map(\.id)
        textView.string = ""
        textView.textStorage?.setAttributedString(text)
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.scrollToBeginningOfDocument(nil)
        scrollView.verticalRulerView?.needsDisplay = true
    }

    /// The text of the rows: a gray heading above each item (saying when it's new, changed or deleted), names in the key
    /// color, strings, numbers and the rest in their types' colors.
    static func attributedText(of rows: [DynamoDBItemRow], plain: Bool) -> (NSAttributedString, [NSRange]) {
        let result = NSMutableAttributedString()
        let font = Theme.codeFont(12)
        let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: Theme.punctuationNS]
        var ranges: [NSRange] = []
        let namePattern = try? NSRegularExpression(pattern: #""(?:[^"\\]|\\.)*"(?=: )"#)
        let typePattern = try? NSRegularExpression(pattern: #"\{\s*"(S|N|B|SS|NS|BS|M|L|NULL|BOOL)": "#)
        // Every string first; names, type tags and numbers are colored over it.
        let stringPattern = try? NSRegularExpression(pattern: #""(?:[^"\\]|\\.)*""#)
        let numberPattern = try? NSRegularExpression(pattern: #""N": "(-?[0-9.eE+-]+)""#)
        for (index, row) in rows.enumerated() {
            if index > 0 { result.append(NSAttributedString(string: "\n\n", attributes: base)) }
            let mark: String = switch row.state {
            case .unchanged: ""
            case .added: " new"
            case .edited: " changed"
            case .deleted: " deleted"
            }
            result.append(NSAttributedString(string: "/* \(index + 1)\(mark) */\n", attributes: [.font: font, .foregroundColor: Theme.nullNS]))
            let text = plain ? DynamoDBPlainJSON.text(row.item, pretty: true) : DynamoDBJSON.text(row.item, pretty: true)
            let piece = NSMutableAttributedString(string: text, attributes: base)
            let whole = NSRange(location: 0, length: piece.length)
            stringPattern?.matches(in: text, range: whole).forEach { piece.addAttribute(.foregroundColor, value: Theme.stringNS, range: $0.range) }
            numberPattern?.matches(in: text, range: whole).forEach { piece.addAttribute(.foregroundColor, value: Theme.numberNS, range: $0.range(at: 1)) }
            namePattern?.matches(in: text, range: whole).forEach { piece.addAttribute(.foregroundColor, value: Theme.keyNS, range: $0.range) }
            typePattern?.matches(in: text, range: whole).forEach {
                piece.addAttribute(.foregroundColor, value: Theme.nullNS, range: $0.range(at: 1))
            }
            if row.state == .deleted { piece.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: whole) }
            let start = result.length
            result.append(piece)
            ranges.append(NSRange(location: start, length: piece.length))
        }
        return (result, ranges)
    }

    /// The rows the selection touches (or the one the caret is in).
    func selectedRowIDs() -> [String] {
        let selection = textView.selectedRange()
        return ranges.indices.compactMap { index in
            let range = ranges[index]
            let touches = selection.length == 0
                ? NSLocationInRange(selection.location, NSRange(location: max(0, range.location - 20), length: range.length + 20))
                : NSIntersectionRange(range, selection).length > 0
            return touches && rowIDs.indices.contains(index) ? rowIDs[index] : nil
        }
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        source.selectedRowIDs = selectedRowIDs()
        source.selectedPath = nil
    }

    func commands() -> DynamoDBItemCommands {
        let commands = DynamoDBItemCommands(source: source)
        commands.cells = selectedRowIDs().compactMap { id in source.row(id).map { DynamoDBItemCell(rowID: id, path: nil, value: .map($0.item)) } }
        return commands
    }

    func itemDoubleClicked() {
        guard let id = selectedRowIDs().first, let row = source.row(id) else { return }
        source.requestEdit(row)
    }

    func menu(for event: NSEvent) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        menu.addItem(.separator())
        let built = commands().menu()
        for item in built.items {
            built.removeItem(item)
            menu.addItem(item)
        }
        return menu
    }
}

/// The JSON View's text: double-clicking an item opens it, the context menu acts on the items selected, and the menu
/// bar's item commands reach them.
final class DynamoDBItemsTextView: NSTextView, ResultActions {
    weak var controller: DynamoDBItemsJSONController?

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2, let controller {
            let point = convert(event.locationInWindow, from: nil)
            setSelectedRange(NSRange(location: characterIndexForInsertion(at: point), length: 0))
            controller.itemDoubleClicked()
            return
        }
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        controller?.menu(for: event) ?? super.menu(for: event)
    }

    private var commands: DynamoDBItemCommands? { controller?.commands() }

    @objc func copyValue(_ sender: Any?) { commands?.copyDocuments(sender) }
    @objc func copyField(_ sender: Any?) {}
    @objc func copyFieldPath(_ sender: Any?) {}
    @objc func copyDocuments(_ sender: Any?) { commands?.copyDocuments(sender) }
    @objc func pasteDocuments(_ sender: Any?) { commands?.pasteDocuments(sender) }
    @objc func viewDocument(_ sender: Any?) { commands?.viewDocument(sender) }
    @objc func editDocument(_ sender: Any?) { commands?.editDocument(sender) }
    @objc func duplicateDocument(_ sender: Any?) { commands?.duplicateDocument(sender) }
    @objc func deleteDocuments(_ sender: Any?) { commands?.deleteDocuments(sender) }
    @objc func editValue(_ sender: Any?) {}
    @objc func addField(_ sender: Any?) { commands?.addField(sender) }
    @objc func renameField(_ sender: Any?) {}
    @objc func removeField(_ sender: Any?) {}
    @objc func addFieldToQuery(_ sender: Any?) {}
    @objc func addFieldToProjection(_ sender: Any?) {}
    @objc func addFieldToSort(_ sender: Any?) {}
}
