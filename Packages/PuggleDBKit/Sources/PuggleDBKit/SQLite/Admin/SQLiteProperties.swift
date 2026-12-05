import Foundation

/// What a SQLite database is: the library, the file and its sizes, its settings in the file's header, and how many
/// objects of each kind it holds.
public struct SQLiteDatabaseProperties: Hashable, Sendable {
    /// How many objects of each kind a database holds, SQLite's own tables and indexes left out.
    public struct ObjectCounts: Hashable, Sendable {
        public var tables = 0
        /// Tables that keep their rows by their primary key, and tables that check their columns' types.
        public var withoutRowIDTables = 0
        public var strictTables = 0
        public var virtualTables = 0
        /// The tables virtual tables keep their content in (an FTS5 table's `_data`, `_idx`…).
        public var shadowTables = 0
        public var views = 0
        public var indexes = 0
        public var triggers = 0

        public init() {}
    }

    /// The database's name on the connection: "main", "temp", or an attached one's.
    public var schema: String
    /// SQLite's version and source ID, and the options the bundled library was compiled with.
    public var sqliteVersion: String
    public var sourceID: String
    public var compileOptions: [String]
    /// The file's path; nil for `temp` and a database with no file.
    public var path: String?
    /// The sizes of the file and of the write-ahead log and rollback journal beside it, in bytes; nil when there's no
    /// such file, or macOS doesn't let PuggleDB see it.
    public var fileSize: Int64?
    public var walSize: Int64?
    public var journalSize: Int64?
    public var pageCount: Int64
    public var pageSize: Int64
    /// Pages on the free list: space a VACUUM would give back.
    public var freePages: Int64
    public var journalMode: String
    public var encoding: String
    public var autoVacuum: String
    public var userVersion: Int64
    public var applicationID: Int64
    /// The number SQLite adds one to whenever the schema changes.
    public var schemaVersion: Int64
    public var isReadOnly: Bool
    public var objects: ObjectCounts

    public init(schema: String, sqliteVersion: String = SQLiteLibrary.version, sourceID: String = "", compileOptions: [String] = [], path: String? = nil,
                fileSize: Int64? = nil, walSize: Int64? = nil, journalSize: Int64? = nil, pageCount: Int64 = 0, pageSize: Int64 = 0, freePages: Int64 = 0,
                journalMode: String = "", encoding: String = "", autoVacuum: String = "", userVersion: Int64 = 0, applicationID: Int64 = 0,
                schemaVersion: Int64 = 0, isReadOnly: Bool = false, objects: ObjectCounts = ObjectCounts()) {
        self.schema = schema
        self.sqliteVersion = sqliteVersion
        self.sourceID = sourceID
        self.compileOptions = compileOptions
        self.path = path
        self.fileSize = fileSize
        self.walSize = walSize
        self.journalSize = journalSize
        self.pageCount = pageCount
        self.pageSize = pageSize
        self.freePages = freePages
        self.journalMode = journalMode
        self.encoding = encoding
        self.autoVacuum = autoVacuum
        self.userVersion = userVersion
        self.applicationID = applicationID
        self.schemaVersion = schemaVersion
        self.isReadOnly = isReadOnly
        self.objects = objects
    }

    /// The database's size by its pages, and the part of it on the free list, in bytes.
    public var size: Int64 { pageCount * pageSize }
    public var freeSize: Int64 { freePages * pageSize }

    /// The application ID as its four characters when they're printable ("SQLi", "GPKG"), as many file formats choose them.
    public var applicationIDText: String? {
        guard applicationID != 0 else { return nil }
        let value = UInt32(truncatingIfNeeded: applicationID)
        let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> UInt32($0)) }
        guard bytes.allSatisfy({ (0x20...0x7E).contains($0) }) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// How much room a table or an index takes, from SQLite's `dbstat` table.
public struct SQLiteObjectSize: Hashable, Sendable, Identifiable {
    /// The table's or index's name, and the table an index belongs to (the table's own name for a table).
    public var name: String
    public var table: String
    public var isIndex: Bool
    public var pages: Int64
    /// Bytes on disk, the part of them holding no content, and the content itself.
    public var size: Int64
    public var unused: Int64
    public var payload: Int64
    /// Rows (or index entries) and interior cells together.
    public var cells: Int64

    public init(name: String, table: String, isIndex: Bool, pages: Int64, size: Int64, unused: Int64, payload: Int64, cells: Int64) {
        self.name = name
        self.table = table
        self.isIndex = isIndex
        self.pages = pages
        self.size = size
        self.unused = unused
        self.payload = payload
        self.cells = cells
    }

    public var id: String { name }
}

/// Reading a SQLite database's properties and its tables' and indexes' sizes.
public enum SQLiteProperties {
    /// The properties of a database of the session (`main`, `temp` or an attached one).
    public static func read(schema: String = "main", session: any SQLiteSession) async throws -> SQLiteDatabaseProperties {
        try await session.withConnection(to: schema) { connection in
            let quoted = SQLiteNames.alwaysQuoted(schema)
            func number(_ pragma: String) async throws -> Int64 {
                Int64(try await connection.query("PRAGMA " + quoted + "." + pragma).rows.first?.first.flatMap { $0 } ?? "") ?? 0
            }
            func text(_ pragma: String) async throws -> String {
                (try await connection.query("PRAGMA " + quoted + "." + pragma).rows.first?.first ?? nil) ?? ""
            }
            var properties = SQLiteDatabaseProperties(schema: schema)
            let library = try await connection.query("SELECT sqlite_version(), sqlite_source_id()").rows.first ?? []
            properties.sqliteVersion = (library.first ?? nil) ?? SQLiteLibrary.version
            properties.sourceID = library.count > 1 ? library[1] ?? "" : ""
            properties.compileOptions = try await connection.query("PRAGMA compile_options").rows.compactMap { $0.first ?? nil }
            let file = try await connection.query("SELECT file FROM pragma_database_list WHERE name = ?1", parameters: [RelationalParameter(value: schema)])
                .rows.first?.first ?? nil
            if let file, !file.isEmpty {
                properties.path = file
                properties.fileSize = Self.fileSize(file)
                properties.walSize = Self.fileSize(file + "-wal")
                properties.journalSize = Self.fileSize(file + "-journal")
            }
            properties.pageCount = try await number("page_count")
            properties.pageSize = try await number("page_size")
            properties.freePages = try await number("freelist_count")
            properties.journalMode = SQLiteSettings.word(.journalMode, try await text("journal_mode"))
            properties.encoding = try await text("encoding")
            properties.autoVacuum = SQLiteSettings.word(.autoVacuum, try await text("auto_vacuum"))
            properties.userVersion = try await number("user_version")
            properties.applicationID = try await number("application_id")
            properties.schemaVersion = try await number("schema_version")
            properties.isReadOnly = session.isReadOnly
            properties.objects = try await objectCounts(schema: schema, on: connection)
            return properties
        }
    }

    /// How many tables, views, indexes and triggers a database holds, SQLite's own left out.
    static func objectCounts(schema: String, on connection: any RelationalConnection) async throws -> SQLiteDatabaseProperties.ObjectCounts {
        var counts = SQLiteDatabaseProperties.ObjectCounts()
        let tables = try await connection.query("SELECT name, type, wr, strict FROM pragma_table_list WHERE schema = ?1",
                                                parameters: [RelationalParameter(value: schema)]).rows
        for row in tables where row.count == 4 {
            guard let name = row[0], !name.lowercased().hasPrefix("sqlite_") else { continue }
            switch row[1] {
            case "table":
                counts.tables += 1
                if row[2] == "1" { counts.withoutRowIDTables += 1 }
                if row[3] == "1" { counts.strictTables += 1 }
            case "view": counts.views += 1
            case "virtual": counts.virtualTables += 1
            case "shadow": counts.shadowTables += 1
            default: break
            }
        }
        let objects = try await connection.query("SELECT type, count(*) FROM " + SQLiteNames.alwaysQuoted(schema)
            + ".sqlite_schema WHERE type IN ('index', 'trigger') AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' GROUP BY type").rows
        for row in objects where row.count == 2 {
            let count = row[1].flatMap { Int($0) } ?? 0
            if row[0] == "index" { counts.indexes = count } else { counts.triggers = count }
        }
        return counts
    }

    /// Each table's and index's size in a database, the biggest first, from `dbstat` (which reads every page, so it
    /// takes a while on a big database).
    public static func sizes(schema: String = "main", session: any SQLiteSession) async throws -> [SQLiteObjectSize] {
        let sql = "SELECT d.name, coalesce(s.tbl_name, d.name), s.type = 'index', d.pageno, d.pgsize, d.unused, d.payload, d.ncell "
            + "FROM dbstat(?1, 1) d LEFT JOIN " + SQLiteNames.alwaysQuoted(schema) + ".sqlite_schema s ON s.name = d.name ORDER BY d.pgsize DESC, d.name"
        let rows = try await session.query(sql, parameters: [RelationalParameter(value: schema)], in: schema).rows
        return rows.compactMap { row in
            guard row.count == 8, let name = row[0] else { return nil }
            func number(_ index: Int) -> Int64 { row[index].flatMap { Int64($0) } ?? 0 }
            return SQLiteObjectSize(name: name, table: row[1] ?? name, isIndex: row[2] == "1", pages: number(3), size: number(4), unused: number(5),
                                    payload: number(6), cells: number(7))
        }
    }

    /// A file's size in bytes; nil when it isn't there or can't be seen.
    static func fileSize(_ path: String) -> Int64? {
        var info = stat()
        guard stat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return Int64(info.st_size)
    }
}
