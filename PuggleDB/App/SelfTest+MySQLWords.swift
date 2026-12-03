#if DEBUG
import AppKit
import PuggleDBKit
import SwiftUI

/// Checks of what MySQL windows say and offer where they share their code with the other SQL windows, or where a server's
/// own time and words count, with made-up MySQL servers and nothing sent. Part of the main self-test (`-DBSelfTest YES`,
/// or `-DBSelfTestOnly mysql`); check names start as their area's do ("mysql structure: ", "mysql console: "…).
extension SelfTest {
    static func checkMySQLWordsOffline(app: AppModel, controller: MySQLWindowController) async {
        await checkMySQLEventClock(app: app, controller: controller)
        await checkMySQLConsoleWords(app: app, controller: controller)
        await checkMySQLExplainInTransaction(app: app, controller: controller)
        checkMySQLNamesWithoutSchema(controller)
        checkMySQLColumnForm()
        checkMySQLKeyForms()
        checkMySQLImportWords()
        await checkMySQLExplorerTools(app: app, controller: controller)
        await checkMySQLDropNotes(app: app, controller: controller)
        await checkMySQLStructureTab(app: app, controller: controller)
        await checkMySQLViews(app: app, controller: controller)
        checkMySQLToolbarPalette(app: app, controller: controller)
        checkMySQLShortcutGroups()
        await checkMySQLTestAdvice(app: app)
        await checkMySQLOpenThisDatabase(app: app)
        checkMySQLPublicKeyChoice()
        checkMySQLCertificateFile()
        await checkMySQLLogThatIsOff(app: app, controller: controller)
        await checkMySQLReplicationWords(app: app, controller: controller)
        await checkMySQLDetailPanes(app: app, controller: controller)
        checkMySQLLoneReadings()
        check("mysql admin: times MySQL counts in whole seconds show no tenths, and none without a unit",
              [0, 4, 59].map(MySQLServerText.wholeSeconds) == ["0 s", "4 s", "59 s"] && !MySQLServerText.wholeSeconds(200).contains("."), MySQLServerText.wholeSeconds(200))
    }

    /// Connects a made-up MySQL server in the window for `body`, then disconnects and forgets it, leaving the window's tabs
    /// and selection as they were.
    private static func withMadeUpMySQL(_ name: String, app: AppModel, controller: MySQLWindowController,
                                        body: @MainActor (MadeUpMySQLServer, RelationalOpenConnection) async -> Void) async {
        let workspace = controller.workspace
        let tabsBefore = Set(workspace.tabs.map(\.id)), selectionBefore = workspace.treeSelection
        let server = MadeUpMySQLServer(name)
        if let connection = await server.connect(app: app, in: workspace) {
            await body(server, connection)
        } else {
            check("mysql window: a made-up MySQL server connects (\(name))", false)
        }
        workspace.closeTabs { !tabsBefore.contains($0.id) }
        workspace.disconnect(server.saved.id)
        await app.library.delete([server.saved.id])
        workspace.treeSelections = []
        workspace.treeSelection = selectionBefore
    }

    // MARK: Keyboard Shortcuts

    /// Keyboard Shortcuts' MySQL groups have what SQL Server's have, but for what MySQL has no use for (batches, Check
    /// Syntax) and names its own way.
    private static func checkMySQLShortcutGroups() {
        func rows(_ group: String) -> [String] { KeyboardShortcutsSheet.groups.first { $0.0 == group }?.1.map { $0.0 + " " + $0.1 } ?? [] }
        let other = ["Run the batch at the cursor ⌃⌘↩", "Run All, batch by batch ⇧⌘↩", "Show Estimated Plan / Show Actual Plan ⇧⌘E / ⌥⇧⌘E", "Check Syntax ⌥⌘K"]
        let missing = ["windows", "consoles", "tables"].flatMap { group in rows("SQL Server " + group).filter { !rows("MySQL " + group).contains($0) && !other.contains($0) } }
        check("mysql window: Keyboard Shortcuts’ MySQL groups have the shortcuts every SQL window has: tables copied and pasted, diagrams, template values, cells",
              missing.isEmpty && rows("MySQL consoles").contains("Explain / Explain Analyze ⇧⌘E / ⌥⇧⌘E"), missing.joined(separator: ", "))
    }

    // MARK: The toolbar

    /// Customizing the toolbar offers the Aurora badge only in a window with an Aurora connection; the toolbar has it either
    /// way, for when there is one.
    private static func checkMySQLToolbarPalette(app: AppModel, controller: MySQLWindowController) {
        let plain = MySQLWindowController(app: app)
        defer { plain.window?.close() }
        let badge = MySQLWindowController.MySQLToolbarItem.aurora
        guard let toolbar = plain.window?.toolbar, let auroraToolbar = controller.window?.toolbar else {
            check("mysql window: a window’s toolbar can be customized", false)
            return
        }
        check("mysql window: customizing the toolbar offers Aurora Status only where a connection is Aurora",
              plain.toolbar(toolbar, itemForItemIdentifier: badge, willBeInsertedIntoToolbar: false) == nil
                  && plain.toolbar(toolbar, itemForItemIdentifier: badge, willBeInsertedIntoToolbar: true) != nil
                  && controller.showsAuroraCommands && controller.toolbar(auroraToolbar, itemForItemIdentifier: badge, willBeInsertedIntoToolbar: false) != nil)
    }

    // MARK: Test Connection

    /// Test Connection says what to check when nothing takes the connection, MySQL's way or Aurora's, and nothing more for
    /// another failure.
    private static func checkMySQLTestAdvice(app: AppModel) async {
        func advice(_ kind: DatabaseKind, failing message: String) async -> String? {
            var draft = MySQLConnectionDraft(kind: kind)
            draft.typeHost("db.pugshop.example")
            draft.user = "admin"
            let editor = MySQLConnectionEditorState(app: app, draft: draft, isNew: true, connector: SelfTestRefusingConnector(message: message), environment: [:])
            editor.test()
            _ = await waitFor(5) { editor.testFailure != nil }
            return editor.testFailure == message ? editor.testAdvice : "failed otherwise: \(editor.testFailure ?? editor.problem ?? "nothing")"
        }
        let refused = "Couldn’t reach db.pugshop.example:3306: connection refused."
        let said = [await advice(.mySQL, failing: refused), await advice(.auroraMySQL, failing: refused),
                    await advice(.mySQL, failing: "Couldn’t reach db.pugshop.example:3306: no route to the host.")]
        check("mysql connect: Test Connection says what to check when nothing takes the connection: the server, its port and bind_address, or Aurora’s security group",
              said[0]?.contains("bind_address") == true && said[1]?.contains("security group") == true && said[1]?.contains("bind_address") == false && said[2] == nil,
              said.map { $0 ?? "nothing" }.joined(separator: " / "))
    }

    /// Open This Database says that it made the database the connection's own, until the next test.
    private static func checkMySQLOpenThisDatabase(app: AppModel) async {
        var draft = MySQLConnectionDraft(kind: .mySQL)
        draft.user = "admin"
        let editor = MySQLConnectionEditorState(app: app, draft: draft, isNew: true, connector: MadeUpMySQLSessions(state: MadeUpMySQLState()), environment: [:])
        editor.test()
        _ = await waitFor(5) { !editor.isTesting }
        editor.open(database: "pugshop")
        let chosen = editor.chosenDatabase
        editor.test()
        _ = await waitFor(5) { !editor.isTesting }
        check("mysql connect: Open This Database sets the connection’s database and says so, until the next test",
              chosen == "pugshop" && editor.draft.profile.database == "pugshop" && editor.testResult != nil && editor.chosenDatabase == nil,
              "\(chosen ?? "nothing") · \(editor.draft.profile.database) · \(editor.testFailure ?? "")")
    }

    /// The TLS tab tells a string's "never" from nothing said about the server's public key, and either can be chosen again.
    private static func checkMySQLPublicKeyChoice() {
        let read = { (text: String) in (try? MySQLConnectionString.parse("mysql://admin@db.pugshop.example/shop?ssl-mode=DISABLED" + text))?.profile.allowsPublicKeyRetrieval }
        let said = [read("&allow-public-key-retrieval=false"), read("&allow-public-key-retrieval=true"), read("")].map { MySQLPublicKeyChoice($0 ?? nil) }
        check("mysql connect: the TLS tab tells a string’s never fetching the server’s public key from nothing said, and from allowing it, and gives back each",
              said == [.never, .allowed, .whenLocal] && said.map(\.allows) == [false, true, nil] && Set(MySQLPublicKeyChoice.allCases.map(\.title)).count == 3, "\(said)")
    }

    /// A certificate authority's file that isn't PEM is refused with a sentence.
    private static func checkMySQLCertificateFile() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("puggledb-ca-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let der = folder.appendingPathComponent("ca.der"), pem = folder.appendingPathComponent("ca.pem")
        try? Data([0x30, 0x82, 0x01, 0x0A, 0xFF]).write(to: der)
        try? Data("-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n".utf8).write(to: pem)
        check("mysql connect: a certificate authority’s file that isn’t PEM is refused with a sentence naming it",
              CertificateChooser.certificateAuthority(at: der) == nil && CertificateChooser.notACertificateAuthority(der).hasPrefix("“ca.der” isn’t a PEM certificate")
                  && CertificateChooser.certificateAuthority(at: pem)?.fileName == "ca.pem")
    }

    // MARK: Consoles

    /// A MySQL console counts statements and connections, where SQL Server's counts batches and sessions.
    private static func checkMySQLConsoleWords(app: AppModel, controller: MySQLWindowController) async {
        let mySQL = RelationalConsoleWords.words(for: .mySQL), sqlServer = RelationalConsoleWords.words(for: .azureSQL)
        check("mysql console: consoles count statements on connections in MySQL and Amazon Aurora MySQL windows, and batches on sessions in SQL Server’s",
              mySQL.units == "statements" && RelationalConsoleWords.words(for: .auroraMySQL).units == "statements" && mySQL.sessionHelp.contains("CONNECTION_ID()")
                  && sqlServer.units == "batches" && sqlServer.sessionHelp.contains("@@SPID") && !mySQL.procedureScript.contains("batch"))
        let named = { (kind: DatabaseKind) in [MenuBuilder.title("Explain", in: kind), MenuBuilder.title("Explain Analyze", in: kind)] }
        check("mysql console: Explain and Explain Analyze are called that in the console, its Plan pane and its plans’ tabs, as in the menu bar (SQL Server’s stay Show Estimated Plan and Show Actual Plan)",
              named(.mySQL) == [mySQL.estimatedPlan, mySQL.actualPlan] && named(.mySQL) == ["Explain", "Explain Analyze"] && mySQL.planMenu == "Explain"
                  && ![mySQL.noPlan, mySQL.noPlanYet, mySQL.planHelp].contains { $0.contains("stimated") || $0.contains("Include Actual Plan") }
                  && named(.sqlServer) == ["Show Estimated Plan", "Show Actual Plan"] && [sqlServer.planMenu, sqlServer.estimatedPlan, sqlServer.actualPlan] == ["Plan", "Estimated Plan", "Actual Plan"])
        let output = RelationalProcedureParameter(name: "n", typeName: "bigint", isOutput: true, outputMode: "INOUT")
        check("mysql console: Execute Procedure names a parameter’s mode as MySQL does, and as SQL Server does in its windows",
              output.declaration == "INOUT bigint" && RelationalProcedureParameter(name: "@n", typeName: "bigint", isOutput: true).declaration == "bigint OUTPUT"
                  && RelationalProcedureParameter(name: "n", typeName: "bigint").declaration == "bigint")
        await withMadeUpMySQL("Self-Test Words", app: app, controller: controller) { server, connection in
            let plan = RelationalPlanDocument(title: "Explain", support: connection.planSupport, connection: connection)
            let other = RelationalPlanDocument(title: "Estimated Plan", support: nil, connection: nil)
            let cursor = RelationalPlanNode(id: -1, operation: "Fetch Query")
            check("mysql plans: a step without an estimate says nothing about rows expected in a MySQL plan’s tree; SQL Server’s and PostgreSQL’s say 0 there, as live statistics do",
                  !plan.words.countsNoEstimateAsZero && other.words.countsNoEstimateAsZero && RelationalPlanView.Words.postgreSQL.countsNoEstimateAsZero
                      && RelationalPlanNodeText.actualOfEstimated(cursor, live: RelationalLiveOperator(actualRows: 0, state: .running)) == "0 of 0")
            server.respond { sql in
                if sql == "SELECT 1" { return MadeUpMySQLServer.rows(["a"], [["1"]]) }
                return sql == "SELECT nothing" ? MadeUpMySQLServer.refused("Unknown column 'nothing'", number: 1054) : []
            }
            let script = "SELECT 1;\nSELECT nothing;\nUPDATE pets SET name = 'x';"
            let console = controller.workspace.openConsole(in: connection, database: "shop", script: script)
            quietMySQLConsole(console)
            _ = await waitFor(10) { console.connectionState == .ready }
            await setMySQLScript(console, script)
            await runMySQLConsole(console) { $0.runAll() }
            let texts = mySQLConsoleTexts(console)
            check("mysql console: a run’s results and where it stopped are told by statement",
                  console.results.map(\.title) == ["Statement 1 · Result 1"]
                      && texts.contains { $0.hasPrefix("Statement 2 failed, so the statement after it didn’t run: Run All stops at the first statement that fails.") }
                      && !texts.contains { $0.lowercased().contains("batch") }, console.results.map(\.title).joined(separator: ", ") + " / " + texts.joined(separator: " | "))
        }
    }

    /// Explain Analyze in a console's open transaction runs behind a savepoint, which is rolled back to and released; SQL
    /// Server's actual plan, whose own transaction would roll the console's back too, is refused there.
    private static func checkMySQLExplainInTransaction(app: AppModel, controller: MySQLWindowController) async {
        await withMadeUpMySQL("Self-Test Savepoint", app: app, controller: controller) { server, connection in
            server.respond { sql in
                guard sql.hasPrefix("EXPLAIN ANALYZE") else { return [] }
                return MadeUpMySQLServer.rows(["EXPLAIN"], [["-> Table scan on pets  (cost=0.35 rows=1) (actual time=0.02..0.03 rows=1 loops=1)"]])
            }
            server.setInTransaction(true)
            guard let own = try? await connection.session?.openConnection(to: "shop") else {
                check("mysql plans: a made-up server’s connection opens", false)
                return
            }
            // The explorer may be reading meanwhile.
            @MainActor func sentByPlan() -> [String] { server.sent.filter { $0.hasPrefix("EXPLAIN") || $0 == "SHOW WARNINGS" || $0.contains("SAVEPOINT") || $0.contains("TRANSACTION") || $0 == "ROLLBACK" } }
            server.forgetSent()
            let plan = RelationalPlanDocument(title: "Explain Analyze", support: connection.planSupport, connection: connection)
            await plan.make("SELECT * FROM pets", analyze: true, on: own)
            let sent = sentByPlan()
            server.forgetSent()
            let batch = RelationalPlanDocument(title: "Actual Plan", support: SQLServerDialect(server: nil), connection: nil)
            await batch.make("SELECT * FROM pets", analyze: true, on: own)
            var refusal = ""
            if case .failed(let message, _) = batch.phase { refusal = message }
            check("mysql plans: Explain Analyze in a console’s open transaction runs behind a savepoint and leaves the transaction open; SQL Server’s actual plan is refused there, in its own words",
                  plan.phase == .made && plan.rolledBack && plan.plan?.nodes.first?.actualRows == 1
                      && sent == ["SAVEPOINT puggledb_explain", "EXPLAIN ANALYZE SELECT * FROM pets", "SHOW WARNINGS", "ROLLBACK TO SAVEPOINT puggledb_explain",
                                  "RELEASE SAVEPOINT puggledb_explain"]
                      && refusal.hasPrefix("A transaction is open on this connection, and an actual plan runs the batch") && sentByPlan().isEmpty,
                  "\(plan.phase) " + sent.joined(separator: " | ") + " / \(refusal) " + sentByPlan().joined(separator: " | "))
            server.setInTransaction(false)
        }
    }

    /// The explorer's menus have the server's tools the Connection menu has, with the names and icons of their tabs.
    private static func checkMySQLExplorerTools(app: AppModel, controller: MySQLWindowController) async {
        await withMadeUpMySQL("Self-Test Tools", app: app, controller: controller) { _, connection in
            @MainActor func items(_ selection: RelationalTreeSelection) -> [NSMenuItem] {
                let menu = RelationalExplorerMenu(window: controller)
                controller.addExplorerItems(for: selection, connection: connection, to: menu)
                return menu.items
            }
            /// Whether an item's icon is a symbol.
            func has(_ symbol: String, _ item: NSMenuItem) -> Bool {
                item.image?.tiffRepresentation == NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.tiffRepresentation
            }
            let database = RelationalExplorerNode(id: "database:shop", kind: "database", title: "shop", symbol: "cylinder", database: "shop")
            let server = items(.connection(connection.id)), ofDatabase = items(.node(connection.id, database))
            let kinds = MySQLToolKind.allCases.filter { !$0.isAuroraOnly }
            let wrong = (server + ofDatabase).filter { item in kinds.contains { $0.title == item.title && !has($0.symbol, item) } }.map(\.title)
            let missing = kinds.filter { kind in !(kind.isDatabaseTool ? ofDatabase : server).contains { $0.title == kind.title } }.map(\.title)
            check("mysql explorer: a connection’s and a database’s menus have the tools the Connection menu has, with their tabs’ icons",
                  wrong.isEmpty && missing.isEmpty && server.contains { $0.title == "Replication" }, "icons: \(wrong) missing: \(missing)")
        }
    }

    /// What has no schema in MySQL is named without one.
    private static func checkMySQLNamesWithoutSchema(_ controller: MySQLWindowController) {
        let choices = { (kind: DatabaseKind) in RelationalTransferChoices.choices(for: kind).identityName }
        let pets = RelationalDuplicateForm(source: RelationalObjectRef(database: "pugshop", schema: "", name: "pets"), maxLength: 64, keepsIdentityAvailable: true,
                                           identityName: choices(.mySQL))
        let orders = RelationalDuplicateForm(source: RelationalObjectRef(database: "Shop", schema: "sales", name: "Orders"), maxLength: 128,
                                             keepsIdentityAvailable: true, identityName: choices(.sqlServer))
        let routines = [("", "top_products"), ("sales", "usp_Place")].map { RelationalRoutine(database: "shop", schema: $0.0, name: $0.1, kind: .procedure) }
        check("mysql explorer: Duplicate Table… and Execute Procedure name what MySQL has no schema for without one, and AUTO_INCREMENT values as MySQL does",
              pets.place == "The copy goes beside it, in pugshop." && pets.identityName == "AUTO_INCREMENT"
                  && orders.place == "The copy goes beside it, in sales, in Shop." && orders.identityName == "identity"
                  && routines.map(RelationalConsoleModel.name(of:)) == ["top_products", "sales.usp_Place"],
              "\(pets.place) \(pets.identityName) / \(orders.place) / " + routines.map(RelationalConsoleModel.name(of:)).joined(separator: ", "))
        let presets = { (usesSchemas: Bool) in RelationalScriptPreset.BuiltIn.allCases.map { $0.name(usesSchemas: usesSchemas) } }
        let search = controller.explorer.searchField.toolTip ?? ""
        check("mysql explorer: the search field and the scripts’ presets name no schemas in a MySQL window",
              search.contains("events, triggers and columns") && !search.contains("schema") && !presets(false).contains { $0.contains("Schema") }
                  && presets(true) == ["Schema Only", "Schema and Data", "Data Only", "Re-runnable"], search + " / " + presets(false).joined(separator: ", "))
    }

    /// Add Column and Change Column in a MySQL window speak of types, defaults and generated columns as MySQL does: a generated
    /// column has a type, and one that can't be NULL needs no default.
    private static func checkMySQLColumnForm() {
        let options = MySQLDialect(server: nil).ddlOptions
        @MainActor func form(_ kind: DatabaseKind, changing original: RelationalColumnDraft? = nil) -> RelationalColumnForm {
            let mySQL = kind.windowKind == .mySQL
            return RelationalColumnForm(original: original, types: mySQL ? options.columnTypes : ["int", "nvarchar(50)"], takenNames: [],
                                        capabilities: mySQL ? MySQLDialect(server: nil).capabilities : SQLServerDialect(server: nil).capabilities,
                                        words: .words(for: kind), maxNameLength: mySQL ? options.maxIdentifierLength : 128)
        }
        let added = form(.auroraMySQL), batch = form(.sqlServer)
        for new in [added, batch] {
            new.name = "total"
            new.type = "decimal(12,2)"
            new.isNullable = false
        }
        let withoutDefault = [added.problem, batch.problem]
        for new in [added, batch] {
            new.isComputed = true
            new.computedExpression = "price * quantity"
        }
        let sql = MySQLDialect(server: nil).addColumn(added.draft, to: RelationalObjectRef(database: "shop", schema: "", name: "lines"))
        check("mysql structure: Add Column takes a generated column’s type and NOT NULL, and a NOT NULL column without a default, in a MySQL window; SQL Server’s needs the default",
              withoutDefault == [nil, "A new column that can’t be NULL needs a default for the rows already there."] && added.problem == nil && batch.problem == nil
                  && sql == ["ALTER TABLE `shop`.`lines` ADD COLUMN `total` decimal(12,2) GENERATED ALWAYS AS (price * quantity) VIRTUAL NOT NULL"],
              "\(withoutDefault.map { $0 ?? "fine" }) \(sql)")
        let generated = RelationalColumnDraft(name: "total", type: "int", isNullable: true, computedExpression: "price * quantity", isPersisted: true)
        let changed = form(.mySQL, changing: generated), other = form(.azureSQL, changing: generated)
        changed.type = "bigint"
        other.type = "bigint"
        let describe = { (form: RelationalColumnForm) in RelationalStructureWords.describe(.alterColumn(name: "total", draft: form.draft), words: form.words) }
        check("mysql structure: Change Column changes a generated column’s type, and the changes waiting are told in MySQL’s words; SQL Server keeps a computed column’s",
              [changed, other].map(\.draft.type) == ["bigint", "int"]
                  && [describe(changed), describe(other)] == ["Change the column “total” (bigint, allows NULL, generated, stored)", "Change the column “total” (computed, persisted)"],
              describe(changed) + " / " + describe(other))
        let long = String(repeating: "n", count: 65)
        added.name = long
        batch.name = long
        let words = added.words
        check("mysql structure: a MySQL column’s name has 64 characters at most, and its form says nothing of T-SQL’s types and terms",
              [added.problem, batch.problem] == ["Names are at most 64 characters long.", nil]
                  && [words.type, words.defaultValue, words.computed, words.stored].allSatisfy { !$0.contains("nvarchar") && !$0.contains("N'") && !$0.contains("omputed") && !$0.contains("ersisted") }
                  && batch.words.type == "nvarchar(50)", "\(added.problem ?? "fine") / \(batch.problem ?? "fine")")
    }

    /// The Import sheet promises a transaction only for a table that has them.
    private static func checkMySQLImportWords() {
        let stays = "the table’s storage engine, MyISAM, has no transactions"
        let words = [nil, stays].map { RelationalImportState.emptyingWords(rowsStayBecause: $0) + ". " + RelationalImportState.sendingWords(rowsStayBecause: $0) }
        check("mysql transfers: the Import sheet says that a table whose storage engine has no transactions takes a row a statement, which stay if it fails, and promises others one transaction",
              words[0].hasPrefix("Empty the table first, in the same transaction. Either way it runs in one transaction") && !words[1].contains("transaction. ")
                  && words[1].contains("The table’s storage engine, MyISAM, has no transactions, so each row goes in as a statement of its own"), words[1])
    }

    /// Add Unique Key, Add Check and Add Foreign Key offer a MySQL table only what MySQL does, and suggest names it takes.
    private static func checkMySQLKeyForms() {
        let mySQL = RelationalStructureFormWords.words(for: .mySQL), batch = RelationalStructureFormWords.words(for: .sqlServer)
        let long = RelationalObjectRef(database: "shop", schema: "", name: String(repeating: "t", count: 64))
        let foreignKey = RelationalForeignKeyForm(table: long, columns: ["owner_id"], takenNames: [], startingWith: nil, words: mySQL, maxNameLength: 64)
        let key = RelationalKeyForm(kind: .unique, table: long, columns: ["code"], takenNames: [foreignKey.name.lowercased()], capabilities: MySQLDialect(server: nil).capabilities,
                                    hasClusteredIndex: false, words: mySQL, maxNameLength: 64)
        check("mysql structure: only a foreign key can be added to a MySQL table without checking its rows, which InnoDB never sets to their defaults; SQL Server’s keys and checks have both",
              mySQL.uncheckedKinds == [.foreignKey] && !mySQL.setsDefaults && mySQL.uncheckedKey.contains("FOREIGN_KEY_CHECKS") && !mySQL.uncheckedKey.contains("untrusted")
                  && batch.uncheckedKinds == [.unique, .check, .foreignKey] && batch.setsDefaults && batch.unchecked.contains("untrusted"))
        check("mysql structure: the keys’ suggested names fit in the 64 characters MySQL takes", [foreignKey.name, key.name].allSatisfy { $0.count <= 64 } && foreignKey.name.hasPrefix("FK_tt"),
              "\(foreignKey.name.count), \(key.name.count)")
    }

    /// Drop… says that rows, indexes and triggers go only where there are some.
    private static func checkMySQLDropNotes(app: AppModel, controller: MySQLWindowController) async {
        await withMadeUpMySQL("Self-Test Drop", app: app, controller: controller) { server, connection in
            guard let session = connection.session, let dialect = connection.dialect as? MySQLDialect else { return }
            func notes(_ targets: [RelationalDefinitionTarget]) async -> String {
                (try? await dialect.explorerDropPlan(targets, options: RelationalExplorerDropOptions(), session: session).notes.joined(separator: " ")) ?? "no plan"
            }
            let view = RelationalDefinitionTarget.object(RelationalObjectRef(database: "shop", schema: "", name: "active_pets"), .view)
            let table = RelationalDefinitionTarget.object(RelationalObjectRef(database: "shop", schema: "", name: "pets"), .table)
            let said = [await notes([view]), await notes([table]), await notes([table, view])]
            let commits = "MySQL commits a drop at once: it can’t be rolled back."
            check("mysql explorer: Drop View… says only that MySQL commits it at once, Drop Table… that its rows, indexes and triggers go too",
                  said == [commits, "Its rows, indexes and triggers go with it. " + commits, "A table’s rows, indexes and triggers go with it. " + commits],
                  said.joined(separator: " / "))
        }
    }

    /// A MySQL table's structure offers only what MySQL has, and its diagram is its database's.
    private static func checkMySQLStructureTab(app: AppModel, controller: MySQLWindowController) async {
        await withMadeUpMySQL("Self-Test Structure", app: app, controller: controller) { _, connection in
            let model = RelationalStructureModel(connection: connection, object: RelationalObjectRef(database: "shop", schema: "", name: "pets"))
            let other = RelationalOpenConnection(saved: SavedConnection(sqlServer: SQLServerProfile(name: "Self-Test Structure", host: "db.pugshop.example")), workspace: controller.workspace)
            let batch = RelationalStructureModel(connection: other, object: RelationalObjectRef(database: "Shop", schema: "sales", name: "Orders"))
            check("mysql structure: a MySQL trigger, which can’t be turned off, has no Enable or Disable Trigger in its table’s structure; SQL Server’s have",
                  !model.togglesTriggers && batch.togglesTriggers && RelationalStructureKind(dialect: SQLServerDialect(server: nil)).triggerStatements("t", of: batch.object, enable: false) != nil
                      && RelationalStructureKind(dialect: MySQLDialect(server: nil)).triggerStatements("t", of: model.object, enable: false) == nil)
            model.showDiagram()
            let drawn = controller.workspace.tabs.compactMap { $0.model as? RelationalDiagramModel }.filter { $0.connection === connection }
            let again = controller.workspace.openDiagram(database: "shop", in: connection)
            check("mysql structure: the diagram button of a MySQL table’s structure opens its database’s diagram, the one Table ▸ Show Diagram shows",
                  drawn.count == 1 && drawn.first === again && again.schema == nil && again.tabTitle == "Diagram", drawn.map(\.tabTitle).joined(separator: ", "))
        }
    }

    /// Table ▸ Analyze, Optimize, Check and Checksum act on tables, in the explorer and in a structure tab, and never on a view or
    /// its columns.
    private static func checkMySQLViews(app: AppModel, controller: MySQLWindowController) async {
        await withMadeUpMySQL("Self-Test Views", app: app, controller: controller) { server, connection in
            server.respond { sql in
                guard sql.contains("FROM information_schema.TABLES WHERE TABLE_SCHEMA") else { return [] }
                return MadeUpMySQLServer.rows(["name", "table_type"], [sql.contains("'active_pets'") ? ["active_pets", "VIEW"] : ["pets", "BASE TABLE"]])
            }
            let workspace = controller.workspace
            @MainActor func target(_ path: String, _ kind: String, of name: String) -> String {
                let node = RelationalExplorerNode(id: "databases/database:shop/" + path, kind: kind, title: kind, symbol: "folder", database: "shop",
                                                  object: RelationalObjectRef(database: "shop", schema: "", name: name))
                workspace.treeSelections = []
                workspace.treeSelection = .node(connection.id, node)
                return controller.maintenanceTarget?.tables.map(\.name).joined(separator: "+") ?? "nothing"
            }
            let selected = [target("tables/table:pets/columns", "columns", of: "pets"), target("tables/table:pets/columns/column:pets.name", "column", of: "pets"),
                            target("views/view:active_pets", "view", of: "active_pets"), target("views/view:active_pets/columns", "columns", of: "active_pets"),
                            target("views/view:active_pets/columns/column:active_pets.name", "column", of: "active_pets")]
            workspace.treeSelection = .connection(connection.id)
            var tabs: [String] = [], sections: [[String]] = []
            for name in ["pets", "active_pets"] {
                let structure = workspace.openStructure(RelationalObjectRef(database: "shop", schema: "", name: name), in: connection)
                structure.load()
                _ = await waitFor(10) { structure.details != nil }
                tabs.append(controller.maintenanceTarget?.tables.map(\.name).joined(separator: "+") ?? "nothing")
                sections.append(structure.sections.map(\.rawValue))
            }
            check("mysql admin: Table ▸ Analyze, Optimize, Check and Checksum act on a table, its columns and its structure, and never on a view’s",
                  selected == ["pets", "pets", "nothing", "nothing", "nothing"] && tabs == ["pets", "nothing"], "\(selected) \(tabs)")
            check("mysql structure: a MySQL view’s structure has its columns, options and definition, and no Indexes or Triggers, which MySQL’s views don’t have",
                  sections == [["Columns", "Keys", "Indexes", "Constraints", "Triggers", "Storage", "Options"], ["Columns", "Options", "Definition"]], "\(sections)")
        }
    }

    // MARK: Administration

    /// Server Logs says of a log that's off that it is, and of one that's written to a file that it can't be read here.
    private static func checkMySQLLogThatIsOff(app: AppModel, controller: MySQLWindowController) async {
        await withMadeUpMySQL("Self-Test Log", app: app, controller: controller) { server, connection in
            let model = MySQLServerLogsModel(connection: connection, log: .slow)
            server.respond { MadeUpMySQLServer.administration($0, slowLogIsOn: false) }
            await model.load()
            let off = model.unavailableTitle, whenOff = model.unavailableReason
            server.respond { sql in sql.contains("@@log_output") ? MadeUpMySQLServer.rows(["log_output", "slow_log"], [["FILE", "1"]]) : [] }
            await model.load()
            check("mysql admin: Server Logs says a log that’s off is off, and one written to a file isn’t available here",
                  off == "The Slow Query Log Is Off" && whenOff != nil && model.unavailableTitle == "Slow Query Log Isn’t Available Here" && model.unavailableReason != nil,
                  "\(off) (\(whenOff ?? "no reason")) / \(model.unavailableTitle) (\(model.unavailableReason ?? "no reason"))")
            // What it wrote to its table before, for an account that may read it.
            server.respond { MadeUpMySQLServer.administration($0, slowLogIsOn: false) }
            await model.load()
            let kept = model.showsKeptRows ? model.shownSlow.map(\.sql) : [], note = model.keptRowsNote, offersTurnOn = model.turnOnChange != nil
            server.respond { sql in
                sql.contains("FROM mysql.slow_log") ? MadeUpMySQLServer.refused("SELECT command denied to user 'app'@'%' for table 'slow_log'", number: 1142)
                    : MadeUpMySQLServer.administration(sql, slowLogIsOn: false)
            }
            await model.load()
            check("mysql admin: a log that’s off shows the rows it wrote to its table before, under a line saying so with Turn On…; to an account that may not read them, only that it’s off",
                  kept == ["SELECT 1"] && note == "The slow query log is off. These are the rows it wrote to its table before." && offersTurnOn
                      && !model.showsKeptRows && model.unavailableReason != nil && model.problem == nil, "\(kept) \(note) \(model.problem ?? "")")
        }
    }

    /// Replication says the GTID settings in words, how many of the binary log's files it lists, and that the server isn't
    /// a replica.
    private static func checkMySQLReplicationWords(app: AppModel, controller: MySQLWindowController) async {
        await withMadeUpMySQL("Self-Test Replication", app: app, controller: controller) { server, connection in
            server.respond { sql in
                if sql.contains("@@gtid_mode") { return MadeUpMySQLServer.rows(["log_bin", "binlog_format", "gtid_mode", "enforce_gtid"], [["1", "ROW", "OFF", "WARN"]]) }
                guard sql == "SHOW BINARY LOGS" else { return [] }
                return MadeUpMySQLServer.rows(["Log_name", "File_size"], (1...42).map { ["binlog.\($0)", "1024"] })
            }
            let model = MySQLReplicationModel(connection: connection)
            await model.load()
            let gtids = model.status?.gtidMode.map(MySQLReplicationModel.gtids), consistency = model.status?.enforcesGTIDConsistency.map(MySQLReplicationModel.gtidConsistency)
            check("mysql admin: Replication says its GTID settings in words, how many of the binary log’s files it lists, and that the server isn’t a replica",
                  model.filesSummary == "42 files, 42 KB; the newest 20 are listed" && gtids == "Off"
                      && consistency == "Not enforced: statements that can’t be logged with GTIDs get a warning" && model.channels.isEmpty
                      && model.notAReplica == "This server isn’t a replica of another server.",
                  "\(model.filesSummary) · \(gtids ?? "no GTIDs") · \(consistency ?? "nothing") · \(model.notAReplica) \(model.problem ?? "")")
        }
    }

    /// A reading between two gaps shows as a point in Server Status' charts, where a line has nothing to draw.
    private static func checkMySQLLoneReadings() {
        var series = MySQLServerChartSeries()
        let start = Date(timeIntervalSince1970: 0)
        for (second, value) in [(0, 100.0), (2, nil), (4, 99.0), (6, nil), (8, 98.0), (10, 97.0)] {
            if let value { series.add([("hit rate", value)], at: start.addingTimeInterval(Double(second))) } else { series.gap() }
        }
        let alone = MySQLServerChartSeries.lonePoints(of: series.points).map(\.value)
        check("mysql admin: a reading with nothing to draw a line to shows as a point in the charts", alone == [100, 99], "\(alone)")
    }

    /// A tool's details are a line until something is selected, then have their height, and the list keeps most of the tab.
    private static func checkMySQLDetailPanes(app: AppModel, controller: MySQLWindowController) async {
        await withMadeUpMySQL("Self-Test Panes", app: app, controller: controller) { server, connection in
            server.respond { MadeUpMySQLServer.administration($0) }
            let model = MySQLServerVariablesModel(connection: connection)
            await model.load()
            // Laid out in a window of its own that never shows.
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_000, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: MySQLServerVariablesView(model: model))
            @MainActor func split(in view: NSView) -> NSSplitView? {
                if let split = view as? NSSplitView { return split }
                for subview in view.subviews {
                    if let found = split(in: subview) { return found }
                }
                return nil
            }
            @MainActor func heights() async -> [CGFloat] {
                for _ in 0..<10 {
                    window.contentView?.layoutSubtreeIfNeeded()
                    try? await Task.sleep(for: .milliseconds(30))
                }
                return window.contentView.flatMap(split)?.arrangedSubviews.map(\.frame.height) ?? []
            }
            let before = await heights()
            model.selection = "max_connections"
            let after = await heights()
            model.selection = nil
            let again = await heights()
            // The tab shown anew, with something selected.
            model.selection = "max_connections"
            window.contentView = NSHostingView(rootView: MySQLServerVariablesView(model: model))
            let anew = await heights()
            check("mysql admin: a tool’s details are a line until something is selected, then have their height, under a list that keeps most of the tab",
                  before.count == 2 && before[1] < 60 && after.count == 2 && after[1] >= 130 && after[1] < after[0] && again.count == 2 && again[1] >= 130
                      && anew.count == 2 && anew[1] >= 130 && anew[1] < anew[0] / 2, "\(before) → \(after) → \(again); \(anew)")
            window.contentView = nil
            window.close()
        }
    }

    // MARK: Structure

    /// New Event…'s moments start from the server's clock, in the session's time zone, whatever time it is on this Mac.
    private static func checkMySQLEventClock(app: AppModel, controller: MySQLWindowController) async {
        await withMadeUpMySQL("Self-Test Clock", app: app, controller: controller) { server, connection in
            @MainActor func answer(_ zone: String) {
                server.respond { sql in
                    sql.hasPrefix("SELECT NOW()") ? MadeUpMySQLServer.rows(["now", "zone", "system"], [["2026-12-02 23:44:25", zone, "UTC"]]) : []
                }
            }
            answer("SYSTEM")
            let event = MySQLNewEventForm(database: "shop")
            let before = event.starts + event.moment
            await event.readClock(on: connection)
            check("mysql structure: New Event starts at the server’s next full hour, not this Mac’s, and says which time zone that’s in and what time it is there",
                  before.isEmpty && event.starts == "2026-12-03 00:00:00" && event.moment == "2026-12-03 00:00:00"
                      && event.clock?.sentence() == "Read in the session’s time zone, SYSTEM (the server’s own, UTC), where it’s 2026-12-02 23:44 now.",
                  "\(event.starts) · \(event.moment) · \(event.clock?.sentence() ?? "no clock")")
            answer("Europe/Paris")
            let typed = MySQLNewEventForm(database: "shop")
            typed.starts = "2027-01-01 03:00:00"
            await typed.readClock(on: connection)
            server.respond { _ in MadeUpMySQLServer.refused("Not now", number: 1105) }
            let unread = MySQLNewEventForm(database: "shop")
            await unread.readClock(on: connection)
            check("mysql structure: …keeps what was typed before the server answered, and says why its clock couldn’t be read",
                  typed.starts == "2027-01-01 03:00:00" && typed.moment == "2026-12-03 00:00:00" && typed.clock?.sentence().contains("zone, Europe/Paris, where") == true
                      && unread.starts.isEmpty && unread.clockProblem?.contains("Not now") == true,
                  "\(typed.starts) · \(typed.clock?.sentence() ?? "no clock") · \(unread.clockProblem ?? "no problem")")
        }
    }
}

/// A connector whose every test fails with a message.
private nonisolated struct SelfTestRefusingConnector: RelationalConnecting {
    let message: String

    func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        throw DatabaseError.connection(message: message)
    }

    func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        throw DatabaseError.connection(message: message)
    }
}
#endif
