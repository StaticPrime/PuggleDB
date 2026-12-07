#if DEBUG
import Foundation
import PuggleDBKit

/// What the made-up account answers for the Transfer area: COPY and UNLOAD, and what Redshift says of them after, for
/// the session that ran them: `pg_last_copy_count()`, `pg_last_copy_id()`, `pg_last_unload_count()`, and the rows a COPY
/// couldn't load in STL_LOAD_ERRORS (a provisioned cluster's) and SYS_LOAD_ERROR_DETAIL (Serverless's, and a cluster's
/// too). Imports, exports, copies and dumps send INSERT, SELECT and DDL, which the shared answers take.
///
/// - A COPY loads as many rows as its table holds, as if the files held them again; NOLOAD loads none. Files under a
///   path with `bad` in it hold one more row that Redshift can't load: the COPY fails with Redshift's words (and loads
///   nothing), unless MAXERROR lets the row be left out. A path with `missing` in it has no files.
/// - An UNLOAD writes the rows its query reads. A path with `taken` in it has files already, so Redshift refuses to write
///   there unless ALLOWOVERWRITE or CLEANPATH says otherwise.
///
/// A session remembers its last COPY and UNLOAD in `areaState`, under keys starting "transfer.".
nonisolated extension SampleRedshiftData {
    /// The answer to one of the area's statements; nil for any other.
    static func transferAnswer(to text: String, upper: String, parameters: [RelationalParameter], state: inout SampleRedshiftSessionState)
        -> [RelationalEvent]? {
        if upper.hasPrefix("COPY ") { return copy(text, upper: upper, state: &state) }
        if upper.hasPrefix("UNLOAD") { return unload(text, upper: upper, state: &state) }
        guard upper.hasPrefix("SELECT ") else { return nil }
        switch upper {
        case "SELECT PG_LAST_COPY_COUNT()":
            return rows([("pg_last_copy_count", "bigint")], [[state.areaState[TransferKey.copyCount] ?? "0"]])
        case "SELECT PG_LAST_COPY_ID()":
            return rows([("pg_last_copy_id", "integer")], [[state.areaState[TransferKey.copyID] ?? "-1"]])
        case "SELECT PG_LAST_UNLOAD_COUNT()":
            return rows([("pg_last_unload_count", "bigint")], [[state.areaState[TransferKey.unloadCount] ?? "0"]])
        default:
            break
        }
        if keywordRange(" FROM STL_LOAD_ERRORS", in: upper) != nil {
            // Asked for by pg_last_copy_id(), the rows of the session's last COPY: none when that one loaded every row.
            let error = upper.contains("PG_LAST_COPY_ID()") && state.areaState[TransferKey.errorQueryID] != state.areaState[TransferKey.copyID]
                ? nil : loadError(state)
            return rows([("btrim", "text"), ("line_number", "bigint"), ("btrim", "text"), ("btrim", "text"), ("position", "integer"),
                         ("err_code", "integer"), ("btrim", "text"), ("btrim", "text"), ("btrim", "text")],
                        error.map { [[$0.file, String($0.line), $0.column, $0.type, "0", String($0.code), $0.reason, $0.rawLine, $0.rawValue]] } ?? [])
        }
        if keywordRange(" FROM SYS_LOAD_ERROR_DETAIL", in: upper) != nil {
            // The session's last COPY that had any.
            return rows([("btrim", "text"), ("line_number", "bigint"), ("btrim", "text"), ("btrim", "text"), ("position", "integer"),
                         ("error_code", "integer"), ("btrim", "text")],
                        loadError(state).map { [[$0.file, String($0.line), $0.column, $0.type, "0", String($0.code), $0.reason]] } ?? [])
        }
        return nil
    }

    /// The keys of what a session remembers of its COPY and UNLOAD.
    private enum TransferKey {
        static let copyID = "transfer.lastCopyID"
        static let copyCount = "transfer.lastCopyCount"
        static let unloadCount = "transfer.lastUnloadCount"
        /// The last COPY that had a row it couldn't load: its query ID, table (`database.schema.name`) and file.
        static let errorQueryID = "transfer.lastErrorQueryID"
        static let errorTable = "transfer.lastErrorTable"
        static let errorFile = "transfer.lastErrorFile"
        /// The query ID the session's next COPY gets.
        static let nextQueryID = "transfer.nextQueryID"
    }

    // MARK: COPY

    private static func copy(_ text: String, upper: String, state: inout SampleRedshiftSessionState) -> [RelationalEvent] {
        let afterCopy = text.dropFirst(5).drop { $0.isWhitespace }
        let written = String(afterCopy.prefix { !$0.isWhitespace && $0 != "(" })
        guard let table = table(named: written, state: state) else {
            return [.message(error("42P01", "relation \"\(relationName(written))\" does not exist"))]
        }
        if database(table.database)?.type == "shared" {
            return [.message(error("0A000", "Can't modify objects in a shared database."))]
        }
        guard table.kind == .table else {
            return [.message(error("0A000", "cannot copy to \(table.kind == .externalTable ? "external table" : "view") \"\(table.name)\""))]
        }
        guard let source = literal(after: "FROM", in: text, upper: upper) else { return [.message(syntaxError(text))] }
        let queryID = nextQueryID(&state)
        state.areaState[TransferKey.copyID] = String(queryID)
        state.areaState[TransferKey.copyCount] = "0"
        let lowered = source.lowercased()
        if lowered.contains("missing") {
            let prefix = source.dropFirst(5).drop { $0 != "/" }.dropFirst()
            return [.message(error("XX000", "The specified S3 prefix '\(prefix)' does not exist"))]
        }
        let noLoad = clauseKeyword("NOLOAD", in: upper) != nil
        let allowed = number(after: "MAXERROR ", in: upper) ?? 0
        var events: [RelationalEvent] = []
        var skipped = 0
        if lowered.contains("bad") {
            state.areaState[TransferKey.errorQueryID] = String(queryID)
            state.areaState[TransferKey.errorTable] = [table.database, table.schema, table.name].joined(separator: ".")
            state.areaState[TransferKey.errorFile] = source.hasSuffix("/") ? source + "part-0001.csv" : source
            guard allowed >= 1 else {
                let system = state.deployment == .serverless ? "sys_load_error_detail" : "stl_load_errors"
                return [.message(error("XX000", "Load into table '\(table.name)' failed.  Check '\(system)' system table for details."))]
            }
            skipped = 1
        }
        let loaded = noLoad ? 0 : table.rows.count
        state.areaState[TransferKey.copyCount] = String(loaded)
        if !noLoad {
            events.append(.message(RelationalMessage(severity: .info, code: "00000",
                                                     message: "Load into table '\(table.name)' completed, \(loaded) record(s) loaded successfully.")))
        }
        if skipped > 0 {
            let system = state.deployment == .serverless ? "sys_load_error_detail" : "stl_load_errors"
            events.append(.message(RelationalMessage(severity: .info, code: "00000",
                                                     message: "Load into table '\(table.name)' completed, \(skipped) record(s) could not be loaded.  "
                                                         + "Check '\(system)' system table for details.")))
        }
        return events + [done("COPY")]
    }

    /// A row a COPY couldn't load, as the load-error tables give it.
    private struct LoadError {
        let file: String
        let line: Int
        let column: String
        /// The column's type as the load-error tables write it.
        let type: String
        let code: Int
        let reason: String
        let rawLine: String
        let rawValue: String
    }

    /// The row the session's last COPY that had one couldn't load: the line after the table's rows, whose first value
    /// the first column can't hold (letters in a number, or text longer than it takes).
    private static func loadError(_ state: SampleRedshiftSessionState) -> LoadError? {
        guard let name = state.areaState[TransferKey.errorTable], let file = state.areaState[TransferKey.errorFile] else { return nil }
        let parts = name.split(separator: ".", maxSplits: 2).map(String.init)
        guard parts.count == 3, let table = tables.first(where: { $0.database == parts[0] && $0.schema == parts[1] && $0.name == parts[2] }),
              let column = table.columns.first else { return nil }
        let numeric = [.integer, .decimal].contains(column.category)
        let value = numeric ? "abc" : String(repeating: "x", count: 300)
        let rest = (table.rows.first ?? []).dropFirst().map { $0 ?? "" }
        let type = column.type == "bigint" ? "Long" : column.category == .decimal ? "Decimal" : "Integer"
        return LoadError(file: file, line: table.rows.count + 1, column: column.name, type: loadErrorType(column.type), code: numeric ? 1207 : 1204,
                         reason: numeric ? "Invalid digit, Value 'a', Pos 0, Type: \(type)" : "String length exceeds DDL length",
                         rawLine: ([value] + rest).joined(separator: ","), rawValue: value)
    }

    /// A type as STL_LOAD_ERRORS writes it: `int4`, `int8`, `varchar`.
    private static func loadErrorType(_ type: String) -> String {
        let base = type.split(separator: "(").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? type
        switch base {
        case "smallint": return "int2"
        case "integer": return "int4"
        case "bigint": return "int8"
        case "character varying": return "varchar"
        case "character": return "bpchar"
        case "timestamp without time zone": return "timestamp"
        default: return base
        }
    }

    // MARK: UNLOAD

    private static func unload(_ text: String, upper: String, state: inout SampleRedshiftSessionState) -> [RelationalEvent] {
        guard let open = text.firstIndex(of: "("), let query = literal(at: text.index(after: open), in: text),
              let destination = literal(after: "TO", in: text, upper: upper) else {
            return [.message(syntaxError(text))]
        }
        state.areaState[TransferKey.unloadCount] = "0"
        if destination.lowercased().contains("taken"), clauseKeyword("ALLOWOVERWRITE", in: upper) == nil, clauseKeyword("CLEANPATH", in: upper) == nil {
            return [.message(error("XX000", "Specified unload destination on S3 is not empty. Consider using a different bucket / prefix, manifest file, "
                                       + "cleaning existing files, or using the ALLOWOVERWRITE option."))]
        }
        var inner = state
        let read = answer(to: query, state: &inner)
        if let failure = read.first(where: { if case .message(let message) = $0 { message.severity == .error } else { false } }) {
            return [failure]
        }
        let count = read.reduce(0) { total, event in
            if case .rows(let batch) = event { return total + batch.rows.count }
            return total
        }
        state.areaState[TransferKey.unloadCount] = String(count)
        return [.message(RelationalMessage(severity: .info, code: "00000", message: "UNLOAD completed, \(count) record(s) unloaded successfully.")),
                done("UNLOAD")]
    }

    // MARK: Reading the statements

    /// The query ID the session's next COPY gets, as `pg_last_copy_id()` gives it after.
    private static func nextQueryID(_ state: inout SampleRedshiftSessionState) -> Int {
        let next = Int(state.areaState[TransferKey.nextQueryID] ?? "") ?? 4_207_301
        state.areaState[TransferKey.nextQueryID] = String(next + 1)
        return next
    }

    /// The string literal after a clause's keyword ("FROM", "TO"), outside quotes: its text, quotes and backslashes
    /// undoubled.
    private static func literal(after keyword: String, in text: String, upper: String) -> String? {
        guard let range = clauseKeyword(keyword, in: upper) else { return nil }
        return literal(at: range.upperBound, in: text)
    }

    /// Where a clause's keyword is in an upper-cased statement, outside quotes: a word of its own, after blank space or a
    /// line break (the Kit writes each of COPY's and UNLOAD's clauses on a line of its own), before blank space or a quote.
    private static func clauseKeyword(_ keyword: String, in upper: String) -> Range<String.Index>? {
        var searchFrom = upper.startIndex
        while let range = upper.range(of: keyword, range: searchFrom..<upper.endIndex) {
            let before = range.lowerBound == upper.startIndex ? " " : upper[upper.index(before: range.lowerBound)]
            let after = range.upperBound == upper.endIndex ? " " : upper[range.upperBound]
            if before.isWhitespace, after.isWhitespace || after == "'", upper[..<range.lowerBound].filter({ $0 == "'" }).count % 2 == 0 {
                return range
            }
            searchFrom = range.upperBound
        }
        return nil
    }

    /// The string literal that starts at `start` (its opening quote, or blank space before it), as Redshift reads it:
    /// a quote doubled or after a backslash is a quote, and a backslash escapes the character after it.
    private static func literal(at start: String.Index, in text: String) -> String? {
        var index = text[start...].firstIndex { !$0.isWhitespace } ?? text.endIndex
        guard index < text.endIndex, text[index] == "'" else { return nil }
        index = text.index(after: index)
        var value = ""
        while index < text.endIndex {
            let character = text[index]
            let next = text.index(after: index)
            if character == "\\", next < text.endIndex {
                value.append(text[next])
                index = text.index(after: next)
            } else if character == "'" {
                guard next < text.endIndex, text[next] == "'" else { return value }
                value.append("'")
                index = text.index(after: next)
            } else {
                value.append(character)
                index = next
            }
        }
        return nil
    }
}
#endif
