import Foundation

/// A table tab's row changes written in SQLite, in the order they run (deletes, updates, inserts), each with its `?`
/// parameters (or literals in their place, for a preview).
///
/// - A table's rows are found by their rowid, or by the primary key of a WITHOUT ROWID table (an INTEGER PRIMARY KEY is
///   the rowid by another name). Each UPDATE and DELETE touches one row, which the caller checks.
/// - An UPDATE is followed by a SELECT that reads the row back as stored (by its key after the change); an INSERT into a
///   rowid table by one that reads it by `last_insert_rowid()`, and one into a WITHOUT ROWID table returns it
///   (`RETURNING *`). The rows read back show defaults, generated columns and what triggers changed.
/// - Generated columns and a virtual table's hidden columns are never written: setting one is refused.
/// - Values are written by their column's type (`SQLiteQueryValue`): JSON in a JSONB column becomes JSONB, true and false
///   are 1 and 0 in a BOOLEAN one.
/// - A view's rows change only through its INSTEAD OF triggers, so without one for the change it's refused. Its rows are
///   found by every value they were read with. SQLite doesn't count the rows a trigger changes in a view's place, so the
///   caller can't check that one row changed: an UPDATE or DELETE changes a row only when exactly one row of the view has
///   those values (none when several do), and is sent with a SELECT of what the view then holds for them, which also
///   keeps the caller from counting.
struct SQLiteRowChangeStatements {
    typealias Statement = (sql: String, parameters: [RelationalParameter])

    let changes: RelationalRowChanges
    let table: RelationalTableDetails
    let literals: Bool

    private var name: String { table.object.ref.name }
    private var target: String { SQLiteNames.qualified(table.object.ref.database, name) }
    private var isView: Bool { table.object.kind == .view }

    func statements() throws -> [Statement] {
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
        try checkView(event: "DELETE", columns: [])
        var writer = Writer(literals: literals)
        let found = try keyValues(key)
        guard isView else { return ("DELETE FROM " + target + " WHERE " + writer.condition(found, types: types), writer.parameters) }
        let sql = "DELETE FROM " + target + " WHERE " + soleRow(found, &writer) + ";\n"
            + "SELECT * FROM " + target + " WHERE " + writer.condition(found, types: types)
        return (sql, writer.parameters)
    }

    private func update(_ key: RelationalRowChanges.RowKey, _ edits: [ScalarName: String?]) throws -> [Statement] {
        let sets = try written(edits)
        guard !sets.isEmpty else { return [] }
        try checkView(event: "UPDATE", columns: sets.map(\.name))
        let found = try keyValues(key)
        let after = found.map { column in (name: column.name, value: edits[ScalarName(column.name)] ?? column.value) }
        var writer = Writer(literals: literals)
        let assignments = sets.map { SQLiteNames.quoted($0.name) + " = " + writer.value($0.value, type: types($0.name)) }.joined(separator: ", ")
        var sql = "UPDATE " + target + " SET " + assignments + " WHERE "
        if isView {
            sql += soleRow(found, &writer) + ";\nSELECT * FROM " + target + " WHERE " + writer.condition(after, types: types)
            return [(sql, writer.parameters)]
        }
        sql += writer.condition(found, types: types)
        var reading = Writer(literals: literals)
        let readBack = "SELECT " + readList + " FROM " + target + " WHERE " + reading.condition(after, types: types)
        return [(sql, writer.parameters), (readBack, reading.parameters)]
    }

    private func insert(_ row: [ScalarName: String?], defaults: Set<ScalarName>) throws -> [Statement] {
        let values = try written(row.filter { !defaults.contains($0.key) })
        try checkView(event: "INSERT", columns: [])
        var writer = Writer(literals: literals)
        var sql = "INSERT INTO " + target
        if values.isEmpty {
            sql += " DEFAULT VALUES"
        } else {
            sql += " (" + values.map { SQLiteNames.quoted($0.name) }.joined(separator: ", ") + ") VALUES ("
                + values.map { writer.value($0.value, type: types($0.name)) }.joined(separator: ", ") + ")"
        }
        if isView { return [(sql, writer.parameters)] }
        guard let rowID = rowIDColumn else { return [(sql + " RETURNING *", writer.parameters)] }
        let readBack = "SELECT " + readList + " FROM " + target + " WHERE " + SQLiteNames.quoted(rowID) + " = last_insert_rowid()"
        return [(sql, writer.parameters), (readBack, [])]
    }

    /// `values AND (SELECT count(*) FROM view WHERE values) = 1`: a view's row, only when no other row has its values.
    private func soleRow(_ values: [(name: String, value: String?)], _ writer: inout Writer) -> String {
        let condition = writer.condition(values, types: types)
        return condition + " AND (SELECT count(*) FROM " + target + " WHERE " + writer.condition(values, types: types) + ") = 1"
    }

    // MARK: Columns

    /// What a read-back selects: `rowid, *` when rows are found by the rowid, which `*` leaves out.
    private var readList: String {
        table.rowIDName.map { SQLiteTableQuerySQL.rowIDColumn($0) + ", *" } ?? "*"
    }

    /// The column a new row is found by again through `last_insert_rowid()`: the rowid by the name it's read by, or
    /// the INTEGER PRIMARY KEY that is the rowid; nil for a WITHOUT ROWID table.
    private var rowIDColumn: String? {
        if let rowID = table.rowIDName { return rowID }
        guard let definition = table.definition.flatMap(SQLiteTableDefinition.init(sql:)), !definition.withoutRowID,
              table.rowIdentity.count == 1 else { return nil }
        return table.rowIdentity[0]
    }

    private func info(_ name: String) -> RelationalColumnInfo? {
        table.columns.first { ScalarName.same($0.name, name) } ?? table.columns.first { SQLiteNames.same($0.name, name) }
    }

    /// A column's type: the rowid's is INTEGER.
    private func types(_ name: String) -> RelationalColumnType? {
        if let rowID = table.rowIDName, SQLiteNames.same(rowID, name) { return RelationalColumnType(name: "INTEGER", category: .integer, nativeID: "INTEGER") }
        return info(name)?.type
    }

    /// The values to write, in the table's column order (the rowid first), refusing generated and hidden columns.
    private func written(_ values: [ScalarName: String?]) throws -> [(name: String, value: String?)] {
        let ordered = values.map { (name: $0.key.text, value: $0.value) }.sorted { position($0.name) < position($1.name) }
        for column in ordered {
            guard let info = info(column.name) else { continue }
            if info.computedExpression != nil {
                throw DatabaseError.invalidWrite(message: "“\(info.name)” is a generated column: SQLite works out its values, so they can’t be set. "
                    + "Nothing was changed.")
            }
            if info.isHidden {
                throw DatabaseError.invalidWrite(message: "“\(info.name)” is one of the virtual table’s hidden columns, so it can’t be set here. "
                    + "Nothing was changed.")
            }
        }
        return ordered
    }

    /// Where a column comes: the rowid first, then the table's columns in order, then names it doesn't have.
    private func position(_ name: String) -> (Int, String) {
        if let rowID = table.rowIDName, SQLiteNames.same(rowID, name) { return (-1, name) }
        return (info(name)?.position ?? Int.max, name)
    }

    /// The values a row is found by: its identity's for a table, every value it was read with for a view.
    private func keyValues(_ key: RelationalRowChanges.RowKey) throws -> [(name: String, value: String?)] {
        if isView {
            let values = key.values.map { (name: $0.key.text, value: $0.value) }.sorted { position($0.name) < position($1.name) }
            guard !values.isEmpty else {
                throw DatabaseError.invalidWrite(message: "The row’s values weren’t read, so it can’t be found in “\(name)”. Nothing was changed.")
            }
            return values
        }
        let identity = table.rowIdentity
        guard !identity.isEmpty else {
            throw DatabaseError.invalidWrite(message: "“\(name)” has no rowid or primary key to find its rows by, so rows can be added to it here, "
                + "but not changed or deleted.")
        }
        return try identity.map { column in
            guard let value = key.values[ScalarName(column)] ?? key.values.first(where: { SQLiteNames.same($0.key.text, column) })?.value else {
                throw DatabaseError.invalidWrite(message: "The row’s “\(column)” wasn’t read, so the row can’t be found by it. Nothing was changed.")
            }
            return (name: column, value: value)
        }
    }

    /// Refuses a change to a view without an INSTEAD OF trigger for it (for an UPDATE, one that fires when `columns`
    /// are set).
    private func checkView(event: String, columns: [String]) throws {
        guard isView else { return }
        let fires = table.triggers.contains { trigger in
            trigger.timing.uppercased() == "INSTEAD OF" && trigger.events.contains { written in
                let words = written.split(separator: " ", maxSplits: 2).map(String.init)
                guard words.first?.uppercased() == event else { return false }
                guard words.count == 3, words[1].uppercased() == "OF" else { return true }
                let listed = words[2].split(separator: ",").map { SQLiteSource.unquoted($0.trimmingCharacters(in: .whitespaces)) }
                return columns.contains { column in listed.contains { SQLiteNames.same($0, column) } }
            }
        }
        guard !fires else { return }
        let action = event == "INSERT" ? "added to" : event == "DELETE" ? "deleted from" : "changed in"
        throw DatabaseError.invalidWrite(message: "Rows can’t be \(action) the view “\(name)”: SQLite changes a view’s rows only through an "
            + "INSTEAD OF \(event) trigger\(event == "UPDATE" ? " on the columns changed" : ""), and it has none. Change the tables it reads instead.")
    }

    /// A row key in a fixed order, so statements come out the same each time.
    private static func order(_ key: RelationalRowChanges.RowKey) -> String {
        key.values.map { $0.key.text + "\u{1}" + ($0.value.map { "v" + $0 } ?? "n") }.sorted().joined(separator: "\u{2}")
    }

    // MARK: Writing values

    /// Values written into a statement: parameters (`?`) collected in order, or literals in their place.
    struct Writer {
        let literals: Bool
        var parameters: [RelationalParameter] = []

        /// A value written into a column.
        mutating func value(_ text: String?, type: RelationalColumnType?) -> String {
            let value = SQLiteQueryValue(text, type: type)
            if literals || value == .null { return value.literal }
            parameters.append(value.parameter)
            return value.placeholder
        }

        /// `a = ? AND b IS NULL …`: values compared with what's stored.
        mutating func condition(_ values: [(name: String, value: String?)], types: (String) -> RelationalColumnType?) -> String {
            values.map { column in
                let name = SQLiteNames.quoted(column.name)
                guard let text = column.value else { return name + " IS NULL" }
                let value = SQLiteQueryValue(text, type: types(column.name), storing: false)
                if literals { return name + " = " + value.literal }
                parameters.append(value.parameter)
                return name + " = " + value.placeholder
            }.joined(separator: " AND ")
        }
    }
}

/// Rows written as SQLite INSERTs, for copying, exports and table copies: one statement per group of rows, with a
/// multi-row VALUES list, and values as literals by their columns' types (`SQLiteQueryValue`; a column without a declared
/// type as a value's text reads, since its values may each be stored differently).
enum SQLiteInsertStatements {
    static func statements(into table: RelationalObjectRef, columns: [RelationalColumn], rows: [RelationalRow], rowsPerStatement: Int) -> [String] {
        guard !rows.isEmpty else { return [] }
        let name = SQLiteNames.qualified(table.database, table.name)
        guard !columns.isEmpty else { return rows.map { _ in "INSERT INTO " + name + " DEFAULT VALUES;" } }
        let list = columns.map { SQLiteNames.quoted($0.name) }.joined(separator: ", ")
        // A column without a declared type is typed by its first value; its others may be stored otherwise.
        let types = columns.map { $0.type.name.isEmpty ? nil : $0.type }
        let size = max(rowsPerStatement, 1)
        return stride(from: 0, to: rows.count, by: size).map { start in
            let lines = rows[start..<min(start + size, rows.count)].map { row in
                "  (" + columns.indices.map { SQLiteQueryValue(row.indices.contains($0) ? row[$0] : nil, type: types[$0]).literal }
                    .joined(separator: ", ") + ")"
            }
            return "INSERT INTO " + name + " (" + list + ") VALUES\n" + lines.joined(separator: ",\n") + ";"
        }
    }
}
