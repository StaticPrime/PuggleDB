import AppKit
import PuggleDBKit

/// Editing help: completions from the database's catalog, Parameter Info, template parameters (Specify Values),
/// snippets with replacement points, Format and Comment.
extension RelationalConsoleModel {
    // MARK: Completions

    /// The completions at `cursor` (UTF-16), from the catalog as far as it's read. Objects the statement uses whose
    /// columns aren't read yet are read, and `onCompletionsReady` asks again once they are.
    func completions(cursor: Int) -> ShellCompletions {
        guard let dialect else { return ShellCompletions(range: NSRange(location: cursor, length: 0), items: []) }
        let found = dialect.completions(in: script, cursor: cursor, catalog: completionCatalog)
        if !found.missingColumns.isEmpty { loadColumns(of: found.missingColumns, askingAgainAt: cursor) }
        return found.completions
    }

    /// Reads what completions need: the database's schemas, objects and routines, and the server's databases (columns
    /// are read as statements name their objects). It reads on the session's pooled connections, so it never waits for
    /// the console's own.
    func loadCatalog() {
        guard let session = connection.session, let reader = dialect?.catalog else { return }
        let database = database
        let databases = (connection.databases ?? []).map(\.name)
        let defaults = defaultSchemas
        catalogTask?.cancel()
        isLoadingCompletions = true
        catalogTask = Task { [weak self] in
            let schemas = (try? await reader.schemas(in: database, session: session)) ?? []
            let objects = (try? await reader.allObjects(in: database, session: session)) ?? []
            var routines: [RelationalRoutine] = []
            for schema in schemas where !schema.isSystem {
                guard !Task.isCancelled else { return }
                routines += (try? await reader.routines(in: schema.name, database: database, session: session)) ?? []
            }
            guard let self, !Task.isCancelled, self.database == database else { return }
            self.completionCatalog = RelationalCompletionCatalog(database: database, databases: databases, schemas: schemas.map(\.name),
                                                                 defaultSchemas: defaults, objects: objects, routines: routines)
            self.loadingColumnSchemas = []
            self.loadedColumnSchemas = []
            self.isLoadingCompletions = false
        }
    }

    /// Forgets what completions read (another database), until `loadCatalog` reads it again.
    func resetCompletions() {
        catalogTask?.cancel()
        completionCatalog = RelationalCompletionCatalog(database: database)
        loadingColumnSchemas = []
        loadedColumnSchemas = []
        isLoadingCompletions = false
    }

    /// Query ▸ Refresh Completions: the catalog is read again, objects made since included.
    func refreshCompletions() {
        resetCompletions()
        loadCatalog()
    }

    /// Reads the columns of every object in the schemas the objects are in, one read a schema.
    private func loadColumns(of objects: [RelationalObjectRef], askingAgainAt cursor: Int) {
        guard let session = connection.session, let reader = dialect?.catalog else { return }
        func key(_ object: RelationalObjectRef) -> String { object.database.lowercased() + "\u{1}" + object.schema.lowercased() }
        let wanted = Dictionary(objects.map { (key($0), ($0.database, $0.schema)) }, uniquingKeysWith: { first, _ in first })
        let pending = wanted.filter { !loadingColumnSchemas.contains($0.key) }
        guard !pending.isEmpty else {
            // Their schemas were read: an object still missing has no columns to offer.
            for object in objects where completionCatalog.columns[object] == nil && loadedColumnSchemas.contains(key(object)) {
                completionCatalog.columns[object] = []
            }
            return
        }
        loadingColumnSchemas.formUnion(pending.keys)
        let database = database
        Task { [weak self] in
            var loaded: [RelationalObjectRef: [RelationalColumnInfo]] = [:]
            for (place, schema) in pending.values.map({ ($0.0, $0.1) }) {
                let columns = (try? await reader.columnsByObject(in: schema, database: place, session: session)) ?? [:]
                for (name, list) in columns { loaded[RelationalObjectRef(database: place, schema: schema, name: name)] = list }
            }
            guard let self, self.database == database else { return }
            self.completionCatalog.columns.merge(loaded) { _, new in new }
            self.loadedColumnSchemas.formUnion(pending.keys)
            for object in objects where self.completionCatalog.columns[object] == nil { self.completionCatalog.columns[object] = [] }
            self.onCompletionsReady?(cursor)
        }
    }

    // MARK: Parameter Info

    /// Works out Parameter Info for where the caret is, a moment after it moves (off the main thread: it reads the
    /// whole script), as the kind says, which may ask the connection's server.
    func scheduleSignatureHelp() {
        signatureTask?.cancel()
        let selection = editorSelection
        guard selection.length == 0, let support else {
            if signatureHelp != nil { signatureHelp = nil }
            return
        }
        let text = script
        var catalog = completionCatalog
        // Until it's read, it at least says which database the console is on.
        if catalog.database.isEmpty { catalog.database = database }
        signatureTask = Task { [weak self, catalog] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            guard let connection = self?.connection else { return }
            let help = await support.signatureHelp(in: text, cursor: selection.location, catalog: catalog, connection: connection)
            guard let self, !Task.isCancelled, self.editorSelection == selection, self.script == text else { return }
            self.signatureAnchor = help == nil ? nil : self.caretLine(at: selection.location)
            if self.signatureHelp != help { self.signatureHelp = help }
        }
    }

    /// Where the line holding `location` is in the editor as it's scrolled, from its top-left corner; nil without an
    /// editor on screen.
    func caretLine(at location: Int) -> (x: CGFloat, top: CGFloat, bottom: CGFloat)? {
        guard let editor, let layoutManager = editor.layoutManager, let container = editor.textContainer, let scroll = editor.enclosingScrollView,
              location <= (editor.string as NSString).length else { return nil }
        layoutManager.ensureLayout(for: container)
        let glyphs = layoutManager.glyphRange(forCharacterRange: NSRange(location: location, length: 0), actualCharacterRange: nil)
        var line = layoutManager.boundingRect(forGlyphRange: glyphs, in: container)
        if glyphs.length == 0, location > 0 {
            // At the end of the text: the line of the character before the caret.
            let previous = layoutManager.glyphRange(forCharacterRange: NSRange(location: location - 1, length: 1), actualCharacterRange: nil)
            let rect = layoutManager.boundingRect(forGlyphRange: previous, in: container)
            line = NSRect(x: rect.maxX, y: rect.minY, width: 0, height: rect.height)
        }
        line = line.offsetBy(dx: editor.textContainerOrigin.x, dy: editor.textContainerOrigin.y)
        let top = editor.convert(NSPoint(x: line.minX, y: line.minY), to: scroll)
        let bottom = editor.convert(NSPoint(x: line.minX, y: line.maxY), to: scroll)
        let flip: (CGFloat) -> CGFloat = { scroll.isFlipped ? $0 : scroll.bounds.height - $0 }
        return (top.x, min(flip(top.y), flip(bottom.y)), max(flip(top.y), flip(bottom.y)))
    }

    // MARK: Templates

    /// Query ▸ Specify Values… (⇧⌘M): the template parameters (`<name, type, default>`) in the selection, else the
    /// script, in a sheet; each is replaced by the value given, everywhere it's written. Undo puts them back.
    func specifyTemplateValues() {
        guard let support else { return }
        let text = script as NSString
        let selection = editorSelection
        let range = selection.length > 0 && NSMaxRange(selection) <= text.length ? selection : NSRange(location: 0, length: text.length)
        let part = text.substring(with: range)
        let parameters = support.templateParameters(in: part)
        guard !parameters.isEmpty else {
            problem = "There are no template parameters to fill in. They’re written <name, type, default>, as in \(words.templateParameter)."
            return
        }
        problem = nil
        Task { [weak self] in
            guard let self else { return }
            let values: [String: String]?
            if let templatePrompt = self.templatePrompt {
                values = await templatePrompt(parameters)
            } else {
                values = await RelationalConsoleSheets.specifyValues(parameters, over: self.hostWindow)
            }
            guard let values, (self.script as NSString).length >= NSMaxRange(range), (self.script as NSString).substring(with: range) == part else { return }
            self.replaceText(in: range, with: support.fillingTemplate(part, values: values), actionName: "Specify Values")
        }
    }

    /// File ▸ New Console from Template…: a template in a new console on the console's database, its values asked for
    /// when it has template parameters.
    static func open(_ template: RelationalConsoleTemplate, in workspace: RelationalWorkspaceModel, connection: RelationalOpenConnection,
                     database: String?) {
        let console = workspace.openConsole(in: connection, database: database, script: template.text)
        guard !(console.support?.templateParameters(in: template.text).isEmpty ?? true) else { return }
        Task { @MainActor [weak console] in
            try? await Task.sleep(for: .milliseconds(150))
            console?.specifyTemplateValues()
        }
    }

    // MARK: Snippets

    /// Query ▸ Insert Snippet…: a snippet chosen in a sheet, inserted at the cursor (or around the selection).
    func chooseSnippet() {
        guard let support else { return }
        Task { [weak self] in
            guard let self, let snippet = await RelationalConsoleSheets.chooseSnippet(support.snippets, over: self.hostWindow) else { return }
            self.insert(snippet)
        }
    }

    /// Inserts a snippet at the cursor (around the selection, for one that surrounds it), indented as its line is, with
    /// its first replacement point selected: Tab moves to the next, Shift-Tab back, and past the last the cursor goes
    /// where the snippet ends. A replacement point written several times takes the text typed in the first.
    func insert(_ snippet: RelationalConsoleSnippet) {
        guard let support else { return }
        endSnippetSession()
        let text = script as NSString
        let selection = NSRange(location: min(editorSelection.location, text.length),
                                length: max(0, min(editorSelection.length, text.length - min(editorSelection.location, text.length))))
        let selected = snippet.surroundsSelection ? text.substring(with: selection) : ""
        let lineStart = text.lineRange(for: NSRange(location: selection.location, length: 0)).location
        let before = text.substring(with: NSRange(location: lineStart, length: selection.location - lineStart))
        let indentation = String(before.prefix { $0 == " " || $0 == "\t" })
        let expansion = support.expand(snippet, selection: selected, indentation: indentation)
        guard !expansion.text.isEmpty else { return }
        replaceText(in: selection, with: expansion.text, actionName: "Insert Snippet")
        let base = selection.location
        let points = expansion.placeholders.map { $0.map { NSRange(location: $0.location + base, length: $0.length) } }.filter { !$0.isEmpty }
        let final = NSRange(location: expansion.finalRange.location + base, length: expansion.finalRange.length)
        guard !points.isEmpty, let editor else {
            select(final)
            return
        }
        let session = RelationalConsoleSnippetSession(points: points, final: final)
        snippetSession = session
        session.start(in: editor, model: self)
        select(points[0][0])
    }

    /// Ends typing over a snippet's replacement points.
    func endSnippetSession() {
        snippetSession?.end()
        snippetSession = nil
    }

    /// Selects a range in the editor (and the model).
    func select(_ range: NSRange) {
        let length = (script as NSString).length
        guard NSMaxRange(range) <= length else { return }
        editorSelection = range
        editor?.setSelectedRange(range)
        editor?.scrollRangeToVisible(range)
    }

    // MARK: Format and Comment

    /// Format SQL (⌥⇧⌘F): the selection laid out to read, else the whole script. Undoable.
    func formatSQL() {
        if let editor {
            editor.formatSQL()
        } else if let dialect {
            script = dialect.format(script)
        }
    }

    /// Comment or Uncomment Lines (⌥⌘/).
    func toggleComment() {
        editor?.toggleComment()
    }

    /// Replaces text in the script the way typing would, so Undo takes it back (directly when the editor isn't on
    /// screen).
    func replaceText(in range: NSRange, with replacement: String, actionName: String) {
        if let editor {
            editor.consoleReplace(range, with: replacement, actionName: actionName)
            script = editor.string
        } else {
            script = (script as NSString).replacingCharacters(in: range, with: replacement)
        }
    }
}

extension RelationalSQLTextView {
    /// Replaces text as typing would, so Undo takes it back, leaving the caret after it.
    func consoleReplace(_ range: NSRange, with replacement: String, actionName: String) {
        guard NSMaxRange(range) <= (string as NSString).length, shouldChangeText(in: range, replacementString: replacement) else { return }
        textStorage?.replaceCharacters(in: range, with: replacement)
        didChangeText()
        undoManager?.setActionName(actionName)
        setSelectedRange(NSRange(location: range.location + (replacement as NSString).length, length: 0))
    }
}

// MARK: - Snippet sessions

/// A snippet's replacement points while they're typed over: Tab and Shift-Tab move between them, edits inside one
/// grow or shrink it, and an edit anywhere else, Return or Escape, ends it. The points are underlined meanwhile.
@MainActor
final class RelationalConsoleSnippetSession {
    /// Each replacement point's ranges in the script, the first where the person types.
    private(set) var points: [[NSRange]]
    private var final: NSRange
    private(set) var index = 0
    private weak var editor: RelationalSQLTextView?
    private weak var model: RelationalConsoleModel?
    private var monitor: Any?
    private var observer: NSObjectProtocol?
    /// Edits the session makes itself (copying a point's text into its other places) don't end it.
    private var isMirroring = false

    init(points: [[NSRange]], final: NSRange) {
        self.points = points
        self.final = final
    }

    func start(in editor: RelationalSQLTextView, model: RelationalConsoleModel) {
        self.editor = editor
        self.model = model
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            nonisolated(unsafe) let pressed = event
            let consumed = MainActor.assumeIsolated { self?.consumes(pressed) ?? false }
            return consumed ? nil : event
        }
        observer = NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification, object: editor.textStorage,
                                                          queue: nil) { [weak self] note in
            guard let storage = note.object as? NSTextStorage, storage.editedMask.contains(.editedCharacters) else { return }
            let edited = storage.editedRange
            let delta = storage.changeInLength
            MainActor.assumeIsolated { self?.textChanged(edited: edited, delta: delta) }
        }
        underline()
    }

    /// Tab, Shift-Tab, Return and Escape while the editor has the keyboard; true when the key was the session's (Tab and
    /// Shift-Tab), so the editor doesn't get it.
    private func consumes(_ event: NSEvent) -> Bool {
        guard let editor, event.window === editor.window, editor.window?.firstResponder === editor else { return false }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch event.keyCode {
        case 48 where flags.subtracting(.shift).isEmpty:
            move(by: flags.contains(.shift) ? -1 : 1)
            return true
        case 36, 53:
            model?.endSnippetSession()
            return false
        default:
            return false
        }
    }

    /// Copies the current point's text into its other places, then selects the next point (or, past the last, where
    /// the snippet ends, which ends the session).
    private func move(by step: Int) {
        mirror()
        let next = index + step
        if next >= points.count {
            let target = final
            model?.endSnippetSession()
            model?.select(target)
            return
        }
        index = max(next, 0)
        model?.select(points[index][0])
        underline()
    }

    /// The current point's text, written into each of its other places.
    private func mirror() {
        guard let editor, points.indices.contains(index), points[index].count > 1 else { return }
        let text = editor.string as NSString
        let typed = points[index][0]
        guard NSMaxRange(typed) <= text.length else { return }
        let value = text.substring(with: typed)
        isMirroring = true
        defer { isMirroring = false }
        // From the last place back, so the ranges before each stay right.
        for place in points[index].dropFirst().sorted(by: { $0.location > $1.location }) where text.substring(with: place) != value {
            editor.consoleReplace(place, with: value, actionName: "Typing")
        }
        model?.script = editor.string
    }

    /// Keeps the points where they are as text changes: an edit inside a point grows or shrinks it, one before it
    /// moves it; an edit that crosses a point (or, typed, lands outside every point) ends the session.
    private func textChanged(edited: NSRange, delta: Int) {
        let oldEnd = NSMaxRange(edited) - delta
        var touchedCurrent = false
        var crossed = false
        for (pointIndex, ranges) in points.enumerated() {
            for (rangeIndex, range) in ranges.enumerated() {
                if oldEnd <= range.location {
                    points[pointIndex][rangeIndex].location += delta
                } else if edited.location >= range.location, oldEnd <= NSMaxRange(range) {
                    points[pointIndex][rangeIndex].length += delta
                    if pointIndex == index && rangeIndex == 0 { touchedCurrent = true }
                } else if edited.location < NSMaxRange(range) {
                    crossed = true
                }
            }
        }
        if oldEnd <= final.location { final.location += delta }
        if crossed || (!isMirroring && !touchedCurrent) {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.model?.endSnippetSession()
            }
            return
        }
        DispatchQueue.main.async { [weak self] in self?.underline() }
    }

    /// Underlines every point (the current one thicker).
    private func underline() {
        guard let editor, let layoutManager = editor.layoutManager else { return }
        let length = (editor.string as NSString).length
        layoutManager.removeTemporaryAttribute(.underlineStyle, forCharacterRange: NSRange(location: 0, length: length))
        for (pointIndex, ranges) in points.enumerated() {
            for range in ranges where NSMaxRange(range) <= length {
                let style = pointIndex == index ? NSUnderlineStyle.thick : NSUnderlineStyle.single
                let shown = range.length > 0 ? range : NSRange(location: max(range.location - 1, 0), length: min(1, length))
                layoutManager.addTemporaryAttributes([.underlineStyle: style.rawValue | NSUnderlineStyle.patternDash.rawValue,
                                                      .underlineColor: Theme.accentNS], forCharacterRange: shown)
            }
        }
    }

    /// Stops listening and takes the underlines away.
    func end() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        if let editor, let layoutManager = editor.layoutManager {
            layoutManager.removeTemporaryAttribute(.underlineStyle, forCharacterRange: NSRange(location: 0, length: (editor.string as NSString).length))
        }
    }
}
