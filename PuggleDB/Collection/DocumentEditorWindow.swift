import AppKit
import PuggleDBKit
import SwiftUI

/// The document editors, as sheets on the window: Insert JSON Document, Document JSON Editor, Document JSON Viewer,
/// and the Query JSON Editor. Each is a code editor with line numbers and colors, Validate and Format.
@MainActor
enum DocumentEditorWindow {
    private static var open: [NSWindowController] = []

    static func insert(into model: CollectionTabModel, over window: NSWindow?) {
        let editor = EditorModel(kind: .insert, model: model, text: "{\n  \n}")
        present(editor, over: window)
    }

    static func edit(_ document: BSONDocument, of model: CollectionTabModel, over window: NSWindow?) {
        let ambiguous = ShellSyntax.hasAmbiguousText(document)
        let editor = EditorModel(kind: ambiguous ? .view : .edit, model: model, text: ShellSyntax.formatPretty(document), original: document)
        if ambiguous {
            editor.message = .init(text: "This document holds fields shaped like special values (or a field name twice), so its text wouldn’t read back as the same document. It’s shown read-only so it can’t be changed by mistake.", isError: true)
        }
        present(editor, over: window)
    }

    static func view(_ documents: [BSONDocument], of model: CollectionTabModel, over window: NSWindow?) {
        let text = documents.count == 1 ? ShellSyntax.formatPretty(documents[0]) : CopyText.documents(documents)
        present(EditorModel(kind: .view, model: model, text: text), over: window)
    }

    static func showQueryEditor(for model: CollectionTabModel, over window: NSWindow?) {
        let text = (try? ShellSyntax.parseDocument(model.query.filter)).map(ShellSyntax.formatPretty) ?? model.query.filter
        present(EditorModel(kind: .query, model: model, text: text.isEmpty ? "{\n  \n}" : text), over: window)
    }

    private static func present(_ editor: EditorModel, over window: NSWindow?) {
        let host = NSHostingController(rootView: EditorView(editor: editor))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = editor.kind.title
        sheet.styleMask = [.titled, .closable, .resizable]
        sheet.setContentSize(NSSize(width: 680, height: 560))
        sheet.minSize = NSSize(width: 480, height: 320)
        let controller = NSWindowController(window: sheet)
        open.append(controller)
        editor.close = { [weak controller] in
            guard let controller, let sheetWindow = controller.window else { return }
            if let parent = sheetWindow.sheetParent { parent.endSheet(sheetWindow) } else { sheetWindow.close() }
            open.removeAll { $0 === controller }
        }
        if let window {
            window.beginSheet(sheet)
        } else {
            sheet.center()
            controller.showWindow(nil)
        }
    }
}

/// Opens the Query JSON Editor for a tab.
enum QueryEditorWindow {
    @MainActor static func show(for model: CollectionTabModel) {
        DocumentEditorWindow.showQueryEditor(for: model, over: model.hostWindow)
    }
}

@MainActor
@Observable
final class EditorModel {
    enum Kind {
        case insert, edit, view, query

        var title: String {
            switch self {
            case .insert: "Insert JSON Document"
            case .edit: "Document JSON Editor"
            case .view: "Document JSON Viewer"
            case .query: "Query JSON Editor"
            }
        }
    }

    struct Message: Equatable {
        var text: String
        var isError: Bool
    }

    let kind: Kind
    let model: CollectionTabModel
    var text: String
    let original: BSONDocument?
    var wraps = true
    var message: Message?
    var isWorking = false
    var close: () -> Void = {}

    init(kind: Kind, model: CollectionTabModel, text: String, original: BSONDocument? = nil) {
        self.kind = kind
        self.model = model
        self.text = text
        self.original = original
    }

    var isReadOnly: Bool { kind == .view }

    /// The text as documents: one, or several in a list or one after another (Insert takes several).
    func parsedDocuments() -> Result<[BSONDocument], ShellSyntaxError> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if trimmed.hasPrefix("[") {
                let value = try ShellSyntax.parseValue(trimmed)
                let documents = value.arrayValue?.compactMap(\.documentValue) ?? []
                guard !documents.isEmpty, documents.count == value.arrayValue?.count else {
                    return .failure(ShellSyntaxError(message: "a list here must hold only documents", line: 1, column: 1, utf16Offset: 0))
                }
                return .success(documents)
            }
            return .success([try ShellSyntax.parseDocument(trimmed)])
        } catch {
            return .failure(error)
        }
    }

    func validate() {
        switch parsedDocuments() {
        case .success(let documents):
            message = Message(text: documents.count == 1 ? "The document is valid." : "All \(documents.count) documents are valid.", isError: false)
        case .failure(let error):
            message = Message(text: error.errorDescription ?? "The text isn’t valid.", isError: true)
        }
    }

    func format() {
        switch parsedDocuments() {
        case .success(let documents):
            text = documents.count == 1 ? ShellSyntax.formatPretty(documents[0]) : CopyText.documents(documents)
            message = nil
        case .failure(let error):
            message = Message(text: error.errorDescription ?? "The text isn’t valid.", isError: true)
        }
    }

    /// Add Document, Update or Run; `keepsOpen` is Add & Continue.
    func commit(keepsOpen: Bool = false) {
        let documents: [BSONDocument]
        switch parsedDocuments() {
        case .success(let parsed): documents = parsed
        case .failure(let error):
            message = Message(text: error.errorDescription ?? "The text isn’t valid.", isError: true)
            return
        }
        switch kind {
        case .query:
            model.query.filter = ShellSyntax.format(.document(documents[0]))
            model.queryBarEdited()
            model.run()
            close()
        case .insert:
            isWorking = true
            Task {
                let inserted = await model.insert(documents)
                isWorking = false
                if inserted {
                    if keepsOpen {
                        text = "{\n  \n}"
                        message = Message(text: documents.count == 1 ? "Document added." : "\(documents.count) documents added.", isError: false)
                    } else {
                        close()
                    }
                } else {
                    message = Message(text: model.notice?.text ?? "The document wasn’t added.", isError: true)
                }
            }
        case .edit:
            guard let original, let edited = documents.first, documents.count == 1 else { return }
            if let id = original["_id"], edited["_id"] != id {
                message = Message(text: "A document’s _id can’t be changed. Put it back as it was, or insert a new document instead.", isError: true)
                return
            }
            isWorking = true
            Task {
                let saved = await model.replace(original, with: edited)
                isWorking = false
                if saved { close() } else { message = Message(text: model.notice?.text ?? "The document wasn’t saved.", isError: true) }
            }
        case .view:
            close()
        }
    }
}

private struct EditorView: View {
    @Bindable var editor: EditorModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                ColorDot(color: Theme.connectionColor(editor.model.connection.profile.color), size: 8)
                Text("\(editor.model.connection.name) › \(editor.model.namespace.database) › \(editor.model.namespace.collection)")
                    .font(.db(12))
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
                if editor.kind == .insert {
                    Text("No _id needed: the server gives each new document an ObjectId.")
                        .font(.db(11))
                        .foregroundStyle(Theme.textTertiary)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 34)
            .background(Theme.bar)
            Divider()
            CodeEditor(text: $editor.text, isEditable: !editor.isReadOnly, wraps: editor.wraps)
            if let message = editor.message {
                Divider()
                HStack(spacing: 8) {
                    Image(systemName: message.isError ? "xmark.octagon.fill" : "checkmark.circle.fill")
                        .foregroundStyle(message.isError ? Theme.danger : Theme.success)
                    Text(message.text).font(.db(12)).textSelection(.enabled)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
            }
            Divider()
            HStack(spacing: 8) {
                if !editor.isReadOnly {
                    Button("Validate") { editor.validate() }
                    Button("Format") { editor.format() }
                }
                Toggle("Wrap Lines", isOn: $editor.wraps)
                    .toggleStyle(.checkbox)
                Spacer()
                if editor.isWorking { ProgressView().controlSize(.small) }
                switch editor.kind {
                case .view:
                    Button("Close") { editor.close() }
                        .keyboardShortcut(.defaultAction)
                case .insert:
                    Button("Cancel") { editor.close() }
                        .keyboardShortcut(.cancelAction)
                    Button("Add & Continue") { editor.commit(keepsOpen: true) }
                    Button("Add Document") { editor.commit() }
                        .keyboardShortcut(.return, modifiers: .command)
                        .buttonStyle(.borderedProminent)
                case .edit:
                    Button("Cancel") { editor.close() }
                        .keyboardShortcut(.cancelAction)
                    Button("Update") { editor.commit() }
                        .keyboardShortcut(.return, modifiers: .command)
                        .buttonStyle(.borderedProminent)
                case .query:
                    Button("Cancel") { editor.close() }
                        .keyboardShortcut(.cancelAction)
                    Button("Run") { editor.commit() }
                        .keyboardShortcut(.return, modifiers: .command)
                        .buttonStyle(.borderedProminent)
                }
            }
            .disabled(editor.isWorking)
            .padding(.horizontal, 14)
            .frame(height: 48)
            .background(Theme.bar)
        }
        .frame(minWidth: 480, minHeight: 320)
    }
}

/// A multi-line code editor: shell syntax colored as it's typed, line numbers, and lines wrapped or not.
struct CodeEditor: NSViewRepresentable {
    @Binding var text: String
    var isEditable = true
    var wraps = true
    /// Colors the text as shell syntax; off for code in other languages.
    var highlights = true

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let textView = scroll.documentView as? NSTextView else { return scroll }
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
        textView.delegate = context.coordinator
        textView.string = text
        textView.isEditable = isEditable
        if highlights { ShellHighlighter.highlight(textView.textStorage!, font: textView.font ?? Theme.codeFont(12.5)) }
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        scroll.verticalRulerView = LineNumberRuler(textView: textView)
        scroll.clipsToBounds = true
        setWrapping(textView, scroll: scroll)
        DispatchQueue.main.async { textView.window?.makeFirstResponder(textView) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scroll.documentView as? NSTextView else { return }
        textView.isEditable = isEditable
        if textView.string != text {
            textView.string = text
            if highlights {
                ShellHighlighter.highlight(textView.textStorage!, font: textView.font ?? Theme.codeFont(12.5))
            } else {
                textView.textStorage?.setAttributes([.font: textView.font ?? Theme.codeFont(12.5), .foregroundColor: NSColor.textColor],
                                                    range: NSRange(location: 0, length: (text as NSString).length))
            }
            scroll.verticalRulerView?.needsDisplay = true
        }
        setWrapping(textView, scroll: scroll)
    }

    private func setWrapping(_ textView: NSTextView, scroll: NSScrollView) {
        guard let container = textView.textContainer, container.widthTracksTextView != wraps else { return }
        container.widthTracksTextView = wraps
        textView.isHorizontallyResizable = !wraps
        scroll.hasHorizontalScroller = !wraps
        if wraps {
            container.containerSize = NSSize(width: scroll.contentSize.width, height: .greatestFiniteMagnitude)
        } else {
            container.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
            textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CodeEditor

        init(_ parent: CodeEditor) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            if parent.highlights { ShellHighlighter.highlight(textView.textStorage!, font: textView.font ?? Theme.codeFont(12.5)) }
            parent.text = textView.string
            textView.enclosingScrollView?.verticalRulerView?.needsDisplay = true
        }
    }
}
