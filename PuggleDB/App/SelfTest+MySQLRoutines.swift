#if DEBUG
import AppKit
import PuggleDBKit

/// The Structure area’s self-test checks of MySQL’s procedure, function and trigger sheets, part of the structure
/// area’s (`checkMySQLStructureOffline`, `checkMySQLStructure`): offline, their forms, what an edit would run and the
/// menus; live, each made, edited, refused and dropped in a scratch database, and what an ordinary account is told
/// (1419) on a server whose binary log is on. Check names start "mysql structure: ". Nothing is granted to any account.
extension SelfTest {
    /// The SQL a sheet shows.
    private static func shownSQL(_ form: MySQLRoutineForm) -> String { form.sql(problem: form.problem, edit: form.edit) }
    private static func shownSQL(_ form: MySQLTriggerForm) -> String { form.sql(problem: form.problem, edit: form.edit) }

    // MARK: Offline

    /// The sheets’ forms, drafts and problems, edits as they’d run, and New Object ▸ and Edit… in the menus.
    static func checkMySQLRoutinesOffline() {
        let dialect = MySQLDialect(server: MySQLServerInfo(versionString: "8.4.13", currentUser: "admin@%"))
        let procedure = MySQLRoutineForm(.procedure, in: "pugshop", dialect: dialect)
        let blank = procedure.problem
        procedure.name = "puggledb_t_orders"
        procedure.addParameter()
        procedure.addParameter()
        procedure.parameters[0] = .init(mode: "OUT", name: "how_many", type: "bigint")
        procedure.parameters[1] = .init(mode: "IN", name: "since", type: "date")
        procedure.moveParameter(procedure.parameters[1].id, by: -1)
        procedure.comment = "Orders since a day. "
        procedure.dataAccess = "READS SQL DATA"
        procedure.securityType = "INVOKER"
        procedure.body = "BEGIN\n    SELECT COUNT(*) INTO how_many FROM orders WHERE ordered_at >= since;\nEND"
        let statement = procedure.draft.statement(server: dialect.server)
        check("mysql structure: New Procedure drafts its parameters in order with their directions, its characteristics and its body, for whoever runs it",
              blank == "Enter the procedure’s name." && procedure.problem == nil
                  && procedure.sql(problem: nil, edit: nil) == (dialect.changeLockSetup + [statement]).map { $0 + ";" }.joined(separator: "\n")
                  && statement.hasPrefix("CREATE DEFINER = CURRENT_USER PROCEDURE `pugshop`.`puggledb_t_orders`(IN `since` date, OUT `how_many` bigint)")
                  && statement.contains("COMMENT 'Orders since a day.'\nNOT DETERMINISTIC\nREADS SQL DATA\nSQL SECURITY INVOKER\nBEGIN") && statement.hasSuffix("END"),
              statement)
        let body = procedure.bodyModel
        body.script = "BEGIN\n    DECLARE n INT;\n    SET n = since;\nEND"
        let words = (body.script as NSString)
        let colored = body.editorSyntax.tokens(in: body.script).filter { $0.kind == .variable }.map { words.substring(with: $0.range) }
        check("mysql structure: the body’s editor writes into the form, and reads parameters and declared variables as variables, one statement whole",
              procedure.body == body.script && colored.contains("since") && colored.filter { $0 == "n" }.count == 2 && body.editorSyntax.statements(in: body.script).isEmpty,
              colored.joined(separator: ", "))
        body.script = "\nBEGIN\n    SELEC 1;\nEND"
        // The header is five lines, and the statement starts at BEGIN: line 7 of it is the body’s third.
        body.mark(RelationalStatementError(RelationalMessage(severity: .error, code: "42000", number: 1064, message: "… near '1;\nEND' at line 7")))
        let marked = body.editorProblemRange.map { (body.script as NSString).substring(with: $0) }
        body.mark(RelationalStatementError(RelationalMessage(severity: .error, code: "HY000", number: 1419, message: "You do not have the SUPER privilege")))
        check("mysql structure: a syntax error’s line is underlined in the body, and another error’s isn’t", marked == "    SELEC 1;" && body.editorProblemRange == nil,
              "\(marked ?? "nothing") after \(procedure.draft.header(server: dialect.server).filter(\.isNewline).count) lines")
        body.script = "BEGIN\n    DECLARE n INT;\n    SET n = since;\nEND"
        let completed = body.completions(cursor: (body.script as NSString).range(of: "since").location + 2).items.map(\.text)
        check("mysql structure: the body’s completions offer the form’s parameters", completed.contains("since"), completed.prefix(8).joined(separator: ", "))
        procedure.parameters[1].name = "SINCE"
        let twice = procedure.problem
        procedure.parameters[1].name = "how_many"
        procedure.body = "SELECT 1; SELECT 2"
        check("mysql structure: the sheet says what MySQL wouldn’t take: two parameters with one name, several statements without BEGIN and END",
              twice == "Two parameters are named “SINCE”." && procedure.problem == "MySQL takes one statement here: put several between BEGIN and END." && shownSQL(procedure).isEmpty,
              [twice, procedure.problem].compactMap { $0 }.joined(separator: " | "))

        let function = MySQLRoutineForm(.function, in: "pugshop", dialect: dialect)
        function.name = "puggledb_t_twice"
        function.addParameter()
        function.parameters[0] = .init(mode: "IN", name: "x", type: "int")
        function.returns = "bigint"
        function.body = "RETURN x * 2"
        function.rules = MySQLStoredProgramRules(restrictsCreators: true, hasSuper: true)
        let made = function.draft.statement(server: dialect.server)
        let quiet = function.advice
        function.dataAccess = "CONTAINS SQL"
        let advised = function.advice
        let allowed = function.problem
        function.body = "SELECT x"
        check("mysql structure: New Function drafts its parameters and what it returns, says it reads data unless told otherwise, and says what the binary log asks (1418) while the form can still change it",
              made.contains("FUNCTION `pugshop`.`puggledb_t_twice`(`x` int) RETURNS bigint\nNOT DETERMINISTIC\nREADS SQL DATA") && quiet == nil && allowed == nil
                  && advised?.contains("DETERMINISTIC, NO SQL or READS SQL DATA") == true && function.problem?.contains("RETURN") == true, made)

        checkMySQLTriggerForm(dialect)
        checkMySQLRoutineEdits(dialect)
        checkMySQLSpacedNames(dialect)
        checkMySQLRoutineMenus()
    }

    /// New Trigger’s form: a name that follows the moment until one is typed, and the table’s columns after NEW.
    private static func checkMySQLTriggerForm(_ dialect: MySQLDialect) {
        let orders = RelationalObjectRef(database: "pugshop", schema: "", name: "orders")
        let trigger = MySQLTriggerForm(on: orders, in: "pugshop", dialect: dialect)
        let first = trigger.name
        trigger.timing = "AFTER"
        trigger.event = "DELETE"
        let followed = trigger.name
        trigger.name = "puggledb_t_gone"
        trigger.event = "UPDATE"
        trigger.body = "SET @n = OLD.id"
        check("mysql structure: New Trigger names itself after its table and moment until a name is typed, and says what NEW and OLD are",
              first == "orders_before_insert" && followed == "orders_after_delete" && trigger.name == "puggledb_t_gone" && trigger.problem == nil
                  && trigger.draft.statement == "CREATE DEFINER = CURRENT_USER TRIGGER `pugshop`.`puggledb_t_gone` AFTER UPDATE ON `pugshop`.`orders` FOR EACH ROW\nSET @n = OLD.id"
                  && trigger.rowHelp.contains("NEW as it is now"), [first, followed, trigger.draft.statement].joined(separator: " | "))
        trigger.bodyModel.rowColumns = ["id", "customer_id", "updated_at"].enumerated().map { index, name in
            RelationalColumnInfo(name: name, position: index + 1, type: RelationalColumnType(name: "int", category: .integer))
        }
        trigger.bodyModel.script = "SET NEW.up = 1, @a = customer.up"
        let afterNew = trigger.bodyModel.completions(cursor: "SET NEW.up".utf16.count)
        let elsewhere = trigger.bodyModel.completions(cursor: trigger.bodyModel.script.utf16.count).items.map(\.text)
        check("mysql structure: in a trigger’s body, NEW. offers the table’s columns, and another name doesn’t",
              afterNew.items.map(\.text) == ["updated_at"] && afterNew.range == NSRange(location: 8, length: 2) && !elsewhere.contains("updated_at"),
              (afterNew.items.map(\.text) + elsewhere.prefix(3)).joined(separator: ", "))
        trigger.table = nil
        check("mysql structure: New Trigger asks for the table when none is selected", trigger.problem == "Choose the table the trigger is on." && shownSQL(trigger).isEmpty,
              trigger.problem ?? "no problem")
    }

    /// Edit…’s forms: an existing routine’s and trigger’s parts as the server has them, and what each change runs.
    private static func checkMySQLRoutineEdits(_ dialect: MySQLDialect) {
        func parameter(_ position: Int, _ mode: String, _ name: String, _ type: String) -> MySQLRoutineParameter {
            MySQLRoutineParameter(position: position, mode: mode, name: name, type: type)
        }
        func definition(_ kind: RelationalRoutine.Kind) -> MySQLRoutineDefinition {
            let parameters = [parameter(1, "IN", "a", "INT"), parameter(2, kind == .procedure ? "INOUT" : "IN", "b", "VARCHAR(20) CHARACTER SET latin1")]
            let draft = MySQLRoutineDraft(database: "pugshop", name: "puggledb_t_old", kind: kind, parameters: parameters, returns: kind == .procedure ? "" : "int",
                                          dataAccess: "READS SQL DATA", body: kind == .procedure ? "SELECT a" : "RETURN a",
                                          written: .init(text: "IN a INT, INOUT b VARCHAR(20) CHARACTER SET latin1", parameters: parameters))
            return MySQLRoutineDefinition(draft: draft, definer: "app@%", createStatement: "CREATE DEFINER=`app`@`%` \(kind == .procedure ? "PROCEDURE" : "FUNCTION") `puggledb_t_old`() SELECT a",
                                          grants: [])
        }
        let ordinary = MySQLStoredProgramRules(restrictsCreators: true, hasSuper: false)
        let procedure = MySQLRoutineForm(definition(.procedure), dialect: dialect, rules: ordinary)
        let opened = procedure.parameters.map { "\($0.mode) \($0.name) \($0.type)" }
        let untouched = !procedure.hasChanges && shownSQL(procedure) == "-- Nothing has changed."
        procedure.comment = "New words"
        let altered = procedure.edit
        procedure.body = "SELECT a + 1"
        let replaced = procedure.edit
        check("mysql structure: Edit Procedure opens with its parameters’ kinds and types, alters it for its comment alone, and otherwise drops it and makes it again with what’s dropped shown",
              opened == ["IN a INT", "INOUT b VARCHAR(20) CHARACTER SET latin1"] && untouched
                  && altered?.statements == ["ALTER PROCEDURE `pugshop`.`puggledb_t_old` COMMENT 'New words'"] && altered?.dropped == nil
                  && replaced?.statements.first == "DROP PROCEDURE `pugshop`.`puggledb_t_old`" && replaced?.statements.last?.hasPrefix("CREATE DEFINER = CURRENT_USER PROCEDURE") == true
                  && replaced?.dropped?.contains("CREATE DEFINER=`app`@`%` PROCEDURE") == true && replaced?.notes.contains { $0.contains("It was made for app@%") } == true
                  && replaced?.notes.contains { $0.contains("MySQL commits each statement as it runs") } == true && procedure.problem == nil,
              (opened + (altered?.statements ?? []) + (replaced?.statements ?? [])).joined(separator: " | "))
        let function = MySQLRoutineForm(definition(.function), dialect: dialect, rules: ordinary)
        function.comment = "New words"
        let commentOnly = function.problem
        function.body = "RETURN a + 1"
        let blocked = function.problem
        let trigger = MySQLTriggerDefinition(draft: MySQLTriggerDraft(table: RelationalObjectRef(database: "pugshop", schema: "", name: "orders"), name: "puggledb_t_t",
                                                                     order: .follows("first"), body: "SET NEW.id = 1"),
                                             createStatement: "CREATE DEFINER=`app`@`%` TRIGGER `puggledb_t_t` BEFORE INSERT ON `orders` FOR EACH ROW SET NEW.id = 1",
                                             others: [MySQLTriggerInfo(database: "pugshop", name: "last", table: "orders", timing: "BEFORE", event: "INSERT", order: 3),
                                                      MySQLTriggerInfo(database: "pugshop", name: "first", table: "orders", timing: "BEFORE", event: "INSERT", order: 1),
                                                      MySQLTriggerInfo(database: "pugshop", name: "other", table: "orders", timing: "AFTER", event: "INSERT", order: 1)])
        let triggerForm = MySQLTriggerForm(trigger, dialect: dialect, rules: ordinary)
        let places = triggerForm.orders.map(\.title)
        let unchanged = triggerForm.problem
        triggerForm.timing = "AFTER"
        let moved = (triggerForm.order, triggerForm.orders.map(\.title))
        triggerForm.timing = "BEFORE"
        triggerForm.body = "SET NEW.id = 2"
        check("mysql structure: an edit that would drop a function or trigger the account can’t make again (1419) says what that needs instead of running",
              commentOnly == nil && blocked?.contains("SUPER") == true && unchanged == nil && triggerForm.problem?.contains("SUPER") == true
                  && shownSQL(triggerForm).isEmpty, [blocked, triggerForm.problem].compactMap { $0 }.joined(separator: " | "))
        check("mysql structure: Edit Trigger keeps its place among the triggers of its moment, and offers another moment’s places when it moves",
              places == ["First, before first", "After first", "After last"] && moved.0 == nil && moved.1 == ["First, before other", "After other"]
                  && triggerForm.order == .follows("first") && triggerForm.edit?.statements.last?.contains("FOR EACH ROW FOLLOWS `first`\nSET NEW.id = 2") == true,
              places.joined(separator: ", "))
    }

    /// Edit…’s forms on a procedure and a trigger whose names, and a parameter’s, start with a space.
    private static func checkMySQLSpacedNames(_ dialect: MySQLDialect) {
        let parameters = [MySQLRoutineParameter(position: 1, mode: "IN", name: " a", type: "INT"), MySQLRoutineParameter(position: 2, mode: "IN", name: "a", type: "INT")]
        let draft = MySQLRoutineDraft(database: "pugshop", name: " puggledb_t_r", kind: .procedure, parameters: parameters, returns: "", dataAccess: "READS SQL DATA",
                                      body: "SELECT ` a`, a", written: .init(text: "IN ` a` INT, IN a INT", parameters: parameters))
        let procedure = MySQLRoutineForm(MySQLRoutineDefinition(draft: draft), dialect: dialect, rules: nil)
        let unchanged = !procedure.hasChanges && procedure.problem == nil
        procedure.comment = "New words"
        let altered = procedure.edit?.statements ?? []
        procedure.name = " puggledb_t_s "
        procedure.parameters[1].name = " b "
        let typed = procedure.draft
        let trigger = MySQLTriggerForm(MySQLTriggerDefinition(draft: MySQLTriggerDraft(table: RelationalObjectRef(database: "pugshop", schema: "", name: "orders"),
                                                                                      name: " puggledb_t_t", body: "SET NEW.id = 1")), dialect: dialect, rules: nil)
        let kept = !trigger.hasChanges
        trigger.name = " puggledb_t_u "
        check("mysql structure: Edit… leaves a procedure’s, a parameter’s and a trigger’s name that wasn’t edited as it is, white space and all, and trims those typed",
              unchanged && altered == ["ALTER PROCEDURE `pugshop`.` puggledb_t_r` COMMENT 'New words'"] && kept && typed.name == "puggledb_t_s"
                  && typed.parameters.map(\.name) == [" a", "b"] && trigger.draft.name == "puggledb_t_u",
              ((unchanged ? [] : ["changed"]) + altered + ["“\(typed.name)”"] + typed.parameters.map { "“\($0.name ?? "")”" } + [kept ? "kept" : "changed", "“\(trigger.draft.name)”"])
                  .joined(separator: " | "))
    }

    /// New Object ▸ offers what MySQL has, in its words, and Edit… shows in MySQL windows only.
    private static func checkMySQLRoutineMenus() {
        func items(in menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { item in [item] + (item.submenu.map { $0 === NSApp.servicesMenu ? [] : items(in: $0) } ?? []) }
        }
        let all = NSApp.mainMenu.map(items) ?? []
        let objects = all.filter { $0.action == #selector(RelationalWindowController.newObject(_:)) }
        let edit = all.first { $0.action == #selector(MySQLWindowController.editStoredProgram(_:)) }
        MenuBuilder.follow(.mySQL)
        let mine = objects.filter { !$0.isHidden }.map(\.title)
        let shown = edit?.isHidden == false && edit?.title == "Edit Routine or Trigger…"
        MenuBuilder.follow(.sqlServer)
        let theirs = objects.filter { !$0.isHidden }.map(\.title)
        let hidden = edit?.isHidden == true
        MenuBuilder.follow(.mongoDB)
        check("mysql structure: New Object ▸ offers an index, a procedure, a function and a trigger in a MySQL window, and everything SQL Server has in its own",
              mine == ["Index…", "Procedure…", "Function…", "Trigger…"] && theirs.count == RelationalWindowController.newObjectKinds.count && theirs.contains("Stored Procedure…"),
              mine.joined(separator: ", ") + " / " + theirs.joined(separator: ", "))
        check("mysql structure: Edit… is a MySQL window’s command, in the Table menu", shown && hidden)
    }

    // MARK: Live

    /// Each sheet against a real server, in the area’s scratch database: made, read back, edited, refused and dropped.
    static func checkMySQLRoutines(app: AppModel, controller: MySQLWindowController, connection: RelationalOpenConnection, database: String,
                                   session: any RelationalSession) async {
        guard let dialect = connection.dialect as? MySQLDialect else {
            check("mysql structure: the procedure, function and trigger sheets’ checks run to the end", false, "no MySQL dialect")
            return
        }
        let reader = MySQLCatalogReader(server: dialect.server)
        let items = RelationalObjectRef(database: database, schema: "", name: "puggledb_t_items")
        do {
            _ = try await session.execute("CREATE TABLE puggledb_t_items (id INT PRIMARY KEY, name VARCHAR(20) NOT NULL DEFAULT '', steps VARCHAR(40) NOT NULL DEFAULT '')", in: database)
            let rules = try await MySQLStoredProgramRules.read(session: session)
            await connection.loadExplorerRoots()
            controller.workspace.treeSelection = .node(connection.id, controller.databaseNode(named: database, in: connection))
            try await checkMySQLProcedureSheet(controller, connection, database: database, session: session, reader: reader)
            try await checkMySQLFunctionSheet(controller, connection, database: database, session: session, reader: reader, rules: rules)
            try await checkMySQLTriggerSheet(controller, connection, table: items, session: session, reader: reader)
            await checkMySQLNewIndex(controller, connection, table: items, session: session)
            await checkMySQLOrdinaryAccountSheets(app: app, controller: controller, like: connection, table: items, administrator: session)
            try await checkMySQLRoutineDrops(controller, connection, database: database, session: session, dialect: dialect, reader: reader)
        } catch {
            check("mysql structure: the procedure, function and trigger sheets’ checks run to the end", false, OpenConnection.message(error))
        }
        RelationalFormFlow.shown?.close()
        controller.workspace.treeSelection = .connection(connection.id)
    }

    /// The sheet that opens: its flow and its form, once it’s there (nil when another, or none, opens).
    private static func openedSheet<Form: AnyObject>(_ type: Form.Type, _ open: () -> Void) async -> (flow: RelationalFormFlow, form: Form)? {
        RelationalFormFlow.shown?.close()
        open()
        _ = await waitFor(15) { RelationalFormFlow.shown?.form is Form }
        guard let flow = RelationalFormFlow.shown, let form = flow.form as? Form else { return nil }
        return (flow, form)
    }

    /// A New Object ▸ item, as the menu bar and the explorer’s menus have it.
    private static func newObjectItem(_ kind: String) -> NSMenuItem {
        let item = NSMenuItem(title: kind, action: #selector(RelationalWindowController.newObject(_:)), keyEquivalent: "")
        item.representedObject = kind
        return item
    }

    /// An object’s node under one of a database’s folders ("storedProcedures", "functions"), read from the server.
    private static func mySQLNode(_ title: String, in folder: String, of database: String, _ connection: RelationalOpenConnection) async -> RelationalExplorerNode? {
        guard let databases = (connection.explorerRoots ?? []).first(where: { $0.kind == "databases" }),
              let databaseNode = await mySQLChildren(of: databases, in: connection).first(where: { $0.database == database }),
              let objects = await mySQLChildren(of: databaseNode, in: connection).first(where: { $0.kind == folder }) else { return nil }
        return await mySQLChildren(of: objects, in: connection).first { $0.title == title }
    }

    /// New Procedure… makes one, Edit Procedure… opens it as it is, alters it, drops and remakes it, and a mistake drops
    /// nothing.
    private static func checkMySQLProcedureSheet(_ controller: MySQLWindowController, _ connection: RelationalOpenConnection, database: String,
                                                 session: any RelationalSession, reader: MySQLCatalogReader) async throws {
        let routine = RelationalRoutine(database: database, schema: "", name: "puggledb_t_proc", routineID: "PROCEDURE", kind: .procedure)
        let offered = ["procedure", "function", "trigger"].allSatisfy { controller.validateMenuItem(newObjectItem($0)) }
            && !["sequence", "synonym", "type", "statistics", "schema"].contains { controller.validateMenuItem(newObjectItem($0)) }
        guard let (flow, form) = await openedSheet(MySQLRoutineForm.self, { controller.newObject(newObjectItem("procedure")) }) else {
            check("mysql structure: New Procedure… opens its sheet", false)
            return
        }
        form.name = "puggledb_t_proc"
        form.parameters = [.init(mode: "IN", name: "wanted", type: "int"), .init(mode: "INOUT", name: "label", type: "varchar(20) character set latin1"),
                           .init(mode: "OUT", name: "how_many", type: "bigint")]
        form.dataAccess = "READS SQL DATA"
        form.comment = "it's counted"
        form.body = "BEGIN\n    SELECT COUNT(*) INTO how_many FROM puggledb_t_items WHERE id >= wanted;\nEND"
        let preview = shownSQL(form)
        // Every change's SQL starts with its wait for locks.
        let wait = MySQLDialect(server: nil).changeLockSetup.map { $0 + ";\n" }.joined()
        let created = await flow.runNow()
        let made = try await reader.routineInfo(routine, session: session)
        check("mysql structure: New Procedure… shows its CREATE, then makes the procedure with its parameters’ directions, for whoever runs it",
              offered && created && preview.hasPrefix(wait + "CREATE DEFINER = CURRENT_USER PROCEDURE") && made.parameters.map(\.mode) == ["IN", "INOUT", "OUT"]
                  && made.parameters[1].type == "varchar(20)" && made.dataAccess == "READS SQL DATA" && made.routine.comment == "it's counted"
                  && made.definer == connection.mySQLServerInfo?.currentUser && RelationalFormFlow.shown == nil,
              flow.running?.problem ?? "\(made)")

        // Edit…, from the explorer’s selection.
        guard let node = await mySQLNode("puggledb_t_proc", in: "storedProcedures", of: database, connection) else {
            check("mysql structure: the new procedure is in the explorer", false)
            return
        }
        controller.explorer.select([.node(connection.id, node)])
        let editItem = NSMenuItem(title: "Edit Routine or Trigger…", action: #selector(MySQLWindowController.editStoredProgram(_:)), keyEquivalent: "")
        let enabled = controller.validateMenuItem(editItem)
        let menu = mySQLMenuTitles(controller, connection, node)
        guard let (editing, edited) = await openedSheet(MySQLRoutineForm.self, { controller.editStoredProgram(nil) }) else {
            check("mysql structure: Edit Procedure… opens the selected procedure", false)
            return
        }
        check("mysql structure: Edit Procedure… opens the selected procedure as the server has it: its parameters’ directions and whole types, and nothing changed yet",
              enabled && editItem.title == "Edit Procedure…" && menu.contains("Edit Procedure…") && edited.parameters.map(\.mode) == ["IN", "INOUT", "OUT"]
                  && edited.parameters[1].type.lowercased().contains("character set latin1") && !edited.hasChanges && edited.problem == nil && edited.body.hasPrefix("BEGIN"),
              edited.parameters.map { "\($0.mode) \($0.name) \($0.type)" }.joined(separator: ", "))
        edited.comment = "counted again"
        editing.showReview()
        let alter = editing.review?.change.statements ?? []
        let altered = await editing.review?.run() ?? false
        let afterAlter = try await reader.routineInfo(routine, session: session)
        check("mysql structure: a comment alone alters the procedure in place", alter == ["ALTER PROCEDURE `\(database)`.`puggledb_t_proc` COMMENT 'counted again'"] && altered
              && afterAlter.routine.comment == "counted again" && afterAlter.created == made.created, alter.joined(separator: "; "))

        guard let (remaking, remade) = await openedSheet(MySQLRoutineForm.self, { controller.editOwnObject(.routine(routine), on: connection) }) else {
            check("mysql structure: Edit Procedure… opens again", false)
            return
        }
        remade.body = "BEGIN\n    SELEC 1;\nEND"
        remaking.showReview()
        let refused = await remaking.review?.run() ?? true
        let problem = remaking.review?.problem ?? ""
        let kept = try await reader.routineDefinition(routine, session: session)
        check("mysql structure: a mistake in the new definition is found before anything is dropped, and said", !refused && problem.hasPrefix("Nothing was dropped or changed.")
              && problem.contains("syntax") && kept.draft.body.contains("COUNT(*)"), problem)
        remaking.review = nil
        remade.body = "BEGIN\n    SELECT COUNT(*) + 1 INTO how_many FROM puggledb_t_items WHERE id >= wanted;\nEND"
        remade.parameters.removeAll { $0.name == "label" }
        remaking.showReview()
        let review = remaking.review
        let statements = review?.change.statements ?? []
        let dropped = remade.edit?.dropped ?? ""
        let done = await review?.run() ?? false
        let after = try await reader.routineDefinition(routine, session: session)
        check("mysql structure: another edit drops the procedure and makes it again, the review showing both statements, exactly what’s dropped and that MySQL commits",
              statements.count == 2 && statements.first == "DROP PROCEDURE `\(database)`.`puggledb_t_proc`" && statements.last?.contains("COUNT(*) + 1") == true
                  && dropped.contains("PROCEDURE `puggledb_t_proc`") && dropped.contains("COUNT(*) INTO") && review?.isDestructive == true
                  && review?.notes.contains { $0.contains("commits each statement") } == true && done && after.draft.parameters.map(\.name) == ["wanted", "how_many"],
              (review?.problem ?? "") + statements.joined(separator: "; "))

        // Modify in Console: MySQL can’t alter a body, so its DROP and CREATE.
        controller.explorer.select([.node(connection.id, node)])
        controller.modifyInConsole(nil)
        let opened = await waitFor(10) { controller.workspace.tabs.contains { $0.console?.script.contains("puggledb_t_proc") == true } }
        let script = controller.workspace.tabs.compactMap(\.console).last?.script ?? ""
        check("mysql structure: Modify in Console opens a procedure’s DROP and CREATE", opened && script.hasPrefix("DROP PROCEDURE IF EXISTS") && script.contains("CREATE PROCEDURE"), script)
        controller.workspace.closeTabs { $0.database == database }
    }

    /// New Function… and Edit Function…, a new name among it, and the binary log’s rule for functions.
    private static func checkMySQLFunctionSheet(_ controller: MySQLWindowController, _ connection: RelationalOpenConnection, database: String,
                                                session: any RelationalSession, reader: MySQLCatalogReader, rules: MySQLStoredProgramRules) async throws {
        controller.workspace.treeSelection = .node(connection.id, controller.databaseNode(named: database, in: connection))
        guard let (flow, form) = await openedSheet(MySQLRoutineForm.self, { controller.newObject(newObjectItem("function")) }) else {
            check("mysql structure: New Function… opens its sheet", false)
            return
        }
        form.name = "puggledb_t_twice"
        form.parameters = [.init(mode: "IN", name: "x", type: "int")]
        form.returns = "bigint"
        form.isDeterministic = true
        form.dataAccess = "NO SQL"
        form.body = "RETURN x * 2"
        let created = await flow.runNow()
        let value = await mySQLValue("SELECT `\(database)`.puggledb_t_twice(21)", session: session)
        check("mysql structure: New Function… makes a function that can be called", created && value == "42", flow.running?.problem ?? value ?? "no value")

        guard let node = await mySQLNode("puggledb_t_twice", in: "functions", of: database, connection) else {
            check("mysql structure: the new function is in the explorer", false)
            return
        }
        check("mysql structure: a function’s menu has Edit Function…", mySQLMenuTitles(controller, connection, node).contains("Edit Function…"))
        guard let (editing, edited) = await openedSheet(MySQLRoutineForm.self, { controller.editStoredProgram(nil) }) else {
            check("mysql structure: Edit Function… opens its sheet", false)
            return
        }
        let opened = (edited.returns, edited.isDeterministic, edited.dataAccess, edited.parameters.map(\.name))
        edited.isDeterministic = false
        edited.dataAccess = "MODIFIES SQL DATA"
        edited.body = "RETURN x * 3"
        let unsafe = edited.problem
        edited.dataAccess = "READS SQL DATA"
        edited.name = "puggledb_t_thrice"
        editing.showReview()
        let statements = editing.review?.change.statements ?? []
        let renamed = await editing.review?.run() ?? false
        let tripled = await mySQLValue("SELECT `\(database)`.puggledb_t_thrice(21)", session: session)
        let left = await mySQLValue("SELECT COUNT(*) FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = '\(database)' AND ROUTINE_NAME = 'puggledb_t_twice'", session: session)
        check("mysql structure: Edit Function… opens it as it is, says what the binary log asks of a function (1418) where it does, and a new name makes the new one before the old one goes",
              mySQLTypeText(opened.0) == "bigint" && opened.1 && opened.2 == "NO SQL" && opened.3 == ["x"] && (unsafe?.contains("DETERMINISTIC, NO SQL or READS SQL DATA") == true) == rules.restrictsCreators
                  && statements.first?.hasPrefix("CREATE DEFINER = CURRENT_USER FUNCTION") == true && statements.last == "DROP FUNCTION `\(database)`.`puggledb_t_twice`"
                  && renamed && tripled == "63" && left == "0", (editing.review?.problem ?? "") + " \(opened) " + (unsafe ?? "no advice") + " " + statements.joined(separator: "; "))
    }

    /// New Trigger… with a place among the others, from the table’s menu and its structure tab, and Edit Trigger… keeping
    /// the place and putting the old one back when MySQL refuses the new one.
    private static func checkMySQLTriggerSheet(_ controller: MySQLWindowController, _ connection: RelationalOpenConnection, table: RelationalObjectRef,
                                               session: any RelationalSession, reader: MySQLCatalogReader) async throws {
        let database = table.database
        guard let tableNode = await mySQLNode(table.name, in: "tables", of: database, connection) else {
            check("mysql structure: the scratch table is in the explorer", false)
            return
        }
        let menu = mySQLMenuTitles(controller, connection, tableNode)
        guard let (flow, form) = await openedSheet(MySQLTriggerForm.self, { controller.newObject(newObjectItem("trigger")) }) else {
            check("mysql structure: New Trigger… opens its sheet", false)
            return
        }
        let offered = await waitFor(10) { !form.tables.isEmpty && !form.bodyModel.rowColumns.isEmpty }
        let preset = (form.table, form.name)
        form.name = "puggledb_t_second"
        form.body = "SET NEW.steps = CONCAT(NEW.steps, 'second ')"
        let created = await flow.runNow()
        check("mysql structure: New Trigger… in a table’s menu starts on that table, named after it, and makes the trigger",
              menu.contains("New Trigger…") && offered && preset.0 == table && preset.1 == "\(table.name)_before_insert" && created, flow.running?.problem ?? "\(preset)")

        // From the structure tab’s Triggers section, before the first one.
        let structure = controller.workspace.openStructure(table, in: connection)
        structure.load()
        _ = await waitFor(15) { structure.details != nil }
        guard let (nextFlow, next) = await openedSheet(MySQLTriggerForm.self, { structure.newTrigger() }) else {
            check("mysql structure: New Trigger in a table’s structure opens the sheet", false)
            return
        }
        _ = await waitFor(10) { !next.orders.isEmpty }
        let places = next.orders.map(\.title)
        next.name = "puggledb_t_first"
        next.order = .precedes("puggledb_t_second")
        next.body = "SET NEW.steps = CONCAT(NEW.steps, 'first ')"
        let ordered = await nextFlow.runNow()
        let listed = await waitFor(15) { structure.details?.triggers.map(\.name) == ["puggledb_t_first", "puggledb_t_second"] }
        _ = try await session.execute("INSERT INTO puggledb_t_items (id) VALUES (1)", in: database)
        let steps = await mySQLValue("SELECT steps FROM `\(database)`.puggledb_t_items WHERE id = 1", session: session)
        check("mysql structure: a table’s structure opens the same sheet, which places the trigger before another, and lists it once made",
              places == ["First, before puggledb_t_second", "After puggledb_t_second"] && ordered && listed && steps == "first second " && structure.makesTriggersInSheet
                  && structure.editsTrigger("puggledb_t_first"), (nextFlow.running?.problem ?? "") + places.joined(separator: ", ") + " " + (steps ?? ""))

        guard let (editing, edited) = await openedSheet(MySQLTriggerForm.self, { structure.editTrigger("puggledb_t_first") }) else {
            check("mysql structure: Edit Trigger… opens its sheet", false)
            return
        }
        let place = edited.order
        edited.body = "SET NEW.nothing = 1"
        editing.showReview()
        let refused = await editing.review?.run() ?? true
        let problem = editing.review?.problem ?? ""
        let kept = try await reader.triggers(in: database, table: table.name, session: session)
        check("mysql structure: a trigger MySQL refuses once the old one is dropped is put back in its place, and the review says so",
              // MariaDB refuses the new trigger before the old one is dropped.
              place == .precedes("puggledb_t_second") && !refused
                  && (runsMariaDB ? problem.contains("Nothing was dropped or changed") : problem.contains("put the old one back") && problem.contains("nothing"))
                  && kept.map(\.name) == ["puggledb_t_first", "puggledb_t_second"] && kept.first?.body.contains("first") == true, problem)
        editing.review = nil
        edited.body = "BEGIN\n    SET NEW.steps = CONCAT(NEW.steps, 'one ');\nEND"
        editing.showReview()
        let notes = editing.review?.notes ?? []
        let done = await editing.review?.run() ?? false
        _ = try await session.execute("INSERT INTO puggledb_t_items (id) VALUES (2)", in: database)
        let again = await mySQLValue("SELECT steps FROM `\(database)`.puggledb_t_items WHERE id = 2", session: session)
        check("mysql structure: Edit Trigger… keeps the trigger’s place, saying rows that change meanwhile don’t fire it",
              done && again == "one second " && notes.contains { $0.contains("don’t fire it") }, (editing.review?.problem ?? "") + (again ?? ""))
        controller.workspace.closeTabs { $0.database == database }

        // And from the explorer.
        var titles: [String] = []
        var fromExplorer: MySQLTriggerForm?
        if let folder = await mySQLChildren(of: tableNode, in: connection).first(where: { $0.kind == "triggers" }),
           let node = await mySQLChildren(of: folder, in: connection).first(where: { $0.title == "puggledb_t_first" }) {
            titles = mySQLMenuTitles(controller, connection, node)
            fromExplorer = await openedSheet(MySQLTriggerForm.self) { controller.editStoredProgram(nil) }?.form
        }
        check("mysql structure: a trigger’s menu has Edit Trigger…, which opens it as it is now",
              titles.contains("Edit Trigger…") && fromExplorer?.name == "puggledb_t_first" && fromExplorer?.body.contains("'one '") == true, titles.joined(separator: ", "))
        RelationalFormFlow.shown?.close()
    }

    /// New Object ▸ Index… on the selected table, whose schema MySQL leaves empty.
    private static func checkMySQLNewIndex(_ controller: MySQLWindowController, _ connection: RelationalOpenConnection, table: RelationalObjectRef,
                                           session: any RelationalSession) async {
        guard let node = await mySQLNode(table.name, in: "tables", of: table.database, connection) else {
            check("mysql structure: New Object ▸ Index… makes an index on the selected table", false, "the table isn’t listed")
            return
        }
        controller.explorer.select([.node(connection.id, node)])
        let enabled = controller.validateMenuItem(newObjectItem("index"))
        guard let (flow, form) = await openedSheet(RelationalIndexForm.self, { controller.newObject(newObjectItem("index")) }) else {
            check("mysql structure: New Object ▸ Index… makes an index on the selected table", false, "enabled: \(enabled)")
            return
        }
        form.name = "puggledb_t_index"
        form.keys = [RelationalIndexKey(column: "name")]
        let made = await flow.runNow()
        let count = await mySQLValue("SELECT COUNT(*) FROM information_schema.STATISTICS WHERE TABLE_SCHEMA = '\(table.database)' AND INDEX_NAME = 'puggledb_t_index'",
                                     session: session)
        check("mysql structure: New Object ▸ Index… makes an index on the selected table", enabled && made && count == "1", flow.running?.problem ?? "enabled: \(enabled)")
    }

    /// Drops one of each, as the explorer does.
    private static func checkMySQLRoutineDrops(_ controller: MySQLWindowController, _ connection: RelationalOpenConnection, database: String, session: any RelationalSession,
                                               dialect: MySQLDialect, reader: MySQLCatalogReader) async throws {
        guard let runner = RelationalExplorerChangeRunner(connection) else {
            check("mysql structure: the procedure, the function and the trigger drop as the explorer drops them", false, "no connection")
            return
        }
        let procedure = RelationalRoutine(database: database, schema: "", name: "puggledb_t_proc", routineID: "PROCEDURE", kind: .procedure)
        let function = RelationalRoutine(database: database, schema: "", name: "puggledb_t_thrice", routineID: "FUNCTION", kind: .function)
        let table = RelationalObjectRef(database: database, schema: "", name: "puggledb_t_items")
        var statements: [String] = []
        for target: RelationalDefinitionTarget in [.routine(procedure), .routine(function), .trigger(table, "puggledb_t_first")] {
            statements += try await dialect.explorerDropPlan([target], options: RelationalExplorerDropOptions(), session: session).statements
        }
        try await runner.runChange(RelationalChange(dialectStatements: statements, mode: .eachOnItsOwn, database: database, dialect: dialect))
        let routines = try await reader.routineInfos(in: database, session: session)
        let triggers = try await reader.triggers(in: database, table: table.name, session: session).map(\.name)
        check("mysql structure: the procedure, the function and the trigger drop as the explorer drops them", routines.isEmpty && triggers == ["puggledb_t_second"],
              statements.joined(separator: "; "))
    }

    /// An ordinary account (`-DBMySQLLimitedUser`) on a server whose binary log is on: New Function and New Trigger are
    /// refused with the server’s 1419 and PuggleDB’s advice, a procedure is made, and Edit Trigger… on one the account
    /// may drop but not make says what that needs and drops nothing.
    private static func checkMySQLOrdinaryAccountSheets(app: AppModel, controller: MySQLWindowController, like connection: RelationalOpenConnection,
                                                        table: RelationalObjectRef, administrator: any RelationalSession) async {
        guard let user = DebugLaunchOptions.mySQLLimitedUser else { return }
        guard var profile = connection.mySQLProfile, let password = DebugLaunchOptions.rawArgument("DBMySQLPassword") else {
            check("mysql structure: ordinary account: \(user) connects beside the sample connection", false, "no settings to connect with")
            return
        }
        profile.id = MySQLProfile.ID(UUID())
        profile.name = "Pug Shop (\(user), structure)"
        profile.authentication = .password(user: user)
        profile.database = ""
        profile.isReadOnly = false
        let saved = SavedConnection(mySQL: profile)
        try? await app.library.save(saved, secrets: ConnectionSecrets(password: password))
        let workspace = controller.workspace
        let limited = workspace.connect(saved)
        let connected = await waitFor(60) { limited.session != nil && limited.databases != nil }
        if connected, let session = limited.session, let rules = try? await MySQLStoredProgramRules.read(session: session), rules.restrictsCreators {
            let database = table.database
            func advised(_ problem: String) -> Bool {
                problem.contains("SUPER") && problem.contains("log_bin_trust_function_creators = ON") && !problem.contains("Aurora")
            }
            var problems: [String] = []
            if let (flow, form) = await openedSheet(MySQLRoutineForm.self, { controller.makeOwnObject("function", in: database, table: nil, on: limited) }) {
                form.name = "puggledb_t_refused"
                form.dataAccess = "NO SQL"
                form.body = "RETURN 1"
                let made = await flow.runNow()
                problems.append(made ? "made" : flow.running?.problem ?? "")
            }
            if let (flow, form) = await openedSheet(MySQLTriggerForm.self, { controller.makeOwnObject("trigger", in: database, table: table, on: limited) }) {
                form.name = "puggledb_t_refused"
                form.body = "SET NEW.id = NEW.id"
                let made = await flow.runNow()
                problems.append(made ? "made" : flow.running?.problem ?? "")
            }
            check("mysql structure: ordinary account: New Function and New Trigger are refused with the server’s 1419 and what it needs", problems.count == 2 && problems.allSatisfy(advised),
                  problems.joined(separator: " | "))
            var procedure = false
            if let (flow, form) = await openedSheet(MySQLRoutineForm.self, { controller.makeOwnObject("procedure", in: database, table: nil, on: limited) }) {
                form.name = "puggledb_t_limited"
                form.body = "SELECT 1"
                procedure = await flow.runNow()
            }
            var blocked = ""
            if let (_, form) = await openedSheet(MySQLTriggerForm.self, { controller.editOwnObject(.trigger(table, "puggledb_t_second"), on: limited) }) {
                form.body = "SET NEW.steps = ''"
                blocked = form.problem ?? ""
            }
            let triggers = (try? await MySQLCatalogReader(server: limited.mySQLServerInfo).triggers(in: database, table: table.name, session: administrator).map(\.name)) ?? []
            check("mysql structure: ordinary account: a procedure is made, and Edit Trigger on one it may drop but not make says what that needs and drops nothing",
                  procedure && advised(blocked) && triggers.contains("puggledb_t_second"), blocked)
            _ = try? await administrator.execute("DROP PROCEDURE IF EXISTS `\(database)`.`puggledb_t_limited`", in: "")
        } else if connected {
            print("SELFTEST NOTE ordinary account: the binary log is off or trusts function creators, so functions and triggers aren’t refused (1419)")
        } else {
            check("mysql structure: ordinary account: \(user) connects beside the sample connection", false, "\(limited.state)")
        }
        RelationalFormFlow.shown?.close()
        workspace.disconnect(limited.id)
        await app.library.delete([saved.id])
        workspace.treeSelection = .connection(connection.id)
    }
}
#endif
