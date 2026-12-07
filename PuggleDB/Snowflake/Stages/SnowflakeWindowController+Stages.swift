import AppKit
import PuggleDBKit

/// The Stages area of a Snowflake window: stages, their files and file formats. The stage browser (a tab for one stage:
/// the user's `@~`, a table's `@%TABLE` or a named stage) lists a folder at a time with LIST, removes files with REMOVE
/// and previews a file's first rows in a console; Upload Files… and Download… are the Files area's
/// (`SnowflakeStageFileTransferring`), which the area offers wherever a stage's files are. Stages and file formats are
/// made and changed with sheets (`SnowflakeStageSheets`, `SnowflakeFormatSheets`) and shown in properties tabs; COPY
/// INTO loads a stage's files into a table and unloads rows into a stage (`SnowflakeCopySheets`). Browsing reads with
/// SHOW, DESCRIBE and LIST, so it never wakes a warehouse; every change shows its SQL first; previews and COPY, which
/// need a warehouse, run only when asked.
///
/// Its commands are in the Tools menu (stages and file formats) and the Table menu (Load from Stage…, Unload to
/// Stage…), and in the explorer's menus for schemas, the Stages and File Formats folders, stages, file formats, tables
/// and views; each works on what's selected in the explorer, else on the tab in front.
extension SnowflakeWindowController {
    /// The menu items the Stages area adds: the Tools menu's stage and file format commands, the Table menu's COPY ones.
    static var snowflakeStagesMenuItems: [MenuBuilder.Extra] {
        let tools: [NSMenuItem] = [
            .separator(),
            MenuBuilder.item("Browse Stage", #selector(browseSnowflakeStage(_:)), symbol: "tray.full"),
            MenuBuilder.item("Browse User Stage", #selector(browseSnowflakeUserStage(_:)), symbol: "person.crop.square"),
            MenuBuilder.item("Stage Properties", #selector(showSnowflakeStageProperties(_:)), symbol: "info.circle"),
            MenuBuilder.item("New Stage…", #selector(newSnowflakeStage(_:)), symbol: "plus"),
            MenuBuilder.item("Edit Stage…", #selector(editSnowflakeStage(_:))),
            MenuBuilder.item("Refresh Directory Table…", #selector(refreshSnowflakeDirectoryTable(_:))),
            .separator(),
            MenuBuilder.item("Upload Files…", #selector(uploadSnowflakeStageFiles(_:)), symbol: "square.and.arrow.up"),
            MenuBuilder.item("Download…", #selector(downloadSnowflakeStageFiles(_:)), symbol: "square.and.arrow.down"),
            MenuBuilder.item("Preview File…", #selector(previewSnowflakeStageFile(_:)), symbol: "eye"),
            MenuBuilder.item("Remove from Stage…", #selector(removeSnowflakeStageFiles(_:)), symbol: "trash"),
            .separator(),
            MenuBuilder.item("File Format Properties", #selector(showSnowflakeFileFormatProperties(_:)), symbol: "doc.text"),
            MenuBuilder.item("New File Format…", #selector(newSnowflakeFileFormat(_:))),
            MenuBuilder.item("Edit File Format…", #selector(editSnowflakeFileFormat(_:))),
        ]
        let table: [NSMenuItem] = [
            MenuBuilder.item("Load from Stage…", #selector(loadSnowflakeStageFiles(_:)), symbol: "tray.and.arrow.down"),
            MenuBuilder.item("Unload to Stage…", #selector(unloadSnowflakeRows(_:)), symbol: "tray.and.arrow.up"),
        ]
        return tools.map { MenuBuilder.Extra(menu: .tools, item: $0) } + table.map { MenuBuilder.Extra(menu: .collection, item: $0) }
    }

    /// Whether one of the Stages area's commands can run now; nil for a command that isn't the area's.
    func canPerformSnowflakeStagesCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(browseSnowflakeStage(_:)):
            return snowflakeStageTarget != nil
        case #selector(browseSnowflakeUserStage(_:)):
            return snowflakeConnectionInFront != nil
        case #selector(showSnowflakeStageProperties(_:)):
            return snowflakeNamedStageTarget != nil
        case #selector(newSnowflakeStage(_:)), #selector(newSnowflakeFileFormat(_:)):
            return snowflakeSchemaTarget.map { Self.isWritable($0.connection) } ?? false
        case #selector(editSnowflakeStage(_:)):
            return snowflakeNamedStageTarget.map { Self.isWritable($0.connection) } ?? false
        case #selector(refreshSnowflakeDirectoryTable(_:)):
            guard let target = snowflakeStageTarget, case .named = target.stage else { return false }
            return target.info?.hasDirectoryTable == true && Self.isWritable(target.connection)
        case #selector(uploadSnowflakeStageFiles(_:)):
            guard let target = snowflakeStageFileTarget else { return false }
            return Self.isWritable(target.connection)
        case #selector(downloadSnowflakeStageFiles(_:)):
            return snowflakeStageFileTarget != nil
        case #selector(previewSnowflakeStageFile(_:)):
            return snowflakeStageBrowser.map { $0.connection.snowflakeSession != nil && $0.singleFile() != nil } ?? false
        case #selector(removeSnowflakeStageFiles(_:)):
            guard let browser = snowflakeStageBrowser else { return false }
            return browser.canChange && !browser.selection.isEmpty
        case #selector(showSnowflakeFileFormatProperties(_:)):
            return snowflakeFileFormatTarget != nil
        case #selector(editSnowflakeFileFormat(_:)):
            return snowflakeFileFormatTarget.map { Self.isWritable($0.connection) } ?? false
        case #selector(loadSnowflakeStageFiles(_:)):
            return snowflakeCopyTarget(unloading: false).map { Self.isWritable($0.connection) } ?? false
        case #selector(unloadSnowflakeRows(_:)):
            return snowflakeCopyTarget(unloading: true).map { Self.isWritable($0.connection) } ?? false
        default:
            return nil
        }
    }

    // MARK: Targets

    /// The stage browser in front, when it's the selected tab.
    var snowflakeStageBrowser: SnowflakeStageBrowserModel? {
        workspace.selectedTab?.model as? SnowflakeStageBrowserModel
    }

    /// The properties tab in front, when it's the selected tab.
    private var snowflakeStageProperties: SnowflakeStagePropertiesModel? {
        workspace.selectedTab?.model as? SnowflakeStagePropertiesModel
    }

    /// Whether the explorer has the say: its selection is used unless a tab's content has the keyboard.
    private var explorerLeads: Bool { workspace.selectedTab == nil || !isTabContentFocused }

    /// The connected Snowflake connection in front: the explorer's selection's, else the tab's.
    var snowflakeConnectionInFront: RelationalOpenConnection? {
        if let selection = workspace.treeSelection, let connection = workspace.connection(selection.connectionID), connection.snowflakeSession != nil,
           explorerLeads {
            return connection
        }
        if let connection = workspace.frontConnection, connection.snowflakeSession != nil { return connection }
        return workspace.connections.first { $0.snowflakeSession != nil }
    }

    /// The stage the area's commands work on: the one selected in the explorer (a table's own stage for a table) unless
    /// a stage browser is in front with its content focused, else the browser's.
    var snowflakeStageTarget: (connection: RelationalOpenConnection, stage: SnowflakeStageLocation.Stage, info: SnowflakeStageInfo?)? {
        let browser = snowflakeStageBrowser
        if browser == nil || !isTabContentFocused, let (connection, node) = explorerNode, connection.snowflakeSession != nil,
           let found = Self.snowflakeStage(of: node) {
            return (connection, found.stage, found.info)
        }
        if let browser, browser.connection.snowflakeSession != nil { return (browser.connection, browser.stage, browser.info) }
        return nil
    }

    /// The named stage Stage Properties and Edit Stage… work on: the explorer's, the browser's, or the properties tab's.
    var snowflakeNamedStageTarget: (connection: RelationalOpenConnection, ref: RelationalObjectRef, info: SnowflakeStageInfo?)? {
        if let target = snowflakeStageTarget, case .named(let ref) = target.stage { return (target.connection, ref, target.info) }
        if let properties = snowflakeStageProperties, case .stage(let ref) = properties.subject, properties.connection.snowflakeSession != nil {
            return (properties.connection, ref, properties.stageInfo)
        }
        return nil
    }

    /// The file format File Format Properties and Edit File Format… work on: the explorer's, else the properties tab's.
    var snowflakeFileFormatTarget: (connection: RelationalOpenConnection, ref: RelationalObjectRef)? {
        if explorerLeads, let (connection, node) = explorerNode, connection.snowflakeSession != nil, let ref = Self.snowflakeFileFormat(of: node) {
            return (connection, ref)
        }
        if let properties = snowflakeStageProperties, case .fileFormat(let ref) = properties.subject, properties.connection.snowflakeSession != nil {
            return (properties.connection, ref)
        }
        return nil
    }

    /// The schema New Stage… and New File Format… make one in: the one the explorer's selection is in, else the named
    /// stage's (or file format's) in front.
    var snowflakeSchemaTarget: (connection: RelationalOpenConnection, database: String, schema: String)? {
        if explorerLeads, let (connection, node) = explorerNode, connection.snowflakeSession != nil, let database = node.database, !database.isEmpty,
           let schema = node.values["schema"], !schema.isEmpty, schema != "INFORMATION_SCHEMA" {
            return (connection, database, schema)
        }
        if let browser = snowflakeStageBrowser, let object = browser.stage.object, browser.connection.snowflakeSession != nil {
            return (browser.connection, object.database, object.schema)
        }
        if let properties = snowflakeStageProperties, properties.connection.snowflakeSession != nil {
            return (properties.connection, properties.subject.ref.database, properties.subject.ref.schema)
        }
        return nil
    }

    /// Where Upload Files… and Download… work: the stage browser's folder and selection when it's in front, else the
    /// top of the stage selected in the explorer.
    var snowflakeStageFileTarget: SnowflakeStageFileTarget? {
        if let browser = snowflakeStageBrowser, isTabContentFocused || explorerNode.flatMap({ Self.snowflakeStage(of: $0.node) }) == nil {
            return browser.connection.snowflakeSession == nil ? nil : browser.fileTarget()
        }
        guard let target = snowflakeStageTarget else { return nil }
        return SnowflakeStageFileTarget(connection: target.connection, folder: SnowflakeStageLocation(target.stage), files: [], folders: [], browser: nil)
    }

    /// What Load from Stage… and Unload to Stage… start with: a table (or view, to unload) selected in the explorer or
    /// open in front, else a stage selected or browsed (its folder and chosen files, to load).
    func snowflakeCopyTarget(unloading: Bool) -> SnowflakeCopyTarget? {
        if let browser = snowflakeStageBrowser, isTabContentFocused || explorerNode == nil, browser.connection.snowflakeSession != nil {
            return browser.copyTarget()
        }
        if explorerLeads, let (connection, node) = explorerNode, connection.snowflakeSession != nil {
            let kind = SnowflakeExplorerKind(rawValue: node.kind)
            if kind == .table || (unloading && kind == .view), let ref = node.object {
                return SnowflakeCopyTarget(connection: connection, database: ref.database, schema: ref.schema, table: SnowflakeDialect().quoteIdentifier(ref.name),
                                           stage: kind == .table && Self.snowflakeStage(of: node) != nil ? .tableOwn : .user)
            }
            if kind == .stage, case .named(let ref)? = Self.snowflakeStage(of: node)?.stage {
                return SnowflakeCopyTarget(connection: connection, database: ref.database, schema: ref.schema, table: "", stage: .named(ref))
            }
        }
        if let table = workspace.selectedTab?.table, table.connection.snowflakeSession != nil {
            let ref = table.object
            return SnowflakeCopyTarget(connection: table.connection, database: ref.database, schema: ref.schema, table: SnowflakeDialect().quoteIdentifier(ref.name),
                                       stage: .tableOwn)
        }
        return nil
    }

    /// The stage an explorer row is: a stage's row, or a table's (its own stage). Not an external, dynamic, Iceberg,
    /// hybrid or event table's, which keep no stage of their own.
    static func snowflakeStage(of node: RelationalExplorerNode) -> (stage: SnowflakeStageLocation.Stage, info: SnowflakeStageInfo?)? {
        switch SnowflakeExplorerKind(rawValue: node.kind) {
        case .stage?:
            guard case .other(_, let database?, let schema?, let name, _)? = node.target else { return nil }
            let ref = RelationalObjectRef(database: database, schema: schema, name: name)
            return (.named(ref), SnowflakeStageInfo(explorerValues: node.values, ref: ref))
        case .table?:
            let kind = node.values["tableKind"] ?? "Permanent"
            guard ["Permanent", "Transient", "Temporary"].contains(kind), let ref = node.object else { return nil }
            return (.table(ref), nil)
        default:
            return nil
        }
    }

    /// The file format an explorer row is.
    static func snowflakeFileFormat(of node: RelationalExplorerNode) -> RelationalObjectRef? {
        guard SnowflakeExplorerKind(rawValue: node.kind) == .fileFormat, case .other(_, let database?, let schema?, let name, _)? = node.target else { return nil }
        return RelationalObjectRef(database: database, schema: schema, name: name)
    }

    // MARK: The explorer

    /// The area's items in the explorer's menu for a row: a schema's and the Stages and File Formats folders' (New
    /// Stage…, New File Format…), a stage's (Browse Stage, Stage Properties, Upload Files…, Download…, Load into Table…,
    /// Unload into Stage…, Edit Stage…, Refresh Directory Table…), a file format's (File Format Properties, Edit File
    /// Format…), a table's (Browse Table Stage, Load from Stage…, Unload to Stage…) and a view's (Unload to Stage…).
    func addSnowflakeStageItems(for node: RelationalExplorerNode, connection: RelationalOpenConnection, to menu: RelationalExplorerMenu) {
        guard let kind = SnowflakeExplorerKind(rawValue: node.kind) else { return }
        let inUserSchema = node.values["schema"].map { $0 != "INFORMATION_SCHEMA" } ?? false
        switch kind {
        case .schema where inUserSchema:
            menu.command("New Stage…", #selector(newSnowflakeStage(_:)), symbol: "tray.full", in: .create)
            menu.command("New File Format…", #selector(newSnowflakeFileFormat(_:)), symbol: "doc.text", in: .create)
        case .stages where inUserSchema:
            menu.command("New Stage…", #selector(newSnowflakeStage(_:)), symbol: "plus", in: .create)
        case .fileFormats where inUserSchema:
            menu.command("New File Format…", #selector(newSnowflakeFileFormat(_:)), symbol: "plus", in: .create)
        case .stage:
            menu.command("Browse Stage", #selector(browseSnowflakeStage(_:)), symbol: "tray.full", in: .open)
            menu.command("Stage Properties", #selector(showSnowflakeStageProperties(_:)), symbol: "info.circle", in: .open)
            menu.command("Upload Files…", #selector(uploadSnowflakeStageFiles(_:)), symbol: "square.and.arrow.up", in: .transfer)
            menu.command("Download…", #selector(downloadSnowflakeStageFiles(_:)), symbol: "square.and.arrow.down", in: .transfer)
            menu.command("Load into Table…", #selector(loadSnowflakeStageFiles(_:)), symbol: "tray.and.arrow.down", in: .transfer)
            menu.command("Unload into Stage…", #selector(unloadSnowflakeRows(_:)), symbol: "tray.and.arrow.up", in: .transfer)
            menu.command("Edit Stage…", #selector(editSnowflakeStage(_:)), in: .manage)
            if node.values["directory_enabled"].map({ ["Y", "YES", "TRUE", "ON"].contains($0.uppercased()) }) == true {
                menu.command("Refresh Directory Table…", #selector(refreshSnowflakeDirectoryTable(_:)), in: .manage)
            }
        case .fileFormat:
            menu.command("File Format Properties", #selector(showSnowflakeFileFormatProperties(_:)), symbol: "doc.text", in: .open)
            menu.command("Edit File Format…", #selector(editSnowflakeFileFormat(_:)), in: .manage)
        case .table:
            if Self.snowflakeStage(of: node) != nil {
                menu.command("Browse Table Stage", #selector(browseSnowflakeStage(_:)), symbol: "tray.full", in: .manage)
            }
            menu.command("Load from Stage…", #selector(loadSnowflakeStageFiles(_:)), symbol: "tray.and.arrow.down", in: .transfer)
            menu.command("Unload to Stage…", #selector(unloadSnowflakeRows(_:)), symbol: "tray.and.arrow.up", in: .transfer)
        case .view:
            menu.command("Unload to Stage…", #selector(unloadSnowflakeRows(_:)), symbol: "tray.and.arrow.up", in: .transfer)
        default:
            break
        }
    }

    /// Opens a stage's row (a double-click) in the stage browser, and a file format's in its properties; true when it did.
    func openSnowflakeStageNode(_ node: RelationalExplorerNode, connection: RelationalOpenConnection) -> Bool {
        guard connection.snowflakeSession != nil else { return false }
        if let ref = Self.snowflakeFileFormat(of: node) {
            openSnowflakeStageProperties(.fileFormat(ref), on: connection)
            return true
        }
        guard SnowflakeExplorerKind(rawValue: node.kind) == .stage, let found = Self.snowflakeStage(of: node) else { return false }
        openSnowflakeStageBrowser(found.stage, info: found.info, on: connection)
        return true
    }

    // MARK: Opening tabs

    /// Opens a stage in the stage browser, or brings forward the tab that has it.
    @discardableResult
    func openSnowflakeStageBrowser(_ stage: SnowflakeStageLocation.Stage, info: SnowflakeStageInfo? = nil, folder: String = "",
                                   on connection: RelationalOpenConnection) -> SnowflakeStageBrowserModel {
        let browser = workspace.openTool(SnowflakeStageBrowserModel.identity(of: stage), in: connection) {
            SnowflakeStageBrowserModel(connection: connection, stage: stage, info: info, folder: folder)
        }
        if !folder.isEmpty, browser.folder != folder { browser.open(folder: folder) }
        return browser
    }

    /// Opens a stage's or a file format's properties, or brings forward the tab that has them.
    @discardableResult
    func openSnowflakeStageProperties(_ subject: SnowflakeStagePropertiesModel.Subject, on connection: RelationalOpenConnection) -> SnowflakeStagePropertiesModel {
        workspace.openTool(SnowflakeStagePropertiesModel.identity(of: subject), in: connection) {
            SnowflakeStagePropertiesModel(connection: connection, subject: subject)
        }
    }

    // MARK: Commands

    /// Tools ▸ Browse Stage, and the explorer's Browse Stage and Browse Table Stage: the stage selected in the explorer.
    @objc func browseSnowflakeStage(_ sender: Any?) {
        guard let target = snowflakeStageTarget else { return }
        openSnowflakeStageBrowser(target.stage, info: target.info, on: target.connection)
    }

    /// Tools ▸ Browse User Stage: the signed-in user's own stage, `@~`.
    @objc func browseSnowflakeUserStage(_ sender: Any?) {
        guard let connection = snowflakeConnectionInFront else { return }
        openSnowflakeStageBrowser(.user, on: connection)
    }

    /// Tools ▸ Stage Properties: DESCRIBE STAGE's properties of the stage selected, in a tab.
    @objc func showSnowflakeStageProperties(_ sender: Any?) {
        guard let target = snowflakeNamedStageTarget else { return }
        openSnowflakeStageProperties(.stage(target.ref), on: target.connection)
    }

    /// Tools ▸ New Stage…: a stage in the schema selected.
    @objc func newSnowflakeStage(_ sender: Any?) {
        guard let target = snowflakeSchemaTarget, Self.isWritable(target.connection) else { return }
        SnowflakeStageSheets.newStage(inDatabase: target.database, schema: target.schema, on: target.connection, over: window)
    }

    /// Tools ▸ Edit Stage…: the stage selected, read back and changed.
    @objc func editSnowflakeStage(_ sender: Any?) {
        guard let target = snowflakeNamedStageTarget, Self.isWritable(target.connection) else { return }
        SnowflakeStageSheets.editStage(target.ref, on: target.connection, over: window)
    }

    /// Tools ▸ Refresh Directory Table…: ALTER STAGE … REFRESH for the stage selected (from the browser, for the folder it
    /// shows), shown first.
    @objc func refreshSnowflakeDirectoryTable(_ sender: Any?) {
        guard let target = snowflakeStageTarget, case .named = target.stage else { return }
        let browser = snowflakeStageBrowser.flatMap { $0.stage == target.stage ? $0 : nil }
            ?? openSnowflakeStageBrowser(target.stage, info: target.info, on: target.connection)
        browser.refreshDirectoryTable()
    }

    /// Tools ▸ Upload Files…: files from this Mac into the stage browser's folder, or the top of the stage selected.
    @objc func uploadSnowflakeStageFiles(_ sender: Any?) {
        guard let target = snowflakeStageFileTarget else { return }
        uploadFiles(nil, to: target)
    }

    /// Tools ▸ Download…: the stage browser's selected files and folders (all of the folder with none selected), or
    /// everything in the stage selected.
    @objc func downloadSnowflakeStageFiles(_ sender: Any?) {
        guard let target = snowflakeStageFileTarget else { return }
        downloadFiles(target)
    }

    /// Tools ▸ Preview File…: the stage browser's selected file's first rows, in a console.
    @objc func previewSnowflakeStageFile(_ sender: Any?) {
        snowflakeStageBrowser?.preview()
    }

    /// Tools ▸ Remove from Stage…: REMOVE of the stage browser's selected files and folders, shown first.
    @objc func removeSnowflakeStageFiles(_ sender: Any?) {
        snowflakeStageBrowser?.removeChosen()
    }

    /// Tools ▸ File Format Properties: DESCRIBE FILE FORMAT's properties of the format selected, in a tab.
    @objc func showSnowflakeFileFormatProperties(_ sender: Any?) {
        guard let target = snowflakeFileFormatTarget else { return }
        openSnowflakeStageProperties(.fileFormat(target.ref), on: target.connection)
    }

    /// Tools ▸ New File Format…: a file format in the schema selected.
    @objc func newSnowflakeFileFormat(_ sender: Any?) {
        guard let target = snowflakeSchemaTarget, Self.isWritable(target.connection) else { return }
        SnowflakeFormatSheets.newFormat(inDatabase: target.database, schema: target.schema, on: target.connection, over: window)
    }

    /// Tools ▸ Edit File Format…: the file format selected, read back and changed.
    @objc func editSnowflakeFileFormat(_ sender: Any?) {
        guard let target = snowflakeFileFormatTarget, Self.isWritable(target.connection) else { return }
        SnowflakeFormatSheets.editFormat(target.ref, on: target.connection, over: window)
    }

    /// Table ▸ Load from Stage…, and the explorer's Load from Stage… and Load into Table…: COPY INTO a table from a stage.
    @objc func loadSnowflakeStageFiles(_ sender: Any?) {
        guard let target = snowflakeCopyTarget(unloading: false), Self.isWritable(target.connection) else { return }
        SnowflakeCopySheets.load(intoTable: target.table, stage: target.stage, path: target.path, files: target.files, database: target.database,
                                 schema: target.schema, on: target.connection, over: window)
    }

    /// Table ▸ Unload to Stage…, and the explorer's Unload to Stage… and Unload into Stage…: COPY INTO a stage from a
    /// table, a view or a query.
    @objc func unloadSnowflakeRows(_ sender: Any?) {
        guard let target = snowflakeCopyTarget(unloading: true), Self.isWritable(target.connection) else { return }
        SnowflakeCopySheets.unload(table: target.table, stage: target.stage, path: target.path, database: target.database, schema: target.schema,
                                   on: target.connection, over: window)
    }
}

/// What a COPY sheet starts with: the schema names resolve in, the table as typed, and the stage, folder and files.
struct SnowflakeCopyTarget {
    let connection: RelationalOpenConnection
    let database: String
    let schema: String
    var table: String
    var stage: SnowflakeStageChoice
    var path = ""
    var files: [String] = []
}
