import Foundation

/// The T-SQL statements that make a table tab’s changes: deletes, then updates, then inserts, each a batch of its own
/// with its parameters (`@p1`…, sent as Unicode text), for the caller to run inside one transaction it rolls back when
/// any of them fails.
///
/// **Finding rows.** A row is found by the table’s row identity (`key = @p1 AND …`, `IS NULL` for a NULL key). A table
/// without one is changed optimistically: the row is found by every column the row key holds whose type `=` can
/// compare (not `text`, `ntext`, `image`, `xml`, `json`, spatial, `vector` or `sql_variant`), so a row someone changed
/// in the meantime isn’t found. Either way each UPDATE and DELETE checks `@@ROWCOUNT` right after and fails with a
/// sentence when it touched no row or several, so the caller’s transaction can be rolled back.
///
/// **Values.** Each parameter is Unicode text that SQL Server converts to its column’s type, except where that goes
/// wrong: binary values are read from their `0x…` text (`CONVERT(varbinary(max), @p1, 1)`), and `datetime` and
/// `smalldatetime` values pass through `datetime2`, whose reading of `YYYY-MM-DD` doesn’t depend on SET DATEFORMAT and
/// whose result is then compared as the column’s own type. An ASCII value compared with a `char` or `varchar` key is
/// converted to `varchar` so the key’s index stays usable. An XML value loses its declaration (`<?xml … ?>`), which
/// SQL Server doesn’t keep and whose encoding Unicode text would contradict.
///
/// **What’s written.** UPDATE sets the edited columns in the table’s order, leaving out the ones the server writes
/// (computed, row version, GENERATED ALWAYS and identity columns). INSERT leaves out those too, the columns left to
/// their defaults, and identity columns without a value; an identity column given one is written with IDENTITY_INSERT
/// on, and off again whatever happens. With nothing left it’s DEFAULT VALUES. INSERT and UPDATE return the row as the
/// server stored it (`OUTPUT inserted.*`): generated keys, defaults, what triggers changed. SQL Server refuses OUTPUT
/// without INTO on a table with enabled triggers, so there the row is read back with a SELECT by its key or its new
/// identity value instead, when there’s one to find it by.
struct SQLServerRowChangeStatements {
    /// What to save.
    let changes: RelationalRowChanges
    /// The table the changes are to, as the catalog describes it.
    let table: RelationalTableDetails
    /// Literals in place of parameters, for reading.
    let literals: Bool

    /// The type every parameter is sent as: Unicode text, which the statements convert where they must.
    static let parameterType = RelationalColumnType(name: "nvarchar(max)", category: .text)

    /// The table's columns by name, scalar by scalar: of two whose names differ only in how an accent is written (which a
    /// binary collation keeps apart), each value is written for its own column.
    private var columns: [ScalarName: RelationalColumnInfo] {
        Dictionary(table.columns.map { (ScalarName($0.name), $0) }, uniquingKeysWith: { first, _ in first })
    }

    private var objectName: String { SQLServerQueryText.qualified(table.object.ref) }

    /// Whether SQL Server refuses OUTPUT without INTO: the table has an enabled trigger.
    private var hasTriggers: Bool { table.triggers.contains(where: \.isEnabled) }

    /// The statements, in order, each with its parameters; throws a sentence when a changed row can’t be found by
    /// anything.
    func statements() throws -> [(sql: String, parameters: [RelationalParameter])] {
        let identity = table.rowIdentity
        let finder = try Finder(identity: identity, columns: columns, table: table, changes: changes)
        var statements: [(sql: String, parameters: [RelationalParameter])] = []
        for key in changes.deletes.sorted(by: finder.keyOrder) {
            var values = Values(literals: literals)
            let condition = try finder.condition(for: key, values: &values)
            statements.append(("DELETE FROM \(objectName) WHERE \(condition);\n" + finder.rowCountCheck(deleting: true), values.parameters))
        }
        for (key, edits) in changes.updates.sorted(by: { finder.keyOrder($0.key, $1.key) }) {
            if let statement = try update(key: key, edits: edits, finder: finder) { statements.append(statement) }
        }
        for (index, row) in changes.inserts.enumerated() {
            let defaults = index < changes.insertDefaults.count ? changes.insertDefaults[index] : []
            statements.append(insert(row, defaults: defaults, identity: identity))
        }
        return statements
    }

    // MARK: Updates

    private func update(key: RelationalRowChanges.RowKey, edits: [ScalarName: String?], finder: Finder) throws
        -> (sql: String, parameters: [RelationalParameter])? {
        let columns = self.columns
        let writable = ordered(Array(edits.keys)).filter { name in columns[name].map(Self.isWritten) ?? true }
        guard !writable.isEmpty else { return nil }
        var values = Values(literals: literals)
        var assigned: [ScalarName: String] = [:]
        let assignments = writable.map { name -> String in
            let written = values.add(edits[name] ?? nil, column: columns[name], comparing: false)
            assigned[name] = written
            return SQLServerQueryText.bracketed(name.text) + " = " + written
        }
        let condition = try finder.condition(for: key, values: &values)
        var sql = "UPDATE \(objectName) SET \(assignments.joined(separator: ", "))"
        if !hasTriggers { sql += " OUTPUT inserted.*" }
        sql += " WHERE \(condition);\n" + finder.rowCountCheck(deleting: false)
        if hasTriggers, finder.isByKey {
            // The row as stored, found by its key, with the new values of key columns the edit changed.
            var readBack = Values(literals: literals, parameters: values.parameters)
            let lookup = try finder.identity.map { name -> String in
                if let written = assigned[ScalarName(name)] {
                    return edits[ScalarName(name)].flatMap { $0 } == nil ? SQLServerQueryText.bracketed(name) + " IS NULL"
                        : SQLServerQueryText.bracketed(name) + " = " + written
                }
                return try finder.comparison(name, in: key, values: &readBack)
            }
            values = readBack
            sql += "\nSELECT * FROM \(objectName) WHERE \(lookup.joined(separator: " AND "));"
        }
        return (sql, values.parameters)
    }

    // MARK: Inserts

    private func insert(_ row: [ScalarName: String?], defaults: Set<ScalarName>, identity: [String]) -> (sql: String, parameters: [RelationalParameter]) {
        let columns = self.columns
        var values = Values(literals: literals)
        var names: [ScalarName] = []
        var written: [ScalarName: String] = [:]
        var identityInsert = false
        for name in ordered(Array(row.keys)) where !defaults.contains(name) {
            let value = row[name] ?? nil
            if let column = columns[name] {
                if column.computedExpression != nil || column.isRowVersion || column.isGeneratedAlways || SQLServerQueryText.isRowVersion(column.type) { continue }
                if column.identity != .none {
                    guard value != nil else { continue }
                    identityInsert = true
                }
            }
            names.append(name)
            written[name] = values.add(value, column: columns[name], comparing: false)
        }
        let output = hasTriggers ? "" : " OUTPUT inserted.*"
        var insert: String
        if names.isEmpty {
            insert = "INSERT INTO \(objectName)\(output) DEFAULT VALUES;"
        } else {
            let list = names.map { SQLServerQueryText.bracketed($0.text) }.joined(separator: ", ")
            let row = names.compactMap { written[$0] }.joined(separator: ", ")
            insert = "INSERT INTO \(objectName) (\(list))\(output) VALUES (\(row));"
        }
        if hasTriggers, let readBack = readBack(afterInserting: written, row: row, identity: identity) { insert += "\n" + readBack }
        guard identityInsert else { return (insert, values.parameters) }
        // IDENTITY_INSERT is the session’s until it’s turned off, and only one table can have it: it goes off whatever
        // happens.
        let indented = insert.split(separator: "\n").map { "    " + $0 }.joined(separator: "\n")
        let sql = """
            SET IDENTITY_INSERT \(objectName) ON;
            BEGIN TRY
            \(indented)
            END TRY
            BEGIN CATCH
                SET IDENTITY_INSERT \(objectName) OFF;
                THROW;
            END CATCH;
            SET IDENTITY_INSERT \(objectName) OFF;
            """
        return (sql, values.parameters)
    }

    /// The SELECT that reads an inserted row back on a table whose triggers rule out OUTPUT: by its new identity value
    /// when the server picked one, else by its key when the row gave every key column; nil when neither finds it.
    private func readBack(afterInserting written: [ScalarName: String], row: [ScalarName: String?], identity: [String]) -> String? {
        if let generated = table.columns.first(where: { $0.identity != .none && written[ScalarName($0.name)] == nil }) {
            return "SELECT * FROM \(objectName) WHERE \(SQLServerQueryText.bracketed(generated.name)) = SCOPE_IDENTITY();"
        }
        guard !identity.isEmpty else { return nil }
        var lookup: [String] = []
        for name in identity {
            guard let value = written[ScalarName(name)], row[ScalarName(name)].flatMap({ $0 }) != nil else { return nil }
            lookup.append(SQLServerQueryText.bracketed(name) + " = " + value)
        }
        return "SELECT * FROM \(objectName) WHERE \(lookup.joined(separator: " AND "));"
    }

    // MARK: Helpers

    /// Whether a change writes the column: not one the server writes (computed, row version, GENERATED ALWAYS, an
    /// identity).
    private static func isWritten(_ column: RelationalColumnInfo) -> Bool {
        column.isWritable && !SQLServerQueryText.isRowVersion(column.type)
    }

    /// Column names in the table’s order, then any it doesn’t have, by name.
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

    /// How rows are found: by the row identity, or by every comparable column the row key holds.
    private struct Finder {
        let identity: [String]
        let columns: [ScalarName: RelationalColumnInfo]
        let table: RelationalTableDetails

        /// A finder for the changes, which throws when a table without a key has a changed row it can’t compare.
        init(identity: [String], columns: [ScalarName: RelationalColumnInfo], table: RelationalTableDetails, changes: RelationalRowChanges) throws {
            self.identity = identity
            self.columns = columns
            self.table = table
            guard identity.isEmpty, !changes.updates.isEmpty || !changes.deletes.isEmpty else { return }
            // Without a key, every changed row must hold at least one column `=` can compare.
            for key in Array(changes.updates.keys) + Array(changes.deletes) where Self.comparableNames(in: key, columns: columns).isEmpty {
                throw DatabaseError.invalidWrite(message: "“\(table.object.ref.name)” has no primary key or unique key, and the changed row has no column "
                    + "that can be compared to find it by, so it can’t be changed or deleted, only added.")
            }
        }

        var isByKey: Bool { !identity.isEmpty }

        /// The columns of a row key that find it when the table has no key: the ones whose type `=` compares, in the
        /// table’s order.
        static func comparableNames(in key: RelationalRowChanges.RowKey, columns: [ScalarName: RelationalColumnInfo]) -> [String] {
            key.values.keys.filter { name in columns[name].map { SQLServerQueryText.isComparable($0.type) } ?? true }.sorted { left, right in
                switch (columns[left]?.position, columns[right]?.position) {
                case let (l?, r?): l < r
                case (_?, nil): true
                case (nil, _?): false
                case (nil, nil): ScalarName.precedes(left.text, right.text)
                }
            }.map(\.text)
        }

        /// `key = @p1 AND …`, by the row identity or by the row’s comparable columns.
        func condition(for key: RelationalRowChanges.RowKey, values: inout Values) throws -> String {
            let names = isByKey ? identity : Self.comparableNames(in: key, columns: columns)
            return try names.map { try comparison($0, in: key, values: &values) }.joined(separator: " AND ")
        }

        /// `[name] = value`, or `[name] IS NULL`.
        func comparison(_ name: String, in key: RelationalRowChanges.RowKey, values: inout Values) throws -> String {
            guard let value = key.values[ScalarName(name)] else {
                throw DatabaseError.invalidWrite(message: "A changed row has no “\(name)” value to find it by, so nothing was changed.")
            }
            guard let value else { return SQLServerQueryText.bracketed(name) + " IS NULL" }
            return SQLServerQueryText.bracketed(name) + " = " + values.add(value, column: columns[ScalarName(name)], comparing: true)
        }

        /// What runs right after an UPDATE or DELETE: a sentence, thrown, when it touched no row or several, so the
        /// caller rolls the changes back.
        func rowCountCheck(deleting: Bool) -> String {
            let what = deleting ? "delete" : "change"
            let sentence = isByKey
                ? "The row to \(what) wasn’t found by its key: it may have been deleted, or its key changed, since it was read. Nothing was saved."
                : "The row to \(what) wasn’t found exactly as it was read, or more than one row matched it: it may have been changed since it was read. "
                    + "Nothing was saved."
            return "IF @@ROWCOUNT <> 1 THROW 50000, " + SQLServerQueryText.unicodeLiteral(sentence) + ", 1;"
        }

        /// Keys in a steady order: by the values that find them.
        func keyOrder(_ left: RelationalRowChanges.RowKey, _ right: RelationalRowChanges.RowKey) -> Bool {
            let names = isByKey ? identity.map(ScalarName.init)
                : Array(Set(left.values.keys).union(right.values.keys)).sorted { ScalarName.precedes($0.text, $1.text) }
            let l = names.map { (left.values[$0] ?? nil) ?? "\u{0}" }
            let r = names.map { (right.values[$0] ?? nil) ?? "\u{0}" }
            return l.lexicographicallyPrecedes(r, by: ScalarName.precedes)
        }
    }

    /// Parameters as they’re added (`@p1`…), or literals, each converted for its column where SQL Server’s own conversion
    /// would go wrong.
    struct Values {
        let literals: Bool
        var parameters: [RelationalParameter] = []

        /// The SQL that stands for `value` as a value of `column`: NULL, a parameter or a literal, converted where it must
        /// be. `comparing` is for a WHERE, where an ASCII value is converted to a `char` or `varchar` key’s own kind.
        mutating func add(_ value: String?, column: RelationalColumnInfo?, comparing: Bool) -> String {
            guard var value else { return "NULL" }
            let type = column?.type
            if type?.category == .xml { value = Self.withoutXMLDeclaration(value) }
            if literals { return Self.literal(value, type: type, comparing: comparing) }
            if let type, type.category == .spatial, let (srid, text) = Self.spatialText(value) {
                return Self.spatialKind(type) + "::STGeomFromText(" + parameter(text) + ", \(srid))"
            }
            let source = parameter(value)
            guard let type else { return source }
            return Self.converted(source, type: type, value: value, comparing: comparing)
        }

        /// Adds a parameter holding `text`, and returns its name.
        private mutating func parameter(_ text: String) -> String {
            let name = "@p\(parameters.count + 1)"
            parameters.append(RelationalParameter(name: name, value: text, type: SQLServerRowChangeStatements.parameterType))
            return name
        }

        /// A parameter (Unicode text) converted where SQL Server’s own conversion goes wrong.
        static func converted(_ source: String, type: RelationalColumnType, value: String, comparing: Bool) -> String {
            if SQLServerQueryText.isBinary(type) { return "CONVERT(varbinary(max), " + source + ", 1)" }
            if SQLServerQueryText.isLegacyDateTime(type) {
                return "CAST(CAST(" + source + " AS datetime2(7)) AS " + SQLServerQueryText.baseTypeName(type) + ")"
            }
            if comparing, SQLServerQueryText.isNonUnicodeText(type), SQLServerQueryText.isASCII(value) { return "CAST(" + source + " AS varchar(max))" }
            return source
        }

        /// `geography` or `geometry`, for the static method that reads a spatial value.
        static func spatialKind(_ type: RelationalColumnType) -> String {
            SQLServerQueryText.baseTypeName(type) == "geography" ? "geography" : "geometry"
        }

        /// A value written as a literal for reading: bare for numbers, `bit` and binary values, a `datetime` in its
        /// `YYYY-MM-DDThh:mm:ss` form (which SET DATEFORMAT doesn’t change), otherwise `N'…'` (`'…'` for ASCII compared
        /// with a `char` or `varchar` key).
        static func literal(_ value: String, type: RelationalColumnType?, comparing: Bool) -> String {
            guard let type else { return SQLServerQueryText.unicodeLiteral(value) }
            if type.category == .xml { return SQLServerQueryText.unicodeLiteral(withoutXMLDeclaration(value)) }
            switch type.category {
            case .integer, .decimal, .floatingPoint, .money:
                if SQLServerQueryText.isNumber(value) { return value }
            case .boolean:
                if let bit = SQLServerQueryText.bitLiteral(value) { return bit }
            default:
                break
            }
            if SQLServerQueryText.isBinary(type) {
                return SQLServerQueryText.isBinaryLiteral(value) ? value : "CONVERT(varbinary(max), " + SQLServerQueryText.unicodeLiteral(value) + ", 1)"
            }
            if SQLServerQueryText.isLegacyDateTime(type) {
                if let iso = isoDateTime(value) { return SQLServerQueryText.unicodeLiteral(iso) }
                return "CAST(CAST(" + SQLServerQueryText.unicodeLiteral(value) + " AS datetime2(7)) AS " + SQLServerQueryText.baseTypeName(type) + ")"
            }
            if comparing, SQLServerQueryText.isNonUnicodeText(type), SQLServerQueryText.isASCII(value) { return SQLServerQueryText.asciiLiteral(value) }
            if type.category == .spatial, let (srid, text) = spatialText(value) {
                return spatialKind(type) + "::STGeomFromText(" + SQLServerQueryText.unicodeLiteral(text) + ", \(srid))"
            }
            return SQLServerQueryText.unicodeLiteral(value)
        }

        /// `YYYY-MM-DDThh:mm:ss[.fff]` for a date and time written with a space or a `T` and at most three fractional
        /// digits (what `datetime` reads whatever SET DATEFORMAT says); nil for any other text.
        static func isoDateTime(_ text: String) -> String? {
            let units = Array(text.utf8)
            func digits(_ range: Range<Int>) -> Bool { range.upperBound <= units.count && units[range].allSatisfy { (48...57).contains($0) } }
            guard units.count >= 16, digits(0..<4), units[4] == UInt8(ascii: "-"), digits(5..<7), units[7] == UInt8(ascii: "-"), digits(8..<10),
                  units[10] == UInt8(ascii: " ") || units[10] == UInt8(ascii: "T"), digits(11..<13), units[13] == UInt8(ascii: ":"), digits(14..<16) else { return nil }
            var rest = units[16...]
            if rest.first == UInt8(ascii: ":") {
                guard digits(17..<19) else { return nil }
                rest = units[19...]
                if rest.first == UInt8(ascii: ".") {
                    let fraction = rest.dropFirst().prefix { (48...57).contains($0) }
                    guard (1...3).contains(fraction.count), rest.count == fraction.count + 1 else { return nil }
                    rest = []
                }
            }
            guard rest.isEmpty else { return nil }
            return String(text.prefix(10)) + "T" + String(text.dropFirst(11))
        }

        /// XML without its declaration (`<?xml version="1.0" encoding="UTF-8"?>`) and the white space after it, as SQL
        /// Server stores it: sent as Unicode text, a declared encoding other than UTF-16 would fail the conversion.
        static func withoutXMLDeclaration(_ text: String) -> String {
            var rest = Substring(text)
            if rest.hasPrefix("\u{FEFF}") { rest = rest.dropFirst() }
            let start = rest.drop { $0.isWhitespace }
            guard start.hasPrefix("<?xml"), let end = start.range(of: "?>") else { return text }
            return String(start[end.upperBound...].drop { $0.isWhitespace })
        }

        /// The SRID and the WKT of spatial text written `SRID=4326;POINT (…)`; nil for plain WKT, which SQL Server
        /// reads as it is.
        static func spatialText(_ text: String) -> (Int, String)? {
            guard text.uppercased().hasPrefix("SRID="), let semicolon = text.firstIndex(of: ";"),
                  let srid = Int(text[text.index(text.startIndex, offsetBy: 5)..<semicolon]) else { return nil }
            return (srid, String(text[text.index(after: semicolon)...]).trimmingCharacters(in: .whitespaces))
        }
    }
}
