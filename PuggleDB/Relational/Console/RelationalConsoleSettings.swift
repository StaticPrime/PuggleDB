import Foundation
import PuggleDBKit

/// What SQL consoles take from Settings, as each kind keeps it (`RelationalConsoleSupport.consolePreferences(in:)`):
/// how results show, how Run All treats a failing batch, how many rows a result keeps before asking, the session
/// options new consoles start with, and the parameter warning.
struct RelationalConsolePreferences: Equatable {
    /// New consoles show results as text rather than in grids.
    var resultsAsText = false
    /// The most characters Results as Text gives a column.
    var textColumnWidth = 256
    /// What goes between the columns of Results as Text: nil lines them up, padded to their widths; else a tab or a
    /// comma, for pasting elsewhere.
    var textSeparator: String?
    /// Copying whole rows from a result puts the column names first.
    var copiesHeaders = false
    /// Run All goes on after a batch fails, rather than stopping there.
    var continuesAfterError = false
    /// A run's messages end with when it finished.
    var showsCompletionTime = true
    /// Rows a result keeps before the console asks whether to fetch them all or stop.
    var rowCap = 10_000
    /// Characters (or bytes) a value keeps in a grid; longer ones are cut and marked. Nil keeps every value whole.
    var maxValueLength: Int? = 65_535
    /// The session options new consoles start with; empty for the kind's defaults.
    var sessionOptions: [RelationalSessionOption] = []
    /// A run that would send more parameters than this in one request asks first, since the server refuses it; nil
    /// never asks.
    var parameterLimit: Int?
    /// The language Query Code was last shown in; empty for the kind's first.
    var queryCodeLanguage = ""
}

/// The SQL a console's editor reads before its connection knows its kind's own: no coloring, and the script as one
/// statement. Nothing runs without a connection, so it only stands in for the editor.
nonisolated struct RelationalConsolePlainSyntax: RelationalSyntax {
    static let shared = RelationalConsolePlainSyntax()

    func quoteIdentifier(_ name: String) -> String { "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }

    func qualifiedName(_ object: RelationalObjectRef) -> String {
        object.schema.isEmpty ? quoteIdentifier(object.name) : quoteIdentifier(object.schema) + "." + quoteIdentifier(object.name)
    }

    func stringLiteral(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "''") + "'" }

    func typedLiteral(_ text: String?, type: RelationalColumnType) -> String { text.map(stringLiteral) ?? "NULL" }

    func tokens(in text: String) -> [RelationalToken] { [] }

    func statements(in script: String) -> [SQLStatement] {
        let trimmed = script.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? [] : [SQLStatement(range: NSRange(location: 0, length: (script as NSString).length), text: script, line: 1)]
    }

    func statement(at location: Int, in script: String) -> SQLStatement? { statements(in: script).first }

    func batches(in script: String) throws -> [RelationalBatch] {
        statements(in: script).map { RelationalBatch(text: $0.text, range: $0.range) }
    }

    func batch(at location: Int, in script: String) -> RelationalBatch? { (try? batches(in: script))?.first }

    func parameterNames(in sql: String) -> [String] { [] }

    func prepare(_ sql: String, values: [String: String?]) -> (sql: String, parameters: [RelationalParameter]) { (sql, []) }

    func changesData(_ sql: String) -> Bool { true }

    func readOnlyRefusal(_ sql: String) -> String? { nil }

    func format(_ sql: String) -> String { sql }

    func clauseProblem(in text: String) -> (message: String, range: NSRange)? { nil }

    func completions(in text: String, cursor: Int, catalog: RelationalCompletionCatalog) -> (completions: ShellCompletions, missingColumns: [RelationalObjectRef]) {
        (ShellCompletions(range: NSRange(location: cursor, length: 0), items: []), [])
    }
}
