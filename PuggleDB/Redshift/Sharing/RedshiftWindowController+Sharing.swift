import AppKit
import PuggleDBKit

/// The Sharing area of a Redshift window: external schemas and tables, and datashares on the producer's and the
/// consumer's side.
///
/// Two tools hold it: the Datashares tab (`RedshiftDatasharesModel`: the datashares this namespace shares and those it's
/// given, what each shares and who it's granted to) and a database's External Schemas tab
/// (`RedshiftExternalSchemasModel`: its external schemas, their tables, and a table's columns and partitions). The
/// explorer's Datashares folder (the Kit's `RedshiftSharingExplorer`) lists the datashares, and a double-click on one
/// opens it in the Datashares tab. Every change shows its SQL first, saying what each statement shares and with whom
/// (`RedshiftSharingReview`), and what Redshift warns about is shown, since a datashare's problems come as warnings.
///
/// Its commands are in the Connection menu (Datashares, External Schemas, New Datashare…, New External Schema…) and the
/// Tools menu (New External Table…, Set Table Properties…, Set File Format…), and in the explorer's menus for databases,
/// external schemas and tables, the Datashares folder, datashares and what they share; each works on what's selected in
/// the explorer, else on the tab in front. Nothing reads until it's asked: on Serverless every query is billed.
///
/// Its menu items, commands and explorer items join the window's through these hooks: `kindMenuItems` and
/// `canPerformAreaCommand` (RedshiftWindowController.swift), and `openExplorerNode` and `addExplorerItems` (`+Explorer`).
extension RedshiftWindowController {
    /// What the area adds to the menu bar: Connection ▸ Datashares, External Schemas, New Datashare… and New External
    /// Schema…, and Tools ▸ New External Table…, Set Table Properties… and Set File Format….
    static var redshiftSharingMenuItems: [MenuBuilder.Extra] {
        let connection: [NSMenuItem] = [
            .separator(),
            MenuBuilder.item("Datashares", #selector(showRedshiftDatashares(_:)), symbol: "shared.with.you"),
            MenuBuilder.item("External Schemas", #selector(showRedshiftExternalSchemas(_:)), symbol: "externaldrive.connected.to.line.below"),
            MenuBuilder.item("New Datashare…", #selector(newRedshiftDatashare(_:))),
            MenuBuilder.item("New External Schema…", #selector(newRedshiftExternalSchema(_:))),
        ]
        let tools: [NSMenuItem] = [
            .separator(),
            MenuBuilder.item("New External Table…", #selector(newRedshiftExternalTable(_:)), symbol: "tablecells.badge.ellipsis"),
            MenuBuilder.item("Set Table Properties…", #selector(setRedshiftExternalTableProperties(_:))),
            MenuBuilder.item("Set File Format…", #selector(setRedshiftExternalTableFileFormat(_:))),
        ]
        return connection.map { MenuBuilder.Extra(menu: .connection, item: $0) } + tools.map { MenuBuilder.Extra(menu: .tools, item: $0) }
    }

    /// Whether one of the area's commands can run now; nil for a command that isn't the area's.
    func canPerformRedshiftSharingCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(showRedshiftDatashares(_:)):
            return redshiftSharingConnection != nil
        case #selector(showRedshiftExternalSchemas(_:)):
            return redshiftSharingDatabase != nil
        case #selector(newRedshiftDatashare(_:)):
            return redshiftSharingConnection.map { Self.isWritable($0) } ?? false
        case #selector(newRedshiftExternalSchema(_:)):
            return redshiftSharingDatabase.map { Self.isWritable($0.connection) } ?? false
        case #selector(newRedshiftExternalTable(_:)):
            return redshiftExternalSchemaTarget.map { Self.isWritable($0.connection) } ?? false
        case #selector(setRedshiftExternalTableProperties(_:)), #selector(setRedshiftExternalTableFileFormat(_:)):
            return redshiftExternalTableTarget(sender: nil).map { Self.isWritable($0.connection) } ?? false
        case #selector(showRedshiftSharingItem(_:)), #selector(addToRedshiftDatashare(_:)), #selector(grantRedshiftDatashare(_:)), #selector(dropRedshiftDatashare(_:)),
             #selector(createRedshiftDatashareDatabase(_:)), #selector(grantRedshiftDatashareDatabase(_:)), #selector(removeFromRedshiftDatashare(_:)),
             #selector(dropRedshiftExternalSchema(_:)), #selector(setRedshiftExternalTableLocation(_:)), #selector(addRedshiftExternalPartitions(_:)):
            return true
        default:
            return nil
        }
    }

    // MARK: What the commands act on

    /// Whether the explorer has the say: its selection is used unless a tab's content has the keyboard.
    private var sharingExplorerLeads: Bool { workspace.selectedTab == nil || !isTabContentFocused }

    /// The signed-in Redshift connection the area's commands act on: the explorer's selection's, else the tab's in front,
    /// else the window's only one.
    var redshiftSharingConnection: RelationalOpenConnection? {
        if sharingExplorerLeads, let id = workspace.treeSelection?.connectionID, let connection = workspace.connection(id) {
            return connection.redshiftSession == nil ? nil : connection
        }
        if let connection = workspace.frontConnection, connection.redshiftSession != nil { return connection }
        let signedIn = workspace.connections.filter { $0.redshiftSession != nil }
        return signedIn.count == 1 ? signedIn.first : nil
    }

    /// The database External Schemas and New External Schema… work in: the explorer's selection's, else the External
    /// Schemas tab's in front, else the connection's own.
    var redshiftSharingDatabase: (connection: RelationalOpenConnection, database: String)? {
        if let tool = workspace.selectedTab?.model as? RedshiftExternalSchemasModel, !sharingExplorerLeads || workspace.treeSelection == nil,
           tool.connection.redshiftSession != nil {
            return (tool.connection, tool.database)
        }
        guard let connection = redshiftSharingConnection else { return nil }
        if sharingExplorerLeads, let selection = workspace.treeSelection, selection.connectionID == connection.id, let database = selection.database,
           !database.isEmpty {
            return (connection, database)
        }
        if let tab = workspace.selectedTab, tab.connection === connection, let database = tab.database, !database.isEmpty { return (connection, database) }
        let own = connection.redshiftSession?.defaultDatabase ?? ""
        return own.isEmpty ? nil : (connection, own)
    }

    /// The external schema New External Table… makes a table in: the one selected in the explorer (or the schema an
    /// external table selected is in), else the External Schemas tab's selected one.
    var redshiftExternalSchemaTarget: (connection: RelationalOpenConnection, database: String, schema: String)? {
        if sharingExplorerLeads, let (connection, node) = explorerNode, connection.redshiftSession != nil, let found = Self.redshiftExternalSchema(of: node) {
            return (connection, found.database, found.schema)
        }
        if let tool = workspace.selectedTab?.model as? RedshiftExternalSchemasModel, tool.connection.redshiftSession != nil, let schema = tool.selectedSchema {
            return (tool.connection, tool.database, schema.name)
        }
        return nil
    }

    /// The external table Set Table Properties… and Set File Format… act on: the explorer row a menu item was made for,
    /// else the one selected in the explorer, else the External Schemas tab's selected table, with that tab, which has
    /// read the table already.
    func redshiftExternalTableTarget(sender: Any?) -> (connection: RelationalOpenConnection, table: RelationalObjectRef, tool: RedshiftExternalSchemasModel?)? {
        if let target = (sender as? NSMenuItem)?.representedObject as? RedshiftSharingMenuTarget, let connection = workspace.connection(target.connectionID) {
            guard connection.redshiftSession != nil, let table = Self.redshiftExternalTable(of: target.node) else { return nil }
            return (connection, table, nil)
        }
        if sharingExplorerLeads, let (connection, node) = explorerNode, connection.redshiftSession != nil, let table = Self.redshiftExternalTable(of: node) {
            return (connection, table, nil)
        }
        if let tool = workspace.selectedTab?.model as? RedshiftExternalSchemasModel, tool.connection.redshiftSession != nil, let table = tool.selectedTable {
            return (tool.connection, RelationalObjectRef(database: tool.database, schema: table.schema, name: table.name), tool)
        }
        return nil
    }

    /// The external schema a node is, or the one an external table it is is in.
    static func redshiftExternalSchema(of node: RelationalExplorerNode) -> (database: String, schema: String)? {
        if let table = redshiftExternalTable(of: node) { return (table.database, table.schema) }
        guard node.kind == RelationalExplorerKinds.schema, node.values["type"]?.lowercased() == "external", let database = node.database else { return nil }
        if case .schema(_, let name)? = node.target { return (database, name) }
        return (database, node.values["schema"] ?? node.title)
    }

    /// The external table a node is.
    static func redshiftExternalTable(of node: RelationalExplorerNode) -> RelationalObjectRef? {
        guard case .object(let ref, .externalTable)? = node.target else { return nil }
        return ref
    }

    /// Whether a database node is made from a datashare.
    static func isRedshiftSharedDatabase(_ node: RelationalExplorerNode) -> Bool {
        node.kind == RelationalExplorerKinds.database && node.values["type"]?.lowercased() == "shared"
    }

    /// The node an explorer menu item was made for (its represented object), else the one selected, with its connection.
    private func redshiftSharingMenuTarget(sender: Any?) -> (connection: RelationalOpenConnection, node: RelationalExplorerNode)? {
        if let target = (sender as? NSMenuItem)?.representedObject as? RedshiftSharingMenuTarget, let connection = workspace.connection(target.connectionID) {
            return (connection, target.node)
        }
        return explorerNode
    }

    // MARK: The explorer

    /// The area's items in the explorer's menu for a row: a database's (External Schemas, New External Schema…, New
    /// Datashare…, and for one made from a datashare Grant Usage…), an external schema's (Show in External Schemas, New
    /// External Table…, Drop External Schema…), an external table's (Show Partitions, Set Location…, Set Table
    /// Properties…, Set File Format…, Add Partitions…), the Datashares folder's (Show Datashares, New Datashare…), a
    /// datashare's (Show in Datashares, and Add Objects…, Grant Usage… and Drop… for one this namespace shares, or Create
    /// Database… or Grant Usage… for one it's given), and what a datashare shares (Remove from Datashare…).
    func addRedshiftSharingItems(for node: RelationalExplorerNode, connection: RelationalOpenConnection, to menu: RelationalExplorerMenu) {
        guard connection.redshiftSession != nil else { return }
        let target = RedshiftSharingMenuTarget(connectionID: connection.id, node: node)
        func command(_ title: String, _ action: Selector, symbol: String? = nil, in group: RelationalExplorerMenuGroup) {
            menu.command(title, action, symbol: symbol, in: group, representedObject: target)
        }
        let writable = Self.isWritable(connection)
        if Self.redshiftExternalTable(of: node) != nil {
            command("Show Partitions", #selector(showRedshiftSharingItem(_:)), symbol: "square.grid.3x1.below.line.grid.1x2", in: .open)
            if writable {
                command("Set Location…", #selector(setRedshiftExternalTableLocation(_:)), symbol: "folder", in: .manage)
                command("Set Table Properties…", #selector(setRedshiftExternalTableProperties(_:)), in: .manage)
                command("Set File Format…", #selector(setRedshiftExternalTableFileFormat(_:)), in: .manage)
                command("Add Partitions…", #selector(addRedshiftExternalPartitions(_:)), in: .manage)
            }
            return
        }
        if Self.redshiftExternalSchema(of: node) != nil {
            command("Show in External Schemas", #selector(showRedshiftSharingItem(_:)), symbol: "externaldrive.connected.to.line.below", in: .open)
            if writable {
                command("New External Table…", #selector(newRedshiftExternalTable(_:)), symbol: "tablecells.badge.ellipsis", in: .create)
                command("Drop External Schema…", #selector(dropRedshiftExternalSchema(_:)), in: .remove)
            }
            return
        }
        switch node.kind {
        case RelationalExplorerKinds.database:
            command("External Schemas", #selector(showRedshiftSharingItem(_:)), symbol: "externaldrive.connected.to.line.below", in: .open)
            if writable {
                command("New External Schema…", #selector(newRedshiftExternalSchema(_:)), in: .create)
                if Self.isRedshiftSharedDatabase(node) {
                    command("Grant Usage on Shared Database…", #selector(grantRedshiftDatashareDatabase(_:)), symbol: "person.badge.plus", in: .manage)
                } else {
                    command("New Datashare…", #selector(newRedshiftDatashare(_:)), symbol: "shared.with.you", in: .create)
                }
            }
        case RedshiftSharingExplorer.foldersKind:
            command("Show Datashares", #selector(showRedshiftSharingItem(_:)), symbol: "shared.with.you", in: .open)
            if writable { command("New Datashare…", #selector(newRedshiftDatashare(_:)), symbol: "plus", in: .create) }
        case RedshiftSharingExplorer.datashareKind:
            guard let share = RedshiftSharingExplorer.share(of: node) else { return }
            command("Show in Datashares", #selector(showRedshiftSharingItem(_:)), symbol: "shared.with.you", in: .open)
            guard writable else { return }
            if share.direction == .outbound {
                command("Add to Datashare…", #selector(addToRedshiftDatashare(_:)), symbol: "plus", in: .manage)
                command("Grant Usage…", #selector(grantRedshiftDatashare(_:)), symbol: "person.badge.plus", in: .manage)
                command("Drop Datashare…", #selector(dropRedshiftDatashare(_:)), in: .remove)
            } else if share.consumerDatabase.isEmpty {
                command("Create Database from Datashare…", #selector(createRedshiftDatashareDatabase(_:)), symbol: "cylinder", in: .create)
            } else {
                command("Grant Usage on Shared Database…", #selector(grantRedshiftDatashareDatabase(_:)), symbol: "person.badge.plus", in: .manage)
            }
        case RedshiftSharingExplorer.objectKind:
            guard let found = RedshiftSharingExplorer.object(of: node) else { return }
            command("Show in Datashares", #selector(showRedshiftSharingItem(_:)), symbol: "shared.with.you", in: .open)
            if writable, found.direction == .outbound, found.object.object != nil {
                command("Remove from Datashare…", #selector(removeFromRedshiftDatashare(_:)), in: .remove)
            }
        default:
            break
        }
    }

    /// Opens a datashare's row (a double-click), the Datashares folder's, or a shared object's in the Datashares tab; true
    /// when it did.
    func openRedshiftSharingNode(_ node: RelationalExplorerNode, connection: RelationalOpenConnection) -> Bool {
        guard connection.redshiftSession != nil else { return false }
        switch node.kind {
        case RedshiftSharingExplorer.foldersKind:
            openRedshiftDatashares(on: connection)
        case RedshiftSharingExplorer.datashareKind:
            openRedshiftDatashares(on: connection, selecting: RedshiftSharingExplorer.share(of: node)?.id)
        case RedshiftSharingExplorer.objectKind:
            openRedshiftDatashares(on: connection, selecting: Self.redshiftShareID(ofObject: node))
        default:
            return false
        }
        return true
    }

    /// The id of the datashare a shared object's node is under.
    private static func redshiftShareID(ofObject node: RelationalExplorerNode) -> String? {
        guard let share = node.values["share"], let direction = node.values["direction"] else { return nil }
        return direction + ":" + (node.values["producerNamespace"] ?? "") + ":" + share
    }

    // MARK: Opening the tools

    /// Opens the Datashares tab, or brings it forward, selecting a datashare by its id once it's read.
    @discardableResult
    func openRedshiftDatashares(on connection: RelationalOpenConnection, selecting shareID: String? = nil) -> RedshiftDatasharesModel {
        let model = workspace.openTool(RedshiftDatasharesModel.identity, in: connection) { RedshiftDatasharesModel(connection: connection) }
        if let shareID { model.select(shareID) }
        return model
    }

    /// Opens a database's External Schemas tab, or brings it forward, selecting a schema (and a table in it) once they're
    /// read.
    @discardableResult
    func openRedshiftExternalSchemas(in database: String, on connection: RelationalOpenConnection, selecting schema: String? = nil,
                                     table: String? = nil) -> RedshiftExternalSchemasModel {
        let model = workspace.openTool(RedshiftExternalSchemasModel.identity(database: database), in: connection) {
            RedshiftExternalSchemasModel(connection: connection, database: database)
        }
        if let schema { model.select(schema: schema, table: table) }
        return model
    }

    // MARK: Commands

    /// Connection ▸ Datashares.
    @objc func showRedshiftDatashares(_ sender: Any?) {
        guard let connection = redshiftSharingConnection else { return }
        openRedshiftDatashares(on: connection)
    }

    /// Connection ▸ External Schemas: the selected database's.
    @objc func showRedshiftExternalSchemas(_ sender: Any?) {
        guard let target = redshiftSharingDatabase else { return }
        openRedshiftExternalSchemas(in: target.database, on: target.connection)
    }

    /// The explorer's Show… items: the tab that shows the row's datashare, external schema or table.
    @objc func showRedshiftSharingItem(_ sender: Any?) {
        guard let (connection, node) = redshiftSharingMenuTarget(sender: sender), connection.redshiftSession != nil else { return }
        if let table = Self.redshiftExternalTable(of: node) {
            openRedshiftExternalSchemas(in: table.database, on: connection, selecting: table.schema, table: table.name)
        } else if let schema = Self.redshiftExternalSchema(of: node) {
            openRedshiftExternalSchemas(in: schema.database, on: connection, selecting: schema.schema)
        } else if node.kind == RelationalExplorerKinds.database, let database = node.database {
            openRedshiftExternalSchemas(in: database, on: connection)
        } else if !openRedshiftSharingNode(node, connection: connection) {
            openRedshiftDatashares(on: connection)
        }
    }

    /// Connection ▸ New Datashare…, and the explorer's: sharing from the database selected.
    @objc func newRedshiftDatashare(_ sender: Any?) {
        let picked = redshiftSharingMenuTarget(sender: sender)
        guard let connection = picked?.connection ?? redshiftSharingConnection, Self.isWritable(connection) else { return }
        let database = picked?.node.kind == RelationalExplorerKinds.database ? picked?.node.database : redshiftSharingDatabase?.database
        RedshiftDatashareForms.newDatashare(on: connection, database: database, over: window) { [weak self] warnings in
            self?.redshiftSharingDone(warnings, on: connection, datashares: true)
        }
    }

    /// Connection ▸ New External Schema…, and the explorer's: in the database selected.
    @objc func newRedshiftExternalSchema(_ sender: Any?) {
        let picked = redshiftSharingMenuTarget(sender: sender)
        let target: (connection: RelationalOpenConnection, database: String)?
        if let picked, picked.node.kind == RelationalExplorerKinds.database, let database = picked.node.database {
            target = (picked.connection, database)
        } else {
            target = redshiftSharingDatabase
        }
        guard let target, Self.isWritable(target.connection) else { return }
        if let tool = workspace.tab(RedshiftExternalSchemasModel.identity(database: target.database), in: target.connection)?.model as? RedshiftExternalSchemasModel {
            tool.newSchema()
            return
        }
        RedshiftExternalForms.newSchema(in: target.database, on: target.connection, over: window) { [weak self] warnings, _ in
            self?.redshiftSharingDone(warnings, on: target.connection, externalSchemasIn: target.database)
        }
    }

    /// Tools ▸ New External Table…, and the explorer's: in the external schema selected. The database's external schemas
    /// are read first, for the schemas a table can be made in.
    @objc func newRedshiftExternalTable(_ sender: Any?) {
        let picked = redshiftSharingMenuTarget(sender: sender).flatMap { found in
            Self.redshiftExternalSchema(of: found.node).map { (connection: found.connection, database: $0.database, schema: $0.schema) }
        }
        guard let target = picked ?? redshiftExternalSchemaTarget, Self.isWritable(target.connection), let session = target.connection.redshiftSession else { return }
        let dialect = RedshiftExternalForms.dialect(target.connection)
        Task { [weak self] in
            do {
                let read = try await RedshiftSharingCatalog(session: session, database: target.database, dialect: dialect).externalSchemas()
                let schemas = read.value.filter { $0.source == .dataCatalog || $0.source == .hiveMetastore }.map(\.name)
                guard let self else { return }
                guard schemas.contains(target.schema) else {
                    tell("External tables can’t be made in \(target.schema)",
                         "External tables are made in schemas that read the AWS Glue Data Catalog or a Hive metastore.", over: window)
                    return
                }
                RedshiftExternalForms.newTable(in: target.schema, schemas: schemas, database: target.database, on: target.connection, over: window) { [weak self] warnings, _ in
                    self?.redshiftSharingDone(warnings, on: target.connection, externalSchemasIn: target.database)
                }
            } catch {
                if target.connection.noteFailure(error) { return }
                tell("Couldn’t read the external schemas", OpenConnection.message(error), over: self?.window)
            }
        }
    }

    /// The explorer's Drop External Schema…: read first, for its source and its database in the data catalog.
    @objc func dropRedshiftExternalSchema(_ sender: Any?) {
        guard let (connection, node) = redshiftSharingMenuTarget(sender: sender), Self.isWritable(connection), let session = connection.redshiftSession,
              let target = Self.redshiftExternalSchema(of: node) else { return }
        let dialect = RedshiftExternalForms.dialect(connection)
        Task { [weak self] in
            do {
                let read = try await RedshiftSharingCatalog(session: session, database: target.database, dialect: dialect).externalSchemas()
                let schema = read.value.first { RedshiftSharingNames.same($0.name, target.schema) }
                    ?? RedshiftExternalSchemaInfo(name: target.schema, kindNumber: 0)
                guard let self else { return }
                RedshiftExternalForms.dropSchemas([schema], in: target.database, on: connection, over: window) { [weak self] warnings in
                    self?.redshiftSharingDone(warnings, on: connection, externalSchemasIn: target.database)
                }
            } catch {
                if connection.noteFailure(error) { return }
                tell("Couldn’t read the external schema", OpenConnection.message(error), over: self?.window)
            }
        }
    }

    /// The explorer's Set Location… for an external table: its location is read first.
    @objc func setRedshiftExternalTableLocation(_ sender: Any?) {
        guard let (connection, node) = redshiftSharingMenuTarget(sender: sender), Self.isWritable(connection), let session = connection.redshiftSession,
              let table = Self.redshiftExternalTable(of: node) else { return }
        let dialect = RedshiftExternalForms.dialect(connection)
        Task { [weak self] in
            do {
                let read = try await RedshiftSharingCatalog(session: session, database: table.database, dialect: dialect).externalTables(inSchema: table.schema)
                let current = read.value.first { RedshiftSharingNames.same($0.name, table.name) }?.location ?? ""
                guard let self else { return }
                RedshiftExternalForms.setLocation(of: table, current: current, on: connection, over: window) { [weak self] warnings in
                    self?.redshiftSharingDone(warnings, on: connection, externalSchemasIn: table.database)
                }
            } catch {
                if connection.noteFailure(error) { return }
                tell("Couldn’t read the external table", OpenConnection.message(error), over: self?.window)
            }
        }
    }

    /// Tools ▸ Set Table Properties…, and the explorer's for an external table: the External Schemas tab's selected table
    /// with the properties it read, else the table's properties read first.
    @objc func setRedshiftExternalTableProperties(_ sender: Any?) {
        guard let target = redshiftExternalTableTarget(sender: sender), Self.isWritable(target.connection) else { return }
        if let tool = target.tool {
            tool.setProperties()
            return
        }
        readRedshiftExternalTable(target.table, on: target.connection) { [weak self] info in
            guard let self else { return }
            RedshiftExternalForms.setProperties(of: target.table, current: info.parameters, on: target.connection, over: window) { [weak self] warnings in
                self?.redshiftSharingDone(warnings, on: target.connection, externalSchemasIn: target.table.database)
            }
        }
    }

    /// Tools ▸ Set File Format…, and the explorer's for an external table: the External Schemas tab's selected table with
    /// the format it read, else the table's format read first.
    @objc func setRedshiftExternalTableFileFormat(_ sender: Any?) {
        guard let target = redshiftExternalTableTarget(sender: sender), Self.isWritable(target.connection) else { return }
        if let tool = target.tool {
            tool.setFileFormat()
            return
        }
        readRedshiftExternalTable(target.table, on: target.connection) { [weak self] info in
            guard let self else { return }
            RedshiftExternalForms.setFileFormat(of: target.table, current: info.fileFormat, on: target.connection, over: window) { [weak self] warnings in
                self?.redshiftSharingDone(warnings, on: target.connection, externalSchemasIn: target.table.database)
            }
        }
    }

    /// Reads an external table's row of SVV_EXTERNAL_TABLES and hands it on, or says why it couldn't.
    private func readRedshiftExternalTable(_ table: RelationalObjectRef, on connection: RelationalOpenConnection,
                                           then body: @escaping @MainActor (RedshiftExternalTableInfo) -> Void) {
        guard let session = connection.redshiftSession else { return }
        let dialect = RedshiftExternalForms.dialect(connection)
        Task { [weak self] in
            do {
                let read = try await RedshiftSharingCatalog(session: session, database: table.database, dialect: dialect).externalTables(inSchema: table.schema)
                guard let self else { return }
                guard let info = read.value.first(where: { RedshiftSharingNames.same($0.name, table.name) }) else {
                    tell("\(table.name) isn’t there", "\(table.schema) has no external table \(table.name) now. Refresh the explorer to see its tables.", over: window)
                    return
                }
                body(info)
            } catch {
                if connection.noteFailure(error) { return }
                tell("Couldn’t read the external table", OpenConnection.message(error), over: self?.window)
            }
        }
    }

    /// The explorer's Add Partitions…: the table's partition columns and location are read first.
    @objc func addRedshiftExternalPartitions(_ sender: Any?) {
        guard let (connection, node) = redshiftSharingMenuTarget(sender: sender), Self.isWritable(connection), let session = connection.redshiftSession,
              let table = Self.redshiftExternalTable(of: node) else { return }
        let dialect = RedshiftExternalForms.dialect(connection)
        Task { [weak self] in
            do {
                let catalog = RedshiftSharingCatalog(session: session, database: table.database, dialect: dialect)
                let keys = RedshiftExternalTables.partitionKeys(of: try await catalog.externalColumns(of: table).value)
                guard let self else { return }
                guard !keys.isEmpty else {
                    tell("\(table.name) isn’t partitioned", "It reads every file at its location, so it has no partitions to add.", over: window)
                    return
                }
                let location = try await catalog.externalTables(inSchema: table.schema).value.first { RedshiftSharingNames.same($0.name, table.name) }?.location ?? ""
                let done: ([String]) -> Void = { [weak self] warnings in self?.redshiftSharingDone(warnings, on: connection, externalSchemasIn: table.database) }
                RedshiftExternalForms.addPartitions(to: table, keys: keys, tableLocation: location, on: connection, over: window, onPartlyApplied: done, onDone: done)
            } catch {
                if connection.noteFailure(error) { return }
                tell("Couldn’t read the external table", OpenConnection.message(error), over: self?.window)
            }
        }
    }

    /// The explorer's Add to Datashare…: what it shares and who it's granted to are read first.
    @objc func addToRedshiftDatashare(_ sender: Any?) {
        guard let (connection, share) = redshiftDatashareTarget(sender), share.direction == .outbound, let session = connection.redshiftSession else { return }
        let database = RedshiftDatashareForms.database(of: share, on: connection)
        let dialect = RedshiftDatashareForms.dialect(connection)
        Task { [weak self] in
            do {
                let catalog = RedshiftSharingCatalog(session: session, database: database, dialect: dialect)
                let objects = try await catalog.objects(of: share).value
                let consumers = try await catalog.consumers(of: share.name).value
                guard let self else { return }
                RedshiftDatashareForms.addObjects(to: share, shared: objects, consumers: consumers, on: connection, over: window) { [weak self] warnings in
                    self?.redshiftSharingDone(warnings, on: connection, datashares: true)
                }
            } catch {
                if connection.noteFailure(error) { return }
                tell("Couldn’t read the datashare", OpenConnection.message(error), over: self?.window)
            }
        }
    }

    /// The explorer's Grant Usage… for a datashare this namespace shares.
    @objc func grantRedshiftDatashare(_ sender: Any?) {
        guard let (connection, share) = redshiftDatashareTarget(sender), share.direction == .outbound else { return }
        RedshiftDatashareForms.grantUsage(on: share, on: connection, over: window) { [weak self] warnings in
            self?.redshiftSharingDone(warnings, on: connection, datashares: true)
        }
    }

    /// The explorer's Drop Datashare….
    @objc func dropRedshiftDatashare(_ sender: Any?) {
        guard let (connection, share) = redshiftDatashareTarget(sender), share.direction == .outbound else { return }
        RedshiftDatashareForms.drop(share, on: connection, over: window) { [weak self] warnings in
            self?.redshiftSharingDone(warnings, on: connection, datashares: true)
        }
    }

    /// The explorer's Create Database from Datashare… for a datashare given to this namespace.
    @objc func createRedshiftDatashareDatabase(_ sender: Any?) {
        guard let (connection, share) = redshiftDatashareTarget(sender), share.direction == .inbound, share.consumerDatabase.isEmpty else { return }
        RedshiftDatashareForms.createDatabase(from: share, on: connection, over: window) { [weak self] warnings, _ in
            self?.redshiftSharingDone(warnings, on: connection, datashares: true, databases: true)
        }
    }

    /// The explorer's Grant Usage on Shared Database…, for a database made from a datashare (or the datashare it's made
    /// from).
    @objc func grantRedshiftDatashareDatabase(_ sender: Any?) {
        guard let (connection, node) = redshiftSharingMenuTarget(sender: sender), Self.isWritable(connection) else { return }
        let database: String?
        if Self.isRedshiftSharedDatabase(node) {
            database = node.database
        } else {
            database = RedshiftSharingExplorer.share(of: node).map(\.consumerDatabase)
        }
        guard let database, !database.isEmpty else { return }
        RedshiftDatashareForms.grantDatabaseUsage(database, on: connection, over: window) { [weak self] warnings in
            self?.redshiftSharingDone(warnings, on: connection)
        }
    }

    /// The explorer's Remove from Datashare… for something a datashare shares: what it shares is read first, so a schema
    /// goes after what's in it.
    @objc func removeFromRedshiftDatashare(_ sender: Any?) {
        guard let (connection, node) = redshiftSharingMenuTarget(sender: sender), Self.isWritable(connection), let session = connection.redshiftSession,
              let found = RedshiftSharingExplorer.object(of: node), found.direction == .outbound, let object = found.object.object else { return }
        let dialect = RedshiftDatashareForms.dialect(connection)
        Task { [weak self] in
            do {
                let shares = try await RedshiftSharingCatalog(session: session, database: RedshiftDatashareForms.ownDatabase(connection), dialect: dialect).datashares()
                guard let share = shares.value.first(where: { $0.direction == .outbound && $0.name == found.share }) else { return }
                let catalog = RedshiftSharingCatalog(session: session, database: RedshiftDatashareForms.database(of: share, on: connection), dialect: dialect)
                let shared = try await catalog.objects(of: share).value
                guard let self else { return }
                RedshiftDatashareForms.remove([object], from: share, shared: shared, on: connection, over: window) { [weak self] warnings in
                    self?.redshiftSharingDone(warnings, on: connection, datashares: true)
                }
            } catch {
                if connection.noteFailure(error) { return }
                tell("Couldn’t read the datashare", OpenConnection.message(error), over: self?.window)
            }
        }
    }

    /// A datashare's row a menu item was made for, as its node holds it, on a connection that can change it.
    private func redshiftDatashareTarget(_ sender: Any?) -> (connection: RelationalOpenConnection, share: RedshiftDatashareInfo)? {
        guard let (connection, node) = redshiftSharingMenuTarget(sender: sender), Self.isWritable(connection),
              let share = RedshiftSharingExplorer.share(of: node) else { return nil }
        return (connection, share)
    }

    // MARK: After a change

    /// A change made from the explorer or the menu bar: what Redshift warned about is shown in the tab that shows it, or
    /// in an alert when that tab isn't open, and what the change touched is read again.
    private func redshiftSharingDone(_ warnings: [String], on connection: RelationalOpenConnection, datashares: Bool = false, databases: Bool = false,
                                     externalSchemasIn database: String? = nil) {
        var shownIn: [String] = []
        if datashares, let tool = workspace.tab(RedshiftDatasharesModel.identity, in: connection)?.model as? RedshiftDatasharesModel {
            tool.keepWarnings(warnings)
            shownIn = warnings
        }
        if let database, let tool = workspace.tab(RedshiftExternalSchemasModel.identity(database: database), in: connection)?.model as? RedshiftExternalSchemasModel {
            tool.keepWarnings(warnings)
            shownIn = warnings
        }
        if datashares || databases {
            redshiftSharingChanged(on: connection, datashares: datashares, databases: databases)
        }
        if let database { redshiftSharingChanged(on: connection, externalSchemasIn: database) }
        let unshown = warnings.filter { !shownIn.contains($0) }
        if !unshown.isEmpty {
            tell(unshown.count == 1 ? "Redshift warned" : "Redshift sent \(unshown.count) warnings", unshown.joined(separator: "\n\n"), over: window)
        }
    }

    /// Datashares changed: the Datashares tab and the explorer's Datashares folder read them again, and after a database
    /// was made from one, the databases are read again too.
    func redshiftSharingChanged(on connection: RelationalOpenConnection, datashares: Bool, databases: Bool = false) {
        if datashares {
            (workspace.tab(RedshiftDatasharesModel.identity, in: connection)?.model as? RedshiftDatasharesModel)?.refresh()
            explorer.forgetSubtree(of: RedshiftSharingExplorer.folder.id, in: connection)
        }
        if databases { explorer.noteDatabasesChanged(on: connection) }
    }

    /// A database's external schemas or tables changed: its External Schemas tab and its part of the explorer read them
    /// again.
    func redshiftSharingChanged(on connection: RelationalOpenConnection, externalSchemasIn database: String) {
        (workspace.tab(RedshiftExternalSchemasModel.identity(database: database), in: connection)?.model as? RedshiftExternalSchemasModel)?.refresh()
        explorer.noteCatalogChange(on: connection, database: database)
    }
}

/// What an explorer menu item of the Sharing area acts on: the row it was made for.
struct RedshiftSharingMenuTarget {
    let connectionID: ConnectionProfile.ID
    let node: RelationalExplorerNode
}
