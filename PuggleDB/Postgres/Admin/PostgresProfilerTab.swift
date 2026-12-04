import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Query Profiler tab: the statements the server has run, from the `pg_stat_statements` extension, with how often
/// each ran and how long it took, sorted by total time, calls, mean or longest time, or rows; each can be opened in a
/// console. Its totals count since they were last reset, which it can do. Without the extension, it says how to get it.
@Observable
final class PostgresProfilerModel: PostgresAdminModel {
    enum Availability: Equatable {
        case checking
        case available
        /// Not readable in any database: whether its library is loaded at the server's start, and whether it's
        /// installed in the profiler's database.
        case missing(libraryLoaded: Bool, installedHere: Bool)
    }

    static let orders: [(PGMonitoring.StatementOrder, String)] = [
        (.totalTime, "Total Time"), (.calls, "Calls"), (.meanTime, "Mean Time"), (.maxTime, "Longest Time"), (.rows, "Rows"),
    ]
    static let limits = [50, 100, 250, 500]
    static let needs = "Resetting the statistics takes a superuser, or having been granted pg_stat_statements_reset()."

    let connection: PostgresOpenConnection
    let session: any PostgresSession
    /// The database the extension is read through (it's installed per database, and sees the whole server's
    /// statements).
    private(set) var database: String
    private(set) var availability: Availability = .checking
    var order: PGMonitoring.StatementOrder = .totalTime
    var limit = 100
    private(set) var statements: [PGStatementStatistics] = []
    var selectedID: Int64?
    var search = ""
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    var notice: (text: String, isError: Bool)?
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// Counts loads, so only the latest one's statements are shown (an earlier one, in another order, may end later).
    @ObservationIgnored private var loadCount = 0

    init(connection: PostgresOpenConnection, session: any PostgresSession, database: String) {
        self.connection = connection
        self.session = session
        self.database = database
    }

    var isReadOnly: Bool { connection.isReadOnly }

    var shownStatements: [PGStatementStatistics] {
        let text = search.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return statements }
        return statements.filter { statement in
            statement.query.localizedCaseInsensitiveContains(text) || (statement.database ?? "").localizedCaseInsensitiveContains(text)
                || (statement.user ?? "").localizedCaseInsensitiveContains(text)
        }
    }

    var selected: PGStatementStatistics? { statements.first { $0.queryID == selectedID } }

    /// The total time of every statement listed, to show each one's share.
    var listedTotalTime: Double { statements.reduce(0) { $0 + $1.totalTime } }

    // MARK: Loading

    /// Finds the extension (in the profiler's database, else in another of the server's), then reads the statements.
    func load() {
        isLoading = true
        loadCount += 1
        let count = loadCount
        let session = session
        let order = order
        let limit = limit
        Task {
            defer {
                if count == loadCount {
                    isLoading = false
                    hasLoaded = true
                }
            }
            do {
                if availability != .available {
                    availability = .checking
                    if let found = try await Self.databaseWithStatistics(preferring: database, session: session) {
                        database = found
                        availability = .available
                    } else {
                        availability = .missing(libraryLoaded: await Self.isLibraryLoaded(session: session),
                                                installedHere: await Self.isInstalled(in: database, session: session))
                        statements = []
                        return
                    }
                }
                let read = try await PGMonitoring.statementStatistics(in: database, orderedBy: order, limit: limit, session: session)
                guard count == loadCount else { return }
                statements = read
                if selected == nil { selectedID = statements.first?.queryID }
            } catch {
                guard count == loadCount else { return }
                notice = (PostgresAdmin.message(error), true)
            }
        }
    }

    /// `preferred` when the extension can be read there, else the first of the server's other databases where it can.
    static func databaseWithStatistics(preferring preferred: String, session: any PostgresSession) async throws -> String? {
        if try await PGMonitoring.hasStatementStatistics(in: preferred, session: session) { return preferred }
        let others = (try? await session.databases())?.filter { $0.allowsConnections && !ScalarName.same($0.name, preferred) } ?? []
        for database in others where (try? await PGMonitoring.hasStatementStatistics(in: database.name, session: session)) == true {
            return database.name
        }
        return nil
    }

    static func isLibraryLoaded(session: any PostgresSession) async -> Bool {
        let result = try? await session.query("SELECT pg_catalog.current_setting('shared_preload_libraries')", in: session.profile.initialDatabase)
        let libraries = (result?.rows.first?.first ?? nil) ?? ""
        return libraries.split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\""))) == "pg_stat_statements" }
    }

    static func isInstalled(in database: String, session: any PostgresSession) async -> Bool {
        let result = try? await session.query("SELECT 1 FROM pg_catalog.pg_extension WHERE extname = 'pg_stat_statements'", in: database)
        return result?.rows.isEmpty == false
    }

    // MARK: Commands

    /// CREATE EXTENSION in the profiler's database (the second step; the first needs the server restarted).
    func install() {
        guard !isReadOnly else { return }
        let session = session
        let database = database
        Task {
            do {
                try await PostgresAdmin.run(["CREATE EXTENSION IF NOT EXISTS pg_stat_statements"], in: database, session: session, transaction: false)
                notice = ("The extension was installed in \(database).", false)
                availability = .checking
                load()
            } catch {
                notice = (PostgresAdmin.message(error, needs: "Installing it takes a superuser, or the database’s owner when the server trusts the extension."), true)
            }
        }
    }

    func reset() {
        guard !isReadOnly else { return }
        let session = session
        let database = database
        Task {
            guard await PostgresAdmin.ask("Reset the statement statistics?", "Every statement’s totals start again from zero, for the whole server. This can’t be undone.",
                                          action: "Reset", destructive: true, over: hostWindow) else { return }
            do {
                try await PGMonitoring.resetStatementStatistics(in: database, session: session)
                notice = ("The statistics were reset: statements show again as they run.", false)
                selectedID = nil
                load()
            } catch {
                notice = (PostgresAdmin.message(error, needs: Self.needs), true)
            }
        }
    }

    /// Opens a statement in a console on its database: its constants are $1, $2…, to fill in before it runs.
    func openInConsole(_ statement: PGStatementStatistics) {
        guard let workspace = connection.workspace else { return }
        workspace.openConsole(in: connection, database: statement.database ?? database, script: statement.query)
    }

    func copy(_ statement: PGStatementStatistics) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(statement.query, forType: .string)
    }

    func close() {}
}

// MARK: The tab

struct PostgresProfilerView: View {
    @Bindable var model: PostgresProfilerModel

    var body: some View {
        VStack(spacing: 0) {
            PostgresToolHeader(connection: model.connection, database: model.database, tool: "Query Profiler") {
                BarButton(title: "Reset", symbol: "arrow.counterclockwise", help: "Start every statement’s totals again from zero",
                          isDisabled: model.availability != .available || model.isReadOnly) { model.reset() }
                BarDivider()
                BarButton(symbol: "arrow.clockwise", help: "Read the statements again") { model.load() }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            switch model.availability {
            case .checking:
                ProgressView("Looking for pg_stat_statements…").controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            case .missing(let libraryLoaded, let installedHere):
                PostgresProfilerSetup(model: model, libraryLoaded: libraryLoaded, installedHere: installedHere)
            case .available:
                PostgresToolFilterBar {
                    Picker("Sort by", selection: $model.order) {
                        ForEach(PostgresProfilerModel.orders, id: \.0) { order, title in Text(title).tag(order) }
                    }
                    .fixedSize()
                    .onChange(of: model.order) { _, _ in model.load() }
                    Picker("Show", selection: $model.limit) {
                        ForEach(PostgresProfilerModel.limits, id: \.self) { limit in Text("The top \(limit)").tag(limit) }
                    }
                    .fixedSize()
                    .onChange(of: model.limit) { _, _ in model.load() }
                    Spacer()
                    PostgresSearchField(text: $model.search, placeholder: "Search statements")
                }
                Divider()
                VSplitView {
                    statementTable
                        .frame(minHeight: 160, idealHeight: 300)
                    PostgresStatementDetail(model: model)
                        .frame(minHeight: 150, idealHeight: 220)
                }
                Divider()
                PostgresStatusBar {
                    if model.isLoading { ProgressView().controlSize(.small) }
                    Text("\(model.statements.count) \(model.statements.count == 1 ? "statement" : "statements"), read through \(model.database)")
                    Spacer()
                    Text("Totals count since they were last reset. Constants show as $1, $2…").foregroundStyle(Theme.textTertiary)
                }
            }
        }
        .background(Theme.surface)
        .onAppear { if !model.hasLoaded && !model.isLoading { model.load() } }
    }

    private var statementTable: some View {
        Table(model.shownStatements, selection: $model.selectedID) {
            TableColumn("Statement") { statement in
                Text(PostgresProcessText.oneLine(statement.query)).font(.code(11)).lineLimit(1)
                    .foregroundStyle(statement.queryID == 0 ? Theme.textTertiary : Theme.textPrimary)
            }
            .width(min: 180, ideal: 320)
            TableColumn("Calls") { statement in Text(statement.calls.formatted()).monospacedDigit() }
                .width(min: 40, ideal: 55)
            TableColumn("Total") { statement in
                HStack(spacing: 6) {
                    Text(PostgresAdmin.milliseconds(statement.totalTime)).monospacedDigit()
                    if model.listedTotalTime > 0 {
                        ShareBar(share: statement.totalTime / model.listedTotalTime)
                    }
                }
            }
            .width(min: 90, ideal: 120)
            TableColumn("Mean") { statement in Text(PostgresAdmin.milliseconds(statement.meanTime)).monospacedDigit() }
                .width(min: 50, ideal: 65)
            TableColumn("Longest") { statement in Text(PostgresAdmin.milliseconds(statement.maxTime)).monospacedDigit() }
                .width(min: 50, ideal: 65)
            TableColumn("Rows") { statement in Text(statement.rows.formatted()).monospacedDigit() }
                .width(min: 40, ideal: 55)
            TableColumn("Cache Hits") { statement in
                Text(PostgresStatementText.hitRatio(statement)).monospacedDigit()
                    .foregroundStyle(PostgresStatementText.isColdRead(statement) ? Theme.warning : Theme.textSecondary)
                    .help("Blocks found in memory, of those it needed")
            }
            .width(min: 60, ideal: 75)
            TableColumn("Database") { statement in Text(statement.database ?? "several").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 50, ideal: 75)
            TableColumn("User") { statement in Text(statement.user ?? "several").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 40, ideal: 65)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: Int64.self) { ids in
            if let statement = model.statements.first(where: { ids.contains($0.queryID) }), statement.queryID != 0 {
                Button("Open in a Console") { model.openInConsole(statement) }
                Button("Copy the Statement") { model.copy(statement) }
            }
        } primaryAction: { ids in
            if let statement = model.statements.first(where: { ids.contains($0.queryID) }), statement.queryID != 0 { model.openInConsole(statement) }
        }
        .overlay {
            if model.shownStatements.isEmpty && model.hasLoaded && !model.isLoading {
                EmptyStateView(symbol: "stopwatch", title: model.search.isEmpty ? "Nothing Recorded Yet" : "No Matches",
                               message: model.search.isEmpty ? "Statements show here once they’ve run." : "No statement has “\(model.search)” in it.")
            }
        }
    }
}

/// The selected statement in full, with what to do with it.
private struct PostgresStatementDetail: View {
    let model: PostgresProfilerModel

    var body: some View {
        if let statement = model.selected {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 14) {
                    fact("Calls", statement.calls.formatted())
                    fact("Total", PostgresAdmin.milliseconds(statement.totalTime))
                    fact("Mean", PostgresAdmin.milliseconds(statement.meanTime))
                    fact("Longest", PostgresAdmin.milliseconds(statement.maxTime))
                    fact("Rows per call", statement.calls > 0 ? (Double(statement.rows) / Double(statement.calls)).formatted(.number.precision(.fractionLength(0...1))) : "")
                    fact("Blocks read from disk", statement.sharedBlocksRead.formatted())
                    Spacer()
                    Button("Copy") { model.copy(statement) }
                    Button("Open in Console") { model.openInConsole(statement) }
                        .disabled(statement.queryID == 0)
                }
                .font(.db(12))
                PostgresSQLPreview(text: statement.queryID == 0
                                ? "-- Statements of other roles, added up: seeing them takes the pg_read_all_stats role."
                                : PostgresSQL.format(statement.query), fontSize: 11.5)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
            }
            .padding(10)
        } else {
            EmptyStateView(symbol: "stopwatch", title: "Select a Statement", message: "Its whole text and its numbers show here.")
        }
    }

    private func fact(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.db(10.5)).foregroundStyle(Theme.textTertiary)
            Text(value).font(.db(12, .medium)).monospacedDigit()
        }
    }
}

/// How the extension is set up, step by step, when it isn't readable.
private struct PostgresProfilerSetup: View {
    let model: PostgresProfilerModel
    let libraryLoaded: Bool
    let installedHere: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    Image(systemName: "stopwatch").font(.system(size: 30, weight: .light)).foregroundStyle(Theme.textTertiary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("The Query Profiler Needs pg_stat_statements").font(.db(15, .semibold))
                        Text("It’s the extension that comes with PostgreSQL to count every statement the server runs, and how long each takes. Setting it up takes two steps.")
                            .font(.db(12.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                step(1, done: libraryLoaded, title: "Load it when the server starts",
                     text: "Add it to shared_preload_libraries in postgresql.conf, or run the statement below as a superuser, then restart the server. (A server run for you, in the cloud, has a setting for it in its parameters.)",
                     sql: "ALTER SYSTEM SET shared_preload_libraries = 'pg_stat_statements';")
                step(2, done: installedHere, title: "Install it in a database",
                     text: "Run this in any database (\(model.database), say): the profiler reads the whole server’s statements through it.",
                     sql: "CREATE EXTENSION pg_stat_statements;")
                HStack {
                    Button("Install in \(model.database)") { model.install() }
                        .disabled(!libraryLoaded || installedHere || model.isReadOnly)
                        .help(libraryLoaded ? "Run CREATE EXTENSION in \(model.database)" : "Do the first step first: it takes a restart")
                    Button("Check Again") { model.load() }
                }
            }
            .padding(24)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private func step(_ number: Int, done: Bool, title: String, text: String, sql: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: done ? "checkmark.circle.fill" : "\(number).circle")
                .font(.system(size: 18))
                .foregroundStyle(done ? Theme.success : Theme.accent)
            VStack(alignment: .leading, spacing: 5) {
                Text(title + (done ? " — done" : "")).font(.db(13, .semibold))
                Text(text).font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                Text(sql)
                    .font(.code(11.5))
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
            }
        }
        .opacity(done ? 0.7 : 1)
    }
}

/// A thin bar showing a statement's share of the time.
private struct ShareBar: View {
    let share: Double

    var body: some View {
        ZStack(alignment: .leading) {
            Capsule().fill(Theme.divider)
            Capsule().fill(Theme.accent).frame(width: max(2, 36 * min(max(share, 0), 1)))
        }
        .frame(width: 36, height: 5)
        .help(share.formatted(.percent.precision(.fractionLength(0...1))) + " of the time listed")
    }
}

/// How the profiler describes a statement's numbers.
enum PostgresStatementText {
    static func hitRatio(_ statement: PGStatementStatistics) -> String {
        let asked = statement.sharedBlocksHit + statement.sharedBlocksRead
        guard asked > 0 else { return "" }
        return (Double(statement.sharedBlocksHit) / Double(asked)).formatted(.percent.precision(.fractionLength(0...1)))
    }

    /// Under nine in ten blocks found in memory, with enough read to matter.
    static func isColdRead(_ statement: PGStatementStatistics) -> Bool {
        let asked = statement.sharedBlocksHit + statement.sharedBlocksRead
        return asked >= 1000 && Double(statement.sharedBlocksHit) / Double(asked) < 0.9
    }
}
