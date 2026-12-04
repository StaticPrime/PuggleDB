import Foundation

/// What of a table MySQL gives back without its emoji: `SHOW CREATE TABLE` writes a generated column’s expression, an
/// expression default, a check’s condition and an index’s expression part with “????” for each, and ENUM and SET labels
/// with “?”, so a table made from its statement would have question marks where they were. Found as the details mark
/// them (`MySQLCatalogText.expression`, `MySQLDDLStatements.doubtfulLabels`), for Copy Table and Paste Tables, which
/// refuse such a table, and for scripts and dumps, which say so above its CREATE (and above an index’s or check’s own).
enum MySQLLostText {
    /// One part of a table that lost characters.
    enum Part: Hashable, Sendable {
        /// A generated column’s expression.
        case expression(column: String)
        /// An expression default.
        case defaultValue(column: String)
        /// ENUM or SET labels with “?” in a character set that holds emoji: an emoji, or a real “?”, which MySQL writes alike.
        case labels(column: String)
        case check(String)
        /// An index with an expression part.
        case index(String)

        /// The part in words: “g”’s expression, the check “ck”.
        var described: String {
            switch self {
            case .expression(let column): "“\(column)”’s expression"
            case .defaultValue(let column): "“\(column)”’s default"
            case .labels(let column): "“\(column)”’s labels"
            case .check(let name): "the check “\(name)”"
            case .index(let name): "the index “\(name)”"
            }
        }
    }

    /// The parts of a table, as its `SHOW CREATE TABLE` statement has them, that lost characters: columns in order, then
    /// checks, then indexes. A statement without a “?” is passed at once, and only the `information_schema` rows for parts
    /// with one are read (`query` runs a `MySQLCatalogSQL` query), so a table that has none costs nothing.
    static func find(in create: MySQLCreateStatement, table: RelationalObjectRef, server: MySQLServerInfo?,
                     query: (String) async throws -> [MySQLCatalogRow]) async throws -> [Part] {
        guard hasQuestionMark(create.text) else { return [] }
        var parts: [Part] = []
        let lines = create.columnLines.filter { hasQuestionMark($0.value) }
        if !lines.isEmpty {
            for row in try await query(MySQLCatalogSQL.columns(in: table.database, table: table.name, server: server)) {
                guard let name = row.optional("name"), let line = lines[Array(name.utf8)],
                      let column = try? MySQLCatalogColumns.column(row, database: table.database, line: line, server: server).column else { continue }
                if MySQLCatalogText.hasLostCharacters(column.computedExpression) { parts.append(.expression(column: name)) }
                if MySQLCatalogText.hasLostCharacters(column.defaultExpression) { parts.append(.defaultValue(column: name)) }
                if !MySQLDDLStatements.doubtfulLabels(of: column.type.name, collation: column.collation).isEmpty { parts.append(.labels(column: name)) }
            }
        }
        let conditions = create.checkConditions(server: server).filter { hasQuestionMark($0.value) }
        if !conditions.isEmpty, server?.enforcesChecks ?? true {
            for check in MySQLCatalogKeys.checks(try await query(MySQLCatalogSQL.checks(table, server: server)), shown: conditions)
            where MySQLCatalogText.hasLostCharacters(check.definition) {
                parts.append(.check(check.name))
            }
        }
        let indexParts = create.indexParts.filter { $0.value.contains(where: hasQuestionMark) }
        if !indexParts.isEmpty {
            let indexes = MySQLCatalogKeys.indexes(try await query(MySQLCatalogSQL.indexes(table, server: server)), table: table, isInnoDB: true, shown: indexParts, server: server)
            for (index, facts) in indexes where facts.parts.contains(where: { MySQLCatalogText.hasLostCharacters($0.expression) }) {
                parts.append(.index(index.name))
            }
        }
        return parts
    }

    /// The parts in words, for a sentence: “g”’s expression, the check “ck” and the index “fx”.
    static func described(_ parts: [Part]) -> String {
        TransferText.list(parts.map(\.described))
    }

    /// The comment that goes above a statement whose parts MySQL gave back with question marks, saying which, and that they’re
    /// typed again before `then` (“running it”); nil when there are none.
    static func note(_ parts: [Part], before then: String, server: MySQLServerInfo? = nil) -> String? {
        guard !parts.isEmpty else { return nil }
        return MySQLScriptText.comment("\(mySQLOrMariaDB(server)) gave back the emoji in \(described(parts)) as question marks: type them again before \(then).")
    }

    /// A text read with `MySQLCatalogText.lostCharacter` where MySQL lost a character, written as `SHOW CREATE TABLE` writes
    /// it there: “????”.
    static func questionMarks(_ text: String) -> String {
        var written = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if scalar == MySQLCatalogText.lostCharacter { written.append(contentsOf: "????".unicodeScalars) } else { written.append(scalar) }
        }
        return String(written)
    }

    private static func hasQuestionMark(_ text: String) -> Bool {
        text.unicodeScalars.contains("?")
    }
}
