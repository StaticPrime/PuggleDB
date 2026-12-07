import Foundation

/// A table tab's row changes written in Snowflake's SQL, in the order they run (deletes, updates, inserts), each with
/// its `?` parameters (or literals in their place, for a preview).
///
/// - Rows are found by the table's primary key (Snowflake doesn't enforce one, so the caller checks that each UPDATE and
///   DELETE changed exactly one row, and rolls back otherwise). A table without a key takes new rows only.
/// - An UPDATE is followed by a SELECT that reads the row back by its key after the change; an INSERT that gives every
///   key column a value by one that reads it by that key (Snowflake's INSERT returns no rows). The rows read back show
///   defaults and what Snowflake made of the values.
/// - Values are sent as text, which Snowflake converts into the column's type where it's used; BINARY, semi-structured,
///   spatial and vector values go through their conversion (`SnowflakeLiterals.converted`), and since Snowflake takes
///   no conversions in an INSERT's VALUES, a row that needs one is inserted with `INSERT … SELECT`.
/// - A row of nothing but defaults is `INSERT … (first column) VALUES (DEFAULT)`: Snowflake has no DEFAULT VALUES.
struct SnowflakeRowChangeStatements {
    typealias Statement = (sql: String, parameters: [RelationalParameter])

    let changes: RelationalRowChanges
    let table: RelationalTableDetails
    let literals: Bool

    private var name: String { table.object.ref.name }
    private var target: String { SnowflakeNames.qualified(table.object.ref) }

    func statements() throws -> [Statement] {
        guard !changes.deletes.isEmpty || !changes.updates.isEmpty || !changes.inserts.isEmpty else { return [] }
        if let refusal = SnowflakeTableKind(table).editingRefusal(name) { throw DatabaseError.invalidWrite(message: refusal) }
        var result: [Statement] = []
        for key in changes.deletes.sorted(by: { Self.order($0) < Self.order($1) }) {
            result.append(try delete(key))
        }
        for (key, edits) in changes.updates.sorted(by: { Self.order($0.key) < Self.order($1.key) }) {
            result += try update(key, edits)
        }
        for (index, row) in changes.inserts.enumerated() {
            result += try insert(row, defaults: changes.insertDefaults.indices.contains(index) ? changes.insertDefaults[index] : [])
        }
        return result
    }

    // MARK: Statements

    private func delete(_ key: RelationalRowChanges.RowKey) throws -> Statement {
        var writer = Writer(literals: literals)
        let found = try keyValues(key)
        return ("DELETE FROM " + target + " WHERE " + writer.condition(found, types: types), writer.parameters)
    }

    private func update(_ key: RelationalRowChanges.RowKey, _ edits: [ScalarName: String?]) throws -> [Statement] {
        let sets = ordered(edits)
        guard !sets.isEmpty else { return [] }
        let found = try keyValues(key)
        let after = found.map { column in (name: column.name, value: edits[ScalarName(column.name)] ?? column.value) }
        var writer = Writer(literals: literals)
        let assignments = sets.map { SnowflakeNames.quoted($0.name) + " = " + writer.value($0.value, type: types($0.name)) }.joined(separator: ", ")
        let sql = "UPDATE " + target + " SET " + assignments + " WHERE " + writer.condition(found, types: types)
        var reading = Writer(literals: literals)
        let readBack = "SELECT * FROM " + target + " WHERE " + reading.condition(after, types: types)
        return [(sql, writer.parameters), (readBack, reading.parameters)]
    }

    private func insert(_ row: [ScalarName: String?], defaults: Set<ScalarName>) throws -> [Statement] {
        let values = ordered(row.filter { !defaults.contains($0.key) })
        var writer = Writer(literals: literals)
        var sql = "INSERT INTO " + target
        if values.isEmpty {
            guard let first = table.columns.min(by: { $0.position < $1.position })?.name ?? defaults.map(\.text).min() else {
                throw DatabaseError.invalidWrite(message: "The columns of “\(name)” weren’t read, so the new row can’t be written. Nothing was changed.")
            }
            sql += " (" + SnowflakeNames.quoted(first) + ") VALUES (DEFAULT)"
        } else {
            let list = values.map { SnowflakeNames.quoted($0.name) }.joined(separator: ", ")
            let written = values.map { writer.value($0.value, type: types($0.name)) }.joined(separator: ", ")
            let converts = values.contains { $0.value != nil && SnowflakeLiterals.needsConversion(types($0.name)) }
            sql += " (" + list + ") " + (converts ? "SELECT " + written : "VALUES (" + written + ")")
        }
        let identity = table.rowIdentity
        let keys = identity.compactMap { column in values.first { ScalarName.same($0.name, column) } }
        guard !identity.isEmpty, keys.count == identity.count, keys.allSatisfy({ $0.value != nil }) else { return [(sql, writer.parameters)] }
        var reading = Writer(literals: literals)
        let readBack = "SELECT * FROM " + target + " WHERE " + reading.condition(keys, types: types)
        return [(sql, writer.parameters), (readBack, reading.parameters)]
    }

    // MARK: Columns

    private func info(_ name: String) -> RelationalColumnInfo? {
        table.columns.first { ScalarName.same($0.name, name) }
    }

    private func types(_ name: String) -> RelationalColumnType? {
        info(name)?.type
    }

    /// The values to write, in the table's column order, then names it doesn't have.
    private func ordered(_ values: [ScalarName: String?]) -> [(name: String, value: String?)] {
        values.map { (name: $0.key.text, value: $0.value) }.sorted { position($0.name) < position($1.name) }
    }

    private func position(_ name: String) -> (Int, String) {
        (info(name)?.position ?? Int.max, name)
    }

    /// The values a row is found by: its primary key's.
    private func keyValues(_ key: RelationalRowChanges.RowKey) throws -> [(name: String, value: String?)] {
        let identity = table.rowIdentity
        guard !identity.isEmpty else {
            throw DatabaseError.invalidWrite(message: "“\(name)” has no primary key to find its rows by, so rows can be added to it here, "
                + "but not changed or deleted.")
        }
        return try identity.map { column in
            guard let value = key.values[ScalarName(column)] else {
                throw DatabaseError.invalidWrite(message: "The row’s “\(column)” wasn’t read, so the row can’t be found by it. Nothing was changed.")
            }
            return (name: column, value: value)
        }
    }

    /// A row key in a fixed order, so statements come out the same each time.
    private static func order(_ key: RelationalRowChanges.RowKey) -> String {
        key.values.map { $0.key.text + "\u{1}" + ($0.value.map { "v" + $0 } ?? "n") }.sorted().joined(separator: "\u{2}")
    }

    // MARK: Writing values

    /// Values written into a statement: parameters (`?`, sent as text) collected in order, or literals in their place,
    /// each converted where its type needs it.
    struct Writer {
        let literals: Bool
        var parameters: [RelationalParameter] = []

        /// A value written into a column.
        mutating func value(_ text: String?, type: RelationalColumnType?) -> String {
            guard let text else { return "NULL" }
            if literals {
                let literal = SnowflakeLiterals.needsConversion(type) ? SnowflakeNames.literal(text) : SnowflakeLiterals.plain(text, type: type)
                return SnowflakeLiterals.converted(literal, type: type)
            }
            parameters.append(RelationalParameter(value: text, type: SnowflakeColumnTypes.textBind))
            return SnowflakeLiterals.converted("?", type: type)
        }

        /// `A = ? AND B IS NULL …`: values compared with what's stored.
        mutating func condition(_ values: [(name: String, value: String?)], types: (String) -> RelationalColumnType?) -> String {
            values.map { column in
                let name = SnowflakeNames.quoted(column.name)
                guard column.value != nil else { return name + " IS NULL" }
                return name + " = " + value(column.value, type: types(column.name))
            }.joined(separator: " AND ")
        }
    }
}

/// Rows written as Snowflake INSERTs, for copying, exports and table copies: one statement per group of rows (at most
/// 16,384, the most one VALUES list takes), values as literals by their columns' types. Rows with a BINARY,
/// semi-structured, spatial or vector column, or a FLOAT column holding `inf`, `-inf` or `NaN`, are inserted with
/// `INSERT … SELECT … FROM VALUES`, where those columns' values go as text and are converted in the SELECT.
enum SnowflakeInsertStatements {
    static func statements(into table: RelationalObjectRef, columns: [RelationalColumn], rows: [RelationalRow], rowsPerStatement: Int) -> [String] {
        guard !rows.isEmpty, !columns.isEmpty else { return [] }
        let name = SnowflakeNames.qualified(table)
        let list = columns.map { SnowflakeNames.quoted($0.name) }.joined(separator: ", ")
        let size = min(max(rowsPerStatement, 1), 16_384)
        return stride(from: 0, to: rows.count, by: size).map { start in
            let batch = rows[start..<min(start + size, rows.count)]
            func value(_ row: RelationalRow, _ column: Int) -> String? { row.indices.contains(column) ? row[column] : nil }
            // Columns written as text and converted in a SELECT: those whose type needs a conversion, and FLOAT columns
            // holding a value that isn't a plain number.
            let asText = columns.indices.map { column in
                let type = columns[column].type
                if SnowflakeLiterals.needsConversion(type) { return true }
                guard SnowflakeValues.category(of: type) == .floatingPoint else { return false }
                return batch.contains { row in value(row, column).map { SnowflakeLiterals.number($0) == nil } ?? false }
            }
            let lines = batch.map { row in
                "  (" + columns.indices.map { column -> String in
                    guard let text = value(row, column) else { return "NULL" }
                    return asText[column] ? SnowflakeNames.literal(text) : SnowflakeLiterals.plain(text, type: columns[column].type)
                }.joined(separator: ", ") + ")"
            }
            guard asText.contains(true) else {
                return "INSERT INTO " + name + " (" + list + ") VALUES\n" + lines.joined(separator: ",\n") + ";"
            }
            let selected = columns.indices.map { column -> String in
                let written = "COLUMN\(column + 1)"
                guard asText[column] else { return written }
                let type = columns[column].type
                return SnowflakeLiterals.needsConversion(type) ? SnowflakeLiterals.converted(written, type: type) : written + "::FLOAT"
            }
            return "INSERT INTO " + name + " (" + list + ")\nSELECT " + selected.joined(separator: ", ") + "\nFROM VALUES\n"
                + lines.joined(separator: ",\n") + ";"
        }
    }
}
