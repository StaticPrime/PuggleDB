import AppKit
import PuggleDBKit

/// What Export offers from the tabs that show rows, first what they show: a console's result (its rows, or every row
/// of its statement while there are more), a table tab's rows as its filter gives them, the rows selected, and a whole
/// table.
extension PostgresConsoleModel {
    /// The result the console's lower pane shows, if it shows one.
    var shownResult: PostgresConsoleResult? {
        guard case .result(let id) = pane else { return nil }
        return results.first { $0.id == id }
    }

    /// What Export offers for a result. Its statement runs again for every row only when it can be: it doesn't change
    /// data, has no parameters, and the console isn't in a transaction (the export runs on a connection of its own,
    /// which wouldn't see the transaction's changes).
    func exportChoices(for result: PostgresConsoleResult) -> [PostgresExportSheet.Choice] {
        let grid = result.grid
        grid.relation = relation(of: result)
        let name = grid.relation?.name ?? "query"
        let fetched = grid.shownValues(rows: IndexSet(grid.rows.indices))
        let fetchedSource = PGExportSource.rows(columns: fetched.columns.map(PGColumn.init(relational:)), rows: fetched.rows, name: name)
        let count = fetched.rows.count
        var choices: [PostgresExportSheet.Choice] = []
        if result.hasMore, let source = result.source, source.parameters.isEmpty, transactionStatus == .idle {
            choices.append(.init("Every row of the statement", .query(sql: source.sql, database: database)))
            choices.append(.init("The first \(count.formatted()) \(count == 1 ? "row" : "rows"), as fetched", fetchedSource))
        } else {
            choices.append(.init(count == 1 ? "The row" : "The \(count.formatted()) rows", fetchedSource))
        }
        let selected = grid.selectedRows.filteredIndexSet { grid.rows.indices.contains($0) }
        if !selected.isEmpty, selected.count < count {
            let rows = grid.shownValues(rows: selected)
            let source = PGExportSource.rows(columns: rows.columns.map(PGColumn.init(relational:)), rows: rows.rows, name: name)
            choices.insert(.init(PostgresExportSheet.title(for: source), source), at: 1)
        }
        return choices
    }

    /// Opens Export for a result.
    @discardableResult
    func export(_ result: PostgresConsoleResult) -> PostgresExportState? {
        let choices = exportChoices(for: result)
        return PostgresExportSheet.show(choices, name: result.grid.relation?.name ?? "query", connection: connection, over: hostWindow)
    }
}

extension PostgresTableModel {
    /// What Export offers for the tab: the rows its filter gives (every page, in its order and with its columns), the
    /// rows selected, and with a filter, every row of the table.
    func exportChoices() -> [PostgresExportSheet.Choice] {
        let query = ranQuery ?? currentQuery
        let filtered = !query.whereClause.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let total = exactTotal.map { " (\($0.formatted()))" } ?? ""
        var choices = [PostgresExportSheet.Choice(filtered ? "The rows the filter gives\(total)" : "Every row of \(relation.name)\(total)",
                                                  .relation(relation, query))]
        let selected = grid.selectedRows.filteredIndexSet { grid.rows.indices.contains($0) }
        if !selected.isEmpty {
            let rows = grid.shownValues(rows: selected)
            let source = PGExportSource.rows(columns: rows.columns.map(PGColumn.init(relational:)), rows: rows.rows, name: relation.name)
            choices.append(.init(PostgresExportSheet.title(for: source), source))
        }
        if filtered {
            choices.append(.init("Every row of \(relation.name)", .relation(relation, nil)))
        }
        return choices
    }

    /// Opens Export for the tab.
    @discardableResult
    func export() -> PostgresExportState? {
        PostgresExportSheet.show(exportChoices(), name: relation.name, connection: connection, over: hostWindow)
    }
}
