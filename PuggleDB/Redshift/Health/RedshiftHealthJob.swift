import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// Maintenance Table Health runs in the background (`RedshiftHealthModel.start`): a VACUUM, an ANALYZE, an ANALYZE
/// COMPRESSION or an ALTER TABLE, on a connection of its own, shown above the tab's pane while it runs, with Stop.
@Observable
final class RedshiftHealthJob: Identifiable {
    /// What it does.
    enum Work: Hashable {
        case vacuum(RedshiftHealthVacuumOptions)
        case analyze(RedshiftHealthAnalyzeOptions)
        case compression(RedshiftHealthCompressionOptions)
        /// A recommendation or new encodings applied to a table, with what the notice says once it's done ("Applied the
        /// sort key recommendation to public.orders.").
        case alter(table: RelationalObjectRef?, done: String)

        /// The table it works on; nil for the whole database.
        var table: RelationalObjectRef? {
            switch self {
            case .vacuum(let options): options.table
            case .analyze(let options): options.table
            case .compression(let options): options.table
            case .alter(let table, _): table
            }
        }

        var isVacuum: Bool {
            if case .vacuum = self { true } else { false }
        }
    }

    let id = UUID()
    let work: Work
    let statements: [String]
    /// "VACUUM SORT ONLY public.orders".
    let title: String
    let startedAt = Date()
    /// What the server last said about it (VACUUM's progress, ANALYZE VERBOSE's lines), or what it's doing.
    var status: String?
    /// Stop was clicked: the server is stopping it.
    var isStopping = false
    @ObservationIgnored var task: Task<Void, Never>?

    init(work: Work, statements: [String], title: String) {
        self.work = work
        self.statements = statements
        self.title = title
    }

    var table: RelationalObjectRef? { work.table }

    /// What the notice says once it stopped.
    var stoppedSentence: String {
        switch work {
        case .vacuum:
            "Stopped \(title). What it already did stays done: the rows it merged stay sorted, and running it again finishes the job."
        case .analyze:
            "Stopped \(title). The statistics of a table it was analyzing when it stopped are as they were."
        case .compression:
            "Stopped \(title). It changed nothing, and the table is no longer locked."
        case .alter:
            "Stopped \(title). Redshift rolls back an ALTER TABLE that didn’t finish."
        }
    }
}

/// Runs a review's change for the shared review sheet (`RelationalChangeState`) by starting Table Health's job for it:
/// Run hands the statements to the tab, which runs them in the background (`RedshiftHealthModel.start`), so a long VACUUM
/// never holds the sheet. A job that can't start (another works on the table) stays on the sheet as its problem.
final class RedshiftHealthChangeRunner: RelationalChangeRunning {
    let connection: RelationalOpenConnection
    private let syntax: any RelationalSyntax
    private let start: (RelationalChange) throws -> Void

    /// Nil when the connection isn't connected.
    init?(_ connection: RelationalOpenConnection, start: @escaping (RelationalChange) throws -> Void) {
        guard let dialect = connection.dialect else { return nil }
        self.connection = connection
        syntax = dialect
        self.start = start
    }

    var name: String { connection.name }
    var displayColor: ConnectionColor? { connection.color }
    var isReadOnly: Bool { connection.isReadOnly }
    var isProduction: Bool { connection.isProduction }
    var isConnected: Bool { connection.redshiftSession != nil }
    var changeSyntax: any RelationalSyntax { syntax }

    func runChange(_ change: RelationalChange) async throws {
        try start(change)
    }
}

extension RedshiftHealthModel {
    /// The review of a health change: its SQL, what it locks (in orange, under the SQL), how long it may take and the
    /// rest worth knowing. Run starts it in the background in this tab. `options` (a column each, for new encodings) make
    /// the change from what's chosen, with `make`.
    func review(_ change: RedshiftHealthChange, title: String, message: String, action: String, work: RedshiftHealthJob.Work, jobTitle: String,
                options: [RelationalChangeOption] = [], make: (([String: Bool]) -> RedshiftHealthChange?)? = nil) -> RelationalChangeState? {
        guard let runner = RedshiftHealthChangeRunner(connection, start: { [weak self] relational in
            guard let self else { throw CancellationError() }
            try self.start(work, statements: relational.statements, title: jobTitle)
        }) else { return nil }
        let database = database
        func relational(_ change: RedshiftHealthChange?) -> RelationalChange {
            var relational = RelationalChange(statements: change?.statements ?? [], mode: .eachOnItsOwn, database: database)
            relational.usesOwnConnection = true
            relational.runNote = change.map { $0.statements.count > 1 ? "Each statement runs on its own, in order," : "It runs" }.map {
                $0 + " outside any transaction, on a connection of its own, in the background: Table Health shows it while it runs, with Stop."
            }
            return relational
        }
        func notes(_ change: RedshiftHealthChange?) -> [String] {
            guard let change else { return ["Choose at least one column."] }
            return (change.duration.map { [$0] } ?? []) + change.notes
        }
        let state: RelationalChangeState
        if let make {
            state = RelationalChangeState(title: title, message: message, actionTitle: action, connection: runner, options: options,
                                          warning: change.locks, notesFor: { notes(make($0)) }, build: { relational(make($0)) })
        } else {
            state = RelationalChangeState(title: title, message: message, actionTitle: action, connection: runner, change: relational(change),
                                          warning: change.locks, notes: notes(change))
        }
        state.isLarge = notes(change).count > 4
        return state
    }

    /// What a review says about a table: "public.orders", or "every table in dev".
    func target(_ table: RelationalObjectRef?) -> String {
        guard let table else { return "every table in \(database)" }
        return table.schema.isEmpty ? table.name : table.schema + "." + table.name
    }
}
