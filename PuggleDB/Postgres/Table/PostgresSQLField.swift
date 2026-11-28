import AppKit
import PuggleDBKit
import SwiftUI

/// PostgreSQL's SQL colored by its tokens (`PostgresSQL.tokens`): keywords, strings, numbers, comments, functions,
/// types and parameters, with a problem's place underlined.
enum PostgresTableSQLColoring {
    static func color(_ kind: PostgresSQL.TokenKind) -> NSColor? {
        switch kind {
        case .keyword: Theme.keyNS
        case .string: Theme.stringNS
        case .number: Theme.numberNS
        case .comment: Theme.nullNS
        case .function: Theme.accentNS
        case .type: Theme.objectIdNS
        case .parameter: Theme.dateNS
        case .operator, .punctuation: Theme.punctuationNS
        case .identifier, .quotedIdentifier: nil
        }
    }

    static func apply(to storage: NSTextStorage, size: CGFloat = 12, problem: NSRange? = nil) {
        let font = Theme.codeFont(size)
        let bold = Theme.codeFont(size, .semibold)
        let all = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        storage.setAttributes([.font: font, .foregroundColor: Theme.textPrimaryNS], range: all)
        for token in PostgresSQL.tokens(in: storage.string) where NSMaxRange(token.range) <= storage.length {
            guard let color = color(token.kind) else { continue }
            storage.addAttribute(.foregroundColor, value: color, range: token.range)
            if token.kind == .keyword { storage.addAttribute(.font, value: bold, range: token.range) }
        }
        if let problem, storage.length > 0, problem.location <= storage.length {
            let length = min(problem.length, storage.length - problem.location)
            let marked = length > 0 ? NSRange(location: problem.location, length: length)
                : NSRange(location: max(min(problem.location, storage.length) - 1, 0), length: 1)
            storage.addAttributes([.underlineStyle: NSUnderlineStyle.thick.rawValue | NSUnderlineStyle.patternDot.rawValue,
                                   .underlineColor: Theme.dangerNS], range: marked)
        }
        storage.endEditing()
    }
}

/// A filter bar field for SQL: colored as it's typed, its problem underlined, Return runs (Shift-Return adds a line),
/// brackets and quotes closed as they're typed, ⌥⎋ completes column names, and it grows with what's typed.
struct PostgresSQLField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var problem: NSRange?
    /// Names ⌥⎋ completes: the table's columns.
    var completions: [String] = []
    var accessibilityLabel: String
    var onSubmit: () -> Void
    var onEdit: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> CodeFieldContainer {
        let container = CodeFieldContainer(maxLines: 4)
        container.textView.delegate = context.coordinator
        container.textView.placeholder = placeholder
        container.textView.onSubmit = { [weak coordinator = context.coordinator] in coordinator?.parent.onSubmit() }
        container.textView.setAccessibilityLabel(accessibilityLabel)
        container.textView.string = text
        container.hasError = problem != nil
        context.coordinator.highlight(container.textView)
        return container
    }

    func updateNSView(_ container: CodeFieldContainer, context: Context) {
        let coordinator = context.coordinator
        let problemChanged = coordinator.parent.problem != problem
        coordinator.parent = self
        if container.textView.placeholder != placeholder {
            container.textView.placeholder = placeholder
            container.textView.needsDisplay = true
        }
        container.hasError = problem != nil
        if container.textView.string != text {
            container.textView.string = text
            coordinator.highlight(container.textView)
            container.invalidateIntrinsicContentSize()
        } else if problemChanged {
            coordinator.highlight(container.textView)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: PostgresSQLField

        init(_ parent: PostgresSQLField) {
            self.parent = parent
        }

        func highlight(_ textView: NSTextView) {
            guard let storage = textView.textStorage else { return }
            PostgresTableSQLColoring.apply(to: storage, problem: parent.problem)
            textView.typingAttributes = [.font: Theme.codeFont(12), .foregroundColor: Theme.textPrimaryNS]
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            highlight(textView)
            parent.text = textView.string
            parent.onEdit()
            (textView.enclosingScrollView?.superview as? CodeFieldContainer)?.invalidateIntrinsicContentSize()
        }

        func textView(_ textView: NSTextView, completions words: [String], forPartialWordRange charRange: NSRange,
                      indexOfSelectedItem index: UnsafeMutablePointer<Int>?) -> [String] {
            let partial = (textView.string as NSString).substring(with: charRange).lowercased()
            return parent.completions.filter { $0.lowercased().hasPrefix(partial) }.map(PostgresSQL.quoteIdentifier)
        }
    }
}

/// SQL to read, colored, in a scrolling view that can be selected and copied: the changes' preview.
struct PostgresReadOnlySQLView: NSViewRepresentable {
    let sql: String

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
        if let storage = textView.textStorage { PostgresTableSQLColoring.apply(to: storage, size: 12.5) }
    }
}
