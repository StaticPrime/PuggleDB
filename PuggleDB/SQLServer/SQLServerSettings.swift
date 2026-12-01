import Foundation
import Observation
import PuggleDBKit
import SwiftUI

// MARK: - The settings

/// How a SQL Server console shows a run's results: each result set in a grid, or all of them as text.
enum SQLServerResultsStyle: String, CaseIterable, Identifiable {
    case grid, text

    var id: Self { self }

    var title: String {
        switch self {
        case .grid: "A grid"
        case .text: "Text"
        }
    }
}

/// How text results lay out their columns: padded to line up, or separated by tabs or commas (for pasting elsewhere).
enum SQLServerTextLayout: String, CaseIterable, Identifiable {
    case aligned, tabs, commas

    var id: Self { self }

    var title: String {
        switch self {
        case .aligned: "In aligned columns"
        case .tabs: "Separated by tabs"
        case .commas: "Separated by commas"
        }
    }

    /// What goes between two columns' values: one space for aligned columns (padded to their widths), else the separator.
    var separator: String {
        switch self {
        case .aligned: " "
        case .tabs: "\t"
        case .commas: ","
        }
    }
}

/// SQL Server's settings (Settings ▸ Results and Settings ▸ Queries), kept in the app's defaults beside PuggleDB's
/// others: how consoles show results, the SET options a new console's connection starts with, and how Run All and
/// parameters behave. Reach them through `AppSettings.sqlServer`.
@Observable
final class SQLServerSettings {
    /// The most characters a column of text results shows, as SQL Server's own tools allow.
    static let maximumTextColumnWidth = 8_192
    /// SQL Server takes at most this many parameters in one request.
    static let parameterLimit = 2_100
    /// The choices for how much of a long value a result keeps, in characters (bytes for binary values); 0 keeps every
    /// value whole.
    static let valueLimits = [8_000, 65_535, 1_048_576, 0]

    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
        defaults.register(defaults: [
            Key.resultsStyle: SQLServerResultsStyle.grid.rawValue,
            Key.textColumnWidth: 256,
            Key.textLayout: SQLServerTextLayout.aligned.rawValue,
            Key.copiesHeaders: false,
            Key.valueLimit: 65_535,
            Key.showsCompletionTime: true,
            Key.continuesAfterError: false,
            Key.warnsAboutParameterLimit: true,
            Key.queryCodeLanguage: SQLServerQueryCode.Language.python.rawValue,
        ])
        resultsStyle = SQLServerResultsStyle(rawValue: defaults.string(forKey: Key.resultsStyle) ?? "") ?? .grid
        textColumnWidth = min(max(defaults.integer(forKey: Key.textColumnWidth), 1), Self.maximumTextColumnWidth)
        textLayout = SQLServerTextLayout(rawValue: defaults.string(forKey: Key.textLayout) ?? "") ?? .aligned
        copiesHeaders = defaults.bool(forKey: Key.copiesHeaders)
        valueLimit = max(defaults.integer(forKey: Key.valueLimit), 0)
        showsCompletionTime = defaults.bool(forKey: Key.showsCompletionTime)
        sessionOptions = defaults.data(forKey: Key.sessionOptions).flatMap { try? JSONDecoder().decode(SQLServerSessionOptions.self, from: $0) }
            ?? SQLServerSessionOptions()
        continuesAfterError = defaults.bool(forKey: Key.continuesAfterError)
        warnsAboutParameterLimit = defaults.bool(forKey: Key.warnsAboutParameterLimit)
        queryCodeLanguage = SQLServerQueryCode.Language(rawValue: defaults.string(forKey: Key.queryCodeLanguage) ?? "") ?? .python
    }

    private enum Key {
        static let resultsStyle = "SQLServerResultsStyle"
        static let textColumnWidth = "SQLServerTextColumnWidth"
        static let textLayout = "SQLServerTextLayout"
        static let copiesHeaders = "SQLServerCopiesHeaders"
        static let valueLimit = "SQLServerValueLimit"
        static let showsCompletionTime = "SQLServerShowsCompletionTime"
        static let sessionOptions = "SQLServerSessionOptions"
        static let continuesAfterError = "SQLServerContinuesAfterError"
        static let warnsAboutParameterLimit = "SQLServerWarnsAboutParameterLimit"
        static let queryCodeLanguage = "SQLServerQueryCodeLanguage"
    }

    // MARK: Results

    /// How a new console shows its results; each console can switch (View ▸ Show Results as Grid or as Text).
    var resultsStyle: SQLServerResultsStyle {
        didSet { defaults.set(resultsStyle.rawValue, forKey: Key.resultsStyle) }
    }

    /// The most characters each column of text results shows, from 1 to 8,192 (256 unless changed): a longer value is
    /// cut at it.
    var textColumnWidth: Int {
        didSet {
            let kept = min(max(textColumnWidth, 1), Self.maximumTextColumnWidth)
            if kept != textColumnWidth { textColumnWidth = kept }
            defaults.set(textColumnWidth, forKey: Key.textColumnWidth)
        }
    }

    /// How text results lay out their columns.
    var textLayout: SQLServerTextLayout {
        didSet { defaults.set(textLayout.rawValue, forKey: Key.textLayout) }
    }

    /// Copying rows from a result puts the column names first.
    var copiesHeaders: Bool {
        didSet { defaults.set(copiesHeaders, forKey: Key.copiesHeaders) }
    }

    /// How much of a long value a result keeps, in characters (bytes for binary values); 0 keeps every value whole. A
    /// value cut short is marked, and loads whole when it's opened.
    var valueLimit: Int {
        didSet {
            if valueLimit < 0 { valueLimit = 0 }
            defaults.set(valueLimit, forKey: Key.valueLimit)
        }
    }

    /// `valueLimit` as a run's `RelationalExecuteOptions.maxValueLength`: nil keeps values whole.
    var maxValueLength: Int? { valueLimit == 0 ? nil : valueLimit }

    /// A run's messages end with "Completion time: …".
    var showsCompletionTime: Bool {
        didSet { defaults.set(showsCompletionTime, forKey: Key.showsCompletionTime) }
    }

    // MARK: Queries

    /// The SET options a new console's connection starts with (SQL Server's interactive defaults unless changed); a
    /// console's own Session Options change them for that console only.
    var sessionOptions: SQLServerSessionOptions {
        didSet {
            if let data = try? JSONEncoder().encode(sessionOptions) { defaults.set(data, forKey: Key.sessionOptions) }
        }
    }

    /// Run All goes on with the next batch after one fails, rather than stopping there.
    var continuesAfterError: Bool {
        didSet { defaults.set(continuesAfterError, forKey: Key.continuesAfterError) }
    }

    /// PuggleDB warns before it sends a statement with more parameters than SQL Server takes (`parameterLimit`), rather
    /// than letting the server refuse it.
    var warnsAboutParameterLimit: Bool {
        didSet { defaults.set(warnsAboutParameterLimit, forKey: Key.warnsAboutParameterLimit) }
    }

    /// The language a SQL Server console's Query Code was last shown in.
    var queryCodeLanguage: SQLServerQueryCode.Language {
        didSet { defaults.set(queryCodeLanguage.rawValue, forKey: Key.queryCodeLanguage) }
    }

    /// The default SET options that differ from SQL Server's interactive defaults, as statements ("SET NOCOUNT ON").
    var changedSessionOptions: [String] {
        let standard = Set(SQLServerSessionOptions().setStatements)
        return sessionOptions.setStatements.filter { !standard.contains($0) }
    }
}

// MARK: - Settings ▸ Results

/// SQL Server's section in Settings ▸ Results, after the shared ones: how a console shows results (a grid or text, and
/// text's columns), how much of a long value a result keeps, copying with headers, and the completion time.
struct SQLServerResultsSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        @Bindable var sqlServer = settings.sqlServer
        Section("SQL Server Results") {
            Picker("Show a console’s results in", selection: $sqlServer.resultsStyle) {
                ForEach(SQLServerResultsStyle.allCases) { style in Text(style.title).tag(style) }
            }
            LabeledContent("Characters in a column of text") {
                HStack(spacing: 4) {
                    TextField("Characters in a column of text", value: $sqlServer.textColumnWidth, format: .number)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 70)
                    Stepper("Characters in a column of text", value: $sqlServer.textColumnWidth, in: 1...SQLServerSettings.maximumTextColumnWidth, step: 16)
                        .labelsHidden()
                }
            }
            Picker("Lay out text’s columns", selection: $sqlServer.textLayout) {
                ForEach(SQLServerTextLayout.allCases) { layout in Text(layout.title).tag(layout) }
            }
            Picker("Long values in results", selection: $sqlServer.valueLimit) {
                ForEach(SQLServerSettings.valueLimits, id: \.self) { limit in
                    Text(limit == 0 ? "Kept whole" : "Cut at \(limit.formatted()) characters").tag(limit)
                }
            }
            Text("A value cut short is marked in the results, and opening it loads it whole. Text results also cut values at their column’s width, up to 8,192 characters.")
                .font(.db(11.5)).foregroundStyle(.secondary)
            Toggle("Include column names when copying rows", isOn: $sqlServer.copiesHeaders)
            Toggle("Show the completion time after a run", isOn: $sqlServer.showsCompletionTime)
        }
    }
}

// MARK: - Settings ▸ Queries

/// SQL Server's sections in Settings ▸ Queries, after the shared ones: Run All after a failing batch, the 2,100-parameter
/// warning, and the SET options new consoles start with (edited in a sheet, `SQLServerSessionOptionsSheet`).
struct SQLServerQuerySettings: View {
    @Bindable var settings: AppSettings
    @State private var editsSessionOptions = false

    var body: some View {
        @Bindable var sqlServer = settings.sqlServer
        Section("SQL Server Queries") {
            Toggle("Go on after a batch fails in Run All", isOn: $sqlServer.continuesAfterError)
            Text("Run All stops at the first batch that fails, unless this is on. A script’s own :on error command says otherwise for that script.")
                .font(.db(11.5)).foregroundStyle(.secondary)
            Toggle("Warn before sending more than 2,100 parameters", isOn: $sqlServer.warnsAboutParameterLimit)
            Text("SQL Server refuses a statement with more than 2,100 parameters. With this on, PuggleDB says so before sending one, rather than letting the server refuse it.")
                .font(.db(11.5)).foregroundStyle(.secondary)
        }
        Section("SQL Server Session Options") {
            LabeledContent("New consoles start with") {
                Text(Self.summary(sqlServer.changedSessionOptions))
                    .multilineTextAlignment(.trailing)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Edit Session Options…") { editsSessionOptions = true }
                Button("Reset to Defaults") { sqlServer.sessionOptions = SQLServerSessionOptions() }
                    .disabled(sqlServer.changedSessionOptions.isEmpty)
                Spacer()
            }
            Text("The SET options each new SQL Server console’s connection starts with. A console’s own Session Options change them for that console.")
                .font(.db(11.5)).foregroundStyle(.secondary)
        }
        .sheet(isPresented: $editsSessionOptions) {
            SQLServerSessionOptionsSheet(title: "Default Session Options", options: $sqlServer.sessionOptions) { editsSessionOptions = false }
        }
        .onAppear {
#if DEBUG
            // `-DBSQLServerSessionOptions YES` with `-DBSettings queries`: the sheet, for screenshots.
            if UserDefaults.standard.bool(forKey: "DBSQLServerSessionOptions") { editsSessionOptions = true }
#endif
        }
    }

    /// The changed options in a line: "SQL Server’s defaults", or "SET NOCOUNT ON and SET XACT_ABORT ON".
    static func summary(_ changed: [String]) -> String {
        switch changed.count {
        case 0: "SQL Server’s defaults"
        case 1: changed[0]
        case 2: changed[0] + " and " + changed[1]
        default: changed[0] + ", " + changed[1] + " and \(changed.count - 2) more"
        }
    }
}

// MARK: - Session options

/// A sheet for SET options: the form, the SET statements they make, Match Applications’ Defaults, Reset to Defaults and
/// Done. Changes apply as they're made.
struct SQLServerSessionOptionsSheet: View {
    let title: String
    @Binding var options: SQLServerSessionOptions
    /// Whether NOEXEC and PARSEONLY are offered: a console's own options have them, the defaults don't.
    var includesRunOptions = false
    let done: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Text(title).font(.db(14, .bold)).frame(maxWidth: .infinity, alignment: .leading).padding([.horizontal, .top], 20).padding(.bottom, 4)
            SQLServerSessionOptionsForm(options: $options, includesRunOptions: includesRunOptions)
            Divider()
            HStack(spacing: 8) {
                Button("Match Applications’ Defaults") { options.arithAbort = false }
                    .disabled(!options.arithAbort)
                    .help("Applications connect with ARITHABORT off, and SQL Server plans their queries separately: turn it off to see what they see")
                Button("Reset to Defaults") { options = SQLServerSessionOptions() }
                    .disabled(options == SQLServerSessionOptions())
                Spacer()
                Button("Done", action: done)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 16)
            .frame(height: 50)
        }
        .frame(width: 560, height: 640)
    }
}

/// The SET options a SQL Server connection runs with, in plain words with the T-SQL each one sends under it, grouped as
/// running, locks and transactions, and the ANSI options; then the SET statements they make. Used for Settings'
/// defaults and a console's own options.
struct SQLServerSessionOptionsForm: View {
    @Binding var options: SQLServerSessionOptions
    /// Whether NOEXEC and PARSEONLY are offered: they apply around a console's run, never as a default.
    var includesRunOptions = false

    var body: some View {
        Form {
            Section("Running") {
                toggle("Leave out the “(n rows affected)” messages", "SET NOCOUNT ON", \.noCount)
                toggle("Roll back the whole transaction when a statement fails", "SET XACT_ABORT ON", \.xactAbort)
                toggle("End a statement on an overflow or a division by zero", "SET ARITHABORT ON", \.arithAbort)
                toggle("Joining text with NULL makes NULL", "SET CONCAT_NULL_YIELDS_NULL ON", \.concatNullYieldsNull)
                toggle("Start a transaction with the first statement that needs one", "SET IMPLICIT_TRANSACTIONS ON", \.implicitTransactions)
                toggle("Report each statement’s reads", "SET STATISTICS IO ON", \.statisticsIO)
                toggle("Report each statement’s times", "SET STATISTICS TIME ON", \.statisticsTime)
                if includesRunOptions {
                    toggle("Compile statements without running them", "SET NOEXEC ON", \.noExec)
                    toggle("Only check the statements’ syntax", "SET PARSEONLY ON", \.parseOnly)
                }
                number("Stop each statement after this many rows", "SET ROWCOUNT; 0 for every row", \.rowCount, range: 0...Int(Int32.max))
                number("Most bytes of a long value the server sends", "SET TEXTSIZE", \.textSize, range: 0...Int(Int32.max))
            }
            Section("Locks and Transactions") {
                Picker(selection: $options.isolationLevel) {
                    ForEach(SQLServerSessionOptions.IsolationLevel.allCases, id: \.self) { level in Text(Self.title(level)).tag(level) }
                } label: {
                    labeled("Isolation level", "SET TRANSACTION ISOLATION LEVEL")
                }
                Picker(selection: $options.deadlockPriority) {
                    ForEach(SQLServerSessionOptions.DeadlockPriority.allCases, id: \.self) { priority in Text(Self.title(priority)).tag(priority) }
                } label: {
                    labeled("Give way in a deadlock", "SET DEADLOCK_PRIORITY")
                }
                number("Milliseconds to wait for a lock", "SET LOCK_TIMEOUT; −1 waits as long as it takes", \.lockTimeout, range: -1...Int(Int32.max))
                number("Refuse queries estimated to cost more than", "SET QUERY_GOVERNOR_COST_LIMIT; 0 for no limit", \.queryGovernorCostLimit,
                       range: 0...Int(Int32.max))
            }
            Section("ANSI") {
                toggle("Comparing with NULL is never true", "SET ANSI_NULLS ON", \.ansiNulls)
                toggle("New columns allow NULL unless they say otherwise", "SET ANSI_NULL_DFLT_ON ON", \.ansiNullDefaultOn)
                toggle("Keep trailing spaces and zeros in values", "SET ANSI_PADDING ON", \.ansiPadding)
                toggle("Standard warnings, and errors for values cut short", "SET ANSI_WARNINGS ON", \.ansiWarnings)
                toggle("Close cursors when a transaction commits", "SET CURSOR_CLOSE_ON_COMMIT ON", \.cursorCloseOnCommit)
                toggle("Double quotes name things rather than quote text", "SET QUOTED_IDENTIFIER ON", \.quotedIdentifier)
            }
            Section("The Statements Sent") {
                Text(options.setStatements.joined(separator: "\n"))
                    .font(.code(11))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
    }

    /// A label in words, with the T-SQL under it.
    private func labeled(_ title: String, _ statement: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
            Text(statement).font(.code(10.5)).foregroundStyle(.secondary)
        }
    }

    private func toggle(_ title: String, _ statement: String, _ keyPath: WritableKeyPath<SQLServerSessionOptions, Bool>) -> some View {
        Toggle(isOn: Binding(get: { options[keyPath: keyPath] }, set: { options[keyPath: keyPath] = $0 })) {
            labeled(title, statement)
        }
    }

    private func number(_ title: String, _ statement: String, _ keyPath: WritableKeyPath<SQLServerSessionOptions, Int>, range: ClosedRange<Int>) -> some View {
        LabeledContent {
            TextField(title, value: Binding(get: { options[keyPath: keyPath] }, set: { options[keyPath: keyPath] = min(max($0, range.lowerBound), range.upperBound) }),
                      format: .number.grouping(.never))
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .frame(width: 110)
        } label: {
            labeled(title, statement)
        }
    }

    static func title(_ level: SQLServerSessionOptions.IsolationLevel) -> String {
        switch level {
        case .readUncommitted: "Read uncommitted"
        case .readCommitted: "Read committed"
        case .repeatableRead: "Repeatable read"
        case .snapshot: "Snapshot"
        case .serializable: "Serializable"
        }
    }

    static func title(_ priority: SQLServerSessionOptions.DeadlockPriority) -> String {
        switch priority {
        case .low: "First (low priority)"
        case .normal: "As usual (normal priority)"
        case .high: "Last (high priority)"
        }
    }
}
