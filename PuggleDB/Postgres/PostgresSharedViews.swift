import AppKit
import PuggleDBKit
import SwiftUI

// PostgreSQL’s windows show their rows, SQL, builder, plans, chrome and change sheets with the shared relational views
// in PuggleDB/Relational. These are PostgreSQL’s names for them, so its code (and the self-tests, and Redis’s tools,
// which use the chrome) reads as before, and the adapters that hand PostgreSQL’s models and values to them.

// MARK: Names

typealias PostgresResultsGrid = RelationalResultsGrid
typealias PostgresResultsGridModel = RelationalResultsGridModel
typealias PostgresGridColumn = RelationalGridColumn
typealias PostgresGridRow = RelationalGridRow
typealias PostgresGridSort = RelationalGridSort
typealias PostgresGridSortRequest = RelationalGridSortRequest
typealias PostgresGridStyle = RelationalGridStyle
typealias PostgresValueEditor = RelationalValueEditor
typealias PostgresValueEdit = RelationalValueEdit
typealias PostgresColumnDrag = RelationalColumnDrag
typealias PostgresRecordView = RelationalRecordView
typealias PostgresChangesPreview = RelationalChangesPreview
typealias PostgresQueryBuilderPanel = RelationalQueryBuilderPanel
typealias PostgresBuilderParts = RelationalBuilderParts
typealias PostgresBuilderPart = RelationalBuilderPart
typealias PostgresBuilderDropTarget = RelationalBuilderDropTarget
typealias PostgresSQLEditor = RelationalSQLEditor
typealias PostgresSQLTextView = RelationalSQLTextView
typealias PostgresToolHeader<Trailing: View> = RelationalToolHeader<Trailing>
typealias PostgresObjectHeader<Trailing: View> = RelationalToolHeader<Trailing>
typealias PostgresToolFilterBar<Content: View> = RelationalToolFilterBar<Content>
typealias PostgresStatusBar<Content: View> = RelationalStatusBar<Content>
typealias PostgresSearchField = RelationalSearchField
typealias PostgresBadge = RelationalBadge
typealias PostgresChange = RelationalChange
typealias PostgresChangeOption = RelationalChangeOption
typealias PostgresChangeState = RelationalChangeState
typealias PostgresSheet = RelationalSheet
typealias PostgresReviewSheet = RelationalReviewSheet
typealias PostgresReviewPane = RelationalReviewPane
typealias PostgresReviewButtons = RelationalReviewButtons
typealias PostgresFormFlow = RelationalFormFlow

// MARK: The grid

extension RelationalResultsGridModel {
    /// The table the rows come from, as PostgreSQL’s code names it.
    var relation: PGRelationRef? {
        get { table.map(PGRelationRef.init(relational:)) }
        set { table = newValue?.relational }
    }

    /// Reads values as PostgreSQL’s (`PGValues`), writes its SQL, and copies rows exactly as `PGRowsText` does.
    func usePostgreSQL() {
        guard !(values is PostgresValueSemantics) else { return }
        values = PostgresDialect.valueSemantics
        dialect = PostgresDialect()
        rowsWriter = { request in
            guard let format = PGRowsText.Format(rawValue: request.format.rawValue) else { return "" }
            return PGRowsText.text(columns: request.columns.map(PGColumn.init(relational:)), rows: request.rows, format: format,
                                   table: request.table.map(PGRelationRef.init(relational:)), includesHeader: request.includesHeader)
        }
    }

    /// Shows a statement’s rows, its columns typed from `types` (`PostgresCatalog.types(oids:)`), built-in types
    /// without it, read as PostgreSQL’s.
    func show(_ result: PGResult, types: [UInt32: PGType] = [:], rowNumberOffset: Int = 0) {
        show(columns: result.columns, types: types, rows: result.rows, rowNumberOffset: rowNumberOffset)
    }

    func show(columns: [PGColumn], types: [UInt32: PGType] = [:], rows: [PGRow], rowNumberOffset: Int = 0) {
        usePostgreSQL()
        let gridColumns = columns.map { column in
            RelationalGridColumn(column: column, type: Self.type(of: column, types: types))
        }
        show(columns: gridColumns, rows: rows, rowNumberOffset: rowNumberOffset)
    }

    /// A column’s type: from `types`, else the built-in type, else its name as the server gave it.
    static func type(of column: PGColumn, types: [UInt32: PGType]) -> PGType {
        types[column.typeOID] ?? PGType.builtin(column.typeOID)
            ?? PGType(oid: column.typeOID, name: column.typeName.isEmpty ? "unknown" : column.typeName, category: .other)
    }
}

extension RelationalGridColumn {
    /// A PostgreSQL result column and its full type.
    init(column: PGColumn, type: PGType) {
        self.init(column: column.relational, type: type.relational)
    }
}

extension RelationalColumnDrag {
    /// A PostgreSQL column without a value: a header, or an explorer’s column node.
    init(column: String, relation: PGRelationRef?, typeName: String? = nil) {
        self.init(column: column, table: relation?.relational, typeName: typeName)
    }

    /// The table it came from, as PostgreSQL’s code names it.
    var relation: PGRelationRef? { table.map(PGRelationRef.init(relational:)) }
}

// MARK: The connection, the console and the table

extension PostgresOpenConnection: RelationalChangeRunning {
    var displayColor: ConnectionColor? { saved.color }
    var isConnected: Bool { session != nil }
    var changeSyntax: any RelationalSyntax { PostgresDialect() }

    func runChange(_ change: RelationalChange) async throws {
        guard let session else { throw DatabaseError.connection(message: "“\(name)” isn’t connected.") }
        try await change.run(on: session)
    }
}

extension PostgresConsoleModel: RelationalEditorModel {
    var editorProblemRange: NSRange? {
        get { problem?.range }
        set { problem?.range = newValue }
    }

    var editorSyntax: any RelationalSyntax { PostgresDialect() }
}

extension PostgresTableModel: RelationalQueryBuilderHost, RelationalRecordHost, RelationalChangesSubmitting {
    var builderColumns: [RelationalBuilderColumn] {
        (details?.columns ?? []).map { RelationalBuilderColumn(name: $0.name, type: $0.type.relational) }
    }

    var builderTypes: [String: RelationalColumnType] { columnTypes.mapValues(\.relational) }
    var builderDialect: any RelationalQueryWriting { PostgresDialect() }
    var builderValues: any RelationalValueSemantics { PostgresDialect.valueSemantics }
    var builderAddsKeyColumns: Bool { editing == .full }

    func showAsTable() {
        view = .grid
    }

    var changesTarget: String { relation.qualifiedName }
    var changesSyntax: any RelationalSyntax { PostgresDialect() }
}

// MARK: Plans

extension RelationalPlanView.Words {
    /// PostgreSQL’s words: the planner, loops, ANALYZE.
    static let postgreSQL = RelationalPlanView.Words(
        optimizer: "the planner", execution: "loop", executions: "loops",
        rolledBack: "The statement changes data, so Explain Analyze ran it in a transaction that was then rolled back: nothing was changed.",
        misestimateAdvice: "ANALYZE on the tables may give it better statistics.")
}

// MARK: SQL views

/// SQL to read and copy, colored as PostgreSQL’s: the shared `RelationalSQLText` with PostgreSQL’s syntax.
struct PostgresSQLText: View {
    let text: String
    var showsLineNumbers = true
    var wraps = false
    var fontSize: CGFloat = 12.5
    var accessibilityLabel = "SQL"

    var body: some View {
        RelationalSQLText(text: text, syntax: PostgresDialect(), showsLineNumbers: showsLineNumbers, wraps: wraps, fontSize: fontSize,
                          accessibilityLabel: accessibilityLabel)
    }
}

/// SQL to read, colored as an administration tool shows PostgreSQL’s: the shared `RelationalSQLPreview`.
struct PostgresSQLPreview: View {
    let text: String
    var wraps = true
    var fontSize: CGFloat = 12

    var body: some View {
        RelationalSQLPreview(text: text, syntax: PostgresDialect(), wraps: wraps, fontSize: fontSize)
    }
}

/// PostgreSQL’s statements written as a script.
enum PostgresSQLColors {
    /// Statements as a script: each ending with a semicolon, one after another.
    static func script(_ statements: [String]) -> String {
        RelationalSQLColoring.script(statements)
    }
}

/// A filter bar field for PostgreSQL’s SQL: the shared `RelationalSQLField` with PostgreSQL’s syntax.
struct PostgresSQLField: View {
    @Binding var text: String
    var placeholder: String
    var problem: NSRange?
    /// Names ⌥⎋ completes: the table’s columns.
    var completions: [String] = []
    var accessibilityLabel: String
    var onSubmit: () -> Void
    var onEdit: () -> Void = {}

    var body: some View {
        RelationalSQLField(text: $text, syntax: PostgresDialect(), placeholder: placeholder, problem: problem, completions: completions,
                           accessibilityLabel: accessibilityLabel, onSubmit: onSubmit, onEdit: onEdit)
    }
}

/// A form sheet whose SQL is PostgreSQL’s: the shared `RelationalFormSheet` with PostgreSQL’s syntax.
struct PostgresFormSheet<Fields: View>: View {
    let title: String
    var subtitle: String?
    let flow: RelationalFormFlow
    /// Why the form can’t make its change yet, or nil.
    let problem: String?
    /// The create dialog’s SQL and action (“Create Table”), or nil for a form that’s reviewed first.
    var preview: (sql: String, action: String)?
    var width: CGFloat = 560
    @ViewBuilder let fields: () -> Fields

    var body: some View {
        RelationalFormSheet(title: title, subtitle: subtitle, flow: flow, syntax: PostgresDialect(), problem: problem, preview: preview, width: width,
                            fields: fields)
    }
}
