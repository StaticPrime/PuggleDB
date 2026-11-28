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
        }
    }

    /// Whether PuggleDB connects to it yet. The rest are offered as coming soon, and can't be chosen.
    public var isSupported: Bool {
        self == .mongoDB
    }

    /// Every kind in the order a new connection offers them: the ones PuggleDB supports, then the ones still to come,
    /// each in alphabetical order of their names.
    public static var offered: [DatabaseKind] {
        allCases.sorted { first, second in
            if first.isSupported != second.isSupported { return first.isSupported }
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
    public var kind: DatabaseKind
    /// The settings of a MongoDB connection.
    public var mongoDB: ConnectionProfile
    public var folderID: UUID?

    public init(mongoDB: ConnectionProfile, folderID: UUID? = nil) {
        kind = .mongoDB
        self.mongoDB = mongoDB
        self.folderID = folderID
    }

    public var id: ConnectionProfile.ID { mongoDB.id }
    public var name: String { mongoDB.name }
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

/// One connection in the file: `{ "kind": "mongodb", "folder": "…", "mongodb": { … } }`. Entries this version can't
/// read keep their JSON.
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
        case kind, folder, mongodb
    }

    init(from decoder: any Decoder) throws {
        raw = try JSONValue(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decodeIfPresent(String.self, forKey: .kind)
        guard kind == DatabaseKind.mongoDB.rawValue, let profile = try? container.decode(ConnectionProfile.self, forKey: .mongodb) else {
            connection = nil
            return
        }
        connection = SavedConnection(mongoDB: profile, folderID: try container.decodeIfPresent(UUID.self, forKey: .folder))
    }

    func encode(to encoder: any Encoder) throws {
        guard let connection else { return try raw.encode(to: encoder) }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(connection.kind.rawValue, forKey: .kind)
        try container.encodeIfPresent(connection.folderID, forKey: .folder)
        try container.encode(connection.mongoDB, forKey: .mongodb)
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
