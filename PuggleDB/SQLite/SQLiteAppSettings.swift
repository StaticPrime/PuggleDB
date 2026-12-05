import AppKit
import Foundation
import Observation
import PuggleDBKit
import SwiftUI

/// SQLite's own settings (Settings ▸ Results and Settings ▸ Queries), kept in the app's defaults beside PuggleDB's others,
/// each with a key starting "SQLite": reach them through `AppSettings.sqlite`.
@Observable
final class SQLiteAppSettings {
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
        resultsAsText = defaults.bool(forKey: Key.resultsAsText)
        valueLimit = defaults.object(forKey: Key.valueLimit) as? Int ?? 65_535
        copiesHeaders = defaults.bool(forKey: Key.copiesHeaders)
        showsCompletionTime = defaults.object(forKey: Key.showsCompletionTime) as? Bool ?? true
        continuesAfterError = defaults.bool(forKey: Key.continuesAfterError)
        queryCodeLanguage = defaults.string(forKey: Key.queryCodeLanguage) ?? ""
    }

    private enum Key {
        static let resultsAsText = "SQLiteResultsAsText"
        static let valueLimit = "SQLiteValueLimit"
        static let copiesHeaders = "SQLiteCopiesHeaders"
        static let showsCompletionTime = "SQLiteShowsCompletionTime"
        static let continuesAfterError = "SQLiteContinuesAfterError"
        static let queryCodeLanguage = "SQLiteQueryCodeLanguage"
    }

    /// New consoles show their results as text rather than in grids.
    var resultsAsText: Bool {
        didSet { defaults.set(resultsAsText, forKey: Key.resultsAsText) }
    }

    /// Characters (or bytes) a value keeps in a console's results; 0 keeps every value whole.
    var valueLimit: Int {
        didSet { defaults.set(valueLimit, forKey: Key.valueLimit) }
    }

    /// Copying whole rows from a result puts the column names first.
    var copiesHeaders: Bool {
        didSet { defaults.set(copiesHeaders, forKey: Key.copiesHeaders) }
    }

    /// A run's messages end with when it finished.
    var showsCompletionTime: Bool {
        didSet { defaults.set(showsCompletionTime, forKey: Key.showsCompletionTime) }
    }

    /// Run All goes on after a statement fails, rather than stopping there.
    var continuesAfterError: Bool {
        didSet { defaults.set(continuesAfterError, forKey: Key.continuesAfterError) }
    }

    /// The language Query Code was last shown in (`RelationalCodeLanguage.id`); empty for the first one offered.
    var queryCodeLanguage: String {
        didSet { defaults.set(queryCodeLanguage, forKey: Key.queryCodeLanguage) }
    }
}

/// What SQLite's consoles take from Settings, and connection failures in plain words.
extension SQLiteDialect {
    @MainActor func consolePreferences(in settings: AppSettings) -> RelationalConsolePreferences {
        let sqlite = settings.sqlite
        var preferences = RelationalConsolePreferences()
        preferences.resultsAsText = sqlite.resultsAsText
        preferences.copiesHeaders = sqlite.copiesHeaders
        preferences.maxValueLength = sqlite.valueLimit == 0 ? nil : sqlite.valueLimit
        preferences.showsCompletionTime = sqlite.showsCompletionTime
        preferences.continuesAfterError = sqlite.continuesAfterError
        preferences.queryCodeLanguage = sqlite.queryCodeLanguage
        return preferences
    }

    @MainActor func keepQueryCodeLanguage(_ language: String, in settings: AppSettings) {
        settings.sqlite.queryCodeLanguage = language
    }

    /// SQLite's connections have no session options to edit.
    @MainActor func editSessionOptions(_ options: [RelationalSessionOption], inEffect: [String: RelationalSessionOption.Value],
                                       over window: NSWindow?) async -> [RelationalSessionOption]? {
        nil
    }

    @MainActor func connectionFailure(_ error: any Error) -> String {
        OpenConnection.message(error)
    }
}

/// Settings ▸ Results' SQLite section: how a SQLite console shows its results.
struct SQLiteResultsSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        @Bindable var sqlite = settings.sqlite
        Section("SQLite Results") {
            Picker("Show a console’s results in", selection: $sqlite.resultsAsText) {
                Text("Grids").tag(false)
                Text("Text").tag(true)
            }
            Picker("Long values in results", selection: $sqlite.valueLimit) {
                ForEach(MySQLSettings.valueLimits, id: \.self) { limit in
                    Text(limit == 0 ? "Kept whole" : "Cut at \(limit.formatted()) characters").tag(limit)
                }
            }
            Text("A value cut short is marked in the results, and opening it loads it whole.")
                .font(.db(11.5)).foregroundStyle(.secondary)
            Toggle("Include column names when copying rows", isOn: $sqlite.copiesHeaders)
            Toggle("Show the completion time after a run", isOn: $sqlite.showsCompletionTime)
        }
    }
}

/// Settings ▸ Queries' SQLite section: Run All after a failing statement.
struct SQLiteQuerySettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        @Bindable var sqlite = settings.sqlite
        Section("SQLite Queries") {
            Toggle("Keep running a script’s statements after one fails", isOn: $sqlite.continuesAfterError)
        }
    }
}
