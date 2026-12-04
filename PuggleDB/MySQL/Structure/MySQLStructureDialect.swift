import Foundation
import PuggleDBKit

/// What MySQL adds to the shared structure area (`RelationalStructureDialect`): a table's edits planned from the table
/// as the server has it now (`MySQLScripting.changePlan`: one ALTER TABLE with the fastest algorithm MySQL allows,
/// INSTANT, INPLACE or COPY, named first in the review with what it means), changes run one statement at a time on a
/// connection of their own (MySQL commits structure changes as they run), a table's storage and options (engine, row
/// format, sizes, AUTO_INCREMENT, character set, statistics, partitions) with the settings that can change, an index's
/// facts and its visibility, and diagrams read in four queries.
///
/// MySQL keeps no statistics objects (its histograms are Table ▸ Analyze Table…'s), can't turn a trigger off, and has no
/// sequences, synonyms or alias types.
nonisolated extension MySQLDialect: RelationalStructureDialect {
    func structurePlan(_ edits: [RelationalTableEdit], for table: RelationalTableDetails, session: any RelationalSession) async throws
        -> RelationalChangePlan {
        let plan = try await MySQLScripting.changePlan(edits, for: table.object.ref, session: session)
        var relational = plan.relationalPlan
        if let algorithm = plan.algorithm {
            let lock = plan.lock.map { ", LOCK = \($0.rawValue)" } ?? ""
            relational.notes.insert("ALGORITHM = \(algorithm.rawValue)\(lock).", at: 0)
        }
        return relational
    }

    /// Statements in turn on a connection of their own (so `SET FOREIGN_KEY_CHECKS` pairs hold), stopping at the first
    /// that fails; rows changed together run in a transaction.
    func structureChange(_ statements: [String], together: Bool, database: String) -> RelationalChange {
        let trimmed = statements.map(RelationalChange.trimmed).filter { !$0.isEmpty }
        let rowsOnly = together && trimmed.count > 1 && trimmed.allSatisfy(MySQLChangeRunning.changesRowsOnly)
        var change = RelationalChange(dialectStatements: trimmed, mode: rowsOnly ? .together : .eachOnItsOwn, database: database, dialect: self)
        change.usesOwnConnection = true
        return change
    }

    func structureSettings(of table: RelationalTableDetails, session: any RelationalSession) async throws -> RelationalStructureSettings {
        let details = try await MySQLCatalogReader(server: server).mysqlDetails(of: table.object.ref, session: session)
        return MySQLStructureFacts.settings(of: details, server: server)
    }

    var structureHasStatistics: Bool { false }

    func structureStatistics(of table: RelationalObjectRef, session: any RelationalSession) async throws -> [RelationalStatisticInfo] { [] }

    func structureStatistic(_ name: String, of table: RelationalObjectRef, session: any RelationalSession) async throws -> RelationalStatisticDetails {
        throw RelationalStructureError("\(server?.isMariaDB == true ? "MariaDB" : "MySQL") keeps no statistics objects. Its histograms are made with Table ▸ Analyze Table….")
    }

    func structureStatisticsStatements(_ action: RelationalStatisticsAction, on table: RelationalObjectRef) -> [String] { [] }

    func structureIndexSettings(_ index: RelationalIndex, of table: RelationalTableDetails, session: any RelationalSession) async throws
        -> RelationalStructureSettings {
        let details = try await MySQLCatalogReader(server: server).mysqlDetails(of: table.object.ref, session: session)
        return MySQLStructureFacts.indexSettings(index.name, of: details, dialect: self)
    }

    /// MySQL can't turn a trigger off: drop it, or make its body do nothing.
    func structureTriggerStatements(_ trigger: String, of table: RelationalObjectRef, enable: Bool) -> [String]? { nil }

    var structureNewObjectKinds: Set<String> { [] }

    func structureNewObjectStatements(_ draft: RelationalNewObjectDraft) throws -> [String] {
        if server?.isMariaDB == true {
            throw RelationalStructureError("PuggleDB doesn’t make MariaDB’s sequences here: write CREATE SEQUENCE in a console. MariaDB has no synonyms or alias types; use a view for another name.")
        }
        throw RelationalStructureError("MySQL has no sequences, synonyms or alias types. Use an AUTO_INCREMENT column for numbers, and a view for another name.")
    }

    /// MySQL's procedures, functions, triggers and views are made in sheets of their own, so New Object ▸ needs no templates
    /// (a console's Templates have some).
    func structureTemplate(_ kind: String, schema: String, table: RelationalObjectRef?) -> String? { nil }

    /// Scripts are written for the connected server.
    var structureScriptTargets: [RelationalScriptTarget] { [] }

    func structureDiagram(database: String, schema: String?, session: any RelationalSession) async throws -> RelationalDiagramData {
        try await MySQLDiagramReader.diagram(database: database, session: session, dialect: self)
    }
}

extension RelationalStructureFormWords {
    /// MySQL's, Amazon Aurora MySQL's too: a generated column, VIRTUAL or STORED, has a type of its own, the rows already there
    /// get a NOT NULL column's implicit default (0, ''), only a foreign key can leave them unchecked, and InnoDB takes SET
    /// DEFAULT but doesn't carry it out (the change there is refused, as with NO ACTION). A primary key is always PRIMARY, and
    /// a comment can't hold emoji.
    static let mySQL = RelationalStructureFormWords(
        type: "varchar(255)", defaultValue: "A value or an expression, such as 0, 'new' or CURRENT_TIMESTAMP", computed: "Generated from an expression",
        stored: "Store its values (STORED rather than VIRTUAL)", expressionMissing: "Enter the expression the column is generated from.",
        computedColumn: "generated", storedColumn: "generated, stored", numberedColumn: "AUTO_INCREMENT", computedColumnsHaveTypes: true, needsDefault: false,
        uncheckedKinds: [.foreignKey], unchecked: "",
        uncheckedKey: "Without it the key is added with FOREIGN_KEY_CHECKS off: rows already there that refer to no row stay, and only new ones are checked.",
        setsDefaults: false, primaryKeyName: "PRIMARY", commentProblem: MySQLQuoting.commentProblem)

    /// MariaDB's: MySQL's, with sentences that name MariaDB.
    static let mariaDB: RelationalStructureFormWords = {
        var words = RelationalStructureFormWords.mySQL
        let server = MySQLServerInfo(flavor: .mariaDB)
        words.commentProblem = { MySQLQuoting.commentProblem($0, server: server) }
        return words
    }()
}

// MARK: - Storage and options

/// A MySQL table's facts for the Storage and Options sections, and the settings they can change.
nonisolated enum MySQLStructureFacts {
    static func settings(of details: MySQLTableDetails, server: MySQLServerInfo?) -> RelationalStructureSettings {
        var storage: [RelationalStructureFact] = []
        var options: [RelationalStructureFact] = []
        func add(_ list: inout [RelationalStructureFact], _ group: String, _ title: String, _ value: String?, help: String? = nil) {
            guard let value, !value.isEmpty else { return }
            list.append(RelationalStructureFact(group: group, title: title, value: value, help: help))
        }
        func bytes(_ value: Int64?) -> String? { value.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } }
        if let view = details.view {
            add(&options, "View", "Algorithm", view.algorithm)
            add(&options, "View", "Definer", view.definer)
            add(&options, "View", "Runs with", view.securityType == "INVOKER" ? "The privileges of whoever uses it (INVOKER)" : "Its definer’s privileges (DEFINER)")
            add(&options, "View", "Check option", view.checkOption == "NONE" ? "None" : view.checkOption)
            add(&options, "View", "Updatable", view.isUpdatable ? "Yes" : "No")
            return RelationalStructureSettings(options: options)
        }
        let table = details.options
        add(&storage, "Storage", "Engine", table.engine)
        add(&storage, "Storage", "Row format", table.rowFormat)
        add(&storage, "Storage", "Rows (estimated)", details.estimatedRows.map { $0.formatted() }, help: "InnoDB’s estimate, as of its last statistics.")
        add(&storage, "Storage", "Average row", bytes(details.averageRowLength))
        add(&storage, "Storage", "Data", bytes(details.dataLength))
        add(&storage, "Storage", "Indexes", bytes(details.indexLength))
        add(&storage, "Storage", "Free space", bytes(details.dataFree), help: "Space the table holds but doesn’t use; Optimize Table gives it back.")
        add(&storage, "Storage", "Next AUTO_INCREMENT", table.autoIncrement.map { $0.formatted() })
        add(&storage, "Storage", "Tablespace", table.tablespace)
        add(&storage, "Storage", "Key block size", table.keyBlockSize.map(String.init))
        add(&storage, "Storage", "Compression", table.compression)
        add(&storage, "Storage", "Encryption", table.encryption)
        add(&storage, "Storage", "Created", details.createTime)
        add(&storage, "Storage", "Last changed", details.updateTime)
        add(&storage, "Storage", "Instant changes", details.rowVersions.map { "\($0) of \(MySQLTableDetails.maximumRowVersions)" },
            help: "Columns added or dropped instantly since the table was last rebuilt; at the limit, the next change rebuilds it.")
        if let partitioning = details.partitioning {
            add(&storage, "Partitions", "Partitioned by", partitioning.summary)
            for partition in partitioning.partitions {
                let rows = partition.estimatedRows.map { "\($0.formatted()) rows" }
                let size = bytes(partition.dataLength)
                add(&storage, "Partitions", partition.name, [partition.description, rows, size].compactMap { $0 }.joined(separator: " · "))
            }
        }
        add(&options, "Text", "Character set", table.characterSet)
        add(&options, "Text", "Collation", table.collation)
        add(&options, "Statistics", "Kept on disk", table.statsPersistent.map(Self.statisticsWords))
        add(&options, "Statistics", "Recalculated automatically", table.statsAutoRecalc.map(Self.statisticsWords))
        add(&options, "Statistics", "Pages sampled", table.statsSamplePages)
        for (key, value) in table.otherOptions.sorted(by: { $0.key < $1.key }) { add(&options, "Other", key, value) }

        var settings: [RelationalStructureSetting] = []
        if table.isInnoDB {
            func choice(_ id: String, _ title: String, _ change: (inout MySQLTableOptions) -> Void) -> RelationalStructureSetting.Choice {
                var new = table
                change(&new)
                return .init(id: id, title: title, statements: MySQLScripting.optionsPlan(from: table, to: new, for: details, server: server).statements)
            }
            let rowFormats = ["DYNAMIC", "COMPACT", "REDUNDANT", "COMPRESSED"]
            let current = (table.rowFormat ?? "DYNAMIC").uppercased()
            settings.append(RelationalStructureSetting(
                id: "rowFormat", place: .storage, group: "Storage", title: "Row format", help: "How InnoDB lays out each row on its pages.",
                current: current, choices: rowFormats.map { format in choice(format, format.capitalized) { $0.rowFormat = format } }, runsAlone: true,
                note: "Changing it rebuilds the table, which takes time and free space for a big table."))
            for (id, title, keyPath) in [("statsPersistent", "Keep statistics on disk", \MySQLTableOptions.statsPersistent),
                                          ("statsAutoRecalc", "Recalculate statistics automatically", \MySQLTableOptions.statsAutoRecalc)] {
                let value = table[keyPath: keyPath]?.uppercased() ?? "DEFAULT"
                settings.append(RelationalStructureSetting(
                    id: id, group: "Statistics", title: title, current: value == "1" || value == "0" ? value : "DEFAULT",
                    choices: [choice("DEFAULT", "As the server does") { $0[keyPath: keyPath] = "DEFAULT" },
                              choice("1", "Yes") { $0[keyPath: keyPath] = "1" }, choice("0", "No") { $0[keyPath: keyPath] = "0" }],
                    runsAlone: true))
            }
        }
        return RelationalStructureSettings(storage: storage, options: options, settings: settings)
    }

    /// STATS_PERSISTENT and STATS_AUTO_RECALC in words.
    private static func statisticsWords(_ value: String) -> String {
        switch value.uppercased() {
        case "1": "Yes"
        case "0": "No"
        default: "As the server does"
        }
    }

    /// An index's facts (type, uniqueness, visibility, its parts with prefixes, expressions and order, their
    /// cardinality) and its visibility as a setting (not the primary key's: it's always visible).
    static func indexSettings(_ name: String, of details: MySQLTableDetails, dialect: MySQLDialect) -> RelationalStructureSettings {
        guard let index = details.facts(ofIndex: name) else { return RelationalStructureSettings() }
        var facts = [RelationalStructureFact(group: "Index", title: "Type", value: index.type),
                     RelationalStructureFact(group: "Index", title: "Unique", value: index.isUnique ? "Yes" : "No"),
                     RelationalStructureFact(group: "Index", title: "Visible to the optimizer", value: index.isVisible ? "Yes" : "No")]
        if let comment = index.comment, !comment.isEmpty { facts.append(RelationalStructureFact(group: "Index", title: "Comment", value: comment)) }
        for (position, part) in index.parts.enumerated() {
            var words = part.column.map(dialect.quoteIdentifier) ?? "(" + (part.expression ?? "") + ")"
            if let prefix = part.prefixLength { words += " (first \(prefix) characters)" }
            if part.isDescending { words += " DESC" }
            if let cardinality = part.cardinality { words += " · ~\(cardinality.formatted()) distinct" }
            facts.append(RelationalStructureFact(group: "Parts", title: "Part \(position + 1)", value: words))
        }
        var settings: [RelationalStructureSetting] = []
        if !index.isPrimary {
            let alter = "ALTER TABLE \(MySQLNames.qualified(details.details.object.ref)) ALTER INDEX \(MySQLNames.quote(name)) "
            settings.append(RelationalStructureSetting(
                id: "visible", group: "Index", title: "Visible to the optimizer",
                help: "An invisible index is kept up to date but never used: a way to see whether queries still need it before dropping it.",
                current: index.isVisible ? "visible" : "invisible",
                choices: [.init(id: "visible", title: "Visible", statements: [alter + "VISIBLE"]),
                          .init(id: "invisible", title: "Invisible", statements: [alter + "INVISIBLE"])],
                runsAlone: true))
        }
        return RelationalStructureSettings(options: facts, settings: settings)
    }
}

// MARK: - Diagrams

/// A database's diagram from `information_schema` in four queries: its tables, their columns, their foreign keys and
/// their unique keys (which tell one-to-one keys from many-to-one).
nonisolated enum MySQLDiagramReader {
    static func diagram(database: String, session: any RelationalSession, dialect: MySQLDialect) async throws -> RelationalDiagramData {
        let name = dialect.stringLiteral(database)
        // MariaDB's system-versioned tables are a type of their own.
        let isTable = dialect.server?.isMariaDB == true ? "IN ('BASE TABLE', 'SYSTEM VERSIONED')" : "= 'BASE TABLE'"
        let tablesSQL = """
            SELECT TABLE_NAME AS name, TABLE_ROWS AS row_count, TABLE_COMMENT AS comment, ENGINE AS engine, CREATE_OPTIONS AS options
            FROM information_schema.TABLES WHERE TABLE_SCHEMA = \(name) AND TABLE_TYPE \(isTable) ORDER BY TABLE_NAME
            """
        let columnsSQL = """
            SELECT c.TABLE_NAME AS tbl, c.COLUMN_NAME AS name, c.COLUMN_TYPE AS type, c.IS_NULLABLE AS nullable, c.COLUMN_KEY AS col_key, c.EXTRA AS extra
            FROM information_schema.COLUMNS AS c
            JOIN information_schema.TABLES AS t ON t.TABLE_SCHEMA = c.TABLE_SCHEMA AND t.TABLE_NAME = c.TABLE_NAME AND t.TABLE_TYPE \(isTable)
            WHERE c.TABLE_SCHEMA = \(name) ORDER BY c.TABLE_NAME, c.ORDINAL_POSITION
            """
        let keysSQL = """
            SELECT k.TABLE_NAME AS tbl, k.CONSTRAINT_NAME AS name, k.COLUMN_NAME AS col, k.REFERENCED_TABLE_SCHEMA AS ref_db,
                k.REFERENCED_TABLE_NAME AS ref_tbl, k.REFERENCED_COLUMN_NAME AS ref_col, r.DELETE_RULE AS on_delete
            FROM information_schema.KEY_COLUMN_USAGE AS k
            JOIN information_schema.REFERENTIAL_CONSTRAINTS AS r ON r.CONSTRAINT_SCHEMA = k.CONSTRAINT_SCHEMA AND r.CONSTRAINT_NAME = k.CONSTRAINT_NAME
                AND r.TABLE_NAME = k.TABLE_NAME
            WHERE k.TABLE_SCHEMA = \(name) AND k.REFERENCED_TABLE_NAME IS NOT NULL
            ORDER BY k.TABLE_NAME, k.CONSTRAINT_NAME, k.ORDINAL_POSITION
            """
        let uniqueSQL = """
            SELECT TABLE_NAME AS tbl, INDEX_NAME AS name, COLUMN_NAME AS col FROM information_schema.STATISTICS
            WHERE TABLE_SCHEMA = \(name) AND NON_UNIQUE = 0 AND COLUMN_NAME IS NOT NULL ORDER BY TABLE_NAME, INDEX_NAME, SEQ_IN_INDEX
            """
        let tableRows = try await session.query(tablesSQL, in: "").rows
        let columnRows = try await session.query(columnsSQL, in: "").rows
        let keyRows = try await session.query(keysSQL, in: "").rows
        let uniqueRows = try await session.query(uniqueSQL, in: "").rows

        func ref(_ table: String) -> RelationalObjectRef { RelationalObjectRef(database: database, schema: "", name: table) }
        // Names by their UTF-8: MySQL keeps canonically equivalent names apart, which Swift’s strings take for the same.
        func bytes(_ name: String) -> [UInt8] { Array(name.utf8) }
        // Foreign keys, their columns in order.
        struct Key {
            var table: String, name: String, columns: [String], target: RelationalObjectRef, targetColumns: [String], onDelete: String
        }
        var keys: [Key] = []
        for row in keyRows {
            guard row.count >= 7, let table = row[0], let name = row[1], let column = row[2], let targetTable = row[4] else { continue }
            if let last = keys.last, MySQLQuoting.isSameText(last.table, table), MySQLQuoting.isSameText(last.name, name) {
                keys[keys.count - 1].columns.append(column)
                keys[keys.count - 1].targetColumns.append(row[5] ?? "")
            } else {
                let target = RelationalObjectRef(database: row[3] ?? database, schema: "", name: targetTable)
                keys.append(Key(table: table, name: name, columns: [column], target: target, targetColumns: [row[5] ?? ""], onDelete: row[6] ?? "NO ACTION"))
            }
        }
        var uniqueSets: [[UInt8]: [[UInt8]: Set<[UInt8]>]] = [:]
        for row in uniqueRows {
            guard row.count >= 3, let table = row[0], let index = row[1], let column = row[2] else { continue }
            uniqueSets[bytes(table), default: [:]][bytes(index), default: []].insert(bytes(column))
        }
        var columnsByTable: [[UInt8]: [RelationalDiagramData.Column]] = [:]
        var notNull: [[UInt8]: Set<[UInt8]>] = [:]
        for row in columnRows {
            guard row.count >= 6, let table = row[0], let name = row[1] else { continue }
            let isForeign = keys.contains { MySQLQuoting.isSameText($0.table, table) && $0.columns.contains { MySQLQuoting.isSameText($0, name) } }
            let extra = (row[5] ?? "").lowercased()
            let isNullable = row[3] == "YES"
            if !isNullable { notNull[bytes(table), default: []].insert(bytes(name)) }
            columnsByTable[bytes(table), default: []].append(RelationalDiagramData.Column(
                name: name, typeName: row[2] ?? "", isNullable: isNullable, isPrimaryKey: row[4] == "PRI", isForeignKey: isForeign,
                isIdentity: extra.contains("auto_increment"), isComputed: extra.contains("generated")))
        }
        var tables: [RelationalDiagramData.Table] = []
        for row in tableRows {
            guard let name = row.first ?? nil else { continue }
            var badges: [String] = []
            if let engine = row.count > 3 ? row[3] : nil, engine.caseInsensitiveCompare("InnoDB") != .orderedSame { badges.append(engine) }
            if let options = row.count > 4 ? row[4] : nil, options.lowercased().contains("partitioned") { badges.append("Partitioned") }
            let comment = row.count > 2 ? row[2] : nil
            tables.append(RelationalDiagramData.Table(ref: ref(name), badges: badges, columns: columnsByTable[bytes(name)] ?? [],
                                                      estimatedRows: (row.count > 1 ? row[1] : nil).flatMap { Int64($0) } ?? -1,
                                                      comment: comment?.isEmpty == false ? comment : nil))
        }
        let drawn = Set(tables.map { [bytes($0.ref.database), bytes($0.ref.name)] })
        let relationships = keys.compactMap { key -> RelationalDiagramData.Relationship? in
            guard drawn.contains([bytes(key.target.database), bytes(key.target.name)]) else { return nil }
            let unique = (uniqueSets[bytes(key.table)] ?? [:]).values.contains { $0 == Set(key.columns.map(bytes)) }
            return RelationalDiagramData.Relationship(
                name: key.name, from: ref(key.table), fromColumns: key.columns, to: key.target, toColumns: key.targetColumns, fromIsMany: !unique,
                toIsOptional: !key.columns.allSatisfy { notNull[bytes(key.table)]?.contains(bytes($0)) == true }, isEnforced: true,
                onDelete: RelationalConstraint.Action(rawValue: key.onDelete.uppercased()) ?? .noAction)
        }
        return RelationalDiagramData(database: database, tables: tables, relationships: relationships)
    }
}
