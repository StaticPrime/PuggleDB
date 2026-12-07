import Foundation

/// One row of a SHOW or DESCRIBE command's result, by column name in lower case (`name`, `is_dynamic`, `null?`).
struct SnowflakeShowRow: Hashable, Sendable {
    /// The columns' texts; a NULL column isn't here.
    let values: [String: String]

    init(_ values: [String: String]) {
        self.values = values
    }

    /// A row of a result whose columns are `columns`; of two columns with one name, the first.
    init(columns: [String], row: RelationalRow) {
        var values: [String: String] = [:]
        for (column, value) in zip(columns, row) where values[column] == nil {
            if let value { values[column] = value }
        }
        self.values = values
    }

    /// A column's text; nil when it's NULL or the command has no such column.
    subscript(_ column: String) -> String? { values[column] }

    /// A column's text; nil when it's NULL, empty or missing.
    func text(_ column: String) -> String? {
        guard let value = values[column]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    /// Whether a column says yes: `Y`, `YES`, `TRUE` or `ON`, in any case.
    func flag(_ column: String) -> Bool {
        ["Y", "YES", "TRUE", "ON"].contains((values[column] ?? "").trimmingCharacters(in: .whitespaces).uppercased())
    }

    func int64(_ column: String) -> Int64? {
        values[column].flatMap { Int64($0.trimmingCharacters(in: .whitespaces)) }
    }

    var name: String { values["name"] ?? "" }
}

/// SHOW and DESCRIBE, which Snowflake answers from its metadata without a warehouse, so browsing never wakes one.
///
/// SHOW gives at most 10,000 rows, and a command that would give more fails unless it has a LIMIT: `pagedRows` asks
/// for 10,000 at a time, each page after the first from the last name it read (`LIMIT 10000 FROM 'name'`, which may
/// give that row again: it's kept once).
enum SnowflakeShowCommands {
    static let pageSize = 10_000

    /// A command's rows.
    static func rows(_ sql: String, on connection: any RelationalConnection) async throws -> [SnowflakeShowRow] {
        let result = try await connection.query(sql)
        let columns = result.columns.map { $0.name.lowercased() }
        return result.rows.map { SnowflakeShowRow(columns: columns, row: $0) }
    }

    /// A command's rows, or none when Snowflake refuses the command itself: what a SHOW adds that a table can do without
    /// (its unique and foreign keys, a dynamic table's lag), so an account or stand-in without it still shows the rest.
    /// A lost connection or a cancel still throws.
    static func optionalRows(_ sql: String, on connection: any RelationalConnection) async throws -> [SnowflakeShowRow] {
        do {
            return try await rows(sql, on: connection)
        } catch is RelationalStatementError {
            return []
        }
    }

    /// Every row of a SHOW command that takes `LIMIT … FROM`, a page at a time. The command's rows must be in name
    /// order and their names unique (one schema's tables, one database's schemas).
    static func pagedRows(_ command: String, on connection: any RelationalConnection) async throws -> [SnowflakeShowRow] {
        var all: [SnowflakeShowRow] = []
        var seen: Set<String> = []
        var sql = command + " LIMIT \(pageSize)"
        while true {
            let page = try await rows(sql, on: connection)
            var added = 0
            for row in page where seen.insert(key(row)).inserted {
                all.append(row)
                added += 1
            }
            guard page.count >= pageSize, added > 0, let last = page.last?["name"] else { return all }
            try Task.checkCancellation()
            sql = command + " LIMIT \(pageSize) FROM " + SnowflakeNames.literal(last)
        }
    }

    /// A command's first 10,000 rows, and whether there may be more (a full page): for listings across a database,
    /// whose rows are in schema order, so a name can't say where the next page starts.
    static func firstPage(_ command: String, on connection: any RelationalConnection) async throws -> (rows: [SnowflakeShowRow], isFull: Bool) {
        let rows = try await rows(command + " LIMIT \(pageSize)", on: connection)
        return (rows, rows.count >= pageSize)
    }

    private static func key(_ row: SnowflakeShowRow) -> String {
        [row["database_name"] ?? "", row["schema_name"] ?? "", row["kind"] ?? "", row.name].joined(separator: "\u{0}")
    }

    // MARK: Words

    /// `LIKE '…'` that matches a name, and maybe a few more: SHOW's LIKE ignores case and reads `_` and `%` as
    /// wildcards (which match themselves too), so the rows are then matched by name. A backslash goes as `_`, which
    /// matches it whether or not SHOW reads it as an escape.
    static func like(_ name: String) -> String {
        "LIKE " + SnowflakeNames.literal(pattern(name))
    }

    /// `LIKE '%…%'` for names containing what a search field holds, case ignored; `*` and `%` stand for any run, and
    /// `_` for any character.
    static func likeContaining(_ text: String) -> String {
        "LIKE " + SnowflakeNames.literal("%" + pattern(text.replacingOccurrences(of: "*", with: "%")) + "%")
    }

    private static func pattern(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "_")
    }

    /// `SCHEMA DB.S`, as `IN` names one.
    static func schemaScope(_ database: String, _ schema: String) -> String {
        "SCHEMA " + SnowflakeNames.qualified([database, schema])
    }

    /// `DATABASE DB`, as `IN` names one.
    static func databaseScope(_ database: String) -> String {
        "DATABASE " + SnowflakeNames.quoted(database)
    }
}
