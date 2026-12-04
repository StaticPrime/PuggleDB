#if DEBUG
import AppKit
import PuggleDBKit

/// The Structure area's self-test checks in a MySQL window: a real table's storage, options and index settings, the
/// structure, definition and diagram tabs, change plans that name MySQL's algorithm, New Table…, New View… and New
/// Event… as their sheets make them, and turning an event on (and the procedure, function and trigger sheets, in
/// SelfTest+MySQLRoutines.swift); offline, the sheets' drafts and the templates. Check names
/// start "mysql structure: ". Make only objects named `puggledb_t_…` (in a scratch database of that name), and remove
/// them; leave the window as it was found (tabs closed, the explorer's selection back on the connection).
extension SelfTest {
    /// The main self-test's checks (`-DBSelfTest YES`, or `-DBSelfTestOnly mysql`), with no server: the New Table, New
    /// View and New Event sheets' drafts and problems, templates for code objects, and how changes run.
    static func checkMySQLStructureOffline(app: AppModel, controller: MySQLWindowController) async {
        let dialect = MySQLDialect(server: nil)
        let table = MySQLNewTableForm(database: "pugshop", types: dialect.ddlOptions.columnTypes, isAurora: true)
        let blank = table.problem
        table.name = "puggledb_t_pets"
        let statement = dialect.createTable(table.draft).joined(separator: "\n")
        check("mysql structure: New Table drafts a table with its key, AUTO_INCREMENT and defaults, and offers only InnoDB on Aurora",
              blank == "Enter the table’s name." && table.problem == nil && statement.contains("AUTO_INCREMENT") && statement.contains("PRIMARY KEY")
                  && statement.contains("CURRENT_TIMESTAMP(6)") && table.engines == ["InnoDB"], statement)
        table.columns[1].isAutoIncrement = true
        check("mysql structure: New Table says what MySQL wouldn't take (two AUTO_INCREMENT columns)", table.problem?.contains("AUTO_INCREMENT") == true,
              table.problem ?? "none")
        let view = MySQLNewViewForm(database: "pugshop")
        view.name = "puggledb_t_view"
        view.query = "SELECT id, name FROM customers;"
        view.securityType = "INVOKER"
        check("mysql structure: New View makes the view for whoever runs it, with its options",
              view.problem == nil && view.draft.statement.contains("DEFINER = CURRENT_USER SQL SECURITY INVOKER VIEW `pugshop`.`puggledb_t_view`")
                  && !view.draft.statement.hasSuffix(";"), view.draft.statement)
        let event = MySQLNewEventForm(database: "pugshop")
        event.name = "puggledb_t_event"
        event.starts = ""
        let recurring = event.draft.statement(server: nil)
        event.isRecurring = false
        event.moment = "tomorrow"
        check("mysql structure: New Event schedules the event for whoever runs it, and says how to write a moment",
              recurring.contains("CREATE DEFINER = CURRENT_USER EVENT `pugshop`.`puggledb_t_event`") && recurring.contains("ON SCHEDULE EVERY 1 DAY")
                  && event.problem?.contains("2026-12-24 03:00:00") == true, recurring)
        let kind = RelationalStructureKind(dialect: dialect)
        check("mysql structure: New Object ▸ makes procedures, functions and triggers in MySQL's sheets, not from templates, and no sequences or synonyms",
              MySQLWindowController.ownNewObjectKinds == ["procedure", "function", "trigger"] && kind.template("procedure", schema: "", table: nil) == nil
                  && MySQLWindowController.unusedNewObjectKinds.isSuperset(of: ["sequence", "synonym", "type", "statistics", "schema"])
                  && SQLServerWindowController.ownNewObjectKinds.isEmpty && SQLServerWindowController.unusedNewObjectKinds.isEmpty)
        let structureChange = dialect.structureChange(["ALTER TABLE t ADD c INT;", "ALTER TABLE t ADD d INT"], together: true, database: "pugshop")
        let rowsChange = dialect.structureChange(["UPDATE t SET a = 1", "DELETE FROM t WHERE a = 2"], together: true, database: "pugshop")
        check("mysql structure: structure changes run one at a time on a connection of their own, rows changed together in a transaction",
              structureChange.mode == .eachOnItsOwn && structureChange.usesOwnConnection && structureChange.statements == ["ALTER TABLE t ADD c INT", "ALTER TABLE t ADD d INT"]
                  && rowsChange.mode == .together && rowsChange.runsInTransaction)
        check("mysql structure: Enable Event and Disable Event wait for an event to be selected, and Edit… for a procedure, function or trigger",
              !controller.canPerform(#selector(MySQLWindowController.enableEvent(_:))) && !controller.canPerform(#selector(MySQLWindowController.disableEvent(_:)))
                  && !controller.canPerform(#selector(MySQLWindowController.editStoredProgram(_:))))
        checkMySQLRoutinesOffline()
    }

    /// The MySQL self-test's checks (`-DBSelfTestMySQL YES`), against a real server, on the window's connected
    /// connection (`-DBSelfTestMySQLAreas structure` runs only this area's).
    static func checkMySQLStructure(app: AppModel, controller: MySQLWindowController, connection: RelationalOpenConnection) async {
        await ensureMySQLSample(connection)
        let workspace = controller.workspace
        guard let kind = RelationalStructureKind(connection), let dialect = connection.dialect as? MySQLDialect, let session = connection.session else {
            check("mysql structure: the window’s connection is connected", false, "\(connection.state)")
            return
        }
        let customers = RelationalObjectRef(database: "pugshop", schema: "", name: "customers")
        do {
            let details = try await dialect.catalog.details(of: customers, session: session)
            let settings = try await kind.settings(of: details, session: session)
            check("mysql structure: a table's storage and options show its engine, row format, sizes and collation, with the settings that can change",
                  settings.storage.contains { $0.title == "Engine" && $0.value == "InnoDB" } && settings.storage.contains { $0.title == "Row format" }
                      && settings.options.contains { $0.title == "Collation" } && settings.settings.contains { $0.id == "rowFormat" && $0.runsAlone },
                  (settings.storage + settings.options).map { "\($0.title): \($0.value)" }.joined(separator: ", "))
            if let index = details.indexes.first(where: { $0.name == "customers_country_city_idx" }) {
                let indexSettings = try await kind.indexSettings(index, of: details, session: session)
                let invisible = indexSettings.settings.first { $0.id == "visible" }?.choices.first { $0.id == "invisible" }?.statements ?? []
                check("mysql structure: an index's properties list its parts, and its visibility can change with ALTER INDEX",
                      invisible == ["ALTER TABLE `pugshop`.`customers` ALTER INDEX `customers_country_city_idx` INVISIBLE"]
                          && indexSettings.options.filter { $0.group == "Parts" }.count == 2, invisible.joined(separator: "; "))
            } else {
                check("mysql structure: an index's properties list its parts, and its visibility can change with ALTER INDEX", false, "no index")
            }
        } catch {
            check("mysql structure: a table's storage and options are read", false, OpenConnection.message(error))
        }
        let structure = workspace.openStructure(customers, in: connection)
        let ddl = workspace.openDDL(.object(customers, .table), in: connection)
        let diagram = workspace.openDiagram(database: "pugshop", in: connection)
        // Tabs read when they first show; these are read here, as only the front one shows.
        structure.load()
        ddl.load()
        diagram.load()
        let shown = await waitFor(25) { structure.details != nil && structure.settings != nil && ddl.text != nil && diagram.layout != nil }
        check("mysql structure: the structure, definition and diagram tabs open on a MySQL table and database",
              shown && ddl.text?.contains("CREATE TABLE") == true && structure.loadError == nil && diagram.error == nil,
              structure.loadError ?? ddl.error ?? diagram.error ?? "waiting for: " + [structure.details == nil ? "details" : nil,
                  structure.settings == nil ? "settings" : nil, ddl.text == nil ? "DDL" : nil, diagram.layout == nil ? "diagram" : nil]
                  .compactMap { $0 }.joined(separator: ", "))
        if let data = diagram.data {
            let byName = Dictionary(data.relationships.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            let customerColumns = data.tables.first { $0.ref.name == "customers" }?.columns ?? []
            check("mysql structure: the diagram draws the database's tables, their keys, generated columns and foreign keys with their rules",
                  data.tables.count == (runsMariaDB ? 10 : 6) && byName["orders_customer_fk"]?.to.name == "customers" && byName["orders_customer_fk"]?.fromIsMany == true
                      && byName["order_items_order_fk"]?.onDelete == .cascade && customerColumns.first { $0.name == "id" }?.isIdentity == true
                      && customerColumns.first { $0.name == "email_domain" }?.isComputed == true,
                  "\(data.tables.count) tables, \(data.relationships.map(\.name).sorted().joined(separator: ", "))")
        }
        workspace.closeTabs { _ in true }

        await withMySQLScratch("structure", in: controller, on: connection) { database, session in
            guard let runner = RelationalConnectionChangeRunner(connection) else {
                check("mysql structure: New Table makes the drafted table: its key, AUTO_INCREMENT and default", false, "\(connection.state)")
                return
            }
            let reader = MySQLCatalogReader(server: dialect.server)
            func ref(_ name: String) -> RelationalObjectRef { RelationalObjectRef(database: database, schema: "", name: name) }
            let form = MySQLNewTableForm(database: database, types: dialect.ddlOptions.columnTypes, isAurora: connection.isAurora)
            form.name = "puggledb_t_made"
            try await runner.runChange(dialect.structureChange(dialect.createTable(form.draft), together: false, database: database))
            var made = try await reader.mysqlDetails(of: ref("puggledb_t_made"), session: session)
            check("mysql structure: New Table makes the drafted table: its key, AUTO_INCREMENT and default",
                  made.details.rowIdentity == ["id"] && made.facts(of: "id")?.isAutoIncrement == true
                      && made.facts(of: "created_at")?.defaultValue?.uppercased().contains("CURRENT_TIMESTAMP") == true, made.createStatement)

            let add = try await kind.plan([.addColumn(RelationalColumnDraft(name: "notes", type: "VARCHAR(200)"))], for: made.details, session: session)
            try await runner.runChange(kind.change(for: add, database: database))
            made = try await reader.mysqlDetails(of: ref("puggledb_t_made"), session: session)
            let retype = try await kind.plan([.alterColumn(name: "name", draft: RelationalColumnDraft(name: "name", type: "INT", isNullable: true))],
                                             for: made.details, session: session)
            check("mysql structure: a change is planned as MySQL makes it fastest, its algorithm named first: adding a column instantly, a new type by copying",
                  add.notes.first == "ALGORITHM = INSTANT." && add.statements.first?.contains("INSTANT") == true && made.facts(of: "notes") != nil
                      && retype.notes.first == "ALGORITHM = COPY." && retype.requiresRebuild,
                  (add.notes + retype.notes).joined(separator: " "))

            let view = MySQLNewViewForm(database: database)
            view.name = "puggledb_t_view"
            view.query = "SELECT id, name FROM puggledb_t_made"
            try await runner.runChange(dialect.structureChange(dialect.createView(view.draft), together: false, database: database))
            let definer = await mySQLValue("SELECT DEFINER FROM information_schema.VIEWS WHERE TABLE_SCHEMA = '\(database)' AND TABLE_NAME = 'puggledb_t_view'",
                                           session: session)
            check("mysql structure: New View makes the view for whoever runs it", definer != nil && definer == connection.mySQLServerInfo?.currentUser,
                  "\(definer ?? "no view") / \(connection.mySQLServerInfo?.currentUser ?? "")")

            let event = MySQLNewEventForm(database: database)
            event.name = "puggledb_t_event"
            event.body = "DELETE FROM puggledb_t_made WHERE id = 0"
            event.isEnabled = false
            await event.readClock(on: connection)
            let ahead = await mySQLValue("SELECT TIMESTAMPDIFF(SECOND, NOW(), '\(event.starts)')", session: session).flatMap { Int($0) }
            check("mysql structure: New Event starts at the next full hour of the server's clock, and says which time zone that is",
                  event.starts.hasSuffix(":00:00") && (0...3_600).contains(ahead ?? -1) && event.clock?.timeZone.isEmpty == false,
                  "\(event.starts), \(ahead ?? -1) s ahead · \(event.clock?.sentence() ?? event.clockProblem ?? "no clock")")
            try await runner.runChange(dialect.structureChange(dialect.createEvent(event.draft), together: false, database: database))
            await connection.loadExplorerRoots()
            var eventNode: RelationalExplorerNode?
            if let folder = (connection.explorerRoots ?? []).first(where: { $0.kind == "databases" }),
               let databaseNode = await mySQLChildren(of: folder, in: connection).first(where: { $0.database == database }),
               let events = await mySQLChildren(of: databaseNode, in: connection).first(where: { $0.kind == "events" }) {
                eventNode = await mySQLChildren(of: events, in: connection).first { $0.title == "puggledb_t_event" }
            }
            guard let eventNode else {
                check("mysql structure: New Event makes the event, and Enable Event turns it on", false, "the event isn’t listed")
                return
            }
            controller.explorer.select([.node(connection.id, eventNode)])
            let offered = controller.canPerform(#selector(MySQLWindowController.enableEvent(_:)))
                && !controller.canPerform(#selector(MySQLWindowController.disableEvent(_:)))
            controller.enableEvent(nil)
            let review = RelationalChangeState.shown
            let enabled = await review?.run() ?? false
            let status = await mySQLValue("SELECT STATUS FROM information_schema.EVENTS WHERE EVENT_SCHEMA = '\(database)' AND EVENT_NAME = 'puggledb_t_event'",
                                          session: session)
            check("mysql structure: New Event makes the event (off, as asked), and Enable Event shows its ALTER EVENT, then turns it on",
                  offered && review?.change.statements == ["ALTER EVENT `\(database)`.`puggledb_t_event` ENABLE"] && enabled && status == "ENABLED",
                  "\(review?.change.statements ?? []) → \(status ?? "none") \(review?.problem ?? "")")
            controller.explorer.select([.connection(connection.id)])

            // Procedures, functions and triggers: SelfTest+MySQLRoutines.swift.
            await checkMySQLRoutines(app: app, controller: controller, connection: connection, database: database, session: session)
        }
        closeMySQLTabs(controller, connection)
    }
}
#endif
