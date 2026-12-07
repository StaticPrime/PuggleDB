import AppKit
import Foundation
import Observation
import PuggleDBKit
import SwiftUI

/// Snowflake's own settings (Settings ▸ Results and Settings ▸ Queries), kept in the app's defaults beside PuggleDB's others,
/// each with a key starting "Snowflake": reach them through `AppSettings.snowflake`.
@Observable
final class SnowflakeAppSettings {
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
        static let resultsAsText = "SnowflakeResultsAsText"
        static let valueLimit = "SnowflakeValueLimit"
        static let copiesHeaders = "SnowflakeCopiesHeaders"
        static let showsCompletionTime = "SnowflakeShowsCompletionTime"
        static let continuesAfterError = "SnowflakeContinuesAfterError"
        static let queryCodeLanguage = "SnowflakeQueryCodeLanguage"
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

/// What Snowflake's consoles take from Settings, and connection failures in plain words.
extension SnowflakeDialect {
    @MainActor func consolePreferences(in settings: AppSettings) -> RelationalConsolePreferences {
        let snowflake = settings.snowflake
        var preferences = RelationalConsolePreferences()
        preferences.resultsAsText = snowflake.resultsAsText
        preferences.copiesHeaders = snowflake.copiesHeaders
        preferences.maxValueLength = snowflake.valueLimit == 0 ? nil : snowflake.valueLimit
        preferences.showsCompletionTime = snowflake.showsCompletionTime
        preferences.continuesAfterError = snowflake.continuesAfterError
        preferences.queryCodeLanguage = snowflake.queryCodeLanguage
        return preferences
    }

    @MainActor func keepQueryCodeLanguage(_ language: String, in settings: AppSettings) {
        settings.snowflake.queryCodeLanguage = language
    }

    /// Snowflake's connections have no session options to edit.
    @MainActor func editSessionOptions(_ options: [RelationalSessionOption], inEffect: [String: RelationalSessionOption.Value],
                                       over window: NSWindow?) async -> [RelationalSessionOption]? {
        nil
    }

    @MainActor func connectionFailure(_ error: any Error) -> String {
        OpenConnection.message(error)
    }
}

/// Settings ▸ Results' Snowflake section: how a Snowflake console shows its results.
struct SnowflakeResultsSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        @Bindable var snowflake = settings.snowflake
        Section("Snowflake Results") {
            Picker("Show a console’s results in", selection: $snowflake.resultsAsText) {
                Text("Grids").tag(false)
                Text("Text").tag(true)
            }
            Picker("Long values in results", selection: $snowflake.valueLimit) {
                ForEach(MySQLSettings.valueLimits, id: \.self) { limit in
                    Text(limit == 0 ? "Kept whole" : "Cut at \(limit.formatted()) characters").tag(limit)
                }
            }
            // A console's Snowflake results don't name the table and column each value comes from, so Load Whole Value
            // can't find a cut value again: running the query again is the way to see it whole.
            Text("A value cut short is marked in the results. To see it whole, choose Kept whole and run the query again.")
                .font(.db(11.5)).foregroundStyle(.secondary)
            Toggle("Include column names when copying rows", isOn: $snowflake.copiesHeaders)
            Toggle("Show the completion time after a run", isOn: $snowflake.showsCompletionTime)
        }
    }
}

/// Settings ▸ Queries' Snowflake section: Run All after a failing statement.
struct SnowflakeQuerySettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        @Bindable var snowflake = settings.snowflake
        Section("Snowflake Queries") {
            Toggle("Keep running a script’s statements after one fails", isOn: $snowflake.continuesAfterError)
        }
    }
}
