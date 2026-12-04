import Foundation

/// The statements that make a table tab's changes.
///
/// Rows are found by the table's row identity: `key = $n::type` for each identity column (`IS NULL` for a key that's
/// NULL). Values are parameters cast to their columns' types, the casts without length or precision so a value too
/// long fails instead of being cut short. UPDATE sets only the edited columns, in the table's column order. INSERT
/// leaves out the columns left to their defaults, generated columns, and identity columns without a value (an
/// identity GENERATED ALWAYS column given one adds OVERRIDING SYSTEM VALUE); with nothing left it's DEFAULT VALUES.
/// INSERT and UPDATE end with `RETURNING *`, so the app can show the row as the server stored it: generated keys,
/// defaults, what triggers changed.
struct PGRowChangeStatements {
    let changes: PGRowChanges
    let table: PGTableDetails
    /// Literals in place of parameters, for reading.
    let literals: Bool

    /// The table's columns by name, scalar by scalar: of two whose names differ only in how an accent is written, each
    /// value is cast to its own column's type.
    private var columns: [ScalarName: PGColumnInfo] {
        Dictionary(table.columns.map { (ScalarName($0.name), $0) }, uniquingKeysWith: { first, _ in first })
    }

    func statements() throws -> [(sql: String, parameters: [String?])] {
        let identity = table.rowIdentity
        if identity.isEmpty, !changes.updates.isEmpty || !changes.deletes.isEmpty {
            throw DatabaseError.invalidWrite(message: "“\(table.relation.ref.name)” has no primary key or unique key of columns that can’t be "
                + "NULL, so its rows can’t be changed or deleted, only added.")
        }
        var statements: [(sql: String, parameters: [String?])] = []
        let relation = table.relation.ref.qualifiedName
        for key in changes.deletes.sorted(by: Self.keyOrder(identity)) {
            var values = Values(literals: literals)
            let condition = try self.condition(for: key, identity: identity, values: &values)
            statements.append(("DELETE FROM \(relation) WHERE \(condition)", values.parameters))
        }
        for (key, edits) in changes.updates.sorted(by: { Self.keyOrder(identity)($0.key, $1.key) }) where !edits.isEmpty {
            var values = Values(literals: literals)
            let assignments = ordered(Array(edits.keys)).map { name in
                PostgresSQL.quoteIdentifier(name.text) + " = " + values.add(edits[name] ?? nil, type: castName(name))
            }
            let condition = try self.condition(for: key, identity: identity, values: &values)
            statements.append(("UPDATE \(relation) SET \(assignments.joined(separator: ", ")) WHERE \(condition) RETURNING *", values.parameters))
        }
        for (index, row) in changes.inserts.enumerated() {
            let defaults = index < changes.insertDefaults.count ? changes.insertDefaults[index] : []
            var values = Values(literals: literals)
            var names: [String] = []
            var written: [String] = []
            var overriding = false
            for name in ordered(Array(row.keys)) where !defaults.contains(name) {
                let value = row[name] ?? nil
                if let column = columns[name] {
                    if column.generatedExpression != nil { continue }
                    if column.identity != .none {
                        guard value != nil else { continue }
                        if column.identity == .always { overriding = true }
                    }
                }
                names.append(PostgresSQL.quoteIdentifier(name.text))
                written.append(values.add(value, type: castName(name)))
            }
            if names.isEmpty {
                statements.append(("INSERT INTO \(relation) DEFAULT VALUES RETURNING *", []))
            } else {
                let override = overriding ? " OVERRIDING SYSTEM VALUE" : ""
                statements.append(("INSERT INTO \(relation) (\(names.joined(separator: ", ")))\(override) VALUES (\(written.joined(separator: ", "))) RETURNING *",
                                   values.parameters))
            }
        }
        return statements
    }

    /// `key = $n::type AND …`.
    private func condition(for key: PGRowChanges.RowKey, identity: [String], values: inout Values) throws -> String {
        try identity.map { name in
            guard let value = key.values[ScalarName(name)] else {
                throw DatabaseError.invalidWrite(message: "A changed row has no “\(name)” value to find it by, so nothing was changed.")
            }
            guard let value else { return PostgresSQL.quoteIdentifier(name) + " IS NULL" }
            return PostgresSQL.quoteIdentifier(name) + " = " + values.add(value, type: castName(ScalarName(name)))
        }.joined(separator: " AND ")
    }

    /// Column names in the table's order, then any it doesn't have, by name.
    private func ordered(_ names: [ScalarName]) -> [ScalarName] {
        let columns = self.columns
        return names.sorted { left, right in
            switch (columns[left]?.position, columns[right]?.position) {
            case let (l?, r?): l < r
            case (_?, nil): true
            case (nil, _?): false
            case (nil, nil): ScalarName.precedes(left.text, right.text)
            }
        }
    }

    private func castName(_ column: ScalarName) -> String? {
        columns[column].map { PGCastTypes.castName($0.type.name) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Keys in a steady order: by their identity values.
    private static func keyOrder(_ identity: [String]) -> (PGRowChanges.RowKey, PGRowChanges.RowKey) -> Bool {
        { left, right in
            let l = identity.map { (left.values[ScalarName($0)] ?? nil) ?? "\u{0}" }
            let r = identity.map { (right.values[ScalarName($0)] ?? nil) ?? "\u{0}" }
            return l.lexicographicallyPrecedes(r, by: ScalarName.precedes)
        }
    }

    /// Parameters as they're added, or literals.
    private struct Values {
        let literals: Bool
        var parameters: [String?] = []

        mutating func add(_ value: String?, type: String?) -> String {
            if literals { return PGValues.typedLiteral(value, typeName: type ?? "") }
            parameters.append(value)
            return "$\(parameters.count)" + (type.map { "::" + $0 } ?? "")
        }
    }

    /// The statements to read, in a transaction as they're sent.
    func preview() throws -> String {
        let statements = try statements()
        guard !statements.isEmpty else { return "" }
        return (["BEGIN;"] + statements.map { $0.sql + ";" } + ["COMMIT;"]).joined(separator: "\n")
    }
}
