import Foundation

/// How statements whose numbers must keep every digit (`RelationalExecuteOptions.exactNumbers`) are sent.
///
/// MySQL’s text rows (COM_QUERY) write a FLOAT with 6 significant digits, whatever the session’s settings; the binary rows
/// of a prepared statement carry the FLOAT itself. Preparing a statement doesn’t run it, and its reply has the columns the
/// statement returns, so a query is prepared first: with a FLOAT among them it’s run prepared, the very same statement, so
/// its plan, column names, types and origins are the ones it always had; without one it goes as text.
enum MySQLExactNumbers {
    /// How a statement goes to the server.
    enum Way: Hashable, Sendable {
        /// A query: prepared first, and run prepared when a column’s values would be rounded.
        case preparedWhenRounded
        /// A CALL, which says what it returns only as it runs: prepared and run prepared.
        case prepared
    }

    /// The way a statement goes, or nil for one that’s sent as text, as it is: one that returns no table’s rows or
    /// expressions (everything but SELECT, TABLE, VALUES, WITH and CALL, and a SELECT … INTO), text holding several
    /// statements, and one that reads what the statement before it left (ROW_COUNT(), FOUND_ROWS(), @@warning_count,
    /// @@error_count), which nothing should come between. `mode` is how the session reads strings.
    static func way(for sql: String, mode: MySQLSyntaxMode) -> Way? {
        // A long script’s first words say whether the rest is worth reading.
        if sql.utf8.count > headLength, let word = firstWord(MySQLTokenList(String(sql.prefix(headLength)), mode: mode)), !words.contains(word) { return nil }
        let list = MySQLTokenList(sql, mode: mode)
        guard list.statements.count == 1, let positions = list.statements.first, let word = firstWord(list), words.contains(word) else { return nil }
        guard !positions.contains(where: { readsLastStatement(list, at: $0) }) else { return nil }
        if word == "call" { return .prepared }
        return positions.contains { list.isWord($0, "into") } ? nil : .preparedWhenRounded
    }

    /// Whether a result column’s values are rounded in text rows: FLOAT without a fixed number of decimals.
    static func isRounded(_ column: MySQLColumnDefinition) -> Bool {
        column.type == .float && column.decimals >= unfixedDecimals
    }

    /// The decimals of a FLOAT or DOUBLE column that says no number of them (`NOT_FIXED_DEC`).
    private static let unfixedDecimals = 31

    /// The errors that say a prepared statement is lost, before any of it ran: 1615, its tables changed since, and 1243, a
    /// proxy sent it on to a server that hadn’t prepared it.
    static let lostCodes: Set<Int> = [1243, 1615]

    /// What the warning says when a result’s FLOATs were to come whole but came rounded, as text.
    static let roundedSentence = Self.roundedSentence(isMariaDB: false)

    /// `roundedSentence` for a MySQL or a MariaDB server’s result.
    static func roundedSentence(isMariaDB: Bool) -> String {
        "The FLOAT values in this result show with 6 significant digits, as \(mySQLOrMariaDB(isMariaDB: isMariaDB)) writes them in text: the statement couldn’t be prepared to read them whole."
    }

    /// The statements that return rows or run ones that do.
    private static let words: Set<String> = ["select", "table", "values", "with", "call"]

    /// How much of a long text is read to find its first word.
    private static let headLength = 4_096

    /// The first bare word, after any opening parentheses.
    private static func firstWord(_ list: MySQLTokenList) -> String? {
        var position = 0
        while list.isMark(position, "(") { position += 1 }
        return list.word(position)
    }

    /// Whether the token reads what the last statement left: `ROW_COUNT()`, `FOUND_ROWS()`, `@@warning_count` or
    /// `@@error_count`.
    private static func readsLastStatement(_ list: MySQLTokenList, at position: Int) -> Bool {
        guard let token = list.token(position) else { return false }
        switch token.kind {
        case .word: return list.isWord(position, "row_count") || list.isWord(position, "found_rows")
        case .systemVariable:
            let name = list.source.text(of: token).lowercased()
            return name.hasSuffix("warning_count") || name.hasSuffix("error_count")
        default: return false
        }
    }
}
