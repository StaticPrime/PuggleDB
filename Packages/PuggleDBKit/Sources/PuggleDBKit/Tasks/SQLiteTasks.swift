import Foundation

/// SQLite's routine maintenance as a task: an integrity check, the foreign key check, the planner's statistics,
/// compacting the file, and copying the write-ahead log into it. Decodes fields missing from what was saved as their
/// defaults.
public struct SQLiteMaintenanceTask: Hashable, Sendable {
    /// How the planner's statistics are gathered.
    public enum Statistics: String, Hashable, Sendable, Codable, CaseIterable, Identifiable {
        /// PRAGMA optimize: analyzes only the tables whose statistics are missing or out of date. Quick.
        case optimize
        /// ANALYZE: reads every table and index again.
        case analyze

        public var id: Self { self }

        public var displayName: String {
            switch self {
            case .optimize: "optimize"
            case .analyze: "ANALYZE"
            }
        }
    }

    public var connectionID: ConnectionProfile.ID
    /// The connection's databases it maintains: `main` and attached ones' names; empty means `main` and every attached
    /// one.
    public var schemas: [String]
    /// The integrity check it runs, the full one or the quick one; nil for none. Damage it finds fails the run.
    public var check: SQLiteMaintenance.Check?
    /// Lists rows whose foreign keys refer to no row, each an issue.
    public var checksForeignKeys: Bool
    /// The planner's statistics; nil to leave them.
    public var statistics: Statistics?
    /// Compacts the file (VACUUM), giving its free pages back. It needs every other connection to leave the file alone
    /// while it runs.
    public var vacuums: Bool
    /// Copies the write-ahead log into the database in this mode; nil for none. A database not in WAL mode is skipped.
    public var checkpoint: SQLiteMaintenance.CheckpointMode?

    public init(connectionID: ConnectionProfile.ID, schemas: [String] = [], check: SQLiteMaintenance.Check? = .integrity, checksForeignKeys: Bool = true,
                statistics: Statistics? = .optimize, vacuums: Bool = false, checkpoint: SQLiteMaintenance.CheckpointMode? = nil) {
        self.connectionID = connectionID
        self.schemas = schemas
        self.check = check
        self.checksForeignKeys = checksForeignKeys
        self.statistics = statistics
        self.vacuums = vacuums
        self.checkpoint = checkpoint
    }

    /// The task changes the file: statistics, VACUUM or a checkpoint (which a read-only connection can't run).
    public var changesFiles: Bool {
        statistics != nil || vacuums || checkpoint != nil
    }

    /// What the task does, in SQLite's words: "integrity check", "foreign key check", "optimize", "VACUUM", "checkpoint".
    var steps: [String] {
        [check.map { $0 == .integrity ? "integrity check" : "quick check" }, checksForeignKeys ? "foreign key check" : nil, statistics?.displayName,
         vacuums ? "VACUUM" : nil, checkpoint.map { _ in "checkpoint" }].compactMap { $0 }
    }

    /// "Maintain main: integrity check, foreign key check and optimize", "Maintain every database: VACUUM".
    func summary(connectionName: (ConnectionProfile.ID) -> String?) -> String {
        let databases = schemas.isEmpty ? "every database" : schemas.count == 1 ? schemas[0] : "\(schemas.count) databases"
        return "Maintain " + databases + (steps.isEmpty ? "" : ": " + TransferText.list(steps))
    }
}

extension SQLiteMaintenanceTask: Codable {
    private enum CodingKeys: String, CodingKey {
        case connectionID, schemas, check, checksForeignKeys, statistics, vacuums, checkpoint
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = SQLiteMaintenanceTask(connectionID: try container.decode(ConnectionProfile.ID.self, forKey: .connectionID))
        self.init(connectionID: defaults.connectionID,
                  schemas: try container.decodeIfPresent([String].self, forKey: .schemas) ?? defaults.schemas,
                  check: container.contains(.check) ? try container.decodeIfPresent(SQLiteMaintenance.Check.self, forKey: .check) : defaults.check,
                  checksForeignKeys: try container.decodeIfPresent(Bool.self, forKey: .checksForeignKeys) ?? defaults.checksForeignKeys,
                  statistics: container.contains(.statistics) ? try container.decodeIfPresent(Statistics.self, forKey: .statistics) : defaults.statistics,
                  vacuums: try container.decodeIfPresent(Bool.self, forKey: .vacuums) ?? defaults.vacuums,
                  checkpoint: try container.decodeIfPresent(SQLiteMaintenance.CheckpointMode.self, forKey: .checkpoint) ?? defaults.checkpoint)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(connectionID, forKey: .connectionID)
        try container.encode(schemas, forKey: .schemas)
        // A choice of none is saved as null, so it doesn't decode as the default.
        try container.encode(check, forKey: .check)
        try container.encode(checksForeignKeys, forKey: .checksForeignKeys)
        try container.encode(statistics, forKey: .statistics)
        try container.encode(vacuums, forKey: .vacuums)
        try container.encodeIfPresent(checkpoint, forKey: .checkpoint)
    }
}

/// A SQLite database copied to a file as a task, by SQLite's backup API or VACUUM INTO: to the file chosen, replaced
/// each run, or to a file of each run's own, its name ending with the run's date and time. Decodes fields missing from
/// what was saved as their defaults.
public struct SQLiteBackupTask: Hashable, Sendable {
    public var connectionID: ConnectionProfile.ID
    /// The connection's database copied: `main` or an attached one's name.
    public var schema: String
    public var method: SQLiteBackup.Method
    /// The copy's file, kept by its folder and name.
    public var destination: TaskLocation
    /// Each run writes a file of its own, its name ending with the run's date and time, rather than replacing the file.
    public var datesFileNames: Bool
    /// Runs a quick check on the copy once it's written; a copy that fails it fails the run.
    public var verifies: Bool

    public init(connectionID: ConnectionProfile.ID, schema: String = "main", method: SQLiteBackup.Method = .backup, destination: TaskLocation,
                datesFileNames: Bool = true, verifies: Bool = true) {
        self.connectionID = connectionID
        self.schema = schema
        self.method = method
        self.destination = destination
        self.datesFileNames = datesFileNames
        self.verifies = verifies
    }

    /// "Back up main to shop backup.sqlite".
    func summary(connectionName: (ConnectionProfile.ID) -> String?) -> String {
        "Back up " + schema + " to " + destination.name
    }
}

extension SQLiteBackupTask: Codable {
    private enum CodingKeys: String, CodingKey {
        case connectionID, schema, method, destination, datesFileNames, verifies
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = SQLiteBackupTask(connectionID: try container.decode(ConnectionProfile.ID.self, forKey: .connectionID),
                                        destination: try container.decode(TaskLocation.self, forKey: .destination))
        self.init(connectionID: defaults.connectionID,
                  schema: try container.decodeIfPresent(String.self, forKey: .schema) ?? defaults.schema,
                  method: try container.decodeIfPresent(SQLiteBackup.Method.self, forKey: .method) ?? defaults.method,
                  destination: defaults.destination,
                  datesFileNames: try container.decodeIfPresent(Bool.self, forKey: .datesFileNames) ?? defaults.datesFileNames,
                  verifies: try container.decodeIfPresent(Bool.self, forKey: .verifies) ?? defaults.verifies)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(connectionID, forKey: .connectionID)
        try container.encode(schema, forKey: .schema)
        try container.encode(method, forKey: .method)
        try container.encode(destination, forKey: .destination)
        try container.encode(datesFileNames, forKey: .datesFileNames)
        try container.encode(verifies, forKey: .verifies)
    }
}
