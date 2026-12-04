import Foundation

/// Writes a table’s DDL from its definition: CREATE TABLE with every column property, its keys and defaults, its
/// storage, compression, partitioning and its temporal, ledger, graph, memory-optimized, FileTable or external options;
/// then its indexes, statistics, checks, foreign keys, triggers, extended properties and permissions. Output is
/// deterministic: options are written only when they differ from SQL Server’s defaults, and nothing carries a date.
enum SQLServerTableScript {
    typealias Table = SQLServerTableDefinition

    // MARK: The whole table

    /// The table’s script, in parts.
    static func script(_ table: Table, context: SQLServerScriptContext) throws -> SQLServerObjectScript {
        if table.isDroppedLedgerTable {
            throw SQLServerScriptingError(.notScriptable, "“\(table.qualifiedName.display)” is a dropped ledger table: SQL Server keeps it for "
                                                          + "verification, and it can’t be made again.")
        }
        if let problem = quotedOnlyProblem(table) { throw SQLServerScriptingError(.notScriptable, problem) }
        let options = context.options
        var script = SQLServerObjectScript()
        script.create.append(SQLServerScriptBatch(createTable(table, context: context),
                                                  settings: SQLServerScriptSettings(ansiNulls: table.usesAnsiNulls, quotedIdentifier: table.quotedIdentifier)))
        var after: [String] = []
        if options.includeIndexes, !table.isMemoryOptimized, let clustered = table.clusteredIndex, !clustered.isConstraint, !clustered.isColumnstore {
            after += createIndex(clustered, table: table, context: context)
        }
        if table.lockEscalation != "TABLE", !table.isMemoryOptimized, !table.isExternal {
            after.append("ALTER TABLE \(table.qualifiedName.sql) SET (LOCK_ESCALATION = \(table.lockEscalation));")
        }
        var variables = SQLServerScriptText.variables()
        after += bindings(table, variables: &variables)
        if !after.isEmpty { script.create.append(SQLServerScriptBatch(variables.statement(after.joined(separator: "\n")))) }

        let parts = viewParts(of: table, context: context)
        script.indexes = parts.indexes
        script.triggers = parts.triggers
        script.constraints = table.checks.flatMap { check($0, table: table, context: context) }
            + table.foreignKeys.flatMap { foreignKey($0, table: table, context: context) }
            + table.edgeConstraints.map { edgeConstraint($0, table: table, context: context) }
        if options.includeOwner, let owner = table.owner, !table.isMemoryOptimized {
            script.properties.append(SQLServerScriptStatements.owner("OBJECT::" + table.qualifiedName.sql, owner: owner))
        }
        if options.includeExtendedProperties {
            script.properties += properties(of: table, levelType: "TABLE", context: context)
        }
        if options.includePermissions {
            script.permissions = table.permissions.map {
                SQLServerScriptStatements.permission(state: $0.state, permission: $0.permission, on: table.qualifiedName.sql, column: $0.column,
                                                     grantee: $0.grantee)
            }
        }
        return script
    }

    /// The indexes (other than the inline ones and a table’s clustered index), statistics and triggers of a table or an
    /// indexed view, as the options ask.
    static func viewParts(of table: Table, context: SQLServerScriptContext) -> (indexes: [String], triggers: [SQLServerScriptBatch]) {
        var indexes: [String] = []
        if context.options.includeIndexes, !table.isMemoryOptimized {
            let clusteredIsInCreate = table.source == .table && table.clusteredIndex.map { !$0.isConstraint && !$0.isColumnstore } == true
            for index in table.indexes where !index.isConstraint && !isGraphIndex(index, table: table) {
                if index.isClustered, !index.isColumnstore, clusteredIsInCreate { continue }
                indexes += createIndex(index, table: table, context: context)
            }
        }
        if context.options.includeStatistics {
            indexes += table.statistics.map { statistic($0, table: table, context: context) }
        }
        var triggers: [SQLServerScriptBatch] = []
        if context.options.includeTriggers {
            for trigger in table.triggers {
                triggers += self.trigger(trigger, table: table, context: context)
            }
        }
        return (indexes, triggers)
    }

    // MARK: CREATE TABLE

    /// The CREATE TABLE statement (CREATE EXTERNAL TABLE, `AS FILETABLE`), guarded when the script runs again.
    static func createTable(_ table: Table, context: SQLServerScriptContext) -> String {
        let statement: String
        if table.isFileTable {
            statement = fileTable(table, context: context)
        } else if table.isExternal {
            statement = externalTable(table, context: context)
        } else {
            statement = regularTable(table, context: context)
        }
        guard context.options.checkExistence else { return statement }
        return SQLServerScriptStatements.guardedBlock(SQLServerScriptStatements.objectMissing(table.qualifiedName, type: "U"), statement)
    }

    private static func regularTable(_ table: Table, context: SQLServerScriptContext) -> String {
        var elements = table.declaredColumns.map { columnDefinition($0, table: table, context: context) }
        for index in table.indexes where index.isConstraint {
            elements.append(keyConstraint(index, table: table, context: context))
        }
        if table.isMemoryOptimized {
            for index in table.indexes where !index.isConstraint {
                elements.append(inlineIndex(index, table: table))
            }
        }
        if let start = table.periodStart, let end = table.periodEnd {
            elements.append("PERIOD FOR SYSTEM_TIME (\(SQLServerScriptText.quote(start)), \(SQLServerScriptText.quote(end)))")
        }
        var text = "CREATE TABLE \(table.qualifiedName.sql) (\n    " + elements.joined(separator: ",\n    ") + "\n)"
        if table.isNode { text += " AS NODE" }
        if table.isEdge { text += " AS EDGE" }
        if let space = tableDataSpace(table, context: context) { text += " " + space }
        if let lob = textImageSpace(table, context: context) { text += " TEXTIMAGE_ON " + SQLServerScriptText.quote(lob) }
        if let filestream = filestreamSpace(table, context: context) { text += " FILESTREAM_ON " + SQLServerScriptText.quote(filestream) }
        let options = tableOptions(table, context: context)
        if !options.isEmpty { text += "\nWITH (" + options.joined(separator: ", ") + ")" }
        return text + ";"
    }

    private static func fileTable(_ table: Table, context: SQLServerScriptContext) -> String {
        var text = "CREATE TABLE \(table.qualifiedName.sql) AS FILETABLE"
        if let space = tableDataSpace(table, context: context) { text += " " + space }
        if let filestream = filestreamSpace(table, context: context) { text += " FILESTREAM_ON " + SQLServerScriptText.quote(filestream) }
        var options: [String] = []
        if let directory = table.fileTableDirectory { options.append("FILETABLE_DIRECTORY = " + SQLServerScriptText.literal(directory)) }
        if let collation = table.fileTableCollation { options.append("FILETABLE_COLLATE_FILENAME = " + collation) }
        if !options.isEmpty { text += "\nWITH (" + options.joined(separator: ", ") + ")" }
        return text + ";"
    }

    private static func externalTable(_ table: Table, context: SQLServerScriptContext) -> String {
        let columns = table.declaredColumns.map { column -> String in
            var parts = [SQLServerScriptText.quote(column.name), column.sqlType]
            if column.takesCollation, let collation = column.collation, context.options.includeCollation || collation != table.databaseCollation {
                parts.append("COLLATE " + collation)
            }
            parts.append(column.isNullable ? "NULL" : "NOT NULL")
            return parts.joined(separator: " ")
        }
        var options: [String] = []
        if let external = table.external {
            if let location = external.location { options.append("LOCATION = " + SQLServerScriptText.literal(location)) }
            options.append("DATA_SOURCE = " + SQLServerScriptText.quote(external.dataSource))
            if let format = external.fileFormat { options.append("FILE_FORMAT = " + SQLServerScriptText.quote(format)) }
            if let rejectType = external.rejectType, let rejectValue = external.rejectValue {
                options.append("REJECT_TYPE = " + rejectType)
                options.append("REJECT_VALUE = " + rejectValue)
                if rejectType.uppercased() == "PERCENTAGE", let sample = external.rejectSampleValue { options.append("REJECT_SAMPLE_VALUE = " + sample) }
            }
            if let remoteSchema = external.remoteSchema { options.append("SCHEMA_NAME = " + SQLServerScriptText.literal(remoteSchema)) }
            if let remoteObject = external.remoteObject { options.append("OBJECT_NAME = " + SQLServerScriptText.literal(remoteObject)) }
            if let distribution = external.distribution?.uppercased(), distribution != "NONE", !distribution.isEmpty {
                if distribution == "SHARDED", let column = external.shardingColumn {
                    options.append("DISTRIBUTION = SHARDED(\(SQLServerScriptText.quote(column)))")
                } else if distribution != "SHARDED" {
                    options.append("DISTRIBUTION = " + distribution)
                }
            }
        }
        return "CREATE EXTERNAL TABLE \(table.qualifiedName.sql) (\n    " + columns.joined(separator: ",\n    ") + "\n)"
            + (options.isEmpty ? "" : "\nWITH (" + options.joined(separator: ", ") + ")") + ";"
    }

    /// One column as CREATE TABLE (or a table type) declares it, in the order T-SQL’s grammar lists the clauses.
    static func columnDefinition(_ column: Table.Column, table: Table, context: SQLServerScriptContext) -> String {
        let name = SQLServerScriptText.quote(column.name)
        if column.isComputed, let definition = column.computedDefinition {
            var text = name + " AS " + SQLServerScriptText.parenthesized(definition)
            if column.isPersisted { text += " PERSISTED" + (column.isNullable ? "" : " NOT NULL") }
            return text
        }
        if column.isColumnSet { return name + " xml COLUMN_SET FOR ALL_SPARSE_COLUMNS" }
        var parts = [name, column.sqlType]
        if column.isFileStream, context.target.hasFilegroups { parts.append("FILESTREAM") }
        if column.takesCollation, let collation = column.collation,
           context.options.includeCollation || table.isMemoryOptimized || table.source == .tableType || column.encryptionKey != nil
            || collation != table.databaseCollation {
            parts.append("COLLATE " + collation)
        }
        if column.isSparse { parts.append("SPARSE") }
        if let mask = column.maskingFunction { parts.append("MASKED WITH (FUNCTION = \(SQLServerScriptText.plainLiteral(mask)))") }
        if let definition = column.defaultDefinition {
            if table.source != .tableType, let defaultName = column.defaultName, !column.defaultIsSystemNamed {
                parts.append("CONSTRAINT " + SQLServerScriptText.quote(defaultName))
            }
            parts.append("DEFAULT " + SQLServerScriptText.parenthesized(definition))
        }
        if column.isIdentity {
            parts.append("IDENTITY(\(column.identitySeed ?? "1"), \(column.identityIncrement ?? "1"))")
            if column.identityNotForReplication, !context.target.isAzureSQLDatabase { parts.append("NOT FOR REPLICATION") }
        }
        if let generated = generatedAlways(column.generatedAlwaysType) {
            parts.append("GENERATED ALWAYS AS " + generated + (column.isHidden ? " HIDDEN" : ""))
        }
        parts.append(column.isNullable ? "NULL" : "NOT NULL")
        if column.isRowGuidCol, !table.isMemoryOptimized { parts.append("ROWGUIDCOL") }
        if let key = column.encryptionKey {
            parts.append("ENCRYPTED WITH (COLUMN_ENCRYPTION_KEY = \(SQLServerScriptText.quote(key)), ENCRYPTION_TYPE = \(column.encryptionType ?? "DETERMINISTIC"), "
                         + "ALGORITHM = \(SQLServerScriptText.plainLiteral(column.encryptionAlgorithm ?? "AEAD_AES_256_CBC_HMAC_SHA_256")))")
        }
        return parts.joined(separator: " ")
    }

    /// What `GENERATED ALWAYS AS` says for a `generated_always_type`.
    static func generatedAlways(_ type: Int) -> String? {
        switch type {
        case 1: "ROW START"
        case 2: "ROW END"
        case 5: "TRANSACTION_ID START"
        case 6: "TRANSACTION_ID END"
        case 7: "SEQUENCE_NUMBER START"
        case 8: "SEQUENCE_NUMBER END"
        default: nil
        }
    }

    /// A primary key or unique constraint inside CREATE TABLE (or a table type, where constraints have no names).
    static func keyConstraint(_ index: Table.Index, table: Table, context: SQLServerScriptContext) -> String {
        var text = ""
        if table.source != .tableType, !index.isSystemNamed || context.options.checkExistence {
            text += "CONSTRAINT \(SQLServerScriptText.quote(index.name)) "
        }
        text += index.isPrimaryKey ? "PRIMARY KEY" : "UNIQUE"
        if table.isMemoryOptimized {
            text += index.isHash ? " NONCLUSTERED HASH" : " NONCLUSTERED"
            text += " (" + keyList(index, directions: !index.isHash, table: table) + ")"
            if index.isHash, let buckets = index.bucketCount { text += " WITH (BUCKET_COUNT = \(buckets))" }
            return text
        }
        text += index.isClustered ? " CLUSTERED" : " NONCLUSTERED"
        text += " (" + keyList(index, directions: true, table: table) + ")"
        let options = indexOptions(index, table: table, context: context, building: false)
        if !options.isEmpty { text += " WITH (" + options.joined(separator: ", ") + ")" }
        if let space = indexDataSpace(index, table: table, context: context) { text += " " + space }
        return text
    }

    /// A memory-optimized table’s index, declared inside CREATE TABLE.
    static func inlineIndex(_ index: Table.Index, table: Table) -> String {
        let name = "INDEX " + SQLServerScriptText.quote(index.name)
        if index.isColumnstore { return name + " CLUSTERED COLUMNSTORE" }
        if index.isHash {
            return name + " NONCLUSTERED HASH (" + keyList(index, directions: false, table: table) + ")"
                + (index.bucketCount.map { " WITH (BUCKET_COUNT = \($0))" } ?? "")
        }
        return name + (index.isUnique ? " UNIQUE" : "") + " NONCLUSTERED (" + keyList(index, directions: true, table: table) + ")"
    }

    /// `[a], [b] DESC`: an index’s keys, a graph table’s own columns written as `$node_id`, `$from_id` and `$to_id`.
    static func keyList(_ index: Table.Index, directions: Bool, table: Table) -> String {
        columnList(index.keys.map { ($0.name, directions && $0.isDescending) }, table: table)
    }

    private static func columnList(_ columns: [(name: String, descending: Bool)], table: Table) -> String {
        var written: [String] = []
        for column in columns {
            let text = graphName(column.name, table: table) ?? SQLServerScriptText.quote(column.name)
            let entry = text + (column.descending ? " DESC" : "")
            if !written.contains(entry) { written.append(entry) }
        }
        return written.joined(separator: ", ")
    }

    /// The pseudo-column a graph table’s own column stands for in an index; nil for a column people declared.
    private static func graphName(_ name: String, table: Table) -> String? {
        guard table.isNode || table.isEdge, let column = table.columns.first(where: { $0.name == name }), column.isGraphColumn else { return nil }
        switch column.graphType {
        case 1, 2: return table.isEdge ? "$edge_id" : "$node_id"
        case 3, 4, 5: return "$from_id"
        default: return "$to_id"
        }
    }

    /// The index a graph table makes for itself on its ID, which a script leaves to the server.
    private static func isGraphIndex(_ index: Table.Index, table: Table) -> Bool {
        guard table.isNode || table.isEdge, index.isUnique else { return false }
        let columns = index.keys.compactMap { key in table.columns.first { $0.name == key.name } }
        return !columns.isEmpty && columns.allSatisfy { $0.graphType == 1 }
    }

    // MARK: Storage

    /// `ON [filegroup]` or `ON [scheme]([column])` for the table, when it isn’t the default filegroup; nil on Azure SQL
    /// Database and for memory-optimized tables.
    static func tableDataSpace(_ table: Table, context: SQLServerScriptContext) -> String? {
        guard context.target.hasFilegroups, !table.isMemoryOptimized, let space = table.dataSpace else { return nil }
        if table.dataSpaceType == "PS" {
            guard let column = table.clusteredIndex?.partitionColumn ?? table.heapPartitionColumn else { return nil }
            return "ON \(SQLServerScriptText.quote(space))(\(SQLServerScriptText.quote(column)))"
        }
        if space == "PRIMARY", (table.defaultFilegroup ?? "PRIMARY") == "PRIMARY" { return nil }
        return "ON " + SQLServerScriptText.quote(space)
    }

    /// The filegroup of the table’s large values, when it differs from the table’s.
    static func textImageSpace(_ table: Table, context: SQLServerScriptContext) -> String? {
        guard context.target.hasFilegroups, !table.isMemoryOptimized, table.dataSpaceType != "PS", let lob = table.lobSpace else { return nil }
        return lob == (table.dataSpace ?? "PRIMARY") ? nil : lob
    }

    /// The FILESTREAM filegroup, when the table has FILESTREAM columns.
    static func filestreamSpace(_ table: Table, context: SQLServerScriptContext) -> String? {
        guard context.target.hasFilegroups, let space = table.filestreamSpace, table.columns.contains(where: \.isFileStream) || table.isFileTable else {
            return nil
        }
        return space
    }

    /// An index’s data space, when it isn’t where the index would go by itself (the table’s filegroup, or the table’s
    /// partition scheme on the same column).
    static func indexDataSpace(_ index: Table.Index, table: Table, context: SQLServerScriptContext) -> String? {
        guard context.target.hasFilegroups, !table.isMemoryOptimized, let space = index.dataSpace else { return nil }
        let tablePartitionColumn = table.clusteredIndex?.partitionColumn ?? table.heapPartitionColumn
        if index.dataSpaceType == "PS" {
            guard let column = index.partitionColumn else { return nil }
            if space == table.dataSpace, column == tablePartitionColumn { return nil }
            return "ON \(SQLServerScriptText.quote(space))(\(SQLServerScriptText.quote(column)))"
        }
        if let tableSpace = table.dataSpace, table.dataSpaceType != "PS", space == tableSpace { return nil }
        if table.dataSpace == nil, space == "PRIMARY", (table.defaultFilegroup ?? "PRIMARY") == "PRIMARY" { return nil }
        if table.source == .tableType { return nil }
        return "ON " + SQLServerScriptText.quote(space)
    }

    /// The table’s WITH options: the heap’s compression, system versioning, ledger and memory optimization.
    static func tableOptions(_ table: Table, context: SQLServerScriptContext) -> [String] {
        var options: [String] = []
        if table.clusteredIndex == nil, !table.isMemoryOptimized {
            options += compressionOptions(indexID: 0, table: table, context: context, isColumnstore: false)
        }
        if table.isSystemVersioned, let history = table.history {
            var versioning = "HISTORY_TABLE = " + history.sql
            if context.target.hasHistoryRetention, let period = table.historyRetention, period > 0,
               let unit = table.historyRetentionUnit?.uppercased(), unit != "INFINITE" {
                versioning += ", HISTORY_RETENTION_PERIOD = \(period) \(unit)\(period == 1 ? "" : "S")"
            }
            options.append("SYSTEM_VERSIONING = ON (\(versioning))")
        }
        if table.isLedger, context.target.hasSQLServer2022Features {
            var ledger: [String] = []
            if table.ledgerType == 3 { ledger.append("APPEND_ONLY = ON") }
            if let view = table.ledgerView {
                let names = [(1, "TRANSACTION_ID_COLUMN_NAME"), (2, "SEQUENCE_NUMBER_COLUMN_NAME"), (3, "OPERATION_TYPE_COLUMN_NAME"),
                             (4, "OPERATION_TYPE_DESC_COLUMN_NAME")]
                let viewColumns = names.compactMap { type, option in table.ledgerViewColumns[type].map { "\(option) = \(SQLServerScriptText.quote($0))" } }
                ledger.append("LEDGER_VIEW = " + view.sql + (viewColumns.isEmpty ? "" : " (" + viewColumns.joined(separator: ", ") + ")"))
            }
            options.append("LEDGER = ON" + (ledger.isEmpty ? "" : " (" + ledger.joined(separator: ", ") + ")"))
        }
        if table.isMemoryOptimized {
            options.append("MEMORY_OPTIMIZED = ON")
            if table.durability.uppercased() != "SCHEMA_AND_DATA" { options.append("DURABILITY = " + table.durability.uppercased()) }
        }
        return options
    }

    /// DATA_COMPRESSION (and XML_COMPRESSION) for an index’s partitions: one option when every partition is the same,
    /// else `ON PARTITIONS (…)` per kind; nothing for the default.
    static func compressionOptions(indexID: Int, table: Table, context: SQLServerScriptContext, isColumnstore: Bool) -> [String] {
        let partitions = table.partitions.filter { $0.indexID == indexID }
        guard !partitions.isEmpty else { return [] }
        var options: [String] = []
        let defaultCompression = isColumnstore ? "COLUMNSTORE" : "NONE"
        let compressed = partitions.filter { $0.compression.uppercased() != defaultCompression }
        if !compressed.isEmpty {
            let kinds = Dictionary(grouping: compressed, by: { $0.compression.uppercased() })
            if partitions.count == 1 || (compressed.count == partitions.count && kinds.count == 1) {
                options.append("DATA_COMPRESSION = " + compressed[0].compression.uppercased())
            } else {
                for kind in kinds.keys.sorted() {
                    let numbers = (kinds[kind] ?? []).map(\.number).sorted().map(String.init).joined(separator: ", ")
                    options.append("DATA_COMPRESSION = \(kind) ON PARTITIONS (\(numbers))")
                }
            }
        }
        if context.target.hasSQLServer2022Features {
            let xml = partitions.filter { $0.xmlCompression?.uppercased() == "ON" }
            if !xml.isEmpty {
                if xml.count == partitions.count {
                    options.append("XML_COMPRESSION = ON")
                } else {
                    options.append("XML_COMPRESSION = ON ON PARTITIONS (" + xml.map { String($0.number) }.joined(separator: ", ") + ")")
                }
            }
        }
        return options
    }

    /// An index’s options that differ from the defaults: padding, fill factor, duplicate keys, statistics, locks,
    /// sequential keys and compression.
    static func indexOptions(_ index: Table.Index, table: Table, context: SQLServerScriptContext, building: Bool) -> [String] {
        var options: [String] = []
        if index.isPadded { options.append("PAD_INDEX = ON") }
        if index.fillFactor > 0 { options.append("FILLFACTOR = \(index.fillFactor)") }
        if index.ignoreDuplicateKeys { options.append("IGNORE_DUP_KEY = ON") }
        if index.noRecompute { options.append("STATISTICS_NORECOMPUTE = ON") }
        if index.isIncremental { options.append("STATISTICS_INCREMENTAL = ON") }
        if !index.allowsRowLocks { options.append("ALLOW_ROW_LOCKS = OFF") }
        if !index.allowsPageLocks { options.append("ALLOW_PAGE_LOCKS = OFF") }
        if index.optimizeForSequentialKey, context.target.hasSequentialKey { options.append("OPTIMIZE_FOR_SEQUENTIAL_KEY = ON") }
        if table.source != .tableType {
            options += compressionOptions(indexID: index.id, table: table, context: context, isColumnstore: false)
        }
        return options
    }

    // MARK: Indexes and statistics

    /// The statements that make an index (and disable it, when it is), guarded when the script runs again.
    static func createIndex(_ index: Table.Index, table: Table, context: SQLServerScriptContext) -> [String] {
        let on = table.qualifiedName.sql
        let statement: String
        if index.isXML {
            guard let xml = xmlIndex(index, table: table, context: context) else {
                return [SQLServerScriptText.comment("The selective XML index \(SQLServerScriptText.quote(index.name)) on \(on) isn’t scripted.")]
            }
            statement = xml
        } else if index.isSpatial {
            statement = spatialIndex(index, table: table, context: context)
        } else if index.isColumnstore {
            statement = columnstoreIndex(index, table: table, context: context)
        } else if table.vectorIndexes[index.id] != nil || index.typeDescription.uppercased().contains("VECTOR") {
            statement = vectorIndex(index, table: table)
        } else if table.jsonIndexes[index.id] != nil || index.typeDescription.uppercased().contains("JSON") {
            statement = jsonIndex(index, table: table)
        } else {
            var text = "CREATE " + (index.isUnique ? "UNIQUE " : "") + (index.isClustered ? "CLUSTERED" : "NONCLUSTERED")
                + " INDEX \(SQLServerScriptText.quote(index.name)) ON \(on) (\(keyList(index, directions: true, table: table)))"
            let included = index.included
            if !included.isEmpty { text += "\nINCLUDE (" + columnList(included.map { ($0.name, false) }, table: table) + ")" }
            if let filter = index.filter { text += "\nWHERE " + filter }
            let options = indexOptions(index, table: table, context: context, building: true)
            if !options.isEmpty { text += "\nWITH (" + options.joined(separator: ", ") + ")" }
            if let space = indexDataSpace(index, table: table, context: context) { text += "\n" + space }
            statement = text + ";"
        }
        var statements = [guardIndex(statement, index: index, table: table, context: context)]
        if index.isDisabled { statements.append("ALTER INDEX \(SQLServerScriptText.quote(index.name)) ON \(on) DISABLE;") }
        return statements
    }

    private static func guardIndex(_ statement: String, index: Table.Index, table: Table, context: SQLServerScriptContext) -> String {
        guard context.options.checkExistence else { return statement }
        let condition = "NOT EXISTS (SELECT 1 FROM sys.indexes WHERE object_id = OBJECT_ID(\(SQLServerScriptText.literal(table.qualifiedName.sql))) "
            + "AND name = \(SQLServerScriptText.literal(index.name)))"
        return SQLServerScriptStatements.guarded(condition, statement)
    }

    private static func xmlIndex(_ index: Table.Index, table: Table, context: SQLServerScriptContext) -> String? {
        guard let column = index.columns.first?.name, let type = index.xmlIndexType, type <= 1 else { return nil }
        let on = table.qualifiedName.sql
        var text: String
        if type == 0 {
            text = "CREATE PRIMARY XML INDEX \(SQLServerScriptText.quote(index.name)) ON \(on) (\(SQLServerScriptText.quote(column)))"
        } else {
            guard let primary = index.primaryXMLIndex else { return nil }
            text = "CREATE XML INDEX \(SQLServerScriptText.quote(index.name)) ON \(on) (\(SQLServerScriptText.quote(column)))\n"
                + "USING XML INDEX \(SQLServerScriptText.quote(primary)) FOR \(index.secondaryXMLType?.uppercased() ?? "PATH")"
        }
        let options = indexOptions(index, table: table, context: context, building: true)
        if !options.isEmpty { text += "\nWITH (" + options.joined(separator: ", ") + ")" }
        return text + ";"
    }

    private static func spatialIndex(_ index: Table.Index, table: Table, context: SQLServerScriptContext) -> String {
        let column = index.columns.first?.name ?? ""
        let scheme = index.tessellation?.uppercased() ?? "GEOMETRY_AUTO_GRID"
        var text = "CREATE SPATIAL INDEX \(SQLServerScriptText.quote(index.name)) ON \(table.qualifiedName.sql) (\(SQLServerScriptText.quote(column)))\n"
            + "USING \(scheme)"
        var options: [String] = []
        if scheme.hasPrefix("GEOMETRY"), index.boundingBox.count == 4 {
            options.append("BOUNDING_BOX = (" + index.boundingBox.joined(separator: ", ") + ")")
        }
        if !scheme.contains("AUTO"), index.gridLevels.count == 4 {
            options.append("GRIDS = (" + index.gridLevels.enumerated().map { "LEVEL_\($0.offset + 1) = \($0.element.uppercased())" }.joined(separator: ", ") + ")")
        }
        if let cells = index.cellsPerObject { options.append("CELLS_PER_OBJECT = \(cells)") }
        options += indexOptions(index, table: table, context: context, building: true)
        text += "\nWITH (" + options.joined(separator: ", ") + ")"
        if let space = indexDataSpace(index, table: table, context: context) { text += "\n" + space }
        return text + ";"
    }

    private static func columnstoreIndex(_ index: Table.Index, table: Table, context: SQLServerScriptContext) -> String {
        let name = SQLServerScriptText.quote(index.name)
        var text = index.isClustered
            ? "CREATE CLUSTERED COLUMNSTORE INDEX \(name) ON \(table.qualifiedName.sql)"
            : "CREATE NONCLUSTERED COLUMNSTORE INDEX \(name) ON \(table.qualifiedName.sql) (" + columnList(index.columns.map { ($0.name, false) }, table: table) + ")"
        let ordered = index.columns.filter { $0.columnstoreOrder > 0 }.sorted { $0.columnstoreOrder < $1.columnstoreOrder }
        if !ordered.isEmpty, context.target.hasSQLServer2022Features {
            text += "\nORDER (" + columnList(ordered.map { ($0.name, false) }, table: table) + ")"
        }
        if let filter = index.filter { text += "\nWHERE " + filter }
        var options: [String] = []
        if let delay = index.compressionDelay, delay > 0 { options.append("COMPRESSION_DELAY = \(delay)") }
        options += compressionOptions(indexID: index.id, table: table, context: context, isColumnstore: true)
        if !options.isEmpty { text += "\nWITH (" + options.joined(separator: ", ") + ")" }
        if let space = indexDataSpace(index, table: table, context: context) { text += "\n" + space }
        return text + ";"
    }

    private static func vectorIndex(_ index: Table.Index, table: Table) -> String {
        let column = index.columns.first?.name ?? ""
        let row = table.vectorIndexes[index.id]
        var options: [String] = []
        if let metric = row?.optional("distance_metric") ?? row?.optional("metric") { options.append("METRIC = " + SQLServerScriptText.plainLiteral(metric.lowercased())) }
        if let type = row?.optional("vector_index_type") ?? row?.optional("type_desc") ?? row?.optional("index_type") {
            options.append("TYPE = " + SQLServerScriptText.plainLiteral(type))
        }
        return "CREATE VECTOR INDEX \(SQLServerScriptText.quote(index.name)) ON \(table.qualifiedName.sql) (\(SQLServerScriptText.quote(column)))"
            + (options.isEmpty ? "" : "\nWITH (" + options.joined(separator: ", ") + ")") + ";"
    }

    private static func jsonIndex(_ index: Table.Index, table: Table) -> String {
        let column = index.columns.first?.name ?? ""
        var text = "CREATE JSON INDEX \(SQLServerScriptText.quote(index.name)) ON \(table.qualifiedName.sql) (\(SQLServerScriptText.quote(column)))"
        if let paths = table.jsonIndexPaths[index.id], !paths.isEmpty {
            text += "\nFOR (" + paths.map(SQLServerScriptText.plainLiteral).joined(separator: ", ") + ")"
        }
        if let row = table.jsonIndexes[index.id], row.bool("optimize_for_array_search") {
            text += "\nWITH (OPTIMIZE_FOR_ARRAY_SEARCH = ON)"
        }
        return text + ";"
    }

    /// CREATE STATISTICS for statistics made by hand.
    static func statistic(_ statistic: Table.Statistic, table: Table, context: SQLServerScriptContext) -> String {
        var text = "CREATE STATISTICS \(SQLServerScriptText.quote(statistic.name)) ON \(table.qualifiedName.sql) ("
            + statistic.columns.map(SQLServerScriptText.quote).joined(separator: ", ") + ")"
        if let filter = statistic.filter { text += "\nWHERE " + filter }
        var options: [String] = []
        if statistic.noRecompute { options.append("NORECOMPUTE") }
        if statistic.isIncremental { options.append("INCREMENTAL = ON") }
        if statistic.autoDrop, context.target.hasSQLServer2022Features { options.append("AUTO_DROP = ON") }
        if !options.isEmpty { text += "\nWITH " + options.joined(separator: ", ") }
        text += ";"
        guard context.options.checkExistence else { return text }
        let condition = "NOT EXISTS (SELECT 1 FROM sys.stats WHERE object_id = OBJECT_ID(\(SQLServerScriptText.literal(table.qualifiedName.sql))) "
            + "AND name = \(SQLServerScriptText.literal(statistic.name)))"
        return SQLServerScriptStatements.guarded(condition, text)
    }

    // MARK: Constraints

    /// What `ON DELETE` and `ON UPDATE` say for a `sys.foreign_keys` action; nil for NO ACTION.
    static func referentialAction(_ action: Int) -> String? {
        switch action {
        case 1: "CASCADE"
        case 2: "SET NULL"
        case 3: "SET DEFAULT"
        default: nil
        }
    }

    /// ALTER TABLE … ADD CONSTRAINT … FOREIGN KEY, then NOCHECK when it’s disabled.
    static func foreignKey(_ key: Table.ForeignKey, table: Table, context: SQLServerScriptContext) -> [String] {
        let tableName = table.qualifiedName.sql
        let named = !key.isSystemNamed || context.options.checkExistence || key.isDisabled
        var text = "ALTER TABLE \(tableName)" + (key.isNotTrusted ? " WITH NOCHECK" : "") + " ADD "
            + (named ? "CONSTRAINT \(SQLServerScriptText.quote(key.name)) " : "")
            + "FOREIGN KEY (" + key.columns.map(SQLServerScriptText.quote).joined(separator: ", ") + ")\n"
            + "    REFERENCES \(key.referenced.sql) (" + key.referencedColumns.map(SQLServerScriptText.quote).joined(separator: ", ") + ")"
        if let action = referentialAction(key.deleteAction) { text += "\n    ON DELETE " + action }
        if let action = referentialAction(key.updateAction) { text += "\n    ON UPDATE " + action }
        if key.isNotForReplication, !context.target.isAzureSQLDatabase { text += "\n    NOT FOR REPLICATION" }
        text += ";"
        if context.options.checkExistence {
            text = SQLServerScriptStatements.guarded(
                SQLServerScriptStatements.objectMissing(SQLServerQualifiedName(schema: table.schema, name: key.name), type: "F"), text)
        }
        var statements = [text]
        if key.isDisabled { statements.append("ALTER TABLE \(tableName) NOCHECK CONSTRAINT \(SQLServerScriptText.quote(key.name));") }
        return statements
    }

    /// ALTER TABLE … ADD CONSTRAINT … CHECK, then NOCHECK when it’s disabled.
    static func check(_ check: Table.Check, table: Table, context: SQLServerScriptContext) -> [String] {
        let tableName = table.qualifiedName.sql
        let named = !check.isSystemNamed || context.options.checkExistence || check.isDisabled
        var text = "ALTER TABLE \(tableName)" + (check.isNotTrusted ? " WITH NOCHECK" : "") + " ADD "
            + (named ? "CONSTRAINT \(SQLServerScriptText.quote(check.name)) " : "") + "CHECK "
            + (check.isNotForReplication && !context.target.isAzureSQLDatabase ? "NOT FOR REPLICATION " : "")
            + SQLServerScriptText.parenthesized(check.definition) + ";"
        if context.options.checkExistence {
            text = SQLServerScriptStatements.guarded(
                SQLServerScriptStatements.objectMissing(SQLServerQualifiedName(schema: table.schema, name: check.name), type: "C"), text)
        }
        var statements = [text]
        if check.isDisabled { statements.append("ALTER TABLE \(tableName) NOCHECK CONSTRAINT \(SQLServerScriptText.quote(check.name));") }
        return statements
    }

    /// An edge table’s CONNECTION constraint.
    static func edgeConstraint(_ constraint: Table.EdgeConstraint, table: Table, context: SQLServerScriptContext) -> String {
        let clauses = constraint.clauses.map { $0.from.sql + " TO " + $0.to.sql }.joined(separator: ", ")
        var text = "ALTER TABLE \(table.qualifiedName.sql) ADD CONSTRAINT \(SQLServerScriptText.quote(constraint.name)) CONNECTION (\(clauses))"
            + (constraint.deleteAction == 1 ? " ON DELETE CASCADE" : "") + ";"
        if context.options.checkExistence {
            text = SQLServerScriptStatements.guarded(
                SQLServerScriptStatements.objectMissing(SQLServerQualifiedName(schema: table.schema, name: constraint.name), type: "EC"), text)
        }
        return text
    }

    /// Rules and default objects bound to the table’s columns. A procedure’s argument takes no expression, so a name
    /// a literal can’t hold in one piece goes in one of `variables`, which the batch declares first.
    static func bindings(_ table: Table, variables: inout TSQLVariables) -> [String] {
        var statements: [String] = []
        for column in table.columns where column.boundRule != nil || column.boundDefault != nil {
            let target = variables.text(table.qualifiedName.sql + "." + SQLServerScriptText.quote(column.name))
            if let rule = column.boundRule {
                statements.append("EXEC sys.sp_bindrule @rulename = \(variables.text(rule.sql)), @objname = \(target);")
            }
            if let boundDefault = column.boundDefault {
                statements.append("EXEC sys.sp_bindefault @defname = \(variables.text(boundDefault.sql)), @objname = \(target);")
            }
        }
        return statements
    }

    /// Why the table can’t be scripted, as a sentence: text CREATE TABLE takes only quoted (a FileTable’s directory, an
    /// external table’s location and remote names) that a literal can’t hold in one piece. Nil when it can.
    static func quotedOnlyProblem(_ table: Table) -> String? {
        let name = table.qualifiedName.display
        if let directory = table.fileTableDirectory,
           let problem = SQLServerScriptText.quotedOnlyProblem(directory, "The FileTable directory of “\(name)”", takes: "a FileTable’s directory") {
            return problem
        }
        guard let external = table.external else { return nil }
        let places: [(text: String?, subject: String, takes: String)] = [
            (external.location, "The location of “\(name)”", "an external table’s location"),
            (external.remoteSchema, "The remote schema of “\(name)”", "an external table’s remote schema"),
            (external.remoteObject, "The remote table of “\(name)”", "an external table’s remote table"),
        ]
        return places.lazy.compactMap { item in item.text.flatMap { SQLServerScriptText.quotedOnlyProblem($0, item.subject, takes: item.takes) } }.first
    }

    // MARK: Triggers

    /// A trigger’s batches: its text (or a CLR trigger’s method), then its state and firing order.
    static func trigger(_ trigger: Table.Trigger, table: Table, context: SQLServerScriptContext) -> [SQLServerScriptBatch] {
        let module = SQLServerModuleDefinition(scope: .schema, objectID: trigger.objectID, schema: table.schema, name: trigger.name,
                                               typeCode: trigger.assembly == nil ? "TR" : "TA", definition: trigger.definition,
                                               usesAnsiNulls: trigger.usesAnsiNulls, usesQuotedIdentifier: trigger.usesQuotedIdentifier,
                                               parent: table.qualifiedName, parentIsView: table.source == .view, isDisabled: trigger.isDisabled,
                                               isInsteadOf: trigger.isInsteadOf, assembly: trigger.assembly, assemblyClass: trigger.assemblyClass,
                                               assemblyMethod: trigger.assemblyMethod, events: trigger.events)
        do {
            var batches = try SQLServerModuleScript.batches(for: module, mode: .create, context: context)
            batches += SQLServerModuleScript.stateBatches(for: module, context: context).map { SQLServerScriptBatch($0) }
            return batches
        } catch {
            return [SQLServerScriptBatch(SQLServerScriptText.comment(error.localizedDescription))]
        }
    }

    // MARK: Extended properties

    /// The extended properties on the table (or view), its columns, its constraints, triggers and indexes.
    static func properties(of table: Table, levelType: String, context: SQLServerScriptContext) -> [String] {
        var parts: [Int: (type: String, name: String)] = [:]
        for key in table.foreignKeys { parts[key.objectID] = ("CONSTRAINT", key.name) }
        for check in table.checks { parts[check.objectID] = ("CONSTRAINT", check.name) }
        for index in table.indexes { if let id = index.constraintObjectID { parts[id] = ("CONSTRAINT", index.name) } }
        for column in table.columns { if let id = column.defaultObjectID, let name = column.defaultName { parts[id] = ("CONSTRAINT", name) } }
        for trigger in table.triggers { parts[trigger.objectID] = ("TRIGGER", trigger.name) }
        let columns = Dictionary(table.columns.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let indexes = Dictionary(table.indexes.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        return table.properties.compactMap { property in
            var part: (type: String, name: String)?
            if property.classCode == 7 {
                guard let index = indexes[property.minorID] else { return nil }
                part = ("INDEX", index)
            } else if property.majorID == table.objectID {
                if property.minorID != 0 {
                    guard let column = columns[property.minorID] else { return nil }
                    part = ("COLUMN", column)
                }
            } else if let owned = parts[property.majorID], property.minorID == 0 {
                part = owned
            } else {
                return nil
            }
            let levels = SQLServerScriptStatements.PropertyLevels.object(schema: table.schema, type: levelType, name: table.name, part: part)
            return SQLServerScriptStatements.addProperty(property.name, value: property.value, levels: levels, checkExistence: context.options.checkExistence)
        }
    }

    // MARK: DROP

    /// The statements that drop the table: system versioning turned off first (not for ledger tables, which keep it).
    static func drop(_ table: Table, context: SQLServerScriptContext) throws -> [String] {
        if table.isDroppedLedgerTable || table.ledgerType == 1 {
            throw SQLServerScriptingError(.notScriptable, "“\(table.qualifiedName.display)” belongs to a ledger, and SQL Server doesn’t drop it.")
        }
        var statements: [String] = []
        let name = table.qualifiedName
        if table.isSystemVersioned, !table.isLedger {
            let off = "ALTER TABLE \(name.sql) SET (SYSTEM_VERSIONING = OFF);"
            statements.append(context.options.checkExistence ? SQLServerScriptStatements.guarded(SQLServerScriptStatements.objectExists(name, type: "U"), off) : off)
        }
        if table.isExternal {
            let drop = "DROP EXTERNAL TABLE \(name.sql);"
            statements.append(context.options.checkExistence ? SQLServerScriptStatements.guarded(SQLServerScriptStatements.objectExists(name, type: "U"), drop) : drop)
        } else {
            statements.append(SQLServerScriptStatements.drop("TABLE", name.sql, checkExistence: context.options.checkExistence, target: context.target,
                                                              exists: SQLServerScriptStatements.objectExists(name, type: "U")))
        }
        if table.isSystemVersioned, !table.isLedger, let history = table.history {
            statements.append(SQLServerScriptText.comment("The history table \(history.sql) stays, as an ordinary table."))
        }
        if table.isLedger {
            statements.append(SQLServerScriptText.comment("SQL Server keeps a dropped ledger table, renamed, so its history can still be verified."))
        }
        return statements
    }
}
