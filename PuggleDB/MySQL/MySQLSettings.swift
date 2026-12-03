import Foundation
import Observation
import PuggleDBKit
import SwiftUI

/// MySQL's own settings, for MySQL and Amazon Aurora MySQL connections (Settings ▸ Results and Settings ▸ Queries),
/// kept in the app's defaults beside PuggleDB's others: reach them through `AppSettings.mySQL`. MySQL's areas add theirs
/// here (each with a key starting "MySQL"), and show them in the sections below, so `AppSettings` and the Settings window
/// stay as they are.
@Observable
final class MySQLSettings {
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
        resultsAsText = defaults.bool(forKey: Key.resultsAsText)
        valueLimit = defaults.object(forKey: Key.valueLimit) as? Int ?? 65_535
        copiesHeaders = defaults.bool(forKey: Key.copiesHeaders)
        showsCompletionTime = defaults.object(forKey: Key.showsCompletionTime) as? Bool ?? true
        continuesAfterError = defaults.bool(forKey: Key.continuesAfterError)
        consoleSessionOptions = defaults.data(forKey: Key.consoleSessionOptions).flatMap { try? JSONDecoder().decode(MySQLSessionOptions.self, from: $0) }
            ?? MySQLSessionOptions()
        consoleFetchesWarnings = defaults.object(forKey: Key.consoleFetchesWarnings) as? Bool ?? true
        queryCodeLanguage = defaults.string(forKey: Key.queryCodeLanguage).flatMap(MySQLQueryCode.Language.init(rawValue:)) ?? .python
    }

    /// The defaults the settings are kept in, for the areas' own keys.
    var store: UserDefaults { defaults }

    private enum Key {
        static let resultsAsText = "MySQLResultsAsText"
        static let valueLimit = "MySQLValueLimit"
        static let copiesHeaders = "MySQLCopiesHeaders"
        static let showsCompletionTime = "MySQLShowsCompletionTime"
        static let continuesAfterError = "MySQLContinuesAfterError"
        static let consoleSessionOptions = "MySQLConsoleSessionOptions"
        static let consoleFetchesWarnings = "MySQLConsoleFetchesWarnings"
        static let queryCodeLanguage = "MySQLQueryCodeLanguage"
    }

    // MARK: Consoles (the Console area's)

    /// New consoles show their results as text rather than in grids.
    var resultsAsText: Bool {
        didSet { defaults.set(resultsAsText, forKey: Key.resultsAsText) }
    }

    /// Characters (or bytes) a value keeps in a console's results; 0 keeps every value whole.
    var valueLimit: Int {
        didSet { defaults.set(valueLimit, forKey: Key.valueLimit) }
    }

    /// The limits Settings offers for long values.
    static let valueLimits = [0, 1_024, 8_192, 65_535, 1_048_576]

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

    /// The session settings new consoles start with.
    var consoleSessionOptions: MySQLSessionOptions {
        didSet {
            if let data = try? JSONEncoder().encode(consoleSessionOptions) { defaults.set(data, forKey: Key.consoleSessionOptions) }
        }
    }

    /// New consoles show the server's warnings and notes after each statement (`SHOW WARNINGS`).
    var consoleFetchesWarnings: Bool {
        didSet { defaults.set(consoleFetchesWarnings, forKey: Key.consoleFetchesWarnings) }
    }

    /// The language Query Code was last shown in.
    var queryCodeLanguage: MySQLQueryCode.Language {
        didSet { defaults.set(queryCodeLanguage.rawValue, forKey: Key.queryCodeLanguage) }
    }
}

/// Settings ▸ Results' MySQL section (after SQL Server's): how a console shows its results (the Console area's).
struct MySQLResultsSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        MySQLConsoleResultsSettings(settings: settings)
    }
}

/// Settings ▸ Queries' MySQL section (after SQL Server's): Run All after a failing statement, warnings, and the session
/// settings new consoles start with (the Console area's).
struct MySQLQuerySettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        MySQLConsoleQuerySettings(settings: settings)
    }
}
