#if DEBUG
import AppKit
import PuggleDBKit

/// The Structure area's self-test checks: `checkSQLServerStructure` against a real server (the SQL Server self-test, see
/// SelfTest+SQLServer.swift) and `checkSQLServerStructureOnSample` against the made-up `SampleSQLServer` (the main self-test,
/// from `checkSQLServerShell`). Check names start with "sqlserver structure: ". Each leaves the window as it found it: its
/// tabs closed, the explorer's selection back on the connection, and on a real server nothing left but what it found
/// (objects it makes are named `puggledb_t_…`; on the sample, `puggledb_s_…`, which the sample's structure responder
/// lets succeed, and `puggledb_s_fail`, which it fails).
extension SelfTest {
    static func checkSQLServerStructureOnSample(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        let workspace = controller.workspace
        let orders = RelationalObjectRef(database: "pugshop", schema: "dbo", name: "Orders")
        await checkStructureChanges(controller: controller, connection: connection, orders: orders)
        await checkStructureTab(controller: controller, connection: connection, orders: orders)
        await checkStructureForms(controller: controller, connection: connection, orders: orders)
        await checkStructureDDL(controller: controller, connection: connection, orders: orders)
        await checkStructureDiagram(controller: controller, connection: connection)
        await checkStructureCommands(controller: controller, connection: connection, orders: orders)
        await checkStructureQuestions(app: app, controller: controller, connection: connection, orders: orders)
        // Leave the window as it was found.
        for tab in workspace.tabs { tab.structure?.discardEdits() }
        workspace.closeTabs { _ in true }
        workspace.treeSelection = .connection(connection.id)
    }

    // MARK: The change sheet

    /// The review sheet's changes: T-SQL as GO batches with XACT_ABORT around a transaction, PostgreSQL's as they were,
    /// and failures that say what was applied.
    private static func checkStructureChanges(controller: SQLServerWindowController, connection: RelationalOpenConnection, orders: RelationalObjectRef) async {
        guard let dialect = connection.dialect, let runner = RelationalConnectionChangeRunner(connection) else {
            check("sqlserver structure: the sample connection is connected", false)
            return
        }
        let plain = RelationalChange(statements: ["CREATE TABLE t (id int)", "DROP TABLE u"], database: "pugshop")
        check("sqlserver structure: a change without a dialect reads as before: statements with semicolons, in BEGIN and COMMIT",
              plain.script == "BEGIN;\nCREATE TABLE t (id int);\nDROP TABLE u;\nCOMMIT;", plain.script)
        let together = RelationalChange(statements: ["ALTER TABLE [dbo].[Orders] ADD [puggledb_s_a] int NULL", "EXEC sp_rename N'x', N'y'"], database: "pugshop",
                                        dialect: dialect)
        let expected = "SET XACT_ABORT ON;\nGO\n\nBEGIN TRANSACTION;\nGO\n\nALTER TABLE [dbo].[Orders] ADD [puggledb_s_a] int NULL;\nGO\n\n"
            + "EXEC sp_rename N'x', N'y';\nGO\n\nCOMMIT TRANSACTION;\nGO\n"
        check("sqlserver structure: a T-SQL change shows each statement as a batch with its GO line, XACT_ABORT and the transaction around them",
              together.script == expected && together.usesOwnConnection, together.script)
        check("sqlserver structure: …and sends exactly those batches", together.sentStatements == ["SET XACT_ABORT ON;", "BEGIN TRANSACTION;",
                                                                                                    "ALTER TABLE [dbo].[Orders] ADD [puggledb_s_a] int NULL;",
                                                                                                    "EXEC sp_rename N'x', N'y';", "COMMIT TRANSACTION;"],
              together.sentStatements.joined(separator: " | "))
        let trigger = RelationalChange(statements: ["CREATE TRIGGER dbo.t ON dbo.Orders AFTER INSERT AS\nBEGIN\n    -- a comment\n    SET NOCOUNT ON\nEND"],
                                       database: "pugshop", dialect: dialect)
        check("sqlserver structure: a batch keeps its text, gaining a semicolon only where one may go",
              trigger.script.hasPrefix("CREATE TRIGGER") && trigger.script.hasSuffix("END;\nGO\n") && trigger.setup.isEmpty, trigger.script)
        // A failure in a transaction rolls everything back.
        SampleSQLServer.recorder.clear()
        let failing = SQLServerStructure.change(["ALTER TABLE [dbo].[Orders] ADD [puggledb_s_b] int NULL",
                                                 "ALTER TABLE [dbo].[Orders] ADD CONSTRAINT [puggledb_s_fail] CHECK ([Total] < 0)"],
                                                together: true, database: "pugshop", dialect: dialect)
        do {
            try await runner.runChange(failing)
            check("sqlserver structure: a failed statement in a transaction rolls the change back and says so", false, "it ran")
        } catch let failure as RelationalChange.Failure {
            let sent = SampleSQLServer.recorder.sentSQL
            check("sqlserver structure: a failed statement in a transaction rolls the change back and says so",
                  failure.rolledBack && failure.statement == 2 && failure.errorDescription?.contains("rolled back, so nothing was changed") == true
                      && sent.contains("IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;") && !sent.contains("COMMIT TRANSACTION;"),
                  (failure.errorDescription ?? "") + " / " + sent.joined(separator: " | "))
        } catch {
            check("sqlserver structure: a failed statement in a transaction rolls the change back and says so", false, OpenConnection.message(error))
        }
        // Statements on their own: what ran before the failure stays, and the sheet lists it.
        let alone = SQLServerStructure.change(["ALTER TABLE [dbo].[Orders] ADD [puggledb_s_c] int NULL",
                                               "ALTER TABLE [dbo].[Orders] ADD CONSTRAINT [puggledb_s_fail] CHECK ([Total] < 0)"],
                                              together: false, database: "pugshop", dialect: dialect)
        let state = RelationalChangeState(title: "Self-test", message: "", actionTitle: "Run", connection: runner, change: alone)
        var refreshed = false
        state.onPartlyApplied = { refreshed = true }
        let ran = await state.run()
        check("sqlserver structure: a failure among statements run on their own says which ones stay applied, and the sheet lists them",
              !ran && state.failure?.applied == ["ALTER TABLE [dbo].[Orders] ADD [puggledb_s_c] int NULL"] && state.failure?.rolledBack == false
                  && state.problem?.contains("The statement before it was applied, and stays applied.") == true && refreshed,
              state.problem ?? "")
    }

    // MARK: The structure tab

    /// The tab's sections, settings, statistics and pending edits, reviewed and applied on the sample.
    private static func checkStructureTab(controller: SQLServerWindowController, connection: RelationalOpenConnection, orders: RelationalObjectRef) async {
        let workspace = controller.workspace
        let model = workspace.openStructure(orders, in: connection)
        model.load()
        let read = await waitFor { model.details != nil && model.settings != nil && model.statistics != nil }
        check("sqlserver structure: the tab reads the table, its storage and options, and its statistics", read,
              model.loadError ?? model.settingsError ?? model.statisticsError ?? "")
        guard read, let preview = model.preview else { return }
        check("sqlserver structure: a table has Columns, Keys, Indexes, Constraints, Triggers, Storage and Options",
              model.sections == [.columns, .keys, .indexes, .constraints, .triggers, .storage, .options])
        check("sqlserver structure: its columns, keys (and the foreign key pointing here), indexes, checks and defaults, and trigger show",
              preview.columns.count == 6 && preview.keys.map(\.name) == ["PK_Orders", "FK_Orders_Customers"] && preview.indexes.count == 3
                  && preview.constraints.count == 4 && model.details?.triggers.count == 1 && model.details?.referencedBy.count == 1,
              "\(preview.columns.count) \(preview.keys.map(\.name)) \(preview.indexes.count) \(preview.constraints.count)")
        let settings = model.settings
        check("sqlserver structure: Storage lists where the rows are, and compression is a setting with ALTER … REBUILD",
              settings?.storage.contains { $0.title == "Filegroup" && $0.value == "PRIMARY" } == true
                  && settings?.settings.first { $0.id == "compression" }?.current == "PAGE"
                  && settings?.settings.first { $0.id == "compression" }?.choices.first { $0.id == "ROW" }?.statements
                  == ["ALTER TABLE [dbo].[Orders] REBUILD PARTITION = ALL WITH (DATA_COMPRESSION = ROW);"])
        check("sqlserver structure: Options has lock escalation and change tracking as settings",
              settings?.settings.first { $0.id == "lockEscalation" }?.current == "TABLE" && settings?.settings.contains { $0.id == "changeTracking" } == true)
        check("sqlserver structure: the statistics list the indexes', the server's and hand-made ones",
              Set(model.statistics?.map(\.name) ?? []) == ["PK_Orders", "IX_Orders_CustomerID", "IX_Orders_Open", "_WA_Sys_00000004_36B12243",
                                                             "ST_Orders_OrderedAt"]
                  && model.statistics?.filter { $0.origin == .index }.count == 3,
              model.statistics?.map(\.name).joined(separator: ", ") ?? "")

        // A view, and a system-versioned table.
        let view = workspace.openStructure(RelationalObjectRef(database: "pugshop", schema: "dbo", name: "ActiveCustomers"), in: connection)
        view.load()
        _ = await waitFor { view.details != nil }
        check("sqlserver structure: a view has Columns, Indexes, Triggers, Options and its Definition, and can't be altered here",
              view.sections == [.columns, .indexes, .triggers, .options, .definition] && !view.canChange)
        let invoices = workspace.openStructure(RelationalObjectRef(database: "pugshop", schema: "sales", name: "Invoices"), in: connection)
        invoices.load()
        _ = await waitFor { invoices.settings != nil }
        let retention = invoices.settings?.settings.first { $0.id == "historyRetention" }
        check("sqlserver structure: a system-versioned table shows its period and history table, and how long it keeps history as a setting",
              invoices.settings?.options.contains { $0.title == "History table" && $0.value == "sales.InvoicesHistory" } == true
                  && retention?.current == "INFINITE"
                  && retention?.choices.first { $0.id == "6 MONTH" }?.statements
                  == ["ALTER TABLE [sales].[Invoices] SET (SYSTEM_VERSIONING = ON (HISTORY_RETENTION_PERIOD = 6 MONTHS));"])
        workspace.closeTab(workspace.tab(of: view)?.id ?? UUID())
        workspace.closeTab(workspace.tab(of: invoices)?.id ?? UUID())
        workspace.selectedTabID = workspace.tab(of: model)?.id

        // An edit, reviewed as SQL, then applied.
        model.addColumn(RelationalColumnDraft(name: "puggledb_s_note", type: "nvarchar(20)"))
        check("sqlserver structure: an added column shows as added before it's applied",
              model.preview?.columns.last.map { $0.change == .added && $0.name == "puggledb_s_note" } == true && model.edits.count == 1)
        let before = RelationalChangeState.shown
        model.reviewChanges()
        let reviewed = await waitFor { RelationalChangeState.shown != nil && RelationalChangeState.shown !== before }
        if reviewed, let state = RelationalChangeState.shown {
            check("sqlserver structure: Review Changes… shows the ALTER as a GO batch, not as a rebuild",
                  state.change.script == "ALTER TABLE [dbo].[Orders] ADD [puggledb_s_note] nvarchar(20) NULL;\nGO\n" && !state.isDestructive
                      && state.title == "Apply 1 change to dbo.Orders?" && state.confirmName == nil, state.title + " / " + state.change.script)
            SampleSQLServer.recorder.clear()
            let ran = await state.run()
            check("sqlserver structure: …runs it, forgets the edit and reads the table again",
                  ran && model.edits.isEmpty && model.notice?.text == "Applied the change."
                      && SampleSQLServer.recorder.sentSQL.contains("ALTER TABLE [dbo].[Orders] ADD [puggledb_s_note] nvarchar(20) NULL;"),
                  state.problem ?? "")
        } else {
            check("sqlserver structure: Review Changes… shows the ALTER as a GO batch, not as a rebuild", false, model.notice?.text ?? "")
        }
        _ = await waitFor { model.details != nil && !model.isLoading }

        // Several edits run together; one fails, so none is applied.
        model.addColumn(RelationalColumnDraft(name: "puggledb_s_flag", type: "bit", isNullable: false, defaultExpression: "0"))
        model.addConstraint(RelationalConstraintDraft(name: "puggledb_s_fail", kind: .check, expression: "[Total] < 0"))
        model.dropIndex("IX_Orders_Open")
        model.dropIndex("IX_Orders_Open")
        check("sqlserver structure: dropping what an edit made just takes the edit back, and dropping a part twice keeps one drop",
              model.edits.count == 3 && model.preview?.indexes.first { $0.name == "IX_Orders_Open" }?.change == .dropped)
        model.restorePart("IX_Orders_Open")
        let previous = RelationalChangeState.shown
        model.reviewChanges()
        if await waitFor(5, { RelationalChangeState.shown != nil && RelationalChangeState.shown !== previous }), let state = RelationalChangeState.shown {
            let script = state.change.script
            check("sqlserver structure: edits together run in one transaction, XACT_ABORT first",
                  script.hasPrefix("SET XACT_ABORT ON;\nGO\n\nBEGIN TRANSACTION;\nGO\n") && script.hasSuffix("COMMIT TRANSACTION;\nGO\n")
                      && script.contains("ADD [puggledb_s_flag] bit DEFAULT (0) NOT NULL;\nGO\n") && script.contains("CONSTRAINT [puggledb_s_fail]"), script)
            let ran = await state.run()
            check("sqlserver structure: …and when one fails, the sheet says the transaction was rolled back and keeps the edits",
                  !ran && state.failure?.rolledBack == true && state.problem?.contains("rolled back") == true && model.edits.count == 2, state.problem ?? "")
            state.close()
        } else {
            check("sqlserver structure: edits together run in one transaction, XACT_ABORT first", false, model.notice?.text ?? "")
        }
        model.discardEdits()

        // A change SQL Server can't make in place is a rebuild, explicit and typed to confirm.
        if let orderID = model.preview?.columns.first(where: { $0.name == "OrderID" }) {
            var draft = orderID.draft
            draft.identity = .init(seed: "1000", increment: "1", isAlways: true)
            model.changeColumn("OrderID", to: draft)
            let shownBefore = RelationalChangeState.shown
            model.reviewChanges()
            if await waitFor(5, { RelationalChangeState.shown != nil && RelationalChangeState.shown !== shownBefore }), let state = RelationalChangeState.shown {
                let script = state.change.script
                check("sqlserver structure: an identity change is reviewed as a rebuild: the whole script, what's made again or lost, and the table's name typed",
                      state.title == "Rebuild dbo.Orders?" && state.isDestructive && state.confirmName == "Orders" && !state.canRun
                          && state.notesTitle == "What’s made again or lost" && !state.notes.isEmpty && state.actionTitle == "Rebuild Table"
                          && script.contains("CREATE TABLE [dbo].[Tmp_Orders]") && script.contains("DROP TABLE [dbo].[Orders];")
                          && script.contains("\nGO\n\nCREATE TRIGGER") && script.hasPrefix("SET XACT_ABORT ON;"),
                      state.title + " / " + state.notes.joined(separator: " "))
                state.typedName = "Orders"
                check("sqlserver structure: …and runs only once the name is typed", state.canRun)
                state.close()
            } else {
                check("sqlserver structure: an identity change is reviewed as a rebuild: the whole script, what's made again or lost, and the table's name typed",
                      false, model.notice?.text ?? "")
            }
            model.discardEdits()
        }

        // Rebuild Table…: a new column order.
        model.showRebuildSheet()
        if let form = RelationalStructureForms.shown as? RelationalRebuildForm {
            check("sqlserver structure: Rebuild Table… starts from the columns' order, and won't go on until it changes",
                  form.order.first == "OrderID" && !form.isChanged)
            form.move("Note", by: -1)
            check("sqlserver structure: …moves a column, as moves the planner reads", form.isChanged && form.moves.count == 6
                      && form.order[4] == "Note")
            let moves = form.moves
            RelationalStructureForms.close()
            let shownBefore = RelationalChangeState.shown
            model.review(moves, includesPending: true)
            if await waitFor(5, { RelationalChangeState.shown != nil && RelationalChangeState.shown !== shownBefore }), let state = RelationalChangeState.shown {
                check("sqlserver structure: …and a new order is a rebuild that says why",
                      state.title == "Rebuild dbo.Orders?" && state.notes.contains { $0.contains("order") }
                          && state.change.script.contains("[Status], [Note], [Total]"), state.notes.joined(separator: " "))
                state.close()
            }
        } else {
            check("sqlserver structure: Rebuild Table… starts from the columns' order, and won't go on until it changes", false)
        }

        // Settings and triggers change at once, through the review sheet.
        if let escalation = model.settings?.settings.first(where: { $0.id == "lockEscalation" }), let state = model.change(escalation, to: "AUTO") {
            check("sqlserver structure: changing a setting reviews its ALTER first",
                  state.change.script == "ALTER TABLE [dbo].[Orders] SET (LOCK_ESCALATION = AUTO);\nGO\n" && state.title == "Change “Lock escalation” to “Partition”?",
                  state.change.script)
            state.close()
        }
        if let state = model.toggleTrigger("TR_Orders_Audit") {
            check("sqlserver structure: Disable Trigger reviews DISABLE TRIGGER", state.change.script == "DISABLE TRIGGER [dbo].[TR_Orders_Audit] ON [dbo].[Orders];\nGO\n",
                  state.change.script)
            state.close()
        }
        workspace.closeTab(workspace.tab(of: model)?.id ?? UUID())
    }

    // MARK: Forms and Properties

    private static func checkStructureForms(controller: SQLServerWindowController, connection: RelationalOpenConnection, orders: RelationalObjectRef) async {
        let workspace = controller.workspace
        let model = workspace.openStructure(orders, in: connection)
        model.load()
        guard await waitFor(5, { model.details != nil && model.statistics != nil }) else {
            check("sqlserver structure: the forms' table is read", false, model.loadError ?? "")
            return
        }
        // Add Column….
        model.showColumnForm(nil)
        if let form = RelationalStructureForms.shown as? RelationalColumnForm {
            let empty = form.problem
            form.name = "Status"
            let taken = form.problem
            form.name = "puggledb_s_flag"
            form.type = "bit"
            form.isNullable = false
            let needsDefault = form.problem
            form.defaultExpression = "0"
            let sql = model.quickPreview(.addColumn(form.draft)).sql
            check("sqlserver structure: Add Column… asks for a name the table doesn't have, and a default for a NOT NULL column",
                  empty == "Enter the column’s name." && taken?.contains("already") == true && needsDefault?.contains("needs a default") == true
                      && form.problem == nil && sql.contains("ADD [puggledb_s_flag] bit DEFAULT (0) NOT NULL"), sql)
            RelationalStructureForms.close()
        } else {
            check("sqlserver structure: Add Column… asks for a name the table doesn't have, and a default for a NOT NULL column", false)
        }
        // Change Column… on an identity column says it rebuilds.
        if let row = model.preview?.columns.first(where: { $0.name == "OrderID" }) {
            model.showColumnForm(row)
            if let form = RelationalStructureForms.shown as? RelationalColumnForm {
                let unchanged = form.draft == row.draft
                form.seed = "500"
                let shown = model.quickPreview(.alterColumn(name: "OrderID", draft: form.draft))
                check("sqlserver structure: Change Column… keeps the column as it was until something changes, and says when a change rebuilds the table",
                      unchanged && shown.note?.contains("rebuilds the table") == true, shown.note ?? "")
                RelationalStructureForms.close()
            }
        }
        // Add Index….
        model.showIndexForm(column: "OrderedAt")
        if let form = RelationalStructureForms.shown as? RelationalIndexForm {
            let sql = model.quickPreview(.addIndex(form.draft)).sql
            check("sqlserver structure: Add Index… starts from the column, named for it, and shows its CREATE INDEX",
                  form.name == "IX_Orders_OrderedAt" && form.keys.map(\.column) == ["OrderedAt"]
                      && sql.contains("CREATE NONCLUSTERED INDEX [IX_Orders_OrderedAt] ON [dbo].[Orders] ([OrderedAt])"), sql)
            RelationalStructureForms.close()
        }
        // Add Primary Key… is refused while the table has one; a unique key is named for the table.
        model.showKeyForm(.unique)
        if let form = RelationalStructureForms.shown as? RelationalKeyForm {
            let empty = form.problem
            form.keys = [RelationalIndexKey(column: "Note")]
            check("sqlserver structure: Add Unique Key… is named for the table and asks for its columns",
                  form.name == "UQ_Orders" && empty == "Choose the key’s columns." && form.problem == nil && form.draft.kind == .unique)
            RelationalStructureForms.close()
        }
        // Index Properties.
        model.showIndexProperties("IX_Orders_CustomerID")
        if let flow = RelationalFormFlow.shown, let form = flow.form as? RelationalIndexPropertiesForm {
            _ = await waitFor { form.settings != nil }
            let fill = form.settings?.settings.first { $0.id == "fillFactor" }
            form.chosen["fillFactor"] = "80"
            check("sqlserver structure: an index's Properties show its facts and settings, and a new fill factor rebuilds it",
                  fill?.current == "90" && form.settings?.options.contains { $0.title == "Included columns" } == true
                      && form.statements == ["ALTER INDEX [IX_Orders_CustomerID] ON [dbo].[Orders] REBUILD WITH (FILLFACTOR = 80);"],
                  form.statements.joined(separator: " | "))
            flow.close()
        } else {
            check("sqlserver structure: an index's Properties show its facts and settings, and a new fill factor rebuilds it", false)
        }
        // Statistics Properties, and New Statistics.
        model.showStatisticsProperties("ST_Orders_OrderedAt")
        if let form = RelationalStructureForms.shown as? RelationalStatisticsPropertiesForm {
            let read = await waitFor { form.details != nil }
            check("sqlserver structure: a statistic's Properties show its histogram and density", read && form.details?.histogram.count == 5
                      && form.details?.density.isEmpty == false && form.details?.statistic.origin == .user)
            RelationalStructureForms.close()
        }
        model.showStatisticsForm()
        if let flow = RelationalFormFlow.shown, let form = flow.form as? RelationalStatisticsForm {
            form.keys = [RelationalIndexKey(column: "Status")]
            form.sampling = .fullScan
            let script = model.structureKind?.statisticsStatements(.create(form.draft), on: orders).joined() ?? ""
            check("sqlserver structure: New Statistics… writes CREATE STATISTICS with how it reads the rows",
                  form.problem == nil && script == "CREATE STATISTICS [ST_Orders] ON [dbo].[Orders] ([Status])\nWITH FULLSCAN;", script)
            flow.close()
        }
        workspace.closeTab(workspace.tab(of: model)?.id ?? UUID())
    }

    // MARK: Definitions

    private static func checkStructureDDL(controller: SQLServerWindowController, connection: RelationalOpenConnection, orders: RelationalObjectRef) async {
        let workspace = controller.workspace
        let ddl = workspace.openDDL(.object(orders, .table), in: connection)
        ddl.load()
        let read = await waitFor { ddl.text != nil }
        check("sqlserver structure: Show DDL reads the table's CREATE script into a tab named for it",
              read && ddl.text?.hasPrefix("CREATE TABLE [dbo].[Orders]") == true && ddl.tabTitle == "Orders" && ddl.lineCount > 5, ddl.error ?? "")
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("com.pugglesoft.PuggleDB.selftest.structure"))
        ddl.copy(to: pasteboard)
        check("sqlserver structure: Copy puts the script on the pasteboard", pasteboard.string(forType: .string) == ddl.text)
        let console = ddl.openInConsole()
        check("sqlserver structure: Open in Console starts a console on the table's database with the script",
              console?.script == ddl.text && console?.database == "pugshop")
        if let console, let tab = workspace.tab(of: console) { workspace.removeTab(tab.id) }
        let drop = workspace.openDDL(.object(orders, .table), kind: .drop, in: connection)
        drop.load()
        check("sqlserver structure: Script As ▸ DROP opens a tab of its own, its kind in its name",
              await waitFor { drop.text != nil } && drop.tabTitle == "Orders (DROP)" && drop !== ddl)
        ddl.options.includeUse = true
        check("sqlserver structure: script options are kept for the connection's other definition tabs",
              RelationalDDLModel(connection: connection, target: .object(orders, .table), kind: .create).options.includeUse)
        ddl.options.includeUse = false
        workspace.closeTabs { $0.ddl != nil }
    }

    // MARK: Diagrams

    private static func checkStructureDiagram(controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        let workspace = controller.workspace
        let diagram = workspace.openDiagram(database: "pugshop", in: connection)
        diagram.load()
        guard await waitFor(5, { diagram.layout != nil }), let data = diagram.data, let layout = diagram.layout else {
            check("sqlserver structure: Show Diagram reads the database's tables and foreign keys", false, diagram.error ?? "")
            return
        }
        let customers = RelationalObjectRef(database: "pugshop", schema: "dbo", name: "Customers")
        let orders = RelationalObjectRef(database: "pugshop", schema: "dbo", name: "Orders")
        check("sqlserver structure: Show Diagram reads the database's tables and foreign keys",
              data.tables.count == 7 && data.relationships.count == 3 && layout.frames.count == 7, "\(data.tables.count) / \(data.relationships.count)")
        check("sqlserver structure: the layout keeps tables apart, the tables pointed at to the left",
              !layout.hasOverlaps && (layout.frames[customers]?.minX ?? 1) < (layout.frames[orders]?.minX ?? 0))
        let key = data.relationships.first { $0.name == "FK_Orders_Customers" }
        check("sqlserver structure: a NOT NULL foreign key is drawn as many rows to exactly one", key?.fromIsMany == true && key?.toIsOptional == false)
        diagram.zoomIn()
        let zoomedIn = diagram.zoom
        diagram.zoomToActualSize()
        check("sqlserver structure: the diagram zooms, and back to its actual size", zoomedIn == 1.25 && diagram.zoom == 1)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("com.pugglesoft.PuggleDB.selftest.structure"))
        check("sqlserver structure: Copy as Image puts PDF and PNG on the pasteboard",
              diagram.copyImage(to: pasteboard) && (pasteboard.data(forType: .png)?.count ?? 0) > 1_000 && pasteboard.data(forType: .pdf) != nil)
        diagram.move(customers, to: CGPoint(x: 900, y: 600))
        check("sqlserver structure: a table moves, and the diagram grows to hold it",
              diagram.layout?.frames[customers]?.origin == CGPoint(x: 900, y: 600) && (diagram.layout?.size.width ?? 0) > 900)
        let schema = workspace.openDiagram(database: "pugshop", schema: "sales", in: connection)
        schema.load()
        check("sqlserver structure: a schema's diagram shows only its tables", await waitFor { schema.data != nil } && schema.data?.tables.count == 2
                  && schema.tabTitle == "sales Diagram")
        workspace.closeTabs { $0.model is RelationalDiagramModel }
    }

    // MARK: Commands

    private static func checkStructureCommands(controller: SQLServerWindowController, connection: RelationalOpenConnection, orders: RelationalObjectRef) async {
        let workspace = controller.workspace
        guard let window = controller.window else { return }
        let ordersNode = RelationalExplorerNode(id: "db:pugshop/table:dbo.Orders", kind: "table", title: "dbo.Orders", symbol: "tablecells", isExpandable: true,
                                                database: "pugshop", object: orders, target: .object(orders, .table))
        let pugshop = RelationalExplorerNode(id: "db:pugshop", kind: "database", title: "pugshop", symbol: "cylinder", isExpandable: true, database: "pugshop",
                                             target: .other(kind: "database", database: "pugshop", schema: nil, name: "pugshop", parent: nil))
        workspace.treeSelection = .node(connection.id, ordersNode)
        check("sqlserver structure: Structure, Show DDL and Show Diagram are on for a selected table",
              isEnabled(#selector(RelationalWindowController.showStructure(_:)), in: window) && isEnabled(#selector(RelationalWindowController.showDDL(_:)), in: window)
                  && isEnabled(#selector(RelationalWindowController.showDiagram(_:)), in: window))
        (window.firstResponder ?? window).tryToPerform(#selector(RelationalWindowController.showStructure(_:)), with: nil)
        check("sqlserver structure: Table ▸ Structure opens the selected table's structure", workspace.selectedTab?.structure?.object == orders)
        func scriptItem(_ kind: RelationalScriptKind) -> NSMenuItem {
            let item = NSMenuItem(title: kind.displayName, action: #selector(RelationalWindowController.scriptAs(_:)), keyEquivalent: "")
            item.tag = RelationalWindowController.scriptKinds.firstIndex(of: kind) ?? 0
            return item
        }
        workspace.treeSelection = .node(connection.id, ordersNode)
        check("sqlserver structure: Script As ▸ offers what a table can be scripted as, and not EXECUTE",
              controller.validateMenuItem(scriptItem(.drop)) && controller.validateMenuItem(scriptItem(.select))
                  && !controller.validateMenuItem(scriptItem(.execute)))
        controller.scriptAs(scriptItem(.select))
        check("sqlserver structure: Script As ▸ SELECT opens the table's SELECT script", workspace.selectedTab?.ddl?.kind == .select
                  && workspace.selectedTab?.ddl?.target == .object(orders, .table))
        controller.showDiagram(nil)
        check("sqlserver structure: Show Diagram with a table selected draws its schema",
              (workspace.selectedTab?.model as? RelationalDiagramModel).map { $0.schema == "dbo" && $0.database == "pugshop" } == true)
        func objectItem(_ kind: String) -> NSMenuItem {
            let item = NSMenuItem(title: kind, action: #selector(RelationalWindowController.newObject(_:)), keyEquivalent: "")
            item.representedObject = kind
            return item
        }
        check("sqlserver structure: New Object ▸ offers indexes and statistics on a selected table, and sequences, synonyms and types",
              controller.validateMenuItem(objectItem("index")) && controller.validateMenuItem(objectItem("statistics"))
                  && controller.validateMenuItem(objectItem("sequence")) && controller.validateMenuItem(objectItem("procedure")))
        workspace.treeSelection = .node(connection.id, pugshop)
        check("sqlserver structure: …but no index without a table", !controller.validateMenuItem(objectItem("index"))
                  && controller.validateMenuItem(objectItem("synonym")))
        // New Sequence, made at once.
        controller.newObject(objectItem("sequence"))
        if let flow = RelationalFormFlow.shown, let form = flow.form as? RelationalSchemaObjectForm {
            form.name = "puggledb_s_numbers"
            form.start = "100"
            SampleSQLServer.recorder.clear()
            let ran = await flow.runNow()
            check("sqlserver structure: New Object ▸ Sequence… makes the sequence with the SQL it shows",
                  ran && SampleSQLServer.recorder.sentSQL.contains { $0.hasPrefix("CREATE SEQUENCE [dbo].[puggledb_s_numbers]") && $0.contains("START WITH 100") },
                  flow.running?.problem ?? "")
            if RelationalFormFlow.shown === flow { flow.close() }
        } else {
            check("sqlserver structure: New Object ▸ Sequence… makes the sequence with the SQL it shows", false)
        }
        // New Synonym refuses a target it can't read.
        controller.newObject(objectItem("synonym"))
        if let flow = RelationalFormFlow.shown, let form = flow.form as? RelationalSchemaObjectForm {
            form.name = "puggledb_s_alias"
            form.target = "a.b.c.d.e"
            let kind = RelationalStructureKind(connection)
            let refused = (try? kind?.newObjectStatements(form.draft)) == nil
            form.target = "archive.dbo.Orders"
            let statements = (try? kind?.newObjectStatements(form.draft)) ?? []
            check("sqlserver structure: New Synonym… takes one to four parts, each bracketed",
                  refused && statements == ["CREATE SYNONYM [dbo].[puggledb_s_alias] FOR [archive].[dbo].[Orders];"], statements.joined())
            flow.close()
        }
        // New Table, made at once, then its structure opens.
        controller.newTable(nil)
        if let flow = RelationalFormFlow.shown, let form = flow.form as? RelationalNewTableForm {
            form.name = "puggledb_s_pets"
            let script = form.statements(dialect: connection.dialect!, database: "pugshop")
            check("sqlserver structure: New Table… writes CREATE TABLE and its primary key",
                  script.first?.hasPrefix("CREATE TABLE [dbo].[puggledb_s_pets]") == true && script.contains { $0.contains("PRIMARY KEY CLUSTERED ([ID])") },
                  script.joined(separator: " | "))
            let ran = await flow.runNow()
            check("sqlserver structure: …makes it, and opens its structure", ran && workspace.selectedTab?.structure?.object.name == "puggledb_s_pets",
                  flow.running?.problem ?? "")
            if RelationalFormFlow.shown === flow { flow.close() }
        } else {
            check("sqlserver structure: New Table… writes CREATE TABLE and its primary key", false)
        }
        // A procedure starts from a template in a console.
        workspace.treeSelection = .node(connection.id, pugshop)
        controller.newObject(objectItem("procedure"))
        check("sqlserver structure: New Object ▸ Stored Procedure… opens a console with the template, its schema as the default",
              workspace.selectedTab?.console?.script.hasPrefix("CREATE OR ALTER PROCEDURE <schema_name, sysname, dbo>.") == true)
        // The menu bar has the area's commands.
        let selectors: [Selector] = [#selector(RelationalWindowController.reviewStructureChanges(_:)), #selector(RelationalWindowController.rebuildTable(_:)),
                                     #selector(RelationalWindowController.showObjectProperties(_:)), #selector(RelationalWindowController.zoomDiagramIn(_:)),
                                     #selector(RelationalWindowController.copyDiagramImage(_:))]
        check("sqlserver structure: the menu bar has Review Structure Changes…, Rebuild Table…, Properties…, the diagram's zoom and Copy Diagram as Image",
              selectors.allSatisfy { action in menuItem(with: action, in: NSApp.mainMenu) != nil })
    }

    /// The menu item that sends `action`, anywhere in a menu.
    private static func menuItem(with action: Selector, in menu: NSMenu?) -> NSMenuItem? {
        for item in menu?.items ?? [] {
            if item.action == action { return item }
            if let found = menuItem(with: action, in: item.submenu) { return found }
        }
        return nil
    }

    // MARK: Asking before changes are forgotten

    /// Closing the window, disconnecting and quitting with structure changes not applied ask first, as closing the tab
    /// does; Cancel keeps the changes, and Discard Changes forgets them and goes on.
    private static func checkStructureQuestions(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection,
                                                orders: RelationalObjectRef) async {
        let workspace = controller.workspace
        guard let window = controller.window else { return }
        let model = workspace.openStructure(orders, in: connection)
        model.load()
        guard await waitFor(5, { model.details != nil && !model.isLoading }) else {
            check("sqlserver structure: closing the window with structure changes not applied asks first", false, model.loadError ?? "not read")
            return
        }
        model.discardEdits()
        model.addColumn(RelationalColumnDraft(name: "puggledb_s_pending", type: "int"))

        let closing = !controller.windowShouldClose(window) && window.attachedSheet != nil
        let closingQuestion = sheetTexts(of: window)
        check("sqlserver structure: closing the window with structure changes not applied asks first",
              closing && closingQuestion.contains("Close the window without applying the structure changes to Orders?"),
              closingQuestion.joined(separator: " | "))
        await answerStructureQuestion(of: window, with: .alertSecondButtonReturn)
        check("sqlserver structure: …and Cancel keeps the window and the changes", window.isVisible && model.edits.count == 1)

        workspace.treeSelection = .connection(connection.id)
        controller.disconnectSelected(nil)
        let disconnecting = await waitFor(3) { window.attachedSheet != nil }
        let disconnectingQuestion = sheetTexts(of: window)
        check("sqlserver structure: so does disconnecting",
              disconnecting && workspace.connection(connection.id) != nil
                  && disconnectingQuestion.contains("Disconnect without applying the structure changes to Orders?"),
              disconnectingQuestion.joined(separator: " | "))
        await answerStructureQuestion(of: window, with: .alertSecondButtonReturn)
        check("sqlserver structure: …and Cancel keeps the connection and the changes",
              workspace.connection(connection.id) != nil && connection.session != nil && model.edits.count == 1)

        let quitting = RelationalStructureModel.quittingQuestion(app)
        check("sqlserver structure: and so does quitting", quitting?.title == "Quit without applying the structure changes to Orders?",
              quitting?.title ?? "no question")

        var wentOn = false
        controller.confirmDiscardingStructureChanges(of: connection.id) { wentOn = true }
        await answerStructureQuestion(of: window, with: .alertFirstButtonReturn)
        _ = await waitFor(3) { wentOn }
        let quiet = model.edits.isEmpty && controller.structuresAllowClose(window) && RelationalStructureModel.quittingQuestion(app) == nil
        check("sqlserver structure: Discard Changes forgets the changes and goes on, and then nothing asks", wentOn && quiet)
        if window.attachedSheet != nil { await answerStructureQuestion(of: window, with: .alertSecondButtonReturn) }
        model.discardEdits()
        workspace.closeTab(workspace.tab(of: model)?.id ?? UUID())
    }

    /// The words of the sheet the window shows: an alert's question and what it says.
    private static func sheetTexts(of window: NSWindow) -> [String] {
        func texts(in view: NSView) -> [String] {
            ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(texts)
        }
        return window.attachedSheet?.contentView.map(texts) ?? []
    }

    /// Answers the sheet the window shows with a button (`.alertFirstButtonReturn`…), once it's there.
    @discardableResult
    private static func answerStructureQuestion(of window: NSWindow, with response: NSApplication.ModalResponse) async -> Bool {
        guard await waitFor(3, { window.attachedSheet != nil }), let sheet = window.attachedSheet else { return false }
        window.endSheet(sheet, returnCode: response)
        _ = await waitFor(3) { window.attachedSheet == nil }
        return true
    }

    // MARK: A real server

    /// The structure area against a real SQL Server: a table in a database of its own (`puggledb_t_structure`), changed
    /// in place, rebuilt into a new column order, and dropped with its database at the end.
    static func checkSQLServerStructure(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        guard let session = connection.session else { return }
        let database = "puggledb_t_structure"
        let drop = "IF DB_ID(N'\(database)') IS NOT NULL BEGIN ALTER DATABASE [\(database)] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [\(database)]; END"
        _ = await runOnServer(drop, in: "master", session: session)
        let made = await runOnServer("CREATE DATABASE [\(database)]", in: "master", session: session)
        check("sqlserver structure: a scratch database is made for the checks", made == nil, made ?? "")
        guard made == nil else { return }
        await checkStructureOnServer(controller: controller, connection: connection, session: session, database: database)
        controller.workspace.closeTabs { _ in true }
        controller.workspace.treeSelection = .connection(connection.id)
        let dropped = await runOnServer(drop, in: "master", session: session)
        check("sqlserver structure: the scratch database is dropped again", dropped == nil, dropped ?? "")
    }

    /// Runs SQL on a real server; nil when it ran, else what went wrong.
    private static func runOnServer(_ sql: String, in database: String, session: any RelationalSession) async -> String? {
        do {
            _ = try await session.execute(sql, in: database)
            return nil
        } catch {
            return OpenConnection.message(error)
        }
    }

    /// The structure checks in the scratch database.
    private static func checkStructureOnServer(controller: SQLServerWindowController, connection: RelationalOpenConnection, session: any RelationalSession,
                                               database: String) async {
        func run(_ sql: String, in place: String) async -> String? { await runOnServer(sql, in: place, session: session) }
        let created = await run("""
            CREATE TABLE dbo.puggledb_t_orders (
                id int IDENTITY(1,1) NOT NULL CONSTRAINT PK_puggledb_t_orders PRIMARY KEY,
                status nvarchar(20) NOT NULL CONSTRAINT DF_puggledb_t_orders_status DEFAULT (N'new'),
                total decimal(10,2) NULL
            );
            INSERT INTO dbo.puggledb_t_orders (status, total) VALUES (N'new', 10), (N'paid', 20);
            """, in: database)
        check("sqlserver structure: the scratch table is made", created == nil, created ?? "")
        guard created == nil else { return }
        let workspace = controller.workspace
        let table = RelationalObjectRef(database: database, schema: "dbo", name: "puggledb_t_orders")
        let model = workspace.openStructure(table, in: connection)
        model.load()
        let read = await waitFor(20) { model.details != nil && model.settings != nil && model.statistics != nil }
        check("sqlserver structure: a real table's structure, storage, options and statistics are read", read,
              model.loadError ?? model.settingsError ?? model.statisticsError ?? "")
        guard read else { return }
        check("sqlserver structure: a real table's settings come from the server", model.settings?.settings.first { $0.id == "lockEscalation" }?.current == "TABLE"
                  && model.settings?.storage.contains { $0.title == "Filegroup" && $0.value == "PRIMARY" } == true)
        // In place: a column added and a check, together.
        model.addColumn(RelationalColumnDraft(name: "note", type: "nvarchar(200)"))
        model.addConstraint(RelationalConstraintDraft(name: "CK_puggledb_t_orders_total", kind: .check, expression: "[total] >= 0"))
        let before = RelationalChangeState.shown
        model.reviewChanges()
        if await waitFor(20, { RelationalChangeState.shown != nil && RelationalChangeState.shown !== before }), let state = RelationalChangeState.shown {
            let ran = await state.run()
            _ = await waitFor(20) { model.details?.columns.contains { $0.name == "note" } == true }
            check("sqlserver structure: edits made in place run on the server, and the tab reads the table again",
                  ran && model.details?.columns.contains { $0.name == "note" } == true
                      && model.details?.constraints.contains { $0.name == "CK_puggledb_t_orders_total" } == true, state.problem ?? "")
        } else {
            check("sqlserver structure: edits made in place run on the server, and the tab reads the table again", false, model.notice?.text ?? "")
        }
        // A failing check, with rows that break it, is rolled back.
        model.addConstraint(RelationalConstraintDraft(name: "CK_puggledb_t_orders_big", kind: .check, expression: "[total] > 100"))
        model.addColumn(RelationalColumnDraft(name: "flag", type: "bit"))
        let shown = RelationalChangeState.shown
        model.reviewChanges()
        if await waitFor(20, { RelationalChangeState.shown != nil && RelationalChangeState.shown !== shown }), let state = RelationalChangeState.shown {
            let ran = await state.run()
            check("sqlserver structure: a change the rows break fails on the server and is rolled back",
                  !ran && state.failure?.rolledBack == true && model.details?.columns.contains { $0.name == "flag" } == false, state.problem ?? "")
            state.close()
        }
        model.discardEdits()
        // A rebuild: a new column order, rows and identity kept.
        _ = await waitFor(20) { !model.isLoading && model.details != nil }
        let order = ["id", "note", "status", "total"]
        let moves = order.enumerated().map { RelationalTableEdit.moveColumn(name: $1, to: $0) }
        let rebuildShown = RelationalChangeState.shown
        model.review(moves, includesPending: true)
        if await waitFor(20, { RelationalChangeState.shown != nil && RelationalChangeState.shown !== rebuildShown }), let state = RelationalChangeState.shown {
            state.typedName = state.confirmName ?? ""
            let ran = await state.run()
            _ = await waitFor(20) { model.details?.columns.sorted { $0.position < $1.position }.map(\.name) == order }
            // The rows and the highest identity value, or why they couldn't be read. The alias isn't `top`, which T-SQL
            // reserves: as a bare name it's a syntax error.
            var counted: [String] = []
            var countProblem: String?
            do {
                let rows = try await session.query("SELECT COUNT(*) AS n, MAX(id) AS top_id FROM dbo.puggledb_t_orders", in: database)
                counted = rows.rows.first?.map { $0 ?? "NULL" } ?? []
            } catch {
                countProblem = OpenConnection.message(error)
            }
            let columns = model.details?.columns.sorted { $0.position < $1.position } ?? []
            let statusDefault = columns.first { $0.name == "status" }?.defaultExpression
            check("sqlserver structure: Rebuild Table… puts the columns in their new order, keeping the rows, their identity values and the default",
                  ran && columns.map(\.name) == order && counted == ["2", "2"] && statusDefault != nil,
                  "ran: \(ran), columns: \(columns.map { "\($0.name) at \($0.position)" }), rows and top id: \(countProblem ?? "\(counted)"), "
                      + "status default: " + (statusDefault ?? "none") + (state.problem.map { " · " + $0 } ?? ""))
        } else {
            check("sqlserver structure: Rebuild Table… puts the columns in their new order, keeping the rows, their identity values and the default", false,
                  model.notice?.text ?? "")
        }
        // Script As and the diagram.
        let ddl = workspace.openDDL(.object(table, .table), in: connection)
        ddl.load()
        check("sqlserver structure: Show DDL scripts the real table", await waitFor(20) { ddl.text != nil }
                  && ddl.text?.contains("CREATE TABLE [dbo].[puggledb_t_orders]") == true, ddl.error ?? "")
        let diagram = workspace.openDiagram(database: database, in: connection)
        diagram.load()
        check("sqlserver structure: the real database's diagram is read", await waitFor(20) { diagram.data != nil } && diagram.data?.tables.count == 1,
              diagram.error ?? "")
    }
}
#endif
