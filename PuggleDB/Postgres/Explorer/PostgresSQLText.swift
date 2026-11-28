import AppKit
import PuggleDBKit
import SwiftUI

/// Colors PostgreSQL's SQL from the tokens PuggleDBKit reads in it: keywords, names, strings, numbers, comments,
/// functions, types and parameters, in the colors the rest of PuggleDB gives values.
enum PostgresSQLColoring {
    static func color(_ kind: PostgresSQL.TokenKind) -> NSColor {
        switch kind {
        case .keyword: Theme.keyNS
        case .identifier, .quotedIdentifier: Theme.textPrimaryNS
        case .string: Theme.stringNS
        case .number: Theme.numberNS
        case .operator, .punctuation: Theme.punctuationNS
        case .comment: .tertiaryLabelColor
        case .function: Theme.accentNS
        case .type: Theme.objectIdNS
        case .parameter: Theme.boolNS
        }
    }

    /// Colors all of `storage`'s text, in `font`.
    static func apply(to storage: NSTextStorage, font: NSFont) {
        let whole = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        storage.setAttributes([.font: font, .foregroundColor: Theme.textPrimaryNS], range: whole)
        for token in PostgresSQL.tokens(in: storage.string) where NSMaxRange(token.range) <= storage.length {
            storage.addAttribute(.foregroundColor, value: color(token.kind), range: token.range)
        }
        storage.endEditing()
    }
}

/// SQL to read and copy, not to edit: colored as PostgreSQL's, with line numbers (`showsLineNumbers`), Find (⌘F) and
/// lines that scroll sideways rather than wrap (`wraps`).
struct PostgresSQLText: NSViewRepresentable {
    let text: String
    var showsLineNumbers = true
    var wraps = false
    var fontSize: CGFloat = 12.5
    var accessibilityLabel = "SQL"

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.clipsToBounds = true
        scroll.autohidesScrollers = true
        guard let textView = scroll.documentView as? NSTextView else { return scroll }
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.font = Theme.codeFont(fontSize)
        textView.setAccessibilityLabel(accessibilityLabel)
        if showsLineNumbers {
            scroll.hasVerticalRuler = true
            scroll.rulersVisible = true
            scroll.verticalRulerView = LineNumberRuler(textView: textView)
        }
        if !wraps {
            textView.textContainer?.widthTracksTextView = false
            textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
            textView.isHorizontallyResizable = true
            textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
            scroll.hasHorizontalScroller = true
        }
        show(text, in: textView)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView, textView.string != text else { return }
        show(text, in: textView)
        scroll.verticalRulerView?.needsDisplay = true
    }

    /// About how tall `text` is when its lines wrap in a box `width` wide: for sizing a box to its SQL.
    static func height(of text: String, width: CGFloat, fontSize: CGFloat = 12) -> CGFloat {
        let characters = max(Int((width - 22) / (fontSize * 0.6) * 0.92), 20)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).reduce(0) { count, line in
            count + max(1, (line.count + characters - 1) / characters)
        }
        return CGFloat(lines) * (fontSize + 4) + 18
    }

    private func show(_ text: String, in textView: NSTextView) {
        textView.string = text
        if let storage = textView.textStorage {
            PostgresSQLColoring.apply(to: storage, font: Theme.codeFont(fontSize))
        }
    }
}
