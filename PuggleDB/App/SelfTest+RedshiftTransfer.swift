#if DEBUG
import AppKit
import os
import PuggleDBKit

/// The Transfer area's checks, against the made-up account (`SampleRedshift`): Redshift's choices for imports, copies,
/// dumps and Run SQL File…; the made-up account's COPY and UNLOAD, and what it says of them after; COPY from Amazon S3…
/// and UNLOAD to Amazon S3… in the Table menu and the explorer's menus; each sheet's statement (an IAM role, never a
/// key), its review, its run outside any transaction on a connection lent to it alone, and the tab with what it did,
/// with the rows a COPY couldn't load; and Run SQL File… in one transaction refusing a script with TRUNCATE before it
/// sends anything. Check names start "redshift transfer". The live checks (`checkRedshiftLiveTransfer`) run UNLOAD to
/// Amazon S3… and COPY from Amazon S3… against the local Redshift stand-in and its own Amazon S3; their names start
/// "redshift live transfer".
extension SelfTest {
    /// Checks the area in a Redshift window signed in to the made-up account (`SampleRedshift`), as part of
    /// `-DBSelfTestOnly redshift` (SelfTest+Redshift.swift). Check names start "redshift transfer".
    static func checkRedshiftTransfer(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        await checkRedshiftTransferChoices(open)
        checkRedshiftTransferAnswers()
        checkRedshiftTransferMenus()
        checkRedshiftTransferExplorer(controller, open: open)
        await checkRedshiftCopySheet(controller, open: open)
        await checkRedshiftUnloadSheet(controller, open: open)
        await checkRedshiftScriptInOneTransaction(controller, open: open)
    }

    // MARK: Live

    /// How long, in seconds, the live checks wait for any one statement, run or query before they give up on it.
    private static let redshiftLiveTransferLimit = 30.0

    /// Checks the area in a Redshift window signed in to the local Redshift stand-in, as part of `-DBSelfTestRedshift YES`
    /// when `-DBSelfTestRedshiftAreas` names "transfer" or isn't given (SelfTest+RedshiftLive.swift), against the
    /// stand-in's own Amazon S3, below a folder of the check's own: UNLOAD to Amazon S3… writes a table's rows with the
    /// role named by its ARN, COPY from Amazon S3… loads them back with the default IAM role, and a COPY of a value its
    /// column can't take stays on its sheet in Redshift's words, with a tab of the rows from STL_LOAD_ERRORS. Each wait on
    /// the stand-in has a limit, and the check's tables are dropped however it ends. Check names start "redshift live
    /// transfer".
    static func checkRedshiftLiveTransfer(_ run: RedshiftLiveRun) async {
        let aws = DebugLaunchOptions.redshiftStandInAWS
        guard let location = aws?.s3Location, !location.isEmpty, let role = aws?.copyRoleARN, !role.isEmpty else {
            check("redshift live transfer: the stand-in’s line gives its Amazon S3 location and the role that reads and writes it (aws.s3Location and aws.copyRoleARN)",
                  false)
            return
        }
        let controller = run.controller
        let session = run.session
        let limit = redshiftLiveTransferLimit
        let database = run.open.redshiftProfile?.effectiveDatabase ?? "dev"
        let dialect = run.open.dialect as? RedshiftDialect ?? RedshiftDialect()
        let number = Int.random(in: 1000...999_999)
        func table(_ what: String) -> RelationalObjectRef {
            RelationalObjectRef(database: database, schema: "public", name: "puggledb_t_live_\(what)_\(number)")
        }
        let source = table("unload"), target = table("copy"), text = table("text"), numbers = table("numbers")
        let tables = [source, target, text, numbers]
        let folder = location + (location.hasSuffix("/") ? "" : "/") + "transfer-live-\(number)/"
        let setUp = ["CREATE TABLE \(dialect.qualifiedName(source)) (id bigint, note varchar(256))",
                     "INSERT INTO \(dialect.qualifiedName(source)) VALUES (1, 'one'), (2, 'it''s'), (3, NULL)",
                     "CREATE TABLE \(dialect.qualifiedName(target)) (id bigint, note varchar(256))",
                     "CREATE TABLE \(dialect.qualifiedName(text)) (seq integer, id varchar(16), note varchar(256))",
                     "INSERT INTO \(dialect.qualifiedName(text)) VALUES (1, '1', 'one'), (2, 'abc', 'two'), (3, '3', 'three')",
                     "CREATE TABLE \(dialect.qualifiedName(numbers)) (id bigint, note varchar(256))"]
        // nil when the stand-in didn't answer in time; the error when a statement failed.
        let made = await redshiftOpsWithin(limit) { () async -> String? in
            do {
                for sql in setUp { _ = try await session.execute(sql, in: database) }
                return nil
            } catch {
                return "\(error)"
            }
        }
        guard case .some(.none) = made else {
            check("redshift live transfer: tables of the check’s own are made in the stand-in", false,
                  made.flatMap { $0 } ?? "no answer in \(Int(limit)) s")
            await dropRedshiftLiveTransferTables(tables, in: session, database: database, dialect: dialect)
            return
        }

        // UNLOAD to Amazon S3…, the role named by its ARN.
        RedshiftS3Sheets.unload(from: source, database: database, schema: "public", on: run.open, over: run.window)
        if let (flow, form) = await shownRedshiftForm(RedshiftUnloadForm.self) {
            form.destination = folder + "rows_"
            form.role = role
            flow.showReview()
            let ran = await runRedshiftLiveTransferReview(flow)
            let results = redshiftS3Results(controller).last
            check("redshift live transfer: UNLOAD to Amazon S3… writes a table’s rows to the stand-in’s S3 as CSV with a header, the role named by its ARN, and its tab says how many",
                  ran == true && results?.outcome == RedshiftS3Outcome(rows: 3) && results?.summary == "Amazon Redshift wrote 3 rows to \(folder)rows_.",
                  "\(ran == nil ? "no answer in \(Int(limit)) s" : flow.review?.problem ?? "") | \(results?.summary ?? "no tab")")
            closeRedshiftS3Results(controller)
            RelationalFormFlow.shown?.close()
        } else {
            check("redshift live transfer: UNLOAD to Amazon S3… opens its sheet", false)
        }

        // COPY from Amazon S3… loads them back with the default IAM role.
        RedshiftS3Sheets.copy(into: target, database: database, schema: "public", on: run.open, over: run.window)
        if let (flow, form) = await shownRedshiftForm(RedshiftCopyForm.self) {
            form.source = folder + "rows_"
            form.skipsHeader = true
            form.emptyAsNull = true
            flow.showReview()
            let ran = await runRedshiftLiveTransferReview(flow)
            let results = redshiftS3Results(controller).last
            let rows = await redshiftLiveTransferRows("SELECT id, note FROM \(dialect.qualifiedName(target)) ORDER BY id", in: session, database: database)
            check("redshift live transfer: COPY from Amazon S3… loads the files back with the default IAM role, every value as it was, and its tab says how many",
                  ran == true && results?.outcome == RedshiftS3Outcome(rows: 3) && results?.summary == "Amazon Redshift loaded 3 rows into public.\(target.name)."
                      && rows == [["1", "one"], ["2", "it's"], ["3", nil]],
                  "\(ran == nil ? "no answer in \(Int(limit)) s" : flow.review?.problem ?? "") | \(results?.summary ?? "no tab") | \(String(describing: rows))")
            closeRedshiftS3Results(controller)
            RelationalFormFlow.shown?.close()
        } else {
            check("redshift live transfer: COPY from Amazon S3… opens its sheet", false)
        }

        // A query's rows in order, one of which a bigint column can't take; its COPY fails on it.
        RedshiftS3Sheets.unload(from: nil, database: database, schema: "public", on: run.open, over: run.window)
        if let (flow, form) = await shownRedshiftForm(RedshiftUnloadForm.self) {
            form.source = .query
            form.query = "SELECT id, note FROM \(dialect.qualifiedName(text)) ORDER BY seq"
            form.destination = folder + "bad_"
            form.header = false
            form.inOrder = true
            flow.showReview()
            _ = await runRedshiftLiveTransferReview(flow)
            closeRedshiftS3Results(controller)
            RelationalFormFlow.shown?.close()
        }
        RedshiftS3Sheets.copy(into: numbers, database: database, schema: "public", on: run.open, over: run.window)
        if let (flow, form) = await shownRedshiftForm(RedshiftCopyForm.self) {
            form.source = folder + "bad_"
            flow.showReview()
            let ran = await runRedshiftLiveTransferReview(flow)
            let problem = flow.review?.problem ?? ""
            let results = redshiftS3Results(controller).last
            let error = results?.outcome.loadErrors.first
            let count = await redshiftLiveTransferRows("SELECT COUNT(*) FROM \(dialect.qualifiedName(numbers))", in: session, database: database)
            check("redshift live transfer: a COPY of a value its column can’t take loads nothing, stays on its sheet in Redshift’s words, and its tab lists the value from STL_LOAD_ERRORS: file, line, column, type, code and the value",
                  ran == false && problem.hasPrefix("Load into table '\(numbers.name)' failed.") && problem.hasSuffix("listed in the tab “COPY into \(numbers.name)”.")
                      && results?.outcome.loadErrors.count == 1 && error?.file == folder + "bad_000" && error?.line == 2 && error?.column == "id"
                      && error?.type == "int8" && error?.code == 1207 && error?.rawValue == "abc"
                      && results?.summary == "Amazon Redshift loaded nothing into public.\(numbers.name): the rows it couldn’t load are below." && count == [["0"]],
                  "\(ran == nil ? "no answer in \(Int(limit)) s" : problem) | \(String(describing: error)) | \(results?.summary ?? "no tab") | \(String(describing: count))")
            closeRedshiftS3Results(controller)
            RelationalFormFlow.shown?.close()
        } else {
            check("redshift live transfer: COPY from Amazon S3… opens its sheet again", false)
        }
        await dropRedshiftLiveTransferTables(tables, in: session, database: database, dialect: dialect)
    }

    /// Runs the review a COPY or UNLOAD sheet shows, as its Run button does: whether it ran, or nil when it hadn't
    /// finished `redshiftLiveTransferLimit` seconds later (it goes on by itself).
    private static func runRedshiftLiveTransferReview(_ flow: RelationalFormFlow) async -> Bool? {
        guard let review = flow.review else { return false }
        return await redshiftOpsWithin(redshiftLiveTransferLimit) { await review.run() }
    }

    /// The rows a query gives; nil when it fails or hasn't answered `redshiftLiveTransferLimit` seconds later.
    private static func redshiftLiveTransferRows(_ sql: String, in session: any RedshiftSession, database: String) async -> [[String?]]? {
        await redshiftOpsWithin(redshiftLiveTransferLimit) { try? await session.query(sql, in: database).rows } ?? nil
    }

    /// Drops the live checks' tables, waiting at most `redshiftLiveTransferLimit` seconds for each.
    private static func dropRedshiftLiveTransferTables(_ tables: [RelationalObjectRef], in session: any RedshiftSession, database: String,
                                                       dialect: RedshiftDialect) async {
        for table in tables {
            let sql = "DROP TABLE IF EXISTS \(dialect.qualifiedName(table))"
            _ = await redshiftOpsWithin(redshiftLiveTransferLimit) { _ = try? await session.execute(sql, in: database) }
        }
    }

    private static let redshiftOrders = RelationalObjectRef(database: "dev", schema: "public", name: "orders")

    // MARK: Choices

    private static func checkRedshiftTransferChoices(_ open: RelationalOpenConnection) async {
        let choices = RelationalTransferChoices.choices(for: .redshift)
        let note = await choices.importSupport?.bulkLoadNote(on: open) ?? ""
        check("redshift transfer: imports, copies and dumps offer Redshift’s types and public for a new table, call identity IDENTITY, and say how rows go in, what can’t run in one transaction (a file with it is refused) and that copies renumber IDENTITY",
              choices.columnTypes.contains("super") && choices.columnTypes.contains("varbyte") && choices.defaultSchema == "public"
                  && choices.identityName == "IDENTITY" && note.contains("INSERT statements of up to 4 MB") && note.contains("COPY from Amazon S3…")
                  && choices.transactionNote?.contains("VACUUM") == true && choices.transactionNote?.contains("TRUNCATE commits") == true
                  && choices.transactionNote?.hasSuffix("so a file with any of them, or with a BEGIN or COMMIT of its own, is refused before anything runs.") == true
                  && choices.copyNote?.contains("IDENTITY columns itself") == true,
              "\(choices.columnTypes) | \(note)")
        let redshiftChecking = open.dialect.map { RelationalImportState.checkingWords(dialect: $0) } ?? "no session"
        let redshiftWords = RelationalImportState.sendingWords(rowsStayBecause: nil, checking: redshiftChecking)
        let otherWords = RelationalImportState.sendingWords(rowsStayBecause: nil, checking: RelationalImportState.checkingWords(dialect: SnowflakeDialect()))
        check("redshift transfer: the Import sheet says a Redshift import checks only NOT NULL and the column types, since Redshift doesn’t enforce its keys and has no triggers; other kinds keep their words",
              redshiftWords.hasPrefix("Either way it runs in one transaction, checking only NOT NULL and the column types; ") && !redshiftWords.contains("trigger")
                  && otherWords.hasPrefix("Either way it runs in one transaction, checking constraints and firing triggers; ")
                  && otherWords == RelationalImportState.sendingWords(rowsStayBecause: nil),
              redshiftWords + " | " + otherWords)
    }

    // MARK: The made-up account's COPY and UNLOAD

    /// COPY and UNLOAD as the made-up account answers them, and what it says of them after, for the session that ran them.
    private static func checkRedshiftTransferAnswers() {
        var state = SampleRedshiftSessionState(database: "dev", user: SampleRedshift.user, deployment: .provisioned, processID: 1_073_911_101)
        func answer(_ sql: String) -> [RelationalEvent] { SampleRedshiftData.answer(to: sql, state: &state) }
        func rows(_ events: [RelationalEvent]) -> [RelationalRow] {
            events.flatMap { event -> [RelationalRow] in
                if case .rows(let batch) = event { return batch.rows }
                return []
            }
        }
        func value(_ sql: String) -> String? { rows(answer(sql)).first?.first ?? nil }
        func failure(_ events: [RelationalEvent]) -> RelationalMessage? {
            for event in events {
                if case .message(let message) = event, message.severity == .error { return message }
            }
            return nil
        }
        func copy(from path: String, _ options: String...) -> String {
            (["COPY public.orders", "FROM '\(path)'", "IAM_ROLE default", "FORMAT AS CSV"] + options).joined(separator: "\n")
        }

        let loaded = answer(copy(from: "s3://pugshop-landing/orders/"))
        let count = value(RedshiftS3Runs.lastCopyCountSQL)
        let none = rows(answer(RedshiftS3Runs.stlLoadErrorsSQL))
        let failed = failure(answer(copy(from: "s3://pugshop-landing/bad/")))
        let afterFailure = value(RedshiftS3Runs.lastCopyCountSQL)
        let errors = rows(answer(RedshiftS3Runs.stlLoadErrorsSQL))
        let allowed = answer(copy(from: "s3://pugshop-landing/bad/", "MAXERROR 5"))
        let allowedCount = value(RedshiftS3Runs.lastCopyCountSQL)
        let allowedErrors = rows(answer(RedshiftS3Runs.stlLoadErrorsSQL))
        let checked = failure(answer(copy(from: "s3://pugshop-landing/orders/", "NOLOAD")))
        let checkedCount = value(RedshiftS3Runs.lastCopyCountSQL)
        let missing = failure(answer(copy(from: "s3://pugshop-landing/missing/")))
        check("redshift transfer sample: a COPY loads as many rows as its table has and pg_last_copy_count() says so; one from bad files fails in Redshift’s words, with its row in STL_LOAD_ERRORS for pg_last_copy_id(); MAXERROR leaves the row out and loads the rest; NOLOAD loads none",
              failure(loaded) == nil && count == "3" && none.isEmpty
                  && failed?.code == "XX000" && failed?.message == "Load into table 'orders' failed.  Check 'stl_load_errors' system table for details."
                  && afterFailure == "0" && errors.count == 1 && errors.first?[2] == "id" && errors.first?[3] == "int8" && errors.first?[5] == "1207"
                  && errors.first?[0] == "s3://pugshop-landing/bad/part-0001.csv"
                  && failure(allowed) == nil && allowedCount == "3" && allowedErrors.count == 1 && checked == nil && checkedCount == "0"
                  && missing?.message.contains("does not exist") == true,
              "\(count ?? "nil") \(failed?.message ?? "") \(errors) \(allowedCount ?? "nil") \(checkedCount ?? "nil")")

        let unload = (["UNLOAD ('SELECT * FROM public.orders WHERE status = ''open''')", "TO 's3://pugshop-exports/orders_'", "IAM_ROLE default"])
            .joined(separator: "\n")
        let unloaded = failure(answer(unload))
        let unloadCount = value(RedshiftS3Runs.lastUnloadCountSQL)
        let taken = "UNLOAD ('SELECT * FROM public.orders')\nTO 's3://pugshop-exports/taken/'\nIAM_ROLE default"
        let refused = failure(answer(taken))
        let overwritten = failure(answer(taken + "\nALLOWOVERWRITE"))
        _ = answer("RESET ALL")
        let kept = (value(RedshiftS3Runs.lastUnloadCountSQL), value(RedshiftS3Runs.lastCopyCountSQL))
        let missingTable = failure(answer("UNLOAD ('SELECT * FROM public.nowhere')\nTO 's3://pugshop-exports/x_'\nIAM_ROLE default"))
        check("redshift transfer sample: an UNLOAD writes the rows its query reads and pg_last_unload_count() says how many; a path with files already is refused without ALLOWOVERWRITE; RESET ALL leaves what the session remembers; a query that fails fails the UNLOAD",
              unloaded == nil && unloadCount == "2" && refused?.message.hasPrefix("Specified unload destination on S3 is not empty.") == true
                  && overwritten == nil && kept.0 == "3" && kept.1 == "0" && missingTable?.code == "42P01",
              "\(unloadCount ?? "nil") \(refused?.message ?? "") \(String(describing: kept)) \(missingTable?.code ?? "") \(missingTable?.message ?? "")")

        var serverless = SampleRedshiftSessionState(database: "dev", user: SampleRedshift.user, deployment: .serverless, processID: 1_073_911_102)
        let serverlessFailure = failure(SampleRedshiftData.answer(to: copy(from: "s3://pugshop-landing/bad/"), state: &serverless))
        let detail = rows(SampleRedshiftData.answer(to: RedshiftS3Runs.sysLoadErrorsSQL, state: &serverless))
        check("redshift transfer sample: on Serverless, a COPY that fails points to SYS_LOAD_ERROR_DETAIL, which lists its row",
              serverlessFailure?.message.contains("sys_load_error_detail") == true && detail.count == 1 && detail.first?.count == 7 && detail.first?[2] == "id",
              "\(serverlessFailure?.message ?? "") \(detail)")
    }

    // MARK: Menus and the explorer

    private static func checkRedshiftTransferMenus() {
        typealias R = RedshiftWindowController
        func items(in menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { item in [item] + (item.submenu.map { $0 === NSApp.servicesMenu ? [] : items(in: $0) } ?? []) }
        }
        MenuBuilder.follow(.mongoDB)
        MenuBuilder.follow(.redshift)
        let all = NSApp.mainMenu.map(items) ?? []
        let copy = all.first { $0.action == #selector(R.copyRedshiftFromS3(_:)) }
        let unload = all.first { $0.action == #selector(R.unloadRedshiftToS3(_:)) }
        let menu = NSApp.mainMenu?.items.first { $0.submenu?.items.contains { $0.action == #selector(R.copyRedshiftFromS3(_:)) } == true }?.title
        check("redshift transfer: the Table menu has COPY from Amazon S3… and UNLOAD to Amazon S3…",
              copy?.title == "COPY from Amazon S3…" && unload?.title == "UNLOAD to Amazon S3…" && copy?.isHidden == false && unload?.isHidden == false
                  && menu == "Table",
              "\(copy?.title ?? "none") \(unload?.title ?? "none") \(menu ?? "none")")
    }

    private static func checkRedshiftTransferExplorer(_ controller: RedshiftWindowController, open: RelationalOpenConnection) {
        typealias R = RedshiftWindowController
        func node(_ name: String, _ kind: RelationalObjectKind) -> RelationalExplorerNode {
            let ref = RelationalObjectRef(database: "dev", schema: "public", name: name)
            return RelationalExplorerNode(id: "transfer-check-" + name, kind: kind.rawValue, title: name, symbol: "tablecells", database: "dev", object: ref,
                                          target: .object(ref, kind))
        }
        let table = node("orders", .table), view = node("open_orders", .view)
        let tableMenu = RelationalExplorerMenu(window: controller), viewMenu = RelationalExplorerMenu(window: controller)
        controller.addRedshiftTransferItems(for: table, connection: open, to: tableMenu)
        controller.addRedshiftTransferItems(for: view, connection: open, to: viewMenu)

        controller.window?.makeFirstResponder(nil)
        let workspace = controller.workspace
        let before = (workspace.treeSelection, workspace.treeSelections)
        workspace.treeSelections = []
        workspace.treeSelection = .node(open.id, table)
        let tableTarget = controller.redshiftS3Target(unloading: false)
        let tableEnabled = [#selector(R.copyRedshiftFromS3(_:)), #selector(R.unloadRedshiftToS3(_:))].map { controller.canPerformRedshiftTransferCommand($0) }
        workspace.treeSelection = .node(open.id, view)
        let viewCopy = controller.redshiftS3Target(unloading: false)
        let viewUnload = controller.redshiftS3Target(unloading: true)
        (workspace.treeSelection, workspace.treeSelections) = before
        check("redshift transfer: the explorer offers COPY for a table and UNLOAD for a table or a view, and each starts from the one selected (COPY from a view starts from its schema)",
              tableMenu.contains(#selector(R.copyRedshiftFromS3(_:))) && tableMenu.contains(#selector(R.unloadRedshiftToS3(_:)))
                  && !viewMenu.contains(#selector(R.copyRedshiftFromS3(_:))) && viewMenu.contains(#selector(R.unloadRedshiftToS3(_:)))
                  && tableTarget?.table == redshiftOrders && tableEnabled == [true, true]
                  && viewCopy?.table == nil && viewCopy?.schema == "public" && viewUnload?.table?.name == "open_orders",
              "\(String(describing: tableTarget?.table)) \(tableEnabled) \(String(describing: viewCopy?.table)) \(String(describing: viewUnload?.table))")
        _ = controller.openRedshiftTransferNode(table, connection: open)
    }

    // MARK: COPY from Amazon S3

    /// The flow of the form sheet shown, once its form is of the type asked for.
    private static func shownRedshiftForm<Form: AnyObject>(_ type: Form.Type) async -> (RelationalFormFlow, Form)? {
        _ = await waitFor(10) { RelationalFormFlow.shown?.form is Form }
        guard let flow = RelationalFormFlow.shown, let form = flow.form as? Form else { return nil }
        return (flow, form)
    }

    /// The COPY or UNLOAD results tabs open in the window.
    private static func redshiftS3Results(_ controller: RedshiftWindowController) -> [RedshiftS3ResultsModel] {
        controller.workspace.tabs.compactMap { $0.model as? RedshiftS3ResultsModel }
    }

    private static func closeRedshiftS3Results(_ controller: RedshiftWindowController) {
        controller.workspace.closeTabs { $0.model is RedshiftS3ResultsModel }
    }

    private static func checkRedshiftCopySheet(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        let window = controller.window
        let dialect = open.dialect as? RedshiftDialect ?? RedshiftDialect()
        let head = "COPY " + dialect.qualifiedName(redshiftOrders) + "\nFROM "

        // Loaded, after the review.
        SampleRedshift.recorder.clear()
        RedshiftS3Sheets.copy(into: redshiftOrders, database: "dev", schema: "public", on: open, over: window)
        guard let (flow, form) = await shownRedshiftForm(RedshiftCopyForm.self) else {
            check("redshift transfer: COPY from Amazon S3… opens its sheet", false)
            return
        }
        let blank = form.problem
        form.source = "s3://pugshop-landing/orders/"
        form.skipsHeader = true
        let sql = form.sql ?? ""
        flow.showReview()
        let review = flow.review
        let statements = review?.change.statements ?? []
        let notes = review?.notes ?? []
        let ran = await review?.run() ?? false
        let loaded = redshiftS3Results(controller).last
        let sent = SampleRedshift.recorder.sentSQL
        check("redshift transfer: COPY from Amazon S3… writes the COPY into the table chosen with the default IAM role, shows it for review with how it runs, runs it outside any transaction on a connection lent to it alone, asks pg_last_copy_count() what it loaded, and opens a tab that says so",
              blank != nil && sql == head + "'s3://pugshop-landing/orders/'\nIAM_ROLE default\nFORMAT AS CSV\nIGNOREHEADER 1" && statements == [sql]
                  && review?.actionTitle == "Run COPY" && notes.contains(RedshiftS3Secrets.roleOnly) && notes.contains(RedshiftS3Sheets.runsAloneNote) && ran
                  && sent.contains(sql) && sent.contains(RedshiftS3Runs.lastCopyCountSQL) && !sent.contains(RedshiftS3Runs.stlLoadErrorsSQL)
                  && loaded?.outcome == RedshiftS3Outcome(rows: 3) && loaded?.summary == "Amazon Redshift loaded 3 rows into public.orders."
                  && loaded?.tabTitle == "COPY into orders" && RelationalFormFlow.shown == nil,
              "\(blank ?? "nil") | \(sql) | \(sent) | \(loaded?.summary ?? "no tab") | \(review?.problem ?? "")")
        closeRedshiftS3Results(controller)

        // Failed on its rows: the sheet says why, and the tab lists them.
        SampleRedshift.recorder.clear()
        RedshiftS3Sheets.copy(into: redshiftOrders, database: "dev", schema: "public", on: open, over: window)
        if let (flow, form) = await shownRedshiftForm(RedshiftCopyForm.self) {
            form.source = "s3://pugshop-landing/bad/"
            flow.showReview()
            let failed = await flow.review?.run() ?? true
            let problem = flow.review?.problem ?? ""
            let results = redshiftS3Results(controller).last
            let error = results?.outcome.loadErrors.first
            check("redshift transfer: a COPY that fails on its rows stays on its sheet with Redshift’s words, and its tab lists the rows from STL_LOAD_ERRORS: file, line, column, type, code and reason",
                  !failed && problem.hasPrefix("Load into table 'orders' failed.") && problem.hasSuffix("listed in the tab “COPY into orders”.")
                      && results?.outcome.failure != nil && results?.outcome.loadErrors.count == 1 && error?.file == "s3://pugshop-landing/bad/part-0001.csv"
                      && error?.line == 4 && error?.column == "id" && error?.type == "int8" && error?.code == 1207 && error?.rawValue == "abc"
                      && results?.summary == "Amazon Redshift loaded nothing into public.orders: the rows it couldn’t load are below."
                      && SampleRedshift.recorder.sentSQL.contains(RedshiftS3Runs.stlLoadErrorsSQL)
                      && !SampleRedshift.recorder.sentSQL.contains(RedshiftS3Runs.lastCopyCountSQL),
                  "\(problem) | \(String(describing: error)) | \(results?.summary ?? "no tab")")

            // MAXERROR: the rest load, and the row left out is listed.
            closeRedshiftS3Results(controller)
            form.maxErrors = "10"
            flow.showReview()
            let allowed = await flow.review?.run() ?? false
            let partial = redshiftS3Results(controller).last
            check("redshift transfer: with MAXERROR, a COPY loads the rows it can and its tab lists the rows it left out",
                  allowed && partial?.outcome.rows == 3 && partial?.outcome.loadErrors.count == 1 && partial?.hasFailures == true
                      && partial?.summary == "Amazon Redshift loaded 3 rows into public.orders. It left out 1 row it couldn’t load, as MAXERROR allows: they’re below.",
                  partial?.summary ?? "no tab")
            closeRedshiftS3Results(controller)
            RelationalFormFlow.shown?.close()
        } else {
            check("redshift transfer: COPY from Amazon S3… opens its sheet again", false)
        }

        // A key typed for the role is refused, so it's never sent; NOLOAD only checks the files.
        SampleRedshift.recorder.clear()
        RedshiftS3Sheets.copy(into: nil, database: "dev", schema: "public", on: open, over: window)
        if let (flow, form) = await shownRedshiftForm(RedshiftCopyForm.self) {
            let noTable = form.problem
            form.table = "orders"
            form.source = "s3://pugshop-landing/orders/"
            form.role = "AKIAPUGGLEDBEXAMPLE1"
            let keyProblem = form.problem ?? ""
            let keySQL = form.sql
            flow.showReview()
            let keyReview = flow.review
            form.role = "arn:aws:iam::123456789012:role/PugLoader"
            form.checksOnly = true
            flow.showReview()
            let actionTitle = flow.review?.actionTitle
            let checked = await flow.review?.run() ?? false
            let results = redshiftS3Results(controller).last
            check("redshift transfer: an access key typed for the role is refused and never written, and Check Files runs COPY with NOLOAD as the IAM role named",
                  noTable != nil && keyProblem.contains("looks like an AWS key") && keySQL == nil && keyReview == nil && actionTitle == "Check Files" && checked
                      && SampleRedshift.recorder.sentSQL.contains { $0.contains("IAM_ROLE 'arn:aws:iam::123456789012:role/PugLoader'") && $0.hasSuffix("\nNOLOAD") }
                      && !SampleRedshift.recorder.sentSQL.contains { $0.contains("AKIA") }
                      && results?.summary == "The files can be loaded: Amazon Redshift read them through without loading any rows."
                      && results?.tabTitle == "Check of files for orders",
                  "\(keyProblem) | \(SampleRedshift.recorder.sentSQL) | \(results?.summary ?? "no tab")")
            closeRedshiftS3Results(controller)
            RelationalFormFlow.shown?.close()
        } else {
            check("redshift transfer: COPY from Amazon S3… opens with no table chosen", false)
        }
    }

    // MARK: UNLOAD to Amazon S3

    private static func checkRedshiftUnloadSheet(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        let window = controller.window
        let dialect = open.dialect as? RedshiftDialect ?? RedshiftDialect()
        SampleRedshift.recorder.clear()
        RedshiftS3Sheets.unload(from: redshiftOrders, database: "dev", schema: "public", on: open, over: window)
        guard let (flow, form) = await shownRedshiftForm(RedshiftUnloadForm.self) else {
            check("redshift transfer: UNLOAD to Amazon S3… opens its sheet", false)
            return
        }
        form.destination = "s3://pugshop-exports/orders_"
        let sql = form.sql ?? ""
        flow.showReview()
        let review = flow.review
        let ran = await review?.run() ?? false
        let results = redshiftS3Results(controller).last
        let sent = SampleRedshift.recorder.sentSQL
        let query = "SELECT * FROM " + dialect.qualifiedName(redshiftOrders)
        check("redshift transfer: UNLOAD to Amazon S3… writes the table’s rows to S3 with the default IAM role, as CSV with a header, shows it for review, runs it and asks pg_last_unload_count() how many rows it wrote",
              sql == "UNLOAD (" + RedshiftLiterals.string(query) + ")\nTO 's3://pugshop-exports/orders_'\nIAM_ROLE default\nFORMAT AS CSV\nHEADER"
                  && review?.actionTitle == "Run UNLOAD" && review?.notes.contains(RedshiftS3Secrets.roleOnly) == true && ran && sent.contains(sql)
                  && sent.contains(RedshiftS3Runs.lastUnloadCountSQL) && results?.summary == "Amazon Redshift wrote 3 rows to s3://pugshop-exports/orders_."
                  && results?.tabTitle == "UNLOAD to s3://pugshop-exports/orders_",
              "\(sql) | \(sent) | \(results?.summary ?? "no tab") | \(review?.problem ?? "")")
        closeRedshiftS3Results(controller)

        // A query's rows, to a path with files already: refused until ALLOWOVERWRITE is chosen.
        SampleRedshift.recorder.clear()
        RedshiftS3Sheets.unload(from: nil, database: "dev", schema: "public", on: open, over: window)
        if let (flow, form) = await shownRedshiftForm(RedshiftUnloadForm.self) {
            form.source = .query
            form.query = "SELECT id, total FROM public.orders WHERE status = 'open'"
            form.destination = "s3://pugshop-exports/taken/"
            flow.showReview()
            let refused = await flow.review?.run() ?? true
            let problem = flow.review?.problem ?? ""
            let opened = redshiftS3Results(controller).isEmpty
            form.overwrite = .allowOverwrite
            flow.showReview()
            let overwrote = await flow.review?.run() ?? false
            let results = redshiftS3Results(controller).last
            check("redshift transfer: an UNLOAD to a path that has files is refused in Redshift’s words and opens no tab; with ALLOWOVERWRITE it writes the query’s rows",
                  !refused && problem.hasPrefix("Specified unload destination on S3 is not empty.") && opened && overwrote
                      && SampleRedshift.recorder.sentSQL.contains { $0.hasPrefix("UNLOAD ('SELECT id, total FROM public.orders WHERE status = ''open''')") && $0.hasSuffix("\nALLOWOVERWRITE") }
                      && results?.outcome.rows == 2,
                  "\(problem) | \(SampleRedshift.recorder.sentSQL) | \(results?.summary ?? "no tab")")
            closeRedshiftS3Results(controller)
            RelationalFormFlow.shown?.close()
        } else {
            check("redshift transfer: UNLOAD to Amazon S3… opens with no table chosen", false)
        }
    }

    // MARK: Run SQL File… in one transaction

    /// What Run SQL File… says of a script in one transaction with TRUNCATE on its third line.
    private static let redshiftTruncateRefusal = "Amazon Redshift can’t run this file in one transaction: TRUNCATE commits the transaction it runs in, "
        + "with everything before it (line 3). Run it statement by statement instead, without one transaction, or take that statement out and run it on its own."

    /// Waits until the made-up sessions have been sent nothing and opened nothing for half a second, for up to ten
    /// seconds, so what the window had under way lands before a check counts what's sent. Whether they fell quiet.
    private static func redshiftTransferQuiet() async -> Bool {
        let recorder = SampleRedshift.recorder
        var count = -1
        var since = Date()
        return await waitFor(10) {
            let now = recorder.sentSQL.count + recorder.openedDatabases.count
            if now != count {
                count = now
                since = Date()
            }
            return Date().timeIntervalSince(since) >= 0.5
        }
    }

    /// Run SQL File… in one transaction, on a script whose TRUNCATE would commit what ran before it: refused in Redshift's
    /// terms before anything is sent, BEGIN included, whether it runs in a database there or a new one, which isn't made.
    /// What was sent is taken as the run ends, before the sheet has the explorer read the database again.
    private static func checkRedshiftScriptInOneTransaction(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        guard let window = controller.window else {
            check("redshift transfer: Run SQL File… has a window to open over", false)
            return
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB Redshift transfer \(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("reload orders.sql")
        try? Data(("-- Reload the orders; VACUUM them after, on its own.\nDELETE FROM public.orders WHERE status = 'test';\nTRUNCATE public.orders;\n"
                   + "INSERT INTO public.orders SELECT * FROM public.orders_staged;\n").utf8).write(to: file)
        let recorder = SampleRedshift.recorder
        for createsDatabase in [false, true] {
            let into = createsDatabase ? " (to run in a new database, which isn’t made)" : " (to run in dev)"
            guard let run = RelationalRunScriptSheet.show(connection: open, database: "dev", file: file, over: window) else {
                check("redshift transfer: Run SQL File… opens on a script" + into, false)
                continue
            }
            run.singleTransaction = true
            run.createsDatabase = createsDatabase
            run.newDatabase = "orders_reloaded"
            let quiet = await redshiftTransferQuiet()
            recorder.clear()
            let ended = OSAllocatedUnfairLock<(sent: [String], opened: [String])?>(initialState: nil)
            let operation = run.run()
            if let operation {
                withObservationTracking { _ = operation.state } onChange: { ended.withLock { $0 = (sent: recorder.sentSQL, opened: recorder.openedDatabases) } }
            }
            _ = await waitFor(20) { run.phase != .running }
            let (sent, opened) = ended.withLock { $0 } ?? (sent: recorder.sentSQL, opened: recorder.openedDatabases)
            check("redshift transfer: Run SQL File… in one transaction refuses a script with TRUNCATE before it sends anything, naming the statement and "
                  + "its line and saying how to run the file instead" + into,
                  quiet && operation != nil && run.phase == .failed(redshiftTruncateRefusal) && sent.isEmpty && opened.isEmpty,
                  "quiet \(quiet) | \(run.phase) | sent \(sent) | opened \(opened) | \(run.problem ?? "")")
            run.closer.close()
            await endTransferSheets(on: window)
        }
        // What the sheets had the window read again lands before the next check counts what's sent.
        _ = await redshiftTransferQuiet()
    }
}
#endif
