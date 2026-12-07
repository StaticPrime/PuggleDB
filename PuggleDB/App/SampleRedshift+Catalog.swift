#if DEBUG
import Foundation
import PuggleDBKit

/// What the made-up account answers for the Catalog area: SHOW DATABASES, SCHEMAS, TABLES, COLUMNS, CONSTRAINTS,
/// FUNCTIONS and PROCEDURES, which read across databases; SHOW TABLE, VIEW and PROCEDURE, which read the database the
/// connection reached; and the system views and `pg_catalog` reads the explorer, the structure tab, Find in
/// Explorer, definitions and dependencies send (SVV_MV_INFO, SVV_TABLE_INFO, SVV_ALL_SCHEMAS, SVV_ALL_TABLES,
/// SVV_ALL_COLUMNS, `pg_constraint`, `pg_get_viewdef`, `pg_proc`, `pg_depend`), each answered from the made-up data
/// (`SampleRedshiftData.swift`). External schemas and tables are answered as the run has them now, from the Sharing
/// area's state (`sharingState`, SampleRedshift+Sharing.swift), so one made or dropped during the run shows or goes;
/// the seed's copies of them are only where that state starts. `SampleRedshiftData.answer` asks each area in turn; this
/// one answers only the catalog's own statements.
nonisolated extension SampleRedshiftData {
    /// The answer to one of the area's statements; nil for any other.
    static func catalogAnswer(to text: String, upper: String, parameters: [RelationalParameter], state: inout SampleRedshiftSessionState)
        -> [RelationalEvent]? {
        func rest(_ prefix: String) -> String? {
            upper.hasPrefix(prefix) ? String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces) : nil
        }
        if upper == "SHOW DATABASES" { return showDatabases() }
        if let named = rest("SHOW SCHEMAS FROM DATABASE ") { return showSchemas(named) }
        if let named = rest("SHOW TABLES FROM SCHEMA ") { return showTables(named) }
        if let named = rest("SHOW COLUMNS FROM TABLE ") { return showColumns(named) }
        if let named = rest("SHOW CONSTRAINTS PRIMARY KEYS FROM TABLE ") { return showPrimaryKeys(named) }
        if let named = rest("SHOW CONSTRAINTS FOREIGN KEYS FROM TABLE ") { return showForeignKeys(named, exported: false) }
        if let named = rest("SHOW CONSTRAINTS FOREIGN KEYS EXPORTED FROM TABLE ") { return showForeignKeys(named, exported: true) }
        if let named = rest("SHOW FUNCTIONS FROM SCHEMA ") { return showRoutines(named, procedures: false) }
        if let named = rest("SHOW PROCEDURES FROM SCHEMA ") { return showRoutines(named, procedures: true) }
        if let named = rest("SHOW PARAMETERS OF PROCEDURE ") { return showParameters(named, procedures: true) }
        if let named = rest("SHOW PARAMETERS OF FUNCTION ") { return showParameters(named, procedures: false) }
        if let named = rest("SHOW PROCEDURE ") { return showProcedure(named, state: state) }
        // SHOW EXTERNAL TABLE, with or without PARTITION, is the Sharing area's: it reads the external tables as a run has
        // changed them. So are SHOW DATASHARES, DESC DATASHARE, `current_namespace` and the SVV_DATASHARE and SVV_EXTERNAL
        // views, which this answer never takes.
        if upper.hasPrefix("SHOW EXTERNAL TABLE ") { return nil }
        if let named = rest("SHOW TABLE ") { return showTable(named, state: state) }
        if let named = rest("SHOW VIEW ") { return showView(named, state: state) }
        if upper.hasPrefix("SELECT * FROM SVV_MV_INFO WHERE ") { return materializedViewInfo(text, upper: upper, state: state) }
        if upper.hasPrefix("SELECT * FROM SVV_MV_DEPENDENCY WHERE ") {
            return rows([("database_name", "character(128)"), ("schema_name", "character(128)"), ("name", "character(128)"),
                         ("dependent_database_name", "character(128)"), ("dependent_schema_name", "character(128)"), ("dependent_name", "character(128)")], [])
        }
        if upper.hasPrefix("SELECT DISTSTYLE, SORTKEY1, SORTKEY_NUM, ENCODED, TBL_ROWS, SIZE FROM SVV_TABLE_INFO WHERE ") {
            return tableInfo(text, upper: upper, state: state)
        }
        if upper.hasPrefix("SELECT CON.CONNAME AS CONSTRAINT_NAME, CON.CONTYPE AS CONSTRAINT_TYPE") { return catalogConstraints(text, upper: upper, state: state) }
        if upper.hasPrefix("SELECT PG_GET_VIEWDEF(C.OID, TRUE) AS DEFINITION FROM PG_CLASS") {
            let found = table(literal("N.NSPNAME = ", text, upper), literal("C.RELNAME = ", text, upper), state: state)
            return rows([("definition", "text")], found?.viewText.map { [[$0]] } ?? [])
        }
        if upper.hasPrefix("SELECT N.NSPNAME AS SCHEMA_NAME, C.RELNAME AS NAME, PG_GET_VIEWDEF(C.OID, TRUE) AS DEFINITION") {
            let views = tables.filter { $0.database == state.database && $0.viewText != nil }
            return rows([("schema_name", "name"), ("name", "name"), ("definition", "text")], views.map { [$0.schema, $0.name, $0.viewText] })
        }
        if upper.hasPrefix("SELECT DISTINCT DN.NSPNAME AS SCHEMA_NAME, DC.RELNAME AS NAME, DU.USENAME AS OWNER") { return viewReads(state: state) }
        if upper.hasPrefix("SELECT P.PRONAME AS FUNCTION_NAME, OIDVECTORTYPES(P.PROARGTYPES) AS ARGUMENT_TYPE, ARRAY_TO_STRING") {
            return functionSource(text, upper: upper, state: state)
        }
        if upper.hasPrefix("SELECT * FROM SVV_ALL_SCHEMAS WHERE SCHEMA_NAME ILIKE ") { return searchSchemas(text, upper: upper) }
        if upper.hasPrefix("SELECT * FROM SVV_ALL_TABLES WHERE TABLE_NAME ILIKE ") { return searchTables(text, upper: upper) }
        if upper.hasPrefix("SELECT * FROM SVV_ALL_TABLES WHERE DATABASE_NAME = ") { return allTables(text, upper: upper) }
        if upper.hasPrefix("SELECT * FROM SVV_ALL_COLUMNS WHERE DATABASE_NAME = ") { return allColumns(text, upper: upper) }
        if upper.hasPrefix("SELECT * FROM PG_GET_LATE_BINDING_VIEW_COLS() COLS(") { return lateBindingColumns(text, upper: upper, state: state) }
        return nil
    }

    // MARK: SHOW, across databases

    private static let databaseColumns: [(name: String, type: String)] = [
        ("database_name", "character varying"), ("database_owner", "integer"), ("database_type", "character varying"),
        ("database_acl", "character varying"), ("parameters", "character varying"), ("database_isolation_level", "character varying"),
    ]

    private static func showDatabases() -> [RelationalEvent] {
        rows(databaseColumns, databases.map { database in
            [database.name, ownerID(database.owner), database.type, nil, nil, "Snapshot Isolation"]
        })
    }

    /// SHOW DATABASES' answer as a result set: what the made-up session's own database list hands the explorer, as the
    /// client's session does after sending it (`RedshiftCatalogDatabaseHandoff`).
    static var shownDatabases: RelationalResult {
        var collector = RelationalResultCollector(clock: nil)
        for event in showDatabases() { collector.add(event) }
        return collector.finish().last(where: \.hasResultSet) ?? RelationalResult()
    }

    /// SHOW SCHEMAS' and SVV_ALL_SCHEMAS' columns.
    private static let schemaColumns: [(name: String, type: String)] = [
        ("database_name", "character varying"), ("schema_name", "character varying"), ("schema_owner", "integer"),
        ("schema_type", "character varying"), ("schema_acl", "character varying"), ("source_database", "character varying"),
        ("schema_option", "character varying"),
    ]

    private static func showSchemas(_ named: String) -> [RelationalEvent] {
        let name = nameParts(named).first ?? ""
        if let missing = missingDatabase(name) { return [.message(missing.serverMessage)] }
        return rows(schemaColumns, schemaRows(in: name).map(\.row))
    }

    /// A schema's SHOW SCHEMAS or SVV_ALL_SCHEMAS row, with its database and name.
    private typealias SchemaListing = (database: String, name: String, row: RelationalRow)

    /// A database's schemas as SHOW SCHEMAS and SVV_ALL_SCHEMAS give them, or every database's for nil: the seed's local
    /// and shared schemas, then the external schemas the run has now, each with the database it maps in its source and
    /// its options (IAM_ROLE, REGION…) as Redshift keeps them, a JSON object.
    private static func schemaRows(in database: String?) -> [SchemaListing] {
        let own = schemas.filter { schema in schema.type != "external" && (database.map { schema.database == $0 } ?? true) }.map { schema -> SchemaListing in
            (schema.database, schema.name, [schema.database, schema.name, ownerID(schema.owner), schema.type, nil, nil, nil])
        }
        let external = externalSchemas(in: database, sharing: sharingState).map { schema -> SchemaListing in
            (schema.database, schema.name, [schema.database, schema.name, ownerID(schema.owner), "external", nil, schema.sourceDatabase,
                                            optionsObject(schema.options)])
        }
        return own + external
    }

    private static let tableColumns: [(name: String, type: String)] = [
        ("database_name", "character varying"), ("schema_name", "character varying"), ("table_name", "character varying"),
        ("table_type", "character varying"), ("table_acl", "character varying"), ("remarks", "character varying"), ("owner", "character varying"),
        ("last_altered_time", "timestamp without time zone"), ("last_modified_time", "timestamp without time zone"),
        ("dist_style", "character varying"), ("table_subtype", "character varying"),
    ]

    /// SHOW TABLES FROM SCHEMA db.schema [LIKE 'pattern'], whose LIKE minds case. An external schema's tables are those
    /// of the data catalog database it maps, as the run has them, under the schema's owner.
    private static func showTables(_ named: String) -> [RelationalEvent] {
        let upper = upperCase(named)
        var scope = named
        var pattern: String?
        if let like = upper.range(of: " LIKE ") {
            scope = String(named[..<like.lowerBound])
            pattern = literalValue(String(named[like.upperBound...]))
        }
        let parts = nameParts(scope)
        guard parts.count == 2 else { return [.message(syntaxError("SHOW"))] }
        if let missing = missingDatabase(parts[0]) { return [.message(missing.serverMessage)] }
        let sharing = sharingState
        if let external = sharing.externalSchema(parts[1], in: parts[0]) {
            let found = sharing.tables(of: external).filter { table in pattern.map { likeMatches(table.name, $0, ignoringCase: false) } ?? true }
            return rows(tableColumns, found.sorted { $0.name < $1.name }.map { table in
                [external.database, external.name, table.name, "EXTERNAL TABLE", nil, nil, external.owner, "2026-03-01 09:00:00", "2026-03-04 16:45:00",
                 nil, nil]
            })
        }
        let found = localTables.filter { table in
            table.database == parts[0] && table.schema == parts[1] && (pattern.map { likeMatches(table.name, $0, ignoringCase: false) } ?? true)
        }
        return rows(tableColumns, found.map { table in
            let type: String = switch table.kind {
            case .table: "TABLE"
            case .externalTable: "EXTERNAL TABLE"
            default: "VIEW"
            }
            let subtype: String? = switch table.kind {
            case .table: "REGULAR TABLE"
            case .view: "REGULAR VIEW"
            case .lateBindingView: "LATE BINDING VIEW"
            case .materializedView: "MATERIALIZED VIEW"
            case .externalTable: nil
            }
            return [table.database, table.schema, table.name, type, nil, table.comment, table.owner, "2026-03-01 09:00:00", "2026-03-04 16:45:00",
                    table.isView ? nil : table.distStyle, subtype]
        })
    }

    /// SHOW COLUMNS FROM TABLE db.schema.table: each column's type in parts, its default (an identity column's
    /// generator), and its place in the keys and its encoding. An external table's columns are the data catalog's, its
    /// partition columns last, in no key and without an encoding.
    private static func showColumns(_ named: String) -> [RelationalEvent] {
        let columns: [(name: String, type: String)] = [
            ("database_name", "character varying"), ("schema_name", "character varying"), ("table_name", "character varying"),
            ("column_name", "character varying"), ("ordinal_position", "integer"), ("column_default", "character varying"),
            ("is_nullable", "character varying"), ("data_type", "character varying"), ("character_maximum_length", "integer"),
            ("numeric_precision", "integer"), ("numeric_scale", "integer"), ("remarks", "character varying"), ("sort_key_type", "character varying"),
            ("sort_key", "integer"), ("dist_key", "boolean"), ("encoding", "character varying"), ("collation", "character varying"),
        ]
        if let external = externalTable(threePart: named) {
            return rows(columns, externalColumnRows(external).map { $0 + [nil, "0", "false", nil, nil] })
        }
        guard let table = table(threePart: named) else { return [.message(missingRelation(named))] }
        let sortStyle = table.sortKeyStyle == "COMPOUND" || table.sortKeyStyle == "INTERLEAVED" ? table.sortKeyStyle : nil
        return rows(columns, table.columns.enumerated().map { index, column in
            let type = typeParts(column.type)
            return [table.database, table.schema, table.name, column.name, String(index + 1), columnDefault(column, index: index, table: table),
                    column.nullable ? "YES" : "NO", type.name, type.length.map(String.init), type.precision.map(String.init), type.scale.map(String.init),
                    column.comment, column.sortKey == 0 ? nil : sortStyle, String(column.sortKey), table.isView ? nil : (column.distKey ? "true" : "false"),
                    column.encoding.isEmpty ? nil : column.encoding, nil]
        })
    }

    /// A table's primary key, column by column; none for an external table.
    private static func showPrimaryKeys(_ named: String) -> [RelationalEvent] {
        let columns: [(name: String, type: String)] = [
            ("database_name", "character varying"), ("schema_name", "character varying"), ("table_name", "character varying"),
            ("pk_name", "character varying"), ("column_name", "character varying"), ("key_seq", "integer"),
        ]
        guard let table = table(threePart: named) else {
            return externalTable(threePart: named) == nil ? [.message(missingRelation(named))] : rows(columns, [])
        }
        let keys = table.constraints.filter { $0.kind == .primaryKey }
        return rows(columns, keys.flatMap { key in
            key.columns.enumerated().map { index, column in [table.database, table.schema, table.name, key.name, column, String(index + 1)] }
        })
    }

    /// A table's foreign keys, or (`exported`) those of other tables that point at it; none for an external table.
    private static func showForeignKeys(_ named: String, exported: Bool) -> [RelationalEvent] {
        let columns: [(name: String, type: String)] = [
            ("pk_database_name", "character varying"), ("pk_schema_name", "character varying"), ("pk_table_name", "character varying"),
            ("pk_column_name", "character varying"), ("fk_database_name", "character varying"), ("fk_schema_name", "character varying"),
            ("fk_table_name", "character varying"), ("fk_column_name", "character varying"), ("key_seq", "integer"), ("fk_name", "character varying"),
            ("pk_name", "character varying"), ("update_rule", "integer"), ("delete_rule", "integer"), ("deferrability", "integer"),
        ]
        guard let table = table(threePart: named) else {
            return externalTable(threePart: named) == nil ? [.message(missingRelation(named))] : rows(columns, [])
        }
        var found: [RelationalRow] = []
        for holder in localTables where holder.database == table.database {
            for key in holder.constraints where key.kind == .foreignKey {
                guard let reference = key.references.map(nameParts), reference.count == 2,
                      let parent = localTables.first(where: { $0.database == holder.database && $0.schema == reference[0] && $0.name == reference[1] }) else { continue }
                let isOwn = holder.ref == table.ref
                guard exported ? parent.ref == table.ref : isOwn else { continue }
                let parentKey = parent.constraints.first { $0.kind == .primaryKey }?.name
                for (index, column) in key.columns.enumerated() {
                    found.append([parent.database, parent.schema, parent.name, key.referencedColumns[safe: index], holder.database, holder.schema, holder.name,
                                  column, String(index + 1), key.name, parentKey, "3", "3", "7"])
                }
            }
        }
        return rows(columns, found)
    }

    private static func showRoutines(_ named: String, procedures: Bool) -> [RelationalEvent] {
        let parts = nameParts(named)
        guard parts.count == 2 else { return [.message(syntaxError("SHOW"))] }
        if let missing = missingDatabase(parts[0]) { return [.message(missing.serverMessage)] }
        let columns: [(name: String, type: String)] = [
            ("database_name", "character varying"), ("schema_name", "character varying"),
            (procedures ? "procedure_name" : "function_name", "character varying"), ("number_of_arguments", "integer"),
            ("argument_list", "character varying"), ("return_type", "character varying"), ("remarks", "character varying"),
        ]
        let found = routines.filter { $0.database == parts[0] && $0.schema == parts[1] && $0.isProcedure == procedures }
        return rows(columns, found.map { routine in
            let types = argumentTypes(routine)
            return [routine.database, routine.schema, routine.name, String(types.count), types.joined(separator: ", "), routine.returns, nil]
        })
    }

    /// SHOW PARAMETERS OF PROCEDURE (or FUNCTION) db.schema.name(types): a function's result as RETURN at position 0,
    /// then each argument with its name ("" for one declared without), its mode and its type in parts. The types after
    /// the name are the routine's input types, which tell an overloaded one apart.
    private static func showParameters(_ named: String, procedures: Bool) -> [RelationalEvent] {
        guard let open = named.firstIndex(of: "("), let close = named.lastIndex(of: ")") else { return [.message(syntaxError("SHOW"))] }
        let parts = nameParts(String(named[..<open]).trimmingCharacters(in: .whitespaces))
        guard parts.count == 3 else { return [.message(syntaxError("SHOW"))] }
        if let missing = missingDatabase(parts[0]) { return [.message(missing.serverMessage)] }
        func spelled(_ types: [String]) -> [String] { types.map { $0.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ") } }
        let wanted = spelled(RedshiftConsoleScripts.topLevelParts(of: String(named[named.index(after: open)..<close])))
        guard let routine = routines.first(where: { routine in
            routine.database == parts[0] && routine.schema == parts[1] && routine.name == parts[2] && routine.isProcedure == procedures
                && spelled(argumentTypes(routine)) == wanted
        }) else {
            return [.message(error("42883", "function \(parts[1]).\(parts[2])(\(wanted.joined(separator: ", "))) does not exist"))]
        }
        let columns: [(name: String, type: String)] = [
            ("database_name", "character varying"), ("schema_name", "character varying"),
            (procedures ? "procedure_name" : "function_name", "character varying"), ("parameter_name", "character varying"),
            ("ordinal_position", "integer"), ("parameter_type", "character varying"),
            ("data_type", "character varying"), ("character_maximum_length", "integer"), ("numeric_precision", "integer"), ("numeric_scale", "integer"),
            ("remarks", "character varying"),
        ]
        func row(_ name: String, _ position: Int, _ mode: String, _ type: String) -> RelationalRow {
            let parts = typeParts(type)
            return [routine.database, routine.schema, routine.name, name, String(position), mode, parts.name, parts.length.map(String.init),
                    parts.precision.map(String.init), parts.scale.map(String.init), nil]
        }
        let types = argumentTypes(routine)
        let declared = RedshiftConsoleScripts.topLevelParts(of: routine.arguments).map { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
        var found = routine.returns.map { [row("", 0, "RETURN", $0)] } ?? []
        for (index, type) in types.enumerated() {
            let words = index < declared.count ? declared[index] : []
            found.append(row(routine.isProcedure && words.count > 1 ? words[0] : "", index + 1, "IN", type))
        }
        return rows(columns, found)
    }

    // MARK: SHOW, in the connected database

    /// SHOW TABLE's CREATE TABLE, as Redshift writes it: each column's type, NOT NULL, DEFAULT, identity, ENCODE and
    /// DISTKEY, the keys, BACKUP NO, DISTSTYLE and a sort key of its own (never SORTKEY AUTO or ENCODE AUTO).
    private static func showTable(_ named: String, state: SampleRedshiftSessionState) -> [RelationalEvent] {
        guard let table = table(named: named, state: state), table.kind == .table else { return [.message(missingRelation(named))] }
        var lines = table.columns.map { column -> String in
            var line = "    " + column.name + " " + column.type
            if !column.nullable { line += " NOT NULL" }
            if let value = column.defaultValue { line += " DEFAULT " + value }
            if let identity = column.identity { line += " identity(" + identity.replacingOccurrences(of: " ", with: "") + ")" }
            if !column.encoding.isEmpty { line += " ENCODE " + column.encoding }
            if column.distKey { line += " distkey" }
            return line
        }
        for key in table.constraints {
            var line = "    " + key.kind.rawValue + " (" + key.columns.joined(separator: ", ") + ")"
            if let reference = key.references { line += " REFERENCES " + reference + "(" + key.referencedColumns.joined(separator: ", ") + ")" }
            lines.append(line)
        }
        var statement = "CREATE TABLE " + table.schema + "." + table.name + " (\n" + lines.joined(separator: ",\n") + "\n)"
        if !table.backup { statement += "\nBACKUP NO" }
        let style = (table.distStyle ?? "AUTO").uppercased()
        statement += "\nDISTSTYLE " + (style.hasPrefix("KEY") ? "KEY" : style.hasPrefix("AUTO") ? "AUTO" : style)
        let sorted = table.columns.filter { $0.sortKey > 0 }.sorted { $0.sortKey < $1.sortKey }.map(\.name)
        if !sorted.isEmpty, table.sortKeyStyle != "AUTO" {
            statement += "\n" + (table.sortKeyStyle == "INTERLEAVED" ? "INTERLEAVED " : "") + "SORTKEY ( " + sorted.joined(separator: ", ") + " )"
        }
        return rows([("Show Table DDL statement", "character varying")], [[statement + ";"]])
    }

    /// SHOW VIEW: a regular view's query, a late-binding or materialized view's CREATE.
    private static func showView(_ named: String, state: SampleRedshiftSessionState) -> [RelationalEvent] {
        guard let table = table(named: named, state: state), table.isView, let text = table.viewText else { return [.message(missingRelation(named))] }
        return rows([("Show View DDL statement", "character varying")], [[text.trimmingCharacters(in: .whitespaces)]])
    }

    /// SHOW PROCEDURE schema.name(argument types).
    private static func showProcedure(_ named: String, state: SampleRedshiftSessionState) -> [RelationalEvent] {
        let name = named.prefix { $0 != "(" }
        let parts = nameParts(String(name))
        let schema = parts.count > 1 ? parts[0] : (currentSchema(state) ?? "public")
        guard let routine = routines.first(where: { $0.database == state.database && $0.schema == schema && $0.name == parts.last && $0.isProcedure }) else {
            return [.message(error("42883", "function \(String(name))() does not exist"))]
        }
        let text = "CREATE OR REPLACE PROCEDURE " + routine.schema + "." + routine.name + "(" + routine.arguments + ")\n LANGUAGE " + routine.language
            + "\nAS $$" + routine.body + "$$"
        return rows([("Stored Procedure Definition", "character varying")], [[text]])
    }

    // MARK: System views and pg_catalog, in the connected database

    private static func materializedViewInfo(_ text: String, upper: String, state: SampleRedshiftSessionState) -> [RelationalEvent] {
        let columns: [(name: String, type: String)] = [
            ("database_name", "character(128)"), ("schema_name", "character(128)"), ("user_name", "character(128)"), ("name", "character(128)"),
            ("is_stale", "character(1)"), ("state", "integer"), ("autorewrite", "character(1)"), ("autorefresh", "character(1)"),
        ]
        let schema = literal("SCHEMA_NAME = ", text, upper)
        let name = literal(" NAME = ", text, upper)
        let found = tables.filter { table in
            table.kind == .materializedView && table.database == state.database && (schema.map { table.schema == $0 } ?? true)
                && (name.map { table.name == $0 } ?? true)
        }
        // SVV_MV_INFO's names are char(128), padded with spaces.
        func padded(_ text: String) -> String { text.padding(toLength: max(text.count, 16), withPad: " ", startingAt: 0) }
        return rows(columns, found.map { [padded($0.database), padded($0.schema), padded($0.owner), padded($0.name), "f", "1", "t", "f"] })
    }

    /// SVV_TABLE_INFO's row for a table with rows: its distribution as Redshift shows it, its first sort key column
    /// (AUTO(SORTKEY) for an AUTO key), whether its columns are encoded, its rows and its size in 1 MB blocks.
    private static func tableInfo(_ text: String, upper: String, state: SampleRedshiftSessionState) -> [RelationalEvent] {
        let columns: [(name: String, type: String)] = [
            ("diststyle", "character varying"), ("sortkey1", "character(128)"), ("sortkey_num", "integer"), ("encoded", "text"), ("tbl_rows", "numeric(38,0)"),
            ("size", "bigint"),
        ]
        guard let schema = literal("\"SCHEMA\" = ", text, upper), let name = literal("\"TABLE\" = ", text, upper),
              let table = tables.first(where: { $0.database == state.database && $0.schema == schema && $0.name == name }), table.kind == .table,
              !table.rows.isEmpty else { return rows(columns, []) }
        let sorted = table.columns.filter { $0.sortKey > 0 }.sorted { $0.sortKey < $1.sortKey }
        let first = table.sortKeyStyle == "AUTO" ? "AUTO(SORTKEY)" : sorted.first?.name
        let encoded = table.columns.contains { !$0.encoding.isEmpty && $0.encoding != "raw" } ? "Y" : "N"
        return rows(columns, [[table.distStyle, first, String(sorted.count), encoded, String(table.rows.count), "5"]])
    }

    private static func catalogConstraints(_ text: String, upper: String, state: SampleRedshiftSessionState) -> [RelationalEvent] {
        let found = table(literal("N.NSPNAME = ", text, upper), literal("C.RELNAME = ", text, upper), state: state)
        let keys = (found?.constraints ?? []).sorted { $0.name < $1.name }
        return rows([("constraint_name", "name"), ("constraint_type", "char"), ("definition", "text")], keys.map { key in
            let type = switch key.kind {
            case .primaryKey: "p"
            case .unique: "u"
            case .foreignKey: "f"
            }
            var definition = key.kind.rawValue + " (" + key.columns.joined(separator: ", ") + ")"
            if let reference = key.references { definition += " REFERENCES " + reference + "(" + key.referencedColumns.joined(separator: ", ") + ")" }
            return [key.name, type, definition]
        })
    }

    /// `pg_depend`'s view reads: each regular or materialized view reads the tables its text names. A late-binding view
    /// records none, and nothing records reading an external table, which only a late-binding view may read.
    private static func viewReads(state: SampleRedshiftSessionState) -> [RelationalEvent] {
        let columns: [(name: String, type: String)] = [("schema_name", "name"), ("name", "name"), ("owner", "name"), ("ref_schema", "name"), ("ref_name", "name")]
        var found: [RelationalRow] = []
        let local = localTables
        for view in local where view.database == state.database && (view.kind == .view || view.kind == .materializedView) {
            let words = Set((view.viewText ?? "").lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "_" }.map(String.init))
            for table in local where table.database == state.database && table.ref != view.ref && words.contains(table.name) {
                found.append([view.schema, view.name, view.owner, table.schema, table.name])
            }
        }
        return rows(columns, found)
    }

    private static func functionSource(_ text: String, upper: String, state: SampleRedshiftSessionState) -> [RelationalEvent] {
        let schema = literal("N.NSPNAME = ", text, upper)
        let name = literal("P.PRONAME = ", text, upper)
        let found = routines.filter { $0.database == state.database && $0.schema == schema && $0.name == name && !$0.isProcedure }
        let columns: [(name: String, type: String)] = [
            ("function_name", "name"), ("argument_type", "text"), ("argument_names", "text"), ("result_type", "text"), ("volatility", "char"),
            ("language", "name"), ("source", "text"),
        ]
        return rows(columns, found.map { routine in
            [routine.name, argumentTypes(routine).joined(separator: ", "), nil, routine.returns, String(routine.volatility.lowercased().prefix(1)),
             routine.language, routine.body]
        })
    }

    private static func lateBindingColumns(_ text: String, upper: String, state: SampleRedshiftSessionState) -> [RelationalEvent] {
        let found = table(literal("VIEW_SCHEMA = ", text, upper), literal("VIEW_NAME = ", text, upper), state: state)
        let columns: [(name: String, type: String)] = [("view_schema", "name"), ("view_name", "name"), ("col_name", "name"), ("col_type", "character varying"),
                                                       ("col_num", "integer")]
        guard let found, found.kind == .lateBindingView else { return rows(columns, []) }
        return rows(columns, found.columns.enumerated().map { index, column in [found.schema, found.name, column.name, column.type, String(index + 1)] })
    }

    // MARK: Find in Explorer, across databases

    private static func searchSchemas(_ text: String, upper: String) -> [RelationalEvent] {
        let pattern = literal("SCHEMA_NAME ILIKE ", text, upper) ?? ""
        let limit = number(after: " LIMIT ", in: upper) ?? Int.max
        let found = schemaRows(in: nil).filter { likeMatches($0.name, pattern, ignoringCase: true) }
            .sorted { ($0.database, $0.name) < ($1.database, $1.name) }.prefix(limit)
        return rows(schemaColumns, found.map(\.row))
    }

    private static func searchTables(_ text: String, upper: String) -> [RelationalEvent] {
        let pattern = literal("TABLE_NAME ILIKE ", text, upper) ?? ""
        let limit = number(after: " LIMIT ", in: upper) ?? Int.max
        let found = allTablesRows(in: nil).filter { likeMatches($0.name, pattern, ignoringCase: true) }
            .sorted { ($0.database, $0.schema, $0.name) < ($1.database, $1.schema, $1.name) }.prefix(limit)
        return rows(allTablesColumns, found.map(\.row))
    }

    // MARK: SVV_ALL_TABLES and SVV_ALL_COLUMNS, across databases

    private static let allTablesColumns: [(name: String, type: String)] = [
        ("database_name", "character varying"), ("schema_name", "character varying"), ("table_name", "character varying"),
        ("table_type", "character varying"), ("table_acl", "character varying"), ("remarks", "character varying"),
    ]

    /// A table's or view's SVV_ALL_TABLES row, with its database, schema and name.
    private typealias TableListing = (database: String, schema: String, name: String, row: RelationalRow)

    /// The SVV_ALL_TABLES rows of a database's tables and views, or every database's for nil: the seed's local and
    /// shared ones, which don't tell late-binding and materialized views from others, then the external tables the
    /// run has now.
    private static func allTablesRows(in database: String?) -> [TableListing] {
        let own = localTables.filter { table in database.map { table.database == $0 } ?? true }.map { table -> TableListing in
            (table.database, table.schema, table.name, [table.database, table.schema, table.name, table.isView ? "VIEW" : "TABLE", nil, table.comment])
        }
        let external = externalTables(in: database, sharing: sharingState).map { found -> TableListing in
            (found.schema.database, found.schema.name, found.table.name,
             [found.schema.database, found.schema.name, found.table.name, "EXTERNAL TABLE", nil, nil])
        }
        return own + external
    }

    /// SVV_ALL_TABLES' rows for a database, or for one schema or one table of it, by schema and name.
    private static func allTables(_ text: String, upper: String) -> [RelationalEvent] {
        guard let database = literal("DATABASE_NAME = ", text, upper) else { return rows(allTablesColumns, []) }
        let schema = literal("SCHEMA_NAME = ", text, upper)
        let name = literal("TABLE_NAME = ", text, upper)
        let found = allTablesRows(in: database).filter { table in (schema.map { table.schema == $0 } ?? true) && (name.map { table.name == $0 } ?? true) }
        return rows(allTablesColumns, found.sorted { ($0.schema, $0.name) < ($1.schema, $1.name) }.map(\.row))
    }

    /// SVV_ALL_COLUMNS' rows for a schema's tables and views, by table and position: what SHOW COLUMNS says, without the
    /// keys and encodings. An external schema's are its external tables' columns as the run has them.
    private static func allColumns(_ text: String, upper: String) -> [RelationalEvent] {
        let database = literal("DATABASE_NAME = ", text, upper)
        let schema = literal("SCHEMA_NAME = ", text, upper)
        let columns: [(name: String, type: String)] = [
            ("database_name", "character varying"), ("schema_name", "character varying"), ("table_name", "character varying"),
            ("column_name", "character varying"), ("ordinal_position", "integer"), ("column_default", "character varying"),
            ("is_nullable", "character varying"), ("data_type", "character varying"), ("character_maximum_length", "integer"),
            ("numeric_precision", "integer"), ("numeric_scale", "integer"), ("remarks", "character varying"),
        ]
        guard let database, let schema else { return rows(columns, []) }
        let sharing = sharingState
        if let external = sharing.externalSchema(schema, in: database) {
            let found = sharing.tables(of: external).sorted { $0.name < $1.name }
            return rows(columns, found.flatMap { externalColumnRows((external, $0)) })
        }
        let found = localTables.filter { $0.database == database && $0.schema == schema }.sorted { $0.name < $1.name }
        return rows(columns, found.flatMap { table in
            table.columns.enumerated().map { index, column -> RelationalRow in
                let type = typeParts(column.type)
                return [table.database, table.schema, table.name, column.name, String(index + 1), columnDefault(column, index: index, table: table),
                        column.nullable ? "YES" : "NO", type.name, type.length.map(String.init), type.precision.map(String.init),
                        type.scale.map(String.init), column.comment]
            }
        })
    }

    // MARK: External schemas and tables, as the run has them

    /// An external table, with the external schema it's listed under.
    private typealias ExternalTable = (schema: SharingExternalSchema, table: SharingExternalTable)

    /// The external schemas of a database, or of every database for nil, as the run has them now.
    private static func externalSchemas(in database: String?, sharing: SharingState) -> [SharingExternalSchema] {
        sharing.schemas.filter { schema in database.map { schema.database == $0 } ?? true }
    }

    /// The external tables of a database's external schemas, or every database's for nil, as the run has them now: each
    /// schema lists the tables of the data catalog database it maps, so two schemas on one catalog database list the same
    /// tables.
    private static func externalTables(in database: String?, sharing: SharingState) -> [ExternalTable] {
        externalSchemas(in: database, sharing: sharing).flatMap { schema in sharing.tables(of: schema).map { (schema, $0) } }
    }

    /// The external table `db.schema.table` names, as the run has it; nil when its schema isn't an external one or the
    /// table isn't there.
    private static func externalTable(threePart written: String) -> ExternalTable? {
        let parts = nameParts(written)
        let sharing = sharingState
        guard parts.count == 3, let schema = sharing.externalSchema(parts[1], in: parts[0]),
              let table = sharing.tables(of: schema).first(where: { $0.name == parts[2] }) else { return nil }
        return (schema, table)
    }

    /// An external table's SVV_ALL_COLUMNS rows: the data catalog's columns, then its partition columns, each with its
    /// type in Redshift's words, and nullable, as the data catalog doesn't say otherwise. SHOW COLUMNS adds its
    /// keys and encoding to each.
    private static func externalColumnRows(_ found: ExternalTable) -> [RelationalRow] {
        (found.table.columns + found.table.partitionKeys).enumerated().map { index, column -> RelationalRow in
            let type = typeParts(redshiftType(catalog: column.type))
            return [found.schema.database, found.schema.name, found.table.name, column.name, String(index + 1), nil, "YES", type.name,
                    type.length.map(String.init), type.precision.map(String.init), type.scale.map(String.init), nil]
        }
    }

    /// A data catalog type in Redshift's words, as SHOW COLUMNS and SVV_ALL_COLUMNS give an external table's: `int` is
    /// `integer`, `varchar(200)` `character varying(200)`, `decimal(10,2)` `numeric(10,2)`, `double` `double precision`,
    /// `timestamp` `timestamp without time zone`; others as the data catalog writes them.
    private static func redshiftType(catalog type: String) -> String {
        let text = type.trimmingCharacters(in: .whitespaces)
        let open = text.firstIndex(of: "(") ?? text.endIndex
        let base = text[..<open].lowercased().trimmingCharacters(in: .whitespaces)
        let names = ["int": "integer", "tinyint": "smallint", "double": "double precision", "float": "real", "decimal": "numeric",
                     "varchar": "character varying", "char": "character", "string": "character varying", "timestamp": "timestamp without time zone"]
        return (names[base] ?? base) + text[open...].filter { !$0.isWhitespace }
    }

    /// An external schema's options as Redshift keeps them: a JSON object, its keys in order; nil when it has none.
    private static func optionsObject(_ options: [String: String]) -> String? {
        guard !options.isEmpty, let data = try? JSONSerialization.data(withJSONObject: options, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Reading the statements

    /// The string literal after `key` (upper case) in the statement, its quotes taken off and doubled ones made single;
    /// nil when there's none.
    static func literal(_ key: String, _ text: String, _ upper: String) -> String? {
        guard let range = keywordRange(key, in: upper) else { return nil }
        return literalValue(String(text[range.upperBound...]))
    }

    /// The value of the string literal text starts with: `'it''s'` is `it's`, and `\\` one backslash.
    static func literalValue(_ text: String) -> String? {
        var characters = text.drop { $0 == " " }
        guard characters.first == "'" else { return nil }
        characters = characters.dropFirst()
        var value = ""
        while let character = characters.first {
            characters = characters.dropFirst()
            if character == "'" {
                guard characters.first == "'" else { return value }
                characters = characters.dropFirst()
            } else if character == "\\", characters.first == "\\" {
                characters = characters.dropFirst()
            }
            value.append(character)
        }
        return nil
    }

    /// Whether a name matches a LIKE pattern: `%` any run, `_` any one character, `\` the character after it.
    static func likeMatches(_ name: String, _ pattern: String, ignoringCase: Bool) -> Bool {
        let name = Array(ignoringCase ? name.lowercased() : name)
        var tokens: [Character?] = []
        var escaped = false
        for character in ignoringCase ? pattern.lowercased() : pattern {
            if escaped {
                tokens.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else {
                tokens.append(character == "%" ? nil : character == "_" ? "\u{0}" : character)
            }
        }
        func match(_ n: Int, _ t: Int) -> Bool {
            if t == tokens.count { return n == name.count }
            guard let token = tokens[t] else { return (n...name.count).contains { match($0, t + 1) } }
            guard n < name.count, token == "\u{0}" || token == name[n] else { return false }
            return match(n + 1, t + 1)
        }
        return match(0, 0)
    }

    /// The seed's tables and views, without its external tables: those are the Sharing area's, as the run has them.
    private static var localTables: [Table] { tables.filter { $0.kind != .externalTable } }

    /// A made-up table or view named `db.schema.table`; nil for an external table.
    private static func table(threePart written: String) -> Table? {
        let parts = nameParts(written)
        guard parts.count == 3 else { return nil }
        return localTables.first { $0.database == parts[0] && $0.schema == parts[1] && $0.name == parts[2] }
    }

    /// A made-up table or view of the connected database.
    private static func table(_ schema: String?, _ name: String?, state: SampleRedshiftSessionState) -> Table? {
        localTables.first { $0.database == state.database && $0.schema == schema && $0.name == name }
    }

    private static func missingRelation(_ written: String) -> RelationalMessage {
        error("42P01", "relation \"\(relationName(written))\" does not exist")
    }

    /// A user's `usesysid`, as SHOW names owners.
    private static func ownerID(_ name: String) -> String {
        users.first { $0.name == name }.map { String($0.id) } ?? "1"
    }

    /// A type's name apart from its length, precision and scale, as SHOW COLUMNS gives them.
    private static func typeParts(_ type: String) -> (name: String, length: Int?, precision: Int?, scale: Int?) {
        guard let open = type.firstIndex(of: "("), let close = type.lastIndex(of: ")") else { return (type, nil, nil, nil) }
        let name = String(type[..<open]).trimmingCharacters(in: .whitespaces)
        let numbers = type[type.index(after: open)..<close].split(separator: ",").map { Int($0.trimmingCharacters(in: .whitespaces)) }
        if name == "numeric" || name == "decimal" { return (name, nil, numbers.first ?? nil, numbers.count > 1 ? numbers[1] : nil) }
        return (name, numbers.first ?? nil, nil, nil)
    }

    /// A made-up table's OID: 108101 onward in the order of `tables`, so dev's public.customers, orders and events are
    /// 108101, 108102 and 108103, the OIDs the Operations area's made-up SVV_TRANSACTIONS and STV_LOCKS name.
    static func tableOID(_ table: Table) -> Int {
        108_101 + (tables.firstIndex { $0.ref == table.ref } ?? 0)
    }

    /// A column's default as SHOW COLUMNS gives it: an identity column's generator, `"identity"(oid, n, 'seed,step'::text)`.
    private static func columnDefault(_ column: Column, index: Int, table: Table) -> String? {
        guard let identity = column.identity else { return column.defaultValue }
        let oid = tableOID(table)
        return "\"identity\"(\(oid), \(index), '" + identity.replacingOccurrences(of: " ", with: "") + "'::text)"
    }

    /// A routine's argument types, without the names a procedure's have.
    private static func argumentTypes(_ routine: Routine) -> [String] {
        routine.arguments.split(separator: ",").map { argument in
            let words = argument.split(whereSeparator: \.isWhitespace).map(String.init)
            return routine.isProcedure && words.count > 1 ? words.dropFirst().joined(separator: " ") : words.joined(separator: " ")
        }.filter { !$0.isEmpty }
    }
}

nonisolated private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

/// The made-up session hands the catalog what its database list read, as the client's session does.
extension SampleRedshiftSession: RedshiftCatalogHandoffProviding {}
#endif
