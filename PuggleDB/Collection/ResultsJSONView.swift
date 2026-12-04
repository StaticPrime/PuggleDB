import AppKit
import PuggleDBKit
import SwiftUI

/// The JSON View: the page's documents as shell-syntax text, each under a "/* 1 */" heading, keys and values in their
/// colors, with line numbers and the standard find bar (⌘F). Double-clicking a document opens it in the document
/// editor; its context menu copies, edits or deletes the documents the selection touches.
struct ResultsJSONView: NSViewRepresentable {
    let model: CollectionTabModel

    func makeCoordinator() -> ResultsJSONController { ResultsJSONController(model: model) }

    func makeNSView(context: Context) -> NSScrollView { context.coordinator.scrollView }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.reloadIfNeeded(revision: model.revision)
    }
}

@MainActor
final class ResultsJSONController: NSObject, NSTextViewDelegate {
    let model: CollectionTabModel
    let scrollView: NSScrollView
    private let textView: DocumentsTextView
    private var revision = -1
    /// Each document's character range in the text, in page order.
    private var documentRanges: [NSRange] = []

    init(model: CollectionTabModel) {
        self.model = model
        scrollView = NSTextView.scrollableTextView()
        textView = DocumentsTextView(frame: .zero)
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
        textView.setAccessibilityLabel("Documents, JSON")
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .noBorder
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true
        scrollView.verticalRulerView = LineNumberRuler(textView: textView)
    }

    func reloadIfNeeded(revision: Int) {
        guard revision != self.revision else { return }
        self.revision = revision
        let (text, ranges) = Self.attributedText(of: model.documents, firstNumber: model.pagination.offset + 1)
        documentRanges = ranges
        textView.textStorage?.setAttributedString(text)
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.scrollToBeginningOfDocument(nil)
        scrollView.verticalRulerView?.needsDisplay = true
    }

    /// The documents as colored text: a gray "/* n */" line above each, keys in the key color, values in their types'.
    static func attributedText(of documents: [BSONDocument], firstNumber: Int) -> (NSAttributedString, [NSRange]) {
        let result = NSMutableAttributedString()
        let font = Theme.codeFont(12)
        let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: Theme.punctuationNS]
        var ranges: [NSRange] = []
        let keyPattern = try? NSRegularExpression(pattern: #"(?m)^(\s*)([A-Za-z_$][\w$]*|"(?:[^"\\]|\\.)*")(?=: )"#)
        for (index, document) in documents.enumerated() {
            if index > 0 { result.append(NSAttributedString(string: "\n\n", attributes: base)) }
            result.append(NSAttributedString(string: "/* \(firstNumber + index) */\n",
                                             attributes: [.font: font, .foregroundColor: Theme.nullNS]))
            let rendering = ShellSyntax.render([document])
            let start = result.length
            let piece = NSMutableAttributedString(string: rendering.text, attributes: base)
            if let keyPattern {
                let whole = NSRange(location: 0, length: piece.length)
                for match in keyPattern.matches(in: rendering.text, range: whole) {
                    piece.addAttribute(.foregroundColor, value: Theme.keyNS, range: match.range(at: 2))
                }
            }
            for span in rendering.spans {
                let range = NSRange(location: span.utf16Range.lowerBound, length: span.utf16Range.count)
                guard NSMaxRange(range) <= piece.length else { continue }
                piece.addAttribute(.foregroundColor, value: Theme.valueColorNS(span.type), range: range)
            }
            result.append(piece)
            ranges.append(NSRange(location: start, length: piece.length))
        }
        return (result, ranges)
    }

    // MARK: Which documents

    /// The documents the selection touches (or the one the caret is in).
    func selectedDocumentIndexes() -> [Int] {
        let selection = textView.selectedRange()
        return documentRanges.indices.filter { index in
            let range = documentRanges[index]
            if selection.length == 0 {
                return NSLocationInRange(selection.location, NSRange(location: range.location - 12, length: range.length + 12))
            }
            return NSIntersectionRange(range, selection).length > 0
        }
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        let indexes = selectedDocumentIndexes()
        model.selectedDocuments = indexes.compactMap { model.documents.indices.contains($0) ? model.documents[$0] : nil }
    }

    /// The commands act on the documents the selection touches.
    func commands() -> ResultCommands {
        let commands = ResultCommands(model: model)
        commands.cells = selectedDocumentIndexes().compactMap { index in
            model.documents.indices.contains(index)
                ? ResultCell(documentIndex: index, path: FieldPath([]), value: .document(model.documents[index])) : nil
        }
        return commands
    }

    func documentDoubleClicked() {
        let commands = commands()
        if model.isReadOnly || commands.cells.count != 1 { commands.viewDocument(nil) } else { commands.editDocument(nil) }
    }

    func menu(for event: NSEvent, base: NSMenu?) -> NSMenu {
        let menu = NSMenu()
        let copy = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        menu.addItem(copy)
        menu.addItem(.separator())
        let built = commands().menu()
        for item in built.items {
            built.removeItem(item)
            menu.addItem(item)
        }
        return menu
    }
}

/// The JSON View's text: double-clicking a document opens it, and the context menu acts on the documents selected.
final class DocumentsTextView: NSTextView {
    weak var controller: ResultsJSONController?

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2, let controller {
            let point = convert(event.locationInWindow, from: nil)
            let index = characterIndexForInsertion(at: point)
            setSelectedRange(NSRange(location: index, length: 0))
            controller.documentDoubleClicked()
            return
        }
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        controller?.menu(for: event, base: super.menu(for: event)) ?? super.menu(for: event)
    }
}

/// Line numbers beside a text view.
final class LineNumberRuler: NSRulerView {
    /// The line numbers' color: the quietest text's, which reads at 4.5:1 or more on the ruler.
    static let numberColor = Theme.textTertiaryNS

    private weak var textView: NSTextView?

    init(textView: NSTextView) {
        self.textView = textView
        super.init(scrollView: textView.enclosingScrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = 40
        // Views don't clip their drawing by default since macOS 14: without this, the ruler's edge runs down the window.
        clipsToBounds = true
        NotificationCenter.default.addObserver(self, selector: #selector(changed(_:)), name: NSText.didChangeNotification, object: textView)
        NotificationCenter.default.addObserver(self, selector: #selector(changed(_:)), name: NSView.boundsDidChangeNotification, object: nil)
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func changed(_ notification: Notification) { needsDisplay = true }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let textView, let layoutManager = textView.layoutManager, let container = textView.textContainer else { return }
        Theme.surfaceNS.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: bounds.maxX - 1, y: bounds.minY, width: 1, height: bounds.height).fill()
        let text = textView.string as NSString
        let visible = textView.visibleRect
        let glyphs = layoutManager.glyphRange(forBoundingRect: visible, in: container)
        let characters = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular),
                                                         .foregroundColor: Self.numberColor]
        // The line number of the first visible line.
        var line = 1
        text.enumerateSubstrings(in: NSRange(location: 0, length: characters.location), options: [.byLines, .substringNotRequired]) { _, _, _, _ in
            line += 1
        }
        var index = characters.location
        while index < NSMaxRange(characters) {
            let lineRange = text.lineRange(for: NSRange(location: index, length: 0))
            let glyphRange = layoutManager.glyphRange(forCharacterRange: NSRange(location: lineRange.location, length: 0), actualCharacterRange: nil)
            let lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphRange.location, effectiveRange: nil)
            let y = convert(NSPoint(x: 0, y: lineRect.minY + textView.textContainerInset.height), from: textView).y
            let label = "\(line)" as NSString
            let size = label.size(withAttributes: attributes)
            label.draw(at: NSPoint(x: ruleThickness - size.width - 6, y: y + (lineRect.height - size.height) / 2), withAttributes: attributes)
            line += 1
            index = NSMaxRange(lineRange)
            if lineRange.length == 0 { break }
        }
    }
}
