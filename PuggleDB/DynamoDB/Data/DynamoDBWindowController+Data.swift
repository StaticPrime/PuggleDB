import AppKit
import PuggleDBKit

/// The Data area of a DynamoDB window: import, export and copies of tables (`+Transfer`), backups, point-in-time
/// recovery and restores, and exports to and imports from Amazon S3 (`+Backups`); each can be saved as a task, and runs
/// in Operations.
///
/// The area joins the window through these hooks, which `DynamoDBWindowController` and its `+Explorer` gather:
/// - `dynamoDBDataMenuItems`: the Table menu's Copy Table To…, Back Up Table…, Backups, Point-in-Time Recovery…,
///   Export to Amazon S3…, Import from Amazon S3… and Exports and Imports, with no key equivalents. Import Items…,
///   Export Items…, Copy Table, Paste Tables… and Duplicate Table… are the menu bar's own items, which the area answers.
/// - `dynamoDBDataToolbarButtons`: Import, Export and Backups.
/// - `canPerformDynamoDBDataCommand(_:)` and `updateDynamoDBDataItem(_:)`: its commands' state and titles.
/// - `dynamoDBDataExplorerRows(under:connection:)`, `openDynamoDBDataNode(_:connection:)` and
///   `addDynamoDBDataItems(for:connection:to:)`: a connection's Backups and Exports and Imports rows, opening them, and
///   the context menu items for tables, connections and those rows.
///
/// The made-up account answers its requests in `SampleDynamoDB+Data.swift` (`dataAnswer`), and its offline checks are
/// `checkDynamoDBData` in `SelfTest+DynamoDBData.swift`.
extension DynamoDBWindowController {
    /// The area's name in its explorer rows' selections.
    static let dataArea = "data"

    static var dynamoDBDataMenuItems: [MenuBuilder.Extra] {
        [
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Copy Table To…", #selector(copyDynamoDBTablesTo(_:)), symbol: "doc.on.doc")),
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Back Up Table…", #selector(backUpDynamoDBTable(_:)), symbol: "archivebox")),
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Backups", #selector(showDynamoDBBackups(_:)))),
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Point-in-Time Recovery…", #selector(showDynamoDBPointInTimeRecovery(_:)),
                                                                        symbol: "clock.arrow.circlepath")),
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Export to Amazon S3…", #selector(exportDynamoDBTableToS3(_:)),
                                                                        symbol: "square.and.arrow.up.on.square")),
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Import from Amazon S3…", #selector(importDynamoDBTableFromS3(_:)),
                                                                        symbol: "square.and.arrow.down.on.square")),
            MenuBuilder.Extra(menu: .collection, item: MenuBuilder.item("Exports and Imports", #selector(showDynamoDBExportsAndImports(_:)))),
        ]
    }

    var dynamoDBDataToolbarButtons: [RelationalToolbarButton] {
        [
            RelationalToolbarButton(identifier: NSToolbarItem.Identifier("DynamoDBImport"), label: "Import", symbol: "square.and.arrow.down",
                                    toolTip: "Import items from a file into the selected table", action: #selector(importDocuments(_:))),
            RelationalToolbarButton(identifier: NSToolbarItem.Identifier("DynamoDBExport"), label: "Export", symbol: "square.and.arrow.up",
                                    toolTip: "Export the selected tables’ items to a file", action: #selector(exportDocuments(_:))),
            RelationalToolbarButton(identifier: NSToolbarItem.Identifier("DynamoDBBackups"), label: "Backups", symbol: "archivebox",
                                    toolTip: "The selected table’s backups and point-in-time recovery", action: #selector(showDynamoDBBackups(_:))),
        ]
    }

    func canPerformDynamoDBDataCommand(_ action: Selector) -> Bool? {
        canPerformTransferCommand(action) ?? canPerformBackupCommand(action)
    }

    func updateDynamoDBDataItem(_ menuItem: NSMenuItem) {
        updateTransferItem(menuItem)
    }

    /// Under a connection: Backups, and Exports and Imports.
    func dynamoDBDataExplorerRows(under parent: DynamoDBTreeSelection, connection: DynamoDBOpenConnection) -> [DynamoDBExplorerRow] {
        guard case .connection = parent, connection.session != nil else { return [] }
        return [
            DynamoDBExplorerRow(area: Self.dataArea, id: "backups", title: "Backups", symbol: "archivebox",
                                toolTip: "On-demand backups, and restores to a new table"),
            DynamoDBExplorerRow(area: Self.dataArea, id: "s3", title: "Exports and Imports", symbol: "shippingbox",
                                toolTip: "Exports to Amazon S3, and imports from it"),
        ]
    }

    func openDynamoDBDataNode(_ node: DynamoDBTreeSelection, connection: DynamoDBOpenConnection) -> Bool {
        guard case .areaRow(_, let table, let area, let id) = node, area == Self.dataArea else { return false }
        switch id {
        case "backups": openBackups(of: table, on: connection)
        case "s3": openExportsAndImports(of: table, on: connection)
        default: return false
        }
        return true
    }

    func addDynamoDBDataItems(for rows: [DynamoDBTreeSelection], connection: DynamoDBOpenConnection, to menu: DynamoDBExplorerMenu) {
        let tables = menu.tables
        if !tables.isEmpty {
            let many = tables.count > 1
            menu.command(many ? "Export \(tables.count) Tables…" : "Export Items…", #selector(exportDocuments(_:)), symbol: "square.and.arrow.up", in: .transfer)
            if !many {
                menu.command("Import Items…", #selector(importDocuments(_:)), symbol: "square.and.arrow.down", in: .transfer)
            }
            menu.command(many ? "Copy \(tables.count) Tables" : "Copy Table", #selector(copyCollections(_:)), symbol: "doc.on.clipboard", in: .transfer)
            menu.command(many ? "Copy \(tables.count) Tables To…" : "Copy Table To…", #selector(copyDynamoDBTablesTo(_:)), symbol: "doc.on.doc", in: .transfer)
            if !many {
                menu.command("Duplicate Table…", #selector(duplicateCollection(_:)), symbol: "plus.square.on.square", in: .transfer)
                menu.command("Export to Amazon S3…", #selector(exportDynamoDBTableToS3(_:)), symbol: "square.and.arrow.up.on.square", in: .transfer)
                menu.command("Back Up Table…", #selector(backUpDynamoDBTable(_:)), symbol: "archivebox", in: .manage)
                menu.command("Backups", #selector(showDynamoDBBackups(_:)), in: .manage)
                menu.command("Point-in-Time Recovery…", #selector(showDynamoDBPointInTimeRecovery(_:)), symbol: "clock.arrow.circlepath", in: .manage)
            }
            return
        }
        guard rows.count == 1 else { return }
        switch rows[0] {
        case .connection:
            menu.command("Paste Tables…", #selector(pasteCollections(_:)), symbol: "doc.on.clipboard", in: .transfer)
            menu.command("Import from Amazon S3…", #selector(importDynamoDBTableFromS3(_:)), symbol: "square.and.arrow.down.on.square", in: .transfer)
            menu.command("Backups", #selector(showDynamoDBBackups(_:)), symbol: "archivebox", in: .manage)
            menu.command("Exports and Imports", #selector(showDynamoDBExportsAndImports(_:)), symbol: "shippingbox", in: .manage)
        case .areaRow(_, _, let area, let id) where area == Self.dataArea:
            if id == "backups" {
                menu.command("Open Backups", #selector(showDynamoDBBackups(_:)), symbol: "archivebox", in: .open)
            } else if id == "s3" {
                menu.command("Open Exports and Imports", #selector(showDynamoDBExportsAndImports(_:)), symbol: "shippingbox", in: .open)
                menu.command("Export to Amazon S3…", #selector(exportDynamoDBTableToS3(_:)), symbol: "square.and.arrow.up.on.square", in: .transfer)
                menu.command("Import from Amazon S3…", #selector(importDynamoDBTableFromS3(_:)), symbol: "square.and.arrow.down.on.square", in: .transfer)
            }
        default:
            break
        }
    }
}
