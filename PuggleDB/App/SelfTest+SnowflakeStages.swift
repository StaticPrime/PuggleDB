#if DEBUG
import AppKit
import PuggleDBKit

/// The Stages area's checks, against the made-up account (`SampleSnowflake`): the explorer's stages and file formats,
/// the stage browser (LIST, a folder, REMOVE of a file after its review, a file's preview in a console), New Stage… and
/// Edit Stage… (an external stage's secrets hidden in the SQL shown, sent as typed), a stage's and a file format's
/// properties, New File Format… and Edit File Format…, COPY into a table (each file's result, a check's errors) and into
/// a stage, "No active warehouse" in a session without one, and the menu bar. Check names start "snowflake stages".
extension SelfTest {
    static func checkSnowflakeStages(_ controller: SnowflakeWindowController, open: RelationalOpenConnection, bare: SavedConnection) async {
        typealias F = SnowflakeWindowController
        let raw = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "RAW")
        controller.window?.makeFirstResponder(nil)
        SampleSnowflake.recorder.clear()

        // The explorer.
        let databases = await stageChildren(open.explorerRoots?.first, in: open)
        let schemas = await stageChildren(databases.first { $0.title == "SHOP" }, in: open)
        let folders = await stageChildren(schemas.first { $0.title == "PUBLIC" }, in: open)
        let stages = await stageChildren(folders.first { $0.title == "Stages" }, in: open)
        let formats = await stageChildren(folders.first { $0.title == "File Formats" }, in: open)
        var enabled: [Bool] = []
        if let node = stages.first(where: { $0.title == "RAW" }) {
            controller.workspace.treeSelection = .node(open.id, node)
            enabled = [#selector(F.browseSnowflakeStage(_:)), #selector(F.showSnowflakeStageProperties(_:)), #selector(F.editSnowflakeStage(_:)),
                       #selector(F.newSnowflakeStage(_:)), #selector(F.loadSnowflakeStageFiles(_:)), #selector(F.refreshSnowflakeDirectoryTable(_:))]
                .map { controller.canPerformSnowflakeStagesCommand($0) == true }
        }
        check("snowflake stages: the explorer lists a schema’s stages and file formats, and a stage selected can be browsed, shown, changed and loaded from",
              stages.map(\.title) == ["EXPORTS", "RAW"] && formats.map(\.title) == ["CSV_FORMAT", "JSON_LINES"] && enabled == Array(repeating: true, count: 6),
              "\(stages.map(\.title)) \(formats.map(\.title)) \(enabled)")

        await checkSnowflakeStageBrowser(controller, open: open, raw: raw)
        await checkSnowflakeStageForms(controller, open: open, raw: raw)
        await checkSnowflakeFormatForms(controller, open: open)
        await checkSnowflakeCopies(controller, open: open, raw: raw, bare: controller.workspace.connection(bare.id))
        checkSnowflakeStageMenus()
    }

    private static func stageChildren(_ node: RelationalExplorerNode?, in open: RelationalOpenConnection) async -> [RelationalExplorerNode] {
        guard let node else { return [] }
        if open.explorerChildren[node.id] == nil { await open.loadChildren(of: node) }
        return open.explorerChildren[node.id] ?? []
    }

    /// The flow of the form sheet shown, once its form is of the type asked for.
    private static func shownForm<Form: AnyObject>(_ type: Form.Type, _ ready: (Form) -> Bool = { _ in true }) async -> (RelationalFormFlow, Form)? {
        _ = await waitFor(10) { (RelationalFormFlow.shown?.form as? Form).map(ready) ?? false }
        guard let flow = RelationalFormFlow.shown, let form = flow.form as? Form, ready(form) else { return nil }
        return (flow, form)
    }

    // MARK: The browser

    private static func checkSnowflakeStageBrowser(_ controller: SnowflakeWindowController, open: RelationalOpenConnection, raw: RelationalObjectRef) async {
        let workspace = controller.workspace
        SampleSnowflake.recorder.clear()
        let browser = controller.openSnowflakeStageBrowser(.named(raw), on: open)
        // The tab reads its stage as it's shown.
        let read = await waitFor(15) { browser.listing != nil || browser.problem != nil } && browser.listing != nil
        let top = browser.rows.map(\.name)
        browser.open(folder: "2024/")
        _ = await waitFor(10) { browser.listing?.files.count == 2 }
        let sent = SampleSnowflake.recorder.sentSQL
        check("snowflake stages: the browser lists a stage’s folders and files with LIST, reading a folder from what it listed, with no warehouse",
              read && top == ["2024", "readme.txt"] && browser.rows.map(\.name) == ["orders_1.csv", "orders_2.csv"] && browser.info?.hasDirectoryTable == true
                  && sent.contains("LIST @SHOP.PUBLIC.RAW") && sent.filter { $0.hasPrefix("LIST") }.count == 1
                  && sent.allSatisfy { $0.hasPrefix("SHOW ") || $0.hasPrefix("DESCRIBE ") || $0.hasPrefix("LIST ") || $0.hasPrefix("USE ") },
              "\(top) \(browser.rows.map(\.name)) \(sent) \(browser.problem ?? "")")

        // A file previewed in a console.
        browser.selection = ["2024/orders_1.csv"]
        if let file = browser.singleFile() {
            let form = SnowflakeStagePreviewForm(file: browser.location.at(file.path), database: "SHOP", schema: "PUBLIC")
            form.columns = 2
            let console = form.run(on: open)
            let ran = await waitFor(20) { console.map { !$0.isBusy && $0.lastRun != nil } ?? false }
            check("snowflake stages: Preview File… reads a staged file’s first columns in a console, with METADATA$FILE_ROW_NUMBER",
                  ran && console?.lastRun?.outcome == .succeeded && console?.results.first?.rows.count == 2
                      && form.sql.hasPrefix("SELECT METADATA$FILE_ROW_NUMBER AS ROW_NUMBER, $1, $2\nFROM @SHOP.PUBLIC.RAW/2024/orders_1.csv"),
                  form.sql + " " + (console?.messages.map(\.text).joined(separator: " | ") ?? "no console"))
            workspace.closeTabs { $0.console === console }
            workspace.existingTab(SnowflakeStageBrowserModel.identity(of: .named(raw)), in: open)
        }

        // A file removed after its review.
        SampleSnowflake.recorder.clear()
        browser.selection = ["2024/orders_2.csv"]
        browser.removeChosen()
        let review = RelationalChangeState.shown
        let statements = review?.change.statements ?? []
        let removed = await review?.run() ?? false
        _ = await waitFor(10) { browser.notice != nil }
        check("snowflake stages: Remove… shows the REMOVE of the file chosen, by its exact name, and says what it removed",
              removed && statements.count == 1 && statements.first?.hasPrefix("REMOVE @SHOP.PUBLIC.RAW/2024/ PATTERN = ") == true
                  && SampleSnowflake.recorder.sentSQL.contains(statements.first ?? "-") && browser.notice == "Removed 1 file.",
              "\(statements) \(browser.notice ?? "") \(review?.problem ?? "")")
        workspace.closeTabs { $0.model === browser }
    }

    // MARK: Stages

    private static func checkSnowflakeStageForms(_ controller: SnowflakeWindowController, open: RelationalOpenConnection, raw: RelationalObjectRef) async {
        let window = controller.window
        SampleSnowflake.recorder.clear()
        SnowflakeStageSheets.newStage(inDatabase: "SHOP", schema: "PUBLIC", on: open, over: window)
        if let (flow, form) = await shownForm(SnowflakeStageForm.self) {
            form.draft.ref.name = "LANDING"
            form.draft.directoryEnabled = true
            form.draft.copyOptions["ON_ERROR"] = "continue"
            let shown = form.shownSQL
            let made = await flow.runNow()
            check("snowflake stages: New Stage… writes CREATE STAGE with its directory table and copy options, and makes it",
                  made && shown == "CREATE STAGE SHOP.PUBLIC.LANDING\n  DIRECTORY = (ENABLE = TRUE)\n  COPY_OPTIONS = (ON_ERROR = CONTINUE)"
                      && SampleSnowflake.recorder.sentSQL.contains(shown), shown)
        } else {
            check("snowflake stages: New Stage… opens its sheet", false)
        }

        SnowflakeStageSheets.newStage(inDatabase: "SHOP", schema: "PUBLIC", on: open, over: window)
        if let (flow, form) = await shownForm(SnowflakeStageForm.self) {
            form.draft.ref.name = "INBOX"
            form.draft.isExternal = true
            form.draft.url = "s3://puggle-inbox/in/"
            form.access = .credentials
            form.draft.credentials = ["AWS_KEY_ID": "SAMPLEKEYID", "AWS_SECRET_KEY": "not-a-real-secret"]
            let shown = form.shownSQL
            let made = await flow.runNow()
            let sent = SampleSnowflake.recorder.sentSQL.first { $0.hasPrefix("CREATE STAGE SHOP.PUBLIC.INBOX") } ?? ""
            check("snowflake stages: an external stage’s secret shows as •••••••• in its SQL, and goes to Snowflake as typed",
                  made && shown.contains("CREDENTIALS = (AWS_KEY_ID = 'SAMPLEKEYID' AWS_SECRET_KEY = '••••••••')") && !shown.contains("not-a-real-secret")
                      && sent.contains("AWS_SECRET_KEY = 'not-a-real-secret'") && sent.contains("URL = 's3://puggle-inbox/in/'"), shown)
        } else {
            check("snowflake stages: New Stage… opens its sheet for an external stage", false)
        }

        SampleSnowflake.recorder.clear()
        SnowflakeStageSheets.editStage(raw, on: open, over: window)
        if let (flow, form) = await shownForm(SnowflakeStageForm.self, { $0.original != nil }) {
            let readBack = form.draft.directoryEnabled && form.format.mode == .own && form.format.settings.values["SKIP_HEADER"] == "1"
            form.draft.comment = "Landing files"
            form.draft.copyOptions["PURGE"] = "true"
            let statements = form.statements
            flow.showReview()
            let changed = await flow.review?.run() ?? false
            check("snowflake stages: Edit Stage… reads a stage back with DESCRIBE STAGE and changes only what was changed, with one ALTER STAGE … SET",
                  readBack && changed && statements == ["ALTER STAGE SHOP.PUBLIC.RAW SET COPY_OPTIONS = (PURGE = TRUE) COMMENT = 'Landing files'"]
                      && SampleSnowflake.recorder.sentSQL.contains(statements.first ?? "-"),
                  "\(readBack) \(statements) \(flow.review?.problem ?? "")")
        } else {
            check("snowflake stages: Edit Stage… opens with the stage read back", false)
        }

        let properties = controller.openSnowflakeStageProperties(.stage(raw), on: open)
        let read = await waitFor(15) { properties.properties != nil || properties.problem != nil } && properties.properties != nil
        check("snowflake stages: Stage Properties groups DESCRIBE STAGE’s properties as Snowflake does, marking those away from their defaults",
              read && properties.groups.map(\.title) == ["File format", "Copy options", "Location", "Directory table"] && properties.changedCount == 2
                  && properties.stageInfo?.comment == "Files as they arrive",
              "\(properties.groups.map(\.title)) \(properties.changedCount) \(properties.problem ?? "")")
        controller.workspace.closeTabs { $0.model === properties }
    }

    // MARK: File formats

    private static func checkSnowflakeFormatForms(_ controller: SnowflakeWindowController, open: RelationalOpenConnection) async {
        let window = controller.window
        SampleSnowflake.recorder.clear()
        SnowflakeFormatSheets.newFormat(inDatabase: "SHOP", schema: "PUBLIC", on: open, over: window)
        if let (flow, form) = await shownForm(SnowflakeFormatForm.self) {
            form.draft.ref.name = "PIPES"
            form.draft.settings.values["FIELD_DELIMITER"] = "|"
            form.draft.settings.values["SKIP_HEADER"] = "1"
            form.draft.settings.retype(.json)
            let json = form.draft.settings.values
            form.draft.settings.retype(.csv)
            form.draft.settings.values = ["FIELD_DELIMITER": "|", "SKIP_HEADER": "1"]
            let made = await flow.runNow()
            check("snowflake stages: New File Format… writes the type and each option set, and another type keeps only the options it takes",
                  made && json.isEmpty && SampleSnowflake.recorder.sentSQL.contains("CREATE FILE FORMAT SHOP.PUBLIC.PIPES\n  TYPE = CSV\n  FIELD_DELIMITER = '|'\n  SKIP_HEADER = 1"),
                  "\(json) \(SampleSnowflake.recorder.sentSQL)")
        } else {
            check("snowflake stages: New File Format… opens its sheet", false)
        }

        let ref = RelationalObjectRef(database: "SHOP", schema: "PUBLIC", name: "CSV_FORMAT")
        SnowflakeFormatSheets.editFormat(ref, on: open, over: window)
        if let (flow, form) = await shownForm(SnowflakeFormatForm.self, { $0.original != nil }) {
            let readBack = form.draft.settings.values["FIELD_DELIMITER"] == "|" && form.draft.comment == "Pipes, one header line"
            form.draft.settings.values["SKIP_HEADER"] = "2"
            let statements = form.statements
            flow.showReview()
            let changed = await flow.review?.run() ?? false
            check("snowflake stages: Edit File Format… reads a format back and sets only the options changed",
                  readBack && changed && statements == ["ALTER FILE FORMAT SHOP.PUBLIC.CSV_FORMAT SET SKIP_HEADER = 2"], "\(readBack) \(statements)")
        } else {
            check("snowflake stages: Edit File Format… opens with the format read back", false)
        }

        let properties = controller.openSnowflakeStageProperties(.fileFormat(ref), on: open)
        let read = await waitFor(15) { properties.properties != nil || properties.problem != nil } && properties.properties != nil
        check("snowflake stages: File Format Properties lists DESCRIBE FILE FORMAT’s options, marking those away from their defaults",
              read && properties.formatInfo?.typeName == "CSV" && properties.changedCount == 2 && properties.groups.map(\.title) == ["Properties"],
              "\(properties.changedCount) \(properties.problem ?? "")")
        controller.workspace.closeTabs { $0.model === properties }
    }

    // MARK: COPY

    private static func checkSnowflakeCopies(_ controller: SnowflakeWindowController, open: RelationalOpenConnection, raw: RelationalObjectRef,
                                             bare: RelationalOpenConnection?) async {
        let window = controller.window
        let workspace = controller.workspace
        SnowflakeCopySheets.load(intoTable: "ORDERS", stage: .named(raw), path: "2024/", database: "SHOP", schema: "PUBLIC", on: open, over: window)
        if let (flow, form) = await shownForm(SnowflakeLoadForm.self) {
            _ = await waitFor(10) { form.warehouse != nil }
            let sql = form.copy?.sql ?? ""
            let loaded = await flow.runNow()
            let results = workspace.selectedTab?.model as? SnowflakeCopyResultsModel
            check("snowflake stages: Load from Stage… runs COPY INTO the table and lists what it did with each file",
                  loaded && sql == "COPY INTO SHOP.PUBLIC.ORDERS\n  FROM @SHOP.PUBLIC.RAW/2024/" && form.warehouse?.isEmpty == false
                      && results?.result.kind == .load && results?.result.files.map(\.statusText) == ["Loaded", "Failed"]
                      && results?.result.summary == "2 files: 1 loaded (3 rows), 1 failed." && results?.hasFailures == true,
                  "\(sql) \(results?.result.summary ?? "no results") \(flow.running?.problem ?? "")")
            workspace.closeTabs { $0.model === results }
        } else {
            check("snowflake stages: Load from Stage… opens its sheet", false)
        }

        SnowflakeCopySheets.load(intoTable: "ORDERS", stage: .named(raw), path: "2024/", database: "SHOP", schema: "PUBLIC", on: open, over: window)
        if let (flow, form) = await shownForm(SnowflakeLoadForm.self) {
            form.run = .errors
            form.files = .pattern
            form.pattern = ".*[.]csv"
            let checked = await flow.runNow()
            let results = workspace.selectedTab?.model as? SnowflakeCopyResultsModel
            check("snowflake stages: a check of the files (VALIDATION_MODE) lists the errors they have, and loads nothing",
                  checked && form.copy?.sql.hasSuffix("PATTERN = '.*[.]csv'\n  VALIDATION_MODE = RETURN_ERRORS") == true && results?.result.kind == .errors
                      && results?.result.errors.first?.rejectedRecord == "7,2,abc", results?.result.summary ?? "no results")
            workspace.closeTabs { $0.model === results }
        } else {
            check("snowflake stages: Load from Stage… opens its sheet for a check", false)
        }

        SnowflakeCopySheets.unload(table: "ORDERS", stage: .named(raw), path: "exports/", database: "SHOP", schema: "PUBLIC", on: open, over: window)
        if let (flow, form) = await shownForm(SnowflakeUnloadForm.self) {
            form.format.mode = .own
            form.format.settings = SnowflakeFileFormatSettings(type: .csv, values: ["COMPRESSION": "GZIP"])
            let sql = form.copy?.sql ?? ""
            let unloaded = await flow.runNow()
            let results = workspace.selectedTab?.model as? SnowflakeCopyResultsModel
            check("snowflake stages: Unload to Stage… runs COPY INTO the stage with a header line, and lists each file written",
                  unloaded && sql == "COPY INTO @SHOP.PUBLIC.RAW/exports/\n  FROM SHOP.PUBLIC.ORDERS\n  FILE_FORMAT = (TYPE = CSV COMPRESSION = GZIP)\n  DETAILED_OUTPUT = TRUE\n  HEADER = TRUE"
                      && results?.result.kind == .unload && results?.result.summary == "1 file written (3 rows, 1 KB).",
                  "\(sql) \(results?.result.summary ?? "no results")")
            workspace.closeTabs { $0.model === results }
        } else {
            check("snowflake stages: Unload to Stage… opens its sheet", false)
        }

        guard let bare, bare.snowflakeSession != nil else { return }
        SnowflakeCopySheets.load(intoTable: "ORDERS", stage: .named(raw), database: "SHOP", schema: "PUBLIC", on: bare, over: window)
        if let (flow, form) = await shownForm(SnowflakeLoadForm.self, { $0.warehouse != nil }) {
            let loaded = await flow.runNow()
            let problem = flow.running?.problem
            flow.close()
            check("snowflake stages: a COPY in a session without a warehouse says so before it runs, and Snowflake’s 000606 says how to choose one",
                  !loaded && form.warehouse == "" && problem == SnowflakeWords.noWarehouse, problem ?? "nil")
        } else {
            check("snowflake stages: Load from Stage… opens its sheet in a session without a warehouse", false)
        }
    }

    // MARK: The menu bar

    private static func checkSnowflakeStageMenus() {
        typealias F = SnowflakeWindowController
        MenuBuilder.follow(.snowflake)
        func items(in menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { item in [item] + (item.submenu.map { $0 === NSApp.servicesMenu ? [] : items(in: $0) } ?? []) }
        }
        func menuTitle(holding action: Selector) -> String? {
            NSApp.mainMenu?.items.first { $0.submenu?.items.contains { $0.action == action } == true }?.title
        }
        let all = NSApp.mainMenu.map(items) ?? []
        let tools: [Selector] = [#selector(F.newSnowflakeStage(_:)), #selector(F.editSnowflakeStage(_:)), #selector(F.showSnowflakeStageProperties(_:)),
                                 #selector(F.previewSnowflakeStageFile(_:)), #selector(F.newSnowflakeFileFormat(_:)), #selector(F.editSnowflakeFileFormat(_:)),
                                 #selector(F.showSnowflakeFileFormatProperties(_:))]
        let table: [Selector] = [#selector(F.loadSnowflakeStageFiles(_:)), #selector(F.unloadSnowflakeRows(_:))]
        let misplaced = tools.filter { menuTitle(holding: $0) != "Tools" } + table.filter { menuTitle(holding: $0) != "Table" }
        let hidden = (tools + table).filter { action in all.first { $0.action == action }?.isHidden != false }
        check("snowflake stages: the Tools menu has the stage and file format commands, and the Table menu Load from Stage… and Unload to Stage…",
              misplaced.isEmpty && hidden.isEmpty, "\(misplaced) \(hidden)")
    }
}
#endif
