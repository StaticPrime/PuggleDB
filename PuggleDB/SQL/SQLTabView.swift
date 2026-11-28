import AppKit
import PuggleDBKit
import SwiftUI

/// A SQL tab: the database and the commands along the top, the SQL editor, and below it the last statement's results
/// with Explain and Query Code (the MongoDB query it became).
struct SQLTabView: View {
    @Bindable var model: SQLTabModel
    let app: AppModel
    @State private var showsHistory = false

    var body: some View {
        VStack(spacing: 0) {
            ToolHeader(connection: model.connection, database: model.database, tool: "SQL") {
                Menu {
                    ForEach((model.connection.databases ?? []).map(\.name), id: \.self) { name in
                        Button(name) { model.database = name }
                    }
                } label: {
                    Label(model.database, systemImage: "cylinder")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("The database the statements run on")
                BarButton(title: "Run", symbol: "play.fill", help: "Run the statement at the cursor, or the selection (⌘↩)", isProminent: true) {
                    model.runStatement()
                }
                BarButton(title: "Explain", symbol: "list.bullet.indent", help: "Show how the server runs the statement (⇧⌘E)") { model.explain() }
                BarButton(symbol: "stop.fill", help: "Stop (⌘.)", isDisabled: !model.isRunning) { model.stop() }
                BarButton(symbol: "clock.arrow.circlepath", help: "SQL History") { showsHistory = true }
                    .popover(isPresented: $showsHistory, arrowEdge: .bottom) {
                        QueryHistoryList(queries: app.queries, kind: .sql, database: model.database, collection: nil, hostWindow: model.hostWindow) { entry in
                            if case .sql(let text) = entry.body { model.script = text }
                            showsHistory = false
                        }
                    }
                Menu {
                    Button("Save Query…") { save() }
                    Divider()
                    Button("Open in Aggregation Editor") { openInAggregationEditor() }
                        .disabled(model.translation == nil)
                    Button("Open in Shell") { openInShell() }
                        .disabled(model.translation == nil)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Save the SQL, or open what it became in the aggregation editor or a shell")
            }
            Divider()
            VSplitView {
                SQLEditor(model: model)
                    .frame(minHeight: 120, idealHeight: 200)
                VStack(spacing: 0) {
                    if let problem = model.problem {
                        NoticeBar(text: problem.message)
                        Divider()
                    }
                    if let results = model.results {
                        ResultsArea(model: results, app: app)
                    } else {
                        EmptyStateView(symbol: "text.word.spacing", title: "SQL",
                                       message: "Write a SELECT statement and press ⌘↩ to run it. Joins, GROUP BY, HAVING, DISTINCT, LIKE and functions are translated into MongoDB queries, shown in Query Code.")
                    }
                }
                .frame(minHeight: 200, maxHeight: .infinity)
            }
        }
        .background(Theme.surface)
    }

    private func save() {
        SaveQuerySheet.show(body: .sql(model.script), target: model.target, existing: model.savedQueryID,
                            suggestedName: model.translation.map { "\($0.collection) SQL" } ?? "SQL query", queries: app.queries, over: model.hostWindow) { id in
            model.markSaved(as: id)
        }
    }

    private func openInAggregationEditor() {
        guard let translation = model.translation else { return }
        let namespace = CollectionNamespace(database: model.database, collection: translation.collection)
        switch translation.query {
        case .find(let spec):
            model.connection.workspace?.openAggregation(namespace, in: model.connection, query: AggregationQuery(find: spec))
        case .aggregate(let pipeline, let options):
            model.connection.workspace?.openAggregation(namespace, in: model.connection,
                                                        query: AggregationQuery(stages: pipeline.map(PipelineStage.init(document:)), options: options))
        }
    }

    private func openInShell() {
        guard let translation = model.translation else { return }
        let code = QueryCode.generate(translation.queryCodeInput(database: model.database), language: .shell)
        model.connection.workspace?.openShell(in: model.connection, database: model.database, script: code)
    }
}

/// The SQL editor: SQL colored as it's typed, with line numbers, completions (⌃Space or Esc, or after a dot), and
/// the place a statement went wrong underlined.
struct SQLEditor: NSViewRepresentable {
    let model: SQLTabModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        let textView = SQLTextView()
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
        context.coordinator.highlight()
        DispatchQueue.main.async { textView.window?.makeFirstResponder(textView) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView else { return }
        if textView.string != model.script {
            textView.string = model.script
            scroll.verticalRulerView?.needsDisplay = true
        }
        context.coordinator.highlight()
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        let model: SQLTabModel
        weak var textView: NSTextView?

        init(model: SQLTabModel) {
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

        /// Colors the SQL by its tokens, and underlines where the last statement went wrong.
        func highlight() {
            guard let textView, let storage = textView.textStorage else { return }
            let font = textView.font ?? Theme.codeFont(12.5)
            let all = NSRange(location: 0, length: storage.length)
            storage.beginEditing()
            storage.setAttributes([.font: font, .foregroundColor: Theme.textPrimaryNS], range: all)
            for token in SQLTokenizer.tokens(in: storage.string) where NSMaxRange(token.range) <= storage.length {
                guard let color = Self.color(token.kind) else { continue }
                storage.addAttribute(.foregroundColor, value: color, range: token.range)
                if token.kind == .keyword {
                    storage.addAttribute(.font, value: Theme.codeFont(12.5, .semibold), range: token.range)
                }
            }
            if let range = model.problem?.range, NSMaxRange(range) <= storage.length {
                let marked = range.length > 0 ? range : NSRange(location: max(range.location - 1, 0), length: min(1, storage.length))
                storage.addAttributes([.underlineStyle: NSUnderlineStyle.thick.rawValue | NSUnderlineStyle.patternDot.rawValue,
                                       .underlineColor: Theme.dangerNS], range: marked)
            }
            storage.endEditing()
        }

        private static func color(_ kind: SQLTokenizer.Kind) -> NSColor? {
            switch kind {
            case .keyword: Theme.keyNS
            case .string: Theme.stringNS
            case .number: Theme.numberNS
            case .comment: Theme.nullNS
            case .function: Theme.accentNS
            case .constructor: Theme.objectIdNS
            case .json: Theme.codeNS
            case .quotedIdentifier: Theme.textPrimaryNS
            case .punctuation, .operator: Theme.punctuationNS
            case .identifier: nil
            }
        }

        func textView(_ textView: NSTextView, completions words: [String], forPartialWordRange charRange: NSRange,
                      indexOfSelectedItem index: UnsafeMutablePointer<Int>?) -> [String] {
            let completions = model.completions(cursor: textView.selectedRange().location)
            index?.pointee = -1
            return completions.items.map(\.text)
        }
    }
}

/// The SQL editor's text view: closes brackets and quotes, and offers completions after a dot or on ⌃Space.
final class SQLTextView: NSTextView {
    weak var coordinator: SQLEditor.Coordinator?

    override var rangeForUserCompletion: NSRange {
        coordinator?.model.completions(cursor: selectedRange().location).range ?? super.rangeForUserCompletion
    }

    override func keyDown(with event: NSEvent) {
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
        let pairs: [Character: Character] = ["(": ")", "[": "]", "{": "}", "'": "'", "\"": "\"", "`": "`"]
        let text = self.string as NSString
        let caret = selectedRange().location
        let next = caret < text.length ? Character(UnicodeScalar(text.character(at: caret)) ?? " ") : " "
        if pairs.values.contains(character), next == character, selectedRange().length == 0 {
            setSelectedRange(NSRange(location: caret + 1, length: 0))
            return
        }
        if let closer = pairs[character], selectedRange().length == 0, next.isWhitespace || ")];,".contains(next) || caret >= text.length {
            super.insertText(String(character) + String(closer), replacementRange: replacementRange)
            setSelectedRange(NSRange(location: caret + 1, length: 0))
            return
        }
        super.insertText(string, replacementRange: replacementRange)
        if character == "." {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window?.firstResponder === self else { return }
                if !(self.coordinator?.model.completions(cursor: self.selectedRange().location).items.isEmpty ?? true) { self.complete(nil) }
            }
        }
    }
}
