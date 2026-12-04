import Foundation
import PuggleDBKit

/// What the Details pane says about a MySQL node, in MySQL's words: its properties in rows (in place of the shared
/// ones), the lists of what a table, view or routine holds, and the SQL a view, trigger or event is made of. Worked out
/// from what `MySQLExplorerDetailsModel` read, so nothing here asks the server; the same for MySQL and Amazon Aurora
/// MySQL. A node's column, index, key, check, trigger or partition is found by its name's scalars: MySQL keeps names
/// apart that Swift's `==` takes for one (`é`, and `e` with U+0301).
enum MySQLExplorerFacts {
    typealias Row = (String, String)
    typealias Subject = MySQLExplorerDetailsModel.Subject

    // MARK: Properties

    /// A node's rows; nil for the nodes whose shared rows say it all (folders, the Aurora cluster). Until it's read,
    /// what kind of node it is, and why it couldn't be read.
    static func properties(of node: RelationalExplorerNode, subject: Subject?, problem: String? = nil, server: MySQLServerInfo? = nil) -> [Row]? {
        guard let kind = MySQLExplorerKind(rawValue: node.kind), !kind.isFolder, kind != .cluster else { return nil }
        if let read = read(kind, node: node, subject: subject, server: server) { return read }
        var rows = Rows()
        rows.add("Kind", RelationalExplorerNames.kindName(of: node))
        rows.add("Couldn’t read", problem)
        return rows.rows
    }

    private static func read(_ kind: MySQLExplorerKind, node: RelationalExplorerNode, subject: Subject?, server: MySQLServerInfo?) -> [Row]? {
        let name = node.target?.name ?? node.title
        switch (kind, subject) {
        case (.database, .database(let details)?): return database(details, server: server)
        case (.sequence, .table(let details)?): return sequence(details)
        case (.table, .table(let details)?), (.view, .table(let details)?): return details.view.map { view($0, details) } ?? table(details)
        case (.column, .table(let details)?): return column(name, of: details)
        case (.index, .table(let details)?): return index(name, of: details)
        case (.foreignKey, .table(let details)?): return foreignKey(name, of: details)
        case (.checkConstraint, .table(let details)?): return check(name, of: details)
        case (.trigger, .table(let details)?): return trigger(name, of: details)
        case (.partition, .table(let details)?), (.subpartition, .table(let details)?): return partition(node, of: details)
        case (.storedProcedure, .routine(let info)?), (.function, .routine(let info)?): return routine(info)
        case (.event, .event(let event, let scheduler)?): return self.event(event, scheduler: scheduler)
        case (.user, .account(let account, let settings, let server)?), (.role, .account(let account, let settings, let server)?):
            return self.account(account, settings: settings, server: server)
        case (.parameter, _): return parameter(node)
        case (.returnValue, _): return [("Kind", "Return value"), ("Type", node.values["type"] ?? node.detail ?? "")]
        case (.instance, _): return instance(node)
        default: return nil
        }
    }

    /// Rows as they're put together, those without a value left out.
    private struct Rows {
        private(set) var rows: [Row] = []

        mutating func add(_ title: String, _ value: String?) {
            if let value, !value.isEmpty { rows.append((title, value)) }
        }
    }

    static func bytes(_ count: Int64?) -> String? {
        count.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
    }

    /// An `sql_mode`, a mode to a line: each is too long for the rows.
    static func sqlMode(_ mode: String) -> MySQLExplorerList {
        let modes = mode.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return MySQLExplorerList(title: "SQL Mode", folder: nil, items: modes.map { MySQLExplorerList.Item(title: $0, detail: "") })
    }

    /// Whose privileges a view or routine runs with.
    static func security(_ type: String) -> String {
        type.uppercased() == "INVOKER" ? "The privileges of whoever uses it (INVOKER)" : "Its definer’s privileges (DEFINER)"
    }

    /// A table named from another: its database only when it's another one.
    static func name(_ ref: RelationalObjectRef, from database: String) -> String {
        ref.database.isEmpty || MySQLQuoting.isSameName(ref.database, database) ? ref.name : ref.database + "." + ref.name
    }

    // MARK: Tables and views

    static func table(_ details: MySQLTableDetails) -> [Row] {
        let table = details.details
        let options = details.options
        var kind = ["Table"]
        if details.partitioning != nil { kind.append("partitioned") }
        if table.object.traits.contains(.system) { kind.append("system") }
        if details.systemVersioning != nil { kind.append("system-versioned") }
        var rows = Rows()
        rows.add("Kind", kind.joined(separator: ", "))
        rows.add("Engine", options.engine)
        rows.add("Rows", details.estimatedRows.map { (options.isInnoDB ? "About " : "") + $0.formatted() })
        rows.add("Data", bytes(details.dataLength))
        rows.add("Indexes", bytes(details.indexLength))
        if let free = details.dataFree, free > 0 { rows.add("Free space", bytes(free)) }
        if let average = details.averageRowLength, average > 0 { rows.add("Average row", bytes(average)) }
        rows.add("Row format", options.rowFormat?.capitalized)
        rows.add("Character set", options.characterSet)
        rows.add("Collation", options.collation)
        rows.add("Auto-increment", options.autoIncrement.map { "The next row gets \($0)" })
        rows.add("Primary key", table.constraints.first { $0.kind == .primaryKey }?.columns.joined(separator: ", ") ?? "None")
        rows.add("Partitioned by", details.partitioning.map { $0.summary + " · " + MySQLServerText.plural($0.partitions.count, "partition") })
        rows.add("Referenced by", RelationalExplorerNames.list(table.referencedBy.map { name($0.table, from: table.object.ref.database) }))
        rows.add("Tablespace", options.tablespace)
        rows.add("Create options", table.properties["Options"])
        rows.add("Created", details.createTime)
        rows.add("Last changed", details.updateTime)
        if let versions = details.rowVersions, versions > 0 { rows.add("Instant changes", "\(versions) of \(MySQLTableDetails.maximumRowVersions)") }
        if let versioning = details.systemVersioning {
            rows.add("History", "Every version of its rows, each from \(versioning.startColumn) to \(versioning.endColumn)"
                + (versioning.hasOwnColumns ? "" : " (MariaDB’s hidden columns)") + ". Queries see the current rows unless they ask FOR SYSTEM_TIME.")
        }
        return rows.rows
    }

    /// A MariaDB sequence: its settings, from its own row and SHOW CREATE SEQUENCE. They need SELECT on it.
    static func sequence(_ details: MySQLTableDetails) -> [Row] {
        var rows = Rows()
        rows.add("Kind", "Sequence")
        if let sequence = details.sequence {
            rows.add("Type", sequence.dataType)
            rows.add("Starts at", sequence.start)
            rows.add("Increment", sequence.increment)
            rows.add("Minimum", sequence.minimum)
            rows.add("Maximum", sequence.maximum)
            rows.add("Cache", sequence.cache == "0" ? "None" : MySQLServerText.plural(Int(sequence.cache) ?? 0, "value"))
            rows.add("Cycles", sequence.cycles ? "Yes: after its last value it starts again" : "No: it stops after its last value")
            if sequence.cycles { rows.add("Started again", sequence.cycleCount == "1" ? "Once" : "\(sequence.cycleCount) times") }
            rows.add("Next value", "\(sequence.nextNotCached), or later while connections hold cached values")
        } else {
            rows.add("Settings", "Reading them needs SELECT on the sequence.")
        }
        rows.add("Engine", details.options.engine)
        rows.add("Comment", details.options.comment)
        return rows.rows
    }

    static func view(_ view: MySQLViewInfo, _ details: MySQLTableDetails) -> [Row] {
        var rows = Rows()
        rows.add("Kind", details.details.object.traits.contains(.system) ? "View, system" : "View")
        rows.add("Columns", details.details.columns.count.formatted())
        rows.add("Algorithm", view.algorithm)
        rows.add("Runs with", security(view.securityType))
        rows.add("Definer", view.definer)
        rows.add("Check option", view.checkOption == "NONE" ? "None" : view.checkOption)
        rows.add("Updatable", view.isUpdatable ? "Yes" : "No")
        return rows.rows
    }

    static func column(_ name: String, of details: MySQLTableDetails) -> [Row]? {
        guard let column = details.details.columns.first(where: { MySQLQuoting.isSameText($0.name, name) }) else { return nil }
        let facts = details.facts(of: name)
        let database = details.details.object.ref.database
        var rows = Rows()
        rows.add("Type", column.type.name)
        rows.add("Position", "\(column.position.formatted()) of \(details.details.columns.count.formatted())")
        rows.add("Nulls", column.isNullable ? "Allowed" : "Not allowed")
        if let generation = facts?.generation {
            rows.add("Generated", generation == .stored ? "Stored with the row" : "Worked out as it’s read (virtual)")
            rows.add("Expression", column.computedExpression)
        } else if facts?.isAutoIncrement == true {
            rows.add("Auto-increment", details.options.autoIncrement.map { "The next row gets \($0)" } ?? "Yes")
        } else if details.view == nil || column.defaultExpression != nil {
            rows.add("Default", defaultText(column, facts) ?? (column.isNullable ? "NULL" : "None: an INSERT must give a value"))
            rows.add("On update", facts?.onUpdate)
        }
        rows.add("Character set", facts?.characterSet)
        rows.add("Collation", column.collation)
        rows.add("Spatial reference", facts?.srid.map { "SRID \($0)" })
        if facts?.isInvisible == true { rows.add("Visibility", "Invisible: SELECT * leaves it out") }
        if column.isPrimaryKey { rows.add("Primary key", "Part of it") }
        let indexes = details.indexFacts.filter { index in index.parts.contains { $0.column.map { MySQLQuoting.isSameName($0, name) } == true } }
        rows.add("Indexes", indexes.map(\.name).joined(separator: ", "))
        rows.add("References", column.references.map { Self.name($0.table, from: database) + " (" + $0.columns.joined(separator: ", ") + ")" })
        return rows.rows
    }

    /// A column's default without the ON UPDATE that follows it; nil without a default of its own.
    static func defaultText(_ column: RelationalColumnInfo, _ facts: MySQLColumnFacts?) -> String? {
        guard let text = column.defaultExpression else { return nil }
        guard let onUpdate = facts?.onUpdate else { return text }
        let clause = "ON UPDATE " + onUpdate
        if text == clause { return nil }
        return text.hasSuffix(" " + clause) ? String(text.dropLast(clause.count + 1)) : text
    }

    // MARK: A table's parts

    /// What an index is: “Primary key”, “Unique”, “Full-text”, “Spatial” or “Index”.
    static func kind(of index: MySQLIndexFacts) -> String {
        if index.isPrimary { return "Primary key" }
        if index.isFullText { return "Full-text" }
        if index.isSpatial { return "Spatial" }
        return index.isUnique ? "Unique" : "Index"
    }

    /// An index's part as a definition writes it: a column, with its prefix and order, or an expression.
    static func part(_ part: MySQLIndexFacts.Part) -> String {
        var text = part.column ?? "(" + (part.expression ?? "") + ")"
        if let prefix = part.prefixLength { text += "(\(prefix))" }
        if part.isDescending { text += " DESC" }
        return text
    }

    static func index(_ name: String, of details: MySQLTableDetails) -> [Row]? {
        guard let index = details.facts(ofIndex: name) else { return nil }
        let sizes = details.details.indexes.first { MySQLQuoting.isSameName($0.name, name) }
        var rows = Rows()
        rows.add("Kind", kind(of: index))
        rows.add("Type", index.type)
        for (position, part) in index.parts.enumerated() {
            let words = [Self.part(part), part.cardinality.map { "~\($0.formatted()) distinct" }].compactMap { $0 }.joined(separator: " · ")
            rows.add(index.parts.count == 1 ? "Part" : "Part \(position + 1)", words)
        }
        rows.add("Visible", index.isVisible ? "Yes" : "No: it’s kept up to date, but the optimizer doesn’t use it")
        rows.add("Size", bytes(sizes?.size))
        rows.add("Reads", sizes?.scans.map { $0.formatted() + " since the server’s statistics were reset" })
        rows.add("Comment", index.comment)
        return rows.rows
    }

    static func foreignKey(_ name: String, of details: MySQLTableDetails) -> [Row]? {
        guard let key = details.details.constraints.first(where: { $0.kind == .foreignKey && MySQLQuoting.isSameText($0.name, name) }) else { return nil }
        let database = details.details.object.ref.database
        var rows = Rows()
        rows.add("Kind", "Foreign key")
        rows.add("Columns", key.columns.joined(separator: ", "))
        rows.add("References", key.foreignKey.map { Self.name($0.table, from: database) + " (" + $0.columns.joined(separator: ", ") + ")" })
        rows.add("On delete", (key.onDelete ?? .noAction).rawValue)
        rows.add("On update", (key.onUpdate ?? .noAction).rawValue)
        return rows.rows
    }

    static func check(_ name: String, of details: MySQLTableDetails) -> [Row]? {
        guard let check = details.details.constraints.first(where: { $0.kind == .check && MySQLQuoting.isSameText($0.name, name) }) else { return nil }
        return [("Kind", "Check"), ("Expression", check.definition), ("Enforced", check.isEnabled ? "Yes" : "No: rows aren’t checked")]
    }

    static func trigger(_ name: String, of details: MySQLTableDetails) -> [Row]? {
        guard let trigger = details.triggers.first(where: { MySQLQuoting.isSameText($0.name, name) }) else { return nil }
        let together = details.triggers.filter { $0.timing == trigger.timing && $0.event == trigger.event }.count
        var rows = Rows()
        rows.add("Fires", "\(trigger.timing) \(trigger.event), for each row")
        rows.add("Table", trigger.table)
        if together > 1 { rows.add("Order", "\(trigger.order) of \(together)") }
        rows.add("Definer", trigger.definer)
        rows.add("Created", trigger.created)
        return rows.rows
    }

    /// What a partition holds: “less than 2020”, “1, 2”; nil for HASH and KEY.
    static func holds(_ partition: MySQLPartition, method: String) -> String? {
        guard let description = partition.description, !description.isEmpty else { return nil }
        return (method.hasPrefix("RANGE") ? "Less than " : "") + description
    }

    static func partition(_ node: RelationalExplorerNode, of details: MySQLTableDetails) -> [Row]? {
        guard let partitioning = details.partitioning, let name = node.values["name"] else { return nil }
        let isSubpartition = node.kind == MySQLExplorerKind.subpartition.rawValue
        let partitions = isSubpartition ? partitioning.partitions.flatMap(\.subpartitions) : partitioning.partitions
        guard let partition = partitions.first(where: { MySQLQuoting.isSameText($0.name, name) }) else { return nil }
        var rows = Rows()
        rows.add("Kind", isSubpartition ? "Subpartition" : "Partition")
        if isSubpartition {
            rows.add("Partitioned by", partitioning.subpartitionMethod.map { $0 + " (" + (partitioning.subpartitionExpression ?? "") + ")" })
        } else {
            rows.add("Partitioned by", partitioning.method + " (" + partitioning.expression + ")")
            rows.add("Holds", holds(partition, method: partitioning.method))
            rows.add("Position", "\(partition.position.formatted()) of \(partitioning.partitions.count.formatted())")
        }
        rows.add("Rows", partition.estimatedRows.map { "About " + $0.formatted() })
        rows.add("Data", bytes(partition.dataLength))
        rows.add("Indexes", bytes(partition.indexLength))
        if !partition.subpartitions.isEmpty { rows.add("Subpartitions", partition.subpartitions.count.formatted()) }
        rows.add("Comment", partition.comment)
        return rows.rows
    }

    // MARK: Routines and events

    static func routine(_ info: MySQLRoutineInfo) -> [Row] {
        var rows = Rows()
        rows.add("Kind", info.routine.kind == .procedure ? "Stored procedure" : "Stored function")
        rows.add("Returns", info.returns)
        rows.add("Runs with", security(info.securityType))
        rows.add("Definer", info.definer)
        rows.add("Data", info.dataAccess)
        rows.add("Deterministic", info.isDeterministic ? "Yes" : "No")
        rows.add("Created", info.created)
        rows.add("Last changed", info.lastAltered)
        return rows.rows
    }

    static func parameter(_ node: RelationalExplorerNode) -> [Row] {
        // A function's parameters only go in.
        let isProcedure = node.id.contains("/" + MySQLExplorerKind.storedProcedure.rawValue + ":")
        var rows = Rows()
        rows.add("Kind", "Parameter")
        if isProcedure { rows.add("Direction", node.values["mode"]) }
        rows.add("Type", node.values["type"])
        rows.add("Position", node.values["position"])
        return rows.rows
    }

    static func event(_ event: MySQLEventInfo, scheduler: String?) -> [Row] {
        var rows = Rows()
        rows.add("Runs", event.schedule.summary)
        if case .every(_, _, let starts, let ends) = event.schedule {
            rows.add("From", starts)
            rows.add("Until", ends)
        }
        rows.add("State", event.isEnabled ? "On" : event.status == "DISABLED" ? "Off" : "Off on replicas")
        if let scheduler, scheduler.uppercased() != "ON" {
            rows.add("Event scheduler", "\(scheduler.capitalized): no event runs while event_scheduler isn’t on")
        }
        rows.add("Time zone", event.timeZone)
        rows.add("After its last run", event.preservesOnCompletion ? "Kept (PRESERVE)" : "Dropped (NOT PRESERVE)")
        rows.add("Last ran", event.lastExecuted ?? "Never")
        rows.add("Definer", event.definer)
        return rows.rows
    }

    // MARK: Databases and accounts

    static func database(_ details: MySQLDatabaseDetails, server: MySQLServerInfo? = nil) -> [Row] {
        var rows = Rows()
        rows.add("Kind", details.info.isSystem ? (server?.isMariaDB == true ? "Database, MariaDB’s own" : "Database, MySQL’s own") : "Database")
        rows.add("Character set", details.info.characterSet)
        rows.add("Collation", details.info.collation)
        rows.add("Encrypted", details.info.encryption.map { ["Y", "YES"].contains($0.uppercased()) ? "New tables are" : "New tables aren’t" })
        if details.isReadOnly == true { rows.add("Read-only", "Yes: nobody changes its tables or objects") }
        rows.add("Tables", details.tables.formatted())
        rows.add("Views", details.views.formatted())
        rows.add("Procedures", details.procedures.formatted())
        rows.add("Functions", details.functions.formatted())
        rows.add("Triggers", details.triggers.formatted())
        rows.add("Events", details.events.formatted())
        rows.add("Data", bytes(details.dataLength))
        rows.add("Indexes", bytes(details.indexLength))
        return rows.rows
    }

    /// An account's rows; on MariaDB (`server`), its roles by their name alone.
    static func account(_ account: MySQLAccount, settings: MySQLAccountSettings?, server: MySQLServerInfo? = nil) -> [Row] {
        var rows = Rows()
        rows.add("Kind", account.isRole ? "Role" : "User")
        if !account.isRole {
            rows.add("Signs in with", account.plugin.displayName)
            if account.plugin.usesPassword {
                rows.add("Password", password(account))
                rows.add("Expires", lifetime(account.passwordOptions.lifetime, settings: settings))
            }
            rows.add("TLS", tls(account.tls))
            rows.add("Locked", account.isLocked ? "Yes: it can’t sign in" : "No")
            rows.add("Limits", limits(account.limits))
        }
        rows.add(account.isRole ? "Has the roles" : "Roles", account.roles.map { $0.role.shown(on: server) + ($0.withAdminOption ? " (can grant it)" : "") }.joined(separator: ", "))
        rows.add("On at sign-in", account.defaultRoles.map { $0.shown(on: server) }.joined(separator: ", "))
        rows.add("Members", account.members.map { $0.shown(on: server) }.joined(separator: ", "))
        rows.add("Comment", account.comment)
        rows.add("Reserved", account.reservation?.explanation(for: account.name))
        return rows.rows
    }

    private static func password(_ account: MySQLAccount) -> String {
        var parts = [account.hasPassword ? "Set" + (account.passwordLastChanged.map { " " + MySQLServerText.when($0) } ?? "") : "Empty"]
        if account.isPasswordExpired { parts.append("expired") }
        if account.hasSecondaryPassword { parts.append("the previous one still works too") }
        return parts.joined(separator: "; ")
    }

    private static func lifetime(_ lifetime: MySQLPasswordLifetime, settings: MySQLAccountSettings?) -> String {
        switch lifetime {
        case .never: return "Never"
        case .days(let days): return "After \(MySQLServerText.plural(days, "day"))"
        case .serverDefault:
            guard let settings else { return "Server default" }
            return settings.defaultPasswordLifetime == 0 ? "Server default (never)" : "Server default (after \(MySQLServerText.plural(settings.defaultPasswordLifetime, "day")))"
        }
    }

    private static func tls(_ requirement: MySQLTLSRequirement) -> String {
        switch requirement {
        case .none: "Not required"
        case .ssl: "Required"
        case .x509: "Required, with a client certificate"
        case .specified: "Required, with a particular certificate or cipher"
        }
    }

    private static func limits(_ limits: MySQLResourceLimits) -> String {
        let parts = [(limits.queriesPerHour, "query", "queries", " an hour"), (limits.updatesPerHour, "update", "updates", " an hour"),
                     (limits.connectionsPerHour, "connection", "connections", " an hour"), (limits.userConnections, "connection", "connections", " at once")]
            .filter { $0.0 > 0 }.map { MySQLServerText.plural($0.0, $0.1, $0.2) + $0.3 }
            // MariaDB's MAX_STATEMENT_TIME (always 0 on MySQL).
            + (limits.statementSeconds > 0 ? ["\(limits.statementSeconds.formatted()) s a statement"] : [])
        return parts.isEmpty ? "None" : parts.joined(separator: ", ")
    }

    /// An Aurora instance, from what the cluster's topology said (its row in the tree).
    static func instance(_ node: RelationalExplorerNode) -> [Row] {
        var rows = Rows()
        rows.add("Kind", "Aurora instance")
        rows.add("Role", node.values["role"]?.capitalized)
        rows.add("Replica lag", node.values["replica_lag_ms"].flatMap { Double($0) }.map { "\(Int($0.rounded()).formatted()) ms" })
        if node.badges.contains(where: { $0.text == "Connected" }) { rows.add("Connected", "Yes: this connection reached it") }
        return rows.rows
    }

    // MARK: The server

    /// What the server said about itself as the connection signed in, and the Aurora instance it reached.
    static func server(_ server: MySQLServerInfo, aurora: AuroraInstanceInfo?) -> [Row] {
        var readOnly: [String] = []
        if server.superReadOnly { readOnly.append("super_read_only") } else if server.readOnly { readOnly.append("read_only") }
        if server.innoDBReadOnly { readOnly.append("innodb_read_only") }
        let names = switch server.lowerCaseTableNames {
        case 0: "As written, compared exactly"
        case 1: "In lower case"
        default: "As written, compared in lower case"
        }
        var rows = Rows()
        rows.add("Version", server.auroraVersion.map { "Aurora MySQL \($0), MySQL \(server.versionString)" } ?? server.versionString)
        rows.add("Instance", aurora.map { $0.serverID + ($0.isWriter ? " (writer)" : " (reader)") })
        rows.add("Host name", server.hostName)
        rows.add("Account", server.currentUser)
        rows.add("TLS", server.tlsVersion.map { [$0, server.tlsCipher].compactMap { $0 }.joined(separator: ", ") } ?? "None")
        rows.add("Read-only", readOnly.isEmpty ? "No" : "Yes (\(readOnly.joined(separator: ", ")))")
        rows.add("Character set", [server.characterSet, server.collation].filter { !$0.isEmpty }.joined(separator: ", "))
        rows.add("Time zone", server.timeZone == "SYSTEM" ? "The server’s (\(server.systemTimeZone))" : server.timeZone)
        rows.add("Table names", names)
        rows.add("Performance Schema", server.performanceSchema ? "On" : "Off")
        return rows.rows
    }

    // MARK: Lists

    /// What a table, view or routine holds, and the SQL mode code runs with, list by list, as the pane shows them under the
    /// properties.
    static func lists(of node: RelationalExplorerNode, subject: Subject?) -> [MySQLExplorerList] {
        switch (MySQLExplorerKind(rawValue: node.kind), subject) {
        case (.table?, .table(let details)?), (.view?, .table(let details)?):
            return [columns(of: details), indexes(of: details), foreignKeys(of: details), checks(of: details), triggers(of: details), partitions(of: details)]
                .filter { !$0.items.isEmpty }
        case (.storedProcedure?, .routine(let info)?), (.function?, .routine(let info)?):
            return [parameters(of: info), sqlMode(info.sqlMode)].filter { !$0.items.isEmpty }
        case (.trigger?, .table(let details)?):
            let trigger = details.triggers.first { MySQLQuoting.isSameText($0.name, node.target?.name ?? node.title) }
            return [sqlMode(trigger?.sqlMode ?? "")].filter { !$0.items.isEmpty }
        case (.event?, .event(let event, _)?):
            return [sqlMode(event.sqlMode)].filter { !$0.items.isEmpty }
        default:
            return []
        }
    }

    private static func columns(of details: MySQLTableDetails) -> MySQLExplorerList {
        let ref = details.details.object.ref
        let allFacts = Dictionary(details.columnFacts.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        return MySQLExplorerList(title: "Columns", folder: .columns, items: details.details.columns.map { column in
            let facts = allFacts[column.name]
            var parts = [column.type.name]
            if column.isPrimaryKey { parts.append("primary key") } else if !column.isNullable { parts.append("not null") }
            if facts?.isAutoIncrement == true { parts.append("AUTO_INCREMENT") }
            if let expression = column.computedExpression {
                parts.append((facts?.generation == .stored ? "stored" : "virtual") + ": " + expression)
            } else if let value = defaultText(column, facts) {
                parts.append("default " + value)
            }
            if let onUpdate = facts?.onUpdate { parts.append("on update " + onUpdate) }
            if let set = facts?.characterSet, details.view == nil, set != details.options.characterSet { parts.append(set) }
            if facts?.isInvisible == true { parts.append("invisible") }
            return MySQLExplorerList.Item(title: column.name, detail: parts.joined(separator: " · "), note: column.comment,
                                          target: .other(kind: MySQLExplorerKind.column.rawValue, database: ref.database, schema: nil, name: column.name, parent: ref))
        })
    }

    private static func indexes(of details: MySQLTableDetails) -> MySQLExplorerList {
        let ref = details.details.object.ref
        return MySQLExplorerList(title: "Indexes", folder: .indexes, items: details.indexFacts.map { index in
            let sizes = details.details.indexes.first { MySQLQuoting.isSameText($0.name, index.name) }
            var parts = [kind(of: index), index.parts.map(part).joined(separator: ", ")]
            if index.type == "HASH" { parts.append("HASH") }
            if !index.isVisible { parts.append("invisible") }
            if let size = bytes(sizes?.size) { parts.append(size) }
            if let reads = sizes?.scans { parts.append(MySQLServerText.plural(Int(reads), "read")) }
            return MySQLExplorerList.Item(title: index.name, detail: parts.joined(separator: " · "), note: index.comment, target: .index(ref, index.name),
                                          isDimmed: !index.isVisible)
        })
    }

    private static func foreignKeys(of details: MySQLTableDetails) -> MySQLExplorerList {
        let ref = details.details.object.ref
        return MySQLExplorerList(title: "Foreign Keys", folder: .foreignKeys, items: details.details.constraints.filter { $0.kind == .foreignKey }.map { key in
            var parts = ["(" + key.columns.joined(separator: ", ") + ")"
                + (key.foreignKey.map { " → " + name($0.table, from: ref.database) + " (" + $0.columns.joined(separator: ", ") + ")" } ?? "")]
            if let action = key.onDelete, action != .noAction, action != .restrict { parts.append("on delete " + action.rawValue.lowercased()) }
            if let action = key.onUpdate, action != .noAction, action != .restrict { parts.append("on update " + action.rawValue.lowercased()) }
            return MySQLExplorerList.Item(title: key.name, detail: parts.joined(separator: " · "),
                                          target: .other(kind: MySQLExplorerKind.foreignKey.rawValue, database: ref.database, schema: nil, name: key.name, parent: ref))
        })
    }

    private static func checks(of details: MySQLTableDetails) -> MySQLExplorerList {
        let ref = details.details.object.ref
        return MySQLExplorerList(title: "Checks", folder: .checks, items: details.details.constraints.filter { $0.kind == .check }.map { check in
            MySQLExplorerList.Item(title: check.name, detail: check.definition + (check.isEnabled ? "" : " · not enforced"),
                                   target: .other(kind: MySQLExplorerKind.checkConstraint.rawValue, database: ref.database, schema: nil, name: check.name, parent: ref),
                                   isDimmed: !check.isEnabled)
        })
    }

    private static func triggers(of details: MySQLTableDetails) -> MySQLExplorerList {
        let ref = details.details.object.ref
        return MySQLExplorerList(title: "Triggers", folder: .triggers, items: details.triggers.map { trigger in
            MySQLExplorerList.Item(title: trigger.name, detail: "\(trigger.timing) \(trigger.event)", target: .trigger(ref, trigger.name))
        })
    }

    private static func partitions(of details: MySQLTableDetails) -> MySQLExplorerList {
        let ref = details.details.object.ref
        guard let partitioning = details.partitioning else { return MySQLExplorerList(title: "Partitions", folder: .partitions, items: []) }
        return MySQLExplorerList(title: "Partitions", folder: .partitions, items: partitioning.partitions.map { partition in
            let parts = [holds(partition, method: partitioning.method), partition.estimatedRows.map { "about " + MySQLServerText.plural(Int($0), "row") },
                         bytes(partition.dataLength), partition.subpartitions.isEmpty ? nil : MySQLServerText.plural(partition.subpartitions.count, "subpartition")]
            return MySQLExplorerList.Item(title: partition.name, detail: parts.compactMap { $0 }.joined(separator: " · "), note: partition.comment,
                                          target: .other(kind: MySQLExplorerKind.partition.rawValue, database: ref.database, schema: nil, name: partition.name,
                                                         parent: ref))
        })
    }

    private static func parameters(of info: MySQLRoutineInfo) -> MySQLExplorerList {
        let isProcedure = info.routine.kind == .procedure
        return MySQLExplorerList(title: "Parameters", folder: nil, items: info.parameters.map { parameter in
            MySQLExplorerList.Item(title: parameter.name ?? "p\(parameter.position)",
                                   detail: [isProcedure ? parameter.mode : nil, parameter.type].compactMap { $0 }.joined(separator: " · "))
        })
    }

    // MARK: SQL

    /// The SQL a node is made of: a view's query, a trigger's or an event's statement.
    static func code(of node: RelationalExplorerNode, subject: Subject?) -> (title: String, text: String)? {
        switch (MySQLExplorerKind(rawValue: node.kind), subject) {
        case (.view?, .table(let details)?):
            return details.view.flatMap { $0.query.isEmpty ? nil : ("Query", $0.query) }
        case (.trigger?, .table(let details)?):
            return details.triggers.first { MySQLQuoting.isSameText($0.name, node.target?.name ?? node.title) }.flatMap { $0.body.isEmpty ? nil : ("Statement", $0.body) }
        case (.event?, .event(let event, _)?):
            return event.body.isEmpty ? nil : ("Statement", event.body)
        case (.sequence?, .table(let details)?):
            return details.createStatement.isEmpty ? nil : ("Definition", details.createStatement)
        default:
            return nil
        }
    }

    // MARK: Comments

    /// A node's comment as it was read, for the nodes whose comments can be changed here: a table, a table's column, a
    /// routine, an event. Nil for anything else (MySQL's views, keys and triggers have none; an index's is part of its
    /// definition).
    static func comment(of node: RelationalExplorerNode, subject: Subject?) -> String? {
        switch (MySQLExplorerKind(rawValue: node.kind), subject) {
        case (.table?, .table(let details)?) where details.view == nil:
            return details.options.comment
        case (.column?, .table(let details)?) where details.view == nil:
            return details.details.columns.first { MySQLQuoting.isSameText($0.name, node.target?.name ?? node.title) }.map { $0.comment ?? "" }
        case (.storedProcedure?, .routine(let info)?), (.function?, .routine(let info)?):
            return info.routine.comment ?? ""
        case (.event?, .event(let event, _)?):
            return event.comment ?? ""
        default:
            return nil
        }
    }
}

/// A list in the Details pane: what a table, view or routine holds of a kind, each with a line about it.
struct MySQLExplorerList: Identifiable {
    struct Item {
        var title: String
        var detail: String
        /// Its comment.
        var note: String?
        /// What it is in the tree, to show it there.
        var target: RelationalDefinitionTarget?
        var isDimmed = false
    }

    var title: String
    /// The folder of the node the items are in; nil for a list that isn't in the tree's folders.
    var folder: MySQLExplorerKind?
    var items: [Item]

    var id: String { title }
}
