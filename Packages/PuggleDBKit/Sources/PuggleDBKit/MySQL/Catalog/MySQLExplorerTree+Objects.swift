import Foundation

extension MySQLExplorerTree {
    // MARK: Databases

    /// A database’s folders: Tables, Views, (on MariaDB) Sequences, Stored Procedures, Functions and Events (badged when
    /// the event scheduler is off, so events don’t run).
    func databaseFolders(_ node: RelationalExplorerNode, _ context: MySQLExplorerContext) async throws -> [RelationalExplorerNode] {
        var eventBadges: [RelationalExplorerBadge] = []
        let scheduler = try? await context.session.query("SELECT @@event_scheduler AS event_scheduler", in: "").mySQLCatalogRows.first?.optional("event_scheduler")
        if let scheduler, scheduler.uppercased() != "ON" { eventBadges.append(RelationalExplorerBadge("Scheduler off", style: .warning)) }
        var folders = [MySQLExplorerNodes.folder(.tables, under: node), MySQLExplorerNodes.folder(.views, under: node)]
        if isMariaDBServer(context.server) { folders.append(MySQLExplorerNodes.folder(.sequences, under: node)) }
        return folders + [MySQLExplorerNodes.folder(.storedProcedures, under: node), MySQLExplorerNodes.folder(.functions, under: node),
                          MySQLExplorerNodes.folder(.events, under: node, badges: eventBadges)]
    }

    /// A database’s tables (with their row estimates, engines and partitioning; MariaDB’s system-versioned ones badged) or
    /// views.
    func objects(under node: RelationalExplorerNode, views: Bool, _ context: MySQLExplorerContext) async throws -> [RelationalExplorerNode] {
        guard let database = node.database else { return [] }
        let types = views ? ["VIEW", "SYSTEM VIEW"] : MySQLTableType.tables(server: context.server)
        let rows = try await listing(views ? "the views" : "the tables") {
            try await context.session.query(MySQLCatalogSQL.objects(in: database, tableTypes: types), in: database).mySQLCatalogRows
        }
        let databaseNode = parentDatabase(of: node, context)
        return try rows.map { row in
            let object = try MySQLCatalogReader.object(row, database: database, sizes: true)
            return MySQLExplorerNodes.object(object, under: databaseNode, engine: row.optional("engine"))
        }
    }

    /// A MariaDB database’s sequences, by name.
    func sequences(under node: RelationalExplorerNode, _ context: MySQLExplorerContext) async throws -> [RelationalExplorerNode] {
        guard let database = node.database else { return [] }
        let rows = try await listing("the sequences") {
            try await context.session.query(MySQLCatalogSQL.objects(in: database, tableTypes: ["SEQUENCE"]), in: database).mySQLCatalogRows
        }
        let databaseNode = parentDatabase(of: node, context)
        return try rows.map { MySQLExplorerNodes.sequence(try MySQLCatalogReader.object($0, database: database, sizes: false), under: databaseNode) }
    }

    /// The database node a folder sits under, with the id the folder’s own id gives it, so children get the tree’s ids.
    func parentDatabase(of node: RelationalExplorerNode, _ context: MySQLExplorerContext) -> RelationalExplorerNode {
        let database = node.database ?? ""
        var parent = MySQLExplorerNodes.database(database, system: MySQLDatabaseInfo.isSystemDatabase(database),
                                                 showsAllDatabases: !context.options.listsOneDatabase)
        if let slash = node.id.lastIndex(of: "/") { parent.id = String(node.id[..<slash]) }
        return parent
    }

    /// A table’s folders: Columns, Indexes, Foreign Keys, Checks (8.0.16), Triggers and, when it’s partitioned,
    /// Partitions.
    func tableFolders(_ node: RelationalExplorerNode, _ context: MySQLExplorerContext) -> [RelationalExplorerNode] {
        var kinds: [MySQLExplorerKind] = [.columns, .indexes, .foreignKeys]
        if context.server?.enforcesChecks ?? true { kinds.append(.checks) }
        kinds.append(.triggers)
        if Self.traits(of: node).contains(.partitioned) { kinds.append(.partitions) }
        return kinds.map { MySQLExplorerNodes.folder($0, under: node) }
    }

    // MARK: A table’s parts

    /// A table’s or view’s columns: “PK, bigint unsigned, not null, auto_increment”, keyed or typed symbols, and badges
    /// for invisible and generated columns.
    func columns(under node: RelationalExplorerNode, _ context: MySQLExplorerContext) async throws -> [RelationalExplorerNode] {
        guard let object = node.object else { return [] }
        let columns = try await listing("the columns") { try await context.reader.columnsWithFacts(of: object, session: context.session) }
        return columns.map { column, facts in
            let isForeignKey = column.references != nil
            var badges: [RelationalExplorerBadge] = []
            if facts.isInvisible { badges.append(RelationalExplorerBadge("Invisible")) }
            if facts.generation != nil { badges.append(RelationalExplorerBadge("Generated", style: .info)) }
            let symbol = column.isPrimaryKey ? "key.fill" : isForeignKey ? "key" : MySQLExplorerNodes.symbol(column.type.category)
            return MySQLExplorerNodes.item(.column, [column.name], under: node, title: column.name,
                                           detail: MySQLExplorerNodes.columnDetail(column, facts: facts, isForeignKey: isForeignKey), symbol: symbol,
                                           badges: badges, database: object.database, object: object,
                                           target: .other(kind: MySQLExplorerKind.column.rawValue, database: object.database, schema: nil, name: column.name,
                                                          parent: object),
                                           values: ["name": column.name, "position": String(column.position), "type": column.type.name, "key": facts.key])
        }
    }

    /// A table’s indexes, PRIMARY first: kind and parts in the detail, invisible ones dimmed and badged.
    func indexes(under node: RelationalExplorerNode, _ context: MySQLExplorerContext) async throws -> [RelationalExplorerNode] {
        guard let object = node.object else { return [] }
        let rows = try await listing("the indexes") {
            try await context.session.query(MySQLCatalogSQL.indexes(object, server: context.server), in: object.database).mySQLCatalogRows
        }
        let engine = node.values["engine"]
        return MySQLCatalogKeys.indexes(rows, table: object, isInnoDB: engine.map { $0.caseInsensitiveCompare("InnoDB") == .orderedSame } ?? true,
                                       server: context.server).map { index, facts in
            var badges: [RelationalExplorerBadge] = []
            if !facts.isVisible { badges.append(RelationalExplorerBadge("Invisible")) }
            return MySQLExplorerNodes.item(.index, [index.name], under: node, title: index.name, detail: MySQLExplorerNodes.indexDetail(facts),
                                           symbol: facts.isPrimary ? "key.fill" : nil, badges: badges, isDimmed: !facts.isVisible,
                                           database: object.database, object: object, target: .index(object, index.name),
                                           values: ["name": index.name, "type": facts.type, "unique": facts.isUnique ? "1" : "0",
                                                    "visible": facts.isVisible ? "1" : "0"])
        }
    }

    /// A table’s foreign keys, each with where it points and what it does.
    func foreignKeys(under node: RelationalExplorerNode, _ context: MySQLExplorerContext) async throws -> [RelationalExplorerNode] {
        guard let object = node.object else { return [] }
        let rows = try await listing("the foreign keys") {
            try await context.session.query(MySQLCatalogSQL.foreignKeys(in: object.database, table: object.name), in: object.database).mySQLCatalogRows
        }
        return MySQLCatalogKeys.foreignKeys(rows, table: object).map { key in
            let target = key.foreignKey.map { target in
                (target.table.database == object.database ? target.table.name : target.table.database + "." + target.table.name)
                    + "(" + target.columns.joined(separator: ", ") + ")"
            } ?? ""
            var actions: [String] = []
            if let onDelete = key.onDelete, onDelete != .noAction, onDelete != .restrict { actions.append("on delete " + onDelete.rawValue.lowercased()) }
            if let onUpdate = key.onUpdate, onUpdate != .noAction, onUpdate != .restrict { actions.append("on update " + onUpdate.rawValue.lowercased()) }
            let detail = "(" + key.columns.joined(separator: ", ") + ") → " + target + (actions.isEmpty ? "" : " · " + actions.joined(separator: ", "))
            return MySQLExplorerNodes.item(.foreignKey, [key.name], under: node, title: key.name, detail: detail, database: object.database, object: object,
                                           target: .other(kind: MySQLExplorerKind.foreignKey.rawValue, database: object.database, schema: nil, name: key.name,
                                                          parent: object),
                                           values: ["name": key.name])
        }
    }

    /// A table’s CHECK constraints, NOT ENFORCED ones dimmed and badged.
    func checks(under node: RelationalExplorerNode, _ context: MySQLExplorerContext) async throws -> [RelationalExplorerNode] {
        guard let object = node.object else { return [] }
        let rows = try await listing("the checks") { try await context.session.query(MySQLCatalogSQL.checks(object, server: context.server), in: object.database).mySQLCatalogRows }
        return MySQLCatalogKeys.checks(rows).map { check in
            MySQLExplorerNodes.item(.checkConstraint, [check.name], under: node, title: check.name, detail: check.definition,
                                    badges: check.isEnabled ? [] : [RelationalExplorerBadge("Not enforced")], isDimmed: !check.isEnabled,
                                    database: object.database, object: object,
                                    target: .other(kind: MySQLExplorerKind.checkConstraint.rawValue, database: object.database, schema: nil, name: check.name,
                                                   parent: object),
                                    values: ["name": check.name])
        }
    }

    /// A table’s triggers in firing order: “BEFORE INSERT”.
    func triggers(under node: RelationalExplorerNode, _ context: MySQLExplorerContext) async throws -> [RelationalExplorerNode] {
        guard let object = node.object else { return [] }
        let triggers = try await listing("the triggers") {
            try await context.reader.triggers(in: object.database, table: object.name, session: context.session)
        }
        return triggers.map { trigger in
            MySQLExplorerNodes.item(.trigger, [trigger.name], under: node, title: trigger.name, detail: trigger.timing + " " + trigger.event,
                                    database: object.database, object: object, target: .trigger(object, trigger.name),
                                    values: ["name": trigger.name, "timing": trigger.timing, "event": trigger.event, "definer": trigger.definer])
        }
    }

    /// A partitioned table’s partitions: what each holds and its row estimate; expandable when it has subpartitions.
    func partitions(under node: RelationalExplorerNode, _ context: MySQLExplorerContext) async throws -> [RelationalExplorerNode] {
        guard let object = node.object else { return [] }
        let partitioning = try await listing("the partitions") { try await context.reader.partitioning(of: object, session: context.session) }
        guard let partitioning else { return [] }
        return partitioning.partitions.map { partition in
            partitionNode(partition, kind: .partition, method: partitioning.method, under: node, object: object)
        }
    }

    /// A partition’s subpartitions.
    func subpartitions(under node: RelationalExplorerNode, _ context: MySQLExplorerContext) async throws -> [RelationalExplorerNode] {
        guard let object = node.object, let name = node.values["name"] else { return [] }
        let partitioning = try await listing("the subpartitions") { try await context.reader.partitioning(of: object, session: context.session) }
        guard let partition = partitioning?.partitions.first(where: { MySQLQuoting.isSameText($0.name, name) }) else { return [] }
        return partition.subpartitions.map { partitionNode($0, kind: .subpartition, method: partitioning?.subpartitionMethod ?? "", under: node, object: object) }
    }

    func partitionNode(_ partition: MySQLPartition, kind: MySQLExplorerKind, method: String, under node: RelationalExplorerNode,
                       object: RelationalObjectRef) -> RelationalExplorerNode {
        var details: [String] = []
        if let description = partition.description {
            details.append(method.hasPrefix("RANGE") ? (description == "MAXVALUE" ? "less than MAXVALUE" : "less than " + description) : "in " + description)
        }
        if let rows = MySQLCatalogText.rows(partition.estimatedRows) { details.append("~" + rows) }
        return MySQLExplorerNodes.item(kind, [partition.name], under: node, title: partition.name, detail: details.isEmpty ? nil : details.joined(separator: " · "),
                                       isExpandable: !partition.subpartitions.isEmpty, database: object.database, object: object,
                                       target: kind == .partition ? .other(kind: kind.rawValue, database: object.database, schema: nil, name: partition.name,
                                                                          parent: object) : nil,
                                       values: ["name": partition.name, "position": String(partition.position)])
    }

    // MARK: Routines and events

    /// A database’s procedures or functions, with their arguments (and what a function returns) in the detail.
    func routines(under node: RelationalExplorerNode, kind: RelationalRoutine.Kind, _ context: MySQLExplorerContext) async throws -> [RelationalExplorerNode] {
        guard let database = node.database else { return [] }
        let infos = try await listing(kind == .procedure ? "the procedures" : "the functions") {
            try await context.reader.routineInfos(in: database, kind: kind, session: context.session)
        }
        let itemKind: MySQLExplorerKind = kind == .procedure ? .storedProcedure : .function
        return infos.map { info in
            let routine = info.routine
            var detail = "(" + routine.arguments + ")"
            if let returns = info.returns { detail += " → " + returns }
            return MySQLExplorerNodes.item(itemKind, [routine.name], under: node, title: routine.name, detail: detail,
                                           isExpandable: !info.parameters.isEmpty || info.returns != nil, database: database, target: .routine(routine),
                                           values: ["name": routine.name, "routine_type": routine.routineID, "definer": info.definer,
                                                    "security_type": info.securityType])
        }
    }

    /// A routine’s parameters in order (“IN · int”), and a function’s return value last.
    func parameters(under node: RelationalExplorerNode, _ context: MySQLExplorerContext) async throws -> [RelationalExplorerNode] {
        guard case .routine(let routine)? = node.target else { return [] }
        let info = try await listing("the parameters") { try await context.reader.routineInfo(routine, session: context.session) }
        var nodes = info.parameters.map { parameter in
            let name = parameter.name ?? "p\(parameter.position)"
            let detail = (routine.kind == .procedure ? (parameter.mode ?? "IN") + " · " : "") + parameter.type
            return MySQLExplorerNodes.item(.parameter, [name], under: node, title: name, detail: detail, database: routine.database,
                                           values: ["name": name, "position": String(parameter.position), "mode": parameter.mode ?? "IN",
                                                    "type": parameter.type])
        }
        if let returns = info.returns {
            nodes.append(MySQLExplorerNodes.item(.returnValue, ["return"], under: node, title: "Returns", detail: returns, database: routine.database,
                                                 values: ["type": returns]))
        }
        return nodes
    }

    /// A database’s events: their schedules, disabled ones dimmed.
    func events(under node: RelationalExplorerNode, _ context: MySQLExplorerContext) async throws -> [RelationalExplorerNode] {
        guard let database = node.database else { return [] }
        let events = try await listing("the events") { try await context.reader.events(in: database, session: context.session) }
        return events.map { event in
            var badges: [RelationalExplorerBadge] = []
            if !event.isEnabled { badges.append(RelationalExplorerBadge(event.status == "DISABLED" ? "Disabled" : "Disabled on replicas")) }
            return MySQLExplorerNodes.item(.event, [event.name], under: node, title: event.name, detail: event.schedule.summary, badges: badges,
                                           isDimmed: !event.isEnabled, database: database, target: event.target,
                                           values: ["name": event.name, "status": event.status, "definer": event.definer])
        }
    }
}
