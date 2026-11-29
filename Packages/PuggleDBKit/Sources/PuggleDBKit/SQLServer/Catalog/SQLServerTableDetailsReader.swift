import Foundation

/// Turns the result sets of `SQLServerCatalogSQL.details` into `SQLServerTableDetails`: columns, constraints with their
/// T-SQL, indexes with the statements that make them, triggers, the foreign keys that point here, sizes and storage.
enum SQLServerTableDetailsReader {
    typealias Result = SQLServerCatalogSQL.DetailsResult

    static func read(_ sets: [RelationalResult], object ref: RelationalObjectRef) throws -> SQLServerTableDetails {
        guard sets.count >= Result.allCases.count else { throw DatabaseError.invalidReply(InvalidReplyError(field: "details")) }
        func rows(_ result: Result) -> [SQLServerCatalogRow] { sets[result.rawValue].catalogRows }
        guard let objectRow = rows(.object).first else { throw SQLServerCatalogErrors.missing("“\(ref.displayName)”") }
        let database = ref.database
        let schema = try objectRow.text("schema_name")
        let name = try objectRow.text("name")
        let table = RelationalObjectRef(database: database, schema: schema, name: name)

        // Columns.
        let columnPairs = try rows(.columns).map { try SQLServerCatalogReader.column($0, database: database) }
        let columns = columnPairs.map(\.column)

        // Indexes and their columns.
        var indexColumns: [String: [SQLServerCatalogRow]] = [:]
        for row in rows(.indexColumns) { indexColumns[row.optional("index_id") ?? "", default: []].append(row) }
        var reads: [String: Int64] = [:]
        for row in rows(.indexUsage) { if let id = row.optional("index_id") { reads[id] = row.int64("reads") } }
        let isMemoryOptimized = objectRow.bool("is_memory_optimized")
        var indexes: [RelationalIndex] = []
        var indexFacts: [SQLServerIndexFacts] = []
        var indexesByID: [String: RelationalIndex] = [:]
        for row in rows(.indexes) {
            let id = row.optional("index_id") ?? ""
            let (index, facts) = Self.index(row, columns: indexColumns[id] ?? [], table: table, reads: reads[id], isMemoryOptimized: isMemoryOptimized)
            indexes.append(index)
            indexFacts.append(facts)
            indexesByID[id] = index
        }

        // Constraints: keys, foreign keys, checks and defaults, in that order.
        var constraints: [RelationalConstraint] = []
        for row in rows(.keyConstraints) {
            let isPrimary = row.optional("type") == "PK"
            let index = indexesByID[row.optional("unique_index_id") ?? ""]
            let keyColumns = index?.keys.map(\.column) ?? []
            let clustered = index?.isClustered == true ? "CLUSTERED" : "NONCLUSTERED"
            let keyList = index.map { keys($0.keys) } ?? ""
            constraints.append(RelationalConstraint(
                name: try row.text("name"), kind: isPrimary ? .primaryKey : .unique, columns: keyColumns,
                definition: (isPrimary ? "PRIMARY KEY " : "UNIQUE ") + clustered + " (" + keyList + ")", isEnabled: index?.isValid ?? true,
                index: index?.name, comment: row.optional("comment")))
        }
        constraints.sort { ($0.kind == .primaryKey ? 0 : 1, $0.name) < ($1.kind == .primaryKey ? 0 : 1, $1.name) }
        var foreignKeyColumns: [String: [SQLServerCatalogRow]] = [:]
        for row in rows(.foreignKeyColumns) { foreignKeyColumns[row.optional("constraint_object_id") ?? "", default: []].append(row) }
        for row in rows(.foreignKeys) {
            let pairs = foreignKeyColumns[row.optional("object_id") ?? ""] ?? []
            let from = pairs.compactMap { $0.optional("column_name") }
            let to = pairs.compactMap { $0.optional("referenced_column") }
            let target = RelationalObjectRef(database: database, schema: try row.text("referenced_schema"), name: try row.text("referenced_table"))
            let onDelete = action(row.optional("delete_referential_action_desc"))
            let onUpdate = action(row.optional("update_referential_action_desc"))
            var definition = "FOREIGN KEY (" + from.map(SQLServerCatalogText.quote).joined(separator: ", ") + ") REFERENCES "
                + SQLServerCatalogText.qualified(target) + " (" + to.map(SQLServerCatalogText.quote).joined(separator: ", ") + ")"
            if onDelete != .noAction { definition += " ON DELETE " + onDelete.rawValue }
            if onUpdate != .noAction { definition += " ON UPDATE " + onUpdate.rawValue }
            if row.bool("is_not_for_replication") { definition += " NOT FOR REPLICATION" }
            constraints.append(RelationalConstraint(
                name: try row.text("name"), kind: .foreignKey, columns: from, definition: definition,
                foreignKey: RelationalForeignKeyTarget(table: target, columns: to), onUpdate: onUpdate, onDelete: onDelete,
                isEnabled: !row.bool("is_disabled"), isTrusted: !row.bool("is_not_trusted"), comment: row.optional("comment")))
        }
        for row in rows(.checks) {
            constraints.append(RelationalConstraint(
                name: try row.text("name"), kind: .check, columns: row.optional("column_name").map { [$0] } ?? [],
                definition: row.optional("definition") ?? "", isEnabled: !row.bool("is_disabled"), isTrusted: !row.bool("is_not_trusted"),
                comment: row.optional("comment")))
        }
        for row in rows(.defaults) {
            constraints.append(RelationalConstraint(
                name: try row.text("name"), kind: .default, columns: row.optional("column_name").map { [$0] } ?? [],
                definition: row.optional("definition") ?? "", comment: row.optional("comment")))
        }

        // Edge constraints.
        var clauses: [String: [SQLServerEdgeConstraint.Clause]] = [:]
        for row in rows(.edgeClauses) {
            guard let fromSchema = row.optional("from_schema"), let fromName = row.optional("from_name"), let toSchema = row.optional("to_schema"),
                  let toName = row.optional("to_name") else { continue }
            clauses[row.optional("object_id") ?? "", default: []].append(SQLServerEdgeConstraint.Clause(
                from: RelationalObjectRef(database: database, schema: fromSchema, name: fromName),
                to: RelationalObjectRef(database: database, schema: toSchema, name: toName)))
        }
        let edgeConstraints = try rows(.edgeConstraints).map { row in
            SQLServerEdgeConstraint(name: try row.text("name"), clauses: clauses[row.optional("object_id") ?? ""] ?? [],
                                    onDelete: action(row.optional("delete_referential_action_desc")), isEnabled: !row.bool("is_disabled"),
                                    isTrusted: !row.bool("is_not_trusted"), comment: row.optional("comment"))
        }

        // Triggers.
        var events: [String: [String]] = [:]
        for row in rows(.triggerEvents) {
            guard let event = row.optional("type_desc") else { continue }
            events[row.optional("object_id") ?? "", default: []].append(event)
        }
        let triggers = try rows(.triggers).map { row in
            RelationalTrigger(name: try row.text("name"), timing: row.bool("is_instead_of_trigger") ? "INSTEAD OF" : "AFTER",
                              events: events[row.optional("object_id") ?? ""] ?? [], definition: row.optional("definition") ?? "",
                              isEnabled: !row.bool("is_disabled"), comment: row.optional("comment"))
        }

        // Foreign keys that point here.
        var referencingColumns: [String: [SQLServerCatalogRow]] = [:]
        for row in rows(.referencedByColumns) { referencingColumns[row.optional("constraint_object_id") ?? "", default: []].append(row) }
        let referencedBy = try rows(.referencedBy).map { row in
            let pairs = referencingColumns[row.optional("object_id") ?? ""] ?? []
            return RelationalConstraintReference(
                table: RelationalObjectRef(database: database, schema: try row.text("referencing_schema"), name: try row.text("referencing_table")),
                constraint: try row.text("name"), columns: pairs.compactMap { $0.optional("column_name") },
                referencedColumns: pairs.compactMap { $0.optional("referenced_column") })
        }

        // Sizes.
        let sizes = rows(.sizes).first
        let memory = rows(.memorySizes).first
        var tableSize = sizes?.int64("data_pages").map { $0 * 8192 }
        var indexesSize: Int64?
        if let used = sizes?.int64("used_pages"), let data = sizes?.int64("data_pages") { indexesSize = (used - data) * 8192 }
        if isMemoryOptimized {
            tableSize = memory?.int64("memory_used_by_table_kb").map { $0 * 1024 }
            indexesSize = memory?.int64("memory_used_by_indexes_kb").map { $0 * 1024 }
        }

        // The object itself.
        let type = objectRow.optional("type") ?? "U"
        let kind = SQLServerCatalogReader.kind(type: type, isExternal: objectRow.bool("is_external"))
        let totalPages = sizes?.int64("total_pages")
        let object = RelationalObject(ref: table, kind: kind, traits: SQLServerCatalogReader.traits(partitionAware(objectRow)),
                                      objectID: objectRow.optional("object_id") ?? "", owner: objectRow.optional("owner") ?? "",
                                      estimatedRows: kind == .table || kind == .view ? objectRow.int64("row_count") ?? -1 : -1,
                                      totalSize: isMemoryOptimized ? (tableSize ?? 0) + (indexesSize ?? 0) : totalPages.map { $0 * 8192 },
                                      comment: objectRow.optional("comment"))
        var historyTable: RelationalObjectRef?
        if let historySchema = objectRow.optional("history_schema"), let historyName = objectRow.optional("history_name") {
            historyTable = RelationalObjectRef(database: database, schema: historySchema, name: historyName)
        }
        var historyOf: RelationalObjectRef?
        if let parentSchema = objectRow.optional("history_parent_schema"), let parentName = objectRow.optional("history_parent_name") {
            historyOf = RelationalObjectRef(database: database, schema: parentSchema, name: parentName)
        }
        var ledgerView: RelationalObjectRef?
        if let viewSchema = objectRow.optional("ledger_view_schema"), let viewName = objectRow.optional("ledger_view_name") {
            ledgerView = RelationalObjectRef(database: database, schema: viewSchema, name: viewName)
        }
        let period = rows(.periods).first
        let external = rows(.external).first
        let changeTracking = rows(.changeTracking).first
        let isPartitioned = objectRow.optional("data_space_type") == "PS"
        var retention: String?
        if let period = objectRow.int("history_retention_period"), period > 0, let unit = objectRow.optional("history_retention_period_unit_desc") {
            retention = "\(period) \(unit)"
        }
        let compression = objectRow.int("compression_kinds").map { $0 > 1 } == true ? "MIXED" : objectRow.optional("data_compression")
        let viewDefinition = kind == .view ? objectRow.optional("view_definition") : nil

        var facts = SQLServerTableDetails(
            details: RelationalTableDetails(object: object, columns: columns, constraints: constraints, indexes: indexes, triggers: triggers,
                                            referencedBy: referencedBy, viewDefinition: viewDefinition, historyTable: historyTable,
                                            tableSize: tableSize, indexesSize: indexesSize),
            columns: columnPairs.map(\.facts), indexes: indexFacts, edgeConstraints: edgeConstraints, periodStart: period?.optional("start_column"),
            periodEnd: period?.optional("end_column"), historyRetention: retention, historyOf: historyOf,
            filegroup: isPartitioned ? nil : objectRow.optional("data_space"), partitionScheme: isPartitioned ? objectRow.optional("data_space") : nil,
            partitionColumn: isPartitioned ? objectRow.optional("partition_column") : nil, partitionCount: max(objectRow.int("partition_count") ?? 1, 1),
            largeValueFilegroup: objectRow.optional("lob_data_space"), fileStreamFilegroup: objectRow.optional("filestream_data_space"),
            compression: compression, lockEscalation: objectRow.optional("lock_escalation_desc"),
            durability: isMemoryOptimized ? objectRow.optional("durability_desc") : nil,
            memoryUsedKB: isMemoryOptimized ? memory?.int64("memory_used_by_table_kb") : nil,
            indexMemoryUsedKB: isMemoryOptimized ? memory?.int64("memory_used_by_indexes_kb") : nil,
            ledgerKind: objectRow.int("ledger_type") == 2 ? "UPDATABLE" : objectRow.int("ledger_type") == 3 ? "APPEND_ONLY" : nil, ledgerView: ledgerView,
            externalLocation: external?.optional("location"), externalDataSource: external?.optional("data_source"),
            externalFileFormat: external?.optional("file_format"), isChangeTracked: changeTracking != nil,
            tracksColumnsUpdated: changeTracking?.bool("is_track_columns_updated_on") ?? false, isTrackedByCDC: objectRow.bool("is_tracked_by_cdc"),
            isReplicated: objectRow.bool("is_replicated"), isSchemaBound: kind == .view && objectRow.bool("is_schema_bound"),
            hasCheckOption: objectRow.bool("with_check_option"), isIndexed: kind == .view && objectRow.bool("is_indexed"),
            created: objectRow.optional("create_date"), modified: objectRow.optional("modify_date"),
            databaseCollation: objectRow.optional("database_collation"))
        facts.details.properties = properties(facts)
        return facts
    }

    /// The object row with `is_partitioned` set from its data space, as the object lists set it.
    private static func partitionAware(_ row: SQLServerCatalogRow) -> SQLServerCatalogRow {
        var values = row.values
        values["is_partitioned"] = row.optional("data_space_type") == "PS" ? "1" : "0"
        return SQLServerCatalogRow(values)
    }

    /// What the shared views list about the table, by title.
    static func properties(_ facts: SQLServerTableDetails) -> [String: String] {
        var properties: [String: String] = [:]
        func set(_ title: String, _ value: String?) {
            if let value, !value.isEmpty { properties[title] = value }
        }
        set("Created", facts.created)
        set("Modified", facts.modified)
        set("Filegroup", facts.filegroup)
        set("Partition scheme", facts.partitionScheme.map { scheme in facts.partitionColumn.map { "\(scheme) (\($0))" } ?? scheme })
        if facts.partitionScheme != nil { set("Partitions", String(facts.partitionCount)) }
        set("Large values filegroup", facts.largeValueFilegroup)
        set("FILESTREAM filegroup", facts.fileStreamFilegroup)
        if let compression = facts.compression, compression != "NONE" { set("Compression", compression) }
        if let escalation = facts.lockEscalation, escalation != "TABLE" { set("Lock escalation", escalation) }
        set("Durability", facts.durability)
        if let start = facts.periodStart, let end = facts.periodEnd { set("Period", "\(start) – \(end)") }
        set("History table", facts.details.historyTable?.displayName)
        set("History of", facts.historyOf?.displayName)
        if facts.periodStart != nil { set("History retention", facts.historyRetention ?? "Infinite") }
        set("Ledger", facts.ledgerKind == "UPDATABLE" ? "Updatable" : facts.ledgerKind == "APPEND_ONLY" ? "Append-only" : nil)
        set("Ledger view", facts.ledgerView?.displayName)
        set("External location", facts.externalLocation)
        set("External data source", facts.externalDataSource)
        set("External file format", facts.externalFileFormat)
        if facts.isChangeTracked { set("Change tracking", facts.tracksColumnsUpdated ? "On, with columns updated" : "On") }
        if facts.isTrackedByCDC { set("Change data capture", "On") }
        if facts.isReplicated { set("Replicated", "Yes") }
        if facts.isSchemaBound { set("Schema bound", "Yes") }
        if facts.hasCheckOption { set("Check option", "Yes") }
        if facts.isIndexed { set("Indexed", "Yes") }
        if let memory = facts.memoryUsedKB { set("Memory used", "\(memory + (facts.indexMemoryUsedKB ?? 0)) KB") }
        return properties
    }

    /// `delete_referential_action_desc`’s words as an action.
    static func action(_ text: String?) -> RelationalConstraint.Action {
        switch text {
        case "CASCADE": .cascade
        case "SET_NULL": .setNull
        case "SET_DEFAULT": .setDefault
        default: .noAction
        }
    }

    // MARK: Indexes

    /// "[a] ASC, [b] DESC".
    static func keys(_ keys: [RelationalIndexKey]) -> String {
        keys.map { SQLServerCatalogText.quote($0.column) + ($0.isDescending ? " DESC" : " ASC") }.joined(separator: ", ")
    }

    /// The method’s words for an index’s type: "clustered", "nonclustered columnstore", "primary xml"…
    static func method(type: Int, xmlType: Int?) -> String {
        switch type {
        case 1: "clustered"
        case 2: "nonclustered"
        case 3:
            switch xmlType {
            case 1: "secondary xml"
            case 2: "selective xml"
            case 3: "secondary selective xml"
            default: "primary xml"
            }
        case 4: "spatial"
        case 5: "clustered columnstore"
        case 6: "nonclustered columnstore"
        case 7: "nonclustered hash"
        case 8: "vector"
        case 9: "json"
        default: "heap"
        }
    }

    /// An index and its facts from its row and its columns’ rows, with the statement that makes it.
    static func index(_ row: SQLServerCatalogRow, columns: [SQLServerCatalogRow], table: RelationalObjectRef, reads: Int64?,
                      isMemoryOptimized: Bool) -> (RelationalIndex, SQLServerIndexFacts) {
        let type = row.int("type") ?? 2
        let name = row.optional("name") ?? ""
        let byKey = columns.filter { ($0.int("key_ordinal") ?? 0) > 0 }.sorted { ($0.int("key_ordinal") ?? 0) < ($1.int("key_ordinal") ?? 0) }
        let unordered = columns.sorted { ($0.int("index_column_id") ?? 0) < ($1.int("index_column_id") ?? 0) }
        // XML, spatial, vector and JSON indexes have their column with key ordinal 0.
        let keyRows = [3, 4, 8, 9].contains(type) ? unordered.filter { !$0.bool("is_included_column") } : byKey
        let keys = keyRows.compactMap { row in
            row.optional("column_name").map { RelationalIndexKey(column: $0, isDescending: row.bool("is_descending_key")) }
        }
        let included = unordered.filter { $0.bool("is_included_column") }.compactMap { $0.optional("column_name") }
        let order = columns.filter { ($0.int("column_store_order_ordinal") ?? 0) > 0 }
            .sorted { ($0.int("column_store_order_ordinal") ?? 0) < ($1.int("column_store_order_ordinal") ?? 0) }
            .compactMap { $0.optional("column_name") }
        let partitionColumn = columns.first { $0.int("partition_ordinal") == 1 }?.optional("column_name")
        let isPartitioned = row.optional("data_space_type") == "PS"
        let compression = row.int("compression_kinds").map { $0 > 1 } == true ? "MIXED" : row.optional("data_compression")
        let fillFactor = row.int("fill_factor").flatMap { $0 > 0 ? $0 : nil }
        let facts = SQLServerIndexFacts(
            name: name, type: type, fillFactor: fillFactor, isPadded: row.bool("is_padded"), ignoresDuplicateKeys: row.bool("ignore_dup_key"),
            allowsRowLocks: row.optionalBool("allow_row_locks") ?? true, allowsPageLocks: row.optionalBool("allow_page_locks") ?? true,
            optimizesForSequentialKey: row.bool("optimize_for_sequential_key"), dataSpace: row.optional("data_space"), isPartitioned: isPartitioned,
            compression: compression, compressionDelay: row.int("compression_delay").flatMap { $0 > 0 ? $0 : nil },
            xmlSecondaryType: row.optional("secondary_type_desc"), primaryXMLIndex: row.optional("primary_xml_index"),
            bucketCount: row.int64("bucket_count"), tessellationScheme: row.optional("tessellation_scheme"),
            vectorIndexType: row.optional("vector_index_type"), distanceMetric: row.optional("distance_metric"),
            optimizesForArraySearch: row.bool("optimize_for_array_search"), columnstoreOrder: order)
        let isPrimary = row.bool("is_primary_key")
        let isUniqueConstraint = row.bool("is_unique_constraint")
        let index = RelationalIndex(
            name: name, keys: keys, includedColumns: included,
            method: method(type: type, xmlType: row.int("xml_index_type")), isUnique: row.bool("is_unique"), isPrimary: isPrimary,
            isClustered: type == 1 || type == 5, predicate: row.bool("has_filter") ? row.optional("filter_definition") : nil,
            definition: definition(of: facts, name: name, keys: keys, included: included, predicate: row.bool("has_filter") ? row.optional("filter_definition") : nil,
                                   isUnique: row.bool("is_unique"), constraint: isPrimary ? "PRIMARY KEY" : isUniqueConstraint ? "UNIQUE" : nil,
                                   partitionColumn: partitionColumn, table: table, isMemoryOptimized: isMemoryOptimized),
            size: row.int64("size"), scans: reads, isValid: !row.bool("is_disabled"), comment: row.optional("comment"),
            constraint: isPrimary || isUniqueConstraint ? name : nil)
        return (index, facts)
    }

    /// The statement that makes an index as it is: CREATE INDEX in its kind’s form, or ALTER TABLE … ADD CONSTRAINT for
    /// a key, or ALTER TABLE … ADD INDEX for a memory-optimized table, with the options that differ from the defaults
    /// and where it’s stored.
    static func definition(of facts: SQLServerIndexFacts, name: String, keys: [RelationalIndexKey], included: [String], predicate: String?,
                           isUnique: Bool, constraint: String?, partitionColumn: String?, table: RelationalObjectRef, isMemoryOptimized: Bool) -> String {
        let quotedTable = SQLServerCatalogText.qualified(table)
        let quotedName = SQLServerCatalogText.quote(name)
        let keyList = Self.keys(keys)
        let plainList = keys.map { SQLServerCatalogText.quote($0.column) }.joined(separator: ", ")
        let includeList = included.map(SQLServerCatalogText.quote).joined(separator: ", ")
        var options: [String] = []
        if [1, 2].contains(facts.type) {
            if let fillFactor = facts.fillFactor { options.append("FILLFACTOR = \(fillFactor)") }
            if facts.isPadded { options.append("PAD_INDEX = ON") }
            if facts.ignoresDuplicateKeys { options.append("IGNORE_DUP_KEY = ON") }
            if !facts.allowsRowLocks { options.append("ALLOW_ROW_LOCKS = OFF") }
            if !facts.allowsPageLocks { options.append("ALLOW_PAGE_LOCKS = OFF") }
            if facts.optimizesForSequentialKey { options.append("OPTIMIZE_FOR_SEQUENTIAL_KEY = ON") }
            if let compression = facts.compression, compression == "ROW" || compression == "PAGE" { options.append("DATA_COMPRESSION = " + compression) }
        }
        if [5, 6].contains(facts.type) {
            if facts.compression == "COLUMNSTORE_ARCHIVE" { options.append("DATA_COMPRESSION = COLUMNSTORE_ARCHIVE") }
            if let delay = facts.compressionDelay { options.append("COMPRESSION_DELAY = \(delay)") }
        }
        let with = options.isEmpty ? "" : " WITH (" + options.joined(separator: ", ") + ")"
        var storage = ""
        if let dataSpace = facts.dataSpace, !isMemoryOptimized, [1, 2, 5, 6].contains(facts.type) {
            if facts.isPartitioned, let partitionColumn {
                storage = " ON " + SQLServerCatalogText.quote(dataSpace) + "(" + SQLServerCatalogText.quote(partitionColumn) + ")"
            } else if !facts.isPartitioned, dataSpace != "PRIMARY" {
                storage = " ON " + SQLServerCatalogText.quote(dataSpace)
            }
        }
        let filter = predicate.map { " WHERE " + $0 } ?? ""
        if isMemoryOptimized {
            let hash = facts.type == 7 ? " HASH (" + plainList + ") WITH (BUCKET_COUNT = \(facts.bucketCount ?? 0))" : " (" + keyList + ")"
            if let constraint {
                return "ALTER TABLE \(quotedTable) ADD CONSTRAINT \(quotedName) \(constraint) NONCLUSTERED" + hash
            }
            if facts.type == 5 { return "ALTER TABLE \(quotedTable) ADD INDEX \(quotedName) CLUSTERED COLUMNSTORE" }
            return "ALTER TABLE \(quotedTable) ADD INDEX \(quotedName)\(isUnique ? " UNIQUE" : "") NONCLUSTERED" + hash
        }
        if let constraint {
            return "ALTER TABLE \(quotedTable) ADD CONSTRAINT \(quotedName) \(constraint) \(facts.type == 1 ? "CLUSTERED" : "NONCLUSTERED") (\(keyList))" + with + storage
        }
        switch facts.type {
        case 1, 2:
            var statement = "CREATE \(isUnique ? "UNIQUE " : "")\(facts.type == 1 ? "CLUSTERED" : "NONCLUSTERED") INDEX \(quotedName) ON \(quotedTable) (\(keyList))"
            if !included.isEmpty { statement += " INCLUDE (" + includeList + ")" }
            return statement + filter + with + storage
        case 5:
            var statement = "CREATE CLUSTERED COLUMNSTORE INDEX \(quotedName) ON \(quotedTable)"
            if !facts.columnstoreOrder.isEmpty { statement += " ORDER (" + facts.columnstoreOrder.map(SQLServerCatalogText.quote).joined(separator: ", ") + ")" }
            return statement + with + storage
        case 6:
            var statement = "CREATE NONCLUSTERED COLUMNSTORE INDEX \(quotedName) ON \(quotedTable) (" + includeList + ")"
            if !facts.columnstoreOrder.isEmpty { statement += " ORDER (" + facts.columnstoreOrder.map(SQLServerCatalogText.quote).joined(separator: ", ") + ")" }
            return statement + filter + with + storage
        case 3:
            if let primary = facts.primaryXMLIndex {
                let secondary = facts.xmlSecondaryType.map { " FOR " + $0 } ?? ""
                return "CREATE XML INDEX \(quotedName) ON \(quotedTable) (\(plainList)) USING XML INDEX \(SQLServerCatalogText.quote(primary))\(secondary)"
            }
            return "CREATE PRIMARY XML INDEX \(quotedName) ON \(quotedTable) (\(plainList))"
        case 4:
            let scheme = facts.tessellationScheme.map { " USING " + $0 } ?? ""
            return "CREATE SPATIAL INDEX \(quotedName) ON \(quotedTable) (\(plainList))\(scheme)"
        case 8:
            var vectorOptions: [String] = []
            if let metric = facts.distanceMetric { vectorOptions.append("METRIC = '" + metric.lowercased().replacingOccurrences(of: "'", with: "''") + "'") }
            if let kind = facts.vectorIndexType { vectorOptions.append("TYPE = '" + kind.replacingOccurrences(of: "'", with: "''") + "'") }
            return "CREATE VECTOR INDEX \(quotedName) ON \(quotedTable) (\(plainList))" + (vectorOptions.isEmpty ? "" : " WITH (" + vectorOptions.joined(separator: ", ") + ")")
        case 9:
            return "CREATE JSON INDEX \(quotedName) ON \(quotedTable) (\(plainList))" + (facts.optimizesForArraySearch ? " WITH (OPTIMIZE_FOR_ARRAY_SEARCH = ON)" : "")
        default:
            return ""
        }
    }
}
