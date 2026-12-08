import AppKit
import PuggleDBKit
import SwiftUI

// DynamoDB's windows show a PartiQL console's PartiQL, its items and its reviews with the shared relational views in
// PuggleDB/Relational. These are DynamoDB's names for them, and the adapters that hand items and PartiQL to them: a grid
// of items whose cells read as DynamoDB's values (numbers exact, every digit kept), and a review whose statements are
// PartiQL and run as the console runs them.

// MARK: Names

typealias DynamoDBResultsGrid = RelationalResultsGrid
typealias DynamoDBResultsGridModel = RelationalResultsGridModel
typealias DynamoDBPartiQLEditor = RelationalSQLEditor
typealias DynamoDBPartiQLTextView = RelationalSQLTextView
typealias DynamoDBPartiQLText = RelationalSQLText
typealias DynamoDBChange = RelationalChange
typealias DynamoDBChangeState = RelationalChangeState
/// Code to read and copy (Query Code): monospaced, with line numbers, not wrapped, never taking the keyboard.
typealias DynamoDBCodeText = PostgresCodeText

// MARK: The grid

extension RelationalResultsGridModel {
    /// What a cell of an item without the attribute shows on hover.
    static let dynamoDBMissingHelp = "The item has no such attribute"

    /// Reads cells as DynamoDB's values (`DynamoDBGridValues`), shows a cell of an item without the attribute empty
    /// (an attribute set to NULL shows NULL), and copies rows as DynamoDB writes them: PartiQL INSERTs, JSON objects
    /// without the attributes an item hasn't, and the shared CSV, TSV, Markdown and HTML.
    func useDynamoDB() {
        guard !(values is DynamoDBGridValues) else { return }
        values = DynamoDBGridValues()
        dialect = nil
        missingText = ""
        missingHelp = Self.dynamoDBMissingHelp
        insertsTitle = "PartiQL INSERT"
        rowsWriter = { request in
            switch request.format {
            case .sqlInsert:
                return DynamoDBGridValues.insertStatements(into: request.table?.name ?? "my_table", columns: request.columns, rows: request.rows)
                    .joined(separator: "\n")
            case .json:
                let items = request.rows.map { row in
                    DynamoDBItem(request.columns.indices.compactMap { index -> DynamoDBAttribute? in
                        guard row.indices.contains(index), let text = row[index] else { return nil }
                        let column = request.columns[index]
                        return DynamoDBAttribute(name: column.name, value: DynamoDBGridValues.value(fromCellText: text, type: column.type))
                    })
                }
                return DynamoDBPlainJSON.text(.list(items.map { .map($0) }), pretty: true)
            default:
                guard let format = RelationalRowsText.Format(rawValue: request.format.rawValue) else { return "" }
                return RelationalRowsText.text(columns: request.columns, rows: request.rows, format: format, includesHeader: request.includesHeader)
            }
        }
    }

    /// Shows items laid out in columns, the key attributes first and marked as keys; `table` names the table copied
    /// INSERTs go into.
    func show(_ items: DynamoDBItemColumns, table: String?, rowNumberOffset: Int = 0) {
        useDynamoDB()
        self.table = table.map { RelationalObjectRef(database: "", schema: "", name: $0) }
        let columns = items.columns.map { column in
            var grid = RelationalGridColumn(column: RelationalColumn(name: column.name, type: DynamoDBGridValues.columnType(column)))
            grid.isPrimaryKey = column.isKey
            return grid
        }
        let rows = items.rows.map { row in row.map { $0.map(DynamoDBItemColumns.cellText) } }
        show(columns: columns, rows: rows, rowNumberOffset: rowNumberOffset)
    }
}

// MARK: Reviews

/// The connection a review of PartiQL runs on: the DynamoDB connection, with what runs its statements (`perform`: a
/// console runs them as it runs any, logging each in its Output, and throws the first failure as a
/// `RelationalChange.Failure`). The review calls its statements PartiQL, colors them as PartiQL, and can stop them.
@MainActor
final class DynamoDBChangeRunner: RelationalChangeRunning {
    let connection: DynamoDBOpenConnection
    private let perform: (RelationalChange) async throws -> Void

    init(connection: DynamoDBOpenConnection, perform: @escaping (RelationalChange) async throws -> Void) {
        self.connection = connection
        self.perform = perform
    }

    var name: String { connection.name }
    var displayColor: ConnectionColor? { connection.color }
    var isReadOnly: Bool { connection.isReadOnly }
    var isConnected: Bool { connection.session != nil }
    var changeSyntax: any RelationalSyntax { DynamoDBPartiQLSyntax() }
    var changeLanguage: String { "PartiQL" }
    var stopsChanges: Bool { true }

    func runChange(_ change: RelationalChange) async throws {
        try await perform(change)
    }
}
