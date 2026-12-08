#if DEBUG
import AppKit
import PuggleDBKit

/// The Session area's checks: the toolbar's database and schema pickers, Connection ▸ Use Database… and Use Schema…, the
/// explorer's Use Database and Use Schema, a console's move to another database (which connects anew), and names read
/// across databases.
extension SelfTest {
    /// Checks the area in a Redshift window signed in to the made-up account (`SampleRedshift`), as part of
    /// `-DBSelfTestOnly redshift` (SelfTest+Redshift.swift). Check names start "redshift session".
    static func checkRedshiftSession(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        let workspace = controller.workspace
        let model = controller.sessionModel
        typealias C = RedshiftWindowController

        // The toolbar and the menu bar.
        func items(in menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { item in [item] + (item.submenu.map { $0 === NSApp.servicesMenu ? [] : items(in: $0) } ?? []) }
        }
        let all = NSApp.mainMenu.map(items) ?? []
        let useDatabase = all.first { $0.action == #selector(C.useRedshiftDatabase(_:)) }
        let useSchema = all.first { $0.action == #selector(C.useRedshiftSchema(_:)) }
        let toolbar = controller.window?.toolbar?.items.map(\.itemIdentifier) ?? []
        check("redshift session: the toolbar has the database and schema pickers, and the Connection menu Use Database… and Use Schema…, in Redshift windows only",
              toolbar.contains(RedshiftToolbarItem.session) && useDatabase?.title == "Use Database…" && useSchema?.title == "Use Schema…"
                  && MenuBuilder.owners(of: #selector(C.useRedshiftDatabase(_:))) == [.redshift] && MenuBuilder.owners(of: #selector(C.useRedshiftSchema(_:))) == [.redshift],
              "\(toolbar.map(\.rawValue)) \(useDatabase?.title ?? "none") \(useSchema?.title ?? "none")")

        // With no tab in front, a database is chosen in the explorer.
        workspace.selectedTabID = nil
        workspace.treeSelection = .connection(open.id)
        let couldChoose = model.canChooseDatabase && !model.canChooseSchema && controller.canPerformAreaCommand(#selector(C.useRedshiftSchema(_:))) == false
        let databaseItems = model.databaseItems(for: open)
        model.useDatabase("analytics")
        check("redshift session: with no tab in front, choosing a database selects it in the explorer, where the window’s commands act, and there’s no schema to choose",
              couldChoose && workspace.treeSelection?.node?.kind == RelationalExplorerKinds.database && controller.selectedDatabase == "analytics"
                  && databaseItems.map(\.title) == ["analytics", "dev", "marketing_share"] && databaseItems.allSatisfy { $0.summary.contains("explorer selects it") },
              "\(couldChoose) \(controller.selectedDatabase ?? "none") \(databaseItems.map(\.title))")

        // A console in front: its database, and its schema worked out without asking Redshift.
        let console = workspace.openConsole(in: open, database: "dev")
        let ready = await waitFor(10) { console.connectionState == .ready && console.serverConnection != nil && !console.isLoadingCompletions }
        await waitForRedshiftQuiet(controller, "redshift session", "once a console opened")
        SampleRedshift.recorder.clear()
        await model.refresh()
        check("redshift session: with a console in front, the pickers show its database and schema (public, where Redshift’s search path starts) and send nothing",
              ready && model.console === console && workspace.frontDatabase == "dev" && model.schema == "public" && model.canChooseSchema
                  && SampleRedshift.recorder.sent.isEmpty && controller.canPerformAreaCommand(#selector(C.useRedshiftSchema(_:))) == true,
              "\(console.connectionState) \(model.schema) \(SampleRedshift.recorder.sentSQL)")

        // Use Schema.
        await model.useSchema("sales")
        let path = (console.serverConnection as? SampleRedshiftConnection)?.sessionState.searchPath
        let schemaItems = model.schemaItems()
        check("redshift session: Use Schema sets the search path of the console’s own session, quoting a name only when it needs it, and the picker shows it",
              SampleRedshift.recorder.sent == [SampleRedshiftRecorder.Sent(database: "dev", sql: "SET search_path TO sales")] && path == ["sales"]
                  && model.schema == "sales" && model.problem == nil && console.messages.isEmpty
                  && RedshiftSessionModel.searchPathStatement("Odd") == "SET search_path TO \"Odd\""
                  && schemaItems.allSatisfy { $0.folder == "dev" && $0.preview == RedshiftSessionModel.searchPathStatement($0.title) + ";" },
              "\(SampleRedshift.recorder.sentSQL) \(path ?? []) \(model.schema) \(model.problem ?? "") \(schemaItems.map(\.preview))")

        // A run that sets the search path itself: the schema is read again from the session, once.
        await waitForRedshiftQuiet(controller, "redshift session", "before a run that sets the search path")
        SampleRedshift.recorder.clear()
        console.script = "SET search_path TO public;"
        if console.support != nil {
            console.runAll()
            try? await Task.sleep(for: .milliseconds(30))
            _ = await waitFor(10) { !console.isBusy && console.lastRun != nil }
        } else {
            // Before Redshift's console support is in, the run is its statement on the console's session, and a line of output.
            _ = try? await console.serverConnection?.query("SET search_path TO public")
            console.note("SET")
        }
        await model.refresh()
        await model.waitForReading()
        let afterRun = model.schema
        await model.refresh()
        await model.waitForReading()
        check("redshift session: after a run of a script that mentions search_path, the picker reads the schema from the console’s session, once",
              afterRun == "public" && model.schema == "public"
                  && SampleRedshift.recorder.sentSQL.filter { $0 == "SELECT current_schema()" }.count == 1 && SampleRedshift.recorder.sentSQL.last == "SELECT current_schema()",
              "\(afterRun) \(SampleRedshift.recorder.sentSQL)")

        // The explorer's items move the console in front.
        let menu = RelationalExplorerMenu(window: controller)
        controller.addRedshiftSessionItems(for: RedshiftSessionModel.databaseNode(named: "analytics", in: open), connection: open, to: menu)
        let salesNode = RelationalExplorerNode(id: "db:dev/schema:sales", kind: RelationalExplorerKinds.schema, title: "sales", symbol: "folder",
                                               isExpandable: true, database: "dev", values: ["schema": "sales"])
        controller.addRedshiftSessionItems(for: salesNode, connection: open, to: menu)
        let offered = menu.items
        check("redshift session: the explorer offers Use Database on a database and Use Schema on a schema while a console is in front",
              offered.map(\.title) == ["Use Database", "Use Schema"] && offered.first?.representedObject as? String == "analytics"
                  && offered.last?.representedObject as? [String] == ["dev", "sales"],
              offered.map(\.title).joined(separator: ", "))

        // Another database: the console connects to it anew, and its session starts over there. (Its completions are
        // read again, on a connection to the session's own database, as Redshift's catalog is read.)
        SampleRedshift.recorder.clear()
        // The old connection is held while the console moves, so the new one can't take its address and pass for it.
        let before = console.serverConnection
        model.useDatabase("analytics")
        let moved = await waitFor(10) {
            console.connectionState == .ready && console.serverConnection != nil && console.serverConnection !== before && !console.isBusy
                && !console.isLoadingCompletions
        }
        await model.refresh()
        let movedTo = (console.serverConnection as? SampleRedshiftConnection)?.database
        check("redshift session: the database picker moves the console to another database by connecting to it anew, where its session starts over",
              moved && console.database == "analytics" && workspace.frontDatabase == "analytics" && movedTo == "analytics"
                  && SampleRedshift.recorder.openedDatabases.contains("analytics") && model.schema == "public" && model.problem == nil,
              "\(console.database) \(movedTo ?? "none") \(SampleRedshift.recorder.openedDatabases) \(model.schema)")

        // Names in another database read across, with three parts.
        let across = try? await console.serverConnection?.query("SELECT name FROM dev.public.customers ORDER BY name")
        check("redshift session: a console in one database reads another’s tables by their three-part names",
              across?.rows.compactMap(\.first) == ["Biscuit", "Noodle", "Waffles"], "\(across?.rows ?? [])")

        // An open transaction is asked about first; keeping it keeps the console where it is.
        if let connection = console.serverConnection {
            await console.runControl("BEGIN", on: connection)
            console.confirmPrompt = { _, _, _ in false }
            SampleRedshift.recorder.clear()
            model.useDatabase("dev")
            let stayed = await waitFor(5) { console.database == "analytics" && !console.isBusy }
            check("redshift session: with a transaction open, moving to another database asks first, and staying keeps the session and its transaction",
                  stayed && console.hasOpenTransaction && console.serverConnection === connection,
                  "\(console.database) \(console.transactionStatus) \(SampleRedshift.recorder.openedDatabases)")
            console.confirmPrompt = nil
            await console.runControl("ROLLBACK", on: connection)
        }

        // Use Schema on another database's schema moves the console there first.
        SampleRedshift.recorder.clear()
        await model.useSchema("sales", inDatabase: "dev")
        check("redshift session: Use Schema on another database’s schema connects the console there first, then sets its search path",
              console.database == "dev" && model.schema == "sales" && SampleRedshift.recorder.openedDatabases.contains("dev")
                  && SampleRedshift.recorder.sent.contains(SampleRedshiftRecorder.Sent(database: "dev", sql: "SET search_path TO sales")) && model.problem == nil,
              "\(console.database) \(model.schema) \(console.connectionState) \(SampleRedshift.recorder.sent.map { "\($0.database): \($0.sql)" }) \(model.problem ?? "")")

        // A table tab stays in its database.
        let table = workspace.openTable(RelationalObjectRef(database: "dev", schema: "public", name: "customers"), in: open)
        let tableHolds = !model.canChooseDatabase && model.console == nil && !model.canChooseSchema
        workspace.closeTabs { $0.table === table }
        check("redshift session: with a table tab in front, the database picker only shows its database", tableHolds)

        // Temporary tables, which another database's session wouldn't have.
        let makes = ["CREATE TEMP TABLE t (id int)", "create temporary table t as select 1", "CREATE LOCAL TEMP TABLE t (id int)",
                     "SELECT * INTO TEMP t FROM customers", "select * into temporary table t from customers"]
        let doesnt = ["CREATE TABLE t (id int)", "INSERT INTO temp VALUES (1)", "SELECT * INTO temp FROM customers", "SELECT 'create temp table' AS words",
                      "-- create temp table t\nSELECT 1"]
        check("redshift session: a console notes the statements that make temporary tables, so moving to another database warns before losing them",
              makes.allSatisfy(RedshiftSessionScripts.makesTemporaryTables) && !doesnt.contains(where: RedshiftSessionScripts.makesTemporaryTables),
              (makes.filter { !RedshiftSessionScripts.makesTemporaryTables($0) } + doesnt.filter(RedshiftSessionScripts.makesTemporaryTables)).joined(separator: " | "))

        // The search path a session starts with.
        let firsts = [RedshiftSessionModel.firstSchema(in: "'$user', public", user: "puggle", among: []),
                      RedshiftSessionModel.firstSchema(in: "'$user', public", user: "puggle", among: ["public", "puggle"]),
                      RedshiftSessionModel.firstSchema(in: "sales, \"Odd\"", user: "puggle", among: ["Odd", "public"]),
                      RedshiftSessionModel.firstSchema(in: "SALES", user: "puggle", among: ["sales"])]
        check("redshift session: a new session’s schema is its search path’s first that’s there, the user’s own first when it has one",
              firsts == ["public", "puggle", "Odd", "sales"], firsts.joined(separator: ", "))
        let choosable = RedshiftSessionModel.choosable(["pg_catalog", "public", "information_schema", "pg_automv", "catalog_history", "pg_temp_3",
                                                        "sales", "spectrum"])
        check("redshift session: the schema picker leaves out the schemas Redshift keeps for itself",
              choosable == ["public", "sales", "spectrum"], choosable.joined(separator: ", "))
        workspace.closeTabs { $0.console === console }
    }

    /// Checks the area in a Redshift window signed in to the local Redshift stand-in, as part of `-DBSelfTestRedshift YES`
    /// when `-DBSelfTestRedshiftAreas` names "session" or isn't given (SelfTest+RedshiftLive.swift): a console's schema
    /// and search path in the scratch schema, a table read by its three-part name, and a move to the second database and
    /// back. Check names start "redshift live session".
    static func checkRedshiftLiveSession(_ run: RedshiftLiveRun) async {
        // Without the scratch objects (whose check failed already), there's nothing to read: the run says the area checked nothing.
        guard run.hasScratch else { return }
        let workspace = run.controller.workspace, model = run.controller.sessionModel
        let database = run.saved.redshift?.effectiveDatabase ?? "dev"
        let schema = redshiftScratchSchema, other = redshiftScratchDatabase
        let console = workspace.openConsole(in: run.open, database: database)
        defer { workspace.closeTabs { $0.console === console } }
        /// The first value a query gives on the console's own session.
        func value(_ sql: String) async -> String? {
            guard let connection = console.serverConnection, let result = try? await connection.query(sql) else { return nil }
            return result.rows.first?.first ?? nil
        }
        let names: [String?] = ["Ada", "Grace", "Linus"]

        // A console starts where Redshift's search path does.
        let ready = await waitFor(30) { console.connectionState == .ready && console.serverConnection != nil && !console.isLoadingCompletions }
        await model.refresh()
        check("redshift live session: a console starts in the connection’s database, in public, where Redshift’s search path starts, and the picker lists the database’s schemas",
              ready && model.console === console && workspace.frontDatabase == database && model.schema == "public" && model.schemas.contains(schema)
                  && model.schemas.contains("public") && !model.schemas.contains("pg_catalog"),
              "\(console.connectionState) \(model.schema) \(model.schemas)")

        // Use Schema: the console's session looks for unqualified names there.
        await model.useSchema(schema)
        let current = await value("SELECT current_schema()")
        let unqualified = try? await console.serverConnection?.query("SELECT name FROM customers ORDER BY id")
        check("redshift live session: Use Schema sets the console’s search path, so its unqualified names are found in that schema",
              model.schema == schema && model.problem == nil && current == schema && unqualified?.rows.compactMap(\.first) == names,
              "\(model.schema) \(current ?? "none") \(model.problem ?? "") \(console.messages.map(\.text))")

        // A script that sets the search path itself: the picker reads the schema from the session.
        console.script = "SET search_path TO public;"
        console.runAll()
        try? await Task.sleep(for: .milliseconds(30))
        let ran = await waitFor(30) { !console.isBusy && console.lastRun != nil }
        await model.refresh()
        await model.waitForReading()
        check("redshift live session: after a script sets the search path, the picker reads the schema from the console’s session",
              ran && console.lastRun?.outcome == .succeeded && model.schema == "public", "\(model.schema) \(console.messages.map(\.text))")

        // Names with three parts.
        let across = try? await console.serverConnection?.query("SELECT name FROM \(database).\(schema).customers ORDER BY id")
        check("redshift live session: a console reads a table by its three-part name", across?.rows.compactMap(\.first) == names, "\(across?.rows ?? [])")

        // Another database: the console connects to it anew and its session starts over there; the window's own stays.
        let before = console.serverConnection
        model.useDatabase(other)
        let moved = await waitFor(60) {
            console.connectionState == .ready && console.serverConnection != nil && console.serverConnection !== before && !console.isBusy
                && !console.isLoadingCompletions
        }
        await model.refresh()
        let there = await value("SELECT current_database()")
        let note = await value("SELECT body FROM notes")
        let windowDatabase = try? await run.session.query("SELECT current_database()", in: "").rows.first?.first ?? nil
        check("redshift live session: the database picker moves the console to another database by connecting to it anew, where its session starts over, and the window’s own session stays",
              moved && console.database == other && workspace.frontDatabase == other && there == other && note == "elsewhere" && model.schema == "public"
                  && windowDatabase == database,
              "\(console.database) \(there ?? "none") \(note ?? "none") \(model.schema) \(windowDatabase ?? "none")")

        // An open transaction is asked about first; keeping it keeps the console where it is.
        if let connection = console.serverConnection {
            await console.runControl("BEGIN", on: connection)
            var question = ""
            console.confirmPrompt = { title, _, _ in
                question = title
                return false
            }
            model.useDatabase(database)
            let asked = await waitFor(10) { !question.isEmpty && !console.isBusy }
            let still = await value("SELECT current_database()")
            check("redshift live session: with a transaction open, moving to another database asks first, and staying keeps the session and its transaction",
                  asked && console.database == other && console.hasOpenTransaction && console.serverConnection === connection && still == other,
                  "\(question) \(console.database) \(console.transactionStatus) \(still ?? "none")")
            console.confirmPrompt = nil
            await console.runControl("ROLLBACK", on: connection)
        }

        // Use Schema on another database's schema moves the console there first.
        await model.useSchema(schema, inDatabase: database)
        let back = await value("SELECT current_database()")
        let backSchema = await value("SELECT current_schema()")
        check("redshift live session: Use Schema on another database’s schema connects the console there first, then sets its search path",
              console.database == database && back == database && model.schema == schema && backSchema == schema && model.problem == nil,
              "\(console.database) \(back ?? "none") \(backSchema ?? "none") \(model.problem ?? "")")
    }
}
#endif
