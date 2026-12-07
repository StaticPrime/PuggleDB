import Foundation

/// One row of a catalog read (a SHOW command or a system view), by column name in lower case (`table_name`,
/// `dist_style`).
struct RedshiftCatalogRow: Hashable, Sendable {
    /// The columns' texts; a NULL column isn't here.
    let values: [String: String]

    init(_ values: [String: String]) {
        self.values = values
    }

    /// A row of a result whose columns are `columns` (in lower case); of two columns with one name, the first.
    init(columns: [String], row: RelationalRow) {
        var values: [String: String] = [:]
        for (column, value) in zip(columns, row) where values[column] == nil {
            if let value { values[column] = value }
        }
        self.values = values
    }

    /// A column's text as it came; nil when it's NULL or the read has no such column.
    subscript(_ column: String) -> String? { values[column] }

    /// A column's text without the spaces around it; nil when it's NULL, empty or missing.
    func text(_ column: String) -> String? {
        guard let value = values[column]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    /// A name: the column's text without the spaces that pad a `char(128)` column (SVV_MV_INFO's, STV_MV_DEPS'); empty
    /// when it's NULL or missing.
    func name(_ column: String) -> String {
        guard let value = values[column] else { return "" }
        var end = value.endIndex
        while end > value.startIndex, value[value.index(before: end)] == " " {
            end = value.index(before: end)
        }
        return String(value[..<end])
    }

    /// Whether a column says yes: `t`, `true`, `y`, `yes`, `1` or `on`, in any case.
    func flag(_ column: String) -> Bool {
        ["T", "TRUE", "Y", "YES", "1", "ON"].contains((values[column] ?? "").trimmingCharacters(in: .whitespaces).uppercased())
    }

    /// A column's whole number; nil when it isn't one.
    func int(_ column: String) -> Int? {
        values[column].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }
}

/// Runs the catalog's reads and keeps what Redshift says beside their rows.
///
/// **Leader node only.** Browsing reads SHOW commands, the SVV_ catalog views and `pg_catalog`, which Redshift answers
/// on the leader node; a statement never mixes a leader-only function (`pg_get_viewdef`, `format_type`) with a
/// user or STL/STV table, which Redshift refuses.
///
/// **Serverless bills every query**, so each read is sent only when the person asks for what it shows (expanding a
/// node, opening a structure, a definition), never to poll; the explorer keeps what it read until a refresh.
enum RedshiftCatalogQueries {
    /// A read's rows, and the warnings and notices Redshift sent with them (a datashare it couldn't read).
    struct Answer: Sendable {
        var rows: [RedshiftCatalogRow]
        var notices: [RelationalMessage]
    }

    /// A statement's last result set, and its warnings and notices. Redshift's error is thrown as a
    /// `RelationalStatementError`; a lost connection or a cancel throws as it came.
    static func answer(_ sql: String, on connection: any RelationalConnection) async throws -> Answer {
        let (result, notices) = try await result(sql, on: connection)
        let columns = result.columns.map { $0.name.lowercased() }
        return Answer(rows: result.rows.map { RedshiftCatalogRow(columns: columns, row: $0) }, notices: notices)
    }

    /// The text in the first column of each row, in order: SHOW TABLE's, SHOW VIEW's and SHOW PROCEDURE's statement,
    /// whatever their column is called.
    static func texts(_ sql: String, on connection: any RelationalConnection) async throws -> [String] {
        try await result(sql, on: connection).result.rows.compactMap { $0.first ?? nil }
    }

    /// A statement's last result set, and the warnings and notices that came with it.
    static func result(_ sql: String, on connection: any RelationalConnection) async throws
        -> (result: RelationalResult, notices: [RelationalMessage]) {
        var collector = RelationalResultCollector(clock: nil)
        for try await event in connection.run(sql) {
            collector.add(event)
        }
        if let error = collector.firstError { throw RelationalStatementError(error) }
        try Task.checkCancellation()
        let result = collector.finish().last(where: \.hasResultSet) ?? RelationalResult()
        return (result, collector.messages.filter { $0.severity == .warning || $0.severity == .notice })
    }

    /// A statement's rows.
    static func rows(_ sql: String, on connection: any RelationalConnection) async throws -> [RedshiftCatalogRow] {
        try await answer(sql, on: connection).rows
    }

    /// A statement's rows, or nil when Redshift refuses it (`isRefusal`): for what a fact can do without
    /// (SVV_TABLE_INFO, which only superusers read whole). A time limit, a cancel, a failed transaction, the session
    /// ending or a lost connection still throws.
    static func optionalRows(_ sql: String, on connection: any RelationalConnection) async throws -> [RedshiftCatalogRow]? {
        do {
            return try await rows(sql, on: connection)
        } catch let error as RelationalStatementError where isRefusal(error) {
            return nil
        }
    }

    /// The first of several reads Redshift answers, in order (a SHOW command, then a system view, then `pg_catalog`),
    /// with the refusals that came before it, after `refused` (what refused the reads before these). When every one is
    /// refused, the first refusal is thrown: Redshift's own words about the SHOW command. What isn't a refusal
    /// (`isRefusal`) throws at once, so a Serverless workgroup isn't billed for reads that would fail the same way.
    static func firstAnswer(_ reads: [String], on connection: any RelationalConnection, refused: [RelationalStatementError] = []) async throws
        -> (answer: Answer, index: Int, refusals: [RelationalStatementError]) {
        var refusals = refused
        for (index, sql) in reads.enumerated() {
            do {
                return (try await answer(sql, on: connection), index, refusals)
            } catch let error as RelationalStatementError where isRefusal(error) {
                refusals.append(error)
            }
        }
        if let first = refusals.first { throw first }
        return (Answer(rows: [], notices: []), reads.count, [])
    }

    /// Whether Redshift refused a read for what it asks or how it's written, so another read of the same list may
    /// answer: a command, view or name it doesn't know (42…), something it doesn't support (0A000), a privilege the
    /// user lacks, or its own refusals (XX000). Not what would stop any statement: a time limit, a cancel (57014, sent
    /// by another session or the cluster's rules), a transaction that already failed (25P02, 25P03), the server ending
    /// the session (57P01–57P05), a lost connection (08…) or the cluster out of room or memory (53…), except SHOW's own
    /// limit of 10,000 rows. The next read would fail the same way, and a Serverless workgroup bills each one.
    static func isRefusal(_ error: RelationalStatementError) -> Bool {
        guard !error.isTimeout else { return false }
        let code = error.serverMessage.code.uppercased()
        let stopsAnyStatement = ["57014", "25P02", "25P03"].contains(code) || ["57P", "08", "53"].contains { code.hasPrefix($0) }
        guard stopsAnyStatement else { return true }
        let text = error.serverMessage.message
        return code.hasPrefix("53") && (text.contains("10000") || text.contains("10,000"))
    }

    /// Whether Redshift refused a SHOW command because it would list more than 10,000 rows.
    static func isRowLimit(_ error: RelationalStatementError) -> Bool {
        let text = error.serverMessage.message.lowercased()
        return text.contains("10000") || text.contains("10,000") || (text.contains("limit") && text.contains("exceed"))
    }

    /// A sentence for a notice Redshift sent with a read: its message, with its detail.
    static func sentence(_ message: RelationalMessage) -> String {
        [message.message, message.detail].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

/// Names and literals for the catalog's statements, quoted as the session's dialect quotes names, with every literal
/// from `RedshiftLiterals`.
struct RedshiftCatalogSQL: Sendable {
    let syntax: any RelationalSyntax

    init(session: any RelationalSession) {
        syntax = session.dialect
    }

    init(syntax: any RelationalSyntax = RedshiftDialect()) {
        self.syntax = syntax
    }

    /// A name, quoted when it needs it.
    func name(_ name: String) -> String { syntax.quoteIdentifier(name) }

    /// Names joined with dots, each quoted when it needs it: `shop.public.orders`.
    func names(_ parts: String...) -> String { parts.map(name).joined(separator: ".") }

    /// `schema.name`, as a connection to the object's database reads it.
    func qualified(_ ref: RelationalObjectRef) -> String { names(ref.schema, ref.name) }

    /// `database.schema.name`, as SHOW reads it from any database.
    func threePart(_ ref: RelationalObjectRef) -> String { names(ref.database, ref.schema, ref.name) }

    /// A string literal.
    func literal(_ text: String) -> String { RedshiftLiterals.string(text) }

    /// `LIKE '…'` for a SHOW command, matching a name and perhaps a few more, which the caller then matches exactly.
    /// SHOW's LIKE reads `%` and `_` as wildcards (which also match themselves) and has no documented escape, so the
    /// name goes as it is, with a backslash as `_`, which matches it whether or not SHOW reads a backslash as an
    /// escape (dg/r_SHOW_TABLES.html).
    func showLike(_ name: String) -> String {
        "LIKE " + RedshiftLiterals.string(name.replacingOccurrences(of: "\\", with: "_"))
    }
}

/// Names as PuggleDB writes them in facts it shows (a sort key's columns, a table's encodings), and reads them back.
enum RedshiftCatalogNames {
    /// The name as the dialect writes it: bare when it's a plain lower-case identifier Redshift doesn't reserve, else in
    /// double quotes with its quotes doubled.
    static func quotedIfNeeded(_ name: String) -> String {
        RedshiftSQLNames.quoted(name)
    }

    /// A name as written, its double quotes taken off and doubled ones made single.
    static func unquoted(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2, trimmed.hasPrefix("\""), trimmed.hasSuffix("\"") else { return trimmed }
        return String(trimmed.dropFirst().dropLast()).replacingOccurrences(of: "\"\"", with: "\"")
    }

    /// The items of a comma-separated list, split outside double quotes and parentheses, each trimmed (not unquoted).
    static func items(_ text: String) -> [String] {
        var items: [String] = []
        var current = ""
        var inQuotes = false
        var depth = 0
        for character in text {
            if character == "\"" { inQuotes.toggle() }
            if !inQuotes {
                if character == "(" { depth += 1 }
                if character == ")" { depth -= 1 }
                if character == ",", depth == 0 {
                    items.append(current.trimmingCharacters(in: .whitespaces))
                    current = ""
                    continue
                }
            }
            current.append(character)
        }
        let last = current.trimmingCharacters(in: .whitespaces)
        if !last.isEmpty || !items.isEmpty { items.append(last) }
        return items.filter { !$0.isEmpty }
    }

    /// The names of a comma-separated list: `a, "Odd, Name"` is `a` and `Odd, Name`.
    static func list(_ text: String) -> [String] {
        items(text).map(unquoted)
    }

    /// A list of names each followed by a word: `id az64, "Odd Name" lzo`.
    static func pairs(_ text: String) -> [(name: String, word: String)] {
        items(text).compactMap { item in
            guard let space = item.lastIndex(of: " ") else { return nil }
            let name = unquoted(String(item[..<space]))
            let word = item[item.index(after: space)...].trimmingCharacters(in: .whitespaces)
            return name.isEmpty || word.isEmpty ? nil : (name, word)
        }
    }
}
