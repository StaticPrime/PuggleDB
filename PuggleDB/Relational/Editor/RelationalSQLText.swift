import AppKit
import PuggleDBKit
import SwiftUI

/// SQL to read and copy, not to edit: colored by the kind’s syntax, with line numbers (`showsLineNumbers`), Find (⌘F)
/// and lines that scroll sideways rather than wrap (`wraps`). A table’s DDL, a review’s statements.
struct RelationalSQLText: NSViewRepresentable {
    let text: String
    let syntax: any RelationalSyntax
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
            RelationalSQLColoring.apply(to: storage, syntax: syntax, style: .text, font: Theme.codeFont(fontSize))
        }
    }
}

/// SQL to read, colored as an administration tool shows it: the statements a sheet is about to run, a query the
/// profiler or the activity list shows. It can be selected and copied, not edited.
struct RelationalSQLPreview: NSViewRepresentable {
    let text: String
    let syntax: any RelationalSyntax
    var wraps = true
    var fontSize: CGFloat = 12

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = !wraps
        guard let textView = scroll.documentView as? NSTextView else { return scroll }
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.font = Theme.codeFont(fontSize)
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.usesFindBar = true
        if !wraps {
            textView.textContainer?.widthTracksTextView = false
            textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            textView.isHorizontallyResizable = true
        }
        show(text, in: textView)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView, textView.string != text else { return }
        show(text, in: textView)
    }

    private func show(_ text: String, in textView: NSTextView) {
        textView.string = text
        if let storage = textView.textStorage {
            RelationalSQLColoring.apply(to: storage, syntax: syntax, style: .preview, font: Theme.codeFont(fontSize))
        }
    }
}

/// SQL to read, colored as a filter bar colors it, in a scrolling view that can be selected and copied: the table
/// tab’s changes, before they’re submitted.
struct RelationalReadOnlySQLView: NSViewRepresentable {
    let sql: String
    let syntax: any RelationalSyntax

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let textView = scroll.documentView as? NSTextView else { return scroll }
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.textContainerInset = NSSize(width: 8, height: 10)
        textView.backgroundColor = Theme.surfaceNS
        textView.usesFindBar = true
        scroll.borderType = .noBorder
        show(sql, in: textView)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView, textView.string != sql else { return }
        show(sql, in: textView)
    }

    private func show(_ sql: String, in textView: NSTextView) {
        textView.string = sql
        if let storage = textView.textStorage {
            RelationalSQLColoring.apply(to: storage, syntax: syntax, style: .field, font: Theme.codeFont(12.5))
        }
    }
}
