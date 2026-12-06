import AppKit
import PuggleDBKit
import SwiftUI

/// What MySQL's consoles take from Settings ▸ Results and Settings ▸ Queries (`MySQLSettings`), their own Session
/// Settings sheet, and connection failures in plain words.
extension MySQLDialect {
    // MARK: Settings

    @MainActor func consolePreferences(in settings: AppSettings) -> RelationalConsolePreferences {
        let mySQL = settings.mySQL
        var preferences = RelationalConsolePreferences()
        preferences.resultsAsText = mySQL.resultsAsText
        preferences.copiesHeaders = mySQL.copiesHeaders
        preferences.maxValueLength = mySQL.valueLimit == 0 ? nil : mySQL.valueLimit
        preferences.showsCompletionTime = mySQL.showsCompletionTime
        preferences.continuesAfterError = mySQL.continuesAfterError
        preferences.sessionOptions = MySQLConsoleOptions.options(from: mySQL.consoleSessionOptions, fetchesWarnings: mySQL.consoleFetchesWarnings)
        preferences.queryCodeLanguage = mySQL.queryCodeLanguage.rawValue
        return preferences
    }

    @MainActor func keepQueryCodeLanguage(_ language: String, in settings: AppSettings) {
        guard let language = MySQLQueryCode.Language(rawValue: language) else { return }
        settings.mySQL.queryCodeLanguage = language
    }

    // MARK: Session options

    /// Query ▸ Session Options…: the console's settings over what its session has in effect; Done sends them when
    /// they changed.
    @MainActor func editSessionOptions(_ options: [RelationalSessionOption], inEffect: [String: RelationalSessionOption.Value],
                                       over window: NSWindow?) async -> [RelationalSessionOption]? {
        let (session, warnings) = MySQLConsoleOptions.merged(options, inEffect: inEffect)
        let shown = MySQLConsoleSessionSettings(options: session, fetchesWarnings: warnings)
        let chosen = await RelationalConsoleSheets.present("Session Settings", over: window) { finish in
            MySQLConsoleSessionOptionsView(settings: shown, isMariaDB: server?.isMariaDB == true, finish: finish)
        }
        guard let chosen, chosen != shown else { return nil }
        return MySQLConsoleOptions.options(from: chosen.options, fetchesWarnings: chosen.fetchesWarnings)
    }

    // MARK: The connection

    @MainActor func connectionFailure(_ error: any Error) -> String {
        OpenConnection.message(error)
    }
}

/// A console's session settings as its sheet edits them: the server's settings and whether warnings are fetched.
nonisolated struct MySQLConsoleSessionSettings: Hashable, Sendable {
    var options: MySQLSessionOptions
    var fetchesWarnings: Bool
}

/// A console's own Session Settings, starting from what's in effect on its session; Done sends them.
private struct MySQLConsoleSessionOptionsView: View {
    @State var settings: MySQLConsoleSessionSettings
    let isMariaDB: Bool
    let finish: (MySQLConsoleSessionSettings?) -> Void

    var body: some View {
        MySQLSessionOptionsSheet(title: "Session Settings", options: $settings.options, fetchesWarnings: $settings.fetchesWarnings,
                                 isMariaDB: isMariaDB, cancel: { finish(nil) }, done: { finish(settings) })
    }
}

/// The session settings a MySQL console runs with, in plain words with the statement each one sends under it, and the
/// SET statements they make. Used for Settings' defaults and a console's own settings.
struct MySQLSessionOptionsSheet: View {
    let title: String
    @Binding var options: MySQLSessionOptions
    @Binding var fetchesWarnings: Bool
    /// A MariaDB console's sheet: its time limit is MariaDB's own.
    var isMariaDB = false
    var cancel: (() -> Void)?
    let done: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Text(title).font(.db(14, .bold)).frame(maxWidth: .infinity, alignment: .leading).padding([.horizontal, .top], 20).padding(.bottom, 4)
            MySQLSessionOptionsForm(options: $options, fetchesWarnings: $fetchesWarnings, isMariaDB: isMariaDB)
            Divider()
            HStack(spacing: 8) {
                Button("Reset to Defaults") {
                    options = MySQLSessionOptions()
                    fetchesWarnings = true
                }
                .disabled(options == MySQLSessionOptions() && fetchesWarnings)
                Spacer()
                if let cancel {
                    Button("Cancel", action: cancel)
                        .keyboardShortcut(.cancelAction)
                }
                Button("Done", action: done)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 16)
            .frame(height: 50)
        }
        .frame(width: 560, height: 600)
    }
}

/// The settings, grouped as running, transactions and checks, and the session's SQL mode and time zone; then the SET
/// statements they make. A setting left empty is the server's own (or the connection's).
struct MySQLSessionOptionsForm: View {
    @Binding var options: MySQLSessionOptions
    @Binding var fetchesWarnings: Bool
    var isMariaDB = false

    var body: some View {
        Form {
            Section("Running") {
                Toggle(isOn: $fetchesWarnings) {
                    labeled("Show the server’s warnings and notes after each statement", "SHOW WARNINGS")
                }
                Toggle(isOn: $options.sqlSafeUpdates) {
                    labeled("Refuse UPDATE and DELETE without a key in their WHERE or a LIMIT", "SET sql_safe_updates = 1")
                }
                Toggle(isOn: Binding(get: { options.maxExecutionTimeMs != nil }, set: { options.maxExecutionTimeMs = $0 ? (options.maxExecutionTimeMs ?? 30_000) : nil })) {
                    if isMariaDB {
                        labeled("Stop a statement that runs longer than a time limit", "SET max_statement_time")
                    } else {
                        labeled("Stop a SELECT that runs longer than a time limit", "SET max_execution_time")
                    }
                }
                if options.maxExecutionTimeMs != nil {
                    LabeledContent {
                        TextField("Milliseconds", value: Binding(get: { options.maxExecutionTimeMs ?? 0 }, set: { options.maxExecutionTimeMs = max($0, 0) }),
                                  format: .number.grouping(.never))
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .frame(width: 110)
                    } label: {
                        labeled(isMariaDB ? "Milliseconds a statement may run" : "Milliseconds a SELECT may run", "0 for no limit")
                    }
                }
            }
            Section("Transactions and Checks") {
                Picker(selection: $options.isolationLevel) {
                    Text("The server’s own").tag(MySQLIsolationLevel?.none)
                    ForEach(MySQLIsolationLevel.allCases, id: \.self) { level in Text(Self.title(level)).tag(MySQLIsolationLevel?.some(level)) }
                } label: {
                    labeled("Isolation level", "SET SESSION TRANSACTION ISOLATION LEVEL")
                }
                Toggle(isOn: $options.foreignKeyChecks) {
                    labeled("Check foreign keys", "SET foreign_key_checks = 1")
                }
                Toggle(isOn: $options.uniqueChecks) {
                    labeled("Check unique indexes", "SET unique_checks = 1")
                }
            }
            Section("SQL Mode and Time Zone") {
                LabeledContent {
                    TextField("SQL mode", text: Binding(get: { options.sqlMode ?? "" }, set: { options.sqlMode = $0.isEmpty ? nil : $0 }),
                              prompt: Text("The connection’s own"))
                        .labelsHidden()
                        .font(.code(11))
                } label: {
                    labeled("SQL mode", "SET sql_mode")
                }
                LabeledContent {
                    TextField("Time zone", text: Binding(get: { options.timeZone ?? "" }, set: { options.timeZone = $0.isEmpty ? nil : $0 }),
                              prompt: Text("The connection’s own"))
                        .labelsHidden()
                        .frame(width: 160)
                } label: {
                    labeled("Time zone", "SET time_zone; “+00:00” or a name such as “Europe/Paris”")
                }
            }
            Section("The Statements Sent") {
                Text(options.setStatements(backslashEscapes: true, mariaDB: isMariaDB).joined(separator: "\n"))
                    .font(.code(11))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
    }

    /// A label in words, with the statement under it.
    private func labeled(_ title: String, _ statement: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
            Text(statement).font(.code(10.5)).foregroundStyle(.secondary)
        }
    }

    static func title(_ level: MySQLIsolationLevel) -> String {
        switch level {
        case .readUncommitted: "Read uncommitted"
        case .readCommitted: "Read committed"
        case .repeatableRead: "Repeatable read (InnoDB’s default)"
        case .serializable: "Serializable"
        }
    }
}

// MARK: - Settings

/// Settings ▸ Results' MySQL section: how a console shows its results.
struct MySQLConsoleResultsSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        @Bindable var mySQL = settings.mySQL
        Section("MySQL Results") {
            Picker("Show a console’s results in", selection: $mySQL.resultsAsText) {
                Text("Grids").tag(false)
                Text("Text").tag(true)
            }
            Picker("Long values in results", selection: $mySQL.valueLimit) {
                ForEach(MySQLSettings.valueLimits, id: \.self) { limit in
                    Text(limit == 0 ? "Kept whole" : "Cut at \(limit.formatted()) characters").tag(limit)
                }
            }
            Text("A value cut short is marked in the results, and opening it loads it whole.")
                .font(.db(11.5)).foregroundStyle(.secondary)
            Toggle("Include column names when copying rows", isOn: $mySQL.copiesHeaders)
            Toggle("Show the completion time after a run", isOn: $mySQL.showsCompletionTime)
        }
    }
}

/// Settings ▸ Queries' MySQL section: Run All after a failing statement, warnings, and the session settings new consoles
/// start with (edited in a sheet).
struct MySQLConsoleQuerySettings: View {
    @Bindable var settings: AppSettings
    @State private var editsSessionOptions = false

    var body: some View {
        @Bindable var mySQL = settings.mySQL
        Section("MySQL Queries") {
            Toggle("Keep running a script’s statements after one fails", isOn: $mySQL.continuesAfterError)
            Toggle("Show the server’s warnings and notes after each statement", isOn: $mySQL.consoleFetchesWarnings)
            LabeledContent("Session settings new consoles start with") {
                HStack(spacing: 8) {
                    Button("Reset to Defaults") {
                        mySQL.consoleSessionOptions = MySQLSessionOptions()
                        mySQL.consoleFetchesWarnings = true
                    }
                    .disabled(mySQL.consoleSessionOptions == MySQLSessionOptions() && mySQL.consoleFetchesWarnings)
                    Button("Edit…") { editsSessionOptions = true }
                }
            }
        }
        .sheet(isPresented: $editsSessionOptions) {
            MySQLSessionOptionsSheet(title: "Default Session Settings", options: $mySQL.consoleSessionOptions, fetchesWarnings: $mySQL.consoleFetchesWarnings) {
                editsSessionOptions = false
            }
        }
    }
}
