import AppKit
import PuggleDBKit
import SwiftUI

/// What the shared SQL editor works on: a console’s script, the caret, where the last run went wrong, completions and
/// the kind’s syntax. Every SQL kind’s console model conforms.
@MainActor
protocol RelationalEditorModel: AnyObject {
    /// The script as typed. The editor writes every change here, and takes a script put here (from the history, a
    /// saved query) with the caret at its start.
    var script: String { get set }
    /// Where the caret or the selection is.
    var editorSelection: NSRange { get set }
    /// Where the last statement went wrong, underlined; the editor moves it as the text before it changes and drops it
    /// when it’s edited.
    var editorProblemRange: NSRange? { get set }
    /// The editor’s text view while it’s on screen: Format and Comment go through it, so Undo takes them back.
    var editor: RelationalSQLTextView? { get set }
    /// The editor’s own Undo and Redo, apart from the window’s and the tab’s. The editor is made again each time its
    /// tab is shown, so its actions are cleared when it goes.
    var editorUndoManager: UndoManager { get }
    /// Called with the cursor once the columns completions asked for have loaded, to ask again.
    var onCompletionsReady: ((Int) -> Void)? { get set }
    /// Completions at a cursor (UTF-16 offset), from the catalog as far as it’s loaded.
    func completions(cursor: Int) -> ShellCompletions
    /// The kind’s SQL: coloring, statements and Format.
    var editorSyntax: any RelationalSyntax { get }
}

/// The console’s editor: SQL colored as it’s typed (the kind’s tokens), line numbers, brackets and quotes closed,
/// completions (⌃Space or Esc, or after a dot), the statement Run would run tinted, and where the last statement went
/// wrong underlined in red.
struct RelationalSQLEditor: NSViewRepresentable {
    let model: any RelationalEditorModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        let textView = RelationalSQLTextView()
        textView.coordinator = context.coordinator
        textView.font = Theme.codeFont(12.5)
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.backgroundColor = Theme.surfaceNS
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.delegate = context.coordinator
        textView.string = model.script
        textView.setAccessibilityLabel("SQL")
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        scroll.verticalRulerView = LineNumberRuler(textView: textView)
        scroll.clipsToBounds = true
        context.coordinator.textView = textView
        model.editor = textView
        model.onCompletionsReady = { [weak textView] cursor in
            // Columns came in for the statement being completed: ask again, if the caret is still there.
            guard let textView, textView.window?.firstResponder === textView, textView.selectedRange() == NSRange(location: cursor, length: 0)
            else { return }
            textView.complete(nil)
        }
        let selection = model.editorSelection
        if NSMaxRange(selection) <= (model.script as NSString).length { textView.setSelectedRange(selection) }
        context.coordinator.highlight()
        DispatchQueue.main.async { textView.window?.makeFirstResponder(textView) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView else { return }
        let coordinator = context.coordinator
        if textView.string != model.script {
            // The script was replaced (history, a saved query): the editor takes it, caret at the start.
            textView.string = model.script
            textView.setSelectedRange(NSRange(location: 0, length: 0))
            scroll.verticalRulerView?.needsDisplay = true
            coordinator.highlight()
        } else if model.editorProblemRange != coordinator.shownProblem {
            coordinator.highlight()
        }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        if coordinator.model.editor === coordinator.textView { coordinator.model.editor = nil }
        coordinator.model.editorUndoManager.removeAllActions()
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        let model: any RelationalEditorModel

        /// The editor keeps its own Undo, apart from the tab’s and the window’s.
        func undoManager(for view: NSTextView) -> UndoManager? { model.editorUndoManager }
        weak var textView: RelationalSQLTextView?
        /// The problem’s place the underline shows, to know when it changed.
        private(set) var shownProblem: NSRange?
        /// The statement tinted as Run’s.
        private var tintedRange: NSRange?
        /// Coloring or the tint waiting for typing to pause, in a long script, and whether it’s coloring.
        private var pending: DispatchWorkItem?
        private var needsColoring = false
        /// Longer scripts are colored once typing pauses rather than at each key.
        private static let longScript = 60_000

        init(model: any RelationalEditorModel) {
            self.model = model
        }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            model.script = textView.string
            if (textView.string as NSString).length > Self.longScript {
                later(coloring: true)
            } else {
                highlight()
            }
            textView.enclosingScrollView?.verticalRulerView?.needsDisplay = true
        }

        /// Colors the script (or only tints Run’s statement) once typing or moving the caret has paused for a moment.
        private func later(coloring: Bool) {
            needsColoring = needsColoring || coloring
            pending?.cancel()
            let item = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.needsColoring { self.highlight() } else { self.tintStatement() }
                }
            }
            pending = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
        }

        /// Keeps the underline on what it marks as the text around it changes, and drops it when that’s edited.
        func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString text: String?) -> Bool {
            guard let marked = model.editorProblemRange else { return true }
            let delta = ((text ?? "") as NSString).length - range.length
            if NSMaxRange(range) <= marked.location {
                model.editorProblemRange = NSRange(location: marked.location + delta, length: marked.length)
            } else if range.location < NSMaxRange(marked) {
                model.editorProblemRange = nil
            }
            shownProblem = model.editorProblemRange
            return true
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView else { return }
            model.editorSelection = textView.selectedRange()
            if (textView.string as NSString).length > Self.longScript {
                later(coloring: false)
            } else {
                tintStatement()
            }
        }

        /// Colors the SQL by its tokens, and underlines where the last statement went wrong.
        func highlight() {
            guard let textView, let storage = textView.textStorage else { return }
            let font = textView.font ?? Theme.codeFont(12.5)
            let all = NSRange(location: 0, length: storage.length)
            RelationalSQLColoring.apply(to: storage, syntax: model.editorSyntax, style: .editor, font: font)
            if let range = model.editorProblemRange, NSMaxRange(range) <= storage.length, range.length > 0 {
                storage.addAttributes([.underlineStyle: NSUnderlineStyle.thick.rawValue | NSUnderlineStyle.patternDot.rawValue,
                                       .underlineColor: Theme.dangerNS], range: range)
            }
            shownProblem = model.editorProblemRange
            needsColoring = false
            // The text changed under the tint: it’s put back where Run’s statement is now.
            textView.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: all)
            tintedRange = nil
            tintStatement()
        }

        /// A light tint on the statement Run would run, when the script has more than one.
        private func tintStatement() {
            guard let textView, let layoutManager = textView.layoutManager else { return }
            let length = (textView.string as NSString).length
            var range: NSRange?
            let selection = textView.selectedRange()
            if selection.length == 0, model.editorSyntax.statements(in: textView.string).count > 1 {
                range = model.editorSyntax.statement(at: selection.location, in: textView.string)?.range
            }
            guard range != tintedRange else { return }
            if let old = tintedRange, NSMaxRange(old) <= length {
                layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: old)
            }
            tintedRange = range
            if let range, NSMaxRange(range) <= length {
                layoutManager.addTemporaryAttribute(.backgroundColor, value: Self.statementTint, forCharacterRange: range)
            }
        }

        private static let statementTint = Theme.dynamicNS(light: 0x0A8AC9, dark: 0x3DC3F2, lightAlpha: 0.07, darkAlpha: 0.10)

        // MARK: Completions

        func textView(_ textView: NSTextView, completions words: [String], forPartialWordRange charRange: NSRange,
                      indexOfSelectedItem index: UnsafeMutablePointer<Int>?) -> [String] {
            let completions = model.completions(cursor: textView.selectedRange().location)
            index?.pointee = -1
            var seen: Set<String> = []
            return completions.items.map(\.text).filter { seen.insert($0).inserted }
        }
    }
}

/// The console editor’s text view: closes brackets and quotes, offers completions after a dot or on ⌃Space, keeps a
/// new line’s indentation, and makes Format and Comment changes that Undo takes back.
final class RelationalSQLTextView: NSTextView {
    weak var coordinator: RelationalSQLEditor.Coordinator?

    override var rangeForUserCompletion: NSRange {
        coordinator?.model.completions(cursor: selectedRange().location).range ?? super.rangeForUserCompletion
    }

    override func keyDown(with event: NSEvent) {
        // ⌃Space shows completions, as in other code editors.
        if event.keyCode == 49, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .control {
            complete(nil)
            return
        }
        super.keyDown(with: event)
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        guard let typed = string as? String, typed.count == 1, let character = typed.first else {
            return super.insertText(string, replacementRange: replacementRange)
        }
        let pairs: [Character: Character] = ["(": ")", "[": "]", "'": "'", "\"": "\""]
        let text = self.string as NSString
        let caret = selectedRange().location
        let next = caret < text.length ? Character(UnicodeScalar(text.character(at: caret)) ?? " ") : " "
        if pairs.values.contains(character), next == character, selectedRange().length == 0 {
            setSelectedRange(NSRange(location: caret + 1, length: 0))
            return
        }
        if let closer = pairs[character], selectedRange().length == 0, next.isWhitespace || ")];,".contains(next) || caret >= text.length {
            // A quote right after a letter is an apostrophe or a name’s end, not a string’s start.
            let previous = caret > 0 ? Character(UnicodeScalar(text.character(at: caret - 1)) ?? " ") : " "
            if character == "(" || !(previous.isLetter || previous.isNumber) {
                super.insertText(String(character) + String(closer), replacementRange: replacementRange)
                setSelectedRange(NSRange(location: caret + 1, length: 0))
                return
            }
        }
        super.insertText(string, replacementRange: replacementRange)
        if character == "." {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window?.firstResponder === self else { return }
                if !(self.coordinator?.model.completions(cursor: self.selectedRange().location).items.isEmpty ?? true) { self.complete(nil) }
            }
        }
    }

    override func insertNewline(_ sender: Any?) {
        // A new line keeps the indentation of the one before, one level deeper after an opening parenthesis.
        let text = string as NSString
        let caret = selectedRange().location
        let lineStart = text.lineRange(for: NSRange(location: caret, length: 0)).location
        let line = text.substring(with: NSRange(location: lineStart, length: caret - lineStart))
        var indent = String(line.prefix { $0 == " " || $0 == "\t" })
        if line.trimmingCharacters(in: .whitespaces).last == "(" { indent += "    " }
        super.insertNewline(sender)
        if !indent.isEmpty { super.insertText(indent, replacementRange: selectedRange()) }
    }

    // MARK: Format and Comment

    /// The selection formatted, or the whole script when nothing is selected, as the kind lays SQL out.
    func formatSQL() {
        guard let syntax = coordinator?.model.editorSyntax else { return }
        let text = string as NSString
        let selection = selectedRange()
        let range = selection.length > 0 ? selection : NSRange(location: 0, length: text.length)
        let original = text.substring(with: range)
        let trailing = original.hasSuffix("\n") ? "\n" : ""
        let formatted = syntax.format(original)
        guard formatted != original, formatted + trailing != original else { return }
        replace(range, with: formatted + trailing, actionName: "Format", selecting: selection.length > 0)
    }

    /// `-- ` before the lines the selection touches (the caret’s line), or taken off when every line has one.
    func toggleComment() {
        let text = string as NSString
        var selection = selectedRange()
        // A selection that ends at a line’s start doesn’t take that line in.
        if selection.length > 0, NSMaxRange(selection) > 0, text.character(at: NSMaxRange(selection) - 1) == 0x0A {
            selection.length -= 1
        }
        let range = text.lineRange(for: selection)
        let block = text.substring(with: range)
        var lines = block.components(separatedBy: "\n")
        let endsWithNewline = block.hasSuffix("\n")
        if endsWithNewline { lines.removeLast() }
        let filled = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !filled.isEmpty else { return }
        let uncomment = filled.allSatisfy { $0.trimmingCharacters(in: .whitespaces).hasPrefix("--") }
        let indent = filled.map { $0.prefix { $0 == " " || $0 == "\t" }.count }.min() ?? 0
        let changed = lines.map { line -> String in
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return line }
            if uncomment {
                guard let marker = line.range(of: "--") else { return line }
                var after = marker.upperBound
                if after < line.endIndex, line[after] == " " { after = line.index(after: after) }
                return String(line[..<marker.lowerBound]) + String(line[after...])
            }
            let index = line.index(line.startIndex, offsetBy: indent)
            return String(line[..<index]) + "-- " + String(line[index...])
        }
        let replacement = changed.joined(separator: "\n") + (endsWithNewline ? "\n" : "")
        replace(range, with: replacement, actionName: uncomment ? "Uncomment" : "Comment", selecting: true)
    }

    /// Replaces text the way typing would, so Undo takes it back.
    private func replace(_ range: NSRange, with replacement: String, actionName: String, selecting: Bool) {
        guard shouldChangeText(in: range, replacementString: replacement) else { return }
        textStorage?.replaceCharacters(in: range, with: replacement)
        didChangeText()
        undoManager?.setActionName(actionName)
        let length = (replacement as NSString).length
        setSelectedRange(selecting ? NSRange(location: range.location, length: length) : NSRange(location: min(range.location + length, (string as NSString).length), length: 0))
    }
}
