import AppKit
import PuggleDBKit

/// The DynamoDB window's backups, restores and Amazon S3 transfers (the Data area): the Table menu's Back Up Table…,
/// Backups, Point-in-Time Recovery…, Export to Amazon S3…, Import from Amazon S3… and Exports and Imports. They act
/// on the table selected in the explorer (or the selected tab's table), or on the connection selected.
extension DynamoDBWindowController {
    /// Whether a backup or Amazon S3 command can run now; nil for a command that isn't one.
    func canPerformBackupCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(backUpDynamoDBTable(_:)):
            guard let connection = selectedConnection else { return false }
            return connection.session != nil && !connection.isReadOnly && selectedTable != nil
        case #selector(showDynamoDBPointInTimeRecovery(_:)):
            return selectedConnection?.session != nil && selectedTable != nil
        case #selector(showDynamoDBBackups(_:)), #selector(showDynamoDBExportsAndImports(_:)):
            return selectedConnection?.session != nil
        case #selector(exportDynamoDBTableToS3(_:)):
            guard let connection = selectedConnection else { return false }
            return connection.session != nil && !connection.isReadOnly && !(connection.tables ?? []).isEmpty
        case #selector(importDynamoDBTableFromS3(_:)):
            guard let connection = selectedConnection else { return false }
            return connection.session != nil && !connection.isReadOnly
        default:
            return nil
        }
    }

    /// Opens a connection's Backups tab, or a table's.
    @discardableResult
    func openBackups(of table: String?, on connection: DynamoDBOpenConnection) -> DynamoDBBackupsTabModel {
        workspace.open(identity: DynamoDBBackupsTabModel.identity(table), in: connection) {
            DynamoDBBackupsTabModel(connection: connection, table: table)
        }
    }

    /// Opens a connection's Exports and Imports tab, or a table's exports.
    @discardableResult
    func openExportsAndImports(of table: String?, on connection: DynamoDBOpenConnection) -> DynamoDBS3TabModel {
        workspace.open(identity: DynamoDBS3TabModel.identity(table), in: connection) {
            DynamoDBS3TabModel(connection: connection, table: table)
        }
    }

    /// The table Backups opens for: none when the explorer has the connection (or a row of its own) selected and the
    /// keyboard is there, else the selected table.
    private var backupsTable: String? {
        if let selection = workspace.treeSelection, selection.connectionID == selectedConnection?.id, selection.table == nil, !isTabContentFocused {
            return nil
        }
        return selectedTable
    }

    // MARK: Commands

    /// Table ▸ Back Up Table…: an on-demand backup of the selected table, in its Backups tab.
    @objc func backUpDynamoDBTable(_ sender: Any?) {
        guard let connection = selectedConnection, let table = selectedTable else { return }
        openBackups(of: table, on: connection).backUp(table)
    }

    /// Table ▸ Backups: the selected table's backups, or the connection's when no table is selected.
    @objc func showDynamoDBBackups(_ sender: Any?) {
        guard let connection = selectedConnection else { return }
        openBackups(of: backupsTable, on: connection)
    }

    /// Table ▸ Point-in-Time Recovery…: the selected table's Backups tab, which shows its recovery and its switch.
    @objc func showDynamoDBPointInTimeRecovery(_ sender: Any?) {
        guard let connection = selectedConnection, let table = selectedTable else { return }
        openBackups(of: table, on: connection)
    }

    /// Table ▸ Export to Amazon S3…: the selected table to a bucket.
    @objc func exportDynamoDBTableToS3(_ sender: Any?) {
        guard let connection = selectedConnection else { return }
        DynamoDBS3ExportSheet.show(connection: connection, table: selectedTable, over: window)
    }

    /// Table ▸ Import from Amazon S3…: a new table from a bucket's files, like the selected table when there is one.
    @objc func importDynamoDBTableFromS3(_ sender: Any?) {
        guard let connection = selectedConnection else { return }
        DynamoDBS3ImportSheet.show(connection: connection, over: window)
    }

    /// Table ▸ Exports and Imports: the connection's exports to and imports from Amazon S3.
    @objc func showDynamoDBExportsAndImports(_ sender: Any?) {
        guard let connection = selectedConnection else { return }
        openExportsAndImports(of: nil, on: connection)
    }
}
