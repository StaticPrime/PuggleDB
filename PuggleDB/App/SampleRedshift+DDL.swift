#if DEBUG
import Foundation
import PuggleDBKit

/// What the made-up account answers for the DDL area, from the made-up data (`SampleRedshiftData.swift`): the views
/// over a table and the relations a view reads, from pg_depend as the rebuild and Show Dependencies ask
/// (`RedshiftDDLDependencies`); an IDENTITY column's lowest and highest values, which a rebuild reads to number new rows
/// after them; and a rebuild's copy of the rows into the new table. The other DDL the structure tab, Script As and the
/// rebuild run gets its done tag from the base answers (`SampleRedshiftAnswers.swift`), which also refuse what Redshift
/// runs only outside a transaction block, a VARCHAR made longer among them. The area answers no CREATE, ALTER or DROP
/// itself, so those on external schemas and datashares reach the Sharing area's answers (SEAMS.md, “The made-up
/// account: statements left to sharing”).
nonisolated extension SampleRedshiftData {
    /// The answer to one of the area's statements; nil for any other.
    static func ddlAnswer(to text: String, upper: String, parameters: [RelationalParameter], state: inout SampleRedshiftSessionState)
        -> [RelationalEvent]? {
        if upper.hasPrefix("SELECT DISTINCT VIEW_NS.NSPNAME AS VIEW_SCHEMA,") { return viewsOverAnswer(text, state: state) }
        if upper.hasPrefix("SELECT DISTINCT USED_NS.NSPNAME AS USED_SCHEMA,") { return relationsReadAnswer(text, state: state) }
        if upper.hasPrefix("SELECT MIN("), let answer = lowestAndHighest(text, upper: upper, state: state) { return answer }
        if upper.hasPrefix("INSERT INTO "), let answer = rebuildCopy(text, upper: upper, state: state) { return answer }
        return nil
    }

    /// A rebuild's `INSERT INTO schema.puggledb_rebuild_t (…) SELECT … FROM schema.t`: the made-up table's rows copied
    /// into its new table, which the made-up data doesn't keep. Nil for any other INSERT.
    private static func rebuildCopy(_ text: String, upper: String, state: SampleRedshiftSessionState) -> [RelationalEvent]? {
        let target = String(text.dropFirst("INSERT INTO ".count).prefix { !$0.isWhitespace && $0 != "(" })
        guard nameParts(target).last?.hasPrefix(RedshiftTablePlanner.rebuildPrefix) == true,
              let from = upper.range(of: "\nFROM ", options: .backwards) ?? upper.range(of: " FROM ", options: .backwards) else { return nil }
        let source = String(text[from.upperBound...].drop { $0.isWhitespace }.prefix { !$0.isWhitespace && $0 != ")" })
        guard let table = table(named: source, state: state) else {
            return [.message(error("42P01", "relation \"\(relationName(source))\" does not exist"))]
        }
        return [.rowsAffected(table.rows.count, summary: "INSERT 0 \(table.rows.count)")]
    }

    // MARK: Dependencies

    /// The relations a made-up view or materialized view reads: the names after FROM and JOIN in its text, a bare one in
    /// the view's own schema. A late-binding view records none, as Redshift's don't.
    static func relationsRead(by view: Table) -> [(schema: String, name: String)] {
        guard view.kind == .view || view.kind == .materializedView, let text = view.viewText else { return [] }
        let words = text.split(whereSeparator: { $0.isWhitespace || $0 == "(" || $0 == ")" || $0 == ";" || $0 == "," }).map(String.init)
        var found: [(schema: String, name: String)] = []
        for (index, word) in words.enumerated() where ["FROM", "JOIN"].contains(word.uppercased()) && index + 1 < words.count {
            let parts = nameParts(words[index + 1])
            let relation = parts.count == 1 ? (view.schema, parts[0]) : (parts[parts.count - 2], parts[parts.count - 1])
            if !found.contains(where: { $0 == relation }) { found.append(relation) }
        }
        return found
    }

    /// The `(used_ns.nspname = 's' AND used.relname = 'n')` and `view_ns.nspname = 's' AND view.relname = 'n'` pairs a
    /// dependency query names, quotes taken off.
    private static func namedPairs(_ text: String, schema: String, name: String) -> [(schema: String, name: String)] {
        let value = " = '((?:[^']|'')*)'"
        let pattern = NSRegularExpression.escapedPattern(for: schema) + value + " AND " + NSRegularExpression.escapedPattern(for: name) + value
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return expression.matches(in: text, range: range).compactMap { match in
            guard let first = Range(match.range(at: 1), in: text), let second = Range(match.range(at: 2), in: text) else { return nil }
            return (text[first].replacingOccurrences(of: "''", with: "'"), text[second].replacingOccurrences(of: "''", with: "'"))
        }
    }

    /// `RedshiftDDLDependencies.viewsQuery`: each view or materialized view that reads one of the relations named, with
    /// its owner, and the relation it reads.
    private static func viewsOverAnswer(_ text: String, state: SampleRedshiftSessionState) -> [RelationalEvent] {
        let named = namedPairs(text, schema: "used_ns.nspname", name: "used.relname")
        var found: [RelationalRow] = []
        for view in tables where view.database == state.database {
            for read in relationsRead(by: view) where named.contains(where: { $0 == read }) {
                found.append([view.schema, view.name, view.owner, read.schema, read.name])
            }
        }
        found.sort { ($0[0] ?? "", $0[1] ?? "") < ($1[0] ?? "", $1[1] ?? "") }
        return rows([("view_schema", "name"), ("view_name", "name"), ("view_owner", "name"), ("used_schema", "name"), ("used_name", "name")], found)
    }

    /// `RedshiftDDLDependencies.usedQuery`: the relations a view reads, each with its kind ("r" a table, "v" a view).
    private static func relationsReadAnswer(_ text: String, state: SampleRedshiftSessionState) -> [RelationalEvent] {
        let named = namedPairs(text, schema: "view_ns.nspname", name: "view.relname")
        var found: [RelationalRow] = []
        for pair in named {
            guard let view = tables.first(where: { $0.database == state.database && $0.schema == pair.schema && $0.name == pair.name }) else { continue }
            for read in relationsRead(by: view) {
                let used = tables.first { $0.database == state.database && $0.schema == read.schema && $0.name == read.name }
                found.append([read.schema, read.name, used?.isView == true ? "v" : "r"])
            }
        }
        return rows([("used_schema", "name"), ("used_name", "name"), ("used_kind", "char")], found)
    }

    // MARK: Identity columns

    /// `SELECT MIN(a), MAX(a), … FROM table`: each column's lowest and highest value among the made-up rows, as numbers;
    /// nil for a read that isn't only MIN and MAX of a made-up table's columns.
    private static func lowestAndHighest(_ text: String, upper: String, state: SampleRedshiftSessionState) -> [RelationalEvent]? {
        guard let from = keywordRange(" FROM ", in: upper) else { return nil }
        let list = text[text.index(text.startIndex, offsetBy: 7)..<from.lowerBound]
        let relation = String(text[from.upperBound...].trimmingCharacters(in: .whitespaces).prefix { !$0.isWhitespace })
        guard let table = table(named: relation, state: state) else { return nil }
        var columns: [(name: String, type: String)] = []
        var values: RelationalRow = []
        for part in list.split(separator: ",") {
            let call = part.trimmingCharacters(in: .whitespaces)
            let upperCall = call.uppercased()
            guard upperCall.hasPrefix("MIN(") || upperCall.hasPrefix("MAX("), call.hasSuffix(")") else { return nil }
            let column = unquote(String(call.dropFirst(4).dropLast())).lowercased()
            guard let index = table.columns.firstIndex(where: { $0.name == column }) else {
                return [.message(error("42703", "column \"\(column)\" does not exist"))]
            }
            let numbers = table.rows.compactMap { $0[index].flatMap { Int64($0) } }
            let value = upperCall.hasPrefix("MIN(") ? numbers.min() : numbers.max()
            columns.append((upperCall.hasPrefix("MIN(") ? "min" : "max", "bigint"))
            values.append(value.map(String.init))
        }
        return rows(columns, [values])
    }
}
#endif
