import Foundation
import Observation
import PuggleDBKit
import SwiftUI

/// Amazon DynamoDB's own settings (Settings ▸ Results and Settings ▸ Queries), kept in the app's defaults beside
/// PuggleDB's others, each with a key starting "DynamoDB": reach them through `AppSettings.dynamoDB`.
@Observable
final class DynamoDBAppSettings {
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
        readsConsistently = defaults.bool(forKey: Key.readsConsistently)
        showsConsumedCapacity = defaults.object(forKey: Key.showsConsumedCapacity) as? Bool ?? true
        continuesAfterError = defaults.bool(forKey: Key.continuesAfterError)
        queryCodeLanguage = defaults.string(forKey: Key.queryCodeLanguage) ?? ""
    }

    private enum Key {
        static let readsConsistently = "DynamoDBReadsConsistently"
        static let showsConsumedCapacity = "DynamoDBShowsConsumedCapacity"
        static let continuesAfterError = "DynamoDBContinuesAfterError"
        static let queryCodeLanguage = "DynamoDBQueryCodeLanguage"
    }

    /// A table's new tab reads with strongly consistent reads (twice the read capacity, never from a global index),
    /// rather than eventually consistent ones.
    var readsConsistently: Bool {
        didSet { defaults.set(readsConsistently, forKey: Key.readsConsistently) }
    }

    /// A tab says how much read or write capacity each request used (`ReturnConsumedCapacity`).
    var showsConsumedCapacity: Bool {
        didSet { defaults.set(showsConsumedCapacity, forKey: Key.showsConsumedCapacity) }
    }

    /// Run All in a PartiQL console goes on after a statement fails, rather than stopping there.
    var continuesAfterError: Bool {
        didSet { defaults.set(continuesAfterError, forKey: Key.continuesAfterError) }
    }

    /// The language Query Code was last shown in; empty for the first one offered.
    var queryCodeLanguage: String {
        didSet { defaults.set(queryCodeLanguage, forKey: Key.queryCodeLanguage) }
    }
}

// MARK: - Settings

/// Settings ▸ Results' Amazon DynamoDB section: what a table's tab and a console show beside the items.
struct DynamoDBResultsSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        @Bindable var dynamoDB = settings.dynamoDB
        Section("Amazon DynamoDB Results") {
            Toggle("Show the capacity each request used", isOn: $dynamoDB.showsConsumedCapacity)
            Text("Item counts and table sizes come from DynamoDB, which updates them about every six hours, so they’re shown as approximate.")
                .font(.db(11.5)).foregroundStyle(.secondary)
        }
    }
}

/// Settings ▸ Queries' Amazon DynamoDB section: consistent reads, and Run All after a failing statement.
struct DynamoDBQuerySettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        @Bindable var dynamoDB = settings.dynamoDB
        Section("Amazon DynamoDB Queries") {
            Toggle("Read with strongly consistent reads", isOn: $dynamoDB.readsConsistently)
            Text("A table’s new tab starts with this. Strongly consistent reads use twice the read capacity, and global secondary indexes don’t have them.")
                .font(.db(11.5)).foregroundStyle(.secondary)
            Toggle("Keep running a PartiQL script’s statements after one fails", isOn: $dynamoDB.continuesAfterError)
        }
    }
}
