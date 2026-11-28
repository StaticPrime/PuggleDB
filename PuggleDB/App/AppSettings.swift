import Foundation
import Observation
import PuggleDBKit

/// How results are shown: as a table, a tree, or JSON.
enum ResultView: String, CaseIterable, Identifiable {
    case tree, table, json

    var id: Self { self }

    var title: String {
        switch self {
        case .table: "Table"
        case .tree: "Tree"
        case .json: "JSON"
        }
    }

    var symbol: String {
        switch self {
        case .table: "tablecells"
        case .tree: "list.bullet.indent"
        case .json: "curlybraces"
        }
    }
}

/// Where dates are shown in: UTC, as the server keeps them, or this Mac's time zone.
enum DateDisplay: String, CaseIterable, Identifiable {
    case utc, local

    var id: Self { self }

    var title: String {
        switch self {
        case .utc: "UTC"
        case .local: "This Mac’s time zone"
        }
    }
}

/// PuggleDB's settings (PuggleDB ▸ Settings), kept in the app's defaults.
@Observable
final class AppSettings {
    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
        defaults.register(defaults: [
            Key.showsConnectionManagerAtLaunch: true,
            Key.defaultResultView: ResultView.tree.rawValue,
            Key.opensQueryBuilder: false,
            Key.pageSize: Pagination.defaultPageSize,
            Key.dateDisplay: DateDisplay.utc.rawValue,
            Key.runsQueryOnOpen: true,
            Key.confirmsDeletes: true,
            Key.queryTimeoutSeconds: 60,
            Key.queryCodeLanguage: QueryCodeLanguage.javascript.rawValue,
            Key.postgresQueryCodeLanguage: PGQueryCode.Language.python.rawValue,
        ])
        showsConnectionManagerAtLaunch = defaults.bool(forKey: Key.showsConnectionManagerAtLaunch)
        defaultResultView = ResultView(rawValue: defaults.string(forKey: Key.defaultResultView) ?? "") ?? .tree
        opensQueryBuilder = defaults.bool(forKey: Key.opensQueryBuilder)
        pageSize = defaults.integer(forKey: Key.pageSize)
        dateDisplay = DateDisplay(rawValue: defaults.string(forKey: Key.dateDisplay) ?? "") ?? .utc
        runsQueryOnOpen = defaults.bool(forKey: Key.runsQueryOnOpen)
        confirmsDeletes = defaults.bool(forKey: Key.confirmsDeletes)
        queryTimeoutSeconds = defaults.integer(forKey: Key.queryTimeoutSeconds)
        queryCodeLanguage = QueryCodeLanguage(rawValue: defaults.string(forKey: Key.queryCodeLanguage) ?? "") ?? .javascript
        postgresQueryCodeLanguage = PGQueryCode.Language(rawValue: defaults.string(forKey: Key.postgresQueryCodeLanguage) ?? "") ?? .python
        lastWindowKind = DatabaseKind(rawValue: defaults.string(forKey: Key.lastWindowKind) ?? "").flatMap { $0.isSupported ? $0 : nil } ?? .mongoDB
    }

    private enum Key {
        static let showsConnectionManagerAtLaunch = "ShowsConnectionManagerAtLaunch"
        static let defaultResultView = "DefaultResultView"
        static let opensQueryBuilder = "OpensQueryBuilder"
        static let pageSize = "PageSize"
        static let dateDisplay = "DateDisplay"
        static let runsQueryOnOpen = "RunsQueryOnOpen"
        static let confirmsDeletes = "ConfirmsDeletes"
        static let queryTimeoutSeconds = "QueryTimeoutSeconds"
        static let queryCodeLanguage = "QueryCodeLanguage"
        static let postgresQueryCodeLanguage = "PostgresQueryCodeLanguage"
        static let lastWindowKind = "LastWindowKind"
    }

    /// Opens the Connection Manager when PuggleDB opens.
    var showsConnectionManagerAtLaunch: Bool {
        didSet { defaults.set(showsConnectionManagerAtLaunch, forKey: Key.showsConnectionManagerAtLaunch) }
    }

    /// How a new collection tab shows its results.
    var defaultResultView: ResultView {
        didSet { defaults.set(defaultResultView.rawValue, forKey: Key.defaultResultView) }
    }

    /// New collection tabs open with the visual query builder showing.
    var opensQueryBuilder: Bool {
        didSet { defaults.set(opensQueryBuilder, forKey: Key.opensQueryBuilder) }
    }

    /// Documents per page in a new collection tab.
    var pageSize: Int {
        didSet { defaults.set(pageSize, forKey: Key.pageSize) }
    }

    var dateDisplay: DateDisplay {
        didSet { defaults.set(dateDisplay.rawValue, forKey: Key.dateDisplay) }
    }

    /// Opening a collection runs its query straight away.
    var runsQueryOnOpen: Bool {
        didSet { defaults.set(runsQueryOnOpen, forKey: Key.runsQueryOnOpen) }
    }

    /// Asks before deleting documents.
    var confirmsDeletes: Bool {
        didSet { defaults.set(confirmsDeletes, forKey: Key.confirmsDeletes) }
    }

    /// How long a query may run on the server before it gives up (`maxTimeMS`); 0 for no limit.
    var queryTimeoutSeconds: Int {
        didSet { defaults.set(queryTimeoutSeconds, forKey: Key.queryTimeoutSeconds) }
    }

    /// The language Query Code was last shown in.
    var queryCodeLanguage: QueryCodeLanguage {
        didSet { defaults.set(queryCodeLanguage.rawValue, forKey: Key.queryCodeLanguage) }
    }

    /// The language a PostgreSQL console's Query Code was last shown in.
    var postgresQueryCodeLanguage: PGQueryCode.Language {
        didSet { defaults.set(postgresQueryCodeLanguage.rawValue, forKey: Key.postgresQueryCodeLanguage) }
    }

    /// The kind of database whose window was in front last: PuggleDB opens with a window of that kind (MongoDB's the
    /// first time).
    var lastWindowKind: DatabaseKind {
        didSet { defaults.set(lastWindowKind.rawValue, forKey: Key.lastWindowKind) }
    }
}
