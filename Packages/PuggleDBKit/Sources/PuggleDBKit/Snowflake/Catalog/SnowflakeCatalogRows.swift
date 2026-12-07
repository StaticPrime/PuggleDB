import Foundation

/// What SHOW and DESCRIBE rows say about databases, schemas, tables, views, columns, keys and routines, in PuggleDB's
/// terms.
enum SnowflakeCatalogRows {
    // MARK: Databases and schemas

    /// The account's own database (`SNOWFLAKE`), a shared one (`IMPORTED DATABASE`) or an app's: shown apart, and never
    /// written to.
    static func isSystemDatabase(_ row: SnowflakeShowRow) -> Bool {
        let kind = (row["kind"] ?? "").uppercased()
        return row.name == "SNOWFLAKE" || kind == "IMPORTED DATABASE" || kind == "APPLICATION" || (row["kind"] == nil && row.text("origin") != nil)
    }

    /// Whether a database is another account's, shared with this one.
    static func isSharedDatabase(_ row: SnowflakeShowRow) -> Bool {
        (row["kind"] ?? "").uppercased() == "IMPORTED DATABASE" || (row["kind"] == nil && row.text("origin") != nil)
    }

    static func schema(_ row: SnowflakeShowRow) -> RelationalSchema {
        RelationalSchema(name: row.name, owner: row["owner"] ?? "", comment: row.text("comment"), isSystem: row.name == "INFORMATION_SCHEMA")
    }

    // MARK: Tables and views

    /// A table's kind from its SHOW TABLES row and, for whether it's dynamic (which SHOW TABLES doesn't say), its SHOW
    /// OBJECTS row.
    static func tableKind(_ row: SnowflakeShowRow?, object: SnowflakeShowRow? = nil) -> SnowflakeTableKind {
        var flags: [String: String?] = [:]
        for source in [object, row].compactMap({ $0 }) {
            for (key, value) in source.values where key.hasPrefix("is_") { flags[key] = value }
        }
        if object?.flag("is_dynamic") == true { flags["is_dynamic"] = "Y" }
        return SnowflakeTableKind(kind: row?["kind"], flags: flags)
    }

    /// A table as SHOW TABLES (or SHOW OBJECTS) lists it.
    static func table(_ row: SnowflakeShowRow, kind: SnowflakeTableKind, database: String, schema: String) -> RelationalObject {
        let ref = RelationalObjectRef(database: row["database_name"] ?? database, schema: row["schema_name"] ?? schema, name: row.name)
        var traits: RelationalObjectTraits = kind == .external ? [.external] : []
        if ref.schema == "INFORMATION_SCHEMA" { traits.insert(.system) }
        return RelationalObject(ref: ref, kind: kind == .external ? .externalTable : .table, traits: traits, owner: row["owner"] ?? "",
                                estimatedRows: row.int64("rows") ?? -1, totalSize: row.int64("bytes"), comment: row.text("comment"))
    }

    /// A view or materialized view as SHOW VIEWS lists it.
    static func view(_ row: SnowflakeShowRow, database: String, schema: String) -> RelationalObject {
        let ref = RelationalObjectRef(database: row["database_name"] ?? database, schema: row["schema_name"] ?? schema, name: row.name)
        return RelationalObject(ref: ref, kind: row.flag("is_materialized") ? .materializedView : .view, traits: ref.schema == "INFORMATION_SCHEMA" ? [.system] : [],
                                owner: row["owner"] ?? "", estimatedRows: row.int64("rows") ?? -1, totalSize: row.int64("bytes"), comment: row.text("comment"))
    }

    /// A schema's or database's tables and views from SHOW TABLES, SHOW OBJECTS (whose `is_dynamic` says which tables
    /// are dynamic, and which lists dynamic tables SHOW TABLES may leave out) and SHOW VIEWS, in name order.
    static func objects(tables: [SnowflakeShowRow], objects: [SnowflakeShowRow], views: [SnowflakeShowRow], database: String, schema: String)
        -> [(object: RelationalObject, kind: SnowflakeTableKind?)] {
        func key(_ row: SnowflakeShowRow) -> String { (row["schema_name"] ?? schema) + "\u{0}" + row.name }
        var listed: [String: SnowflakeShowRow] = [:]
        for row in objects where (row["kind"] ?? "").uppercased() != "VIEW" { listed[key(row)] = row }
        var found: [(object: RelationalObject, kind: SnowflakeTableKind?)] = []
        var tableKeys: Set<String> = []
        for row in tables {
            let kind = tableKind(row, object: listed[key(row)])
            tableKeys.insert(key(row))
            found.append((table(row, kind: kind, database: database, schema: schema), kind))
        }
        for row in objects where (row["kind"] ?? "").uppercased() != "VIEW" && !tableKeys.contains(key(row)) {
            let kind = tableKind(nil, object: row)
            found.append((table(row, kind: kind, database: database, schema: schema), kind))
        }
        found += views.map { (view($0, database: database, schema: schema), nil) }
        return found.sorted { lhs, rhs in
            lhs.object.ref.schema != rhs.object.ref.schema ? lhs.object.ref.schema < rhs.object.ref.schema : lhs.object.ref.name < rhs.object.ref.name
        }
    }

    /// The facts the structure editor and details list for a table, by title: its kind, clustering key, Time Travel
    /// retention and change tracking (`SnowflakeTableProperties`).
    static func tableProperties(_ row: SnowflakeShowRow?, kind: SnowflakeTableKind) -> [String: String] {
        var properties = [SnowflakeTableProperties.kind: kind.rawValue]
        if let row {
            if let cluster = row.text("cluster_by") { properties[SnowflakeTableProperties.clusteringKey] = cluster }
            if let days = row.text("retention_time") { properties[SnowflakeTableProperties.retentionDays] = days }
            if row.flag("change_tracking") { properties[SnowflakeTableProperties.changeTracking] = "ON" }
        }
        return properties
    }

    // MARK: Columns

    /// Columns as DESCRIBE TABLE lists them, in order: the type as SQL writes it (a collation after it moved to its
    /// own field), NULL allowed (`null?` Y), the default or an identity's START and INCREMENT, a virtual column's
    /// expression, the comment and whether it's in the primary key.
    static func describedColumns(_ rows: [SnowflakeShowRow]) -> [RelationalColumnInfo] {
        rows.enumerated().map { index, row in
            let (typeName, collation) = typeAndCollation(row["type"] ?? "")
            var column = RelationalColumnInfo(name: row.name, position: index + 1, type: SnowflakeColumnTypes.columnType(typeName), isNullable: row.flag("null?"))
            apply(default: row.text("default"), autoincrement: nil, to: &column)
            column.computedExpression = row.text("expression")
            column.collation = collation
            column.comment = row.text("comment")
            column.isPrimaryKey = row.flag("primary key")
            return column
        }
    }

    /// A schema's columns as SHOW COLUMNS lists them (each type as JSON), by table or view, in the order listed.
    static func shownColumns(_ rows: [SnowflakeShowRow], database: String, schema: String) -> [RelationalObjectRef: [RelationalColumnInfo]] {
        var columns: [RelationalObjectRef: [RelationalColumnInfo]] = [:]
        for row in rows {
            guard let table = row["table_name"], let name = row["column_name"] else { continue }
            let ref = RelationalObjectRef(database: row["database_name"] ?? database, schema: row["schema_name"] ?? schema, name: table)
            var column = RelationalColumnInfo(name: name, position: (columns[ref]?.count ?? 0) + 1, type: SnowflakeColumnTypes.columnType(typeName(json: row["data_type"])),
                                              isNullable: row.flag("null?"))
            apply(default: row.text("default"), autoincrement: row.text("autoincrement"), to: &column)
            column.computedExpression = row.text("expression")
            column.comment = row.text("comment")
            columns[ref, default: []].append(column)
        }
        return columns
    }

    /// A type as SQL writes it from SHOW COLUMNS' JSON (`{"type":"FIXED","precision":38,"scale":0}` is `NUMBER(38,0)`),
    /// or the text as it is when it isn't JSON.
    static func typeName(json: String?) -> String {
        guard let json, let data = json.data(using: .utf8), let rowType = try? JSONDecoder().decode(SnowflakeRowType.self, from: data) else {
            return json ?? ""
        }
        return SnowflakeWireValues.typeName(rowType)
    }

    /// `VARCHAR(10) COLLATE 'en-ci'` as its type and collation.
    static func typeAndCollation(_ text: String) -> (String, String?) {
        guard let range = text.range(of: " COLLATE ", options: .caseInsensitive) else { return (text.trimmingCharacters(in: .whitespaces), nil) }
        let collation = SnowflakeNames.unquotedString(text[range.upperBound...].trimmingCharacters(in: .whitespaces))
        return (text[..<range.lowerBound].trimmingCharacters(in: .whitespaces), collation.isEmpty ? nil : collation)
    }

    /// A default, or an identity (`IDENTITY START 1 INCREMENT 1 ORDER`, `AUTOINCREMENT …`), which takes the values it
    /// numbers only when none is given.
    private static func apply(default text: String?, autoincrement: String?, to column: inout RelationalColumnInfo) {
        if let identity = autoincrement ?? text.flatMap({ isIdentity($0) ? $0 : nil }) {
            column.identity = .byDefault
            let words = identity.uppercased().split(separator: " ").map(String.init)
            func number(after word: String) -> String? {
                words.firstIndex(of: word).flatMap { $0 + 1 < words.count ? words[$0 + 1] : nil }
            }
            column.identitySeed = number(after: "START") ?? "1"
            column.identityIncrement = number(after: "INCREMENT") ?? "1"
            if autoincrement != nil, let text, !isIdentity(text) { column.defaultExpression = text }
        } else {
            column.defaultExpression = text
        }
    }

    private static func isIdentity(_ text: String) -> Bool {
        let upper = text.uppercased()
        return upper.hasPrefix("IDENTITY") || upper.hasPrefix("AUTOINCREMENT")
    }

    // MARK: Keys

    /// Primary or unique keys as SHOW PRIMARY KEYS or SHOW UNIQUE KEYS lists them, a row per column: by constraint, each
    /// with its columns in key order. Snowflake enforces them on hybrid tables only.
    static func keys(_ rows: [SnowflakeShowRow], kind: RelationalConstraint.Kind, enforced: Bool) -> [RelationalConstraint] {
        grouped(rows, by: { $0["constraint_name"] ?? "" }).map { name, rows in
            let columns = rows.compactMap { $0["column_name"] }
            let words = kind == .primaryKey ? "PRIMARY KEY" : "UNIQUE"
            return RelationalConstraint(name: name, kind: kind, columns: columns, definition: words + " (" + columns.map(SnowflakeNames.quoted).joined(separator: ", ") + ")",
                                        isTrusted: enforced, comment: rows.first?.text("comment"))
        }
    }

    /// The table's foreign keys as SHOW IMPORTED KEYS lists them, a row per column.
    static func foreignKeys(_ rows: [SnowflakeShowRow], enforced: Bool) -> [RelationalConstraint] {
        grouped(rows, by: { $0["fk_name"] ?? "" }).map { name, rows in
            let columns = rows.compactMap { $0["fk_column_name"] }
            let first = rows.first
            let parent = RelationalObjectRef(database: first?["pk_database_name"] ?? "", schema: first?["pk_schema_name"] ?? "", name: first?["pk_table_name"] ?? "")
            let target = RelationalForeignKeyTarget(table: parent, columns: rows.compactMap { $0["pk_column_name"] })
            let onUpdate = first?.text("update_rule").flatMap { RelationalConstraint.Action(rawValue: $0.uppercased()) }
            let onDelete = first?.text("delete_rule").flatMap { RelationalConstraint.Action(rawValue: $0.uppercased()) }
            var definition = "FOREIGN KEY (" + columns.map(SnowflakeNames.quoted).joined(separator: ", ") + ") REFERENCES " + SnowflakeNames.qualified(parent)
                + " (" + target.columns.map(SnowflakeNames.quoted).joined(separator: ", ") + ")"
            if let onUpdate, onUpdate != .noAction { definition += " ON UPDATE " + onUpdate.rawValue }
            if let onDelete, onDelete != .noAction { definition += " ON DELETE " + onDelete.rawValue }
            return RelationalConstraint(name: name, kind: .foreignKey, columns: columns, definition: definition, foreignKey: target, onUpdate: onUpdate,
                                        onDelete: onDelete, isTrusted: enforced, comment: first?.text("comment"))
        }
    }

    /// The foreign keys elsewhere that point at the table, as SHOW EXPORTED KEYS lists them.
    static func references(_ rows: [SnowflakeShowRow]) -> [RelationalConstraintReference] {
        grouped(rows, by: { [$0["fk_database_name"] ?? "", $0["fk_schema_name"] ?? "", $0["fk_table_name"] ?? "", $0["fk_name"] ?? ""].joined(separator: "\u{0}") })
            .map { _, rows in
                let first = rows.first
                let table = RelationalObjectRef(database: first?["fk_database_name"] ?? "", schema: first?["fk_schema_name"] ?? "", name: first?["fk_table_name"] ?? "")
                return RelationalConstraintReference(table: table, constraint: first?["fk_name"] ?? "", columns: rows.compactMap { $0["fk_column_name"] },
                                                     referencedColumns: rows.compactMap { $0["pk_column_name"] })
            }
    }

    /// A hybrid table's indexes as SHOW INDEXES lists them (`columns` as `[A, B]`).
    static func indexes(_ rows: [SnowflakeShowRow]) -> [RelationalIndex] {
        rows.map { row in
            let keys = bracketedList(row["columns"]).map { RelationalIndexKey(column: $0) }
            let included = bracketedList(row["included_columns"])
            let isPrimary = row.name.uppercased().hasPrefix("SYS_INDEX_") && row.name.uppercased().contains("PRIMARY")
            return RelationalIndex(name: row.name, keys: keys, includedColumns: included, isUnique: row.flag("is_unique"), isPrimary: isPrimary)
        }
    }

    /// `[A, B]` (or `A, B`) as its names.
    static func bracketedList(_ text: String?) -> [String] {
        guard var text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return [] }
        if text.hasPrefix("["), text.hasSuffix("]") { text = String(text.dropFirst().dropLast()) }
        return text.split(separator: ",").map { SnowflakeNames.resolved(String($0)) }.filter { !$0.isEmpty }
    }

    /// Rows by a key, in the order the keys first come, each group's rows in `key_sequence` order.
    private static func grouped(_ rows: [SnowflakeShowRow], by key: (SnowflakeShowRow) -> String) -> [(String, [SnowflakeShowRow])] {
        var order: [String] = []
        var groups: [String: [SnowflakeShowRow]] = [:]
        for row in rows {
            let name = key(row)
            if groups[name] == nil { order.append(name) }
            groups[name, default: []].append(row)
        }
        return order.map { name in
            (name, (groups[name] ?? []).sorted { ($0.int64("key_sequence") ?? 0) < ($1.int64("key_sequence") ?? 0) })
        }
    }

    // MARK: Routines

    /// A user's function or procedure as SHOW FUNCTIONS or SHOW PROCEDURES lists it; nil for a built-in one. Its
    /// arguments are their types (`NUMBER, VARCHAR`), as Snowflake names an overload by them.
    static func routine(_ row: SnowflakeShowRow, procedure: Bool, database: String, schema: String) -> RelationalRoutine? {
        guard !row.flag("is_builtin"), !row.name.isEmpty else { return nil }
        let (arguments, result) = signature(row["arguments"] ?? "", name: row.name)
        let kind: RelationalRoutine.Kind = procedure ? .procedure : row.flag("is_table_function") ? .tableFunction : row.flag("is_aggregate") ? .aggregate : .function
        var comment = row.text("description")
        if comment == "user-defined function" || comment == "user-defined procedure" { comment = nil }
        return RelationalRoutine(database: row["catalog_name"] ?? database, schema: row["schema_name"] ?? schema, name: row.name, routineID: arguments, kind: kind,
                                 arguments: arguments, result: result, language: row["language"] ?? "", comment: comment)
    }

    /// `NAME(NUMBER [, VARCHAR]) RETURN VARCHAR` as its argument types (`NUMBER, VARCHAR`: an optional one's brackets
    /// and DEFAULT dropped) and what it returns.
    static func signature(_ text: String, name: String) -> (arguments: String, result: String) {
        let body = text.hasPrefix(name) ? Substring(text.dropFirst(name.count)) : Substring(text)
        guard let open = body.firstIndex(of: "(") else { return ("", "") }
        var depth = 0
        var close = body.endIndex
        for index in body[open...].indices {
            if body[index] == "(" { depth += 1 } else if body[index] == ")" {
                depth -= 1
                if depth == 0 {
                    close = index
                    break
                }
            }
        }
        guard close != body.endIndex else { return ("", "") }
        let inner = body[body.index(after: open)..<close].replacingOccurrences(of: "[", with: "").replacingOccurrences(of: "]", with: "")
            .replacingOccurrences(of: #"(^|,)\s*DEFAULT\s+"#, with: "$1", options: [.regularExpression, .caseInsensitive])
        let arguments = SnowflakeDDL.argumentTypes(inner)
        var rest = body[body.index(after: close)...].trimmingCharacters(in: .whitespaces)
        if rest.uppercased().hasPrefix("RETURN ") { rest = String(rest.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
        return (arguments, rest)
    }
}
