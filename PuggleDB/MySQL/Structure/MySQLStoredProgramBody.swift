import AppKit
import PuggleDBKit

/// A procedure's, function's or trigger's body as its sheet edits it: what the shared SQL editor works on. The body is
/// colored and completed as it reads after the statement's header, so its parameters and declared variables read as
/// variables; completions come from the database's catalog once it's read, and in a trigger NEW. and OLD. offer the
/// table's columns.
@MainActor
final class MySQLStoredProgramBody: RelationalEditorModel {
    var script: String {
        didSet { if script != oldValue { onChange(script) } }
    }
    var editorSelection = NSRange(location: 0, length: 0)
    var editorProblemRange: NSRange?
    weak var editor: RelationalSQLTextView? {
        didSet { editor?.setAccessibilityLabel("What it does") }
    }
    let editorUndoManager = UndoManager()
    var onCompletionsReady: ((Int) -> Void)?
    /// The statement up to the body, as the form has it now.
    var header: () -> String
    /// The database's objects and columns, once read.
    var catalog = RelationalCompletionCatalog()
    /// The columns of a trigger's table, which NEW and OLD have.
    var rowColumns: [RelationalColumnInfo] = []
    private let dialect: MySQLDialect
    private let onChange: (String) -> Void

    init(script: String, dialect: MySQLDialect, header: @escaping () -> String, onChange: @escaping (String) -> Void) {
        self.script = script
        self.dialect = dialect
        self.header = header
        self.onChange = onChange
    }

    var editorSyntax: any RelationalSyntax { MySQLStoredProgramBodySyntax(dialect: dialect, header: header()) }

    /// Colors the body again, after the header's parameters changed.
    func recolor() {
        editor?.coordinator?.highlight()
    }

    /// Underlines the body's line a syntax error points at (the server counts the statement's lines, the header's first);
    /// takes the underline off for any other error, and for none.
    func mark(_ error: (any Error)?) {
        editorProblemRange = nil
        if let message = (error as? any RelationalServerError)?.serverMessage, let line = MySQLConsoleMessages.statementLine(of: message) {
            // The statement starts at the body's first line that isn't blank.
            let blank = script.prefix { $0.isWhitespace }.filter(\.isNewline).count
            editorProblemRange = range(ofLine: line - header().filter(\.isNewline).count + blank)
        }
        recolor()
    }

    /// A line's text, from 1; nil past either end, and for an empty one.
    private func range(ofLine line: Int) -> NSRange? {
        guard line > 0 else { return nil }
        var found: NSRange?
        var number = 0
        let text = script as NSString
        text.enumerateSubstrings(in: NSRange(location: 0, length: text.length), options: .byLines) { _, range, _, stop in
            number += 1
            if number == line {
                found = range
                stop.pointee = true
            }
        }
        return found.flatMap { $0.length > 0 ? $0 : nil }
    }

    /// Reads the database's objects and columns, for completions.
    func loadCatalog(of database: String, session: any RelationalSession) {
        Task { [weak self] in
            guard let catalog = try? await MySQLCatalogReader(server: self?.dialect.server).completionCatalog(database: database, session: session) else { return }
            self?.catalog = catalog
        }
    }

    func completions(cursor: Int) -> ShellCompletions {
        let none = ShellCompletions(range: NSRange(location: cursor, length: 0), items: [])
        if let row = rowCompletions(cursor: cursor) { return row }
        let header = header()
        let offset = (header as NSString).length
        let found = dialect.completions(in: header + script, cursor: offset + cursor, catalog: catalog).completions
        guard found.range.location >= offset else { return none }
        return ShellCompletions(range: NSRange(location: found.range.location - offset, length: found.range.length), items: found.items)
    }

    /// The table's columns after `NEW.` or `OLD.`; nil anywhere else.
    private func rowCompletions(cursor: Int) -> ShellCompletions? {
        guard !rowColumns.isEmpty else { return nil }
        let before = (script as NSString).substring(to: min(max(cursor, 0), (script as NSString).length))
        guard let found = before.range(of: #"(?<![\p{L}\p{N}_$`.])(?:NEW|OLD)\.[\p{L}\p{N}_$]*$"#, options: [.regularExpression, .caseInsensitive]),
              let dot = before[found].firstIndex(of: ".") else { return nil }
        let partial = String(before[before.index(after: dot)...])
        let length = (partial as NSString).length
        let items = rowColumns.filter { partial.isEmpty || $0.name.lowercased().hasPrefix(partial.lowercased()) }
            .map { ShellCompletion(text: dialect.quoteIdentifier($0.name), kind: .field, detail: $0.type.name) }
        return ShellCompletions(range: NSRange(location: cursor - length, length: length), items: items)
    }
}

/// MySQL's syntax for a stored program's body on its own: colored and completed as it reads after the statement's
/// header, and never split into statements (a body is sent whole, so none of it is tinted as Run's).
nonisolated struct MySQLStoredProgramBodySyntax: RelationalSyntax {
    let dialect: MySQLDialect
    /// The statement up to the body.
    let header: String

    func tokens(in text: String) -> [RelationalToken] {
        let offset = (header as NSString).length
        return dialect.tokens(in: header + text).compactMap { token in
            guard token.range.location >= offset else { return nil }
            return RelationalToken(kind: token.kind, range: NSRange(location: token.range.location - offset, length: token.range.length))
        }
    }

    func quoteIdentifier(_ name: String) -> String { dialect.quoteIdentifier(name) }
    func qualifiedName(_ object: RelationalObjectRef) -> String { dialect.qualifiedName(object) }
    func stringLiteral(_ text: String) -> String { dialect.stringLiteral(text) }
    func typedLiteral(_ text: String?, type: RelationalColumnType) -> String { dialect.typedLiteral(text, type: type) }
    func statements(in script: String) -> [SQLStatement] { [] }
    func statement(at location: Int, in script: String) -> SQLStatement? { nil }
    func batches(in script: String) throws -> [RelationalBatch] { [] }
    func batch(at location: Int, in script: String) -> RelationalBatch? { nil }
    func parameterNames(in sql: String) -> [String] { [] }
    func prepare(_ sql: String, values: [String: String?]) -> (sql: String, parameters: [RelationalParameter]) { (sql, []) }
    func changesData(_ sql: String) -> Bool { true }
    func readOnlyRefusal(_ sql: String) -> String? { nil }
    func format(_ sql: String) -> String { sql }
    func clauseProblem(in text: String) -> (message: String, range: NSRange)? { nil }

    func completions(in text: String, cursor: Int, catalog: RelationalCompletionCatalog) -> (completions: ShellCompletions, missingColumns: [RelationalObjectRef]) {
        dialect.completions(in: text, cursor: cursor, catalog: catalog)
    }
}
