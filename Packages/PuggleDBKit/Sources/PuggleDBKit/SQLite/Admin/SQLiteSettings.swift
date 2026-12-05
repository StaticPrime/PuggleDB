import Foundation

/// A database setting SQLite reads and changes with a PRAGMA.
///
/// Some are kept in the database file, so every connection sees them now and after the file is opened again
/// (`isStoredInFile`): WAL as the journal mode, auto_vacuum, page_size, user_version, application_id and the encoding.
/// The others last for the connection that sets them, until it closes: synchronous, foreign_keys, cache_size,
/// busy_timeout, secure_delete, temp_store, recursive_triggers, and journal modes other than WAL. PuggleDB sets
/// foreign_keys and the busy timeout on every connection it opens, from the connection's settings in PuggleDB.
public enum SQLiteSetting: String, Hashable, Sendable, Codable, CaseIterable, Identifiable {
    case journalMode = "journal_mode"
    case synchronous
    case foreignKeys = "foreign_keys"
    case autoVacuum = "auto_vacuum"
    case pageSize = "page_size"
    case cacheSize = "cache_size"
    case busyTimeout = "busy_timeout"
    case userVersion = "user_version"
    case applicationID = "application_id"
    case secureDelete = "secure_delete"
    case tempStore = "temp_store"
    case recursiveTriggers = "recursive_triggers"
    case encoding

    public var id: Self { self }

    /// The PRAGMA's name: "journal_mode".
    public var pragma: String { rawValue }

    public var displayName: String {
        switch self {
        case .journalMode: "Journal mode"
        case .synchronous: "Synchronous"
        case .foreignKeys: "Foreign keys"
        case .autoVacuum: "Auto vacuum"
        case .pageSize: "Page size"
        case .cacheSize: "Cache size"
        case .busyTimeout: "Busy timeout"
        case .userVersion: "User version"
        case .applicationID: "Application ID"
        case .secureDelete: "Secure delete"
        case .tempStore: "Temporary storage"
        case .recursiveTriggers: "Recursive triggers"
        case .encoding: "Encoding"
        }
    }

    /// Kept in the database file (WAL, for the journal mode), rather than lasting for the connection that sets it.
    public var isStoredInFile: Bool {
        switch self {
        case .journalMode, .autoVacuum, .pageSize, .userVersion, .applicationID, .encoding: true
        case .synchronous, .foreignKeys, .cacheSize, .busyTimeout, .secureDelete, .tempStore, .recursiveTriggers: false
        }
    }

    /// Belongs to one database of a connection (`main`, an attached one), rather than to the whole connection.
    public var isPerDatabase: Bool {
        switch self {
        case .foreignKeys, .busyTimeout, .tempStore, .recursiveTriggers: false
        default: true
        }
    }

    /// A change takes effect only after a VACUUM, which `SQLiteSettings.statements` adds: the page size, and auto
    /// vacuum turned on or off.
    public var needsVacuum: Bool { self == .pageSize || self == .autoVacuum }

    /// Whether a PRAGMA changes it here. The encoding is chosen only when a database is made, before anything is in it;
    /// the busy timeout is the connection's setting in PuggleDB, which every connection it opens gets.
    public var isChangeable: Bool { self != .encoding && self != .busyTimeout }

    /// The values it takes, in SQLite's words; empty for a number.
    public var choices: [String] {
        switch self {
        case .journalMode: ["DELETE", "TRUNCATE", "PERSIST", "MEMORY", "WAL", "OFF"]
        case .synchronous: ["OFF", "NORMAL", "FULL", "EXTRA"]
        case .foreignKeys, .recursiveTriggers: ["OFF", "ON"]
        case .autoVacuum: ["NONE", "FULL", "INCREMENTAL"]
        case .secureDelete: ["OFF", "ON", "FAST"]
        case .tempStore: ["DEFAULT", "FILE", "MEMORY"]
        case .encoding: ["UTF-8", "UTF-16le", "UTF-16be"]
        case .pageSize: ["512", "1024", "2048", "4096", "8192", "16384", "32768", "65536"]
        case .cacheSize, .busyTimeout, .userVersion, .applicationID: []
        }
    }

    /// What it does and where it lives, in a sentence or two.
    public var explanation: String {
        switch self {
        case .journalMode:
            "How SQLite keeps a change undoable until it commits. WAL is kept in the file and lets readers go on beside a writer; the other modes last "
                + "for the connection, and leaving WAL needs every other connection closed."
        case .synchronous:
            "How often SQLite waits for the disk to confirm a write: FULL is safest, NORMAL is safe in WAL mode, OFF is fastest. Lasts for the connection."
        case .foreignKeys:
            "Whether foreign keys are enforced. Lasts for the connection and can’t change inside a transaction; PuggleDB sets it on every connection "
                + "from the connection’s settings."
        case .autoVacuum:
            "Whether free pages go back to the file system: FULL after each commit, INCREMENTAL when asked. Kept in the file; turning it on or off "
                + "takes a VACUUM."
        case .pageSize:
            "The size of the file’s pages, in bytes. Kept in the file; a change takes a VACUUM, which can’t change it in WAL mode."
        case .cacheSize:
            "How many pages SQLite keeps in memory (a negative number is kibibytes). Lasts for the connection."
        case .busyTimeout:
            "How long a statement waits for another connection’s lock, in milliseconds. PuggleDB sets it on every connection from the connection’s "
                + "settings."
        case .userVersion:
            "A number kept in the file for the application’s own use, often its schema’s version."
        case .applicationID:
            "A number kept in the file that says which application the file belongs to."
        case .secureDelete:
            "Whether deleted content is overwritten with zeros (FAST: only where that costs no extra writes). Lasts for the connection."
        case .tempStore:
            "Where temporary tables and indexes are kept. Lasts for the connection; changing it drops the connection’s temporary tables."
        case .recursiveTriggers:
            "Whether a trigger’s changes can fire triggers again, its own included. Lasts for the connection."
        case .encoding:
            "How text is stored. Chosen when a database is made, before anything is in it; it can’t change afterwards."
        }
    }

    /// The settings a database shows, in order.
    public static var shown: [SQLiteSetting] { allCases }
}

/// Why a setting can't take a value, in a sentence.
public struct SQLiteSettingError: LocalizedError, Hashable, Sendable {
    public var message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// Reading and changing SQLite's settings (`SQLiteSetting`).
public enum SQLiteSettings {
    /// Each setting of a database (`main` or an attached one) as SQLite words it ("WAL", "NORMAL", "4096", "UTF-8"), read
    /// on a connection; the busy timeout is the session's profile's. A setting that can't be read is left out.
    public static func read(schema: String = "main", on connection: any RelationalConnection, session: any SQLiteSession) async -> [SQLiteSetting: String] {
        var values: [SQLiteSetting: String] = [.busyTimeout: String(session.profile.busyTimeoutMilliseconds)]
        for setting in SQLiteSetting.allCases where setting != .busyTimeout {
            guard let raw = try? await connection.query(readStatement(setting, schema: schema)).rows.first?.first ?? nil else { continue }
            values[setting] = word(setting, raw)
        }
        return values
    }

    /// `PRAGMA "main".journal_mode`, or `PRAGMA foreign_keys` for a setting of the whole connection.
    public static func readStatement(_ setting: SQLiteSetting, schema: String = "main") -> String {
        "PRAGMA " + (setting.isPerDatabase ? SQLiteNames.alwaysQuoted(schema) + "." : "") + setting.pragma
    }

    /// SQLite's answer in its words: 1 → "NORMAL" for synchronous, "wal" → "WAL".
    static func word(_ setting: SQLiteSetting, _ raw: String) -> String {
        let numbered: [SQLiteSetting: [String]] = [.synchronous: ["OFF", "NORMAL", "FULL", "EXTRA"], .autoVacuum: ["NONE", "FULL", "INCREMENTAL"],
                                                   .tempStore: ["DEFAULT", "FILE", "MEMORY"], .secureDelete: ["OFF", "ON", "FAST"],
                                                   .foreignKeys: ["OFF", "ON"], .recursiveTriggers: ["OFF", "ON"]]
        if let words = numbered[setting], let index = Int(raw), words.indices.contains(index) { return words[index] }
        if setting == .journalMode { return raw.uppercased() }
        return raw
    }

    /// The value a setting takes as SQLite's word or number, or a sentence saying why it can't.
    static func normalized(_ setting: SQLiteSetting, _ value: String) throws -> String {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if !setting.choices.isEmpty, setting != .pageSize {
            if let choice = setting.choices.first(where: { $0.caseInsensitiveCompare(text) == .orderedSame }) { return choice }
            if setting == .foreignKeys || setting == .recursiveTriggers, ["1", "TRUE", "YES"].contains(text.uppercased()) { return "ON" }
            if setting == .foreignKeys || setting == .recursiveTriggers, ["0", "FALSE", "NO"].contains(text.uppercased()) { return "OFF" }
            throw SQLiteSettingError("\(setting.displayName) takes " + setting.choices.dropLast().joined(separator: ", ") + " or " + (setting.choices.last ?? "") + ".")
        }
        guard let number = Int64(text) else { throw SQLiteSettingError("\(setting.displayName) takes a whole number.") }
        switch setting {
        case .pageSize:
            guard (512...65536).contains(number), number & (number - 1) == 0 else {
                throw SQLiteSettingError("The page size is a power of two from 512 to 65,536 bytes.")
            }
        case .userVersion, .applicationID:
            guard (Int64(Int32.min)...Int64(Int32.max)).contains(number) else {
                throw SQLiteSettingError("\(setting.displayName) is a 32-bit number, from −2,147,483,648 to 2,147,483,647.")
            }
        default:
            break
        }
        return String(number)
    }

    /// The statements that give a setting a value: `PRAGMA "main".page_size = 8192` then `VACUUM "main"`; auto vacuum's
    /// VACUUM only when it's turned on or off (from `current`). Throws a sentence for a value it doesn't take, and for a
    /// setting PRAGMAs don't change here.
    public static func statements(changing setting: SQLiteSetting, to value: String, schema: String = "main", current: String? = nil) throws -> [String] {
        guard setting.isChangeable else {
            throw SQLiteSettingError(setting == .encoding
                ? "The encoding is chosen when a database is made, before anything is in it, and can’t change afterwards."
                : "The busy timeout is the connection’s setting in PuggleDB: change it in the connection’s settings.")
        }
        let value = try normalized(setting, value)
        let prefix = setting.isPerDatabase ? SQLiteNames.alwaysQuoted(schema) + "." : ""
        var statements = ["PRAGMA " + prefix + setting.pragma + " = " + value]
        switch setting {
        case .pageSize:
            statements.append(SQLiteMaintenance.statement(.vacuum, schema: schema))
        case .autoVacuum:
            let wasOn = current.map { $0.uppercased() != "NONE" && $0 != "0" }
            if wasOn.map({ $0 != (value != "NONE") }) ?? true { statements.append(SQLiteMaintenance.statement(.vacuum, schema: schema)) }
        default:
            break
        }
        return statements
    }

    /// Changes a setting of a database on a connection (for a setting of the connection, that connection's own until it
    /// closes) and returns its value afterwards, as `read` words it. Refused with a sentence: a value it doesn't take, a
    /// file setting on a read-only session, a page size in WAL mode, a VACUUM it needs inside a transaction, and a
    /// journal mode SQLite kept (leaving WAL while other connections have the database open).
    public static func change(_ setting: SQLiteSetting, to value: String, schema: String = "main", on connection: any RelationalConnection,
                              session: any SQLiteSession) async throws -> String {
        if session.isReadOnly, setting.isStoredInFile { throw DatabaseError.readOnly }
        let current = try await connection.query(readStatement(setting, schema: schema)).rows.first?.first ?? nil
        let journal = try await connection.query(readStatement(.journalMode, schema: schema)).rows.first?.first ?? nil
        let statements = try statements(changing: setting, to: value, schema: schema, current: current.map { word(setting, $0) })
        if setting == .pageSize, journal?.lowercased() == "wal" {
            throw SQLiteSettingError("SQLite can’t change the page size of a database in WAL mode: change its journal mode first.")
        }
        if statements.count > 1, await connection.transactionStatus != .idle {
            throw SQLiteSettingError("\(setting.displayName) takes effect with a VACUUM, which can’t run inside a transaction: commit or roll back first.")
        }
        if setting == .foreignKeys, await connection.transactionStatus != .idle {
            throw SQLiteSettingError("SQLite doesn’t change foreign key enforcement inside a transaction: commit or roll back first.")
        }
        do {
            for statement in statements { _ = try await connection.execute(statement) }
        } catch let error as RelationalStatementError where setting == .journalMode && error.serverMessage.code.hasPrefix("SQLITE_BUSY") {
            throw SQLiteSettingError("Leaving WAL needs every other connection to the database closed, and another one still has it open: close "
                + "its consoles and windows (and other apps using it), then try again.")
        }
        let after = (try await connection.query(readStatement(setting, schema: schema)).rows.first?.first ?? nil).map { word(setting, $0) } ?? ""
        if setting == .journalMode, after != (try normalized(setting, value)) {
            throw SQLiteSettingError("SQLite kept the journal mode \(after): leaving WAL needs every other connection to the database closed, "
                + "and no mode changes inside a transaction.")
        }
        return after
    }
}
