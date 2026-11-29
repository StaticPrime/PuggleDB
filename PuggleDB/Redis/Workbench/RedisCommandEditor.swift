import AppKit
import PuggleDBKit
import SwiftUI

/// Somewhere the Command Helper's Insert writes a command: the Workbench editor or the CLI's input line.
@MainActor
protocol RedisCommandTarget: AnyObject {
    /// Inserts a command's template at the caret (over the selection), with its first placeholder selected.
    func insert(_ template: RedisCommandDoc.Template)
}

/// What's wrong with the command an editor underlines: one that couldn't be read, or the first that failed.
struct RedisCommandProblem: Equatable {
    /// Where it is in the script; nil once that text is edited.
    var range: NSRange?
    var message: String
}

/// What the command editor works with: a Workbench, or the Search tab's query page. Each keeps the editor's text and
/// selection, its own Undo, the command it underlines, and says what completions know.
@MainActor
protocol RedisCommandEditorModel: AnyObject {
    var connection: RedisOpenConnection { get }
    /// The editor's text: one command per line (an indented line continues the one above).
    var script: String { get set }
    /// The editor's selection (the caret, when empty).
    var editorSelection: NSRange { get set }
    /// The editor's own Undo, apart from the window's.
    var editorUndoManager: UndoManager { get }
    /// The editor, while it's on screen.
    var editor: RedisCommandTextView? { get set }
    var problem: RedisCommandProblem? { get set }
    /// The server's commands, once read.
    var catalog: RedisCommandCatalog? { get }
    /// What completions know; nil until the server's commands are read.
    func completionContext() -> RedisCompletionContext?
    /// The Command Helper follows the command at the caret.
    func followCommand(named name: String)
    /// The editor took the keyboard: the Command Helper's Insert writes there.
    func commandTargetChanged(to target: any RedisCommandTarget)
}

extension RedisWorkbenchModel: RedisCommandEditorModel {}

/// The Workbench's editor (and the Search tab's query page's): commands colored as they're typed (`RedisCommandSyntax`,
/// from the server's own catalog), line numbers, brackets and quotes closed (or wrapped around the selection), `//`
/// comments toggled with ⌥⌘/, completions under the caret (⌃Space or Esc, and by themselves while a command's name is
/// typed), the command's syntax above the line with the argument the caret is at highlighted, the command Run would
/// run tinted, and the command that failed underlined. It keeps its own Undo.
struct RedisCommandEditor: NSViewRepresentable {
    let model: any RedisCommandEditorModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        let textView = RedisCommandTextView()
        textView.coordinator = context.coordinator
        textView.font = Theme.codeFont(12.5)
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.backgroundColor = Theme.surfaceNS
        textView.insertionPointColor = Theme.accentNS
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.delegate = context.coordinator
        textView.string = model.script
        textView.setAccessibilityLabel("Commands")
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        scroll.verticalRulerView = LineNumberRuler(textView: textView)
        scroll.clipsToBounds = true
        context.coordinator.textView = textView
        model.editor = textView
        let selection = model.editorSelection
        if NSMaxRange(selection) <= (model.script as NSString).length { textView.setSelectedRange(selection) }
        context.coordinator.highlight()
        context.coordinator.loadCatalog()
        DispatchQueue.main.async { textView.window?.makeFirstResponder(textView) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? RedisCommandTextView else { return }
        let coordinator = context.coordinator
        if textView.string != model.script {
            // The script was replaced (history, a saved query): the editor takes it, caret at the end.
            textView.string = model.script
            let end = (model.script as NSString).length
            textView.setSelectedRange(NSRange(location: end, length: 0))
            scroll.verticalRulerView?.needsDisplay = true
            coordinator.highlight()
        } else if model.problem != coordinator.shownProblem {
            coordinator.highlight()
        }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.completions.hide()
        coordinator.hint.hide()
        if coordinator.model.editor === coordinator.textView { coordinator.model.editor = nil }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        let model: any RedisCommandEditorModel
        weak var textView: RedisCommandTextView?
        let completions = RedisCompletionList()
        let hint = RedisSignatureHint()
        /// The problem the underline shows, to know when it changed.
        private(set) var shownProblem: RedisCommandProblem?
        /// The command tinted as Run's.
        private var tintedRange: NSRange?
        /// Coloring (or the tint) waiting for typing to pause, in a long script, and whether it's coloring.
        private var pending: DispatchWorkItem?
        private var needsColoring = false
        /// The catalog the colors were drawn with, to draw them again once it's read.
        private var coloredWith: RedisCommandCatalog?
        /// Longer scripts are colored once typing pauses rather than at each key.
        static let longScript = 60_000

        init(model: any RedisCommandEditorModel) {
            self.model = model
            super.init()
            completions.onChoose = { [weak self] item in self?.choose(item) }
        }

        /// The editor keeps its own Undo, apart from the window's.
        func undoManager(for view: NSTextView) -> UndoManager? { model.editorUndoManager }

        /// Reads the server's commands for coloring and completions, then colors again.
        func loadCatalog() {
            guard model.catalog == nil else { return }
            Task { [weak self] in
                guard let self, await RedisCommandKnowledge.shared.loadCatalog(for: self.model.connection) != nil else { return }
                self.highlight()
            }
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

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView else { return }
            model.editorSelection = textView.selectedRange()
            if (textView.string as NSString).length > Self.longScript {
                later(coloring: false)
            } else {
                tintCommand()
            }
            updateAssists(typed: nil)
        }

        /// Keeps the underline on what it marks as the text around it changes, and drops it when that's edited.
        func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString text: String?) -> Bool {
            guard let problem = model.problem, let marked = problem.range else { return true }
            let delta = ((text ?? "") as NSString).length - range.length
            if NSMaxRange(range) <= marked.location {
                model.problem?.range = NSRange(location: marked.location + delta, length: marked.length)
            } else if range.location < NSMaxRange(marked) {
                model.problem?.range = nil
            }
            shownProblem = model.problem
            return true
        }

        /// Colors or tints once typing or moving the caret has paused for a moment.
        private func later(coloring: Bool) {
            needsColoring = needsColoring || coloring
            pending?.cancel()
            let item = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.needsColoring { self.highlight() } else { self.tintCommand() }
                }
            }
            pending = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: item)
        }

        /// Colors the commands by their tokens, and underlines the command that failed.
        func highlight() {
            guard let textView, let storage = textView.textStorage else { return }
            let catalog = model.catalog
            coloredWith = catalog
            // The editor's own font, not `textView.font`: that's the first character's, which text put into an empty
            // editor may not have had.
            let font = Theme.codeFont(12.5)
            let bold = Theme.codeFont(12.5, .semibold)
            let all = NSRange(location: 0, length: storage.length)
            storage.beginEditing()
            storage.setAttributes([.font: font, .foregroundColor: Theme.textPrimaryNS], range: all)
            for token in RedisCommandSyntax.tokens(in: storage.string, catalog: catalog) where NSMaxRange(token.range) <= storage.length {
                storage.addAttribute(.foregroundColor, value: RedisCommandSyntax.color(token.kind), range: token.range)
                if token.kind == .command { storage.addAttribute(.font, value: bold, range: token.range) }
            }
            if let range = model.problem?.range, NSMaxRange(range) <= storage.length, range.length > 0 {
                storage.addAttributes([.underlineStyle: NSUnderlineStyle.thick.rawValue | NSUnderlineStyle.patternDot.rawValue,
                                       .underlineColor: Theme.dangerNS], range: range)
            }
            storage.endEditing()
            shownProblem = model.problem
            needsColoring = false
            textView.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: all)
            tintedRange = nil
            tintCommand()
        }

        /// A light tint on the command Run would run, when the editor holds more than one and nothing is selected.
        private func tintCommand() {
            guard let textView, let layoutManager = textView.layoutManager else { return }
            let length = (textView.string as NSString).length
            var range: NSRange?
            if textView.selectedRange().length == 0 {
                let script = RedisScript(textView.string)
                if script.commands.count > 1 { range = script.command(atOffset: textView.selectedRange().location)?.range }
            }
            guard range != tintedRange else { return }
            if let old = tintedRange, NSMaxRange(old) <= length {
                layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: old)
            }
            tintedRange = range
            if let range, NSMaxRange(range) <= length {
                layoutManager.addTemporaryAttribute(.backgroundColor, value: Self.commandTint, forCharacterRange: range)
            }
        }

        private static let commandTint = Theme.dynamicNS(light: 0x0A8AC9, dark: 0x3DC3F2, lightAlpha: 0.07, darkAlpha: 0.10)

        // MARK: Completions and hints

        /// The caret's line, in screen coordinates.
        private func caretLine() -> NSRect? {
            guard let textView, let window = textView.window, let layoutManager = textView.layoutManager, let container = textView.textContainer else {
                return nil
            }
            let caret = textView.selectedRange().location
            let glyphRange = layoutManager.glyphRange(forCharacterRange: NSRange(location: min(caret, (textView.string as NSString).length), length: 0),
                                                      actualCharacterRange: nil)
            var rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: container)
            if rect.height == 0 { rect.size.height = textView.font.map { layoutManager.defaultLineHeight(for: $0) } ?? 16 }
            rect.origin.x += textView.textContainerOrigin.x
            rect.origin.y += textView.textContainerOrigin.y
            let inWindow = textView.convert(rect, to: nil)
            return window.convertToScreen(inWindow)
        }

        /// Shows the completions at the caret (⌃Space, Esc), or, when only typing asked, only those worth popping up for: a
        /// command's or subcommand's name being typed, an index, or a field after `@`.
        func showCompletions(explicit: Bool) {
            guard let textView, let window = textView.window, textView.window?.firstResponder === textView else { return }
            guard let context = model.completionContext() else {
                completions.hide()
                if explicit { loadCatalog() }
                return
            }
            let caret = textView.selectedRange()
            guard caret.length == 0 else { return completions.hide() }
            let found = RedisCompletion.completions(in: textView.string, cursor: caret.location, context: context)
            requestFields(at: caret.location)
            var items = found.items
            if !explicit, !completions.isVisible {
                let popsUp: Set<RedisCompletionItem.Kind> = [.command, .subcommand, .index, .field]
                guard let first = items.first, popsUp.contains(first.kind), found.range.length > 0 || first.kind != .command else {
                    return completions.hide()
                }
            }
            // A word typed in full, alone in the list, needs no list.
            if items.count == 1, let only = items.first,
               (textView.string as NSString).substring(with: found.range).caseInsensitiveCompare(only.text.trimmingCharacters(in: .whitespaces)) == .orderedSame {
                items = []
            }
            guard !items.isEmpty, let line = caretLine() else { return completions.hide() }
            completionRange = found.range
            completions.show(items, under: line, over: window)
        }

        /// The range of the word the shown completions replace.
        private var completionRange: NSRange?

        /// Puts a completion in place of the word being typed, selecting the part to type over (a field's `{tag}`).
        func choose(_ item: RedisCompletionItem) {
            guard let textView, let range = completionRange, NSMaxRange(range) <= (textView.string as NSString).length else { return }
            completions.hide()
            guard textView.shouldChangeText(in: range, replacementString: item.text) else { return }
            textView.textStorage?.replaceCharacters(in: range, with: item.text)
            textView.didChangeText()
            if let placeholder = item.placeholder {
                textView.setSelectedRange(NSRange(location: range.location + placeholder.location, length: placeholder.length))
            } else {
                textView.setSelectedRange(NSRange(location: range.location + (item.text as NSString).length, length: 0))
            }
            // A container's name brings its subcommands.
            if item.kind == .command, let doc = model.catalog?.doc(named: item.label), !doc.subcommands.isEmpty, !item.label.contains(" ") {
                DispatchQueue.main.async { [weak self] in self?.showCompletions(explicit: true) }
            }
        }

        /// Asks for the fields of the index the command at the caret names, once, so a later completion has them.
        private func requestFields(at caret: Int) {
            guard model.connection.capabilities.search, let textView else { return }
            guard let command = RedisScript(textView.string).command(atOffset: caret), command.name.hasPrefix("FT."),
                  let index = RedisSearchCompletion.indexName(in: command.arguments),
                  RedisCommandKnowledge.shared.indexFields(index, for: model.connection) == nil else { return }
            Task { [weak self] in
                guard let self, await RedisCommandKnowledge.shared.loadIndexFields(index, for: self.model.connection) != nil,
                      self.completions.isVisible else { return }
                self.showCompletions(explicit: true)
            }
        }

        /// After typing or moving the caret: the argument hint follows the command at the caret, the Command Helper too, and
        /// the completions follow the word being typed.
        func updateAssists(typed: String?) {
            guard let textView, let window = textView.window, window.firstResponder === textView else {
                completions.hide()
                hint.hide()
                return
            }
            if model.catalog != nil, coloredWith == nil { highlight() }
            let caret = textView.selectedRange()
            if let catalog = model.catalog, caret.length == 0,
               let help = RedisCompletion.signatureHelp(in: textView.string, cursor: caret.location, catalog: catalog) {
                model.followCommand(named: help.command)
                if help.syntax.count > help.command.count, let line = caretLine(), !hintDismissed {
                    hint.show(help, above: line, over: window)
                } else {
                    hint.hide()
                }
            } else {
                hint.hide()
                hintDismissed = false
            }
            if let typed {
                let wordCharacter = typed.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "._-@:".unicodeScalars.contains($0) }
                if wordCharacter || (typed == " " && completions.isVisible == false) {
                    showCompletions(explicit: false)
                } else {
                    completions.hide()
                }
            } else if completions.isVisible {
                // The caret moved: the list follows only while it's still in the word.
                if let range = completionRange, caret.length == 0, caret.location >= range.location,
                   caret.location <= NSMaxRange(range) + 1 {
                    showCompletions(explicit: true)
                } else {
                    completions.hide()
                }
            }
        }

        /// Esc hid the hint: it stays hidden until the caret leaves the command.
        var hintDismissed = false

        func hideAssists() {
            completions.hide()
            hint.hide()
        }

        /// Whether a key goes to the completions list: ↑, ↓, Return, Tab and Esc while it shows.
        func handleListKey(_ event: NSEvent) -> Bool {
            guard completions.isVisible else { return false }
            switch event.keyCode {
            case 125: completions.move(1)
            case 126: completions.move(-1)
            case 121: completions.move(8)
            case 116: completions.move(-8)
            case 36, 76, 48: completions.chooseSelected()
            case 53: completions.hide()
            default: return false
            }
            return true
        }
    }
}

/// The Workbench editor's text view: closes brackets and quotes, shows completions on ⌃Space or Esc and while a command's
/// name is typed, keeps a continuing line's indentation, makes Comment changes that Undo takes back, and takes a command
/// from the Command Helper.
final class RedisCommandTextView: NSTextView, RedisCommandTarget {
    weak var coordinator: RedisCommandEditor.Coordinator?

    override func keyDown(with event: NSEvent) {
        if coordinator?.handleListKey(event) == true { return }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // ⌃Space shows completions, as in other code editors.
        if event.keyCode == 49, modifiers == .control {
            coordinator?.showCompletions(explicit: true)
            return
        }
        if event.keyCode == 53, coordinator?.hint.isVisible == true, modifiers.isEmpty {
            coordinator?.hint.hide()
            coordinator?.hintDismissed = true
            return
        }
        super.keyDown(with: event)
    }

    /// Esc and F5: PuggleDB's completions, not AppKit's word list.
    override func complete(_ sender: Any?) {
        coordinator?.showCompletions(explicit: true)
    }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { coordinator?.model.commandTargetChanged(to: self) }
        return became
    }

    override func resignFirstResponder() -> Bool {
        coordinator?.hideAssists()
        return super.resignFirstResponder()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.willBeginSheetNotification, object: nil)
        guard let window else {
            coordinator?.hideAssists()
            return
        }
        // A sheet, or another window in front, takes the completions and the hint away.
        NotificationCenter.default.addObserver(self, selector: #selector(windowStoppedTyping(_:)), name: NSWindow.didResignKeyNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(windowStoppedTyping(_:)), name: NSWindow.willBeginSheetNotification, object: window)
    }

    @objc private func windowStoppedTyping(_ notification: Notification) {
        coordinator?.hideAssists()
    }

    private static let pairs: [Character: Character] = ["(": ")", "[": "]", "{": "}", "'": "'", "\"": "\""]

    override func insertText(_ string: Any, replacementRange: NSRange) {
        guard let typed = string as? String, typed.count == 1, let character = typed.first else {
            super.insertText(string, replacementRange: replacementRange)
            return
        }
        let text = self.string as NSString
        let selection = selectedRange()
        let caret = selection.location
        // A bracket or quote typed over a selection goes around it.
        if let closer = Self.pairs[character], selection.length > 0, replacementRange.location == NSNotFound {
            let inner = text.substring(with: selection)
            let wrapped = String(character) + inner + String(closer)
            if shouldChangeText(in: selection, replacementString: wrapped) {
                textStorage?.replaceCharacters(in: selection, with: wrapped)
                didChangeText()
                setSelectedRange(NSRange(location: selection.location + 1, length: (inner as NSString).length))
            }
            return
        }
        let next = caret < text.length ? Character(UnicodeScalar(text.character(at: caret)) ?? " ") : " "
        if Self.pairs.values.contains(character), next == character, selection.length == 0 {
            setSelectedRange(NSRange(location: caret + 1, length: 0))
            coordinator?.updateAssists(typed: typed)
            return
        }
        if let closer = Self.pairs[character], selection.length == 0, next.isWhitespace || ")]};".contains(next) || caret >= text.length {
            // A quote right after a letter is an apostrophe, not a string's start.
            let previous = caret > 0 ? Character(UnicodeScalar(text.character(at: caret - 1)) ?? " ") : " "
            if !"'\"".contains(character) || !(previous.isLetter || previous.isNumber) {
                super.insertText(String(character) + String(closer), replacementRange: replacementRange)
                setSelectedRange(NSRange(location: caret + 1, length: 0))
                coordinator?.updateAssists(typed: typed)
                return
            }
        }
        super.insertText(string, replacementRange: replacementRange)
        coordinator?.updateAssists(typed: typed)
    }

    override func deleteBackward(_ sender: Any?) {
        super.deleteBackward(sender)
        if coordinator?.completions.isVisible == true { coordinator?.showCompletions(explicit: true) }
    }

    override func insertNewline(_ sender: Any?) {
        // A line that continues a command (indented) keeps its indentation; a new command starts at the margin.
        let text = string as NSString
        let caret = selectedRange().location
        let lineStart = text.lineRange(for: NSRange(location: caret, length: 0)).location
        let line = text.substring(with: NSRange(location: lineStart, length: caret - lineStart))
        let indent = String(line.prefix { $0 == " " || $0 == "\t" })
        super.insertNewline(sender)
        if !indent.isEmpty, indent.count < line.count { super.insertText(indent, replacementRange: selectedRange()) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        let items = [
            NSMenuItem(title: selectedRange().length > 0 ? "Run Selection" : "Run", action: #selector(RedisWindowController.runQuery(_:)), keyEquivalent: ""),
            NSMenuItem(title: "Run All", action: #selector(RedisWindowController.runScript(_:)), keyEquivalent: ""),
            NSMenuItem(title: "Comment or Uncomment Lines", action: #selector(RedisWindowController.toggleComment(_:)), keyEquivalent: ""),
            NSMenuItem(title: "Show Completions", action: #selector(NSTextView.complete(_:)), keyEquivalent: ""),
            NSMenuItem.separator(),
        ]
        for (index, item) in items.enumerated() { menu.insertItem(item, at: index) }
        return menu
    }

    // MARK: Inserting and commenting

    /// The Command Helper's Insert: the template at the caret, on a line of its own when the caret's line holds text, its
    /// first placeholder selected.
    func insert(_ template: RedisCommandDoc.Template) {
        let text = string as NSString
        var range = selectedRange()
        var prefix = ""
        let lineRange = text.lineRange(for: NSRange(location: range.location, length: 0))
        let before = text.substring(with: NSRange(location: lineRange.location, length: range.location - lineRange.location))
        if range.length == 0, !before.trimmingCharacters(in: .whitespaces).isEmpty {
            // Not in the middle of a command: after the caret's line.
            let lineEnd = NSMaxRange(lineRange)
            let endsWithNewline = lineEnd > 0 && lineEnd <= text.length && text.character(at: lineEnd - 1) == 0x0A
            range = NSRange(location: endsWithNewline ? lineEnd : text.length, length: 0)
            prefix = endsWithNewline ? "" : "\n"
        }
        replace(range, with: prefix + template.text, actionName: "Insert Command", selecting: false)
        let start = range.location + (prefix as NSString).length
        if let first = template.placeholders.first {
            setSelectedRange(NSRange(location: start + first.range.location, length: first.range.length))
        } else {
            setSelectedRange(NSRange(location: start + (template.text as NSString).length, length: 0))
        }
        window?.makeFirstResponder(self)
    }

    /// Inserts text at the caret as typing would (Undo takes it back).
    func insertCommandText(_ text: String) {
        replace(selectedRange(), with: text, actionName: "Insert Command", selecting: false)
    }

    /// Replaces the whole script as one change that Undo takes back.
    func replaceAll(with text: String) {
        replace(NSRange(location: 0, length: (string as NSString).length), with: text, actionName: "Replace Commands", selecting: false)
    }

    /// `// ` before the lines the selection touches (the caret's line), or taken off when every line has one.
    func toggleComment() {
        let text = string as NSString
        var selection = selectedRange()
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
        let uncomment = filled.allSatisfy { $0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        let indent = filled.map { $0.prefix { $0 == " " || $0 == "\t" }.count }.min() ?? 0
        let changed = lines.map { line -> String in
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return line }
            if uncomment {
                guard let marker = line.range(of: "//") else { return line }
                var after = marker.upperBound
                if after < line.endIndex, line[after] == " " { after = line.index(after: after) }
                return String(line[..<marker.lowerBound]) + String(line[after...])
            }
            let index = line.index(line.startIndex, offsetBy: indent)
            return String(line[..<index]) + "// " + String(line[index...])
        }
        replace(range, with: changed.joined(separator: "\n") + (endsWithNewline ? "\n" : ""), actionName: uncomment ? "Uncomment" : "Comment", selecting: true)
    }

    /// Replaces text the way typing would, so Undo takes it back.
    private func replace(_ range: NSRange, with replacement: String, actionName: String, selecting: Bool) {
        guard shouldChangeText(in: range, replacementString: replacement) else { return }
        // In the editor's font, which text put into an empty editor wouldn't have otherwise; coloring follows.
        let attributes: [NSAttributedString.Key: Any] = [.font: Theme.codeFont(12.5), .foregroundColor: Theme.textPrimaryNS]
        textStorage?.replaceCharacters(in: range, with: NSAttributedString(string: replacement, attributes: attributes))
        didChangeText()
        undoManager?.setActionName(actionName)
        let length = (replacement as NSString).length
        setSelectedRange(selecting ? NSRange(location: range.location, length: length)
                         : NSRange(location: min(range.location + length, (string as NSString).length), length: 0))
    }
}
