#if DEBUG
import Foundation
import PuggleDBKit

/// What one made-up Redshift session is set to: the database it reached, who it is, its search path and SET's other
/// settings, and its transaction. Each area's answers read it, and may change it.
nonisolated struct SampleRedshiftSessionState: Hashable, Sendable {
    /// The database the connection reached: a Redshift connection never moves to another.
    var database: String
    var user: String
    var deployment: RedshiftDeployment
    /// `PG_BACKEND_PID()`.
    var processID: Int32
    /// The schemas unqualified names are looked for in, as `SET search_path` left them.
    var searchPath: [String] = ["$user", "public"]
    /// SET's other settings, by their names in lower case.
    var settings: [String: String] = [:]
    var transactionStatus: RelationalTransactionStatus = .idle
    /// What an area keeps between a session's statements, by keys starting with the area's name
    /// ("transfer.lastCopyCount"): what Redshift remembers for a session that isn't a setting, so RESET ALL leaves it.
    var areaState: [String: String] = [:]
}

/// The made-up account's answers. Redshift is PostgreSQL 8.0.2 underneath, so they have PostgreSQL's shape: result sets
/// with Redshift's type names, command tags ("SELECT 3", "UPDATE 1"), INFO notices, and errors with their SQLSTATE.
///
/// `answer(to:parameters:state:)` asks each area in turn (`<area>Answer`, in `SampleRedshift+<Area>.swift`); the first
/// answer that isn't nil is Redshift's. The session's own answers come last (`sessionAnswer`: transactions, SET, RESET,
/// SHOW and the session's facts), then the ones here: reads of the made-up tables (with `column = value` filters, one
/// sort column, LIMIT and OFFSET), row changes, and a done tag for other DDL. An unknown statement gets a syntax error,
/// and one naming a table that isn't there gets 42P01.
///
/// The helpers below are there for every area's answers: `rows`, `done`, `error`, and the name and clause readers.
nonisolated extension SampleRedshiftData {
    /// What an area answers with: given the statement's text without comments or the semicolon, the same text with its
    /// ASCII letters in upper case (so a range found in one is the same range in the other), its parameters' values, and
    /// the session's state, which it may change; nil for a statement that isn't the area's.
    typealias AreaAnswer = (_ text: String, _ upper: String, _ parameters: [RelationalParameter], _ state: inout SampleRedshiftSessionState)
        -> [RelationalEvent]?

    /// The areas' answers, in the order they're asked.
    private static var areaAnswers: [AreaAnswer] {
        [signInAnswer, catalogAnswer, ddlAnswer, queryAnswer, transferAnswer, opsAnswer, healthAnswer, accessAnswer, sharingAnswer, clusterAnswer,
         sessionAnswer]
    }

    /// The events Redshift sends for a statement, following what it changes in the session.
    static func answer(to sql: String, parameters: [RelationalParameter] = [], state: inout SampleRedshiftSessionState) -> [RelationalEvent] {
        let text = statementText(sql)
        let upper = upperCase(text)
        let ending = ["ROLLBACK", "ABORT", "END", "COMMIT", "ROLLBACK WORK", "COMMIT WORK", "END TRANSACTION", "ROLLBACK TRANSACTION"]
        if state.transactionStatus == .failed, !ending.contains(upper) {
            return [.message(error("25P02", "current transaction is aborted, commands ignored until end of transaction block"))]
        }
        // What Redshift runs only outside a transaction block is refused in one, whichever area answers it.
        let words = upper.split(whereSeparator: { $0.isWhitespace || $0 == "(" }).map(String.init)
        if state.transactionStatus != .idle, let alone = mustRunAlone(text, words: words, state: state) {
            return failing([.message(error("25001", "\(alone) cannot run inside a transaction block"))], state: &state)
        }
        for area in areaAnswers {
            if let events = area(text, upper, parameters, &state) { return failing(events, state: &state) }
        }
        return failing(baseAnswer(text, upper: upper, parameters: parameters, state: &state), state: &state)
    }

    /// An error inside a transaction fails it, as PostgreSQL's does.
    private static func failing(_ events: [RelationalEvent], state: inout SampleRedshiftSessionState) -> [RelationalEvent] {
        let failed = events.contains { if case .message(let message) = $0 { message.severity == .error } else { false } }
        guard failed, state.transactionStatus == .inTransaction else { return events }
        state.transactionStatus = .failed
        return events + [.transactionStatus(.failed)]
    }

    private static func baseAnswer(_ text: String, upper: String, parameters: [RelationalParameter], state: inout SampleRedshiftSessionState)
        -> [RelationalEvent] {
        let words = upper.split(whereSeparator: { $0.isWhitespace || $0 == "(" }).map(String.init)
        let first = words.first ?? ""
        switch first {
        case "SELECT", "WITH":
            return select(text, upper: upper, parameters: parameters, state: state)
        case "INSERT", "UPDATE", "DELETE":
            return change(text, upper: upper, verb: first, parameters: parameters, state: state)
        case "TRUNCATE":
            // TRUNCATE commits the transaction it runs in.
            let ended = state.transactionStatus == .inTransaction
            state.transactionStatus = .idle
            return (ended ? [.transactionStatus(.idle)] : []) + [done("TRUNCATE TABLE")]
        case "VACUUM", "ANALYZE", "CALL", "COPY", "UNLOAD", "CANCEL":
            return [done(first)]
        case "CREATE", "ALTER", "DROP", "COMMENT", "GRANT", "REVOKE", "REFRESH":
            // CREATE OR REPLACE VIEW's tag is CREATE VIEW; CREATE MATERIALIZED VIEW's and CREATE EXTERNAL TABLE's have three words.
            let tag = words.filter { !["OR", "REPLACE", "TEMP", "TEMPORARY", "LOCAL"].contains($0) }
            let length = ["MATERIALIZED", "EXTERNAL", "DEFAULT"].contains(tag.dropFirst().first ?? "") ? 3 : 2
            return [done(tag.prefix(length).joined(separator: " "))]
        default:
            return [.message(syntaxError(text))]
        }
    }

    /// The words of a statement Redshift runs only outside a transaction block, as its error names it ("VACUUM", "CREATE
    /// DATABASE", "ALTER TABLE APPEND"); nil for others. Which statements those are is `RedshiftDDLTransactions`' to say,
    /// the one list consoles and scripts go by too, with ALTER TABLE and DROP TABLE of one of the made-up external tables.
    static func mustRunAlone(_ text: String, words: [String], state: SampleRedshiftSessionState) -> String? {
        let first = words.first ?? ""
        let second = words.dropFirst().first ?? ""
        if ["ALTER", "DROP"].contains(first), second == "TABLE" {
            let name = text.split(whereSeparator: \.isWhitespace).dropFirst(2).first { !["IF", "EXISTS"].contains($0.uppercased()) }
            if let name, table(named: String(name), state: state)?.kind == .externalTable, RedshiftDDLTransactions.runsAlone(.externalTable) {
                return first + " EXTERNAL TABLE"
            }
        }
        guard RedshiftDDLTransactions.runsAlone(text) else { return nil }
        switch first {
        case "VACUUM", "GRANT", "REVOKE":
            return first
        case "COPY":
            return "COPY JOB"
        case "CREATE" where words.contains("LIBRARY"):
            return "CREATE LIBRARY"
        case "CREATE" where second == "EXTERNAL":
            return words.prefix(3).joined(separator: " ")
        case "ALTER" where second == "TABLE":
            return words.contains("APPEND") ? "ALTER TABLE APPEND" : "ALTER TABLE ALTER COLUMN"
        default:
            return words.prefix(2).joined(separator: " ")
        }
    }

    // MARK: Reading the made-up tables

    /// A read of a made-up table: a count, or its rows (the columns named, or all of them), filtered by `column = value`
    /// conditions, sorted by one column and paged with LIMIT and OFFSET. A leader-node-only function beside a table gets
    /// Redshift's INFO notices and error.
    private static func select(_ text: String, upper: String, parameters: [RelationalParameter], state: SampleRedshiftSessionState)
        -> [RelationalEvent] {
        guard let from = keywordRange(" FROM ", in: upper) else { return [.message(syntaxError(text))] }
        let relation = String(text[from.upperBound...].drop { $0.isWhitespace }.prefix { !$0.isWhitespace && $0 != ")" })
        guard let table = table(named: relation, state: state) else {
            return [.message(error("42P01", "relation \"\(relationName(relation))\" does not exist"))]
        }
        let leaderOnly = leaderOnlyFunctions(in: upper)
        if !leaderOnly.isEmpty {
            return leaderOnly.map { .message(RelationalMessage(severity: .info, code: "00000", message: "Function \"\($0)()\" not supported.")) }
                + [.message(error("0A000", "Specified types or functions (one per INFO message) not supported on Amazon Redshift tables."))]
        }
        var found = table.rows
        if let condition = clause("WHERE", in: text, upper: upper) {
            found = found.filter { matches($0, condition, table: table, parameters: parameters) }
        }
        if upper.hasPrefix("SELECT COUNT(*)") {
            return rows([("count", "bigint")], [[String(found.count)]])
        }
        if let order = clause("ORDER BY", in: text, upper: upper) {
            let parts = order.split(separator: ",").first.map { $0.split(whereSeparator: \.isWhitespace).map(String.init) } ?? []
            if let column = parts.first.map({ unquote($0).lowercased() }), let index = table.columns.firstIndex(where: { $0.name == column }) {
                let numeric = [.integer, .decimal, .floatingPoint].contains(table.columns[index].category)
                found.sort { lhs, rhs in
                    let left = lhs[index] ?? "", right = rhs[index] ?? ""
                    return numeric ? (Double(left) ?? 0) < (Double(right) ?? 0) : left < right
                }
                if parts.dropFirst().first?.uppercased() == "DESC" { found.reverse() }
            }
        }
        let offset = number(after: " OFFSET ", in: upper) ?? 0
        let limit = number(after: " LIMIT ", in: upper) ?? found.count
        found = Array(found.dropFirst(offset).prefix(limit))
        // The columns the statement names, when each is one of the table's; every column otherwise.
        var list = "*"
        if upper.hasPrefix("SELECT "), let start = upper.index(upper.startIndex, offsetBy: 7, limitedBy: from.lowerBound) {
            list = text[start..<from.lowerBound].trimmingCharacters(in: .whitespaces)
        }
        let named = list.split(separator: ",").map { unquote(String($0)).lowercased() }
        let indexes = named.compactMap { name in table.columns.firstIndex { $0.name == name } }
        guard list != "*", !named.isEmpty, indexes.count == named.count else {
            return rows(table.columns.map { ($0.name, $0.type) }, found)
        }
        return rows(indexes.map { (table.columns[$0].name, table.columns[$0].type) }, found.map { row in indexes.map { row[$0] } })
    }

    /// The leader-node-only functions a statement calls, in lower case.
    static func leaderOnlyFunctions(in upper: String) -> [String] {
        ["CURRENT_SCHEMA", "CURRENT_SCHEMAS", "VERSION", "FORMAT_TYPE", "HAS_TABLE_PRIVILEGE", "HAS_SCHEMA_PRIVILEGE", "HAS_DATABASE_PRIVILEGE",
         "PG_GET_VIEWDEF", "PG_GET_EXPR", "PG_GET_CONSTRAINTDEF", "PG_GET_USERBYID", "PG_TABLE_IS_VISIBLE", "OBJ_DESCRIPTION", "COL_DESCRIPTION"]
            .filter { upper.contains($0 + "(") }.map { $0.lowercased() }
    }

    /// INSERT, UPDATE or DELETE: refused for views and a shared database's tables; otherwise the count of rows it would
    /// change, though the made-up rows stay as they are.
    private static func change(_ text: String, upper: String, verb: String, parameters: [RelationalParameter], state: SampleRedshiftSessionState)
        -> [RelationalEvent] {
        let marker = verb == "INSERT" ? " INTO " : verb == "DELETE" ? " FROM " : "UPDATE "
        guard let range = keywordRange(marker, in: upper) else { return [.message(syntaxError(text))] }
        let relation = String(text[range.upperBound...].drop { $0.isWhitespace }.prefix { !$0.isWhitespace && $0 != "(" })
        guard let table = table(named: relation, state: state) else {
            return [.message(error("42P01", "relation \"\(relationName(relation))\" does not exist"))]
        }
        if database(table.database)?.type == "shared" {
            return [.message(error("0A000", "Can't modify objects in a shared database."))]
        }
        if table.kind != .table {
            return [.message(error("0A000", "cannot change view \"\(table.name)\""))]
        }
        if verb == "INSERT" {
            let count = valueGroups(in: text, upper: upper)
            return [.rowsAffected(count, summary: "INSERT 0 \(count)")]
        }
        let count = clause("WHERE", in: text, upper: upper).map { condition in
            table.rows.filter { matches($0, condition, table: table, parameters: parameters) }.count
        } ?? table.rows.count
        return [.rowsAffected(count, summary: "\(verb) \(count)")]
    }

    /// How many rows an INSERT's VALUES gives: its parenthesized groups, outside quotes; 1 for INSERT … SELECT.
    private static func valueGroups(in text: String, upper: String) -> Int {
        guard let values = keywordRange("VALUES", in: upper) else { return 1 }
        var count = 0, depth = 0, quoted = false
        for character in text[values.upperBound...] {
            switch character {
            case "'":
                quoted.toggle()
            case "(" where !quoted:
                if depth == 0 { count += 1 }
                depth += 1
            case ")" where !quoted:
                depth -= 1
            default:
                break
            }
        }
        return max(count, 1)
    }

    // MARK: Names

    /// A made-up table by the name a statement gives it: `name`, `schema.name` or `database.schema.name`, quoted or not;
    /// a bare name is looked for in the search path.
    static func table(named written: String, state: SampleRedshiftSessionState) -> Table? {
        let parts = nameParts(written)
        switch parts.count {
        case 1:
            let path = state.searchPath.map { $0 == "$user" ? state.user : $0 }
            return path.lazy.compactMap { schema in tables.first { $0.database == state.database && $0.schema == schema && $0.name == parts[0] } }.first
        case 2:
            return tables.first { $0.database == state.database && $0.schema == parts[0] && $0.name == parts[1] }
        case 3:
            return tables.first { $0.database == parts[0] && $0.schema == parts[1] && $0.name == parts[2] }
        default:
            return nil
        }
    }

    /// A dotted name's parts as Redshift keeps them: quotes taken off, and folded to lower case, quoted or not
    /// (`enable_case_sensitive_identifier` is off).
    static func nameParts(_ written: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var quoted = false
        for character in written {
            if character == "\"" {
                quoted.toggle()
            } else if character == ".", !quoted {
                parts.append(current.lowercased())
                current = ""
            } else {
                current.append(character)
            }
        }
        parts.append(current.lowercased())
        return parts
    }

    /// A relation's name as Redshift's errors write it.
    static func relationName(_ written: String) -> String {
        nameParts(written).joined(separator: ".")
    }

    /// A name or value without its quotes, single or double.
    static func unquote(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        for quote: Character in ["'", "\""] where trimmed.count >= 2 && trimmed.first == quote && trimmed.last == quote {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    /// The schema an unqualified name is looked for in first: the search path's first schema that exists.
    static func currentSchema(_ state: SampleRedshiftSessionState) -> String? {
        let existing = schemas(in: state.database).map(\.name)
        return state.searchPath.map { $0 == "$user" ? state.user : $0 }.first { existing.contains($0) }
    }

    // MARK: Statements and clauses

    /// A statement without the comments before it or the semicolons after it.
    static func statementText(_ sql: String) -> String {
        var text = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        while true {
            if text.hasPrefix("--") {
                text = text.firstIndex(of: "\n").map { String(text[text.index(after: $0)...]) } ?? ""
            } else if text.hasPrefix("/*"), let end = text.range(of: "*/") {
                text = String(text[end.upperBound...])
            } else {
                break
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        while text.hasSuffix(";") { text = String(text.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        return text
    }

    /// A statement with its ASCII letters in upper case and every other byte as it was, so its indices are the
    /// statement's.
    static func upperCase(_ text: String) -> String {
        String(decoding: text.utf8.map { (97...122).contains($0) ? $0 - 32 : $0 }, as: UTF8.self)
    }

    /// Where a keyword is in an upper-cased statement, outside quotes.
    static func keywordRange(_ keyword: String, in upper: String) -> Range<String.Index>? {
        var searchFrom = upper.startIndex
        while let range = upper.range(of: keyword, range: searchFrom..<upper.endIndex) {
            if upper[..<range.lowerBound].filter({ $0 == "'" }).count % 2 == 0 { return range }
            searchFrom = range.upperBound
        }
        return nil
    }

    /// A clause's text (after WHERE, ORDER BY…), up to the next clause.
    static func clause(_ keyword: String, in text: String, upper: String) -> String? {
        guard let start = keywordRange(" " + keyword + " ", in: upper) else { return nil }
        let rest = upper[start.upperBound...]
        let end = [" ORDER BY ", " LIMIT ", " OFFSET ", " GROUP BY "].compactMap { rest.range(of: $0)?.lowerBound }.min() ?? upper.endIndex
        return String(text[start.upperBound..<end]).trimmingCharacters(in: .whitespaces)
    }

    /// The number after a keyword (" LIMIT ").
    static func number(after keyword: String, in upper: String) -> Int? {
        guard let range = keywordRange(keyword, in: upper) else { return nil }
        return upper[range.upperBound...].split(whereSeparator: \.isWhitespace).first.flatMap { Int($0) }
    }

    /// Whether a row meets `column = value` and `column IS NULL` conditions joined by AND, a value being a literal or a
    /// parameter (`$1`); any other condition matches every row.
    static func matches(_ row: RelationalRow, _ condition: String, table: Table, parameters: [RelationalParameter] = []) -> Bool {
        let parts = condition.replacingOccurrences(of: #"\s+(?i:and)\s+"#, with: "\u{0}", options: .regularExpression).split(separator: "\u{0}")
        return parts.allSatisfy { part in
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if upperCase(trimmed).hasSuffix(" IS NULL") {
                let name = unquote(String(trimmed.dropLast(8))).lowercased()
                return table.columns.firstIndex { $0.name == name }.map { row[$0] == nil } ?? true
            }
            let sides = trimmed.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard sides.count == 2, let index = table.columns.firstIndex(where: { $0.name == unquote(sides[0]).lowercased() }) else { return true }
            if sides[1].hasPrefix("$"), let number = Int(sides[1].dropFirst()), parameters.indices.contains(number - 1) {
                return row[index] == parameters[number - 1].value
            }
            return row[index] == unquote(sides[1])
        }
    }

    // MARK: Events

    /// A result set: columns with Redshift's type names, and their rows.
    static func rows(_ columns: [(name: String, type: String)], _ values: [RelationalRow]) -> [RelationalEvent] {
        [.columns(columns.map { RelationalColumn(name: $0.name, type: RelationalColumnType(name: $0.type, category: category(of: $0.type))) }),
         .rows(RelationalRowBatch(rows: values)), .resultEnded(rowCount: values.count, summary: "SELECT \(values.count)")]
    }

    /// A statement done, with its command tag: "SET", "CREATE TABLE".
    static func done(_ tag: String) -> RelationalEvent {
        .rowsAffected(0, summary: tag)
    }

    /// Redshift's error: its SQLSTATE and sentence.
    static func error(_ code: String, _ message: String, detail: String? = nil, hint: String? = nil, position: Int? = nil) -> RelationalMessage {
        RelationalMessage(severity: .error, code: code, message: message, detail: detail, hint: hint, position: position)
    }

    /// Redshift's syntax error at a statement's first word.
    static func syntaxError(_ text: String) -> RelationalMessage {
        let word = text.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? text
        return error("42601", "syntax error at or near \"\(word)\"", position: 1)
    }

    /// How a Redshift type's values behave.
    static func category(of type: String) -> RelationalValueCategory {
        let name = type.lowercased()
        let base = name.split(separator: "(").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? name
        switch base {
        case "smallint", "integer", "bigint", "int2", "int4", "int8", "int": return .integer
        case "numeric", "decimal": return .decimal
        case "real", "double precision", "float4", "float8", "float": return .floatingPoint
        case "boolean", "bool": return .boolean
        case "character varying", "varchar", "character", "char", "bpchar", "text", "name", "unknown": return .text
        case "date": return .date
        case "time without time zone", "time", "time with time zone", "timetz": return .time
        case "timestamp without time zone", "timestamp": return .timestamp
        case "timestamp with time zone", "timestamptz": return .timestampWithTimeZone
        case "super": return .json
        case "varbyte", "varbinary", "binary varying": return .binary
        case "geometry", "geography": return .spatial
        default: return base.hasPrefix("interval") ? .interval : .other
        }
    }
}
#endif
