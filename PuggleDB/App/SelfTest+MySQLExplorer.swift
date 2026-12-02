#if DEBUG
import AppKit
import PuggleDBKit

/// The Explorer area's self-test checks in a MySQL window: the explorer's tree of a real server's databases, tables,
/// views, routines, triggers and events, its context menus, search, Select Top Rows, and its renames and drops as MySQL
/// makes them. Check names start "mysql explorer: ". Make only objects named `puggledb_t_…` (in a scratch database of
/// that name), and remove them; leave the window as it was found (tabs closed, the explorer's selection back on the
/// connection).
extension SelfTest {
    /// The main self-test's checks (`-DBSelfTest YES`, or `-DBSelfTestOnly mysql`), with no server: the shared commands
    /// MySQL hides stay out of the explorer's menus, and which changes run in a transaction.
    static func checkMySQLExplorerOffline(app: AppModel, controller: MySQLWindowController) async {
        let menu = RelationalExplorerMenu(window: controller)
        menu.command("New Schema…", #selector(RelationalWindowController.newSchema(_:)), in: .create)
        menu.command("New Console", #selector(RelationalWindowController.newConsole(_:)), in: .create)
        check("mysql explorer: shared commands MySQL has no use for (New Schema…) stay out of the explorer's menus",
              menu.items.map(\.title) == ["New Console"] && !controller.canPerform(#selector(RelationalWindowController.newSchema(_:))),
              menu.items.map(\.title).joined(separator: ", "))
        check("mysql explorer: only changes to rows run together in a transaction (MySQL commits structure changes as they run)",
              MySQLChangeRunning.changesRowsOnly("UPDATE t SET a = 1") && MySQLChangeRunning.changesRowsOnly(" insert into t values (1)")
                  && !MySQLChangeRunning.changesRowsOnly("ALTER TABLE t ADD c INT") && !MySQLChangeRunning.changesRowsOnly("TRUNCATE TABLE t"))
        let dialect = MySQLDialect(server: nil)
        check("mysql explorer: statements about the whole server run with no default database, and rows keep their AUTO_INCREMENT values",
              dialect.explorerServerDatabase.isEmpty && dialect.explorerIdentityInsert(for: RelationalObjectRef(database: "d", schema: "", name: "t")).enable.isEmpty)
    }

    /// The MySQL self-test's checks (`-DBSelfTestMySQL YES`), against a real server, on the window's connected
    /// connection (`-DBSelfTestMySQLAreas explorer` runs only this area's).
    static func checkMySQLExplorer(app: AppModel, controller: MySQLWindowController, connection: RelationalOpenConnection) async {
        await ensureMySQLSample(connection)
        let workspace = controller.workspace
        await connection.loadExplorerRoots()
        let roots = connection.explorerRoots ?? []
        check("mysql explorer: the explorer shows the catalog's tree: databases, users and roles, and no Aurora cluster on MySQL",
              ["databases", "users", "roles"].allSatisfy { kind in roots.contains { $0.kind == kind } } && !roots.contains { $0.kind == "cluster" },
              roots.map(\.kind).joined(separator: ", "))
        guard let databasesFolder = roots.first(where: { $0.kind == "databases" }), let usersFolder = roots.first(where: { $0.kind == "users" }) else { return }
        let databases = await mySQLChildren(of: databasesFolder, in: connection)
        check("mysql explorer: the system databases stay out of the tree unless the connection shows them",
              databases.contains { $0.database == "pugshop" } && !databases.contains { $0.kind == "systemDatabases" || $0.database == "mysql" },
              databases.map(\.title).joined(separator: ", "))
        guard let pugshop = databases.first(where: { $0.database == "pugshop" }) else { return }
        let folders = await mySQLChildren(of: pugshop, in: connection)
        check("mysql explorer: a database holds its tables, views, procedures, functions and events",
              ["tables", "views", "storedProcedures", "functions", "events"].allSatisfy { kind in folders.contains { $0.kind == kind } },
              folders.map(\.kind).joined(separator: ", "))
        guard let tablesFolder = folders.first(where: { $0.kind == "tables" }), let eventsFolder = folders.first(where: { $0.kind == "events" }),
              let proceduresFolder = folders.first(where: { $0.kind == "storedProcedures" }) else { return }
        let tables = await mySQLChildren(of: tablesFolder, in: connection)
        let events = await mySQLChildren(of: eventsFolder, in: connection)
        let procedures = await mySQLChildren(of: proceduresFolder, in: connection)
        guard let customers = tables.first(where: { $0.title == "customers" }), let event = events.first(where: { $0.title == "purge_old_reviews" }),
              let procedure = procedures.first(where: { $0.title == "top_products" }) else {
            check("mysql explorer: the sample's tables, events and procedures are listed", false,
                  (tables + events + procedures).map(\.title).joined(separator: ", "))
            return
        }

        let serverMenu = mySQLMenuTitles(controller, connection, nil)
        check("mysql explorer: a connection's menu has MySQL's server tools, and no Aurora cluster on MySQL",
              ["New Console", "New Database…", "Server Status", "Processes", "Server Variables", "Accounts and Roles", "Server Logs", "Disconnect"]
                  .allSatisfy(serverMenu.contains) && !serverMenu.contains("Aurora Cluster"), serverMenu.joined(separator: " | "))
        let databaseMenu = mySQLMenuTitles(controller, connection, pugshop)
        check("mysql explorer: a database's menu makes consoles, tables and events, opens its tools and drops it, with no schemas",
              ["New Console", "New", "New Event…", "Database Properties", "Privileges", "Show Diagram", "Script As", "Drop Database…"]
                  .allSatisfy(databaseMenu.contains) && !databaseMenu.contains("New Schema…"), databaseMenu.joined(separator: " | "))
        let tableMenu = mySQLMenuTitles(controller, connection, customers)
        check("mysql explorer: a table's menu opens its data and structure, scripts it, and renames, truncates, drops and maintains it",
              ["Open Table", "Structure", "Select Top Rows", "Show DDL", "Script As", "Show Dependencies", "Copy Name", "Rename Table…", "Truncate Table…",
               "Drop Table…", "Analyze Table…", "Optimize Table…", "Check Table…"].allSatisfy(tableMenu.contains), tableMenu.joined(separator: " | "))
        let scriptKinds = customers.target.map { MySQLScripting.scriptKinds(for: $0) } ?? []
        check("mysql explorer: Script As offers a table's CREATE, DROP, SELECT, INSERT, UPDATE and DELETE",
              [.create, .drop, .select, .insert, .update, .delete].allSatisfy(scriptKinds.contains), scriptKinds.map(\.displayName).joined(separator: ", "))
        let eventMenu = mySQLMenuTitles(controller, connection, event)
        check("mysql explorer: an event's menu turns it on or off, as it stands (the sample's is off)",
              eventMenu.contains("Enable Event") && controller.canPerform(#selector(MySQLWindowController.enableEvent(_:)))
                  && !controller.canPerform(#selector(MySQLWindowController.disableEvent(_:))), eventMenu.joined(separator: " | "))
        let procedureMenu = mySQLMenuTitles(controller, connection, procedure)
        check("mysql explorer: a procedure's menu runs it, changes it in a console and scripts it",
              ["Execute Procedure…", "Modify in Console", "Script As", "Drop Procedure…"].allSatisfy(procedureMenu.contains), procedureMenu.joined(separator: " | "))
        let usersMenu = mySQLMenuTitles(controller, connection, usersFolder)
        check("mysql explorer: users and roles open Accounts and Roles", usersMenu.contains("Accounts and Roles"), usersMenu.joined(separator: " | "))

        controller.explorer.searchFor("order")
        let searched = await waitFor(10) {
            if case .found = controller.explorer.search.states[connection.id] { true } else { false }
        }
        var found: [RelationalExplorerNode] = []
        if case .found(let nodes) = controller.explorer.search.states[connection.id] { found = nodes }
        check("mysql explorer: search finds tables, routines and columns by name across the databases",
              searched && found.contains { $0.title == "orders" } && found.contains { $0.title == "order_total" } && found.contains { $0.kind == "column" },
              found.prefix(10).map { "\($0.kind) \($0.title)" }.joined(separator: ", "))
        controller.explorer.clearSearch()

        controller.explorer.select([.node(connection.id, customers)])
        controller.selectTopRows(nil)
        _ = await waitFor(10) { workspace.tabs.contains { $0.console != nil } }
        let topConsole = workspace.tabs.compactMap(\.console).last
        if let topConsole { quietMySQLConsole(topConsole) }
        let ran = await waitFor(15) { topConsole.map { !$0.isBusy && !$0.results.isEmpty } ?? false }
        check("mysql explorer: Select Top Rows opens a console with every column named, and runs it",
              ran && topConsole?.script.contains("LIMIT 1000") == true && topConsole?.results.first?.rows.count == 40,
              topConsole.map { String($0.script.prefix(120)) } ?? "no console")
        workspace.closeTabs { _ in true }

        await withMySQLScratch("explorer", in: controller, on: connection) { database, session in
            guard let dialect = connection.dialect as? MySQLDialect, let runner = RelationalExplorerChangeRunner(connection) else { return }
            func ref(_ name: String) -> RelationalObjectRef { RelationalObjectRef(database: database, schema: "", name: name) }
            func run(_ statements: [String], together: Bool = false) async throws {
                try await runner.runChange(RelationalChange(dialectStatements: statements, mode: together ? .together : .eachOnItsOwn, database: database,
                                                            dialect: dialect))
            }
            func exists(_ table: String) async -> Bool {
                await mySQLValue("SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '\(database)' AND TABLE_NAME = '\(table)'", session: session) == "1"
            }
            try await run(["CREATE TABLE puggledb_t_parent (id INT PRIMARY KEY)",
                           "CREATE TABLE puggledb_t_child (id INT PRIMARY KEY, parent_id INT, CONSTRAINT puggledb_t_child_fk FOREIGN KEY (parent_id) REFERENCES puggledb_t_parent (id))",
                           "CREATE PROCEDURE puggledb_t_proc() SELECT 1"])

            let rename = try await dialect.explorerRenamePlan(.object(ref("puggledb_t_child"), .table), to: "puggledb_t_kid", session: session)
            try await run(rename.statements)
            let childGone = await !exists("puggledb_t_child")
            let kidThere = await exists("puggledb_t_kid")
            let renamed = childGone && kidThere
            check("mysql explorer: Rename renames a table with RENAME TABLE, saying what else names it",
                  rename.statements == ["RENAME TABLE `\(database)`.`puggledb_t_child` TO `\(database)`.`puggledb_t_kid`"] && !rename.notes.isEmpty
                      && !rename.runsInTransaction && renamed, rename.statements.joined(separator: "; "))
            let column = try await dialect.explorerRenamePlan(.other(kind: "column", database: database, schema: nil, name: "parent_id",
                                                                     parent: ref("puggledb_t_kid")), to: "parent_ref", session: session)
            try await run(column.statements)
            let columns = await mySQLValue("SELECT COUNT(*) FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = '\(database)' AND COLUMN_NAME = 'parent_ref'",
                                           session: session)
            check("mysql explorer: Rename renames a column with RENAME COLUMN",
                  column.statements.first?.hasSuffix("RENAME COLUMN `parent_id` TO `parent_ref`") == true && columns == "1",
                  column.statements.joined(separator: "; "))
            var refusals: [String] = []
            for target: RelationalDefinitionTarget in [.routine(RelationalRoutine(database: database, schema: "", name: "puggledb_t_proc", kind: .procedure)),
                                                       .other(kind: "database", database: database, schema: nil, name: database, parent: nil)] {
                do {
                    _ = try await dialect.explorerRenamePlan(target, to: "puggledb_t_other", session: session)
                } catch {
                    refusals.append(OpenConnection.message(error))
                }
            }
            check("mysql explorer: what MySQL can't rename (procedures, databases) is refused with what to do instead",
                  refusals.count == 2 && refusals[0].contains("Script As") && refusals[1].contains("RENAME TABLE"), refusals.joined(separator: " / "))

            let blocked = try await dialect.explorerDropPlan([.object(ref("puggledb_t_parent"), .table)], options: RelationalExplorerDropOptions(), session: session)
            var options = RelationalExplorerDropOptions()
            options.dropsReferencingForeignKeys = true
            let freeing = try await dialect.explorerDropPlan([.object(ref("puggledb_t_parent"), .table)], options: options, session: session)
            try await run(freeing.statements)
            let parentGone = await !exists("puggledb_t_parent")
            let kidKept = await exists("puggledb_t_kid")
            let freed = parentGone && kidKept
            check("mysql explorer: Drop lists other tables' foreign keys that point at a table, and can drop them first",
                  blocked.referencingForeignKeys.map(\.constraint) == ["puggledb_t_child_fk"] && blocked.statements.count == 1
                      && freeing.statements.first == "ALTER TABLE `\(database)`.`puggledb_t_kid` DROP FOREIGN KEY `puggledb_t_child_fk`" && freed,
                  freeing.statements.joined(separator: "; "))
            try await run(["CREATE TABLE puggledb_t_a (id INT PRIMARY KEY)",
                           "CREATE TABLE puggledb_t_b (id INT PRIMARY KEY, a_id INT, FOREIGN KEY (a_id) REFERENCES puggledb_t_a (id))"])
            let both = try await dialect.explorerDropPlan([.object(ref("puggledb_t_a"), .table), .object(ref("puggledb_t_b"), .table)],
                                                          options: RelationalExplorerDropOptions(), session: session)
            try await run(both.statements)
            let aGone = await !exists("puggledb_t_a")
            let bGone = await !exists("puggledb_t_b")
            let droppedBoth = aGone && bGone
            check("mysql explorer: tables dropped together go in a safe order, the one pointed at last",
                  both.statements == ["DROP TABLE `\(database)`.`puggledb_t_b`", "DROP TABLE `\(database)`.`puggledb_t_a`"] && droppedBoth,
                  both.statements.joined(separator: "; "))
            do {
                try await run(["CREATE TABLE puggledb_t_kept (id INT)", "CREATE TABLE puggledb_t_kept (id INT)", "CREATE TABLE puggledb_t_never (id INT)"])
                check("mysql explorer: a change stops at the statement that fails and says what was applied before it", false)
            } catch {
                let message = OpenConnection.message(error)
                let kept = await exists("puggledb_t_kept")
                let never = await exists("puggledb_t_never")
                let applied = kept && !never
                check("mysql explorer: a change stops at the statement that fails and says what was applied before it",
                      message.hasPrefix("Statement 1 was applied; statement 2 of 3 failed") && applied, message)
            }
        }
        closeMySQLTabs(controller, connection)
    }

    /// A node's children, read again from the server.
    static func mySQLChildren(of node: RelationalExplorerNode, in connection: RelationalOpenConnection) async -> [RelationalExplorerNode] {
        connection.forgetChildren(of: node.id)
        await connection.loadChildren(of: node)
        return connection.explorerChildren[node.id] ?? []
    }

    /// The titles of a row's context menu (the connection's for nil), with the row selected first as a right-click does.
    static func mySQLMenuTitles(_ controller: MySQLWindowController, _ connection: RelationalOpenConnection, _ node: RelationalExplorerNode?) -> [String] {
        let item = node.map { RelationalExplorerItem(key: RelationalExplorerItem.nodeKey(connection.id, $0.id), kind: .node(connection.id, $0)) }
            ?? RelationalExplorerItem(key: RelationalExplorerItem.connectionKey(connection.id), kind: .connection(connection.id))
        if let selection = item.selection { controller.explorer.select([selection]) }
        let menu = NSMenu()
        controller.explorer.build(menu, for: item)
        return menu.items.map { $0.isSeparatorItem ? "—" : $0.title }
    }
}
#endif
