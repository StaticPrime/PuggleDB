#if DEBUG
import AppKit
import PuggleDBKit

/// `-DBTool` in a PostgreSQL window (`-DBWindowKind postgresql -DBConnect 1`, with `-DBLivePostgres YES` for a real
/// server loaded from Tools/postgres-sample.sql): one of the window's administration tools or transfer sheets, open on
/// the first sample connection, for screenshots. `roles`, `role-editor`, `role-edit` and `role-drop` (`-DBRole name`),
/// `privileges` (of `-DBObject`: `public.customers`, a schema, the database), `status`, `activity` and `locks` (with
/// `-DBBlocking YES`, a process waiting on another's lock), `settings` (`-DBSearch` filters them), `health`, `profiler`,
/// `export`, `export-tables`, `export-sql`, `import`, `import-existing`, `paste`, `duplicate`, `dump`, `restore` (a dump
/// of `public` run into a new database, made again each time), `tasks`, `jobs` (an export and an analyze, in Operations),
/// and `menu` (the explorer's context menu items for `-DBObject`). With `privileges`, `-DBGrant role:PRIVILEGE,…`
/// ticks boxes.
extension DebugLaunchOptions {
    /// Connections kept open for the screenshot: a lock held, a statement waiting for it.
    private static var keptConnections: [any PostgresConnection] = []

    static func openPostgresTool(_ tool: String, connectionID: ConnectionProfile.ID, controller: PostgresWindowController, app: AppModel) async {
        let workspace = controller.workspace
        for _ in 0..<150 where workspace.connection(connectionID)?.databases == nil { try? await Task.sleep(for: .milliseconds(40)) }
        guard let connection = workspace.connection(connectionID), let session = connection.session else { return }
        let database = connection.profile.initialDatabase
        if let node = connection.database(database) {
            await node.loadSchemas()
            await node.schema("public")?.loadObjects()
        }
        try? await Task.sleep(for: .milliseconds(100))
        controller.explorer.reveal(.database(connection.id, database))
        controller.explorer.reveal(.schema(connection.id, database: database, schema: "public"))
        let selection = postgresSelection(defaults.string(forKey: "DBObject") ?? "public.customers", in: connection)
        workspace.treeSelection = selection
        let window = controller.window
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB PostgreSQL \(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if defaults.bool(forKey: "DBBlocking") { await holdLock(on: "public.orders", in: database, session: session) }
        switch tool {
        case "roles":
            controller.openRoles(for: selection)
        case "role-editor", "role-edit", "role-drop":
            guard let roles = workspace.openRoles(in: connection) else { return }
            for _ in 0..<100 where roles.roles.isEmpty { try? await Task.sleep(for: .milliseconds(40)) }
            let name = defaults.string(forKey: "DBRole") ?? "ann"
            if tool == "role-editor" {
                roles.add()
                roles.editor?.draft.name = "reporting"
                roles.editor?.draft.canCreateDatabases = true
                roles.editor?.draft.memberOf = ["pg_read_all_data"]
                roles.editor?.password = "correct horse"
                roles.editor?.confirmation = "correct horse"
                roles.editor?.comment = "Reads everything for the monthly reports"
            } else if let role = roles.role(named: name) {
                roles.selection = [role.id]
                if tool == "role-edit" { roles.edit(role) } else { roles.drop(role) }
                if tool == "role-drop" {
                    roles.dropping?.owned = .reassign
                    roles.dropping?.typedName = name
                }
            }
        case "privileges":
            controller.openPrivileges(for: selection)
            // `-DBGrant role:PRIVILEGE,…` ticks boxes, to see the statements they make.
            if let grants = defaults.string(forKey: "DBGrant"),
               let model = workspace.selectedTab?.adminTool.flatMap({ if case .privileges(let model) = $0 { model } else { nil } }) {
                model.load()
                for _ in 0..<100 where !model.hasLoaded || model.isLoading { try? await Task.sleep(for: .milliseconds(40)) }
                for grant in grants.split(separator: ",") {
                    let parts = grant.split(separator: ":").map(String.init)
                    if parts.count == 2 { model.toggle(parts[0], parts[1]) }
                }
            }
        case "status":
            workspace.openServerStatus(in: connection, pane: .charts)
            // Some work for the charts to show.
            Task {
                for index in 0..<40 {
                    _ = try? await session.query("SELECT count(*) FROM public.order_items WHERE quantity > \(index % 5)", in: database)
                    try? await Task.sleep(for: .milliseconds(60))
                }
            }
        case "activity", "locks":
            await runLongStatement("SELECT pg_catalog.pg_sleep(120) /* the monthly report */", in: database, session: session)
            let status = workspace.openServerStatus(in: connection, pane: tool == "locks" ? .locks : .activity)
            try? await Task.sleep(for: .milliseconds(600))
            await status?.loadActivity()
            if tool == "activity", let waiting = status?.processes.first(where: { !$0.blockedBy.isEmpty }) ?? status?.processes.first(where: { $0.state == "active" }) {
                status?.selectedProcessIDs = [waiting.processID]
            }
        case "settings":
            let status = workspace.openServerStatus(in: connection, pane: .settings)
            if let search = defaults.string(forKey: "DBSearch") { status?.settingsSearch = search }
        case "health":
            let health = workspace.openTableHealth(of: database, in: connection, schema: "public")
            for _ in 0..<100 where health?.tables.isEmpty != false { try? await Task.sleep(for: .milliseconds(40)) }
            health?.selection = [PGRelationRef(database: database, schema: "public", name: "orders")]
        case "profiler":
            workspace.openProfiler(in: connection, database: database)
        case "export":
            PostgresExportSheet.show(source: .relation(PGRelationRef(database: database, schema: "public", name: "customers"), nil), connection: connection, over: window)
        case "export-sql":
            let state = PostgresExportSheet.show(source: .relation(PGRelationRef(database: database, schema: "public", name: "products"), nil),
                                                 connection: connection, over: window)
            state?.format = .sql
        case "export-tables":
            controller.export(.schema(connection.id, database: database, schema: "public"))
        case "import", "import-existing":
            let url = folder.appendingPathComponent(tool == "import" ? "adoptions.csv" : "customers.csv")
            let text = tool == "import" ? """
                name,breed,age,adopted,adopted_on,owner,weight_kg
                Biscuit,Pug,3,true,2024-03-01,Ann Lee,8.2
                Waffles,Puggle,2,false,,,10.5
                Noodle,Pug,7,true,2023-11-18,Sam Ortiz,9
                Pickle,Pug,1,false,,,6.75
                """ : """
                Name,EMAIL,city,country,vip
                Ada Lovelace,ada@example.com,London,GB,true
                Grace Hopper,grace@example.com,Arlington,US,false
                """
            try? Data(text.utf8).write(to: url)
            PostgresImportSheet.show(connection: connection, database: database, schema: "public", table: tool == "import" ? nil : "customers", file: url,
                                     over: window)
        case "paste":
            let clipboard = PostgresTableClipboard(connection: connection, tables: [
                PGRelationRef(database: database, schema: "public", name: "products"),
                PGRelationRef(database: database, schema: "public", name: "categories"),
            ])
            PostgresPasteTablesSheet.show(clipboard, into: connection, database: database, schema: "analytics", over: window)
        case "duplicate":
            PostgresPasteTablesSheet.duplicate(PGRelationRef(database: database, schema: "public", name: "customers"), in: connection, over: window)
        case "dump":
            PostgresDumpSheet.show(scope: .schemas(database: database, ["public"]), connection: connection, over: window)
        case "restore":
            let file = folder.appendingPathComponent("public.sql")
            _ = try? await PGDumpJob(scope: .schemas(database: database, ["public"]), file: file).run(session: session)
            // A command for the command-line client, to see it skipped.
            if let dump = try? String(contentsOf: file, encoding: .utf8) {
                try? Data(("\\set ON_ERROR_STOP on\n" + dump + "\nSELECT * FROM no_such_table;\n").utf8).write(to: file)
            }
            _ = try? await session.execute("DROP DATABASE IF EXISTS pugshop_restored WITH (FORCE)", in: database)
            await connection.loadDatabases()
            let restore = PostgresRestoreSheet.show(connection: connection, database: database, file: file, over: window)
            restore?.createsDatabase = true
            restore?.newDatabase = "pugshop_restored"
            restore?.stopsOnError = false
            if defaults.bool(forKey: "DBRun") { restore?.start() }
        case "tasks":
            let customers = PGRelationRef(database: database, schema: "public", name: "customers")
            let now = Date()
            var tasks: [TaskDefinition] = []
            if let location = try? TaskLocation(url: folder.appendingPathComponent("customers.csv"), isFolder: false, bookmarksFolder: true),
               let dumpLocation = try? TaskLocation(url: folder.appendingPathComponent("pugshop.sql"), isFolder: false, bookmarksFolder: true) {
                tasks.append(TaskDefinition(name: "Customers to CSV", job: .postgresExport(PGExportTask(connectionID: connection.id, source: .relation(customers, nil),
                                                                                                     format: .csv(CSVExportOptions()), destination: location))))
                tasks.append(TaskDefinition(name: "Nightly dump", job: .postgresDump(PGDumpTask(connectionID: connection.id, scope: .database(database),
                                                                                                 destination: dumpLocation, datesFileNames: true)),
                                            schedule: TaskSchedule(recurrence: .daily(hour: 2, minute: 30), start: now)))
            }
            tasks.append(TaskDefinition(name: "Products to analytics", job: .postgresCopy(PGCopyTask(
                sourceConnectionID: connection.id, targetConnectionID: connection.id, sources: [PGRelationRef(database: database, schema: "public", name: "products")],
                targetDatabase: database, targetSchema: "analytics", existing: .replace)),
                schedule: TaskSchedule(recurrence: .weekly(weekdays: [2], hour: 6, minute: 0), start: now)))
            for task in tasks { app.tasks.save(task) }
            if let first = tasks.first {
                app.tasks.run(first)
                for _ in 0..<150 where app.tasks.library.lastRun(of: first.id) == nil { try? await Task.sleep(for: .milliseconds(40)) }
                TasksWindowController.show(app.tasks, selecting: first.id)
            }
        case "jobs":
            let customers = PGRelationRef(database: database, schema: "public", name: "customers")
            PostgresExportSheet.show(source: .relation(customers, nil), connection: connection, over: window)?
                .start(to: .file(folder.appendingPathComponent("customers.csv")))
            try? await Task.sleep(for: .milliseconds(600))
            PostgresTableHealthModel(database: database, connection: connection, session: session)
                .run(.analyze, on: [customers, PGRelationRef(database: database, schema: "public", name: "orders")])
        case "menu":
            guard let selection else { return }
            let menu = NSMenu()
            controller.addTransferItems(to: menu, for: selection)
            let view = controller.explorer.view
            DispatchQueue.main.async { menu.popUp(positioning: nil, at: NSPoint(x: 120, y: view.bounds.height - 260), in: view) }
        default:
            break
        }
        controller.window?.toolbar?.validateVisibleItems()
    }

    /// "public.customers" as a table, "pugshop" (the database) as itself, anything else as a schema.
    private static func postgresSelection(_ object: String, in connection: PostgresOpenConnection) -> PostgresTreeSelection? {
        let database = connection.profile.initialDatabase
        if object == database { return .database(connection.id, database) }
        let parts = object.split(separator: ".", maxSplits: 1).map(String.init)
        if parts.count == 2 {
            if let function = connection.database(database)?.schema(parts[0])?.functions?.first(where: { $0.name == parts[1] }) {
                return .function(connection.id, database: database, schema: parts[0], oid: function.oid)
            }
            return .relation(connection.id, PGRelationRef(database: database, schema: parts[0], name: parts[1]))
        }
        return .schema(connection.id, database: database, schema: object)
    }

    /// A transaction holding a table's lock, and a statement waiting for it, on connections of their own.
    private static func holdLock(on table: String, in database: String, session: any PostgresSession) async {
        guard let holder = try? await session.openConnection(to: database), let waiter = try? await session.openConnection(to: database) else { return }
        _ = try? await holder.execute("BEGIN; LOCK TABLE \(table) IN ACCESS EXCLUSIVE MODE", parameters: [])
        keptConnections += [holder, waiter]
        Task { _ = try? await waiter.execute("UPDATE \(table) SET status = status WHERE id = 1 /* waits for the lock */", parameters: []) }
        try? await Task.sleep(for: .milliseconds(300))
    }

    private static func runLongStatement(_ sql: String, in database: String, session: any PostgresSession) async {
        guard let runner = try? await session.openConnection(to: database) else { return }
        keptConnections.append(runner)
        Task { _ = try? await runner.execute(sql, parameters: []) }
        try? await Task.sleep(for: .milliseconds(200))
    }
}
#endif
