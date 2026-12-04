import Foundation

/// The MySQL statements that make a table tab’s changes: deletes, then updates, then inserts, each a statement of its own
/// with its `?` parameters (sent as text), for the caller to run inside one transaction it rolls back when any of them
/// fails or an UPDATE or DELETE touches other than one row (with the client’s found-rows flag, an UPDATE counts the rows it
/// matched, even when a value didn’t change).
///
/// **Finding rows.** A row is found by the table’s row identity (`key = ? AND …`, `IS NULL` for a NULL key). A table
/// without one is changed optimistically: the row is found by every column the row key holds that `=` can compare (not
/// spatial or vector columns), with text compared exactly (`utf8mb4_0900_bin`, or its bytes before MySQL 8.0.17, so “a”
/// never finds “A”), and the statement ends with `LIMIT 1`, which changes only one of several rows that are alike; a
/// comment at its start says so. A row someone changed in the meantime isn’t found, and nothing is saved.
///
/// **Values.** Each parameter is text, which MySQL converts to its column’s type, except where that goes wrong: a
/// comparison of a number column with text compares doubles, so numbers are cast to the column’s own kind
/// (`CAST(? AS SIGNED)`, `CAST(? AS DECIMAL(10,2))`, `CAST(? AS DOUBLE)`, `CAST(? AS FLOAT)`; before MySQL 8.0.17, which
/// added the last two, as the DOUBLE they are), and a FLOAT(M,D) compares as its own text (`CAST(col AS CHAR) = ?`: its D
/// decimals, as the grid shows them); JSON compares as JSON (`CAST(? AS JSON)`); binary values go as their hex digits
/// (`UNHEX(?)`), BIT values as their binary digits (`CAST(CONV(?, 2, 10) AS UNSIGNED)`), spatial values as WKT
/// (`ST_GeomFromText(?, srid)`), and booleans as 1 or 0.
///
/// **What’s written.** UPDATE sets the edited columns in the table’s order, leaving out generated columns. INSERT leaves
/// those out too, the columns left to their defaults, and an AUTO_INCREMENT column without a value, so the server numbers
/// the row; with nothing left it’s `INSERT INTO … () VALUES ()`. MySQL returns no rows from INSERT or UPDATE, so each is
/// followed by a SELECT that reads the row back as the server stored it (generated keys, defaults, what triggers and
/// ON UPDATE columns changed): an inserted row by its key, with `LAST_INSERT_ID()` for an AUTO_INCREMENT column the
/// server numbered (alone when that column is unique on its own), when it gave every other key column; an updated row by
/// its key, with the new values of key columns the edit changed. A table without a key isn’t read back after an UPDATE
/// (its row can’t be found again for sure).
struct MySQLRowChangeStatements {
    /// What to save.
    let changes: RelationalRowChanges
    /// The table the changes are to, as the catalog describes it.
    let table: RelationalTableDetails
    /// Literals in place of parameters, for reading.
    let literals: Bool
    /// Whether the server has the casts and the collation that compare values exactly (`MySQLDialect.comparesExactly`).
    var comparesExactly = true
    /// The session’s time zone, its name as the server gives it and the zone, when PuggleDB knows it
    /// (`MySQLDialect.sessionTimeZone`): a TIMESTAMP key at a time it shows twice can’t find its row.
    var sessionTimeZone: (name: String, zone: TimeZone)?
    /// The server is MariaDB: JSON compares as its text, vectors are read from text with `VEC_FromText`, and text
    /// compares exactly in `utf8mb4_nopad_bin`.
    var isMariaDB = false

    /// The collation text is compared in when a table without a key finds a row by its values: exact, code point by code
    /// point, and with no trailing-space padding.
    static let exactCollation = "utf8mb4_0900_bin"
    /// MariaDB’s collation for the same: code point by code point, with no padding.
    static let mariaDBExactCollation = "utf8mb4_nopad_bin"

    /// The table's columns by name, scalar by scalar: of two whose names differ only in how an accent is written (which
    /// MySQL keeps apart, comparing names code point by code point), each value is written for its own column.
    private var columns: [ScalarName: RelationalColumnInfo] {
        Dictionary(table.columns.map { (ScalarName($0.name), $0) }, uniquingKeysWith: { first, _ in first })
    }

    private var objectName: String { MySQLQueryText.qualified(table.object.ref) }

    /// The statements, in order, each with its parameters; throws a sentence when a changed row can’t be found by
    /// anything.
    func statements() throws -> [(sql: String, parameters: [RelationalParameter])] {
        let identity = table.rowIdentity
        var finder = try Finder(identity: identity, columns: columns, table: table, changes: changes)
        finder.sessionTimeZone = sessionTimeZone
        var statements: [(sql: String, parameters: [RelationalParameter])] = []
        for key in changes.deletes.sorted(by: finder.keyOrder) {
            var values = Values(literals: literals, comparesExactly: comparesExactly, isMariaDB: isMariaDB)
            let condition = try finder.condition(for: key, values: &values)
            statements.append((finder.note + "DELETE FROM \(objectName) WHERE \(condition)" + finder.limit, values.parameters))
        }
        for (key, edits) in changes.updates.sorted(by: { finder.keyOrder($0.key, $1.key) }) {
            statements += try update(key: key, edits: edits, finder: finder)
        }
        for (index, row) in changes.inserts.enumerated() {
            let defaults = index < changes.insertDefaults.count ? changes.insertDefaults[index] : []
            statements += insert(row, defaults: defaults, identity: identity)
        }
        return statements
    }

    // MARK: Updates

    private func update(key: RelationalRowChanges.RowKey, edits: [ScalarName: String?], finder: Finder) throws
        -> [(sql: String, parameters: [RelationalParameter])] {
        let writable = ordered(edits.keys.map(\.text)).filter { name in column(named: name).map(Self.isWritten) ?? true }
        guard !writable.isEmpty else { return [] }
        var values = Values(literals: literals, comparesExactly: comparesExactly, isMariaDB: isMariaDB)
        let assignments = writable.map { name -> String in
            MySQLQueryText.backticked(name) + " = " + values.add(edits[ScalarName(name)] ?? nil, column: column(named: name), comparing: false)
        }
        let condition = try finder.condition(for: key, values: &values)
        var statements = [(finder.note + "UPDATE \(objectName) SET \(assignments.joined(separator: ", ")) WHERE \(condition)" + finder.limit, values.parameters)]
        guard finder.isByKey else { return statements }
        // The row as stored, found by its key, with the new values of key columns the edit changed.
        var readBack = Values(literals: literals, comparesExactly: comparesExactly, isMariaDB: isMariaDB)
        let lookup = try finder.identity.map { name -> String in
            if let edited = edits.first(where: { $0.key == ScalarName(name) }) ?? edits.first(where: { Self.sameIgnoringCase($0.key.text, name) }) {
                guard let value = edited.value else { return MySQLQueryText.backticked(name) + " IS NULL" }
                return Self.compared(name, column: column(named: name)) + " = " + readBack.add(value, column: column(named: name), comparing: true)
            }
            return try finder.comparison(name, in: key, values: &readBack)
        }
        statements.append(("SELECT * FROM \(objectName) WHERE \(lookup.joined(separator: " AND "))", readBack.parameters))
        return statements
    }

    // MARK: Inserts

    private func insert(_ row: [ScalarName: String?], defaults: Set<ScalarName>, identity: [String]) -> [(sql: String, parameters: [RelationalParameter])] {
        var values = Values(literals: literals, comparesExactly: comparesExactly, isMariaDB: isMariaDB)
        var names: [String] = []
        var written: [String] = []
        var given: [ScalarName: String] = [:]
        for name in ordered(row.keys.map(\.text)) where !defaults.contains(ScalarName(name)) {
            let value = row[ScalarName(name)] ?? nil
            if let column = column(named: name) {
                guard Self.isWritten(column) else { continue }
                // An AUTO_INCREMENT column without a value is numbered by the server.
                if column.identity != .none, value == nil { continue }
            }
            names.append(name)
            written.append(values.add(value, column: column(named: name), comparing: false))
            if let value { given[ScalarName(name)] = value }
        }
        let insert: String
        if names.isEmpty {
            insert = "INSERT INTO \(objectName) () VALUES ()"
        } else {
            insert = "INSERT INTO \(objectName) (\(names.map(MySQLQueryText.backticked).joined(separator: ", "))) VALUES (\(written.joined(separator: ", ")))"
        }
        var statements = [(insert, values.parameters)]
        if let readBack = readBack(afterInserting: given, identity: identity) { statements.append(readBack) }
        return statements
    }

    /// The SELECT that reads an inserted row back: by its key, with `LAST_INSERT_ID()` for an AUTO_INCREMENT column the
    /// server numbered and the other key columns as the row gave them (a number given within a group of a MyISAM key, or
    /// in a column that isn’t unique, can repeat); by the number alone when its column is unique on its own, or as one
    /// row in a table without a key; nil when nothing finds it for sure (a key column left to its default).
    private func readBack(afterInserting given: [ScalarName: String], identity: [String]) -> (sql: String, parameters: [RelationalParameter])? {
        let numbered = table.columns.first { $0.identity != .none && given[ScalarName($0.name)] == nil }
        let byNumber = numbered.map { MySQLQueryText.backticked($0.name) + " = LAST_INSERT_ID()" }
        if let numbered, let byNumber, identity.isEmpty || isUniqueAlone(numbered.name) {
            return ("SELECT * FROM \(objectName) WHERE \(byNumber)" + (identity.isEmpty ? " LIMIT 1" : ""), [])
        }
        guard !identity.isEmpty else { return nil }
        var values = Values(literals: literals, comparesExactly: comparesExactly, isMariaDB: isMariaDB)
        var lookup: [String] = []
        for name in identity {
            if let byNumber, let numbered, Self.sameIgnoringCase(numbered.name, name) {
                lookup.append(byNumber)
                continue
            }
            guard let value = given[ScalarName(name)] ?? given.first(where: { Self.sameIgnoringCase($0.key.text, name) })?.value else { return nil }
            lookup.append(Self.compared(name, column: column(named: name)) + " = " + values.add(value, column: column(named: name), comparing: true))
        }
        return ("SELECT * FROM \(objectName) WHERE \(lookup.joined(separator: " AND "))", values.parameters)
    }

    /// Whether a key or a unique index of the table is this column alone, so no two rows share its value.
    private func isUniqueAlone(_ name: String) -> Bool {
        table.constraints.contains { ($0.kind == .primaryKey || $0.kind == .unique) && $0.columns.count == 1 && Self.sameIgnoringCase($0.columns[0], name) }
            || table.indexes.contains { $0.isUnique && $0.predicate == nil && $0.keys.count == 1 && !$0.keys[0].isExpression
                && Self.sameIgnoringCase($0.keys[0].column, name) }
    }

    // MARK: Helpers

    /// The column with this name, matched exactly or else without regard to case, as MySQL matches column names.
    private func column(named name: String) -> RelationalColumnInfo? {
        columns[ScalarName(name)] ?? table.columns.first { Self.sameIgnoringCase($0.name, name) }
    }

    /// Whether two column names are one without regard to case, as MySQL matches them, but code point by code point
    /// otherwise: `é` and `e` followed by U+0301 are two names.
    static func sameIgnoringCase(_ lhs: String, _ rhs: String) -> Bool {
        ScalarName.same(lhs.lowercased(), rhs.lowercased())
    }

    /// The column as a comparison reads it: by name, except a FLOAT(M,D), which compares as its own text (its D decimals,
    /// as the grid shows them), and text compared exactly on a server without the collation for it, which compares as its
    /// bytes in UTF-8.
    static func compared(_ name: String, column: RelationalColumnInfo?, exactText: Bool = false, comparesExactly: Bool = true) -> String {
        let quoted = MySQLQueryText.backticked(name)
        guard let type = column?.type else { return quoted }
        switch MySQLQueryText.valueKind(type) {
        case .fixedFloat: return "CAST(" + quoted + " AS CHAR)"
        case .text where exactText && !comparesExactly: return utf8Bytes(quoted)
        default: return quoted
        }
    }

    /// Text as its bytes in UTF-8, which compare exactly on every server.
    static func utf8Bytes(_ sql: String) -> String {
        "CAST(CONVERT(" + sql + " USING utf8mb4) AS BINARY)"
    }

    /// Whether a date and time as MySQL writes it (`2026-11-01 01:30:00`, perhaps with a fraction) happens twice in the
    /// zone, as its clocks go back, so a TIMESTAMP shown as it may be either of two moments; false for a zero date.
    static func happensTwice(_ text: String, in zone: TimeZone) -> Bool {
        let halves = text.split(separator: " ")
        guard halves.count == 2, let utc = TimeZone(secondsFromGMT: 0) else { return false }
        let day = halves[0].split(separator: "-").compactMap { Int($0) }
        let time = halves[1].split(separator: ":").map { $0.split(separator: ".").first.flatMap { Int($0) } }
        guard day.count == 3, time.count == 3, let hour = time[0], let minute = time[1], let second = time[2], (1...9999).contains(day[0]),
              (1...12).contains(day[1]), (1...31).contains(day[2]) else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        guard let wall = calendar.date(from: DateComponents(year: day[0], month: day[1], day: day[2], hour: hour, minute: minute, second: second))
        else { return false }
        // The moments shown as this time: the time less each offset the zone has within a day of it, where it has that one.
        let offsets = Set(stride(from: -86_400, through: 86_400, by: 1_800).map { zone.secondsFromGMT(for: wall.addingTimeInterval(TimeInterval($0))) })
        let moments = offsets.map { wall.addingTimeInterval(-TimeInterval($0)) }.filter { zone.secondsFromGMT(for: $0) == Int(wall.timeIntervalSince($0)) }
        return Set(moments).count > 1
    }

    /// Whether a change writes the column: not a generated column, which the server computes.
    private static func isWritten(_ column: RelationalColumnInfo) -> Bool {
        column.computedExpression == nil && !column.isGeneratedAlways && !column.isRowVersion
    }

    /// Column names in the table’s order, then any it doesn’t have, by name.
    private func ordered(_ names: [String]) -> [String] {
        names.sorted { left, right in
            switch (column(named: left)?.position, column(named: right)?.position) {
            case let (l?, r?): l < r
            case (_?, nil): true
            case (nil, _?): false
            case (nil, nil): ScalarName.precedes(left, right)
            }
        }
    }

    /// How rows are found: by the row identity, or by every comparable column the row key holds.
    private struct Finder {
        let identity: [String]
        let columns: [ScalarName: RelationalColumnInfo]
        let table: RelationalTableDetails
        /// The session’s time zone, when PuggleDB knows it.
        var sessionTimeZone: (name: String, zone: TimeZone)?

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

        /// `LIMIT 1` for a table without a key, so one of several rows that are alike changes; nothing otherwise.
        var limit: String { isByKey ? "" : " LIMIT 1" }

        /// The comment that starts a statement on a table without a key, saying how its row is found.
        var note: String {
            guard !isByKey else { return "" }
            // A slash right after a star would end the comment.
            var name = String.UnicodeScalarView()
            for scalar in table.object.ref.name.unicodeScalars {
                if scalar == "/", name.last == "*" { name.append(" ") }
                name.append(scalar)
            }
            return "/* “\(String(name))” has no primary key or unique key: the row is found by every value it had, and LIMIT 1 changes only one of any rows "
                + "that are alike. */ "
        }

        /// The columns of a row key that find it when the table has no key: the ones whose values `=` compares, in the
        /// table’s order.
        static func comparableNames(in key: RelationalRowChanges.RowKey, columns: [ScalarName: RelationalColumnInfo]) -> [String] {
            key.values.keys.map(\.text).filter { name in
                guard let type = column(name, in: columns)?.type else { return true }
                switch MySQLQueryText.valueKind(type) {
                case .spatial, .vector: return false
                default: return true
                }
            }.sorted { left, right in
                switch (column(left, in: columns)?.position, column(right, in: columns)?.position) {
                case let (l?, r?): l < r
                case (_?, nil): true
                case (nil, _?): false
                case (nil, nil): ScalarName.precedes(left, right)
                }
            }
        }

        /// The column with this name, matched exactly or else without regard to case.
        static func column(_ name: String, in columns: [ScalarName: RelationalColumnInfo]) -> RelationalColumnInfo? {
            columns[ScalarName(name)] ?? columns.first { MySQLRowChangeStatements.sameIgnoringCase($0.key.text, name) }?.value
        }

        /// `key = ? AND …`, by the row identity or by the row’s comparable columns.
        func condition(for key: RelationalRowChanges.RowKey, values: inout Values) throws -> String {
            let names = isByKey ? identity : Self.comparableNames(in: key, columns: columns)
            return try names.map { try comparison($0, in: key, values: &values) }.joined(separator: " AND ")
        }

        /// `` `name` = value ``, or `` `name` IS NULL ``; text compared exactly when the table has no key. Throws for a
        /// TIMESTAMP key at a time the session’s zone shows twice, as its clocks go back: MySQL reads the time as one of
        /// the two moments, which may be the other row’s.
        func comparison(_ name: String, in key: RelationalRowChanges.RowKey, values: inout Values) throws -> String {
            let found: String?? = key.values[ScalarName(name)]
                ?? key.values.first(where: { MySQLRowChangeStatements.sameIgnoringCase($0.key.text, name) }).map { $0.value }
            guard let value = found else {
                throw DatabaseError.invalidWrite(message: "A changed row has no “\(name)” value to find it by, so nothing was changed.")
            }
            guard let value else { return MySQLQueryText.backticked(name) + " IS NULL" }
            let column = Self.column(name, in: columns)
            if isByKey, let sessionTimeZone, let type = column?.type, MySQLQueryText.baseTypeName(type) == "timestamp",
               MySQLRowChangeStatements.happensTwice(value, in: sessionTimeZone.zone) {
                throw DatabaseError.invalidWrite(message: "A changed row’s “\(name)”, \(value), is a time that happens twice in the session’s time zone "
                    + "(\(sessionTimeZone.name)), as its clocks go back, so the row can’t be told from another at that time, and nothing was changed. "
                    + "To change it, set a time zone without daylight saving time, such as +00:00, in the connection’s Advanced settings.")
            }
            return MySQLRowChangeStatements.compared(name, column: column, exactText: !isByKey, comparesExactly: values.comparesExactly) + " = "
                + values.add(value, column: column, comparing: true, exactText: !isByKey)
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

    /// Parameters as they’re added (`?`, in the order the statement uses them), or literals, each converted for its
    /// column where MySQL’s own conversion would go wrong.
    struct Values {
        let literals: Bool
        /// Whether the server has the casts and the collation that compare values exactly.
        var comparesExactly = true
        /// The server is MariaDB (`MySQLRowChangeStatements.isMariaDB`).
        var isMariaDB = false
        var parameters: [RelationalParameter] = []

        /// The SQL that stands for `value` as a value of `column`: NULL, a parameter or a literal, converted where it must
        /// be. `comparing` is for a WHERE, where numbers and JSON are cast to the column’s kind; `exactText` compares text
        /// code point by code point.
        mutating func add(_ value: String?, column: RelationalColumnInfo?, comparing: Bool, exactText: Bool = false) -> String {
            guard let value else { return "NULL" }
            guard let type = column?.type else { return literals ? MySQLQueryText.literal(value) : parameter(value) }
            let kind = MySQLQueryText.valueKind(type)
            return literals ? Self.literal(value, kind: kind, comparing: comparing, exactText: exactText, comparesExactly: comparesExactly,
                                                 isMariaDB: isMariaDB)
                : converted(value, kind: kind, comparing: comparing, exactText: exactText)
        }

        /// Adds a parameter holding `text`, and returns its marker.
        private mutating func parameter(_ text: String) -> String {
            parameters.append(RelationalParameter(value: text))
            return "?"
        }

        /// A parameter, converted where MySQL’s own conversion of text goes wrong.
        private mutating func converted(_ value: String, kind: MySQLQueryText.ValueKind, comparing: Bool, exactText: Bool) -> String {
            switch kind {
            case .signedInteger:
                return comparing ? "CAST(" + parameter(value) + " AS SIGNED)" : parameter(value)
            case .unsignedInteger:
                return comparing ? "CAST(" + parameter(value) + " AS UNSIGNED)" : parameter(value)
            case .decimal(let precision, let scale):
                return comparing ? "CAST(" + parameter(value) + " AS DECIMAL(\(precision),\(scale)))" : parameter(value)
            case .float:
                guard comparing else { return parameter(value) }
                if comparesExactly { return "CAST(" + parameter(value) + " AS FLOAT)" }
                // The DOUBLE the FLOAT is.
                return parameter(MySQLNumberText.float(value).map { MySQLNumberText.text(Double($0)) } ?? value) + " + 0e0"
            case .double:
                guard comparing else { return parameter(value) }
                return comparesExactly ? "CAST(" + parameter(value) + " AS DOUBLE)" : parameter(value) + " + 0e0"
            case .boolean:
                let number = MySQLQueryText.booleanLiteral(value) ?? value
                return comparing ? "CAST(" + parameter(number) + " AS SIGNED)" : parameter(number)
            case .bit:
                if let digits = MySQLQueryText.bitDigits(value) { return "CAST(CONV(" + parameter(digits) + ", 2, 10) AS UNSIGNED)" }
                if MySQLQueryText.isInteger(value) { return "CAST(" + parameter(value) + " AS UNSIGNED)" }
                return parameter(value)
            case .binary:
                if let digits = MySQLQueryText.hexDigits(ofBinary: value) { return "UNHEX(" + parameter(digits) + ")" }
                return parameter(value)
            case .json:
                return comparing && !isMariaDB ? "CAST(" + parameter(value) + " AS JSON)" : parameter(value)
            case .spatial:
                // A geometry read as its own bytes (`0x…`, SRID first, as dumps and copies read them) goes in as those bytes.
                if let digits = MySQLQueryText.hexDigits(ofBinary: value) { return "UNHEX(" + parameter(digits) + ")" }
                let (srid, wkt) = MySQLQueryText.spatialText(value)
                return "ST_GeomFromText(" + parameter(wkt) + ", \(srid))"
            case .vector:
                // MariaDB’s results give a vector as its bytes (`0x…`: they don’t name the type), which go back as they are.
                if isMariaDB, let digits = MySQLQueryText.hexDigits(ofBinary: value) { return "UNHEX(" + parameter(digits) + ")" }
                return (isMariaDB ? "VEC_FromText(" : "STRING_TO_VECTOR(") + parameter(value) + ")"
            case .text where comparing && exactText:
                guard comparesExactly else { return MySQLRowChangeStatements.utf8Bytes(parameter(value)) }
                return "CONVERT(" + parameter(value) + " USING utf8mb4) COLLATE "
                    + (isMariaDB ? MySQLRowChangeStatements.mariaDBExactCollation : MySQLRowChangeStatements.exactCollation)
            default:
                return parameter(value)
            }
        }

        /// A value written as a literal for reading: bare for numbers, `1` or `0` for booleans, `0x…` for bytes, `b'…'` for
        /// bits, cast where a comparison needs it, otherwise a string literal.
        static func literal(_ value: String, kind: MySQLQueryText.ValueKind, comparing: Bool, exactText: Bool, comparesExactly: Bool = true,
                            isMariaDB: Bool = false) -> String {
            switch kind {
            case .signedInteger, .unsignedInteger, .decimal, .double:
                return MySQLQueryText.isNumber(value) ? value : MySQLQueryText.literal(value)
            case .float:
                guard MySQLQueryText.isNumber(value) else { return MySQLQueryText.literal(value) }
                return comparing ? MySQLNumberText.floatLiteral(value, castsToFloat: comparesExactly) : value
            case .fixedFloat:
                return comparing ? MySQLQueryText.literal(value) : (MySQLQueryText.isNumber(value) ? value : MySQLQueryText.literal(value))
            case .boolean:
                return MySQLQueryText.booleanLiteral(value) ?? (MySQLQueryText.isNumber(value) ? value : MySQLQueryText.literal(value))
            case .bit:
                if let digits = MySQLQueryText.bitDigits(value) { return "b'" + digits + "'" }
                return MySQLQueryText.isInteger(value) ? value : MySQLQueryText.literal(value)
            case .binary:
                return MySQLQueryText.binaryLiteral(value) ?? MySQLQueryText.literal(value)
            case .json:
                return comparing && !isMariaDB ? "CAST(" + MySQLQueryText.literal(value) + " AS JSON)" : MySQLQueryText.literal(value)
            case .spatial:
                // A geometry read as its own bytes (`0x…`, SRID first, as dumps and copies read them) goes in as those bytes.
                if let bytes = MySQLQueryText.binaryLiteral(value) { return bytes }
                let (srid, wkt) = MySQLQueryText.spatialText(value)
                return "ST_GeomFromText(" + MySQLQueryText.literal(wkt) + ", \(srid))"
            case .vector:
                // MariaDB’s results give a vector as its bytes (`0x…`: they don’t name the type), which go back as they are.
                if isMariaDB, let bytes = MySQLQueryText.binaryLiteral(value) { return bytes }
                return (isMariaDB ? "VEC_FromText(" : "STRING_TO_VECTOR(") + MySQLQueryText.literal(value) + ")"
            case .text where comparing && exactText:
                guard comparesExactly else { return MySQLRowChangeStatements.utf8Bytes(MySQLQueryText.literal(value)) }
                return "CONVERT(" + MySQLQueryText.literal(value) + " USING utf8mb4) COLLATE "
                    + (isMariaDB ? MySQLRowChangeStatements.mariaDBExactCollation : MySQLRowChangeStatements.exactCollation)
            default:
                return MySQLQueryText.literal(value)
            }
        }
    }
}
