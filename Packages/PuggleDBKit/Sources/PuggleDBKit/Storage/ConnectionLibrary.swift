import Foundation

/// The kinds of database PuggleDB connects to, or will. Every saved connection is one of them, chosen when it's made;
/// the raw values are what saved connections store.
public enum DatabaseKind: String, Hashable, Sendable, Codable, CaseIterable {
    case mongoDB = "mongodb"
    case mySQL = "mysql"
    case postgreSQL = "postgresql"
    case sqlite
    case sqlServer = "sqlserver"
    case azureSQL = "azuresql"
    case auroraMySQL = "auroramysql"
    case redis
    case mariaDB = "mariadb"
    case snowflake
    case redshift
    case dynamoDB = "dynamodb"

    /// The database's own name.
    public var displayName: String {
        switch self {
        case .mongoDB: "MongoDB"
        case .mySQL: "MySQL"
        case .postgreSQL: "PostgreSQL"
        case .sqlite: "SQLite"
        case .sqlServer: "Microsoft SQL Server"
        case .azureSQL: "Azure SQL Database"
        case .auroraMySQL: "Amazon Aurora MySQL"
        case .redis: "Redis"
        case .mariaDB: "MariaDB"
        case .snowflake: "Snowflake"
        case .redshift: "Amazon Redshift"
        case .dynamoDB: "Amazon DynamoDB"
        }
    }

    /// Whether PuggleDB connects to it yet. The rest are offered as coming soon, and can't be chosen.
    public var isSupported: Bool {
        switch self {
        case .mongoDB, .mySQL, .postgreSQL, .redis, .sqlServer, .azureSQL, .auroraMySQL, .mariaDB, .sqlite, .snowflake, .redshift, .dynamoDB: true
        }
    }

    /// The kind of window its connections open in: Azure SQL Database’s open in SQL Server windows, and Amazon Aurora
    /// MySQL’s and MariaDB’s in MySQL windows.
    public var windowKind: DatabaseKind {
        switch self {
        case .azureSQL: .sqlServer
        case .auroraMySQL, .mariaDB: .mySQL
        case .mongoDB, .mySQL, .postgreSQL, .sqlite, .sqlServer, .redis, .snowflake, .redshift, .dynamoDB: self
        }
    }

    /// Every kind in the order a new connection offers them: MongoDB first (Return chooses it), then the other ones
    /// PuggleDB supports, then the ones still to come, each in alphabetical order of their names.
    public static var offered: [DatabaseKind] {
        allCases.sorted { first, second in
            if first.isSupported != second.isSupported { return first.isSupported }
            if (first == .mongoDB) != (second == .mongoDB) { return first == .mongoDB }
            return first.displayName.localizedStandardCompare(second.displayName) == .orderedAscending
        }
    }
}

/// A folder in the Connection Manager. Folders can hold folders.
public struct ConnectionFolder: Hashable, Sendable, Codable, Identifiable {
    public var id: UUID
    public var name: String
    /// The folder it's in, or nil at the top level.
    public var parentID: UUID?

    public init(id: UUID = UUID(), name: String, parentID: UUID? = nil) {
        self.id = id
        self.name = name
        self.parentID = parentID
    }
}

/// One saved connection: what kind of database it's for, its settings, and the folder it's in.
public struct SavedConnection: Hashable, Sendable, Identifiable {
    /// A connection's settings, by the kind of database.
    public enum Settings: Hashable, Sendable {
        case mongoDB(ConnectionProfile)
        case postgreSQL(PostgresProfile)
        case redis(RedisProfile)
        /// A SQL Server or Azure SQL Database connection: the profile’s `kind` says which.
        case sqlServer(SQLServerProfile)
        /// An Amazon Aurora MySQL, MariaDB or MySQL connection: the profile’s `kind` says which.
        case mySQL(MySQLProfile)
        /// A SQLite database file.
        case sqlite(SQLiteProfile)
        /// A Snowflake account.
        case snowflake(SnowflakeProfile)
        /// An Amazon Redshift provisioned cluster or Serverless workgroup.
        case redshift(RedshiftProfile)
        /// Amazon DynamoDB in an AWS region, DynamoDB local, a custom endpoint, or a DAX cluster.
        case dynamoDB(DynamoDBProfile)
    }

    public var settings: Settings
    public var folderID: UUID?
    /// Labels the person gave it ("env: production"), for finding it in the Connection Manager.
    public var tags: [ConnectionTag] = []

    public init(mongoDB: ConnectionProfile, folderID: UUID? = nil) {
        settings = .mongoDB(mongoDB)
        self.folderID = folderID
    }

    public init(postgreSQL: PostgresProfile, folderID: UUID? = nil) {
        settings = .postgreSQL(postgreSQL)
        self.folderID = folderID
    }

    public init(redis: RedisProfile, folderID: UUID? = nil) {
        settings = .redis(redis)
        self.folderID = folderID
    }

    public init(sqlServer: SQLServerProfile, folderID: UUID? = nil) {
        settings = .sqlServer(sqlServer)
        self.folderID = folderID
    }

    public init(mySQL: MySQLProfile, folderID: UUID? = nil) {
        settings = .mySQL(mySQL)
        self.folderID = folderID
    }

    public init(sqlite: SQLiteProfile, folderID: UUID? = nil) {
        settings = .sqlite(sqlite)
        self.folderID = folderID
    }

    public init(snowflake: SnowflakeProfile, folderID: UUID? = nil) {
        settings = .snowflake(snowflake)
        self.folderID = folderID
    }

    public init(redshift: RedshiftProfile, folderID: UUID? = nil) {
        settings = .redshift(redshift)
        self.folderID = folderID
    }

    public init(dynamoDB: DynamoDBProfile, folderID: UUID? = nil) {
        settings = .dynamoDB(dynamoDB)
        self.folderID = folderID
    }

    public var kind: DatabaseKind {
        switch settings {
        case .mongoDB: .mongoDB
        case .postgreSQL: .postgreSQL
        case .redis: .redis
        case .sqlServer(let profile): profile.kind
        case .mySQL(let profile): profile.kind
        case .sqlite: .sqlite
        case .snowflake: .snowflake
        case .redshift: .redshift
        case .dynamoDB: .dynamoDB
        }
    }

    /// The MongoDB settings, nil for another kind. Setting them makes this a MongoDB connection.
    public var mongoDB: ConnectionProfile? {
        get { if case .mongoDB(let profile) = settings { profile } else { nil } }
        set { if let newValue { settings = .mongoDB(newValue) } }
    }

    /// The PostgreSQL settings, nil for another kind. Setting them makes this a PostgreSQL connection.
    public var postgreSQL: PostgresProfile? {
        get { if case .postgreSQL(let profile) = settings { profile } else { nil } }
        set { if let newValue { settings = .postgreSQL(newValue) } }
    }

    /// The Redis settings, nil for another kind. Setting them makes this a Redis connection.
    public var redis: RedisProfile? {
        get { if case .redis(let profile) = settings { profile } else { nil } }
        set { if let newValue { settings = .redis(newValue) } }
    }

    /// The SQL Server or Azure SQL Database settings, nil for another kind. Setting them makes this a SQL Server
    /// connection.
    public var sqlServer: SQLServerProfile? {
        get { if case .sqlServer(let profile) = settings { profile } else { nil } }
        set { if let newValue { settings = .sqlServer(newValue) } }
    }

    /// The Amazon Aurora MySQL or MySQL settings, nil for another kind. Setting them makes this a MySQL connection.
    public var mySQL: MySQLProfile? {
        get { if case .mySQL(let profile) = settings { profile } else { nil } }
        set { if let newValue { settings = .mySQL(newValue) } }
    }

    /// The SQLite settings, nil for another kind. Setting them makes this a SQLite connection.
    public var sqlite: SQLiteProfile? {
        get { if case .sqlite(let profile) = settings { profile } else { nil } }
        set { if let newValue { settings = .sqlite(newValue) } }
    }

    /// The Snowflake settings, nil for another kind. Setting them makes this a Snowflake connection.
    public var snowflake: SnowflakeProfile? {
        get { if case .snowflake(let profile) = settings { profile } else { nil } }
        set { if let newValue { settings = .snowflake(newValue) } }
    }

    /// The Amazon Redshift settings, nil for another kind. Setting them makes this a Redshift connection.
    public var redshift: RedshiftProfile? {
        get { if case .redshift(let profile) = settings { profile } else { nil } }
        set { if let newValue { settings = .redshift(newValue) } }
    }

    /// The Amazon DynamoDB settings, nil for another kind. Setting them makes this a DynamoDB connection.
    public var dynamoDB: DynamoDBProfile? {
        get { if case .dynamoDB(let profile) = settings { profile } else { nil } }
        set { if let newValue { settings = .dynamoDB(newValue) } }
    }

    public var id: ConnectionProfile.ID {
        switch settings {
        case .mongoDB(let profile): profile.id
        case .postgreSQL(let profile): profile.id
        case .redis(let profile): profile.id
        case .sqlServer(let profile): profile.id
        case .mySQL(let profile): profile.id
        case .sqlite(let profile): profile.id
        case .snowflake(let profile): profile.id
        case .redshift(let profile): profile.id
        case .dynamoDB(let profile): profile.id
        }
    }

    /// The name the person gave it (may be empty).
    public var name: String {
        switch settings {
        case .mongoDB(let profile): profile.name
        case .postgreSQL(let profile): profile.name
        case .redis(let profile): profile.name
        case .sqlServer(let profile): profile.name
        case .mySQL(let profile): profile.name
        case .sqlite(let profile): profile.name
        case .snowflake(let profile): profile.name
        case .redshift(let profile): profile.name
        case .dynamoDB(let profile): profile.name
        }
    }

    /// The name, or one made from the server when it has none.
    public var displayName: String {
        guard name.isEmpty else { return name }
        switch settings {
        case .mongoDB(let profile): return profile.endpoint.suggestedConnectionName
        case .postgreSQL(let profile): return profile.suggestedName
        case .redis(let profile): return profile.suggestedName
        case .sqlServer(let profile): return profile.suggestedName
        case .mySQL(let profile): return profile.suggestedName
        case .sqlite(let profile): return profile.suggestedName
        case .snowflake(let profile): return profile.suggestedName
        case .redshift(let profile): return profile.suggestedName
        case .dynamoDB(let profile): return profile.suggestedName
        }
    }

    /// The servers, for lists: "cluster0.example.net", "db.example.com:5432"; for SQLite, the file's folder
    /// ("~/Documents/Data"); for Amazon Redshift without a host, the cluster or workgroup in its region
    /// ("examplecluster in us-west-2").
    public var serverDescription: String {
        switch settings {
        case .mongoDB(let profile): profile.endpoint.allHostsDescription
        case .postgreSQL(let profile): profile.serverDescription
        case .redis(let profile): profile.serverDescription
        case .sqlServer(let profile): profile.serverDescription
        case .mySQL(let profile): profile.serverDescription
        case .sqlite(let profile): profile.serverDescription
        case .snowflake(let profile): profile.serverDescription
        case .redshift(let profile): profile.listedServer
        case .dynamoDB(let profile): profile.serverDescription
        }
    }

    public var color: ConnectionColor {
        get {
            switch settings {
            case .mongoDB(let profile): profile.color
            case .postgreSQL(let profile): profile.color
            case .redis(let profile): profile.color
            case .sqlServer(let profile): profile.color
            case .mySQL(let profile): profile.color
            case .sqlite(let profile): profile.color
            case .snowflake(let profile): profile.color
            case .redshift(let profile): profile.color
            case .dynamoDB(let profile): profile.color
            }
        }
        set {
            switch settings {
            case .mongoDB(var profile):
                profile.color = newValue
                settings = .mongoDB(profile)
            case .postgreSQL(var profile):
                profile.color = newValue
                settings = .postgreSQL(profile)
            case .redis(var profile):
                profile.color = newValue
                settings = .redis(profile)
            case .sqlServer(var profile):
                profile.color = newValue
                settings = .sqlServer(profile)
            case .mySQL(var profile):
                profile.color = newValue
                settings = .mySQL(profile)
            case .sqlite(var profile):
                profile.color = newValue
                settings = .sqlite(profile)
            case .snowflake(var profile):
                profile.color = newValue
                settings = .snowflake(profile)
            case .redshift(var profile):
                profile.color = newValue
                settings = .redshift(profile)
            case .dynamoDB(var profile):
                profile.color = newValue
                settings = .dynamoDB(profile)
            }
        }
    }

    public var isReadOnly: Bool {
        switch settings {
        case .mongoDB(let profile): profile.isReadOnly
        case .postgreSQL(let profile): profile.isReadOnly
        case .redis(let profile): profile.isReadOnly
        case .sqlServer(let profile): profile.isReadOnly
        case .mySQL(let profile): profile.isReadOnly
        case .sqlite(let profile): profile.opensReadOnly
        case .snowflake(let profile): profile.isReadOnly
        case .redshift(let profile): profile.isReadOnly
        case .dynamoDB(let profile): profile.isReadOnly
        }
    }

    public var lastConnectedAt: Date? {
        get {
            switch settings {
            case .mongoDB(let profile): profile.lastConnectedAt
            case .postgreSQL(let profile): profile.lastConnectedAt
            case .redis(let profile): profile.lastConnectedAt
            case .sqlServer(let profile): profile.lastConnectedAt
            case .mySQL(let profile): profile.lastConnectedAt
            case .sqlite(let profile): profile.lastConnectedAt
            case .snowflake(let profile): profile.lastConnectedAt
            case .redshift(let profile): profile.lastConnectedAt
            case .dynamoDB(let profile): profile.lastConnectedAt
            }
        }
        set {
            switch settings {
            case .mongoDB(var profile):
                profile.lastConnectedAt = newValue
                settings = .mongoDB(profile)
            case .postgreSQL(var profile):
                profile.lastConnectedAt = newValue
                settings = .postgreSQL(profile)
            case .redis(var profile):
                profile.lastConnectedAt = newValue
                settings = .redis(profile)
            case .sqlServer(var profile):
                profile.lastConnectedAt = newValue
                settings = .sqlServer(profile)
            case .mySQL(var profile):
                profile.lastConnectedAt = newValue
                settings = .mySQL(profile)
            case .sqlite(var profile):
                profile.lastConnectedAt = newValue
                settings = .sqlite(profile)
            case .snowflake(var profile):
                profile.lastConnectedAt = newValue
                settings = .snowflake(profile)
            case .redshift(var profile):
                profile.lastConnectedAt = newValue
                settings = .redshift(profile)
            case .dynamoDB(var profile):
                profile.lastConnectedAt = newValue
                settings = .dynamoDB(profile)
            }
        }
    }

    /// A copy under a new ID, named "… copy", never connected, in the same folder.
    public func duplicate(id: ConnectionProfile.ID) -> SavedConnection {
        var copy = self
        switch settings {
        case .mongoDB(let profile): copy.settings = .mongoDB(profile.duplicate(id: id))
        case .postgreSQL(let profile): copy.settings = .postgreSQL(profile.duplicate(id: id))
        case .redis(let profile): copy.settings = .redis(profile.duplicate(id: id))
        case .sqlServer(let profile): copy.settings = .sqlServer(profile.duplicate(id: id))
        case .mySQL(let profile): copy.settings = .mySQL(profile.duplicate(id: id))
        case .sqlite(let profile): copy.settings = .sqlite(profile.duplicate(id: id))
        case .snowflake(let profile): copy.settings = .snowflake(profile.duplicate(id: id))
        case .redshift(let profile): copy.settings = .redshift(profile.duplicate(id: id))
        case .dynamoDB(let profile): copy.settings = .dynamoDB(profile.duplicate(id: id))
        }
        return copy
    }
}

/// A label on a saved connection: a key and a value ("env": "production"), both in lower case. A connection has at
/// most one tag with each key.
public struct ConnectionTag: Hashable, Sendable, Codable, Comparable, CustomStringConvertible {
    /// At most 64 characters.
    public static let maxKeyLength = 64
    /// At most 128 characters.
    public static let maxValueLength = 128

    public var key: String
    public var value: String

    /// A tag with its key and value trimmed and lower-cased, and cut to the longest allowed.
    public init(key: String, value: String) {
        self.key = String(key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().prefix(Self.maxKeyLength))
        self.value = String(value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().prefix(Self.maxValueLength))
    }

    /// "env: production".
    public var description: String { key + ": " + value }

    public static func < (lhs: ConnectionTag, rhs: ConnectionTag) -> Bool {
        (lhs.key, lhs.value) < (rhs.key, rhs.value)
    }
}

/// Everything the Connection Manager lists: the saved connections and their folders, in the order the person
/// arranged them.
public struct ConnectionLibrary: Hashable, Sendable {
    public var folders: [ConnectionFolder]
    public var connections: [SavedConnection]

    public init(folders: [ConnectionFolder] = [], connections: [SavedConnection] = []) {
        self.folders = folders
        self.connections = connections
    }

    public subscript(id: ConnectionProfile.ID) -> SavedConnection? {
        connections.first { $0.id == id }
    }

    /// Adds a connection, or replaces the one with the same ID where it is.
    public mutating func save(_ connection: SavedConnection) {
        if let index = connections.firstIndex(where: { $0.id == connection.id }) {
            connections[index] = connection
        } else {
            connections.append(connection)
        }
    }

    public mutating func remove(_ id: ConnectionProfile.ID) {
        connections.removeAll { $0.id == id }
    }

    /// Removes a folder, moving what was in it (connections and folders) up to the folder that held it.
    public mutating func removeFolder(_ id: UUID) {
        guard let folder = folders.first(where: { $0.id == id }) else { return }
        for index in connections.indices where connections[index].folderID == id {
            connections[index].folderID = folder.parentID
        }
        for index in folders.indices where folders[index].parentID == id {
            folders[index].parentID = folder.parentID
        }
        folders.removeAll { $0.id == id }
    }

    /// The folders and connections directly inside a folder (nil: the top level), folders first, each in name order.
    public func contents(of folderID: UUID?) -> (folders: [ConnectionFolder], connections: [SavedConnection]) {
        let order: (String, String) -> Bool = { $0.localizedStandardCompare($1) == .orderedAscending }
        return (folders.filter { $0.parentID == folderID }.sorted { order($0.name, $1.name) },
                connections.filter { $0.folderID == folderID }.sorted { order($0.name, $1.name) })
    }

    /// Whether `folderID` is `ancestor` or inside it, so a folder is never moved into itself.
    public func folder(_ folderID: UUID?, isInside ancestor: UUID) -> Bool {
        var current = folderID
        var seen: Set<UUID> = []
        while let id = current, seen.insert(id).inserted {
            if id == ancestor { return true }
            current = folders.first { $0.id == id }?.parentID
        }
        return false
    }

    /// A name for a new connection that no other connection has: "New Connection", "New Connection 2", …
    public func unusedName(_ base: String) -> String {
        let names = Set(connections.map(\.name))
        guard names.contains(base) else { return base }
        var number = 2
        while names.contains("\(base) \(number)") { number += 1 }
        return "\(base) \(number)"
    }
}

// MARK: Storage

/// Reads and writes the library as JSON (Application Support/PuggleDB/Connections.json, in the app's container).
///
/// Writes are atomic and keep the previous file as `Connections.backup.json`. A file written by a newer version of
/// PuggleDB, or one that can't be read, is never overwritten: it's moved aside (`Connections.unreadable-<date>.json`)
/// and the problem is reported, so nothing the person saved is lost. Connections of a kind this version doesn't know
/// are kept as they are and written back untouched.
public final class ConnectionLibraryStore: @unchecked Sendable {
    // Unchecked: every access to `preserved` happens under `lock`.
    public static let currentSchemaVersion = 1

    public struct LoadResult: Sendable {
        public var library: ConnectionLibrary
        /// Set when the file couldn't be read and was moved aside: what went wrong, and where the file is now.
        public var problem: String?
    }

    public let fileURL: URL
    private let lock = NSLock()
    /// Entries this version can't read (a newer kind of connection), written back as they were.
    private var preserved: [JSONValue] = []

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// The default place: Application Support/PuggleDB/Connections.json.
    public static func defaultFileURL() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("PuggleDB", isDirectory: true).appendingPathComponent("Connections.json")
    }

    public func load() -> LoadResult {
        guard let data = try? Data(contentsOf: fileURL) else {
            return LoadResult(library: ConnectionLibrary())
        }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let file = try decoder.decode(LibraryFile.self, from: data)
            guard file.schemaVersion <= Self.currentSchemaVersion else {
                return LoadResult(library: ConnectionLibrary(), problem: moveAside(
                    "Your connections were saved by a newer version of PuggleDB."))
            }
            var connections: [SavedConnection] = []
            var preserved: [JSONValue] = []
            for entry in file.connections {
                if let connection = entry.connection { connections.append(connection) } else { preserved.append(entry.raw) }
            }
            lock.withLock { self.preserved = preserved }
            return LoadResult(library: ConnectionLibrary(folders: file.folders, connections: connections))
        } catch {
            return LoadResult(library: ConnectionLibrary(), problem: moveAside("Your saved connections couldn’t be read."))
        }
    }

    public func save(_ library: ConnectionLibrary) throws {
        let preserved = lock.withLock { self.preserved }
        let entries = library.connections.map { LibraryEntry(connection: $0) } + preserved.map { LibraryEntry(raw: $0) }
        let file = LibraryFile(schemaVersion: Self.currentSchemaVersion, folders: library.folders, connections: entries)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(file)
        let manager = FileManager.default
        try manager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if manager.fileExists(atPath: fileURL.path) {
            let backup = fileURL.deletingLastPathComponent().appendingPathComponent("Connections.backup.json")
            try? manager.removeItem(at: backup)
            try? manager.copyItem(at: fileURL, to: backup)
        }
        try data.write(to: fileURL, options: .atomic)
    }

    /// Moves an unreadable file aside and says so.
    private func moveAside(_ reason: String) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let aside = fileURL.deletingLastPathComponent()
            .appendingPathComponent("Connections.unreadable-\(formatter.string(from: Date())).json")
        do {
            try FileManager.default.moveItem(at: fileURL, to: aside)
            return "\(reason) The file was kept as “\(aside.lastPathComponent)” in PuggleDB’s folder, and PuggleDB starts with no saved connections."
        } catch {
            return "\(reason) PuggleDB starts with no saved connections and won’t change the file."
        }
    }
}

private struct LibraryFile: Codable {
    var schemaVersion: Int
    var folders: [ConnectionFolder]
    var connections: [LibraryEntry]
}

/// One connection in the file: `{ "kind": "mongodb", "folder": "…", "tags": […], "mongodb": { … } }`, or the same
/// with `"postgresql"` or `"redis"`. SQL Server and Azure SQL Database connections both keep their settings under
/// `"sqlserver"`, with the entry’s kind saying which (`"sqlserver"` or `"azuresql"`), and Amazon Aurora MySQL and MySQL
/// connections theirs under `"mysql"` (`"auroramysql"` or `"mysql"`). SQLite connections keep theirs under `"sqlite"`,
/// Snowflake connections theirs under `"snowflake"`, Amazon Redshift connections theirs under `"redshift"`, and Amazon
/// DynamoDB connections theirs under `"dynamodb"`.
/// Entries this version can’t read keep their JSON.
private struct LibraryEntry: Codable {
    var connection: SavedConnection?
    var raw: JSONValue

    init(connection: SavedConnection) {
        self.connection = connection
        raw = .null
    }

    init(raw: JSONValue) {
        connection = nil
        self.raw = raw
    }

    private enum CodingKeys: String, CodingKey {
        case kind, folder, tags, mongodb, postgresql, redis, sqlserver, mysql, sqlite, snowflake, redshift, dynamodb
    }

    init(from decoder: any Decoder) throws {
        raw = try JSONValue(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decodeIfPresent(String.self, forKey: .kind)
        let folder = try? container.decodeIfPresent(UUID.self, forKey: .folder)
        switch kind {
        case DatabaseKind.mongoDB.rawValue?:
            connection = (try? container.decode(ConnectionProfile.self, forKey: .mongodb)).map { SavedConnection(mongoDB: $0, folderID: folder) }
        case DatabaseKind.postgreSQL.rawValue?:
            connection = (try? container.decode(PostgresProfile.self, forKey: .postgresql)).map { SavedConnection(postgreSQL: $0, folderID: folder) }
        case DatabaseKind.redis.rawValue?:
            connection = (try? container.decode(RedisProfile.self, forKey: .redis)).map { SavedConnection(redis: $0, folderID: folder) }
        case DatabaseKind.sqlServer.rawValue?, DatabaseKind.azureSQL.rawValue?:
            connection = (try? container.decode(SQLServerProfile.self, forKey: .sqlserver)).map { profile in
                var profile = profile
                profile.kind = kind == DatabaseKind.azureSQL.rawValue ? .azureSQL : .sqlServer
                return SavedConnection(sqlServer: profile, folderID: folder)
            }
        case DatabaseKind.mySQL.rawValue?, DatabaseKind.auroraMySQL.rawValue?, DatabaseKind.mariaDB.rawValue?:
            connection = (try? container.decode(MySQLProfile.self, forKey: .mysql)).map { profile in
                var profile = profile
                profile.kind = kind == DatabaseKind.auroraMySQL.rawValue ? .auroraMySQL : kind == DatabaseKind.mariaDB.rawValue ? .mariaDB : .mySQL
                if profile.kind == .auroraMySQL, profile.aws == nil {
                    profile.aws = MySQLAWSSettings(region: RDSAuthToken.region(fromHost: profile.host) ?? MySQLAWSSettings.defaultRegion)
                }
                return SavedConnection(mySQL: profile, folderID: folder)
            }
        case DatabaseKind.sqlite.rawValue?:
            connection = (try? container.decode(SQLiteProfile.self, forKey: .sqlite)).map { SavedConnection(sqlite: $0, folderID: folder) }
        case DatabaseKind.snowflake.rawValue?:
            connection = (try? container.decode(SnowflakeProfile.self, forKey: .snowflake)).map { SavedConnection(snowflake: $0, folderID: folder) }
        case DatabaseKind.redshift.rawValue?:
            connection = (try? container.decode(RedshiftProfile.self, forKey: .redshift)).map { SavedConnection(redshift: $0, folderID: folder) }
        case DatabaseKind.dynamoDB.rawValue?:
            connection = (try? container.decode(DynamoDBProfile.self, forKey: .dynamodb)).map { SavedConnection(dynamoDB: $0, folderID: folder) }
        default:
            connection = nil
        }
        if connection != nil, let tags = try? container.decodeIfPresent([ConnectionTag].self, forKey: .tags) {
            connection?.tags = tags
        }
    }

    func encode(to encoder: any Encoder) throws {
        guard let connection else { return try raw.encode(to: encoder) }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(connection.kind.rawValue, forKey: .kind)
        try container.encodeIfPresent(connection.folderID, forKey: .folder)
        if !connection.tags.isEmpty { try container.encode(connection.tags, forKey: .tags) }
        switch connection.settings {
        case .mongoDB(let profile): try container.encode(profile, forKey: .mongodb)
        case .postgreSQL(let profile): try container.encode(profile, forKey: .postgresql)
        case .redis(let profile): try container.encode(profile, forKey: .redis)
        case .sqlServer(let profile): try container.encode(profile, forKey: .sqlserver)
        case .mySQL(let profile): try container.encode(profile, forKey: .mysql)
        case .sqlite(let profile): try container.encode(profile, forKey: .sqlite)
        case .snowflake(let profile): try container.encode(profile, forKey: .snowflake)
        case .redshift(let profile): try container.encode(profile, forKey: .redshift)
        case .dynamoDB(let profile): try container.encode(profile, forKey: .dynamodb)
        }
    }
}

/// Any JSON value, kept exactly, for entries this version can't read.
enum JSONValue: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: JSONValue].self))
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}
