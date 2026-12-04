#if DEBUG
import Foundation
import PuggleDBKit

/// The Table area's canned data for the sample SQL Server (see `SampleSQLServerCanned`): two more tables in `analytics`
/// (`dbo.StoreVisits`, a heap without a key and with a computed column, and `dbo.Prices`, a temporal table whose period
/// columns aren't hidden), `dbo.Twins` in the first of `twinsHost`'s two databases (`SampleSQLServer.twinDatabases`),
/// with two columns whose names differ only in how an accent is written, rows for `pugshop`'s view
/// `dbo.ActiveCustomers`, the rollback the table tab sends when a submit fails, and a responder for the SQL table tabs
/// send to any table with canned rows:
/// - pages (`SELECT … FROM [s].[t] [WHERE …] ORDER BY … OFFSET n ROWS FETCH NEXT m ROWS ONLY`) and counts
///   (`SELECT COUNT_BIG(*) AS [count] …`), filtered by simple conditions (`=`, `<>`, `<`, `>`, IN, LIKE, IS NULL, joined
///   by AND or OR) and sorted by plain columns;
/// - row changes (UPDATE, INSERT, DELETE, as `rowChangeStatements` writes them), answered with the row as stored
///   (`OUTPUT inserted.*`, or a read-back SELECT) without keeping it: the sample's rows never change. An UPDATE or
///   DELETE that finds no row, or several, fails with the statement's own `THROW` sentence, as SQL Server's
///   `@@ROWCOUNT` check would; so does an UPDATE that sets the value `SampleSQLServerTable.changedMeanwhile`, to see a
///   row that changed since it was read.
nonisolated extension SampleSQLServerData {
    static var table: SampleSQLServerCanned {
        var canned = SampleSQLServerCanned()
        canned.details = [SampleSQLServerTable.storeVisits, SampleSQLServerTable.prices, SampleSQLServerTable.twins]
        canned.rows = [
            RelationalObjectRef(database: "pugshop", schema: "dbo", name: "ActiveCustomers"): [
                ["1", "Ann Lee", "ann@pugshop.example"], ["2", "Sam Ortiz", "sam@pugshop.example"], ["3", "Mei Chen", nil],
                ["4", "Biscuit Fan Club", "club@pugshop.example"],
            ],
            SampleSQLServerTable.ref("StoreVisits"): [
                ["2026-03-02", "Ann Lee", "2", "Bought a raincoat.", "Ann Lee (2)"],
                ["2026-03-02", "Sam Ortiz", "1", nil, "Sam Ortiz (1)"],
                ["2026-03-05", "Mei Chen", "3", "Asked about pug beds.", "Mei Chen (3)"],
            ],
            SampleSQLServerTable.ref("Prices"): [
                ["1", "1", "24.9900", "2026-01-01 00:00:00.0000000", "9999-12-31 23:59:59.9999999"],
                ["2", "2", "8.5000", "2026-02-10 08:30:00.0000000", "9999-12-31 23:59:59.9999999"],
            ],
            SampleSQLServerTable.twinsRef: [["1", "Espresso", "Latte"]],
        ]
        // A failed submit rolls back with the dialect's rollback, which does nothing when the server already did.
        canned.runs = ["IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION": [.transactionStatus(.idle)]]
        canned.respond = SampleSQLServerTable.respond
        return canned
    }
}

/// The sample's dialect reads the filter bar back into a table tab's builder as SQL Server's does.
nonisolated extension SampleSQLServerDialect: RelationalTableBuilderReading {
    func reading(_ builder: RelationalQueryBuilder, whereClause: String, orderBy: String) -> RelationalQueryBuilder {
        base.reading(builder, whereClause: whereClause, orderBy: orderBy)
    }
}

/// The sample's table tab answers: its extra tables and the responder (see `SampleSQLServerData.table`).
nonisolated enum SampleSQLServerTable {
    /// The value an UPDATE sets to see a row that changed since it was read: the sample answers as if the row wasn't
    /// found as it was.
    static let changedMeanwhile = "Self-test: changed meanwhile"

    static func ref(_ name: String) -> RelationalObjectRef {
        RelationalObjectRef(database: "analytics", schema: "dbo", name: name)
    }

    private static func type(_ name: String, _ category: RelationalValueCategory) -> RelationalColumnType {
        RelationalColumnType(name: name, category: category)
    }

    /// A heap: no primary key and no unique index, so its rows are found by all their values. `Label` is computed.
    static var storeVisits: RelationalTableDetails {
        RelationalTableDetails(
            object: RelationalObject(ref: ref("StoreVisits"), kind: .table, objectID: "581577110", owner: "dbo", estimatedRows: 3, comment: "Who came into the shop"),
            columns: [
                RelationalColumnInfo(name: "VisitedOn", position: 1, type: type("date", .date), isNullable: false),
                RelationalColumnInfo(name: "Visitor", position: 2, type: type("nvarchar(60)", .text), isNullable: false),
                RelationalColumnInfo(name: "Pets", position: 3, type: type("int", .integer), isNullable: false, defaultExpression: "((1))",
                                     defaultConstraintName: "DF_StoreVisits_Pets"),
                RelationalColumnInfo(name: "Notes", position: 4, type: type("nvarchar(max)", .text)),
                RelationalColumnInfo(name: "Label", position: 5, type: type("nvarchar(73)", .text),
                                     computedExpression: "([Visitor]+N' ('+CONVERT([nvarchar](10),[Pets])+N')')"),
            ],
            constraints: [RelationalConstraint(name: "DF_StoreVisits_Pets", kind: .default, columns: ["Pets"], definition: "((1))")],
            properties: ["Filegroup": "PRIMARY"])
    }

    /// A system-versioned temporal table whose period columns show in `SELECT *`: the server writes them.
    static var prices: RelationalTableDetails {
        let moment = type("datetime2(7)", .timestamp)
        return RelationalTableDetails(
            object: RelationalObject(ref: ref("Prices"), kind: .table, traits: .temporal, objectID: "597577167", owner: "dbo", estimatedRows: 2),
            columns: [
                RelationalColumnInfo(name: "PriceID", position: 1, type: type("int", .integer), isNullable: false, identity: .always, identitySeed: "1",
                                     identityIncrement: "1", isPrimaryKey: true),
                RelationalColumnInfo(name: "ProductID", position: 2, type: type("int", .integer), isNullable: false),
                RelationalColumnInfo(name: "Price", position: 3, type: type("money", .money), isNullable: false),
                RelationalColumnInfo(name: "ValidFrom", position: 4, type: moment, isNullable: false, isGeneratedAlways: true),
                RelationalColumnInfo(name: "ValidTo", position: 5, type: moment, isNullable: false, isGeneratedAlways: true),
            ],
            constraints: [RelationalConstraint(name: "PK_Prices", kind: .primaryKey, columns: ["PriceID"], index: "PK_Prices")],
            indexes: [RelationalIndex(name: "PK_Prices", keys: [RelationalIndexKey(column: "PriceID")], method: "clustered", isUnique: true, isPrimary: true,
                                      isClustered: true, constraint: "PK_Prices")],
            historyTable: ref("PricesHistory"), properties: ["Filegroup": "PRIMARY", "System-versioned": "Yes"])
    }

    /// `dbo.Twins`, in the first of `twinsHost`'s databases, whose binary collation keeps its two columns apart.
    static let twinsRef = RelationalObjectRef(database: SampleSQLServer.twinDatabases[0].name, schema: "dbo", name: "Twins")

    /// `dbo.Twins`'s two columns: `Café` with é as one scalar, and with `e` and U+0301.
    static let twinColumns = (composed: "Caf\u{E9}", decomposed: "Cafe\u{301}")

    /// A table with a key and two columns whose names differ only in how an accent is written, each with a value of its own;
    /// the second can't be NULL, so each column shows what the table says of it.
    static var twins: RelationalTableDetails {
        let text = type("nvarchar(20)", .text)
        return RelationalTableDetails(
            object: RelationalObject(ref: twinsRef, kind: .table, objectID: "613577224", owner: "dbo", estimatedRows: 1),
            columns: [
                RelationalColumnInfo(name: "Id", position: 1, type: type("int", .integer), isNullable: false, isPrimaryKey: true),
                RelationalColumnInfo(name: twinColumns.composed, position: 2, type: text),
                RelationalColumnInfo(name: twinColumns.decomposed, position: 3, type: text, isNullable: false),
            ],
            constraints: [RelationalConstraint(name: "PK_Twins", kind: .primaryKey, columns: ["Id"], index: "PK_Twins")],
            indexes: [RelationalIndex(name: "PK_Twins", keys: [RelationalIndexKey(column: "Id")], method: "clustered", isUnique: true, isPrimary: true,
                                      isClustered: true, constraint: "PK_Twins")],
            properties: ["Filegroup": "PRIMARY"])
    }

    // MARK: Answering

    /// Answers a table tab's page, count or row change for a table with canned rows; nil for anything else. On a server
    /// whose collation is binary (`SampleSQLServer.twinsHost`'s), names and text compare scalar by scalar, as that
    /// server's would; elsewhere without case.
    static let respond: @Sendable (SampleSQLServerRequest) -> [RelationalEvent]? = { request in
        let sql = request.sql.trimmingCharacters(in: .whitespacesAndNewlines)
        let exact = SampleSQLServer.comparesByScalars(request.server)
        if let events = count(sql, database: request.database, exact: exact) { return events }
        if let events = page(sql, database: request.database, exact: exact) { return events }
        return change(sql, parameters: request.parameters, database: request.database, exact: exact)
    }

    /// The canned table a statement names, with its details and rows.
    private static func table(_ schema: String, _ name: String, database: String, exact: Bool = false)
        -> (details: RelationalTableDetails, rows: [RelationalRow])? {
        let data = SampleSQLServerData.merged
        guard let details = try? data.details(of: RelationalObjectRef(database: database, schema: schema, name: name), exact: exact),
              let rows = data.rows[details.object.ref] else { return nil }
        return (details, rows)
    }

    /// `SELECT COUNT_BIG(*) AS [count] FROM [s].[t] [WHERE …]`.
    private static func count(_ sql: String, database: String, exact: Bool = false) -> [RelationalEvent]? {
        guard let match = groups(#"^SELECT\s+COUNT_BIG\(\*\)\s+AS\s+\[count\]\s+FROM\s+\[([^\]]+)\]\.\[([^\]]+)\](.*)$"#, in: sql),
              let found = table(match[0], match[1], database: database, exact: exact) else { return nil }
        var condition = match[2].trimmingCharacters(in: .whitespacesAndNewlines)
        if condition.uppercased().hasPrefix("WHERE") { condition = String(condition.dropFirst(5)) }
        guard let rows = filter(found.rows, details: found.details, by: condition, exact: exact) else { return unreadable(condition) }
        return SampleSQLServerData.result([RelationalColumn(name: "count", type: type("bigint", .integer))], [[String(rows.count)]])
    }

    /// A page: `SELECT * | columns FROM [s].[t] [WHERE …] ORDER BY … OFFSET n ROWS FETCH NEXT m ROWS ONLY`.
    private static func page(_ sql: String, database: String, exact: Bool = false) -> [RelationalEvent]? {
        guard let match = groups(#"^SELECT\s+(.+?)\s+FROM\s+\[([^\]]+)\]\.\[([^\]]+)\](.*?)\s+OFFSET\s+(\d+)\s+ROWS\s+FETCH\s+NEXT\s+(\d+)\s+ROWS\s+ONLY$"#, in: sql),
              let found = table(match[1], match[2], database: database, exact: exact), let offset = Int(match[4]), let limit = Int(match[5])
        else { return nil }
        var middle = match[3]
        var order = ""
        if let range = middle.range(of: #"\s+ORDER\s+BY\s+"#, options: [.regularExpression, .caseInsensitive]) {
            order = String(middle[range.upperBound...])
            middle = String(middle[..<range.lowerBound])
        }
        var condition = middle.trimmingCharacters(in: .whitespacesAndNewlines)
        if condition.uppercased().hasPrefix("WHERE") { condition = String(condition.dropFirst(5)) }
        guard var rows = filter(found.rows, details: found.details, by: condition, exact: exact) else { return unreadable(condition) }
        rows = sorted(rows, details: found.details, by: order, exact: exact)
        let all = found.details.columns
        let list = match[0].trimmingCharacters(in: .whitespaces)
        // A column named as it's written, else without case (only as written, on a binary collation); of two whose names
        // differ only in how an accent is written, which caseInsensitiveCompare takes for one, each is its own.
        let indexes = list == "*" ? all.indices.filter { !all[$0].isHidden } : split(list, by: ",").map(unquoted).compactMap { name in
            all.firstIndex { ScalarName.same($0.name, name) } ?? (exact ? nil : all.firstIndex { $0.name.caseInsensitiveCompare(name) == .orderedSame })
        }
        let columns = indexes.map { index in
            let info = found.details.columns[index]
            return RelationalColumn(name: info.name, type: info.type, origin: RelationalColumnOrigin(object: found.details.object.ref, column: info.name))
        }
        let page = rows.dropFirst(offset).prefix(limit).map { row in indexes.map { row.indices.contains($0) ? row[$0] : nil } }
        return SampleSQLServerData.result(columns, Array(page))
    }

    /// An UPDATE, INSERT or DELETE as `rowChangeStatements` writes it, answered with the row as stored. Its columns are
    /// found by name as written, scalar by scalar on a binary collation (`exact`): of two whose names differ only in how
    /// an accent is written, each gets its own value.
    private static func change(_ sql: String, parameters: [RelationalParameter], database: String, exact: Bool = false) -> [RelationalEvent]? {
        guard let match = groups(#"^(UPDATE|INSERT\s+INTO|DELETE\s+FROM)\s+\[([^\]]+)\]\.\[([^\]]+)\](.*)$"#, in: sql),
              let found = table(match[1], match[2], database: database, exact: exact) else { return nil }
        let values = Dictionary(parameters.compactMap { parameter in parameter.name.map { ($0, parameter.value) } }, uniquingKeysWith: { first, _ in first })
        let columns = found.details.columns
        func position(of name: String) -> Int? {
            columns.firstIndex { exact ? ScalarName.same($0.name, name) : $0.name == name }
        }
        let rest = match[3]
        let verb = match[0].uppercased()
        let shown = columns.enumerated().filter { !$0.element.isHidden }.map(\.offset)
        let resultColumns = shown.map { RelationalColumn(name: columns[$0].name, type: columns[$0].type) }
        func stored(_ row: RelationalRow) -> [RelationalEvent] {
            let result = SampleSQLServerData.result(resultColumns, [shown.map { row.indices.contains($0) ? row[$0] : nil }])
            return sql.contains("OUTPUT inserted.*") ? result : [.rowsAffected(1, summary: "(1 row affected)")] + result
        }
        if verb.hasPrefix("INSERT") {
            var row = RelationalRow(repeating: nil, count: columns.count)
            var given: Set<Int> = []
            if let list = groups(#"^\s*\(([^)]*)\)"#, in: rest), let valueList = groups(#"VALUES\s*\((.*?)\);"#, in: rest) {
                for (name, written) in zip(split(list[0], by: ",").map(unquoted), split(valueList[0], by: ",")) {
                    guard let index = position(of: name) else { continue }
                    row[index] = value(written, parameters: values)
                    given.insert(index)
                }
            }
            for (index, column) in columns.enumerated() where !given.contains(index) {
                row[index] = defaultValue(column, rows: found.rows, index: index, row: row, columns: columns)
            }
            return stored(row)
        }
        let whereText = rest.components(separatedBy: " WHERE ").dropFirst().first?.components(separatedBy: ";").first ?? ""
        let finds = comparisons(whereText, parameters: values)
        let matching = found.rows.filter { row in
            finds.allSatisfy { name, wanted in
                guard let index = position(of: name), row.indices.contains(index) else { return false }
                return same(row[index], wanted, exact: exact)
            }
        }
        let assignments: [(String, String?)] = verb.hasPrefix("UPDATE") ? assignmentsIn(rest, parameters: values) : []
        guard matching.count == 1, !assignments.contains(where: { $0.1 == changedMeanwhile }) else {
            return [.message(RelationalMessage(severity: .error, code: "50000", number: 50_000, state: 1, level: 16, message: thrown(in: sql), line: 2))]
        }
        guard verb.hasPrefix("UPDATE") else { return [.rowsAffected(1, summary: "(1 row affected)")] }
        var row = matching[0]
        for (name, value) in assignments {
            if let index = position(of: name) { row[index] = value }
        }
        for (index, column) in columns.enumerated() where column.computedExpression != nil {
            row[index] = defaultValue(column, rows: found.rows, index: index, row: row, columns: columns)
        }
        return stored(row)
    }

    /// The sentence a statement's `@@ROWCOUNT` check throws.
    private static func thrown(in sql: String) -> String {
        guard let match = groups(#"THROW\s+50000,\s+N'((?:[^']|'')*)'"#, in: sql) else { return "The row wasn’t found." }
        return match[0].replacingOccurrences(of: "''", with: "'")
    }

    /// What a new row's column gets without a value: the next identity value, its default, its computed value, or what
    /// the server writes.
    private static func defaultValue(_ column: RelationalColumnInfo, rows: [RelationalRow], index: Int, row: RelationalRow,
                                     columns: [RelationalColumnInfo]) -> String? {
        if column.identity != .none {
            return String((rows.compactMap { $0.indices.contains(index) ? $0[index].flatMap { Int($0) } : nil }.max() ?? 0) + 1)
        }
        if column.isRowVersion { return "0x00000000000007D9" }
        if column.isGeneratedAlways { return column.name.hasSuffix("To") ? "9999-12-31 23:59:59.9999999" : "2026-11-30 10:00:00.0000000" }
        if column.computedExpression != nil, let visitor = columns.firstIndex(where: { $0.name == "Visitor" }),
           let pets = columns.firstIndex(where: { $0.name == "Pets" }) {
            return (row[visitor] ?? "") + " (" + (row[pets] ?? "") + ")"
        }
        switch column.defaultExpression {
        case "(sysutcdatetime())"?: return "2026-11-30 10:00:00.0000000"
        case let expression?:
            return expression.trimmingCharacters(in: CharacterSet(charactersIn: "()")).replacingOccurrences(of: "N'", with: "").replacingOccurrences(of: "'", with: "")
        case nil: return nil
        }
    }

    // MARK: Reading the SQL

    /// The groups of a pattern's first match (case-insensitive, `.` across lines), as text.
    private static func groups(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).map { index in
            Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
        }
    }

    /// `[Name]` or `Name` as the name.
    private static func unquoted(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("["), trimmed.hasSuffix("]") else { return trimmed }
        return String(trimmed.dropFirst().dropLast()).replacingOccurrences(of: "]]", with: "]")
    }

    /// Text split at a separator that's outside quotes, brackets and parentheses.
    private static func split(_ text: String, by separator: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var depth = 0
        var quote: Character?
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if let open = quote {
                current.append(character)
                if character == (open == "[" ? "]" : open) { quote = nil }
                index = text.index(after: index)
                continue
            }
            if character == "'" || character == "[" || character == "\"" { quote = character }
            if character == "(" { depth += 1 }
            if character == ")" { depth -= 1 }
            if depth == 0, text[index...].uppercased().hasPrefix(separator.uppercased()) {
                parts.append(current)
                current = ""
                index = text.index(index, offsetBy: separator.count)
                continue
            }
            current.append(character)
            index = text.index(after: index)
        }
        parts.append(current)
        return parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// A literal's value: `N'…'`, `'…'`, a number or `0x…` as it is, NULL as nil.
    private static func literal(_ text: String) -> String?? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.uppercased() == "NULL" { return .some(nil) }
        if trimmed.hasPrefix("N'") { trimmed.removeFirst() }
        if trimmed.hasPrefix("'"), trimmed.hasSuffix("'"), trimmed.count >= 2 {
            return .some(String(trimmed.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'"))
        }
        if Double(trimmed) != nil || trimmed.hasPrefix("0x") { return .some(trimmed) }
        return nil
    }

    /// A written value: a parameter (inside a conversion or not), NULL, or a literal.
    private static func value(_ written: String, parameters: [String: String?]) -> String? {
        if let name = groups(#"(@p\d+)"#, in: written)?.first { return parameters[name] ?? nil }
        return literal(written) ?? nil
    }

    /// A WHERE's `[name] = value` and `[name] IS NULL` parts, as the row changes write them.
    private static func comparisons(_ text: String, parameters: [String: String?]) -> [(String, String?)] {
        split(text, by: " AND ").compactMap { part in
            if let null = groups(#"^\[([^\]]+)\]\s+IS\s+NULL$"#, in: part) { return (null[0], nil) }
            guard let pair = groups(#"^\[([^\]]+)\]\s*=\s*(.+)$"#, in: part) else { return nil }
            return (pair[0], value(pair[1], parameters: parameters))
        }
    }

    /// An UPDATE's `SET [name] = value, …`.
    private static func assignmentsIn(_ text: String, parameters: [String: String?]) -> [(String, String?)] {
        guard let set = groups(#"^\s*SET\s+(.*?)(?:\s+OUTPUT\s+inserted\.\*)?\s+WHERE\s"#, in: text) else { return [] }
        return split(set[0], by: ",").compactMap { part in
            guard let pair = groups(#"^\[([^\]]+)\]\s*=\s*(.+)$"#, in: part) else { return nil }
            return (pair[0], value(pair[1], parameters: parameters))
        }
    }

    /// Whether two values are the same: as numbers when both are, else as text without case (the sample's collation), or
    /// scalar by scalar on a binary collation (`exact`).
    private static func same(_ left: String?, _ right: String?, exact: Bool = false) -> Bool {
        compare(left, right, exact: exact) == .orderedSame && (left == nil) == (right == nil)
    }

    private static func compare(_ left: String?, _ right: String?, exact: Bool = false) -> ComparisonResult {
        switch (left, right) {
        case (nil, nil): return .orderedSame
        case (nil, _): return .orderedAscending
        case (_, nil): return .orderedDescending
        case let (left?, right?):
            if let first = Double(left), let second = Double(right) { return first == second ? .orderedSame : first < second ? .orderedAscending : .orderedDescending }
            if exact {
                // A binary collation's order: by code point, which UTF-8's bytes keep.
                if ScalarName.same(left, right) { return .orderedSame }
                return left.utf8.lexicographicallyPrecedes(right.utf8) ? .orderedAscending : .orderedDescending
            }
            return left.caseInsensitiveCompare(right)
        }
    }

    /// An answer for a WHERE the sample can't read.
    private static func unreadable(_ condition: String) -> [RelationalEvent] {
        [.message(RelationalMessage(severity: .error, code: "50000", number: 50_000, state: 1, level: 16,
                                    message: "PuggleDB’s sample server can’t filter by “\(condition)”.", line: 1))]
    }

    /// The rows a WHERE keeps; nil when the sample can't read it. Names and text compare scalar by scalar on a binary
    /// collation (`exact`), else without case.
    private static func filter(_ rows: [RelationalRow], details: RelationalTableDetails, by condition: String, exact: Bool = false) -> [RelationalRow]? {
        let text = condition.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return rows }
        var unreadable = false
        let kept = rows.filter { row in
            guard let keep = matches(row, details: details, text, exact: exact) else {
                unreadable = true
                return false
            }
            return keep
        }
        return unreadable ? nil : kept
    }

    /// Whether a row meets a condition; nil when the sample can't read it.
    private static func matches(_ row: RelationalRow, details: RelationalTableDetails, _ condition: String, exact: Bool = false) -> Bool? {
        var text = condition.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasPrefix("("), text.hasSuffix(")"), split(String(text.dropFirst().dropLast()), by: ")(").count == 1,
              balanced(String(text.dropFirst().dropLast())) {
            text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        let either = split(text, by: " OR ")
        if either.count > 1 {
            let answers = either.map { matches(row, details: details, $0, exact: exact) }
            return answers.contains { $0 == nil } ? nil : answers.contains(true)
        }
        let all = split(text, by: " AND ")
        if all.count > 1 {
            let answers = all.map { matches(row, details: details, $0, exact: exact) }
            return answers.contains { $0 == nil } ? nil : answers.allSatisfy { $0 == true }
        }
        func cell(_ name: String) -> String?? {
            let name = unquoted(name)
            guard let index = details.columns.firstIndex(where: { exact ? ScalarName.same($0.name, name) : $0.name.caseInsensitiveCompare(name) == .orderedSame })
            else { return nil }
            return .some(row.indices.contains(index) ? row[index] : nil)
        }
        if let null = groups(#"^(\[[^\]]+\]|\w+)\s+IS\s+(NOT\s+)?NULL$"#, in: text), let value = cell(null[0]) {
            return (value == nil) == null[1].isEmpty
        }
        if let list = groups(#"^(\[[^\]]+\]|\w+)\s+(NOT\s+)?IN\s*\((.*)\)$"#, in: text), let value = cell(list[0]) {
            let options = split(list[2], by: ",").map { literal($0) }
            guard !options.contains(where: { $0 == nil }) else { return nil }
            return options.contains { same(value, $0 ?? nil, exact: exact) } == list[1].isEmpty
        }
        if let like = groups(#"^(\[[^\]]+\]|\w+)\s+(NOT\s+)?LIKE\s+(.+)$"#, in: text), let value = cell(like[0]), case .some(.some(let pattern)) = literal(like[2]) {
            let regex = "^" + NSRegularExpression.escapedPattern(for: pattern).replacingOccurrences(of: "%", with: ".*").replacingOccurrences(of: "_", with: ".") + "$"
            let options: String.CompareOptions = exact ? [.regularExpression] : [.regularExpression, .caseInsensitive]
            let found = value.map { $0.range(of: regex, options: options) != nil } ?? false
            return found == like[1].isEmpty
        }
        guard let comparison = groups(#"^(\[[^\]]+\]|\w+)\s*(<>|!=|<=|>=|=|<|>)\s*(.+)$"#, in: text), let value = cell(comparison[0]),
              case .some(let wanted) = literal(comparison[2]) else { return nil }
        guard let value, let wanted else { return false }
        let order = compare(value, wanted, exact: exact)
        switch comparison[1] {
        case "=": return order == .orderedSame
        case "<>", "!=": return order != .orderedSame
        case "<": return order == .orderedAscending
        case "<=": return order != .orderedDescending
        case ">": return order == .orderedDescending
        default: return order != .orderedAscending
        }
    }

    /// Whether text's parentheses (outside quotes) pair up.
    private static func balanced(_ text: String) -> Bool {
        var depth = 0
        var inQuote = false
        for character in text {
            if character == "'" { inQuote.toggle() }
            guard !inQuote else { continue }
            if character == "(" { depth += 1 }
            if character == ")" { depth -= 1 }
            if depth < 0 { return false }
        }
        return depth == 0
    }

    /// The rows in an ORDER BY's order, by its plain columns (a NULLs key or `(SELECT NULL)` keeps the order).
    private static func sorted(_ rows: [RelationalRow], details: RelationalTableDetails, by order: String, exact: Bool = false) -> [RelationalRow] {
        let keys: [(index: Int, ascending: Bool)] = split(order, by: ",").compactMap { item in
            // A column named as it's written, else without case (only as written, on a binary collation), as a page's
            // columns are found.
            guard let parts = groups(#"^(\[[^\]]+\]|\w+)(\s+(ASC|DESC))?$"#, in: item),
                  let index = details.columns.firstIndex(where: { ScalarName.same($0.name, unquoted(parts[0])) })
                      ?? (exact ? nil : details.columns.firstIndex(where: { $0.name.caseInsensitiveCompare(unquoted(parts[0])) == .orderedSame }))
            else { return nil }
            return (index, parts[2].uppercased() != "DESC")
        }
        guard !keys.isEmpty else { return rows }
        return rows.enumerated().sorted { left, right in
            for key in keys {
                let order = compare(left.element.indices.contains(key.index) ? left.element[key.index] : nil,
                                    right.element.indices.contains(key.index) ? right.element[key.index] : nil, exact: exact)
                if order != .orderedSame { return key.ascending ? order == .orderedAscending : order == .orderedDescending }
            }
            return left.offset < right.offset
        }.map(\.element)
    }
}
#endif
