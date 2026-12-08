import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Tables area's commands that ask first: deleting an index, turning deletion protection off, deleting a policy,
/// deleting tables; and opening a table's settings tab.
enum DynamoDBTableCommands {
    /// Opens a table's settings tab, or brings forward the one open, scrolled to `focus`.
    @discardableResult
    static func openSettings(_ table: String, connection: DynamoDBOpenConnection, in workspace: DynamoDBWorkspaceModel,
                             focus: DynamoDBTableSettingsModel.Section? = nil) -> DynamoDBTableSettingsModel {
        let model = workspace.open(identity: DynamoDBTablesArea.identity(table), in: connection) {
            DynamoDBTableSettingsModel(connection: connection, table: table, focus: focus)
        }
        if let focus { model.focus = focus }
        return model
    }

    /// Asks, then deletes a global secondary index and waits for it to go.
    static func deleteIndex(_ index: String, of model: DynamoDBTableSettingsModel) async {
        guard await ask("Delete the index “\(index)” of “\(model.table)”?",
                        "Queries and scans of the index stop working; the table’s items stay. Making it again fills it from the table anew.",
                        action: "Delete Index", destructive: true, over: model.hostWindow) else { return }
        if let refusal = await model.apply(.deleteIndex(index)) { model.show(note: refusal, isError: true) }
    }

    /// Turns deletion protection on, or asks and turns it off.
    static func setDeletionProtection(_ on: Bool, on model: DynamoDBTableSettingsModel) async {
        if !on {
            guard await ask("Turn off deletion protection for “\(model.table)”?",
                            "Anyone allowed to delete the table can then delete it, with its items.", action: "Turn Off", destructive: true,
                            over: model.hostWindow) else { return }
        }
        if let refusal = await model.apply(.deletionProtection(on)) { model.show(note: refusal, isError: true) }
    }

    /// Asks, then deletes the table's resource-based policy.
    static func deletePolicy(of model: DynamoDBTableSettingsModel) async {
        guard await ask("Delete the resource-based policy of “\(model.table)”?",
                        "Access the policy gave stops; IAM policies still decide who may use the table.", action: "Delete Policy", destructive: true,
                        over: model.hostWindow) else { return }
        if let refusal = await model.deletePolicy() { model.show(note: refusal, isError: true) }
    }

    // MARK: Delete Table…

    /// Why the tables can't be deleted as they are, from what the connection last read: deletion protection, or a table
    /// still being made or changed.
    static func deleteRefusals(_ tables: [String], connection: DynamoDBOpenConnection) async -> [String] {
        var refusals: [String] = []
        for table in tables {
            guard let description = await connection.description(of: table) else { continue }
            if let refusal = DynamoDBTableChangeRules.refusalOfDelete(description) { refusals.append(refusal) }
        }
        return refusals
    }

    /// The question before deleting tables.
    static func deleteQuestion(_ tables: [String], connection: DynamoDBOpenConnection) -> (title: String, message: String) {
        let count = tables.count
        let items = tables.compactMap { connection.descriptions[$0]?.itemCount }.reduce(0, +)
        let itemWords = items > 0 ? " with about \(items.formatted()) item" + (items == 1 ? "" : "s") : ""
        let title = count == 1 ? "Delete the table “\(tables[0])”?" : "Delete \(count) tables?"
        let names = count == 1 ? "" : tables.map { "“\($0)”" }.joined(separator: ", ") + ": "
        let message = names + "DynamoDB deletes " + (count == 1 ? "it" : "them") + itemWords + ", " + (count == 1 ? "its" : "their")
            + " indexes and streams. This can’t be undone; backups stay. Open tabs on " + (count == 1 ? "it" : "them") + " close."
        return (title, message)
    }
}

/// Deleting tables: DeleteTable for each, its tabs closed, its auto scaling targets deregistered (Application Auto
/// Scaling keeps them after the table goes), then a wait for each to be gone, shown in a sheet with Stop Waiting.
@Observable
final class DynamoDBDeleteTablesState {
    struct Row: Identifiable, Equatable {
        var id: String { table }
        let table: String
        var status: String
        var isDone = false
        var isError = false
    }

    /// The sheet showing now, for the self-test.
    static weak var shown: DynamoDBDeleteTablesState?

    let connection: DynamoDBOpenConnection
    let workspace: DynamoDBWorkspaceModel
    private(set) var rows: [Row]
    private(set) var isFinished = false
    /// The deletes stopped being waited for.
    private(set) var stopped = false
    @ObservationIgnored var close: () -> Void = {}
    @ObservationIgnored private var task: Task<Void, Never>?

    init(tables: [String], connection: DynamoDBOpenConnection, workspace: DynamoDBWorkspaceModel) {
        self.connection = connection
        self.workspace = workspace
        rows = tables.map { Row(table: $0, status: "Waiting to delete") }
    }

    var title: String { rows.count == 1 ? "Deleting “\(rows[0].table)”" : "Deleting \(rows.count) tables" }

    /// Deletes each table, then waits for each to be gone.
    func start() {
        task = Task { [weak self] in await self?.run() }
    }

    private func run() async {
        guard let session = connection.session else {
            finish(with: "The connection isn’t connected.")
            return
        }
        var deleted: [String] = []
        for index in rows.indices {
            let table = rows[index].table
            rows[index].status = "Asking DynamoDB to delete it…"
            do {
                _ = try await session.client.send(DynamoDBDeleteTableRequest(tableName: table))
                deleted.append(table)
                rows[index].status = "DELETING"
                for tab in workspace.tabs where tab.connection === connection && tab.model.tableName == table { workspace.removeTab(tab.id) }
            } catch is CancellationError {
                return
            } catch {
                if connection.noteFailure(error) { return finish(with: DynamoDBOpenConnection.message(error)) }
                rows[index].status = DynamoDBOpenConnection.message(error)
                rows[index].isDone = true
                rows[index].isError = true
            }
        }
        if DynamoDBTablesArea.hasSideServices(connection) {
            for table in deleted { await removeAutoScaling(of: table, client: session.client) }
        }
        let waiter = DynamoDBTableWaiter(client: session.client)
        for table in deleted {
            guard let index = rows.firstIndex(where: { $0.table == table }) else { continue }
            do {
                try await waiter.wait(for: table, until: .gone) { [weak self] report in await self?.show(report, at: index) }
                rows[index].status = "Deleted."
                rows[index].isDone = true
                connection.tableDeleted(table)
            } catch is CancellationError {
                return
            } catch {
                rows[index].status = DynamoDBOpenConnection.message(error)
                rows[index].isDone = true
                rows[index].isError = true
            }
        }
        isFinished = true
        if !rows.contains(where: \.isError) { close() }
    }

    private func show(_ report: DynamoDBTableProgress, at index: Int) {
        guard !stopped, rows.indices.contains(index) else { return }
        rows[index].status = report.summary
    }

    /// Deregisters the table's auto scaling targets, which outlive it.
    private func removeAutoScaling(of table: String, client: DynamoDBClient) async {
        let indexes = connection.descriptions[table]?.globalSecondaryIndexes.map(\.indexName) ?? []
        do {
            let targets = try await DynamoDBAutoScaling.read(table: table, indexes: indexes, client: client)
            for target in targets.keys { try await DynamoDBAutoScaling.remove(target, client: client) }
        } catch {
            guard let index = rows.firstIndex(where: { $0.table == table }) else { return }
            rows[index].status += " (its auto scaling couldn’t be removed: \(DynamoDBOpenConnection.message(error)))"
        }
    }

    private func finish(with error: String) {
        for index in rows.indices where !rows[index].isDone {
            rows[index].status = error
            rows[index].isDone = true
            rows[index].isError = true
        }
        isFinished = true
    }

    /// Stops waiting; DynamoDB carries on deleting the tables it took.
    func stopWaiting() {
        stopped = true
        task?.cancel()
        for index in rows.indices where !rows[index].isDone {
            rows[index].status = "DynamoDB carries on deleting it."
            rows[index].isDone = true
        }
        isFinished = true
        Task { await connection.listTables() }
        close()
    }
}

/// Shows a delete's progress over a window.
enum DynamoDBDeleteTablesSheet {
    static func present(_ state: DynamoDBDeleteTablesState, over window: NSWindow?) {
        RelationalSheet.present(state.title, over: window) { closer in
            state.close = { [weak state] in
                closer.close()
                if let state, DynamoDBDeleteTablesState.shown === state { DynamoDBDeleteTablesState.shown = nil }
            }
            DynamoDBDeleteTablesState.shown = state
            return DynamoDBDeleteTablesView(state: state)
        }
        state.start()
    }
}

/// The delete's progress: each table's line.
struct DynamoDBDeleteTablesView: View {
    let state: DynamoDBDeleteTablesState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Text(state.title).font(.db(15, .bold))
                ForEach(state.rows) { row in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if row.isDone {
                            Image(systemName: row.isError ? "xmark.octagon.fill" : "checkmark.circle.fill")
                                .foregroundStyle(row.isError ? Theme.danger : Theme.success)
                        } else {
                            ProgressView().controlSize(.small)
                        }
                        Text(row.table).font(.code(12, .semibold))
                        Text(row.status).font(.db(12)).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(18)
            Divider()
            HStack {
                Spacer()
                if state.isFinished {
                    Button("Done") { state.close() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Stop Waiting") { state.stopWaiting() }
                        .keyboardShortcut(.cancelAction)
                        .help("Stop waiting here; DynamoDB carries on deleting the tables it took")
                }
            }
            .padding(14)
        }
        .frame(width: 520)
    }
}
