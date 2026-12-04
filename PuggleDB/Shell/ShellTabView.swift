import AppKit
import PuggleDBKit
import SwiftUI

/// A shell tab: where it is (connection › database) and its commands, the script editor, and below it the raw
/// output and a tab for each result.
struct ShellTabView: View {
    let model: ShellTabModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            ShellHeader(model: model, app: app)
            Divider()
            VSplitView {
                ShellEditor(model: model)
                    .frame(minHeight: 120, idealHeight: 260)
                ShellResults(model: model, app: app)
                    .frame(minHeight: 160, maxHeight: .infinity)
            }
        }
        .background(Theme.surface)
    }
}

private struct ShellHeader: View {
    let model: ShellTabModel
    let app: AppModel
    @State private var showsHistory = false

    var body: some View {
        HStack(spacing: 6) {
            ColorDot(color: Theme.connectionColor(model.connection.profile.color), size: 8)
            Text(model.connection.name).font(.db(12)).foregroundStyle(Theme.textSecondary)
            Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary)
            Image(systemName: "cylinder").font(.system(size: 11)).foregroundStyle(Theme.accent)
            Text(model.database).font(.code(12, .semibold)).foregroundStyle(Theme.textPrimary)
                .help("The database db is; `use <name>` changes it")
            Text("Shell")
                .font(.db(10.5, .semibold))
                .foregroundStyle(Theme.accentText)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(Theme.accent.opacity(0.12)))
            if model.connection.isReadOnly {
                Image(systemName: "lock.fill").font(.system(size: 9)).foregroundStyle(Theme.textTertiary)
                    .help("This connection is read-only: the shell can't change anything")
            }
            Spacer()
            if model.isRunning {
                ProgressView().controlSize(.small)
                BarButton(title: "Stop", symbol: "stop.fill", help: "Stop the Script (⌘.)") { model.stop() }
            } else {
                BarButton(title: "Run", symbol: "play.fill", help: "Run the Statement at the Cursor, or the Selection (⌘↩)", isProminent: true) {
                    model.runStatement(selection: model.editorSelection)
                }
                BarButton(title: "Run Script", symbol: "forward.fill", help: "Run the Whole Script (⇧⌘↩)") { model.runScript() }
            }
            BarDivider().padding(.horizontal, 2)
            IconButton(symbol: "clock.arrow.circlepath", help: "Script History", size: 26, iconSize: 12) { showsHistory = true }
                .popover(isPresented: $showsHistory, arrowEdge: .bottom) {
                    QueryHistoryList(queries: app.queries, kind: .script, database: nil, collection: nil, hostWindow: model.hostWindow) { entry in
                        if case .script(let script) = entry.body { model.script = script }
                        showsHistory = false
                    }
                }
            Menu {
                Button("Save Script…") { save() }
                Button("Save as Task…") {
                    app.tasks.saveNew(.script(ScriptTask(connectionID: model.connection.id, database: model.database, script: model.script)),
                                      suggestedName: "\(model.database) script", over: model.hostWindow)
                }
                .disabled(model.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Restart Shell") { model.restartShell() }
                Button("Clear Output") { model.clearOutput() }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Save the script, restart the shell, or clear its output")
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(Theme.bar)
    }

    private func save() {
        SaveQuerySheet.show(body: .script(model.script), target: model.target, existing: model.savedQueryID, suggestedName: "\(model.database) script",
                            queries: app.queries, over: model.hostWindow) { id in model.markSaved(as: id) }
    }
}

// MARK: - The editor

/// The script: JavaScript colored as it's typed, with line numbers, brackets and quotes closed, and completions
/// (⌃Space or Esc, or after a dot).
struct ShellEditor: NSViewRepresentable {
    let model: ShellTabModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        let textView = ShellTextView()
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
        textView.setAccessibilityLabel("Shell script")
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        scroll.verticalRulerView = LineNumberRuler(textView: textView)
        context.coordinator.textView = textView
        context.coordinator.highlight()
        DispatchQueue.main.async { textView.window?.makeFirstResponder(textView) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView, textView.string != model.script else { return }
        textView.string = model.script
        context.coordinator.highlight()
        scroll.verticalRulerView?.needsDisplay = true
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        let model: ShellTabModel
        weak var textView: NSTextView?
        /// The range the shell's completions replace, while the completion list is up.
        var completionRange: NSRange?

        init(model: ShellTabModel) {
            self.model = model
        }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            model.script = textView.string
            highlight()
            textView.enclosingScrollView?.verticalRulerView?.needsDisplay = true
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView else { return }
            model.editorSelection = textView.selectedRange()
        }

        /// Colors the script by its JavaScript tokens.
        func highlight() {
            guard let textView, let storage = textView.textStorage else { return }
            let font = textView.font ?? Theme.codeFont(12.5)
            let all = NSRange(location: 0, length: storage.length)
            storage.beginEditing()
            storage.setAttributes([.font: font, .foregroundColor: Theme.textPrimaryNS], range: all)
            for token in JavaScriptTokenizer.tokens(in: storage.string) where NSMaxRange(token.range) <= storage.length {
                guard let color = Self.color(token.kind) else { continue }
                storage.addAttribute(.foregroundColor, value: color, range: token.range)
                if token.kind == .keyword || token.kind == .shellCommand {
                    storage.addAttribute(.font, value: Theme.codeFont(12.5, .semibold), range: token.range)
                }
            }
            storage.endEditing()
        }

        static func color(_ kind: JavaScriptTokenizer.Kind) -> NSColor? {
            switch kind {
            case .keyword, .shellCommand: Theme.keyNS
            case .string, .template: Theme.stringNS
            case .number: Theme.numberNS
            case .regex: Theme.regexNS
            case .comment: Theme.nullNS
            case .constructor: Theme.objectIdNS
            case .queryOperator: Theme.accentTextNS
            case .punctuation, .operator: Theme.punctuationNS
            case .identifier: nil
            }
        }

        // MARK: Completions

        func textView(_ textView: NSTextView, completions words: [String], forPartialWordRange charRange: NSRange,
                      indexOfSelectedItem index: UnsafeMutablePointer<Int>?) -> [String] {
            let completions = model.completions(cursor: textView.selectedRange().location)
            completionRange = completions.range
            index?.pointee = -1
            return completions.items.map(\.text)
        }
    }
}

/// The script's text view: closes brackets and quotes, and offers completions after a dot or on ⌃Space.
final class ShellTextView: NSTextView {
    weak var coordinator: ShellEditor.Coordinator?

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
        let pairs: [Character: Character] = ["{": "}", "[": "]", "(": ")", "\"": "\"", "'": "'", "`": "`"]
        let text = self.string as NSString
        let caret = selectedRange().location
        let next = caret < text.length ? Character(UnicodeScalar(text.character(at: caret)) ?? " ") : " "
        if pairs.values.contains(character), next == character, selectedRange().length == 0 {
            setSelectedRange(NSRange(location: caret + 1, length: 0))
            return
        }
        if let closer = pairs[character], selectedRange().length == 0, next.isWhitespace || "}]),;".contains(next) || caret >= text.length {
            super.insertText(String(character) + String(closer), replacementRange: replacementRange)
            setSelectedRange(NSRange(location: caret + 1, length: 0))
            return
        }
        super.insertText(string, replacementRange: replacementRange)
        // After `db.` or `db.orders.`, the names that can follow.
        if character == "." {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window?.firstResponder === self else { return }
                if !(self.coordinator?.model.completions(cursor: self.selectedRange().location).items.isEmpty ?? true) { self.complete(nil) }
            }
        }
    }

    override func insertNewline(_ sender: Any?) {
        // A new line keeps the indentation of the one before, one level deeper after an opening bracket.
        let text = string as NSString
        let caret = selectedRange().location
        let lineStart = text.lineRange(for: NSRange(location: caret, length: 0)).location
        let line = text.substring(with: NSRange(location: lineStart, length: caret - lineStart))
        var indent = String(line.prefix { $0 == " " || $0 == "\t" })
        if let last = line.trimmingCharacters(in: .whitespaces).last, "{[(".contains(last) { indent += "  " }
        super.insertNewline(sender)
        if !indent.isEmpty { super.insertText(indent, replacementRange: selectedRange()) }
    }
}

// MARK: - Output and results

/// Output, then a tab for each result of the last run; each closes on its own.
private struct ShellResults: View {
    let model: ShellTabModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    paneButton(title: "Output", symbol: "text.alignleft", pane: .output, closable: false)
                    ForEach(model.results) { result in
                        paneButton(title: result.title, symbol: "doc.text.magnifyingglass", pane: .result(result.id), closable: true) {
                            model.closeResult(result.id)
                        }
                    }
                }
                .padding(.horizontal, 8)
            }
            .frame(height: 32)
            .background(Theme.bar)
            Divider()
            switch model.pane {
            case .output:
                ShellOutputView(lines: model.output)
            case .result(let id):
                if let result = model.results.first(where: { $0.id == id }) {
                    ResultsArea(model: result.model, app: app)
                        .id(result.id)
                } else {
                    ShellOutputView(lines: model.output)
                }
            }
        }
    }

    private func paneButton(title: String, symbol: String, pane: ShellTabModel.Pane, closable: Bool, close: (() -> Void)? = nil) -> some View {
        let selected = model.pane == pane
        return HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 10))
            Text(title).font(.db(11.5, selected ? .semibold : .regular)).lineLimit(1)
            if closable, let close {
                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                }
                .buttonStyle(.plain)
                .help("Close this result")
            }
        }
        .foregroundStyle(selected ? Theme.textPrimary : Theme.textSecondary)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 6).fill(selected ? Theme.selection : Color.clear))
        .contentShape(Rectangle())
        .onTapGesture { model.pane = pane }
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(title)
    }
}

/// The raw output, as a terminal shows it: what the script printed, statements' values, PuggleDB's notes about the
/// run in gray and errors in red. It can be selected and copied, not edited.
private struct ShellOutputView: NSViewRepresentable {
    let lines: [ShellTabModel.OutputLine]

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let textView = scroll.documentView as? NSTextView else { return scroll }
        textView.isEditable = false
        textView.isSelectable = true
        textView.font = Theme.codeFont(12)
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.backgroundColor = Theme.surfaceNS
        textView.usesFindBar = true
        textView.setAccessibilityLabel("Shell output")
        scroll.borderType = .noBorder
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView, let storage = textView.textStorage else { return }
        let coordinator = context.coordinator
        // New lines are appended; anything else (cleared, trimmed) redraws the lot.
        let shownIDs = coordinator.shownIDs
        let isAppend = lines.count >= shownIDs.count && zip(lines, shownIDs).allSatisfy { $0.id == $1 }
        if !isAppend {
            storage.setAttributedString(NSAttributedString())
            coordinator.shownIDs = []
        }
        let new = lines.dropFirst(coordinator.shownIDs.count)
        guard !new.isEmpty else { return }
        let text = NSMutableAttributedString()
        for line in new {
            let color: NSColor = switch line.kind {
            case .output: Theme.textPrimaryNS
            case .info: Theme.textTertiaryNS
            case .error: Theme.regexNS
            }
            text.append(NSAttributedString(string: line.text + "\n", attributes: [.font: Theme.codeFont(12), .foregroundColor: color]))
        }
        storage.append(text)
        coordinator.shownIDs += new.map(\.id)
        textView.scrollToEndOfDocument(nil)
    }

    final class Coordinator {
        var shownIDs: [UUID] = []
    }
}
