import AppKit
import PuggleDBKit
import SwiftUI

/// A filter bar field for SQL: colored by the kind’s syntax as it’s typed, its problem underlined, Return runs
/// (Shift-Return adds a line), brackets and quotes closed as they’re typed, ⌥⎋ completes column names (quoted as the
/// kind quotes them), and it grows with what’s typed.
struct RelationalSQLField: NSViewRepresentable {
    @Binding var text: String
    let syntax: any RelationalSyntax
    var placeholder: String
    var problem: NSRange?
    /// Names ⌥⎋ completes: the table’s columns.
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

    /// Colors the field as it’s typed into, and completes column names.
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: RelationalSQLField

        init(_ parent: RelationalSQLField) {
            self.parent = parent
        }

        func highlight(_ textView: NSTextView) {
            guard let storage = textView.textStorage else { return }
            RelationalSQLColoring.apply(to: storage, syntax: parent.syntax, style: .field, font: Theme.codeFont(12), problem: parent.problem)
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
            return parent.completions.filter { $0.lowercased().hasPrefix(partial) }.map(parent.syntax.quoteIdentifier)
        }
    }
}
