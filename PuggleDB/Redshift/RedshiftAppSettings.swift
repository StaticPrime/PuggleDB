import AppKit
import Foundation
import Observation
import PuggleDBKit
import SwiftUI

/// Amazon Redshift's own settings (Settings ▸ Results and Settings ▸ Queries), kept in the app's defaults beside PuggleDB's
/// others, each with a key starting "Redshift": reach them through `AppSettings.redshift`.
@Observable
final class RedshiftAppSettings {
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
        static let resultsAsText = "RedshiftResultsAsText"
        static let valueLimit = "RedshiftValueLimit"
        static let copiesHeaders = "RedshiftCopiesHeaders"
        static let showsCompletionTime = "RedshiftShowsCompletionTime"
        static let continuesAfterError = "RedshiftContinuesAfterError"
        static let queryCodeLanguage = "RedshiftQueryCodeLanguage"
    }

    /// New consoles show their results as text rather than in grids.
    var resultsAsText: Bool {
        didSet { defaults.set(resultsAsText, forKey: Key.resultsAsText) }
    }

    /// Characters a value keeps in a console's results; 0 keeps every value whole.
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

/// What Redshift's consoles take from Settings, their Session Options, and connection failures in plain words. The rest of
/// Redshift's console support is in `Console/RedshiftConsoleSupport.swift`.
extension RedshiftDialect {
    @MainActor func consolePreferences(in settings: AppSettings) -> RelationalConsolePreferences {
        let redshift = settings.redshift
        var preferences = RelationalConsolePreferences()
        preferences.resultsAsText = redshift.resultsAsText
        preferences.copiesHeaders = redshift.copiesHeaders
        preferences.maxValueLength = redshift.valueLimit == 0 ? nil : redshift.valueLimit
        preferences.showsCompletionTime = redshift.showsCompletionTime
        preferences.continuesAfterError = redshift.continuesAfterError
        preferences.queryCodeLanguage = redshift.queryCodeLanguage
        return preferences
    }

    @MainActor func keepQueryCodeLanguage(_ language: String, in settings: AppSettings) {
        settings.redshift.queryCodeLanguage = language
    }

    /// Query ▸ Session Options…: Redshift's sheet (`RedshiftConsoleOptions.edit`).
    @MainActor func editSessionOptions(_ options: [RelationalSessionOption], inEffect: [String: RelationalSessionOption.Value],
                                       over window: NSWindow?) async -> [RelationalSessionOption]? {
        await RedshiftConsoleOptions.edit(options, inEffect: inEffect, over: window)
    }

    @MainActor func connectionFailure(_ error: any Error) -> String {
        OpenConnection.message(error)
    }
}

// MARK: - Settings

/// Settings ▸ Results' Amazon Redshift section: how a Redshift console shows its results.
struct RedshiftResultsSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        @Bindable var redshift = settings.redshift
        Section("Amazon Redshift Results") {
            Picker("Show a console’s results in", selection: $redshift.resultsAsText) {
                Text("Grids").tag(false)
                Text("Text").tag(true)
            }
            Picker("Long values in results", selection: $redshift.valueLimit) {
                ForEach(MySQLSettings.valueLimits, id: \.self) { limit in
                    Text(limit == 0 ? "Kept whole" : "Cut at \(limit.formatted()) characters").tag(limit)
                }
            }
            // Load Whole Value can't read a Redshift console's cut value again (the console support's `wholeValueRefusal`):
            // running the query again is the way to see it whole.
            Text("A value cut short is marked in the results. To see it whole, choose Kept whole and run the query again.")
                .font(.db(11.5)).foregroundStyle(.secondary)
            Toggle("Include column names when copying rows", isOn: $redshift.copiesHeaders)
            Toggle("Show the completion time after a run", isOn: $redshift.showsCompletionTime)
        }
    }
}

/// Settings ▸ Queries' Amazon Redshift section: Run All after a failing statement.
struct RedshiftQuerySettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        @Bindable var redshift = settings.redshift
        Section("Amazon Redshift Queries") {
            Toggle("Keep running a script’s statements after one fails", isOn: $redshift.continuesAfterError)
        }
    }
}
