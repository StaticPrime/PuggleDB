import Foundation

extension MySQLCatalogReader {
    // MARK: Details

    /// The object’s columns, keys and constraints, indexes with the statements that make them, triggers, the foreign
    /// keys that point at it, its view definition, sizes and options (`properties`). One that isn’t there throws MySQL’s
    /// “doesn’t exist” error (1146).
    public func details(of object: RelationalObjectRef, session: any RelationalSession) async throws -> RelationalTableDetails {
        try await mysqlDetails(of: object, session: session).details
    }

    /// The object’s details with everything MySQL adds (`MySQLTableDetails`), read one statement at a time on one pooled
    /// connection to its database. The table’s statistics are read fresh, not from the server’s cache. Index sizes and
    /// reads, which need the `mysql` and Performance Schema tables, are left out when the account can’t read them.
    public func mysqlDetails(of object: RelationalObjectRef, session: any RelationalSession) async throws -> MySQLTableDetails {
        let server = serverInfo(session)
        return try await session.withConnection(to: object.database) { connection in
            try await Self.readDetails(object, server: server, on: connection)
        }
    }

    /// Reads one table’s or view’s details on a connection to its database.
    static func readDetails(_ ref: RelationalObjectRef, server: MySQLServerInfo?, on connection: any RelationalConnection) async throws
        -> MySQLTableDetails {
        // MariaDB has no cache of table statistics to skip.
        let cachesStatistics = !isMariaDBServer(server)
        if cachesStatistics { _ = try? await connection.execute(MySQLCatalogSQL.statisticsExpiry(true)) }
        let tableRow = try await connection.query(MySQLCatalogSQL.table(ref)).mySQLCatalogRows.first
        if cachesStatistics { _ = try? await connection.execute(MySQLCatalogSQL.statisticsExpiry(false)) }
        guard let tableRow else { throw MySQLCatalogErrors.missing(ref) }
        let object = try object(tableRow, database: ref.database, sizes: true)
        if object.kind == .sequence { return try await sequenceDetails(object, tableRow: tableRow, on: connection) }
        let columnRows = try await connection.query(MySQLCatalogSQL.columns(in: ref.database, table: ref.name, server: server)).mySQLCatalogRows
        if object.kind == .view {
            return try await viewDetails(object, tableRow: tableRow, columnRows: columnRows, server: server, on: connection)
        }
        return try await tableDetails(object, tableRow: tableRow, columnRows: columnRows, server: server, on: connection)
    }

    /// A table’s details.
    static func tableDetails(_ object: RelationalObject, tableRow: MySQLCatalogRow, columnRows: [MySQLCatalogRow], server: MySQLServerInfo?,
                             on connection: any RelationalConnection) async throws -> MySQLTableDetails {
        let ref = object.ref
        let create = try? await MySQLCreateStatement(result: connection.query(MySQLCatalogSQL.showCreate("TABLE", database: ref.database, name: ref.name)),
                                                     what: "the table’s definition")
        let options = tableOptions(tableRow, create: create)
        let indexRows = try await connection.query(MySQLCatalogSQL.indexes(ref, server: server)).mySQLCatalogRows
        var indexes = MySQLCatalogKeys.indexes(indexRows, table: ref, isInnoDB: options.isInnoDB, shown: create?.indexParts ?? [:], server: server)
        let foreignKeys = MySQLCatalogKeys.foreignKeys(try await connection.query(MySQLCatalogSQL.foreignKeys(in: ref.database, table: ref.name))
            .mySQLCatalogRows, table: ref)
        let referencedBy = MySQLCatalogKeys.references(try await connection.query(MySQLCatalogSQL.referencingKeys(ref)).mySQLCatalogRows)
        var checks: [RelationalConstraint] = []
        if server?.enforcesChecks ?? true {
            checks = MySQLCatalogKeys.checks(try await connection.query(MySQLCatalogSQL.checks(ref, server: server)).mySQLCatalogRows, shown: create?.checkConditions(server: server) ?? [:])
        }
        let triggers = await wholeBodies(MySQLCatalogKeys.triggers(try await connection.query(MySQLCatalogSQL.triggers(in: ref.database, table: ref.name))
            .mySQLCatalogRows, database: ref.database), on: connection)
        var partitioning: MySQLPartitioning?
        if object.traits.contains(.partitioned) {
            partitioning = Self.partitioning(try await connection.query(MySQLCatalogSQL.partitions(ref)).mySQLCatalogRows,
                                             clause: create?.tableParts?.partitioning ?? "")
        }
        var rowVersions: Int?
        if options.isInnoDB, server?.isAtLeast(8, 0, 29) ?? true, isPlainName(ref.database), isPlainName(ref.name) {
            rowVersions = (try? await connection.query(MySQLCatalogSQL.rowVersions(ref)))?.mySQLCatalogRows.first?.int("row_versions")
        }
        if options.isInnoDB, isPlainName(ref.database), isPlainName(ref.name),
           let sizes = try? await connection.query(MySQLCatalogSQL.indexSizes(ref)).mySQLCatalogRows {
            // By the names’ UTF-8, as MySQL tells canonically equivalent names apart.
            let byName = Dictionary(sizes.compactMap { row in row.optional("index_name").map { (Array($0.utf8), row.int64("bytes")) } }, uniquingKeysWith: { first, _ in first })
            for position in indexes.indices { indexes[position].index.size = byName[Array(indexes[position].index.name.utf8)] ?? nil }
        }
        if let reads = try? await connection.query(MySQLCatalogSQL.indexReads(ref)).mySQLCatalogRows {
            let byName = Dictionary(reads.compactMap { row in row.optional("index_name").map { (Array($0.utf8), row.int64("read_count")) } },
                                    uniquingKeysWith: { first, _ in first })
            for position in indexes.indices { indexes[position].index.scans = byName[Array(indexes[position].index.name.utf8)] ?? nil }
        }

        let references = MySQLCatalogColumns.references(foreignKeys)
        let lines = create?.columnLines ?? [:]
        let columns = try columnRows.map { row in
            let name = try row.text("name")
            return try MySQLCatalogColumns.column(row, database: ref.database, references: MySQLCatalogColumns.reference(of: name, in: references),
                                                  line: lines[Array(name.utf8)], server: server)
        }
        // A MariaDB system-versioned table’s keys hold its ROW END column too, which MariaDB adds: they’re shown, and
        // find rows, by the columns they were given.
        let systemVersioning = object.traits.contains(.temporal) ? MySQLSystemVersioning(columns: columns.map(\.facts)) : nil
        let keyIndexes = systemVersioning.map { versioning in
            indexes.map { index, facts in
                var given = facts
                given.parts.removeAll { $0.column.map { MySQLQuoting.isSameName($0, versioning.endColumn) } ?? false }
                return (index: index, facts: given)
            }
        } ?? indexes
        let constraints = MySQLCatalogKeys.keyConstraints(keyIndexes) + foreignKeys + checks
        var mySQL = MySQLTableDetails(
            details: RelationalTableDetails(object: object, columns: columns.map(\.column), constraints: constraints, indexes: indexes.map(\.index),
                                            triggers: triggers.map(MySQLCatalogKeys.relationalTrigger), referencedBy: referencedBy,
                                            tableSize: tableRow.int64("data_length"), indexesSize: tableRow.int64("index_length")),
            options: options, columnFacts: columns.map(\.facts), indexFacts: indexes.map(\.facts), partitioning: partitioning, triggers: triggers,
            createStatement: create?.text ?? "", estimatedRows: tableRow.int64("row_count"), averageRowLength: tableRow.int64("avg_row_length"),
            dataLength: tableRow.int64("data_length"), indexLength: tableRow.int64("index_length"), dataFree: tableRow.int64("data_free"),
            createTime: tableRow.optional("create_time"), updateTime: tableRow.optional("update_time"), rowVersions: rowVersions,
            systemVersioning: systemVersioning)
        mySQL.details.properties = tableProperties(mySQL, createOptions: tableRow.optional("create_options") ?? "")
        if let systemVersioning { mySQL.details.properties.merge(systemVersioning.properties) { $1 } }
        return mySQL
    }

    /// A view’s details: its columns, its query as `SHOW CREATE VIEW` writes it, and its facts.
    static func viewDetails(_ object: RelationalObject, tableRow: MySQLCatalogRow, columnRows: [MySQLCatalogRow], server: MySQLServerInfo?,
                            on connection: any RelationalConnection) async throws -> MySQLTableDetails {
        let ref = object.ref
        let viewRow = try await connection.query(MySQLCatalogSQL.view(ref)).mySQLCatalogRows.first
        let create = try? await MySQLCreateStatement(result: connection.query(MySQLCatalogSQL.showCreate("VIEW", database: ref.database, name: ref.name)),
                                                     what: "the view’s definition")
        let view = MySQLViewInfo(algorithm: create?.viewAlgorithm ?? "UNDEFINED", definer: viewRow?.optional("definer") ?? "",
                                 securityType: viewRow?.optional("security_type") ?? "DEFINER", checkOption: viewRow?.optional("check_option") ?? "NONE",
                                 isUpdatable: viewRow?.bool("is_updatable") ?? false, query: create?.viewQuery ?? "")
        let columns = try columnRows.map { try MySQLCatalogColumns.column($0, database: ref.database, server: server) }
        var properties: [String: String] = ["Algorithm": view.algorithm, "Security": view.securityType, "Check option": view.checkOption,
                                            "Updatable": view.isUpdatable ? "Yes" : "No"]
        if !view.definer.isEmpty { properties["Definer"] = view.definer }
        return MySQLTableDetails(
            details: RelationalTableDetails(object: object, columns: columns.map(\.column), viewDefinition: view.query.isEmpty ? nil : view.query,
                                            properties: properties),
            columnFacts: columns.map(\.facts), view: view, createStatement: create?.text ?? "")
    }

    /// A MariaDB sequence’s details: no columns, its settings (`MySQLSequenceInfo`) as properties, and `SHOW CREATE
    /// SEQUENCE`. The settings need SELECT on the sequence; without it they’re left out.
    static func sequenceDetails(_ object: RelationalObject, tableRow: MySQLCatalogRow, on connection: any RelationalConnection) async throws
        -> MySQLTableDetails {
        let ref = object.ref
        let create = try? await MySQLCreateStatement(result: connection.query(MySQLCatalogSQL.showCreate("SEQUENCE", database: ref.database, name: ref.name)),
                                                     what: "the sequence’s definition")
        let row = (try? await connection.query(MariaDBCatalogSQL.sequence(ref)))?.mySQLCatalogRows.first
        let sequence = row.flatMap { MySQLSequenceInfo(row: $0, createStatement: create?.text) }
        var properties = sequence?.properties ?? [:]
        if let engine = tableRow.optional("engine", emptyIsNil: true) { properties["Engine"] = engine }
        if let comment = tableRow.optional("comment", emptyIsNil: true) { properties["Comment"] = comment }
        return MySQLTableDetails(details: RelationalTableDetails(object: object, columns: [], properties: properties),
                                 options: tableOptions(tableRow, create: nil), createStatement: create?.text ?? "", sequence: sequence)
    }

    /// Triggers with each body `information_schema` gives with a “?” read whole from `SHOW CREATE TRIGGER`: it keeps bodies
    /// in utf8mb3, an emoji as “?”. A body without one costs no query; one that can’t be read stays as it was.
    static func wholeBodies(_ triggers: [MySQLTriggerInfo], on connection: any RelationalConnection) async -> [MySQLTriggerInfo] {
        var whole = triggers
        for index in whole.indices where whole[index].body.unicodeScalars.contains("?") {
            let trigger = whole[index]
            guard let result = try? await connection.query(MySQLCatalogSQL.showCreate("TRIGGER", database: trigger.database, name: trigger.name)),
                  let statement = try? MySQLCreateStatement(result: result, what: "the trigger “\(trigger.name)”"),
                  let text = MySQLStoredProgramText.trigger(statement.text, sqlMode: statement.sqlMode ?? trigger.sqlMode) else { continue }
            whole[index].body = text.body
        }
        return whole
    }

    /// Whether a name is kept by InnoDB as it is (letters, digits and underscores), so its statistics can be found by
    /// name.
    static func isPlainName(_ name: String) -> Bool {
        !name.isEmpty && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }

    // MARK: Options

    /// A table’s options from its row of `information_schema.TABLES` and its `SHOW CREATE TABLE`.
    static func tableOptions(_ row: MySQLCatalogRow, create: MySQLCreateStatement?) -> MySQLTableOptions {
        let collation = row.optional("collation", emptyIsNil: true)
        var options = MySQLTableOptions(engine: row.optional("engine", emptyIsNil: true), rowFormat: row.optional("row_format", emptyIsNil: true)?.uppercased(),
                                        characterSet: collation.map(MySQLCatalogTypeNames.characterSet(ofCollation:)), collation: collation,
                                        comment: row.optional("comment") ?? "", autoIncrement: create?.autoIncrement ?? row.uint64("auto_increment"),
                                        tablespace: create?.tablespace)
        for (key, value) in createOptions(row.optional("create_options") ?? "") {
            switch key {
            case "ROW_FORMAT": options.rowFormat = value.uppercased()
            case "KEY_BLOCK_SIZE": options.keyBlockSize = Int(value)
            case "STATS_PERSISTENT": options.statsPersistent = value
            case "STATS_AUTO_RECALC": options.statsAutoRecalc = value
            case "STATS_SAMPLE_PAGES": options.statsSamplePages = value
            case "COMPRESSION": options.compression = value
            case "ENCRYPTION": options.encryption = value
            case "PARTITIONED": break
            default: options.otherOptions[key] = value
            }
        }
        return options
    }

    /// The options `CREATE_OPTIONS` lists ("row_format=DYNAMIC stats_persistent=1 partitioned COMPRESSION=\"zlib\""), by
    /// upper-case name, quotes taken off; a bare word reads as "".
    static func createOptions(_ text: String) -> [(String, String)] {
        var options: [(String, String)] = []
        var token = ""
        var inQuote = false
        func flush() {
            guard !token.isEmpty else { return }
            if let equals = token.firstIndex(of: "=") {
                var value = String(token[token.index(after: equals)...])
                if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") { value = String(value.dropFirst().dropLast()) }
                options.append((token[..<equals].uppercased(), value))
            } else {
                options.append((token.uppercased(), ""))
            }
            token = ""
        }
        for scalar in text.unicodeScalars {
            if scalar == "\"" { inQuote.toggle() }
            if scalar == " " && !inQuote {
                flush()
            } else {
                token.unicodeScalars.append(scalar)
            }
        }
        flush()
        return options
    }

    /// What the shared views list about a table, by title.
    static func tableProperties(_ details: MySQLTableDetails, createOptions: String) -> [String: String] {
        var properties: [String: String] = [:]
        let options = details.options
        if let engine = options.engine { properties["Engine"] = engine }
        if let rowFormat = options.rowFormat { properties["Row format"] = rowFormat.capitalized }
        if let characterSet = options.characterSet { properties["Character set"] = characterSet }
        if let collation = options.collation { properties["Collation"] = collation }
        if let next = options.autoIncrement { properties["Next AUTO_INCREMENT"] = String(next) }
        if let rows = MySQLCatalogText.rows(details.estimatedRows) { properties["Rows (estimated)"] = rows }
        if let length = details.averageRowLength, length > 0, let text = MySQLCatalogText.bytes(length) { properties["Average row length"] = text }
        if let free = MySQLCatalogText.bytes(details.dataFree) { properties["Free space"] = free }
        if let created = details.createTime { properties["Created"] = created }
        if let updated = details.updateTime { properties["Last written"] = updated }
        if let tablespace = options.tablespace { properties["Tablespace"] = tablespace }
        if let partitioning = details.partitioning {
            let count = partitioning.partitions.count
            properties["Partitioning"] = partitioning.summary + " · \(count) partition" + (count == 1 ? "" : "s")
        }
        let otherOptions = createOptions.split(separator: " ").filter { $0.lowercased() != "partitioned" }.joined(separator: " ")
        if !otherOptions.isEmpty { properties["Options"] = otherOptions }
        if let versions = details.rowVersions { properties["Instant changes"] = "\(versions) of \(MySQLTableDetails.maximumRowVersions)" }
        return properties
    }

    // MARK: Partitions

    /// A table’s partitioning from its rows of `MySQLCatalogSQL.partitions`; nil without partitions.
    static func partitioning(_ rows: [MySQLCatalogRow], clause: String) -> MySQLPartitioning? {
        guard let first = rows.first, let method = first.optional("method") else { return nil }
        var partitions: [MySQLPartition] = []
        for row in rows {
            guard let name = row.optional("name") else { continue }
            let sub = row.optional("subpartition").map { subName in
                MySQLPartition(name: subName, position: row.int("sub_position") ?? 0, estimatedRows: row.int64("row_count"),
                               dataLength: row.int64("data_length"), indexLength: row.int64("index_length"),
                               comment: row.optional("comment", emptyIsNil: true))
            }
            if let index = partitions.firstIndex(where: { MySQLQuoting.isSameText($0.name, name) }) {
                if let sub {
                    partitions[index].subpartitions.append(sub)
                    partitions[index].estimatedRows = (partitions[index].estimatedRows ?? 0) + (sub.estimatedRows ?? 0)
                    partitions[index].dataLength = (partitions[index].dataLength ?? 0) + (sub.dataLength ?? 0)
                    partitions[index].indexLength = (partitions[index].indexLength ?? 0) + (sub.indexLength ?? 0)
                }
                continue
            }
            partitions.append(MySQLPartition(name: name, position: row.int("position") ?? partitions.count + 1, description: row.optional("description"),
                                             estimatedRows: row.int64("row_count"), dataLength: row.int64("data_length"),
                                             indexLength: row.int64("index_length"), comment: row.optional("comment", emptyIsNil: true),
                                             subpartitions: sub.map { [$0] } ?? []))
        }
        return MySQLPartitioning(method: method, expression: first.optional("expression").map(MySQLCatalogText.unescapedExpression) ?? "",
                                 subpartitionMethod: first.optional("sub_method"),
                                 subpartitionExpression: first.optional("sub_expression").map(MySQLCatalogText.unescapedExpression),
                                 partitions: partitions, clause: clause)
    }

    /// A partitioned table’s partitions, in order; nil for a table that isn’t partitioned.
    public func partitioning(of object: RelationalObjectRef, session: any RelationalSession) async throws -> MySQLPartitioning? {
        let rows = try await session.query(MySQLCatalogSQL.partitions(object), in: object.database).mySQLCatalogRows
        guard !rows.isEmpty else { return nil }
        let create = try? await MySQLCreateStatement(result: session.query(MySQLCatalogSQL.showCreate("TABLE", database: object.database, name: object.name),
                                                                           in: object.database), what: "the table’s definition")
        return Self.partitioning(rows, clause: create?.tableParts?.partitioning ?? "")
    }

    // MARK: Triggers

    /// A database’s triggers (or one table’s), table by table in firing order.
    public func triggers(in database: String, table: String? = nil, session: any RelationalSession) async throws -> [MySQLTriggerInfo] {
        MySQLCatalogKeys.triggers(try await session.query(MySQLCatalogSQL.triggers(in: database, table: table), in: database).mySQLCatalogRows,
                                  database: database)
    }
}
