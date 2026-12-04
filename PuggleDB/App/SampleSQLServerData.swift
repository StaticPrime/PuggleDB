#if DEBUG
import Foundation
import PuggleDBKit

/// What an area adds to the sample SQL Server (`SampleSQLServerData`): canned runs and procedure calls, a responder for
/// SQL the runs don't have, databases, tables, routines and rows, explorer nodes, and scripts. Each area returns its own
/// from `App/SampleSQLServer+<Area>.swift`; everything is merged once, the base first, then the areas in order.
nonisolated struct SampleSQLServerCanned: Sendable {
    /// What a batch sends back, by its SQL as typed (compared without case, with every run of white space as one space,
    /// and without a final semicolon): `"SELECT name FROM sys.databases": [.columns(…), .rows(…), .resultEnded(…)]`.
    var runs: [String: [RelationalEvent]] = [:]
    /// Batches that take a while before they answer (a WAITFOR, a long report), by their SQL as `runs` keeps it. Stop
    /// cancels them.
    var delays: [String: Duration] = [:]
    /// What a procedure call sends back, by the procedure's name as called ("dbo.usp_PlaceOrder", "sp_who2").
    var procedures: [String: [RelationalEvent]] = [:]
    /// Answers what neither `runs` nor `procedures` has, or nil to pass it on; the first area that answers wins. It may
    /// look at the SQL as it likes (`request.sql`, `request.key`, `request.database`).
    var respond: (@Sendable (SampleSQLServerRequest) -> [RelationalEvent]?)?
    /// More databases.
    var databases: [RelationalDatabase] = []
    /// More schemas, by database.
    var schemas: [String: [RelationalSchema]] = [:]
    /// Objects listed without details (sequences, synonyms).
    var objects: [RelationalObject] = []
    /// Tables and views with their columns, keys, indexes and the rest (their objects are listed too).
    var details: [RelationalTableDetails] = []
    var routines: [RelationalRoutine] = []
    /// A table's rows (canonical text, nil for NULL, in its columns' order), which `SELECT * FROM schema.table` and
    /// Select Top Rows' SELECT return.
    var rows: [RelationalObjectRef: [RelationalRow]] = [:]
    /// Explorer nodes added under a node, by that node's ID ("" for the top), after the ones the sample makes.
    var nodes: [String: [RelationalExplorerNode]] = [:]
    /// Scripts by object and kind (`SampleSQLServerData.scriptKey(_:_:)`): what Script As, Show DDL and the catalog's
    /// definitions return.
    var scripts: [String: String] = [:]
}

/// The sample SQL Server's data: the base (here) and every area's, merged once (`merged`).
nonisolated struct SampleSQLServerData: Sendable {
    /// Every area's canned data, the base first. Responders are asked in this order, so an area whose responder answers
    /// whole families of statements (the server tools' ALTER DATABASE, DBCC, GRANT and KILL) comes after the areas
    /// that answer particular ones of those.
    static var areas: [SampleSQLServerCanned] { [base, console, table, explorer, structure, transfer, plans, adminData, adminServer] }

    /// The data every sample session answers from.
    static let merged = SampleSQLServerData(areas)

    let runs: [String: [RelationalEvent]]
    let delays: [String: Duration]
    let procedures: [String: [RelationalEvent]]
    let responders: [@Sendable (SampleSQLServerRequest) -> [RelationalEvent]?]
    let allDatabases: [RelationalDatabase]
    /// Schemas by database, its name in lower case.
    let schemas: [String: [RelationalSchema]]
    let objects: [RelationalObject]
    let details: [RelationalObjectRef: RelationalTableDetails]
    let routines: [RelationalRoutine]
    let rows: [RelationalObjectRef: [RelationalRow]]
    let addedNodes: [String: [RelationalExplorerNode]]
    let scripts: [String: String]

    init(_ areas: [SampleSQLServerCanned]) {
        var runs: [String: [RelationalEvent]] = [:]
        var delays: [String: Duration] = [:]
        var procedures: [String: [RelationalEvent]] = [:]
        var schemas: [String: [RelationalSchema]] = [:]
        var details: [RelationalObjectRef: RelationalTableDetails] = [:]
        var rows: [RelationalObjectRef: [RelationalRow]] = [:]
        var nodes: [String: [RelationalExplorerNode]] = [:]
        var scripts: [String: String] = [:]
        for area in areas {
            for (sql, events) in area.runs { runs[Self.key(sql)] = events }
            for (sql, delay) in area.delays { delays[Self.key(sql)] = delay }
            for (name, events) in area.procedures { procedures[Self.key(name)] = events }
            for (database, list) in area.schemas { schemas[database.lowercased(), default: []] += list }
            for item in area.details { details[item.object.ref] = item }
            rows.merge(area.rows) { _, new in new }
            for (parent, list) in area.nodes { nodes[parent, default: []] += list }
            scripts.merge(area.scripts) { _, new in new }
        }
        // Tables with rows answer the SELECTs Select Top Rows and people write.
        for (ref, tableRows) in rows {
            guard let columns = details[ref]?.columns else { continue }
            let events = Self.result(columns.map { RelationalColumn(name: $0.name, type: $0.type, origin: RelationalColumnOrigin(object: ref, column: $0.name)) },
                                     tableRows)
            for sql in ["SELECT * FROM \(ref.schema).\(ref.name)", "SELECT * FROM [\(ref.schema)].[\(ref.name)]",
                        "SELECT TOP (1000) * FROM [\(ref.schema)].[\(ref.name)]", "SELECT TOP 1000 * FROM [\(ref.schema)].[\(ref.name)]"]
            where runs[Self.key(sql)] == nil {
                runs[Self.key(sql)] = events
            }
        }
        self.runs = runs
        self.delays = delays
        self.procedures = procedures
        responders = areas.compactMap(\.respond)
        allDatabases = areas.flatMap(\.databases).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        self.schemas = schemas
        let detailed = Set(details.keys)
        objects = areas.flatMap(\.objects).filter { !detailed.contains($0.ref) } + details.values.map(\.object)
        self.details = details
        routines = areas.flatMap(\.routines)
        self.rows = rows
        addedNodes = nodes
        self.scripts = scripts
    }

    /// SQL as the canned runs keep it: in lower case, every run of white space one space, without a final semicolon.
    static func key(_ sql: String) -> String {
        var text = sql.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        while text.hasSuffix(";") { text.removeLast() }
        return text.trimmingCharacters(in: .whitespaces)
    }

    // MARK: Answering

    /// What a request gets back, and how long it takes first: a procedure's canned answer (else its return status, 0),
    /// a batch's canned run, else what an area's responder says, else an error saying the sample has no answer.
    func answer(to request: SampleSQLServerRequest) -> (events: [RelationalEvent], delay: Duration?) {
        if let procedure = request.procedure {
            return (procedures[Self.key(procedure)] ?? [.returnStatus(0)], nil)
        }
        let key = request.key
        if let events = runs[key] { return (events, delays[key]) }
        for respond in responders {
            if let events = respond(request) { return (events, delays[key]) }
        }
        return ([.message(RelationalMessage(severity: .error, code: "50000", number: 50_000, state: 1, level: 16,
                                            message: "PuggleDB’s sample server has no answer for this SQL.", line: 1,
                                            server: request.server.serverName))], nil)
    }

    /// A result set's events: its columns, its rows, and how many there were.
    static func result(_ columns: [RelationalColumn], _ rows: [RelationalRow]) -> [RelationalEvent] {
        [.columns(columns), .rows(RelationalRowBatch(rows: rows)),
         .resultEnded(rowCount: rows.count, summary: rows.count == 1 ? "(1 row affected)" : "(\(rows.count) rows affected)")]
    }

    /// A result of one value in a column without a name, as `SELECT @@VERSION` returns it.
    static func value(_ text: String?, _ type: RelationalColumnType) -> [RelationalEvent] {
        result([RelationalColumn(name: "", type: type)], [[text]])
    }

    // MARK: The catalog

    /// The databases a session lists: Azure SQL Database has `master` and the user databases, no other system ones.
    func databases(azure: Bool) -> [RelationalDatabase] {
        azure ? allDatabases.filter { !$0.isSystem || $0.name == "master" } : allDatabases
    }

    /// A table's or view's details, or the error SQL Server gives for one that isn't there. Names are compared without
    /// case, or scalar by scalar when `exact` (a server whose collation is binary, `SampleSQLServer.twinsHost`'s).
    func details(of object: RelationalObjectRef, exact: Bool = false) throws -> RelationalTableDetails {
        if let found = details[object] ?? details.first(where: { Self.same($0.key, object, exact: exact) })?.value { return found }
        throw RelationalStatementError(RelationalMessage(severity: .error, code: "208", number: 208, state: 1, level: 16,
                                                         message: "Invalid object name '\(object.schema).\(object.name)'."))
    }

    /// The key of a script of an object, for `SampleSQLServerCanned.scripts`: "create:pugshop.dbo.Orders".
    static func scriptKey(_ kind: RelationalScriptKind, _ target: RelationalDefinitionTarget) -> String {
        let place: String = switch target {
        case .object(let ref, _): "\(ref.database).\(ref.schema).\(ref.name)"
        case .routine(let routine): "\(routine.database).\(routine.schema).\(routine.name)"
        case .schema(let database, let name): "\(database).\(name)"
        case .index(let ref, let name), .trigger(let ref, let name): "\(ref.database).\(ref.schema).\(ref.name).\(name)"
        case .other(let kind, let database, let schema, let name, _): [kind, database, schema, name].compactMap { $0 }.joined(separator: ".")
        }
        return kind.rawValue + ":" + place
    }

    /// A script of an object: the canned one, else a comment that says the sample has none.
    func script(_ kind: RelationalScriptKind, for target: RelationalDefinitionTarget) -> String {
        scripts[Self.scriptKey(kind, target)] ?? "-- PuggleDB’s sample server has no \(kind.displayName) script for \(target.name).\n"
    }

    /// Whether two objects are one: their names without case, or scalar by scalar when `exact`.
    private static func same(_ lhs: RelationalObjectRef, _ rhs: RelationalObjectRef, exact: Bool = false) -> Bool {
        if exact { return lhs == rhs }
        return lhs.database.caseInsensitiveCompare(rhs.database) == .orderedSame && lhs.schema.caseInsensitiveCompare(rhs.schema) == .orderedSame
            && lhs.name.caseInsensitiveCompare(rhs.name) == .orderedSame
    }

    // MARK: The explorer tree

    /// A node's children ("" for the top nodes): the folders and objects the sample makes from its data, then what areas
    /// added under the node.
    func children(of id: String, azure: Bool) -> [RelationalExplorerNode] {
        made(id, azure: azure) + (addedNodes[id] ?? [])
    }

    /// Every node down from the top, for the explorer's search.
    func allNodes(azure: Bool) -> [RelationalExplorerNode] {
        var found: [RelationalExplorerNode] = []
        var queue = children(of: "", azure: azure)
        while !queue.isEmpty {
            let node = queue.removeFirst()
            found.append(node)
            if node.isExpandable { queue += children(of: node.id, azure: azure) }
        }
        return found
    }

    private func made(_ id: String, azure: Bool) -> [RelationalExplorerNode] {
        func folder(_ id: String, _ kind: String, _ title: String, _ symbol: String, database: String? = nil) -> RelationalExplorerNode {
            RelationalExplorerNode(id: id, kind: kind, title: title, symbol: symbol, isExpandable: true, database: database)
        }
        switch id {
        case "":
            let top = [folder("databases", "databases", "Databases", "cylinder.split.1x2"), folder("security", "security", "Security", "lock.shield")]
            guard !azure else { return top }
            return top + [folder("serverObjects", "serverObjects", "Server Objects", "shippingbox"),
                          folder("management", "management", "Management", "wrench.and.screwdriver"),
                          folder("agent", "agent", "SQL Server Agent", "clock.arrow.2.circlepath")]
        case "databases":
            let system = azure ? [] : [folder("databases/system", "systemDatabases", "System Databases", "folder")]
            return system + databases(azure: azure).filter { !$0.isSystem }.map(databaseNode)
        case "databases/system":
            return databases(azure: azure).filter(\.isSystem).map(databaseNode)
        case "security":
            return [folder("security/logins", "logins", "Logins", "person.2"), folder("security/roles", "serverRoles", "Server Roles", "person.3")]
        case "security/logins":
            return [login("sa", isDisabled: azure), login("pug"), login("pug_reports"), login("PUGSHOP\\backup", isDisabled: true)]
        case "security/roles":
            return ["sysadmin", "serveradmin", "securityadmin", "dbcreator", "public"].map { role in
                RelationalExplorerNode(id: "security/role:" + role, kind: "serverRole", title: role, symbol: "person.3",
                                       target: .other(kind: "serverRole", database: nil, schema: nil, name: role, parent: nil))
            }
        case "serverObjects":
            return [folder("serverObjects/linkedServers", "linkedServers", "Linked Servers", "link")]
        case "management":
            return [folder("management/events", "extendedEvents", "Extended Events", "waveform.path.ecg"),
                    folder("management/logs", "errorLogs", "SQL Server Logs", "doc.text")]
        case "management/events":
            return [RelationalExplorerNode(id: "management/event:system_health", kind: "xeSession", title: "system_health", symbol: "waveform.path.ecg",
                                           badges: [RelationalExplorerBadge("Running", style: .info)],
                                           target: .other(kind: "xeSession", database: nil, schema: nil, name: "system_health", parent: nil))]
        case "agent":
            return [folder("agent/jobs", "jobs", "Jobs", "list.bullet.clipboard")]
        case "agent/jobs":
            return [job("Nightly pugshop backup"), job("Index maintenance"), job("Purge old page views", isDisabled: true)]
        default:
            return made(databaseID: id)
        }
    }

    /// The nodes under a database's node: its folders, their objects, and an object's columns, keys and indexes.
    private func made(databaseID id: String) -> [RelationalExplorerNode] {
        guard id.hasPrefix("db:") else { return [] }
        let path = id.dropFirst(3).split(separator: "/", maxSplits: 1).map(String.init)
        let database = path[0]
        let rest = path.count > 1 ? path[1] : ""
        func folder(_ part: String, _ kind: String, _ title: String, _ symbol: String) -> RelationalExplorerNode {
            RelationalExplorerNode(id: "db:\(database)/\(part)", kind: kind, title: title, symbol: symbol, isExpandable: true, database: database)
        }
        let inDatabase = objects.filter { $0.ref.database.caseInsensitiveCompare(database) == .orderedSame }
            .sorted { $0.ref.displayName.localizedStandardCompare($1.ref.displayName) == .orderedAscending }
        switch rest {
        case "":
            return [folder("tables", "tables", "Tables", "tablecells"), folder("views", "views", "Views", "eye"),
                    folder("synonyms", "synonyms", "Synonyms", "arrow.triangle.turn.up.right.diamond"),
                    folder("programmability", "programmability", "Programmability", "curlybraces"), folder("security", "databaseSecurity", "Security", "lock")]
        case "tables":
            return inDatabase.filter { $0.kind == .table || $0.kind == .partitionedTable }.map { objectNode($0, kind: "table", symbol: "tablecells") }
        case "views":
            return inDatabase.filter { $0.kind == .view }.map { objectNode($0, kind: "view", symbol: "eye") }
        case "synonyms":
            return inDatabase.filter { $0.kind == .synonym }.map { objectNode($0, kind: "synonym", symbol: "arrow.triangle.turn.up.right.diamond") }
        case "programmability":
            return [folder("programmability/procedures", "procedures", "Stored Procedures", "gearshape"),
                    folder("programmability/functions", "functions", "Functions", "function"),
                    folder("programmability/sequences", "sequences", "Sequences", "number")]
        case "programmability/procedures":
            return routineNodes(database: database) { $0.kind == .procedure }
        case "programmability/functions":
            return routineNodes(database: database) { $0.kind != .procedure }
        case "programmability/sequences":
            return inDatabase.filter { $0.kind == .sequence }.map { objectNode($0, kind: "sequence", symbol: "number") }
        case "security":
            return [folder("security/users", "users", "Users", "person"), folder("security/schemas", "schemas", "Schemas", "folder")]
        case "security/users":
            return ["dbo", "guest", "pug_reports"].map { user in
                RelationalExplorerNode(id: "db:\(database)/security/user:\(user)", kind: "user", title: user, symbol: "person", isDimmed: user == "guest",
                                       database: database, target: .other(kind: "user", database: database, schema: nil, name: user, parent: nil))
            }
        case "security/schemas":
            return (schemas[database.lowercased()] ?? []).map { schema in
                RelationalExplorerNode(id: "db:\(database)/schema:\(schema.name)", kind: "schema", title: schema.name, symbol: "folder",
                                       isDimmed: schema.isSystem, database: database, target: .schema(database: database, name: schema.name))
            }
        default:
            return objectChildren(database: database, path: rest)
        }
    }

    /// An object's folders ("table:dbo.Orders" → Columns, Keys, Indexes), or a folder's items.
    private func objectChildren(database: String, path: String) -> [RelationalExplorerNode] {
        let parts = path.split(separator: "/").map(String.init)
        guard let head = parts.first, let colon = head.firstIndex(of: ":") else { return [] }
        let qualified = String(head[head.index(after: colon)...])
        guard let dot = qualified.firstIndex(of: ".") else { return [] }
        let ref = RelationalObjectRef(database: database, schema: String(qualified[..<dot]), name: String(qualified[qualified.index(after: dot)...]))
        guard let details = try? details(of: ref) else { return [] }
        let base = "db:\(database)/\(head)"
        if parts.count == 1 {
            var folders = [RelationalExplorerNode(id: base + "/columns", kind: "columns", title: "Columns", symbol: "list.bullet", isExpandable: true,
                                                  database: database, object: ref)]
            if details.object.kind != .view {
                folders.append(RelationalExplorerNode(id: base + "/keys", kind: "keys", title: "Keys", symbol: "key", isExpandable: true, database: database,
                                                      object: ref))
                folders.append(RelationalExplorerNode(id: base + "/indexes", kind: "indexes", title: "Indexes", symbol: "list.number", isExpandable: true,
                                                      database: database, object: ref))
            }
            return folders
        }
        switch parts[1] {
        case "columns":
            return details.columns.map { column in
                let key = column.isPrimaryKey ? "PK, " : (column.references != nil ? "FK, " : "")
                return RelationalExplorerNode(id: base + "/columns/column:" + column.name, kind: "column", title: column.name,
                                              detail: "(" + key + column.type.name + (column.isNullable ? ", null)" : ", not null)"),
                                              symbol: column.isPrimaryKey ? "key.fill" : "line.3.horizontal", database: database, object: ref,
                                              values: ["position": String(column.position)])
            }
        case "keys":
            return details.constraints.filter { $0.kind == .primaryKey || $0.kind == .foreignKey || $0.kind == .unique }.map { constraint in
                RelationalExplorerNode(id: base + "/keys/key:" + constraint.name, kind: "key", title: constraint.name, symbol: "key", database: database,
                                       object: ref, target: .other(kind: "constraint", database: database, schema: ref.schema, name: constraint.name, parent: ref))
            }
        case "indexes":
            return details.indexes.map { index in
                RelationalExplorerNode(id: base + "/indexes/index:" + index.name, kind: "index", title: index.name,
                                       detail: "(" + (index.isUnique ? "Unique, " : "") + (index.isClustered ? "Clustered)" : "Non-Clustered)"),
                                       symbol: "list.number", database: database, object: ref, target: .index(ref, index.name))
            }
        default:
            return []
        }
    }

    private func databaseNode(_ database: RelationalDatabase) -> RelationalExplorerNode {
        let state = database.state.uppercased()
        let badges = state.isEmpty || state == "ONLINE" ? [] : [RelationalExplorerBadge(database.state.capitalized, style: state == "SUSPECT" ? .critical : .warning)]
        return RelationalExplorerNode(id: "db:" + database.name, kind: "database", title: database.name, symbol: "cylinder", badges: badges,
                                      isExpandable: database.allowsConnections, isDimmed: !database.allowsConnections, database: database.name,
                                      target: .other(kind: "database", database: database.name, schema: nil, name: database.name, parent: nil))
    }

    private func objectNode(_ object: RelationalObject, kind: String, symbol: String) -> RelationalExplorerNode {
        var badges: [RelationalExplorerBadge] = []
        if object.traits.contains(.temporal) { badges.append(RelationalExplorerBadge("System-Versioned", style: .info)) }
        if object.traits.contains(.historyTable) { badges.append(RelationalExplorerBadge("History", style: .neutral)) }
        let expandable = kind == "table" || kind == "view"
        let prefix = kind == "view" ? "view" : (kind == "table" ? "table" : kind)
        return RelationalExplorerNode(id: "db:\(object.ref.database)/\(prefix):\(object.ref.schema).\(object.ref.name)", kind: kind,
                                      title: object.ref.displayName, detail: object.estimatedRows >= 0 ? "\(object.estimatedRows.formatted()) rows" : nil,
                                      symbol: symbol, badges: badges, isExpandable: expandable, database: object.ref.database, object: object.ref,
                                      target: .object(object.ref, object.kind), values: ["object_id": object.objectID])
    }

    private func routineNodes(database: String, where matches: (RelationalRoutine) -> Bool) -> [RelationalExplorerNode] {
        routines.filter { $0.database.caseInsensitiveCompare(database) == .orderedSame && matches($0) }.map { routine in
            RelationalExplorerNode(id: "db:\(database)/routine:\(routine.schema).\(routine.name)", kind: routine.kind == .procedure ? "procedure" : "function",
                                   title: routine.schema + "." + routine.name, symbol: routine.kind == .procedure ? "gearshape" : "function",
                                   database: database, target: .routine(routine), values: ["object_id": routine.routineID])
        }
    }

    private func login(_ name: String, isDisabled: Bool = false) -> RelationalExplorerNode {
        RelationalExplorerNode(id: "security/login:" + name, kind: "login", title: name, symbol: "person", isDimmed: isDisabled,
                               target: .other(kind: "login", database: nil, schema: nil, name: name, parent: nil))
    }

    private func job(_ name: String, isDisabled: Bool = false) -> RelationalExplorerNode {
        RelationalExplorerNode(id: "agent/job:" + name, kind: "job", title: name, symbol: "list.bullet.clipboard", isDimmed: isDisabled,
                               target: .other(kind: "job", database: nil, schema: nil, name: name, parent: nil))
    }
}
#endif
