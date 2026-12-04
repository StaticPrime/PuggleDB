#if DEBUG
import AppKit
import PuggleDBKit

extension SelfTest {
    /// The PostgreSQL self-test's checks of the admin (see SelfTest+Postgres.swift), on the sample database: roles,
    /// privileges, the server's status, activity, locks and settings, table health, the profiler, and the transfers
    /// (export and import, copying tables, dump and restore, tasks), driven through the tabs' and sheets' own models.
    /// What they make is named `puggledb_selftest…` and is gone when they end.
    static func checkPostgresAdmin(app: AppModel, controller: PostgresWindowController, connection: PostgresOpenConnection) async {
        guard let session = connection.session else {
            check("the admin checks have a connected session", false)
            return
        }
        let database = connection.profile.initialDatabase
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB self-test \(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        await checkPostgresRoles(controller: controller, connection: connection, session: session, database: database)
        await checkPostgresServerStatus(controller: controller, connection: connection, session: session, database: database)
        await checkPostgresTableHealth(controller: controller, connection: connection, database: database)
        await checkPostgresProfiler(controller: controller, connection: connection, session: session, database: database)
        await checkPostgresExportImport(controller: controller, connection: connection, session: session, database: database, folder: folder)
        await checkPostgresTableCopy(app: app, controller: controller, connection: connection, session: session, database: database)
        await checkPostgresDumpRestore(controller: controller, connection: connection, session: session, database: database, folder: folder)
        await checkPostgresTasks(app: app, controller: controller, connection: connection, session: session, database: database, folder: folder)
        controller.workspace.closeTabs { $0.adminTool != nil }
    }

    /// The text of a query's first value, nil when it fails.
    private static func value(_ sql: String, in database: String, session: any PostgresSession) async -> String? {
        guard let result = try? await session.query(sql, in: database) else { return nil }
        return result.rows.first?.first ?? nil
    }

    /// Waits for an operation to end, and says how it ended.
    private static func finish(_ operation: OperationsModel.Operation?, seconds: Double = 60) async -> TransferReport? {
        guard let operation else { return nil }
        _ = await waitFor(seconds) { !operation.isRunning }
        return operation.report
    }

    // MARK: Roles and privileges

    /// Two roles whose names differ only in how an accent is written are two roles to PostgreSQL: the Privileges grid
    /// gives each a row and boxes of its own, and taking one off revokes only what it had.
    private static func checkPostgresTwinRolePrivileges(workspace: PostgresWorkspaceModel, connection: PostgresOpenConnection,
                                                        session: any PostgresSession, database: String) async {
        let role = writtenTwoWays("puggledb_selftest_r")
        let composed = PostgresSQL.quoteIdentifier(role.composed), decomposed = PostgresSQL.quoteIdentifier(role.decomposed)
        let table = "puggledb_selftest_twins"
        let cleanUp = "DROP TABLE IF EXISTS public.\(table); DROP ROLE IF EXISTS \(composed); DROP ROLE IF EXISTS \(decomposed)"
        _ = try? await session.execute(cleanUp, in: database)
        let made = (try? await session.execute("CREATE ROLE \(composed) NOLOGIN; CREATE ROLE \(decomposed) NOLOGIN; CREATE TABLE public.\(table) (id integer); "
            + "GRANT SELECT ON public.\(table) TO \(composed); GRANT UPDATE ON public.\(table) TO \(decomposed)", in: database)) != nil
        let target = PostgresPrivilegeTarget.relation(PGRelationRef(database: database, schema: "public", name: table), kind: .table)
        guard made, let privileges = workspace.openPrivileges(of: target, in: connection) else {
            check("privileges: two roles whose names differ only in how an accent is written, and a table each has a privilege on, are made", false)
            _ = try? await session.execute(cleanUp, in: database)
            return
        }
        privileges.load()
        _ = await waitFor(10) { privileges.hasLoaded && !privileges.isLoading }
        let rows = privileges.grantees.filter { ScalarName.same($0, role.composed) || ScalarName.same($0, role.decomposed) }
        check("privileges: two roles whose names differ only in how an accent is written each have a row of their own, with their own boxes",
              rows.count == 2 && privileges.cell(role.composed, "SELECT") == .granted && privileges.cell(role.composed, "UPDATE") == .none
                  && privileges.cell(role.decomposed, "UPDATE") == .granted && privileges.cell(role.decomposed, "SELECT") == .none && !privileges.hasChanges,
              "\(rows.count) rows; \(privileges.statements.joined(separator: "; "))")
        privileges.remove(role.decomposed)
        let revoke = "REVOKE UPDATE ON public.\(table) FROM \(decomposed)"
        check("privileges: taking one of the two off the grid revokes only what it had",
              privileges.statements.count == 1 && privileges.statements.first.map { ScalarName.same($0, revoke) } == true,
              privileges.statements.joined(separator: "; "))
        privileges.apply()
        let revoked = await waitFor(10) { !privileges.isApplying && !privileges.original.contains { ScalarName.same($0.grantee, role.decomposed) } }
        check("privileges: …and the other keeps what it has",
              revoked && privileges.original.contains { ScalarName.same($0.grantee, role.composed) && $0.privilege.uppercased() == "SELECT" },
              privileges.notice?.text ?? "")
        workspace.closeTabs { $0.adminTool == .privileges(privileges) }
        _ = try? await session.execute(cleanUp, in: database)
    }

    private static func checkPostgresRoles(controller: PostgresWindowController, connection: PostgresOpenConnection, session: any PostgresSession,
                                           database: String) async {
        let name = "puggledb_selftest_role"
        let renamed = name + "_renamed"
        let owned = "public.puggledb_selftest_owned"
        _ = try? await session.execute("DROP TABLE IF EXISTS \(owned); DROP ROLE IF EXISTS \(name); DROP ROLE IF EXISTS \(renamed)", in: database)
        let workspace = controller.workspace
        controller.manageRoles(nil)
        guard let roles = workspace.selectedTab?.adminTool.flatMap({ if case .roles(let model) = $0 { model } else { nil } }) else {
            check("Manage Roles opens the Roles tab", false)
            return
        }
        roles.load()
        check("the Roles tab lists the server’s roles, keeping the built-in ones apart",
              await waitFor(10) { roles.hasLoaded && !roles.isLoading && roles.role(named: session.user) != nil }
                  && roles.shownRoles.allSatisfy { !$0.isPredefined } && roles.roles.contains(where: \.isPredefined) && roles.shownBuiltinRoles.isEmpty)
        roles.showsBuiltin = true
        check("Built-in Roles shows the pg_ roles in a section of their own", !roles.shownBuiltinRoles.isEmpty && roles.shownBuiltinRoles.allSatisfy(\.isPredefined))
        roles.showsBuiltin = false

        // Created.
        roles.add()
        guard let editor = roles.editor else {
            check("Add Role opens the editor", false)
            return
        }
        editor.draft.name = name
        editor.draft.canCreateDatabases = true
        editor.draft.memberOf = ["pg_read_all_stats"]
        editor.password = "a pug’s secret"
        editor.confirmation = "a pug’s secret"
        editor.comment = "Made by the self-test"
        check("the editor shows the statements, the password only as its secret’s start",
              editor.preview.contains("CREATE ROLE \(name)") && editor.preview.contains("PASSWORD 'SCRAM-SHA-256$…'") && !editor.preview.contains("pug’s secret"),
              editor.preview)
        editor.confirmation = "another"
        check("the editor refuses passwords that don’t match", await !editor.save() && editor.problem == "The passwords don’t match.")
        editor.confirmation = editor.password
        check("a role is created from the editor", await editor.save(), editor.problem ?? "")
        roles.editor = nil
        _ = await waitFor(10) { roles.role(named: name) != nil }
        let made = roles.role(named: name)
        check("the new role is listed with its attributes, groups and comment",
              made?.canLogin == true && made?.canCreateDatabases == true && made?.memberOf == ["pg_read_all_stats"] && made?.comment == "Made by the self-test",
              "\(String(describing: made))")
        let secret = await value("SELECT rolpassword FROM pg_catalog.pg_authid WHERE rolname = '\(name)'", in: database, session: session)
        check("its password reached the server as a SCRAM-SHA-256 secret", secret?.hasPrefix("SCRAM-SHA-256$4096:") == true)

        // Privileges, granted and revoked from the grid.
        let customers = PGRelationRef(database: database, schema: "public", name: "customers")
        workspace.treeSelection = .relation(connection.id, customers)
        controller.showPrivileges(nil)
        if let privileges = workspace.selectedTab?.adminTool.flatMap({ if case .privileges(let model) = $0 { model } else { nil } }) {
            privileges.load()
            _ = await waitFor(10) { privileges.hasLoaded && !privileges.isLoading }
            check("Privileges shows a table’s privileges, MAINTAIN on PostgreSQL 17", privileges.privileges.contains("SELECT")
                  && privileges.privileges.contains("MAINTAIN") == (session.serverVersion.number >= 170_000) && !privileges.grantees.isEmpty)
            privileges.toggle(name, "SELECT")
            privileges.toggle(name, "UPDATE")
            privileges.toggle(name, "UPDATE")
            check("ticking boxes writes the GRANTs, the right to grant in a statement of its own",
                  privileges.statements == ["GRANT SELECT ON public.customers TO \(name)", "GRANT UPDATE ON public.customers TO \(name) WITH GRANT OPTION"],
                  privileges.statements.joined(separator: "; "))
            privileges.apply()
            _ = await waitFor(10) { !privileges.isApplying && privileges.original.contains { $0.grantee == name } }
            check("the grants run in the table’s database and show on the grid",
                  privileges.cell(name, "SELECT") == .granted && privileges.cell(name, "UPDATE") == .grantable && !privileges.hasChanges)
            privileges.remove(name)
            check("taking a role off the grid revokes what it had", privileges.statements == ["REVOKE SELECT, UPDATE ON public.customers FROM \(name)"],
                  privileges.statements.joined(separator: "; "))
            privileges.apply()
            check("the privileges are revoked", await waitFor(10) { !privileges.isApplying && !privileges.original.contains { $0.grantee == name } })
            workspace.closeTabs { $0.adminTool == .privileges(privileges) }
        } else {
            check("Privileges opens for the selected table", false)
        }
        await checkPostgresTwinRolePrivileges(workspace: workspace, connection: connection, session: session, database: database)

        // Changed.
        guard let made else { return }
        roles.edit(made)
        guard let change = roles.editor else {
            check("Edit Role opens the editor", false)
            return
        }
        change.draft.name = renamed
        change.draft.canCreateDatabases = false
        change.draft.memberOf = []
        change.limitsConnections = true
        change.connectionLimit = 3
        check("a renamed role’s editor warns about MD5 passwords", change.isRenaming)
        check("a role is changed from the editor", await change.save(), change.problem ?? "")
        roles.editor = nil
        _ = await waitFor(10) { roles.role(named: renamed) != nil }
        let changed = roles.role(named: renamed)
        check("the changed role is listed renamed, with its new limit and no groups",
              changed?.canCreateDatabases == false && changed?.connectionLimit == 3 && changed?.memberOf.isEmpty == true && roles.role(named: name) == nil)

        // Dropped: refused while it owns a table, then dropped once the table is given away.
        _ = try? await session.execute("CREATE TABLE \(owned) (id int); ALTER TABLE \(owned) OWNER TO \(renamed)", in: database)
        guard let changed else { return }
        roles.drop(changed)
        guard let dropping = roles.dropping else {
            check("Drop Role opens its sheet", false)
            return
        }
        await dropping.loadDatabases()
        dropping.typedName = "not its name"
        check("Drop Role waits for the role’s name to be typed", !dropping.canDrop)
        dropping.typedName = renamed
        let refused = await dropping.drop()
        check("a role that owns a table isn’t dropped, and the sheet says why and offers to give it away",
              !refused && dropping.problem?.contains("depend") == true && dropping.owned == .reassign, dropping.problem ?? "")
        dropping.heir = session.user
        check("the sheet gives what it owns away in each database, then drops it",
              dropping.preview.contains("REASSIGN OWNED BY \(renamed) TO \(session.user);") && dropping.preview.contains("DROP ROLE \(renamed);"))
        let dropped = await dropping.drop()
        check("a role is dropped once what it owns is given to another", dropped, dropping.problem ?? "")
        roles.dropping = nil
        check("the dropped role is gone from the list", await waitFor(10) { roles.role(named: renamed) == nil })
        check("what it owned now belongs to the heir",
              await value("SELECT pg_catalog.pg_get_userbyid(relowner) FROM pg_catalog.pg_class WHERE oid = '\(owned)'::regclass", in: database, session: session)
                == session.user)
        _ = try? await session.execute("DROP TABLE IF EXISTS \(owned)", in: database)
        workspace.closeTabs { $0.adminTool == .roles(roles) }
    }

    // MARK: Status, activity, locks and settings

    private static func checkPostgresServerStatus(controller: PostgresWindowController, connection: PostgresOpenConnection, session: any PostgresSession,
                                                  database: String) async {
        controller.showServerStatus(nil)
        guard let status = controller.workspace.selectedTab?.adminTool.flatMap({ if case .serverStatus(let model) = $0 { model } else { nil } }) else {
            check("Server Status opens", false)
            return
        }
        status.start()
        check("a status sample is drawn: connections by state", await waitFor(10) { status.latest != nil && status.points[.connections]?.isEmpty == false },
              status.chartProblem ?? "")
        check("rates are drawn from the second sample: transactions, rows, the cache", await waitFor(10) {
            status.points[.transactions]?.isEmpty == false && status.points[.rows]?.isEmpty == false
        })
        check("the server’s start is known", await waitFor(5) { status.serverStarted != nil })

        // A process waiting on another's lock.
        guard let holder = try? await session.openConnection(to: database), let waiter = try? await session.openConnection(to: database) else {
            check("connections of their own open for the lock", false)
            return
        }
        _ = try? await holder.execute("BEGIN; LOCK TABLE public.orders IN ACCESS EXCLUSIVE MODE", parameters: [])
        let waiting = Task { () -> String in
            do {
                _ = try await waiter.execute("SELECT count(*) FROM public.orders", parameters: [])
                return "finished"
            } catch let error as PGError {
                return error.code
            } catch {
                return "\(error)"
            }
        }
        controller.showServerActivity(nil)
        check("Server Activity is a pane of the same tab", controller.workspace.selectedTab?.adminTool == .serverStatus(status) && status.pane == .activity)
        var blocked: PGActivity?
        for _ in 0..<40 where blocked == nil {
            await status.loadActivity()
            blocked = status.processes.first { $0.processID == waiter.processID && $0.blockedBy.contains(holder.processID) }
            if blocked == nil { try? await Task.sleep(for: .milliseconds(100)) }
        }
        check("Server Activity lists the processes, and what each is blocked by", blocked != nil && status.processes.count >= 2,
              status.processes.map { "\($0.processID) \($0.state ?? "") \($0.blockedBy)" }.joined(separator: "; "))
        check("the processes PuggleDB has open are among them", status.processes.contains { $0.application.hasPrefix("PuggleDB") })
        check("the activity says who holds the waiter up", status.blocked(by: holder.processID).contains(waiter.processID))
        check("the locks list the awaited lock on orders", status.locks.contains { !$0.isGranted && $0.processID == waiter.processID && $0.relation == "public.orders" })
        status.onlyAwaitedLocks = true
        check("the locks can show only those waited for", !status.shownLocks.isEmpty && status.shownLocks.allSatisfy { !$0.isGranted })
        status.onlyAwaitedLocks = false
        status.selectedProcessIDs = [waiter.processID]
        check("a waiting process can be stopped from the list", status.stoppableSelection == [waiter.processID])
        // Cancel Query asks first; the check stops it as the button does once asked.
        let stopped = (try? await PGMonitoring.stop(waiter.processID, terminating: false, session: session)) ?? false
        let code = await waiting.value
        check("Cancel Query stops the waiting statement with the server’s cancel", stopped && code == "57014", code)
        _ = try? await holder.execute("ROLLBACK", parameters: [])
        await holder.close()
        await waiter.close()

        // Settings.
        status.show(.settings)
        check("Server Settings lists pg_settings", await waitFor(10) { !status.settings.isEmpty && !status.isLoadingSettings })
        let buffers = status.settings.first { $0.name == "shared_buffers" }
        check("a setting’s value shows in its unit: shared_buffers’ blocks of 8kB in MB",
              buffers.map(PostgresSettingText.value)?.hasSuffix(" MB") == true || buffers.map(PostgresSettingText.value)?.hasSuffix(" GB") == true,
              buffers.map(PostgresSettingText.value) ?? "")
        check("times show in their units", PostgresSettingText.value("60000", unit: "ms") == "1 min" && PostgresSettingText.value("250", unit: "ms") == "250 ms"
              && PostgresSettingText.value("16384", unit: "8kB") == "128 MB" && PostgresSettingText.value("-1", unit: "ms") == "-1")
        status.settingsSearch = "shared_buffers"
        check("the settings can be searched", status.shownSettings.map(\.name) == ["shared_buffers"])
        status.settingsSearch = ""
        status.onlyPendingRestart = true
        check("pending restarts can be shown alone", status.shownSettings.allSatisfy(\.pendingRestart))
        status.onlyPendingRestart = false
        controller.workspace.closeTabs { $0.adminTool == .serverStatus(status) }
    }

    // MARK: Table health

    private static func checkPostgresTableHealth(controller: PostgresWindowController, connection: PostgresOpenConnection, database: String) async {
        controller.workspace.treeSelection = .database(connection.id, database)
        controller.showTableHealth(nil)
        guard let health = controller.workspace.selectedTab?.adminTool.flatMap({ if case .tableHealth(let model) = $0 { model } else { nil } }) else {
            check("Table Health opens", false)
            return
        }
        health.load()
        _ = await waitFor(10) { health.hasLoaded && !health.isLoading }
        let orders = health.tables.first { $0.table.name == "orders" && $0.table.schema == "public" }
        check("Table Health lists the database’s tables with their rows and sizes", orders.map { $0.liveRows > 0 && $0.totalSize > 0 } == true,
              "\(health.tables.count) tables")
        guard let orders else { return }
        health.run(.vacuum(full: false, analyze: true, freeze: false), on: [orders.table])
        let vacuumed = await waitFor(20) { connection.workspace?.app?.operations.operations.first?.title == "Vacuum and Analyze orders" }
        let report = await finish(connection.workspace?.app?.operations.operations.first)
        check("Vacuum and Analyze runs on its own, outside a transaction, in Operations", vacuumed && report?.documents == 1 && report?.failed == 0,
              report?.issues.first?.message ?? "")
        _ = await waitFor(10) { !health.isLoading }
        await Task.yield()
        health.load()
        _ = await waitFor(10) { !health.isLoading }
        let after = health.tables.first { $0.table == orders.table }
        check("the table shows its vacuum and analyze", after?.lastVacuum != nil && after?.lastAnalyze != nil)
        health.run(.reindex(concurrently: true), on: [orders.table])
        _ = await waitFor(20) { connection.workspace?.app?.operations.operations.first?.title == "Reindex Concurrently orders" }
        let reindexed = await finish(connection.workspace?.app?.operations.operations.first)
        check("Reindex Concurrently runs on its own", reindexed?.documents == 1 && reindexed?.failed == 0, reindexed?.issues.first?.message ?? "")
        controller.workspace.closeTabs { $0.adminTool == .tableHealth(health) }
    }

    // MARK: Profiler

    private static func checkPostgresProfiler(controller: PostgresWindowController, connection: PostgresOpenConnection, session: any PostgresSession,
                                              database: String) async {
        for _ in 0..<3 { _ = try? await session.query("SELECT count(*) FROM public.order_items WHERE quantity > 1", in: database) }
        // Without the extension in the database (the server must load its library as it starts), the profiler's own
        // Install makes it, and it's taken out again at the end.
        let wasInstalled = await PostgresProfilerModel.isInstalled(in: database, session: session)
        controller.showQueryProfiler(nil)
        guard let profiler = controller.workspace.selectedTab?.adminTool.flatMap({ if case .profiler(let model) = $0 { model } else { nil } }) else {
            check("the Query Profiler opens", false)
            return
        }
        profiler.load()
        if !wasInstalled {
            _ = await waitFor(15) { profiler.availability != .checking && !profiler.isLoading }
            check("without the extension, the profiler says it's loaded but not installed here",
                  profiler.availability == .missing(libraryLoaded: true, installedHere: false), "\(profiler.availability)")
            profiler.install()
        }
        check("the profiler finds pg_stat_statements and lists statements by total time",
              await waitFor(15) { profiler.availability == .available && !profiler.statements.isEmpty && !profiler.isLoading },
              "\(profiler.availability) \(profiler.notice?.text ?? "")")
        let totals = profiler.statements.map(\.totalTime)
        check("the statements come with the most total time first", totals == totals.sorted(by: >))
        profiler.order = .calls
        profiler.load()
        _ = await waitFor(10) { !profiler.isLoading }
        let calls = profiler.statements.map(\.calls)
        check("they can be sorted by calls", !calls.isEmpty && calls == calls.sorted(by: >))
        profiler.search = "order_items WHERE quantity"
        check("a statement run here is found by its text", profiler.shownStatements.contains { $0.calls >= 3 })
        profiler.search = ""
        let loaded = await PostgresProfilerModel.isLibraryLoaded(session: session)
        let installed = await PostgresProfilerModel.isInstalled(in: database, session: session)
        check("the extension’s two steps are known", loaded && installed)
        controller.workspace.closeTabs { $0.adminTool == .profiler(profiler) }
        if !wasInstalled { _ = try? await session.execute("DROP EXTENSION IF EXISTS pg_stat_statements", in: database) }
    }

    // MARK: Export and import

    private static func checkPostgresExportImport(controller: PostgresWindowController, connection: PostgresOpenConnection, session: any PostgresSession,
                                                  database: String, folder: URL) async {
        let customers = PGRelationRef(database: database, schema: "public", name: "customers")
        let target = PGRelationRef(database: database, schema: "public", name: "puggledb_selftest_customers")
        _ = try? await session.execute("DROP TABLE IF EXISTS \(target.qualifiedName)", in: database)
        guard let export = PostgresExportSheet.show(source: .relation(customers, nil), connection: connection, over: controller.window) else {
            check("the Export sheet opens", false)
            return
        }
        check("the Export sheet previews the table’s first rows", await waitFor(10) { !export.previewRows.isEmpty && !export.isLoadingPreview })
        check("the preview is the export’s CSV", export.preview.hasPrefix("id,name,email,"), String(export.preview.prefix(60)))
        export.format = .sql
        check("the preview writes INSERTs into the table itself", export.preview.hasPrefix("INSERT INTO public.customers (id, name,"))
        export.format = .json
        export.columns[1].isIncluded = false
        check("the columns chosen narrow the preview", !export.preview.contains("\"name\""))
        export.columns[1].isIncluded = true
        export.format = .csv
        let file = folder.appendingPathComponent("customers.csv")
        let exported = await finish(export.start(to: .file(file)))
        check("a table is exported to CSV in Operations", exported?.documents == 40 && FileManager.default.fileExists(atPath: file.path),
              "\(exported?.documents ?? -1) rows")

        guard let importing = PostgresImportSheet.show(connection: connection, database: database, schema: "public", table: target.name, file: file,
                                                       over: controller.window) else {
            check("the Import sheet opens", false)
            return
        }
        check("the Import sheet reads the file’s columns and guesses their types",
              await waitFor(10) { !importing.columns.isEmpty && !importing.isReading }
                  && importing.columns.first { $0.name == "id" }?.guessedType == "integer" && importing.columns.first { $0.name == "vip" }?.guessedType == "boolean")
        _ = await waitFor(5) { !importing.tableNames.isEmpty }
        check("a table that isn’t there is made", importing.isNewTable && importing.setupProblem == nil, importing.setupProblem ?? "")
        let imported = await finish(importing.start())
        check("the CSV is imported by COPY into the new table", imported?.documents == 40 && imported?.failed == 0, "\(imported?.documents ?? -1)")
        let difference = await value("""
            SELECT count(*) FROM (SELECT id::text, name::text, email::text, country::text, city::text, birthday::text, vip::text, loyalty_points::text
                                  FROM public.customers
                                  EXCEPT ALL
                                  SELECT id::text, name::text, email::text, country::text, city::text, birthday::text, vip::text, loyalty_points::text
                                  FROM \(target.qualifiedName)) x
            """, in: database, session: session)
        check("the round trip keeps every row as it was", difference == "0", difference ?? "the tables couldn’t be compared")

        // Into the table it made, by INSERTs, emptied first.
        guard let again = PostgresImportSheet.show(connection: connection, database: database, schema: "public", table: target.name, file: file,
                                                   over: controller.window) else { return }
        _ = await waitFor(10) { !again.columns.isEmpty && !again.isReading && !again.tableColumns.isEmpty }
        check("an existing table’s columns are matched to the file’s by name", !again.isNewTable && again.columns.allSatisfy { $0.mapping == $0.name })
        again.method = .insert
        again.truncatesFirst = true
        let inserted = await finish(again.start())
        let insertedCount = await value("SELECT count(*) FROM \(target.qualifiedName)", in: database, session: session)
        check("INSERTs into an emptied table leave the same rows", inserted?.documents == 40 && insertedCount == "40", insertedCount ?? "")

        // A copy that a row stops writes nothing, and fails.
        let bad = folder.appendingPathComponent("bad.csv")
        try? Data("id,name,email,vip\n1001,Ada,ada@example.com,true\nnot a number,Grace,grace@example.com,false\n".utf8).write(to: bad)
        guard let failing = PostgresImportSheet.show(connection: connection, database: database, schema: "public", table: target.name, file: bad,
                                                     over: controller.window) else { return }
        _ = await waitFor(10) { !failing.columns.isEmpty && !failing.isReading && !failing.tableColumns.isEmpty }
        let operation = failing.start()
        _ = await finish(operation)
        var message = ""
        if case .failed(let text)? = operation?.state { message = text }
        let keptCount = await value("SELECT count(*) FROM \(target.qualifiedName)", in: database, session: session)
        check("a COPY that a row stops is a failure that names the row, and writes nothing",
              message.hasPrefix("Nothing was imported") && message.contains("row 3") && keptCount == "40", message)
        _ = try? await session.execute("DROP TABLE IF EXISTS \(target.qualifiedName)", in: database)

        // Several files into one new table: the first makes it, with a column renamed, and the second's columns go into
        // the new table's by name.
        let many = "puggledb_selftest_many"
        _ = try? await session.execute("DROP TABLE IF EXISTS public.\(many)", in: database)
        let more = folder.appendingPathComponent("more customers.csv")
        try? Data("id,name,email,vip\n2001,Ada,ada@example.com,true\n2002,Grace,grace@example.com,false\n".utf8).write(to: more)
        guard let several = PostgresImportSheet.show(connection: connection, database: database, schema: "public", table: many, files: [file, more],
                                                     over: controller.window) else {
            check("the Import sheet opens with several files", false)
            return
        }
        _ = await waitFor(10) { !several.columns.isEmpty && !several.isReading }
        check("several files open as a list, into the new table the sheet was opened on",
              several.isMany && several.fileRows.map(\.target) == [many, many] && several.isNewTable && several.fileName == "customers.csv",
              several.fileRows.map(\.target).joined(separator: ", "))
        if let index = several.columns.firstIndex(where: { $0.name == "email" }) { several.columns[index].newName = "mail" }
        several.selectFile(several.files[1].id)
        check("a file adding to a new table another file makes says which one makes it",
              several.newTableMaker(before: several.selectedFileID)?.fileName == "customers.csv" && several.fileName == "more customers.csv")
        let severalReport = await finish(several.start())
        let manyCount = await value("SELECT count(*) FROM public.\(many)", in: database, session: session)
        let mailed = await value("SELECT count(*) FROM public.\(many) WHERE id >= 2001 AND mail LIKE '%@example.com'", in: database, session: session)
        check("several files make one new table once, and the second file's columns go into the first's by name",
              severalReport?.documents == 42 && manyCount == "42" && mailed == "2",
              "\(severalReport?.documents ?? -1) rows, \(manyCount ?? "?") in the table, \(mailed ?? "?") mailed: \(severalReport?.issues.first?.message ?? "")")
        _ = try? await session.execute("DROP TABLE IF EXISTS public.\(many)", in: database)
    }

    // MARK: Copying tables

    private static func checkPostgresTableCopy(app: AppModel, controller: PostgresWindowController, connection: PostgresOpenConnection,
                                               session: any PostgresSession, database: String) async {
        let schema = "puggledb_selftest_copy"
        let duplicate = "puggledb_selftest_duplicate"
        _ = try? await session.execute("DROP SCHEMA IF EXISTS \(schema) CASCADE; DROP TABLE IF EXISTS public.\(duplicate)", in: database)
        let products = PGRelationRef(database: database, schema: "public", name: "products")
        let categories = PGRelationRef(database: database, schema: "public", name: "categories")
        let clipboard = PostgresTableClipboard(connection: connection, tables: [products, categories])
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("PuggleDB self-test \(UUID().uuidString)"))
        clipboard.write(to: pasteboard)
        check("copied tables go on the pasteboard, as tables and as their names", PostgresTableClipboard.read(from: pasteboard) == clipboard
              && pasteboard.string(forType: .string) == "public.products\npublic.categories")
        pasteboard.releaseGlobally()
        let row = PostgresTreeItem(key: "selftest", kind: .relation(connection.id, PGRelation(ref: products, kind: .table)))
        let dragged = controller.explorer.outlineView(NSOutlineView(), pasteboardWriterForItem: row) as? NSPasteboardItem
        check("a table drags out of the explorer as a copied table", dragged?.data(forType: PostgresTableClipboard.type)
              .flatMap { try? JSONDecoder().decode(PostgresTableClipboard.self, from: $0) }?.tables == [products])
        func outline(in view: NSView) -> NSOutlineView? {
            (view as? NSOutlineView) ?? view.subviews.lazy.compactMap(outline(in:)).first
        }
        let types = outline(in: controller.explorer.view)?.registeredDraggedTypes ?? []
        check("the explorer takes tables and files dropped on it", types.contains(PostgresTableClipboard.type) && types.contains(.fileURL))
        guard let paste = PostgresPasteTablesSheet.show(clipboard, into: connection, database: database, schema: schema, over: controller.window) else {
            check("the Paste Tables sheet opens", false)
            return
        }
        _ = await waitFor(5) { !paste.schemaNames.isEmpty }
        check("tables pasted into another schema keep their names", paste.rows.map(\.name) == ["products", "categories"] && !paste.rows.contains(where: paste.pastesOntoItself))
        let report = await finish(paste.paste())
        check("tables are copied, definitions and rows, into a schema made for them", report?.documents == 39 && report?.failed == 0,
              "\(report?.documents ?? -1) rows, \(report?.issues.first?.message ?? "")")
        let counts = await value("SELECT (SELECT count(*) FROM \(schema).products) || '/' || (SELECT count(*) FROM \(schema).categories)", in: database, session: session)
        check("the copies hold the same rows", counts == "25/14", counts ?? "")
        let foreignKeys = await value("""
            SELECT count(*) FROM pg_catalog.pg_constraint WHERE contype = 'f' AND conrelid = '\(schema).products'::regclass
                AND confrelid = '\(schema).categories'::regclass
            """, in: database, session: session)
        check("the foreign key between the copied tables comes too", foreignKeys == "1", foreignKeys ?? "")

        let onto = PostgresPasteTablesSheet.show(PostgresTableClipboard(connection: connection, tables: [products]), into: connection, database: database,
                                                 schema: "public", over: controller.window)
        check("a table pasted beside itself is named as a copy", onto?.rows.first?.name == "products_copy")
        onto?.closer.close()

        let duplicated = await finish(PostgresPasteTablesSheet.duplicate(PGRelationRef(database: database, schema: "public", name: "customers"), as: duplicate,
                                                                         withRows: true, in: connection, session: session, app: app))
        let duplicateCount = await value("SELECT count(*) FROM public.\(duplicate)", in: database, session: session)
        check("Duplicate Table makes a copy beside it, with its rows", duplicated?.documents == 40 && duplicateCount == "40", duplicateCount ?? "")
        _ = try? await session.execute("DROP SCHEMA IF EXISTS \(schema) CASCADE; DROP TABLE IF EXISTS public.\(duplicate)", in: database)
    }

    // MARK: Dump and restore

    private static func checkPostgresDumpRestore(controller: PostgresWindowController, connection: PostgresOpenConnection, session: any PostgresSession,
                                                 database: String, folder: URL) async {
        let scratch = "puggledb_selftest_restore"
        _ = try? await session.execute("DROP DATABASE IF EXISTS \(scratch) WITH (FORCE)", in: database)
        guard let dump = PostgresDumpSheet.show(scope: .schemas(database: database, ["public"]), connection: connection, over: controller.window) else {
            check("the Dump sheet opens", false)
            return
        }
        _ = await waitFor(10) { dump.schemaNames.contains("public") }
        dump.includesOwnersAndPrivileges = false
        let file = folder.appendingPathComponent("\(dump.fileName).sql")
        let dumped = await finish(dump.start(to: file))
        let script = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        check("a schema is dumped to a SQL file, definitions and rows", (dumped?.documents ?? 0) > 1000 && script.contains("CREATE TABLE public.orders"),
              "\(dumped?.documents ?? -1) rows")
        await connection.loadDatabases()
        guard let restore = PostgresRestoreSheet.show(connection: connection, database: database, file: file, over: controller.window) else {
            check("the Restore sheet opens", false)
            return
        }
        restore.createsDatabase = true
        restore.newDatabase = scratch
        restore.stopsOnError = true
        check("Restore can run into a new database", restore.setupProblem == nil, restore.setupProblem ?? "")
        restore.start()
        check("the dump is restored into a scratch database, a statement at a time",
              await waitFor(60) { restore.phase != .running } && restore.phase == .finished && restore.failed == 0 && restore.ran > 50, "\(restore.phase)")
        check("each statement’s result is shown", restore.entries.contains { $0.tag == "CREATE TABLE" } && restore.entries.contains { $0.tag.hasPrefix("COPY") })
        let restored = await value("SELECT (SELECT count(*) FROM public.orders) || '/' || (SELECT count(*) FROM public.customers)", in: scratch, session: session)
        check("the restored database holds the rows", restored == "200/40", restored ?? "")
        restore.closer.close()

        // Commands for the command-line client are skipped and shown; a failure is shown where it is.
        let commands = folder.appendingPathComponent("commands.sql")
        try? Data("SELECT 1;\n\\set ON_ERROR_STOP on\nSELECT * FROM puggledb_no_such_table;\nCREATE TABLE after_failure (id int);\n".utf8).write(to: commands)
        if let again = PostgresRestoreSheet.show(connection: connection, database: scratch, file: commands, over: controller.window) {
            again.stopsOnError = false
            again.start()
            _ = await waitFor(30) { again.phase != .running }
            check("a script’s client commands are skipped and listed, and a failure doesn’t stop it when asked not to",
                  again.skipped == 1 && again.failed == 1 && again.ran == 2 && again.entries.contains { $0.isSkipped && $0.line == 2 }
                      && again.entries.contains { $0.error?.contains("puggledb_no_such_table") == true && $0.line == 3 },
                  "\(again.ran) ran, \(again.failed) failed, \(again.skipped) skipped")
            again.closer.close()
        }
        _ = try? await session.execute("DROP DATABASE IF EXISTS \(scratch) WITH (FORCE)", in: database)
        check("the scratch database is dropped afterwards",
              await value("SELECT count(*) FROM pg_catalog.pg_database WHERE datname = '\(scratch)'", in: database, session: session) == "0")
        await connection.loadDatabases()
    }

    /// The Dump sheet on the made-up server, for the main self-test: choosing a database whose name differs from the one
    /// chosen only in how an accent is written (`é`, and `e` with U+0301: two databases to PostgreSQL) is a change the
    /// sheet sees, and it lists that database's schemas.
    static func checkPostgresDumpDatabaseWrittenTwoWays(connection: PostgresOpenConnection, window: NSWindow) async {
        let (composed, decomposed) = ("\u{E9}", "e" + "\u{301}")
        guard let dump = PostgresDumpSheet.show(scope: .schemas(database: composed, ["public"]), connection: connection, over: window) else {
            check("the Dump sheet opens on the made-up server", false)
            return
        }
        // The made-up server runs no SQL: it lists no schemas, and the sheet lets go of those chosen.
        _ = await waitFor(5) { dump.chosenSchemas.isEmpty }
        dump.chosenSchemas.insert(ScalarName("puggledb_t_gone"))
        dump.database = decomposed
        check("choosing a database in the Dump sheet whose name differs from the one chosen only in how an accent is written lists its schemas",
              await waitFor(5) { dump.chosenSchemas.isEmpty }, "\(dump.chosenSchemas.count) still chosen")
        await endTransferSheets(on: window)
    }

    // MARK: Tasks

    private static func checkPostgresTasks(app: AppModel, controller: PostgresWindowController, connection: PostgresOpenConnection,
                                           session: any PostgresSession, database: String, folder: URL) async {
        let orders = PGRelationRef(database: database, schema: "public", name: "orders")
        let file = folder.appendingPathComponent("orders.jsonl")
        guard let location = try? TaskLocation(url: file, isFolder: false, bookmarksFolder: true) else {
            check("a task’s file can be kept", false)
            return
        }
        let export = TaskDefinition(name: "Self-test orders", job: .postgresExport(PGExportTask(connectionID: connection.id, source: .relation(orders, nil),
                                                                                               format: .json(lines: true, pretty: false), destination: location)))
        app.tasks.save(export)
        app.tasks.run(export)
        check("the export runs as a task, in Operations", await waitFor(30) { app.tasks.library.lastRun(of: export.id) != nil })
        let run = app.tasks.library.lastRun(of: export.id)
        check("a PostgreSQL task runs on the window’s open connection", run?.outcome == .succeeded && run?.documents == 200
              && FileManager.default.fileExists(atPath: file.path), "\(String(describing: run?.outcome))")
        check("its run counts rows", export.job.unit == .rows)

        // A saved connection that isn't open is connected for the task alone.
        guard let profile = connection.saved.postgreSQL else { return }
        var other = profile
        other.id = ConnectionProfile.ID(UUID())
        other.name = "Self-test (closed)"
        let saved = SavedConnection(postgreSQL: other)
        try? await app.library.save(saved, secrets: ConnectionSecrets())
        let copy = TaskDefinition(name: "Self-test copy", job: .postgresCopy(PGCopyTask(
            sourceConnectionID: saved.id, targetConnectionID: saved.id, sources: [orders], targetDatabase: database, targetSchema: "public",
            renames: [orders: "puggledb_selftest_task_copy"], existing: .replace)))
        app.tasks.save(copy)
        app.tasks.run(copy)
        _ = await waitFor(30) { app.tasks.library.lastRun(of: copy.id) != nil }
        let copied = app.tasks.library.lastRun(of: copy.id)
        check("a task on a connection that isn’t open connects with its saved settings", copied?.outcome == .succeeded && copied?.documents == 200,
              "\(String(describing: copied?.outcome))")
        check("the connection it opened isn’t left in a window", app.openPostgresConnection(saved.id) == nil)
        _ = try? await session.execute("DROP TABLE IF EXISTS public.puggledb_selftest_task_copy", in: database)

        // A connection that's gone fails the run, saying so.
        await app.library.delete([saved.id])
        app.tasks.run(copy)
        _ = await waitFor(30) { (app.tasks.library.runs(of: copy.id).count) >= 2 }
        check("a task whose connection was deleted fails, saying so", app.tasks.library.lastRun(of: copy.id)?.outcome == .failed("Its connection was deleted."),
              "\(String(describing: app.tasks.library.lastRun(of: copy.id)?.outcome))")
        app.tasks.edit { $0.remove([export.id, copy.id]) }

        // A window whose connection has a job running asks before it closes.
        let busy = app.operations.start("Self-test job", symbol: "gearshape", connections: [connection.id]) { stop, _ in
            while !stop.isStopped { try await Task.sleep(for: .milliseconds(20)) }
            return TransferReport(wasStopped: true)
        }
        check("a job on a window’s connection counts as that window’s", !app.operations.running(on: controller.hasConnection).isEmpty)
        busy.stop()
        _ = await waitFor(5) { !busy.isRunning }
        check("a window with nothing running closes without asking", app.operations.running(on: controller.hasConnection).isEmpty
              && (controller.window.map { controller.windowShouldClose($0) } ?? false))
    }
}
#endif
