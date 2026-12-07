import Foundation

extension RedshiftCatalogReader {
    /// Everything Redshift says about one table or view, for its structure and for rebuilding it:
    /// - from the session's own database, across databases: SHOW TABLES (kind, owner, comment, distribution style),
    ///   SHOW COLUMNS (types, defaults, identity, encodings, distribution and sort keys) and, for a table, SHOW
    ///   CONSTRAINTS' primary keys, foreign keys and the foreign keys that point at it;
    /// - on a connection to the object's database: SHOW TABLE for a table (identity with its seed and step, BACKUP,
    ///   ENCODE AUTO, SORTKEY AUTO, UNIQUE keys, whose names come from `pg_constraint`), SHOW VIEW for a view,
    ///   `pg_get_viewdef` and SVV_MV_INFO for a materialized view, SHOW EXTERNAL TABLE for an external table;
    /// - with `includingTableInfo`, for a table, SVV_TABLE_INFO (rows, size, the distribution Redshift chose for AUTO,
    ///   and whether the sort key and encodings are AUTO): only superusers read all of it, it has no row for an empty
    ///   table, and it reads the compute nodes, which a Serverless workgroup bills. `details(of:)` asks for it.
    ///
    /// A read Redshift refuses is left out with a note. One that isn't there throws.
    public static func tableFacts(of ref: RelationalObjectRef, origin: RedshiftObjectOrigin = .local, includingTableInfo: Bool = false,
                                  session: any RelationalSession) async throws -> RedshiftTableFacts {
        let sql = RedshiftCatalogSQL(session: session)
        let found = try await onSessionDatabase(session) { connection in
            try await lookUp(ref, origin: origin, sql: sql, on: connection)
        }
        let columnRead = try await columnRows(of: ref, sql: sql, session: session)
        var columns = columnRead.rows.enumerated().map { RedshiftCatalogRows.column($1, index: $0) }
        guard found.object != nil || !columns.isEmpty else { throw RedshiftCatalogError.missing(ref) }
        var object = found.object ?? RedshiftCatalogObject(object: RelationalObject(ref: ref, kind: .table), kind: .table, origin: origin)
        var kind = object.kind
        let isTable = kind == .table || kind == .temporaryTable
        var notes = found.notices.map(RedshiftCatalogQueries.sentence) + columnRead.notes

        let keys = isTable ? try await keyRows(of: ref, sql: sql, session: session) : KeyRows()
        notes += keys.notes
        let own = await ownFacts(of: ref, kind: kind, mayBeMaterialized: kind == .view && !found.knowsSubtype,
                                 needsCatalogKeys: keys.primary == nil || keys.foreign == nil, includingTableInfo: includingTableInfo && isTable,
                                 needsColumns: columns.isEmpty && kind.isView, sql: sql, session: session)
        notes += own.notes
        if let materialized = own.kind {
            // A view that a read without SHOW TABLES' subtype found is materialized when SVV_MV_INFO lists it.
            kind = materialized
            object.kind = materialized
            object.object.kind = materialized.relationalKind
        }
        if columns.isEmpty, let viewColumns = own.lateBindingColumns { columns = viewColumns }

        // SHOW TABLE states identity with its seed and step, encodings, keys and collations: it fills in what the
        // column reads leave out, and its identity wins over the generator Redshift keeps as a default.
        let stated = isTable ? own.text.flatMap(RedshiftShowTableText.init) : nil
        if let stated {
            for index in columns.indices {
                guard let column = stated.column(columns[index].name) else { continue }
                if column.identity != .none {
                    columns[index].column.identity = column.identity
                    columns[index].column.identitySeed = column.identitySeed ?? columns[index].column.identitySeed
                    columns[index].column.identityIncrement = column.identityIncrement ?? columns[index].column.identityIncrement
                    if let text = columns[index].column.defaultExpression, RedshiftCatalogRows.identity(fromDefault: text) != nil {
                        columns[index].column.defaultExpression = nil
                    }
                }
                if columns[index].column.collation == nil, let collation = column.collation, collation.lowercased() != "default" {
                    columns[index].column.collation = collation
                }
                if columns[index].encoding == nil { columns[index].encoding = column.encoding?.lowercased() }
                if !columnRead.isShown { columns[index].isDistributionKey = column.isDistributionKey }
            }
        }
        let info = own.tableInfo

        var distribution: RedshiftCatalogDistribution?
        var sortKey: RedshiftCatalogSortKey?
        var encodesAutomatically: Bool?
        if isTable {
            distribution = object.distribution ?? stated?.distribution ?? info?.text("diststyle").flatMap(RedshiftCatalogDistribution.init)
            if distribution?.style == .auto, distribution?.effectiveStyle == nil,
               let effective = info?.text("diststyle").flatMap(RedshiftCatalogDistribution.init), effective.style == .auto {
                distribution = effective
            }
            let keyColumn = columns.first(where: \.isDistributionKey)?.name ?? stated?.distribution?.key
            if var known = distribution, known.key == nil, known.style == .key || known.effectiveStyle == .key {
                known.key = keyColumn
                distribution = known
            }
            if distribution == nil, let keyColumn { distribution = RedshiftCatalogDistribution(style: .key, key: keyColumn) }

            sortKey = Self.sortKey(shown: columnRead.isShown ? RedshiftCatalogRows.sortKey(columns, rows: columnRead.rows) : nil, stated: stated?.sortKey,
                                   info: info)

            encodesAutomatically = stated?.encodesAutomatically
            if let encoded = info?.text("encoded") { encodesAutomatically = encoded.uppercased().contains("AUTO") }
        }
        for index in columns.indices {
            columns[index].isDistributionKey = distribution?.key.map { ScalarName.same($0, columns[index].name) } ?? columns[index].isDistributionKey
            columns[index].sortKeyPosition = sortKey?.position(of: columns[index].name)
        }

        let constraints = isTable ? Self.constraints(ref: ref, keys: keys, catalog: own.constraintRows, stated: stated, sql: sql) : []
        let primary = Set(constraints.first { $0.kind == .primaryKey }?.columns.map(ScalarName.init) ?? [])
        for index in columns.indices {
            if primary.contains(ScalarName(columns[index].name)) { columns[index].column.isPrimaryKey = true }
            if let key = constraints.first(where: { $0.kind == .foreignKey && $0.columns.count == 1 && ScalarName.same($0.columns[0], columns[index].name) }) {
                columns[index].column.references = key.foreignKey
            }
        }

        var definition: String?
        var viewDefinition: String?
        if let text = own.text {
            switch kind {
            case .table, .temporaryTable, .externalTable:
                definition = RedshiftDefinitions.statement(text)
            case .view, .lateBindingView, .materializedView:
                viewDefinition = text.trimmingCharacters(in: .whitespacesAndNewlines)
                definition = RedshiftDefinitions.viewStatement(text, ref: ref, kind: kind, autoRefresh: own.materializedView?.autoRefresh ?? false, sql: sql)
            }
        }
        var rows: Int64?
        var size: Int64?
        if let info {
            rows = info.text("tbl_rows").flatMap { Int64($0) }
            // SVV_TABLE_INFO gives the size in 1 MB blocks.
            size = info.text("size").flatMap { Int64($0) }.map { $0 * 1_048_576 }
        }
        return RedshiftTableFacts(object: object, columns: columns, distribution: distribution, sortKey: sortKey,
                                  encodesAutomatically: encodesAutomatically, isBackedUp: stated.map { $0.isBackedUp ?? true }, constraints: constraints,
                                  referencedBy: keys.exported.map(RedshiftCatalogRows.references) ?? [], viewDefinition: viewDefinition,
                                  definition: definition, materializedView: own.materializedView, rowCount: rows, size: size, notes: notes)
    }

    /// A table's sort key from what was read: the columns SHOW COLUMNS puts in it (or SHOW TABLE's text, without
    /// SHOW COLUMNS), AUTO when SHOW TABLE or SVV_TABLE_INFO's `sortkey1` says so, and NONE when SVV_TABLE_INFO has a
    /// row with no sort key. Nil when none of them tells: a table without sort key columns has SORTKEY AUTO with none
    /// picked yet, or none at all.
    static func sortKey(shown: RedshiftCatalogSortKey?, stated: RedshiftCatalogSortKey?, info: RedshiftCatalogRow?) -> RedshiftCatalogSortKey? {
        let keyed = shown ?? stated
        let first = info?.text("sortkey1") ?? ""
        if stated?.style == .auto || first.uppercased().hasPrefix("AUTO(SORTKEY") {
            return RedshiftCatalogSortKey(style: .auto, columns: keyed?.columns ?? [])
        }
        if let keyed, keyed.style != .none { return keyed }
        if stated?.style == RedshiftCatalogSortKey.Style.none { return RedshiftCatalogSortKey.none }
        if info != nil, first.isEmpty, (info?.int("sortkey_num") ?? 0) == 0 { return RedshiftCatalogSortKey.none }
        return nil
    }

    // MARK: Keys

    /// SHOW CONSTRAINTS' rows for a table; nil for each Redshift refuses.
    struct KeyRows: Sendable {
        var primary: [RedshiftCatalogRow]?
        var foreign: [RedshiftCatalogRow]?
        var exported: [RedshiftCatalogRow]?
        var notes: [String] = []
    }

    /// A table's keys for the explorer's Keys folder: primary and foreign keys from SHOW CONSTRAINTS on the session's
    /// own database, and UNIQUE keys, which SHOW leaves out, from `pg_constraint` on a connection to the table's
    /// database. None is enforced. A database that takes no connections leaves its UNIQUE keys out with a note.
    public static func keys(of ref: RelationalObjectRef, session: any RelationalSession) async throws -> RedshiftCatalogListing<RelationalConstraint> {
        let sql = RedshiftCatalogSQL(session: session)
        let keys = try await keyRows(of: ref, exported: false, sql: sql, session: session)
        var notes = keys.notes
        var catalog: [RedshiftCatalogRow]?
        do {
            catalog = try await session.withConnection(to: ref.database) { connection in
                try await RedshiftCatalogQueries.optionalRows(RedshiftCatalogStatements.catalogConstraints(schema: ref.schema, table: ref.name, sql: sql),
                                                              on: connection)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            notes.append("Database “\(ref.database)” couldn’t be read for “\(ref.name)”’s unique keys: " + error.localizedDescription)
        }
        return RedshiftCatalogListing(items: constraints(ref: ref, keys: keys, catalog: catalog, stated: nil, sql: sql), notes: notes)
    }

    /// A table's primary keys, foreign keys and (with `exported`) the foreign keys pointing at it, from SHOW CONSTRAINTS
    /// on the session's own database (it reads across databases).
    static func keyRows(of ref: RelationalObjectRef, exported: Bool = true, sql: RedshiftCatalogSQL, session: any RelationalSession) async throws -> KeyRows {
        let table = " FROM TABLE " + sql.threePart(ref)
        return try await onSessionDatabase(session) { connection in
            var keys = KeyRows()
            var commands = [("SHOW CONSTRAINTS PRIMARY KEYS", \KeyRows.primary), ("SHOW CONSTRAINTS FOREIGN KEYS", \KeyRows.foreign)]
            if exported { commands.append(("SHOW CONSTRAINTS FOREIGN KEYS EXPORTED", \KeyRows.exported)) }
            for (command, path) in commands {
                do {
                    let answer = try await RedshiftCatalogQueries.answer(command + table, on: connection)
                    keys[keyPath: path] = answer.rows
                    keys.notes += answer.notices.map(RedshiftCatalogQueries.sentence)
                } catch let error as RelationalStatementError where RedshiftCatalogQueries.isRefusal(error) {
                    keys[keyPath: path] = nil
                }
            }
            return keys
        }
    }

    /// The table's keys: primary and foreign keys from SHOW CONSTRAINTS, UNIQUE keys (which it leaves out) from
    /// `pg_constraint`, and what either couldn't give from SHOW TABLE's text, named as Redshift names keys it isn't
    /// told a name for (`table_pkey`, `table_column_key`, `table_column_fkey`). None is enforced.
    static func constraints(ref: RelationalObjectRef, keys: KeyRows, catalog: [RedshiftCatalogRow]?, stated: RedshiftShowTableText?,
                            sql: RedshiftCatalogSQL) -> [RelationalConstraint] {
        let fromCatalog: [RelationalConstraint]? = catalog.map { rows in
            rows.compactMap { row in
                row.text("definition").flatMap(RedshiftShowTableText.constraint(definition:)).map {
                    relational($0, name: row.name("constraint_name"), ref: ref, sql: sql)
                }
            }
        }
        let fromText = (stated?.constraints ?? []).map { relational($0, name: $0.name ?? defaultName($0, table: ref.name), ref: ref, sql: sql) }
        func pick(_ kind: RelationalConstraint.Kind, shown: [RelationalConstraint]?) -> [RelationalConstraint] {
            if let shown { return shown }
            if let fromCatalog { return fromCatalog.filter { $0.kind == kind } }
            return fromText.filter { $0.kind == kind }
        }
        let primary = pick(.primaryKey, shown: keys.primary.map { RedshiftCatalogRows.primaryKey($0, sql: sql).map { [$0] } ?? [] })
        let unique = pick(.unique, shown: nil)
        let foreign = pick(.foreignKey, shown: keys.foreign.map { RedshiftCatalogRows.foreignKeys($0, sql: sql) })
        return primary + unique + foreign
    }

    /// A constraint SHOW TABLE or `pg_constraint` wrote, in the shared model: not enforced, its foreign key's table in
    /// the table's database (and schema, when the text doesn't name one).
    private static func relational(_ constraint: RedshiftShowTableText.Constraint, name: String, ref: RelationalObjectRef,
                                   sql: RedshiftCatalogSQL) -> RelationalConstraint {
        var target: RelationalForeignKeyTarget?
        var definition = constraint.definition
        if constraint.kind == .foreignKey, let table = constraint.referencedTable.last {
            let schema = constraint.referencedTable.count > 1 ? constraint.referencedTable[constraint.referencedTable.count - 2] : ref.schema
            target = RelationalForeignKeyTarget(table: RelationalObjectRef(database: ref.database, schema: schema, name: table),
                                                columns: constraint.referencedColumns)
        }
        if definition.isEmpty {
            let columns = "(" + constraint.columns.map(sql.name).joined(separator: ", ") + ")"
            switch constraint.kind {
            case .primaryKey: definition = "PRIMARY KEY " + columns
            case .unique: definition = "UNIQUE " + columns
            default:
                definition = "FOREIGN KEY " + columns + (target.map { " REFERENCES " + sql.qualified($0.table) + "(" + $0.columns.map(sql.name)
                    .joined(separator: ", ") + ")" } ?? "")
            }
        }
        return RelationalConstraint(name: name, kind: constraint.kind, columns: constraint.columns, definition: definition, foreignKey: target,
                                    isTrusted: false)
    }

    /// The name Redshift gives a key made without one, as PostgreSQL 8 named them.
    private static func defaultName(_ constraint: RedshiftShowTableText.Constraint, table: String) -> String {
        switch constraint.kind {
        case .primaryKey: table + "_pkey"
        case .unique: table + "_" + (constraint.columns.first ?? "") + "_key"
        default: table + "_" + (constraint.columns.first ?? "") + "_fkey"
        }
    }

    // MARK: The object's own database

    /// What a connection to the object's own database gives.
    struct OwnFacts: Sendable {
        /// The view's kind when SVV_MV_INFO showed it's materialized, for a view whose look-up couldn't tell.
        var kind: RedshiftObjectKind?
        /// SHOW TABLE's, SHOW VIEW's, `pg_get_viewdef`'s or SHOW EXTERNAL TABLE's text.
        var text: String?
        /// `pg_constraint`'s rows, when they were read.
        var constraintRows: [RedshiftCatalogRow]?
        var tableInfo: RedshiftCatalogRow?
        var materializedView: RedshiftMaterializedViewInfo?
        var lateBindingColumns: [RedshiftColumnFacts]?
        var notes: [String] = []
    }

    /// The object's definition, UNIQUE keys' names, SVV_TABLE_INFO's row and a materialized view's state, read on a
    /// connection to its database. A database that takes no connections (one made from a datashare, the data catalog
    /// Redshift mounts) gives a note instead.
    static func ownFacts(of ref: RelationalObjectRef, kind: RedshiftObjectKind, mayBeMaterialized: Bool, needsCatalogKeys: Bool, includingTableInfo: Bool,
                         needsColumns: Bool, sql: RedshiftCatalogSQL, session: any RelationalSession) async -> OwnFacts {
        do {
            var facts = try await session.withConnection(to: ref.database) { connection in
                try await ownFacts(of: ref, kind: kind, mayBeMaterialized: mayBeMaterialized, needsCatalogKeys: needsCatalogKeys,
                                   includingTableInfo: includingTableInfo, sql: sql, on: connection)
            }
            if needsColumns, kind == .lateBindingView || kind == .view {
                facts.lateBindingColumns = try await lateBindingColumns(of: ref, sql: sql, session: session)
            }
            return facts
        } catch {
            var facts = OwnFacts()
            if !(error is CancellationError) {
                facts.notes.append("Database “\(ref.database)” couldn’t be read for “\(ref.name)”’s definition: " + error.localizedDescription)
            }
            return facts
        }
    }

    private static func ownFacts(of ref: RelationalObjectRef, kind: RedshiftObjectKind, mayBeMaterialized: Bool, needsCatalogKeys: Bool,
                                 includingTableInfo: Bool, sql: RedshiftCatalogSQL, on connection: any RelationalConnection) async throws -> OwnFacts {
        var facts = OwnFacts()
        func refused(_ command: String, _ error: RelationalStatementError) {
            facts.notes.append("\(command) couldn’t be read: " + (error.errorDescription ?? error.serverMessage.message))
        }
        let materializedView = RedshiftCatalogStatements.materializedViews(database: ref.database, schema: ref.schema, name: ref.name, sql: sql)
        var kind = kind
        if mayBeMaterialized, let row = try await RedshiftCatalogQueries.optionalRows(materializedView, on: connection)?.first {
            kind = .materializedView
            facts.kind = .materializedView
            facts.materializedView = RedshiftCatalogRows.materializedView(row)
        }
        switch kind {
        case .table, .temporaryTable:
            do {
                facts.text = try await RedshiftDefinitions.showTable(ref, sql: sql, on: connection)
            } catch let error as RelationalStatementError where RedshiftCatalogQueries.isRefusal(error) {
                refused("SHOW TABLE", error)
            }
            let hasUnique = facts.text.flatMap(RedshiftShowTableText.init)?.constraints.contains { $0.kind == .unique } ?? false
            if hasUnique || needsCatalogKeys {
                facts.constraintRows = try await RedshiftCatalogQueries.optionalRows(
                    RedshiftCatalogStatements.catalogConstraints(schema: ref.schema, table: ref.name, sql: sql), on: connection)
            }
            if includingTableInfo {
                facts.tableInfo = try await RedshiftCatalogQueries.optionalRows(RedshiftCatalogStatements.tableInfo(ref, sql: sql), on: connection)?.first
            }
        case .view, .lateBindingView:
            do {
                facts.text = try await RedshiftDefinitions.showView(ref, sql: sql, on: connection)
            } catch let error as RelationalStatementError where RedshiftCatalogQueries.isRefusal(error) {
                refused("SHOW VIEW", error)
            }
        case .materializedView:
            do {
                facts.text = try await RedshiftDefinitions.materializedViewText(ref, sql: sql, on: connection)
            } catch let error as RelationalStatementError where RedshiftCatalogQueries.isRefusal(error) {
                refused("SHOW VIEW", error)
            }
            if facts.materializedView == nil {
                facts.materializedView = try await RedshiftCatalogQueries.optionalRows(materializedView, on: connection)?.first
                    .map(RedshiftCatalogRows.materializedView)
            }
        case .externalTable:
            do {
                facts.text = try await RedshiftDefinitions.showExternalTable(sql.qualified(ref), on: connection)
            } catch let error as RelationalStatementError where RedshiftCatalogQueries.isRefusal(error) {
                refused("SHOW EXTERNAL TABLE", error)
            }
        }
        return facts
    }
}
