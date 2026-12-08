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

/// How Redis timestamps are written (a slow log entry's, a Pub/Sub message's, a stream entry's…), in the time zone
/// Settings ▸ Results ▸ Values chooses. Its formatters are kept, and may be used from any thread.
nonisolated enum RedisTimestampFormat: String, CaseIterable, Identifiable {
    /// The Mac's own way, as the Finder writes dates: "Nov 28, 2026 at 1:45:07 PM".
    case system
    /// "2026-11-28 13:45:07.123", sorting as text and showing milliseconds.
    case iso
    /// "13:45:07 28 Nov 2026", the time first.
    case timeFirst
    /// "28.11.2026 13:45:07".
    case dayFirst

    var id: Self { self }

    /// A date written this way, in a time zone.
    func string(from date: Date, timeZone: TimeZone) -> String {
        switch self {
        case .system:
            var style = Date.FormatStyle(date: .abbreviated, time: .standard)
            style.timeZone = timeZone
            return date.formatted(style)
        case .iso: return Self.formatter("yyyy-MM-dd HH:mm:ss.SSS", timeZone).string(from: date)
        case .timeFirst: return Self.formatter("HH:mm:ss d MMM yyyy", timeZone).string(from: date)
        case .dayFirst: return Self.formatter("dd.MM.yyyy HH:mm:ss", timeZone).string(from: date)
        }
    }

    /// A formatter for a format and time zone, made once (formatting with one is safe from any thread).
    private static func formatter(_ format: String, _ timeZone: TimeZone) -> DateFormatter {
        formatters.withLock { formatters in
            let key = format + "|" + timeZone.identifier
            if let formatter = formatters[key] { return formatter }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            formatter.timeZone = timeZone
            formatters[key] = formatter
            return formatter
        }
    }

    private static let formatters = RedisTimestampFormatters()
}

/// The timestamp formats' formatters, by format and time zone, behind a lock.
nonisolated private final class RedisTimestampFormatters: @unchecked Sendable {
    // Unchecked: `formatters` is only touched under `lock`.
    private let lock = NSLock()
    private var formatters: [String: DateFormatter] = [:]

    func withLock<T>(_ body: (inout [String: DateFormatter]) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&formatters)
    }
}

/// PuggleDB's settings (PuggleDB ▸ Settings), kept in the app's defaults.
@Observable
final class AppSettings {
    private let defaults: UserDefaults
    /// SQL Server's own settings (results, session options, Run All…), kept in the same defaults.
    let sqlServer: SQLServerSettings
    /// MySQL's own settings (for MySQL and Amazon Aurora MySQL connections), kept in the same defaults.
    let mySQL: MySQLSettings
    /// SQLite's own settings (results, Run All), kept in the same defaults.
    let sqlite: SQLiteAppSettings
    /// Snowflake's own settings (results, Run All), kept in the same defaults.
    let snowflake: SnowflakeAppSettings
    /// Amazon Redshift's own settings (results, Run All), kept in the same defaults.
    let redshift: RedshiftAppSettings
    /// Amazon DynamoDB's own settings (consistent reads, consumed capacity, Run All), kept in the same defaults.
    let dynamoDB: DynamoDBAppSettings

    init(defaults: UserDefaults) {
        self.defaults = defaults
        sqlServer = SQLServerSettings(defaults: defaults)
        mySQL = MySQLSettings(defaults: defaults)
        sqlite = SQLiteAppSettings(defaults: defaults)
        snowflake = SnowflakeAppSettings(defaults: defaults)
        redshift = RedshiftAppSettings(defaults: defaults)
        dynamoDB = DynamoDBAppSettings(defaults: defaults)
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
            Key.redisQueryCodeLanguage: RedisQueryCode.Language.python.rawValue,
            Key.redisKeysToScan: RedisKeyScanner.defaultKeysToScan,
            Key.redisWorkbenchBatchSize: RedisWorkbenchOptions.defaultBatchSize,
            Key.redisCommandTimeoutSeconds: Int(RedisWorkbenchOptions.defaultTimeout.components.seconds),
            Key.redisTimestampFormat: RedisTimestampFormat.system.rawValue,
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
        redisQueryCodeLanguage = RedisQueryCode.Language(rawValue: defaults.string(forKey: Key.redisQueryCodeLanguage) ?? "") ?? .python
        redisKeysToScan = max(defaults.integer(forKey: Key.redisKeysToScan), RedisKeyScanner.minimumKeysToScan)
        redisWorkbenchBatchSize = max(defaults.integer(forKey: Key.redisWorkbenchBatchSize), 1)
        redisCommandTimeoutSeconds = max(defaults.integer(forKey: Key.redisCommandTimeoutSeconds), 0)
        redisTimestampFormat = RedisTimestampFormat(rawValue: defaults.string(forKey: Key.redisTimestampFormat) ?? "") ?? .system
        // A kind of window some supported kind opens in (a MySQL window for MySQL and Amazon Aurora MySQL alike).
        lastWindowKind = DatabaseKind(rawValue: defaults.string(forKey: Key.lastWindowKind) ?? "").flatMap { kind in
            DatabaseKind.allCases.contains { $0.isSupported && $0.windowKind == kind } ? kind : nil
        } ?? .mongoDB
        redisValueFormat = RedisValueFormat(rawValue: defaults.string(forKey: Key.redisValueFormat) ?? "") ?? .unicode
        redisBrowserMemory = defaults.data(forKey: Key.redisBrowserMemory) ?? Data()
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
        static let redisQueryCodeLanguage = "RedisQueryCodeLanguage"
        static let redisKeysToScan = "RedisKeysToScan"
        static let redisWorkbenchBatchSize = "RedisWorkbenchBatchSize"
        static let redisCommandTimeoutSeconds = "RedisCommandTimeoutSeconds"
        static let redisTimestampFormat = "RedisTimestampFormat"
        static let lastWindowKind = "LastWindowKind"
        static let redisValueFormat = "RedisValueFormat"
        static let redisBrowserMemory = "RedisBrowserMemory"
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

    /// Asks before deleting documents, and Redis keys on connections whose environment isn't set (production ones
    /// always ask, development ones never do: `RedisWindowController.confirm`).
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

    /// The language a Redis Workbench's Query Code was last shown in.
    var redisQueryCodeLanguage: RedisQueryCode.Language {
        didSet { defaults.set(redisQueryCodeLanguage.rawValue, forKey: Key.redisQueryCodeLanguage) }
    }

    // MARK: Redis

    /// How many keys a page of the Redis Browser's key list looks at before it stops without finding enough (a filter
    /// that matches few keys), offering Scan More: at least 500, 10,000 unless changed. Pass it to
    /// `RedisKeyScanner(session:database:keysToScan:)`.
    var redisKeysToScan: Int {
        didSet {
            if redisKeysToScan < RedisKeyScanner.minimumKeysToScan { redisKeysToScan = RedisKeyScanner.minimumKeysToScan }
            defaults.set(redisKeysToScan, forKey: Key.redisKeysToScan)
        }
    }

    /// Commands the Workbench sends together in one pipeline: 1 sends them one at a time.
    var redisWorkbenchBatchSize: Int {
        didSet {
            if redisWorkbenchBatchSize < 1 { redisWorkbenchBatchSize = 1 }
            defaults.set(redisWorkbenchBatchSize, forKey: Key.redisWorkbenchBatchSize)
        }
    }

    /// How long the Workbench waits for a command's reply before it gives up and closes its connection; 0 waits as long
    /// as it takes.
    var redisCommandTimeoutSeconds: Int {
        didSet {
            if redisCommandTimeoutSeconds < 0 { redisCommandTimeoutSeconds = 0 }
            defaults.set(redisCommandTimeoutSeconds, forKey: Key.redisCommandTimeoutSeconds)
        }
    }

    /// How Redis timestamps are written; see `redisTimestamp(_:)`.
    var redisTimestampFormat: RedisTimestampFormat {
        didSet { defaults.set(redisTimestampFormat.rawValue, forKey: Key.redisTimestampFormat) }
    }

    /// The Workbench's options as the settings make them: the pipeline's size and the reply timeout (a script's own
    /// parameters line can change them, `RedisWorkbenchOptions.applying`).
    var redisWorkbenchOptions: RedisWorkbenchOptions {
        RedisWorkbenchOptions(batchSize: redisWorkbenchBatchSize, timeout: redisCommandTimeoutSeconds == 0 ? nil : .seconds(redisCommandTimeoutSeconds))
    }

    /// A Redis timestamp as the settings write it: in the chosen format, in UTC or this Mac's time zone (`dateDisplay`).
    func redisTimestamp(_ date: Date) -> String {
        redisTimestampFormat.string(from: date, timeZone: dateDisplay == .utc ? TimeZone(identifier: "UTC") ?? .current : .current)
    }

    /// The kind of database whose window was in front last: PuggleDB opens with a window of that kind (MongoDB's the
    /// first time).
    var lastWindowKind: DatabaseKind {
        didSet { defaults.set(lastWindowKind.rawValue, forKey: Key.lastWindowKind) }
    }

    /// The format Redis values were last shown in (Value ▸ Format): each Redis window has its own choice, and a new
    /// one starts with this.
    var redisValueFormat: RedisValueFormat {
        didSet { defaults.set(redisValueFormat.rawValue, forKey: Key.redisValueFormat) }
    }

    /// What the Redis Browser remembers about each connection's logical databases (a list or a tree, the open folders,
    /// recent patterns), as `RedisBrowserMemory` writes it.
    var redisBrowserMemory: Data {
        didSet { defaults.set(redisBrowserMemory, forKey: Key.redisBrowserMemory) }
    }
}
