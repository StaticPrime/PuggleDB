import Foundation

/// Completions for MySQL (being written).
struct MySQLCompleter {
    private let cursor: Int

    init(script: String, cursor: Int, catalog: RelationalCompletionCatalog, mode: MySQLSyntaxMode, isAurora: Bool) {
        self.cursor = cursor
    }

    func completions() -> (completions: ShellCompletions, missingColumns: [RelationalObjectRef]) {
        (ShellCompletions(range: NSRange(location: cursor, length: 0), items: []), [])
    }
}
