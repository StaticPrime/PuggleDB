import Foundation

/// A saved SQLite database's settings: which file, how PuggleDB reaches it, and how its connections behave. The database
/// is a file on this Mac, so a profile has no secrets.
///
/// The app is sandboxed: a path alone gives no access. `fileBookmark` (app-scope, security-scoped) is what reaches the
/// file again after PuggleDB quits, wherever the file has moved; `path` is only for showing. A draft made from a
/// connection string or a typed path has no bookmark until the person picks the file in an open panel.
public struct SQLiteProfile: Hashable, Sendable, Codable, Identifiable {
    /// Connections of every kind share one kind of ID.
    public typealias ID = ConnectionProfile.ID

    /// How long a statement waits for another connection's lock unless the profile says otherwise: 5 seconds.
    public static let defaultBusyTimeoutMilliseconds = 5000

    public var id: ID
    public var name: String
    public var color: ConnectionColor
    /// The database file's app-scope security-scoped bookmark; nil in a draft until the person picks the file.
    public var fileBookmark: Data?
    /// The file's full path when it was last picked or opened, for showing ("~/Data/shop.sqlite" in lists).
    public var path: String
    /// An app-scope security-scoped bookmark of the file's folder, once the person gave PuggleDB the folder: SQLite's
    /// files beside the database (`-wal`, `-shm`, `-journal`) are reached through it when the file's own access doesn't
    /// reach them.
    public var folderBookmark: Data?
    /// PuggleDB changes nothing: the file opens read-only (SQLite's `mode=ro`) and editing is off.
    public var isReadOnly: Bool
    /// The file opens as immutable (SQLite's `immutable=1`): read-only, without locks or a look at its `-wal` file, for a
    /// file on read-only media or one nothing else changes.
    public var isImmutable: Bool
    /// Every connection enforces foreign keys (`PRAGMA foreign_keys = ON`); on unless the person turns it off.
    public var enforcesForeignKeys: Bool
    /// How long a statement waits for another app's lock on the file before it fails as busy, in milliseconds.
    public var busyTimeoutMilliseconds: Int
    /// Other database files attached to every connection, in order (`ATTACH DATABASE … AS schemaName`).
    public var attachments: [SQLiteAttachment]
    public var lastConnectedAt: Date?

    public init(id: ID = ID(UUID()), name: String = "", color: ConnectionColor = .blue, fileBookmark: Data? = nil, path: String = "",
                folderBookmark: Data? = nil, isReadOnly: Bool = false, isImmutable: Bool = false, enforcesForeignKeys: Bool = true,
                busyTimeoutMilliseconds: Int = SQLiteProfile.defaultBusyTimeoutMilliseconds, attachments: [SQLiteAttachment] = [],
                lastConnectedAt: Date? = nil) {
        self.id = id
        self.name = name
        self.color = color
        self.fileBookmark = fileBookmark
        self.path = path
        self.folderBookmark = folderBookmark
        self.isReadOnly = isReadOnly
        self.isImmutable = isImmutable
        self.enforcesForeignKeys = enforcesForeignKeys
        self.busyTimeoutMilliseconds = busyTimeoutMilliseconds
        self.attachments = attachments
        self.lastConnectedAt = lastConnectedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, color, fileBookmark, path, folderBookmark, isReadOnly, isImmutable, enforcesForeignKeys, busyTimeoutMilliseconds
        case attachments, lastConnectedAt
    }

    /// Fields missing from older files decode with their defaults, so a field added later never hides a connection.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = SQLiteProfile(id: try container.decode(ID.self, forKey: .id))
        id = defaults.id
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? defaults.name
        color = try container.decodeIfPresent(ConnectionColor.self, forKey: .color) ?? defaults.color
        fileBookmark = try container.decodeIfPresent(Data.self, forKey: .fileBookmark)
        path = try container.decodeIfPresent(String.self, forKey: .path) ?? defaults.path
        folderBookmark = try container.decodeIfPresent(Data.self, forKey: .folderBookmark)
        isReadOnly = try container.decodeIfPresent(Bool.self, forKey: .isReadOnly) ?? defaults.isReadOnly
        isImmutable = try container.decodeIfPresent(Bool.self, forKey: .isImmutable) ?? defaults.isImmutable
        enforcesForeignKeys = try container.decodeIfPresent(Bool.self, forKey: .enforcesForeignKeys) ?? defaults.enforcesForeignKeys
        busyTimeoutMilliseconds = try container.decodeIfPresent(Int.self, forKey: .busyTimeoutMilliseconds) ?? defaults.busyTimeoutMilliseconds
        attachments = try container.decodeIfPresent([SQLiteAttachment].self, forKey: .attachments) ?? defaults.attachments
        lastConnectedAt = try container.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
    }

    /// The file opens read-only: the profile says so, or the file is immutable.
    public var opensReadOnly: Bool { isReadOnly || isImmutable }

    /// The file's last known place, as a URL; nil without a path.
    public var fileURL: URL? { path.isEmpty ? nil : URL(fileURLWithPath: path) }

    /// The file's name: "shop.sqlite"; empty without a path.
    public var fileName: String { path.isEmpty ? "" : (path as NSString).lastPathComponent }

    /// The folder the file is in, with the home folder written as "~": "~/Documents/Data"; empty without a path.
    public var folderDescription: String {
        path.isEmpty ? "" : SQLiteProfile.abbreviatingHome((path as NSString).deletingLastPathComponent)
    }

    /// The folder, for lists where other kinds show their server.
    public var serverDescription: String { folderDescription }

    /// A name for a connection that has none: the file's name, or "SQLite" without a file.
    public var suggestedName: String { fileName.isEmpty ? DatabaseKind.sqlite.displayName : fileName }

    /// A copy with a new ID and " copy" added to the name, never connected: the same file, with the same access.
    public func duplicate(id: ID) -> SQLiteProfile {
        var copy = self
        copy.id = id
        copy.name = name.isEmpty ? "" : name + " copy"
        copy.lastConnectedAt = nil
        return copy
    }

    /// A path with the person's home folder written as "~" ("/Users/pug/Data" is "~/Data"). The real home folder, not
    /// the sandbox's container.
    public static func abbreviatingHome(_ path: String) -> String {
        let home = homeFolder
        guard !home.isEmpty, home != "/" else { return path }
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    /// The person's home folder, as the account database has it: in the sandbox `NSHomeDirectory()` is the container.
    static let homeFolder: String = {
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir {
            return String(cString: directory)
        }
        return NSHomeDirectory()
    }()
}

/// Another database file attached to every connection of a SQLite session under a name of its own
/// (`ATTACH DATABASE … AS schemaName`), so its objects read as `schemaName.table`.
public struct SQLiteAttachment: Hashable, Sendable, Codable {
    /// The name statements use for it: "archive". Never `main` or `temp`.
    public var schemaName: String
    /// The file's app-scope security-scoped bookmark; nil in a draft until the person picks the file.
    public var fileBookmark: Data?
    /// The file's full path when it was attached, for showing.
    public var path: String
    /// It's attached read-only (`mode=ro`).
    public var isReadOnly: Bool

    public init(schemaName: String, fileBookmark: Data? = nil, path: String = "", isReadOnly: Bool = false) {
        self.schemaName = schemaName
        self.fileBookmark = fileBookmark
        self.path = path
        self.isReadOnly = isReadOnly
    }

    private enum CodingKeys: String, CodingKey {
        case schemaName, fileBookmark, path, isReadOnly
    }

    /// Fields missing from older files decode with their defaults.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaName = try container.decode(String.self, forKey: .schemaName)
        fileBookmark = try container.decodeIfPresent(Data.self, forKey: .fileBookmark)
        path = try container.decodeIfPresent(String.self, forKey: .path) ?? ""
        isReadOnly = try container.decodeIfPresent(Bool.self, forKey: .isReadOnly) ?? false
    }
}
