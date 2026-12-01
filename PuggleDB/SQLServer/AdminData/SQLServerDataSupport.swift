import AppKit
import Observation
import PuggleDBKit
import SwiftUI

// MARK: Times, sizes and sentences

/// How the AdminData tools write times, durations and sizes. msdb's and SQL Server Agent's times are the server's local
/// times, so they're shown in the server's zone (`SQLServerServerClock.timeZone`) with that zone said beside them; Query
/// Store's and Extended Events' are UTC instants, shown in the Mac's zone.
enum SQLServerDataTime {
    /// "Nov 29, 2026 at 9:45 AM" in `zone`.
    static func full(_ date: Date?, in zone: TimeZone = .current) -> String {
        guard let date else { return "" }
        var style = Date.FormatStyle(date: .abbreviated, time: .shortened)
        style.timeZone = zone
        return date.formatted(style)
    }

    /// Short, in `zone`: the time for today's, the day and time for this year's, the date for older ones.
    static func short(_ date: Date?, in zone: TimeZone = .current, now: Date = Date()) -> String {
        guard let date else { return "" }
        var calendar = Calendar.current
        calendar.timeZone = zone
        var style: Date.FormatStyle
        if calendar.isDate(date, inSameDayAs: now) {
            style = Date.FormatStyle(date: .omitted, time: .shortened)
        } else if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            style = Date.FormatStyle().month(.abbreviated).day().hour().minute()
        } else {
            style = Date.FormatStyle(date: .abbreviated, time: .shortened)
        }
        style.timeZone = zone
        return date.formatted(style)
    }

    /// A time of day with seconds, in `zone`: "9:45:12 AM", for events that come in quick succession.
    static func time(_ date: Date?, in zone: TimeZone = .current) -> String {
        guard let date else { return "" }
        var style = Date.FormatStyle(date: .omitted, time: .standard)
        style.timeZone = zone
        return date.formatted(style)
    }

    /// "4 s", "12 min 3 s", "102 h 30 min": how long a job or a backup took, hours past a day included.
    static func duration(_ seconds: Int) -> String {
        let seconds = max(seconds, 0)
        if seconds < 60 { return "\(seconds) s" }
        let minutes = seconds / 60
        let rest = seconds % 60
        if minutes < 60 { return rest == 0 ? "\(minutes) min" : "\(minutes) min \(rest) s" }
        let hours = minutes / 60
        let leftover = minutes % 60
        return leftover == 0 ? "\(hours) h" : "\(hours) h \(leftover) min"
    }

    /// Milliseconds as the profiler shows them: "0.42 ms", "12 ms", "1.8 s", "4 min 12 s".
    static func milliseconds(_ value: Double) -> String {
        if value < 1 { return value.formatted(.number.precision(.fractionLength(0...2))) + " ms" }
        if value < 1000 { return value.formatted(.number.precision(.fractionLength(0...1))) + " ms" }
        let seconds = value / 1000
        if seconds < 60 { return seconds.formatted(.number.precision(.fractionLength(0...1))) + " s" }
        return duration(Int(seconds.rounded()))
    }

    /// What a list's footer says about the server's times: "Times are the server’s (UTC−05:00)."
    static func zoneNote(_ clock: SQLServerServerClock?) -> String {
        guard let clock else { return "" }
        return "Times are the server’s (\(clock.offsetText))."
    }
}

/// The sentences and small facts the AdminData tools share.
enum SQLServerDataText {
    /// An error as a sentence: the Kit's own sentence when it has one.
    static func message(_ error: any Error) -> String {
        OpenConnection.message(error)
    }

    /// Bytes as the Finder writes them; empty for nil.
    static func size(_ bytes: Int64?) -> String {
        bytes.map(\.fileSize) ?? ""
    }

    /// Megabytes, as SQL Server's sizes read: "1,024 MB".
    static func megabytes(_ bytes: Int64?) -> String {
        guard let bytes else { return "" }
        let value = Double(bytes) / 1_048_576
        return value.formatted(.number.precision(.fractionLength(0...1))) + " MB"
    }

    /// The text of a statement on one line, for a table's cell.
    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// A statement without its closing semicolon, as `RelationalChange` keeps them.
    static func withoutSemicolon(_ sql: String) -> String {
        var text = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix(";") { text.removeLast() }
        return text
    }

    /// Batches as one script for a preview, `GO` between them.
    static func script(_ batches: [String]) -> String {
        batches.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "\nGO\n")
    }

    /// Copies text to the pasteboard.
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

// MARK: What the area keeps per connection

/// What the AdminData area keeps for a connection while it's open: the server's clock and default folders once read,
/// and whether the Query Profiler's leftover sessions (from a crash) have been looked for on it.
@Observable
final class SQLServerDataConnectionState: RelationalAreaState {
    /// The server's clock as last read.
    var clock: SQLServerServerClock?
    /// The server's default data, log and backup folders, once read.
    var folders: SQLServerServerFolders?
    /// Profiler sessions a crash left behind have been looked for (once per connection).
    var hasCleanedUpProfilers = false
}

extension RelationalOpenConnection {
    /// What the AdminData area keeps for this connection.
    var adminData: SQLServerDataConnectionState {
        areaState("adminData.connection") { SQLServerDataConnectionState() }
    }

    /// The server's clock, read now (its offset follows daylight saving time) and kept.
    func readServerClock() async throws -> SQLServerServerClock {
        guard let session = sqlServerSession else { throw SQLServerToolsError(.unavailable, "The connection isn’t connected.") }
        let clock = try await SQLServerServerClock.read(session: session)
        adminData.clock = clock
        return clock
    }

    /// The server's default folders, read once per connection.
    func readServerFolders() async throws -> SQLServerServerFolders {
        if let folders = adminData.folders { return folders }
        guard let session = sqlServerSession else { throw SQLServerToolsError(.unavailable, "The connection isn’t connected.") }
        let folders = try await SQLServerServerFiles.folders(session: session)
        adminData.folders = folders
        return folders
    }

    /// The syntax the AdminData sheets color their T-SQL with.
    var dataSyntax: any RelationalSyntax {
        dialect ?? SQLServerDialect(server: sqlServerInfo)
    }

    /// The window this connection is in, for confirming changes.
    var dataWindowController: SQLServerWindowController? {
        workspace?.app?.windows.compactMap { $0 as? SQLServerWindowController }.first { $0.workspace.connection(id) === self }
    }
}

// MARK: Folders remembered between sheets

/// The folders chosen on each connection's server (`SQLServerRememberedFolders`), kept in `SQLServerFolders.json` so the
/// next sheet starts where the last one was; sample and automated runs keep them in memory only.
@MainActor
final class SQLServerFolderMemory {
    static let shared = SQLServerFolderMemory()

    private let store: LibraryFileStore<SQLServerRememberedFolders>?
    private(set) var folders: SQLServerRememberedFolders

    private init() {
        #if DEBUG
        let usesFile = !DebugLaunchOptions.usesSampleData
        #else
        let usesFile = true
        #endif
        store = usesFile ? .sqlServerFolders() : nil
        folders = store?.load().contents ?? SQLServerRememberedFolders()
    }

    /// Puts `folder` first among the folders chosen for `purpose` on `connection`, and saves.
    func remember(_ folder: String, for purpose: SQLServerRememberedFolders.Purpose, connection: ConnectionProfile.ID) {
        folders.remember(folder, for: purpose, connection: connection)
        try? store?.save(folders)
    }

    /// Where a sheet for `purpose` starts: the newest folder chosen for it, else the server's default.
    func startingFolder(for purpose: SQLServerRememberedFolders.Purpose, connection: ConnectionProfile.ID, defaults: SQLServerServerFolders) -> String {
        folders.startingFolder(for: purpose, connection: connection, defaults: defaults)
    }

    /// The folders chosen for `purpose` on `connection`, newest first.
    func recent(for purpose: SQLServerRememberedFolders.Purpose, connection: ConnectionProfile.ID) -> [String] {
        folders.folders(for: purpose, connection: connection)
    }
}

// MARK: Reviews run through the server tools

/// A review's connection that runs the change through one of the server tools' own calls (which say what went wrong in
/// their own words, and know which statements can't run in a transaction) rather than sending its statements as they
/// are.
final class SQLServerDataChangeRunner: RelationalChangeRunning {
    let connection: RelationalOpenConnection
    /// Runs the change; set once the review exists.
    var perform: (RelationalChange) async throws -> Void = { _ in }

    init(connection: RelationalOpenConnection) {
        self.connection = connection
    }

    var name: String { connection.name }
    var displayColor: ConnectionColor? { connection.color }
    var isReadOnly: Bool { connection.isReadOnly }
    var isProduction: Bool { connection.isProduction }
    var isConnected: Bool { connection.session != nil }
    var changeSyntax: any RelationalSyntax { connection.dataSyntax }

    func runChange(_ change: RelationalChange) async throws {
        try await perform(change)
    }
}

/// The Review SQL sheet for a change one of the server tools writes: its statements as the tool writes them, choices
/// that rewrite them, and the action, which runs them through the tool. On a production connection a bulk or
/// destructive change asks for the connection's name to be typed first.
@MainActor
enum SQLServerDataReview {
    /// Shows the review over `window` and returns it. `build` writes the statements from the choices (`options`);
    /// `perform` runs them (with the choices); `done` runs once they ran.
    @discardableResult
    static func present(title: String, message: String, action: String, destructive: Bool = false, connection: RelationalOpenConnection,
                        database: String, mode: RelationalChange.Mode = .eachOnItsOwn, risk: RelationalChangeRisk = .edit, warning: String? = nil,
                        options: [RelationalChangeOption] = [], over window: NSWindow?, build: @escaping ([String: Bool]) -> [String],
                        perform: @escaping ([String: Bool]) async throws -> Void, done: (() -> Void)? = nil) -> RelationalChangeState {
        let runner = SQLServerDataChangeRunner(connection: connection)
        let confirmName = connection.isProduction && risk != .edit ? connection.name : nil
        let state = RelationalChangeState(title: title, message: message, actionTitle: action, isDestructive: destructive, connection: runner,
                                          options: options, confirmName: confirmName, warning: warning) { choices in
            RelationalChange(statements: build(choices).map(SQLServerDataText.withoutSemicolon).filter { !$0.isEmpty }, mode: mode, database: database)
        }
        runner.perform = { [weak state] _ in
            let choices = Dictionary((state?.options ?? []).map { ($0.id, $0.isOn) }, uniquingKeysWith: { first, _ in first })
            try await perform(choices)
        }
        state.onDone = done
        state.present(over: window)
        return state
    }
}

// MARK: Pieces of the sheets

/// The T-SQL a sheet will run, colored, with Copy SQL: what every AdminData sheet shows under its form.
struct SQLServerDataSQLBox: View {
    let sql: String
    let syntax: any RelationalSyntax
    var note: String?
    var width: CGFloat = 560
    var minimumHeight: CGFloat = 56
    var maximumHeight: CGFloat = 200

    /// The T-SQL's height at `width`, within the box's limits.
    private var textHeight: CGFloat {
        min(max(RelationalSQLText.height(of: sql, width: width, fontSize: 11.5), minimumHeight), maximumHeight)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("T-SQL").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                Spacer()
                Button {
                    SQLServerDataText.copy(sql)
                } label: {
                    Label("Copy SQL", systemImage: "doc.on.doc").font(.db(11))
                }
                .buttonStyle(.borderless)
                .help("Copy the T-SQL")
                .disabled(sql.isEmpty)
            }
            // As tall as the T-SQL needs, up to `maximumHeight`, giving way down to `minimumHeight` in a short window.
            RelationalSQLText(text: sql, syntax: syntax, showsLineNumbers: false, wraps: true, fontSize: 11.5, accessibilityLabel: "T-SQL to run")
                .frame(minHeight: minimumHeight, idealHeight: textHeight, maxHeight: textHeight)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
            if let note, !note.isEmpty {
                Text(note).font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Why a sheet can't do what it's set to, one sentence a line.
struct SQLServerDataProblems: View {
    let problems: [String]

    var body: some View {
        if !problems.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(problems, id: \.self) { problem in
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.db(11.5))
                        .foregroundStyle(Theme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// What went wrong when a sheet ran, as the server tool said it.
struct SQLServerDataFailure: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "xmark.octagon.fill").foregroundStyle(Theme.danger)
            Text(text).font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.danger.opacity(0.08)))
    }
}

/// What a sheet did, once it's done.
struct SQLServerDataSuccess: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.success)
            Text(text).font(.db(12)).foregroundStyle(Theme.textPrimary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.success.opacity(0.08)))
    }
}

/// A long statement's progress: what it's doing, and how far it's got when the server says.
struct SQLServerDataProgress: View {
    let text: String
    let fraction: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let fraction {
                ProgressView(value: min(max(fraction, 0), 1)).controlSize(.small)
            } else {
                ProgressView().progressViewStyle(.linear).controlSize(.small)
            }
            Text(text).font(.db(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(2)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A form section's title, as the transfer sheets write them.
struct SQLServerDataSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: () -> Content

    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.db(12, .semibold)).foregroundStyle(Theme.textSecondary)
            content()
        }
    }
}

/// A fact under a heading, for a tool's detail pane: "Last Run" over "Nov 29, 9:45 AM".
struct SQLServerDataFact: View {
    let label: String
    let value: String

    init(_ label: String, _ value: String) {
        self.label = label
        self.value = value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.db(10.5)).foregroundStyle(Theme.textTertiary)
            Text(value.isEmpty ? "—" : value).font(.db(12, .medium)).monospacedDigit().lineLimit(2).textSelection(.enabled)
        }
    }
}

/// The connection's own chrome for a tool's header: the shared header takes any connection that says its name, color,
/// read-only and production state.
final class SQLServerDataConnectionDisplay: RelationalConnectionDisplay {
    let connection: RelationalOpenConnection

    init(_ connection: RelationalOpenConnection) {
        self.connection = connection
    }

    var name: String { connection.name }
    var displayColor: ConnectionColor? { connection.color }
    var isReadOnly: Bool { connection.isReadOnly }
    var isProduction: Bool { connection.isProduction }
}

/// How often a tool reads again by itself.
enum SQLServerDataRefresh: Int, CaseIterable, Identifiable {
    case off = 0
    case seconds5 = 5
    case seconds10 = 10
    case seconds30 = 30
    case minute = 60

    var id: Int { rawValue }

    /// "Off", "Every 5 s"…
    var title: String {
        switch self {
        case .off: "Off"
        case .minute: "Every minute"
        default: "Every \(rawValue) s"
        }
    }
}

/// Reads a tool again every few seconds while its tab is open, skipping a turn while a sheet or a menu is open over its
/// window (so what's being looked at doesn't change under the pointer).
@MainActor
final class SQLServerDataTimer {
    private var task: Task<Void, Never>?

    /// Starts reading every `interval` (stopping the reading before); `.off` only stops.
    func start(_ interval: SQLServerDataRefresh, window: @escaping () -> NSWindow?, tick: @escaping () -> Void) {
        task?.cancel()
        guard interval != .off else { return }
        task = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval.rawValue))
                guard !Task.isCancelled else { return }
                if let window = window(), window.attachedSheet != nil { continue }
                if NSApp.windows.contains(where: { $0.className.contains("NSMenuWindowManagerWindow") && $0.isVisible }) { continue }
                tick()
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }
}
