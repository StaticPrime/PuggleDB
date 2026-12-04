#if DEBUG
import AppKit
import PuggleDBKit

/// The main self-test's checks of a SQL Server table tab on two columns whose names differ only in how an accent is
/// written (`SampleSQLServerTable.twins`, on `SampleSQLServer.twinsHost`, whose binary collation keeps them apart): each
/// column shows what the table says of it, an edit to each is written to its own column, and a header's sort is its
/// own column's alone; submitted, each column shows what was stored in it, a value retyped only in how an accent is
/// written is sent as it's written, and of the server's two databases whose names differ that way, only the one that
/// holds the table lists it. Check names start with "sqlserver table: ". The connection is gone again afterwards.
extension SelfTest {
    static func checkSQLServerTwinColumns(app: AppModel, controller: SQLServerWindowController) async {
        let workspace = controller.workspace
        let tabsBefore = Set(workspace.tabs.map(\.id)), selectionBefore = workspace.treeSelection
        let twins = SampleSQLServer.connection("Self-Test SQL Server Columns Written Two Ways", color: .orange, host: SampleSQLServer.twinsHost)
        try? await app.library.save(twins, secrets: ConnectionSecrets())
        let connection = workspace.connect(twins)
        if await waitFor(10, { connection.session != nil && connection.databases != nil }) {
            await checkSQLServerTwinColumnsTab(workspace: workspace, connection: connection)
        } else {
            check("sqlserver table: the sample server with a table of two columns whose names differ only in how an accent is written connects", false,
                  connection.databasesError ?? "\(connection.state)")
        }
        for tab in workspace.tabs where !tabsBefore.contains(tab.id) { tab.table?.revert() }
        workspace.closeTabs { !tabsBefore.contains($0.id) }
        workspace.disconnect(twins.id)
        await app.library.delete([twins.id])
        workspace.treeSelection = selectionBefore
    }

    /// `dbo.Twins`' tab: a grid column for each, with its own facts; both edits of one row in one UPDATE, each to its own
    /// column; ⇧-clicking the other's header sorts by it next, and clicking it alone sorts by it from the start.
    private static func checkSQLServerTwinColumnsTab(workspace: RelationalWorkspaceModel, connection: RelationalOpenConnection) async {
        let names = SampleSQLServerTable.twinColumns
        let table = workspace.openTable(SampleSQLServerTable.twinsRef, in: connection)
        table.startIfNeeded()
        _ = await waitFor(30) { (table.details != nil && table.ranQuery != nil && !table.isRunning) || table.runError != nil }
        let grid = table.grid
        guard table.details != nil, table.runError == nil, let composed = grid.columnIndex(named: names.composed),
              let decomposed = grid.columnIndex(named: names.decomposed), composed != decomposed else {
            check("sqlserver table: a table with two columns whose names differ only in how an accent is written opens with a grid column for each", false,
                  table.runError ?? "\(grid.columns.count) columns")
            return
        }
        check("sqlserver table: of two columns whose names differ only in how an accent is written, each shows what the table says of it",
              grid.columns.count == 3 && grid.columns[composed].isNullable && !grid.columns[decomposed].isNullable
                  && grid.columns[composed].isEditable && grid.columns[decomposed].isEditable && table.editing == .full,
              "\(grid.columns.map(\.isNullable))")

        // MARK: Both edits of one row
        grid.setValue("Mocha", row: 0, column: composed)
        grid.setValue("Ristretto", row: 0, column: decomposed)
        let planned = (try? table.plannedStatements()) ?? []
        let set = "SET [" + names.composed + "] = @p1, [" + names.decomposed + "] = @p2 OUTPUT inserted.*"
        check("sqlserver table: edits in one row to two columns whose names differ only in how an accent is written are both written, each to its own column",
              planned.count == 1 && planned.first.map { twinHolds($0.sql, set) } == true
                  && planned.first?.parameters.map(\.value) == ["Mocha", "Ristretto", "1"],
              planned.map(\.sql).joined(separator: "\n"))
        table.revert()

        // MARK: Sorting by a header
        await sortTwins(table, RelationalGridSortRequest(column: composed, ascending: nil, adding: false))
        await sortTwins(table, RelationalGridSortRequest(column: decomposed, ascending: nil, adding: true))
        check("sqlserver table: ⇧-clicking the header of a column whose name differs from the sorted one's only in how an accent is written sorts by "
              + "it next, rather than turning the first one's sort around",
              twinSorts(grid.sortIndicators) == [twinBytes(names.composed) + " ascending", twinBytes(names.decomposed) + " ascending"],
              table.runError ?? table.orderBy)
        await sortTwins(table, RelationalGridSortRequest(column: composed, ascending: true, adding: false))
        await sortTwins(table, RelationalGridSortRequest(column: decomposed, ascending: nil, adding: false))
        check("sqlserver table: clicking the header of a column whose name differs from the sorted one's only in how an accent is written sorts by it "
              + "alone, from the start",
              twinSorts(grid.sortIndicators) == [twinBytes(names.decomposed) + " ascending"], table.runError ?? table.orderBy)

        await checkSQLServerTwinColumnsSubmit(table, composed: composed, decomposed: decomposed)
        await checkSQLServerTwinsListed(connection: connection)
    }

    /// Submitting `dbo.Twins`' row: both edits are sent, each to its own column, and each column then shows what the
    /// server stored in it; then a value retyped only in how its accent is written is a change, sent as it's written.
    private static func checkSQLServerTwinColumnsSubmit(_ table: RelationalTableModel, composed: Int, decomposed: Int) async {
        let grid = table.grid
        let recorder = SampleSQLServer.recorder
        let drink = writtenTwoWays("Caf", " au lait")
        // The values the UPDATE sent since `start` (a count of the requests) set, each by its bytes.
        func sentValues(since start: Int) -> [String] {
            let update = recorder.requests.dropFirst(start).first { $0.sql.hasPrefix("UPDATE [dbo].[Twins]") }
            return update?.parameters.map { twinBytes($0.value ?? "") } ?? []
        }
        func shown(_ column: Int) -> String { twinBytes(grid.value(row: 0, column: column) ?? "") }

        grid.setValue(drink.composed, row: 0, column: composed)
        grid.setValue("Ristretto", row: 0, column: decomposed)
        var start = recorder.requests.count
        let submitted = await table.submit()
        let sent = sentValues(since: start)
        check("sqlserver table: Submit writes edits to two columns whose names differ only in how an accent is written, each to its own column, and "
              + "each then shows what the server stored in it",
              submitted && !table.hasChanges && shown(composed) == twinBytes(drink.composed) && shown(decomposed) == twinBytes("Ristretto")
                  && sent == [twinBytes(drink.composed), twinBytes("Ristretto"), twinBytes("1")],
              (table.notice?.text ?? "") + " · sent \(sent)")

        grid.setValue(drink.decomposed, row: 0, column: composed)
        let edited = grid.rows[0].edited == [composed]
        start = recorder.requests.count
        let resubmitted = await table.submit()
        let resent = sentValues(since: start)
        check("sqlserver table: a value retyped only in how an accent is written is a change, sent as it's written, and its cell then shows it as the "
              + "server stored it",
              edited && resubmitted && !table.hasChanges && shown(composed) == twinBytes(drink.decomposed)
                  && resent == [twinBytes(drink.decomposed), twinBytes("1")],
              "edited \(edited); " + (table.notice?.text ?? "") + " · sent \(resent)")
        table.revert()
    }

    /// The catalog of `twinsHost`'s server, whose collation is binary: of its two databases whose names differ only in how
    /// an accent is written, only the one that holds `dbo.Twins` lists it, and the other has no such table.
    private static func checkSQLServerTwinsListed(connection: RelationalOpenConnection) async {
        guard let session = connection.session else {
            check("sqlserver table: the sample server with two databases whose names differ only in how an accent is written is connected", false)
            return
        }
        let catalog = session.dialect.catalog
        let own = SampleSQLServerTable.twinsRef
        let other = RelationalObjectRef(database: SampleSQLServer.twinDatabases[1].name, schema: own.schema, name: own.name)
        func lists(_ objects: [RelationalObject]?) -> Bool { objects?.contains { $0.ref == own || $0.ref == other } == true }
        let inOwn = try? await catalog.objects(in: own.schema, database: own.database, session: session)
        let inOther = try? await catalog.objects(in: other.schema, database: other.database, session: session)
        let allInOther = try? await catalog.allObjects(in: other.database, session: session)
        let columnsInOther = try? await catalog.columnsByObject(in: other.schema, database: other.database, session: session)
        let detailsInOther = try? await catalog.details(of: other, session: session)
        check("sqlserver table: under a binary collation, of two databases whose names differ only in how an accent is written, only the one that "
              + "holds dbo.Twins lists it, and the other has no such table",
              lists(inOwn) && inOther != nil && !lists(inOther) && allInOther != nil && !lists(allInOther) && columnsInOther?.isEmpty == true
                  && detailsInOther == nil,
              "own \(lists(inOwn)); other: listed \(lists(inOther)), among all \(lists(allInOther)), \(columnsInOther?.count ?? -1) with columns, "
                  + "details \(detailsInOther == nil ? "none" : "found")")
    }

    /// A header clicked, and the page it runs read.
    private static func sortTwins(_ table: RelationalTableModel, _ request: RelationalGridSortRequest) async {
        table.grid.controller.sort(request)
        let written = table.orderBy
        _ = await waitFor(30) { !table.isRunning && (table.ranQuery.map { ScalarName.same($0.orderBy, written) } == true || table.runError != nil) }
    }

    /// The grid's sorts, each column by its bytes and its direction.
    private static func twinSorts(_ sorts: [RelationalGridSort]) -> [String] {
        sorts.map { twinBytes($0.column) + ($0.ascending ? " ascending" : " descending") }
    }

    /// A name's UTF-8 bytes, in hex: two names that differ only in how an accent is written are two.
    private static func twinBytes(_ text: String) -> String {
        text.utf8.map { String(format: "%02X", $0) }.joined()
    }

    /// Whether `text` holds `part`, byte for byte.
    private static func twinHolds(_ text: String, _ part: String) -> Bool {
        Data(text.utf8).range(of: Data(part.utf8)) != nil
    }
}
#endif
