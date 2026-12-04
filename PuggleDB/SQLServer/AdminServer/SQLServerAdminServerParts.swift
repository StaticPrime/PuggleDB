import AppKit
import Charts
import Observation
import PuggleDBKit
import SwiftUI

// MARK: The tools

/// A tab of the SQL Server window's server administration (AdminServer area): Server Status, Security, Users and
/// Roles, Privileges, the properties, Table Health, Error Logs, a report, the read-only topology views and Azure
/// Settings. Each is one of the kind's own tools (`RelationalTabArea.tool`), opened once per connection (or database)
/// through `RelationalWorkspaceModel.openTool`, and reads the server through the connection's SQL Server session.
protocol SQLServerAdminTool: RelationalTabModel {}

extension SQLServerAdminTool {
    var tabArea: RelationalTabArea { .tool }

    /// The connection's SQL Server session; nil while it's connecting again.
    var session: (any SQLServerSession)? { connection.sqlServerSession }

    /// What the server said about itself.
    var server: SQLServerServerInfo? { connection.sqlServerInfo }

    var isReadOnly: Bool { connection.isReadOnly }

    /// The SQL Server window the tab is in, for confirming changes and opening other tabs.
    var windowController: SQLServerWindowController? { hostWindow?.windowController as? SQLServerWindowController }

    /// Tells the explorer that a change made here (a login, a user, a schema, an index…) changed the catalog, so its
    /// tree reads that database again (with no database, the whole connection).
    func noteCatalogChange(database: String?) {
        windowController?.explorer.noteCatalogChange(on: connection, database: database)
    }
}

/// What the tool chrome shows about a connection (its name, color, read-only and production marks), for the
/// area's headers: a wrapper rather than a conformance of the shared connection, which other areas may want to give
/// their own.
final class SQLServerAdminConnectionDisplay: RelationalConnectionDisplay {
    let connection: RelationalOpenConnection

    init(_ connection: RelationalOpenConnection) {
        self.connection = connection
    }

    var name: String { connection.name }
    var displayColor: ConnectionColor? { connection.color }
    var isReadOnly: Bool { connection.isReadOnly }
    var isProduction: Bool { connection.isProduction }
}

/// Why a tool can't read now: no session (the connection is reconnecting or was lost).
let sqlServerNotConnected = "The connection isn’t open. Reconnect, then refresh."

// MARK: Words and numbers

/// How the server administration's tools write numbers, times and errors.
nonisolated enum SQLServerAdminText {
    /// An error as a sentence (Kit errors already are).
    @MainActor
    static func message(_ error: any Error) -> String {
        OpenConnection.message(error)
    }

    /// "4 s", "12 min", "3 h 20 min": how long something has been going.
    static func elapsed(since date: Date?, now: Date = Date()) -> String {
        guard let date else { return "" }
        return duration(seconds: max(now.timeIntervalSince(date), 0))
    }

    /// "0.4 s", "12 s", "3 min 20 s", "2 d 4 h".
    static func duration(seconds: Double) -> String {
        if seconds < 1 { return String(format: "%.0f ms", seconds * 1000) }
        if seconds < 60 { return String(format: seconds < 10 ? "%.1f s" : "%.0f s", seconds) }
        return Duration.seconds(seconds.rounded()).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
    }

    /// Milliseconds as a duration: "0.42 ms", "12 ms", "1.8 s", "4 min 12 s".
    static func milliseconds(_ value: Double) -> String {
        if value < 1 { return value.formatted(.number.precision(.fractionLength(0...2))) + " ms" }
        if value < 1000 { return value.formatted(.number.precision(.fractionLength(0...1))) + " ms" }
        return duration(seconds: value / 1000)
    }

    /// When something happened, short: the time for today's, the day and time for this year's, the date otherwise.
    static func when(_ date: Date?) -> String {
        guard let date else { return "" }
        if Calendar.current.isDateInToday(date) { return date.formatted(date: .omitted, time: .standard) }
        if Calendar.current.isDate(date, equalTo: .now, toGranularity: .year) {
            return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    /// A date in full, for a tooltip.
    static func full(_ date: Date?) -> String {
        date?.formatted(date: .complete, time: .standard) ?? ""
    }

    /// Bytes as people read them: "12 KB", "1.4 GB".
    static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .binary)
    }

    /// Kilobytes as people read them.
    static func kilobytes(_ value: Int64) -> String {
        bytes(value * 1024)
    }

    /// Megabytes as people read them.
    static func megabytes(_ value: Double) -> String {
        bytes(Int64((value * 1_048_576).rounded()))
    }

    /// A count with grouping: "12,480".
    static func count(_ value: Int64) -> String {
        value.formatted()
    }

    /// A rate or amount: whole above 10, one decimal below, "0" for nothing.
    static func number(_ value: Double) -> String {
        if value == 0 { return "0" }
        if abs(value) >= 10 { return Int64(value.rounded()).formatted() }
        return value.formatted(.number.precision(.fractionLength(0...1)))
    }

    /// A percentage: "42%", "4.5%".
    static func percent(_ value: Double) -> String {
        (abs(value) >= 10 ? Int(value.rounded()).formatted() : value.formatted(.number.precision(.fractionLength(0...1)))) + "%"
    }

    /// Text on one line, its runs of white space made single spaces.
    static func oneLine(_ text: String?) -> String {
        (text ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// "a", "a and b", "a, b and c".
    static func list(_ items: [String]) -> String {
        guard items.count > 1, let last = items.last else { return items.first ?? "" }
        return items.dropLast().joined(separator: ", ") + " and " + last
    }

    /// "1 login", "3 logins".
    static func plural(_ count: Int, _ one: String, _ many: String? = nil) -> String {
        "\(count.formatted()) \(count == 1 ? one : many ?? one + "s")"
    }

    /// Copies text to the clipboard.
    @MainActor
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

// MARK: Showing changes

/// How a list of changes reads as one script: their batches, with GO between them. Changes that run in different
/// databases are each headed by the database: `USE [db]` on SQL Server, and a comment on Azure SQL Database, which has
/// no USE (PuggleDB runs each change on a connection to its database).
enum SQLServerAdminScript {
    /// The script to show: passwords and secrets as ••••••••.
    static func display(_ changes: [SQLServerAdminChange], azure: Bool) -> String {
        text(changes, azure: azure, redacted: true)
    }

    /// The script Copy copies, exactly as it runs.
    static func copy(_ changes: [SQLServerAdminChange], azure: Bool) -> String {
        text(changes, azure: azure, redacted: false)
    }

    private static func text(_ changes: [SQLServerAdminChange], azure: Bool, redacted: Bool) -> String {
        let changes = changes.filter { !$0.isEmpty }
        let databases = Set(changes.map { $0.database ?? "" })
        if databases.count <= 1 {
            return changes.map { redacted ? $0.redactedScript : $0.script }.joined(separator: "\nGO\n")
        }
        return changes.map { change in
            let body = redacted ? change.redactedScript : change.script
            guard let database = change.database else { return body }
            // A line break in the name would end the comment.
            let named = database.components(separatedBy: .newlines).joined(separator: " ")
            return (azure ? "-- In \(named):\n" : "USE \(SQLServerDialect.bracketed(database));\nGO\n") + body
        }
        .joined(separator: "\nGO\n")
    }

    /// Every change's notes, each once.
    static func notes(_ changes: [SQLServerAdminChange]) -> [String] {
        var seen: Set<String> = []
        return changes.flatMap(\.notes).filter { seen.insert($0).inserted }
    }
}

/// Runs changes on a connection, as every sheet and tab of the area does, once they've been reviewed: asks again on a
/// production connection (and has bulk changes typed to confirm), and about a bulk change on any connection; then applies
/// them in order, each on a connection to its own database, stopping at the first refused step with a sentence saying
/// how many were applied before it.
@MainActor
@Observable
final class SQLServerChangeRunner {
    private(set) var isRunning = false
    /// Why the last run stopped, with what was applied before it.
    var problem: String?
    /// What the server said while applying (PRINT output, “Configuration option … changed”).
    private(set) var messages: [RelationalMessage] = []

    /// Applies the changes; true when every one was applied. `apply` replaces the plain apply (a Kill that names the
    /// permission it lacks).
    func run(_ changes: [SQLServerAdminChange], on connection: RelationalOpenConnection, risk: RelationalChangeRisk, title: String, action: String,
             window: NSWindow?, apply custom: ((any SQLServerSession) async throws -> [RelationalMessage])? = nil) async -> Bool {
        let changes = changes.filter { !$0.isEmpty }
        guard !isRunning, custom != nil || !changes.isEmpty else { return false }
        guard let session = connection.sqlServerSession else {
            problem = sqlServerNotConnected
            return false
        }
        if connection.isReadOnly {
            problem = "The connection is read-only: PuggleDB changes nothing on it."
            return false
        }
        // The review is the confirmation; a production connection asks again about every change (typing to confirm bulk
        // ones), and any connection asks about a bulk one.
        if connection.isProduction || risk == .bulk,
           let controller = window?.windowController as? RelationalWindowController ?? connection.workspace?.hostWindow?.windowController as? RelationalWindowController {
            let message = connection.isProduction ? "“\(connection.name)” is a production connection: the change runs there as soon as you go ahead."
                : "The change runs on “\(connection.name)”."
            guard await controller.confirm(risk, on: connection, title: title, message: message, action: action) else { return false }
        }
        problem = nil
        messages = []
        isRunning = true
        defer { isRunning = false }
        if let custom {
            do {
                messages = try await custom(session)
                return true
            } catch {
                problem = SQLServerAdminText.message(error)
                connection.noteFailure(error)
                return false
            }
        }
        let total = changes.reduce(0) { $0 + $1.batches.count }
        var applied = 0
        for change in changes {
            do {
                messages += try await change.apply(session: session)
                applied += change.batches.count
            } catch let error as SQLServerAdminChangeError {
                problem = SQLServerAdminChangeError(serverMessage: error.serverMessage, failedBatch: applied + error.failedBatch, batchCount: total)
                    .errorDescription
                return false
            } catch {
                var text = SQLServerAdminText.message(error)
                if applied > 0 {
                    text += applied == 1 ? " The first of \(total) steps was applied before it." : " The first \(applied) of \(total) steps were applied before it."
                }
                problem = text
                connection.noteFailure(error)
                return false
            }
        }
        return true
    }

    /// What the server said, as one text for a notice; nil when it said nothing worth showing.
    var messageText: String? {
        let lines = messages.map(\.message).filter { !$0.isEmpty }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}

/// The T-SQL a change runs, as a sheet shows it: its passwords hidden, with Copy for the whole script (passwords
/// included, as it runs), and its notes under it.
struct SQLServerScriptPreview: View {
    let changes: [SQLServerAdminChange]
    let connection: RelationalOpenConnection
    var height: CGFloat?
    var emptyText = "Nothing to change yet."

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("T-SQL").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                Spacer()
                Button {
                    SQLServerAdminText.copy(SQLServerAdminScript.copy(changes, azure: connection.isAzureSQLDatabase))
                } label: {
                    Label("Copy SQL", systemImage: "doc.on.doc").font(.db(11))
                }
                .buttonStyle(.borderless)
                .disabled(isEmpty)
                .help("Copy the T-SQL exactly as it runs, passwords included")
            }
            Group {
                if isEmpty {
                    Text(emptyText).font(.db(11.5)).foregroundStyle(Theme.textTertiary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    RelationalSQLText(text: script, syntax: syntax, showsLineNumbers: false, wraps: true, fontSize: 11.5,
                                      accessibilityLabel: "T-SQL to run")
                }
            }
            .frame(height: height ?? min(max(RelationalSQLText.height(of: script, width: 560, fontSize: 11.5), 52), 240))
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
            ForEach(SQLServerAdminScript.notes(changes), id: \.self) { note in
                Label(note, systemImage: "info.circle")
                    .font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var isEmpty: Bool { changes.allSatisfy(\.isEmpty) }

    private var script: String { SQLServerAdminScript.display(changes, azure: connection.isAzureSQLDatabase) }

    private var syntax: any RelationalSyntax { connection.dialect ?? SQLServerDialect(server: nil) }
}

/// A bar over what a tool read before, when reading it again failed: why, Try Again, and × to close the bar (the next
/// reading shows it again if that fails too).
struct SQLServerRetryBar: View {
    let text: String
    let retry: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "xmark.octagon.fill").foregroundStyle(Theme.danger).accessibilityLabel("Reading failed")
            Text(text).font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled).lineLimit(3)
            Spacer(minLength: 8)
            Button("Try Again", action: retry).controlSize(.small)
            IconButton(symbol: "xmark", help: "Dismiss", size: 20, iconSize: 9, action: dismiss)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.danger.opacity(0.08))
    }
}

/// A sentence on why a sheet's change can't run yet, or why the last run stopped.
struct SQLServerProblemBox: View {
    let text: String
    var symbol = "xmark.octagon.fill"
    var color: Color = Theme.danger

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(color)
            Text(text).font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(color.opacity(0.08)))
    }
}

/// A review of changes before they run: what they do, choices that change them, what's wrong with them (each a
/// sentence that blocks Apply), the exact T-SQL with Copy SQL, and Apply. After applying, `onDone` re-reads what the
/// server has now.
@MainActor
@Observable
final class SQLServerChangeReview: Identifiable {
    /// The review being shown, for the self-tests.
    static weak var shown: SQLServerChangeReview?

    let id = UUID()
    let title: String
    let message: String
    let actionTitle: String
    let isDestructive: Bool
    let risk: RelationalChangeRisk
    let connection: RelationalOpenConnection
    var options: [RelationalChangeOption]
    let runner = SQLServerChangeRunner()
    @ObservationIgnored private let build: ([String: Bool]) -> [SQLServerAdminChange]
    @ObservationIgnored private let check: ([String: Bool]) -> [String]
    /// Replaces the plain apply (see `SQLServerChangeRunner.run`).
    @ObservationIgnored var apply: ((any SQLServerSession) async throws -> [RelationalMessage])?
    /// After the change is made, with what the server said.
    @ObservationIgnored var onDone: (([RelationalMessage]) -> Void)?
    @ObservationIgnored var close: () -> Void = {}
    @ObservationIgnored weak var window: NSWindow?

    init(title: String, message: String, actionTitle: String, isDestructive: Bool = false, risk: RelationalChangeRisk = .edit,
         connection: RelationalOpenConnection, options: [RelationalChangeOption] = [], problems: @escaping ([String: Bool]) -> [String] = { _ in [] },
         build: @escaping ([String: Bool]) -> [SQLServerAdminChange]) {
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.isDestructive = isDestructive
        self.risk = risk
        self.connection = connection
        self.options = options
        self.build = build
        check = problems
    }

    /// A review of fixed changes, with no choices.
    convenience init(title: String, message: String, actionTitle: String, isDestructive: Bool = false, risk: RelationalChangeRisk = .edit,
                     connection: RelationalOpenConnection, changes: [SQLServerAdminChange], problems: [String] = []) {
        self.init(title: title, message: message, actionTitle: actionTitle, isDestructive: isDestructive, risk: risk, connection: connection,
                  problems: { _ in problems }, build: { _ in changes })
    }

    private var values: [String: Bool] { Dictionary(options.map { ($0.id, $0.isOn) }, uniquingKeysWith: { first, _ in first }) }

    var changes: [SQLServerAdminChange] { build(values) }

    var problems: [String] { check(values) }

    func isOn(_ option: String) -> Bool { options.first { $0.id == option }?.isOn ?? false }

    var canApply: Bool {
        !runner.isRunning && problems.isEmpty && (apply != nil || changes.contains { !$0.isEmpty }) && connection.sqlServerSession != nil
            && !connection.isReadOnly
    }

    /// Applies the changes; true when they were made. A failure stays on the sheet with the server's message.
    @discardableResult
    func run() async -> Bool {
        guard canApply else { return false }
        let ok = await runner.run(changes, on: connection, risk: risk, title: title, action: actionTitle, window: window, apply: apply)
        guard ok else { return false }
        let messages = runner.messages
        close()
        onDone?(messages)
        return true
    }

    /// Shows the review over `window`.
    func present(over window: NSWindow?) {
        self.window = window
        SQLServerChangeReview.shown = self
        RelationalSheet.present(title, over: window) { closer in
            self.close = { [weak self] in
                closer.close()
                if SQLServerChangeReview.shown === self { SQLServerChangeReview.shown = nil }
            }
            return SQLServerChangeReviewSheet(review: self)
        }
    }
}

/// The review's sheet.
struct SQLServerChangeReviewSheet: View {
    @Bindable var review: SQLServerChangeReview

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: review.isDestructive ? "exclamationmark.triangle.fill" : "doc.text.magnifyingglass")
                        .foregroundStyle(review.isDestructive ? Theme.warning : Theme.accent)
                    Text(review.title).font(.db(15, .bold)).fixedSize(horizontal: false, vertical: true)
                }
                if !review.message.isEmpty {
                    Text(review.message).font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
                if !review.options.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach($review.options) { $option in
                            Toggle(isOn: $option.isOn) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(option.title).font(.db(12))
                                    if let help = option.help {
                                        Text(help).font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                            .toggleStyle(.checkbox)
                            .disabled(review.runner.isRunning)
                        }
                    }
                }
                ForEach(review.problems, id: \.self) { problem in
                    SQLServerProblemBox(text: problem, symbol: "exclamationmark.circle.fill", color: Theme.warning)
                }
                SQLServerScriptPreview(changes: review.changes, connection: review.connection)
                if let problem = review.runner.problem {
                    SQLServerProblemBox(text: problem)
                }
            }
            .padding(18)
            Divider()
            HStack {
                Spacer()
                if review.runner.isRunning { ProgressView().controlSize(.small) }
                if review.connection.isReadOnly {
                    Label("The connection is read-only.", systemImage: "lock.fill").font(.db(11)).foregroundStyle(Theme.textSecondary)
                }
                Button("Cancel") { review.close() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(review.runner.isRunning)
                Button(review.actionTitle) { Task { await review.run() } }
                    .keyboardShortcut(.defaultAction)
                    .tint(review.isDestructive ? Theme.danger : nil)
                    .disabled(!review.canApply)
            }
            .padding(14)
        }
        .frame(width: 620)
    }
}

// MARK: Pausing while a menu is open

/// Whether a menu is open anywhere in the app (the menu bar's, a context menu, a pop-up button's): Server Status
/// stops refreshing meanwhile, so rows don't move under the pointer.
@MainActor
final class SQLServerMenuTracking {
    static let shared = SQLServerMenuTracking()

    private(set) var openMenus = 0
    private var observers: [NSObjectProtocol] = []

    var isMenuOpen: Bool { openMenus > 0 }

    private init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { SQLServerMenuTracking.shared.openMenus += 1 }
        })
        observers.append(center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { SQLServerMenuTracking.shared.openMenus = max(SQLServerMenuTracking.shared.openMenus - 1, 0) }
        })
    }
}

// MARK: Shared views

/// A tool's whole tab when it can't show anything here: why, with what to do.
struct SQLServerUnavailableView: View {
    let symbol: String
    let title: String
    let reason: String

    var body: some View {
        EmptyStateView(symbol: symbol, title: title, message: reason)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.canvas)
    }
}

/// A label and its value on one line, for the facts panes.
struct SQLServerFactRow: View {
    let label: String
    let value: String
    var isCode = false
    var help: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label).font(.db(12)).foregroundStyle(Theme.textSecondary).frame(width: 190, alignment: .trailing)
            Text(value.isEmpty ? "—" : value)
                .font(isCode ? .code(12) : .db(12))
                .foregroundStyle(value.isEmpty ? Theme.textTertiary : Theme.textPrimary)
                .textSelection(.enabled)
                .lineLimit(3)
                .help(help ?? value)
            Spacer(minLength: 0)
        }
    }
}

/// A titled group of facts or settings, as the properties panes show them.
struct SQLServerSection<Content: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title).font(.db(13, .semibold))
                if let subtitle { Text(subtitle).font(.db(11)).foregroundStyle(Theme.textTertiary) }
            }
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.divider))
    }
}

/// A loading or failure state over a list: a spinner while it's first read, the error when it couldn't be.
struct SQLServerLoadOverlay: View {
    let isLoading: Bool
    let isEmpty: Bool
    var problem: String?
    let emptySymbol: String
    let emptyTitle: String
    let emptyMessage: String
    var loadingText = "Asking the server…"

    var body: some View {
        if isLoading && isEmpty {
            ProgressView(loadingText).controlSize(.small)
        } else if let problem, isEmpty {
            EmptyStateView(symbol: "exclamationmark.triangle", title: "Couldn’t Read It", message: problem)
        } else if isEmpty && !isLoading {
            EmptyStateView(symbol: emptySymbol, title: emptyTitle, message: emptyMessage)
        }
    }
}

// MARK: Charts

/// One value of one line at one time, for the area's live charts. Where there's nothing to draw (the counters were
/// cleared, SQL Server restarted), the line stops and the next stretch (`segment`) starts.
struct SQLServerChartPoint: Identifiable, Hashable {
    let time: Date
    let series: String
    let segment: Int
    let value: Double
    var id: String { "\(time.timeIntervalSince1970)|\(series)" }
}

/// A live chart in a card: its title and unit, the latest values, and lines over time with gaps where there's nothing
/// to draw.
struct SQLServerChartCard: View {
    let title: String
    let unit: String
    let points: [SQLServerChartPoint]
    var maximum: Double?
    var format: (Double) -> String = SQLServerAdminText.number
    var waiting = "Waiting for a second reading…"

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.db(12.5, .semibold))
                Text(unit).font(.db(10.5)).foregroundStyle(Theme.textTertiary)
                Spacer()
            }
            Text(latestText.isEmpty ? " " : latestText)
                .font(.db(11, .medium)).foregroundStyle(Theme.textSecondary).monospacedDigit().lineLimit(1).truncationMode(.tail)
            if points.isEmpty {
                Text(waiting).font(.db(11)).foregroundStyle(Theme.textTertiary).frame(maxWidth: .infinity, minHeight: 140)
            } else {
                Chart(points) { point in
                    LineMark(x: .value("Time", point.time), y: .value(unit, point.value), series: .value("Line", "\(point.series) \(point.segment)"))
                        .foregroundStyle(by: .value("Series", point.series))
                        .interpolationMethod(.monotone)
                }
                .chartLegend(Set(points.map(\.series)).count > 1 ? .visible : .hidden)
                .chartLegend(position: .bottom, alignment: .leading)
                .chartYScale(domain: 0...yTop)
                // Room at the end, so the latest time's label isn't cut off.
                .chartXScale(range: .plotDimension(startPadding: 2, endPadding: 26))
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine()
                        AxisValueLabel { if let number = value.as(Double.self) { Text(format(number)) } }
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                        AxisGridLine()
                        AxisValueLabel(format: .dateTime.hour(.defaultDigits(amPM: .omitted)).minute().second())
                    }
                }
                .frame(height: 140)
                .accessibilityLabel("\(title) chart")
                .accessibilityValue(latestText)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.divider))
    }

    private var yTop: Double {
        if let maximum { return maximum }
        return max((points.map(\.value).max() ?? 1) * 1.15, 1)
    }

    private var latestText: String {
        guard let time = points.last?.time else { return "" }
        return points.filter { $0.time == time }.map { "\($0.series) \(format($0.value))" }.joined(separator: " · ")
    }
}

/// Keeps a chart's points: adds a reading's values, starts a new stretch after a gap, and keeps the last `limit`
/// readings.
struct SQLServerChartSeries {
    private(set) var points: [SQLServerChartPoint] = []
    private var segment = 0
    var limit = 600

    mutating func add(_ values: [(series: String, value: Double)], at time: Date) {
        points += values.map { SQLServerChartPoint(time: time, series: $0.series, segment: segment, value: $0.value) }
        let lines = max(Set(points.map(\.series)).count, 1)
        if points.count > limit * lines { points.removeFirst(points.count - limit * lines) }
    }

    /// Nothing to draw for this reading: the line breaks here.
    mutating func gap() {
        segment += 1
    }

    mutating func removeAll() {
        points = []
        segment += 1
    }
}
