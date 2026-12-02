import Foundation
import Observation
import PuggleDBKit
import SwiftUI

/// Amazon Aurora MySQL's and MySQL's own settings (Settings ▸ Results and Settings ▸ Queries), kept in the app's
/// defaults beside PuggleDB's others: reach them through `AppSettings.mySQL`. MySQL's areas add theirs here (each with a
/// key starting "MySQL"), and show them in the sections below, so `AppSettings` and the Settings window stay as they
/// are.
@Observable
final class MySQLSettings {
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// The defaults the settings are kept in, for the areas' own keys.
    var store: UserDefaults { defaults }
}

/// Settings ▸ Results' MySQL section (after SQL Server's): nothing yet; MySQL's areas add their results settings here.
struct MySQLResultsSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        EmptyView()
    }
}

/// Settings ▸ Queries' MySQL section (after SQL Server's): nothing yet; MySQL's areas add their console and query
/// settings here.
struct MySQLQuerySettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        EmptyView()
    }
}
