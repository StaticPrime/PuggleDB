import Foundation

/// Amazon DynamoDB tables' items written to files, as a task: each table to a file of its own in a folder (or one
/// table, a Query, a Scan or a SELECT to one file), as DynamoDB JSON, plain JSON or CSV. Decodes fields missing from
/// what was saved as their defaults.
public struct DynamoDBExportTask: Hashable, Sendable, Codable {
    public var connectionID: ConnectionProfile.ID
    /// The tables it exports, each read whole.
    public var tableNames: [String]
    /// A Query or Scan it exports instead of whole tables.
    public var request: DynamoDBSavedRequest?
    /// A PartiQL SELECT it exports instead of whole tables.
    public var statement: String?
    /// The folder or file it writes; nil until one is chosen.
    public var destination: TaskLocation?
    public var options: DynamoDBFileOptions
    /// Each run writes files of its own, their names ending with the run's date and time.
    public var datesFileNames: Bool
    /// The share of a provisioned table's read capacity the export uses, from 0.1 to 1; nil for as fast as
    /// DynamoDB answers.
    public var capacityShare: Double?

    public init(connectionID: ConnectionProfile.ID, tableNames: [String] = [], request: DynamoDBSavedRequest? = nil, statement: String? = nil,
                destination: TaskLocation? = nil, options: DynamoDBFileOptions = DynamoDBFileOptions(), datesFileNames: Bool = false,
                capacityShare: Double? = nil) {
        self.connectionID = connectionID
        self.tableNames = tableNames
        self.request = request
        self.statement = statement
        self.destination = destination
        self.options = options
        self.datesFileNames = datesFileNames
        self.capacityShare = capacityShare
    }

    private enum CodingKeys: String, CodingKey {
        case connectionID, tableNames, request, statement, destination, options, datesFileNames, capacityShare
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        connectionID = try container.decode(ConnectionProfile.ID.self, forKey: .connectionID)
        tableNames = (try? container.decodeIfPresent([String].self, forKey: .tableNames)) ?? []
        request = try? container.decodeIfPresent(DynamoDBSavedRequest.self, forKey: .request)
        statement = try? container.decodeIfPresent(String.self, forKey: .statement)
        destination = try container.decodeIfPresent(TaskLocation.self, forKey: .destination)
        options = (try? container.decodeIfPresent(DynamoDBFileOptions.self, forKey: .options)) ?? DynamoDBFileOptions()
        datesFileNames = (try? container.decodeIfPresent(Bool.self, forKey: .datesFileNames)) ?? false
        capacityShare = try? container.decodeIfPresent(Double.self, forKey: .capacityShare)
    }

    /// What it reads, one source per file.
    public var sources: [DynamoDBExportSource] {
        if let request { return [.request(request)] }
        if let statement, !statement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [.statement(statement)] }
        return tableNames.map { .table($0) }
    }

    /// "Export orders from Pug Shop to Exports".
    func summary(connectionName: (ConnectionProfile.ID) -> String?) -> String {
        let what: String = if let request { "a \(request.operation.displayName) of \(request.tableName)" }
            else if statement != nil { "a SELECT" } else { DynamoDBTaskText.tables(tableNames) }
        return "Export " + what + DynamoDBTaskText.from(connectionName(connectionID)) + (destination.map { " to " + $0.name } ?? "")
    }
}

/// A file read into an Amazon DynamoDB table, as a task. Decodes fields missing from what was saved as their defaults.
public struct DynamoDBImportTask: Hashable, Sendable, Codable {
    public var connectionID: ConnectionProfile.ID
    /// The table it writes.
    public var tableName: String
    /// The file it reads; nil until one is chosen.
    public var source: TaskLocation?
    public var format: DynamoDBFileFormat
    public var csv: DynamoDBCSVImportOptions
    public var mode: DynamoDBImportMode
    public var stopsAtFirstError: Bool

    public init(connectionID: ConnectionProfile.ID, tableName: String = "", source: TaskLocation? = nil, format: DynamoDBFileFormat = .dynamoDBJSON,
                csv: DynamoDBCSVImportOptions = DynamoDBCSVImportOptions(), mode: DynamoDBImportMode = .replace, stopsAtFirstError: Bool = false) {
        self.connectionID = connectionID
        self.tableName = tableName
        self.source = source
        self.format = format
        self.csv = csv
        self.mode = mode
        self.stopsAtFirstError = stopsAtFirstError
    }

    private enum CodingKeys: String, CodingKey {
        case connectionID, tableName, source, format, csv, mode, stopsAtFirstError
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        connectionID = try container.decode(ConnectionProfile.ID.self, forKey: .connectionID)
        tableName = (try? container.decodeIfPresent(String.self, forKey: .tableName)) ?? ""
        source = try container.decodeIfPresent(TaskLocation.self, forKey: .source)
        format = (try? container.decodeIfPresent(DynamoDBFileFormat.self, forKey: .format)) ?? .dynamoDBJSON
        csv = (try? container.decodeIfPresent(DynamoDBCSVImportOptions.self, forKey: .csv)) ?? DynamoDBCSVImportOptions()
        mode = (try? container.decodeIfPresent(DynamoDBImportMode.self, forKey: .mode)) ?? .replace
        stopsAtFirstError = (try? container.decodeIfPresent(Bool.self, forKey: .stopsAtFirstError)) ?? false
    }

    /// "Import orders.json into orders on Pug Shop".
    func summary(connectionName: (ConnectionProfile.ID) -> String?) -> String {
        "Import " + (source?.name ?? "a file") + " into " + (tableName.isEmpty ? "a table" : tableName)
            + (connectionName(connectionID).map { " on " + $0 } ?? "")
    }
}

/// Amazon DynamoDB tables' items copied into tables of another connection, another region or the same connection, as
/// a task: tables that aren't there are made first. Decodes fields missing from what was saved as their defaults.
public struct DynamoDBCopyTask: Hashable, Sendable, Codable {
    public var sourceConnectionID: ConnectionProfile.ID
    public var targetConnectionID: ConnectionProfile.ID
    /// The tables it copies.
    public var tableNames: [String]
    /// The names tables get in the target, by source name; a table not here keeps its name.
    public var targetNames: [String: String]
    /// The target connection's region to copy into; nil for its own.
    public var targetRegion: String?
    public var createsMissingTables: Bool
    /// The billing of tables it makes: nil for the source's, "PAY_PER_REQUEST" for on demand.
    public var newTableBillingMode: String?
    public var copiesIntoTablesWithItems: Bool
    /// The share of provisioned capacity it uses, from 0.1 to 1.
    public var capacityShare: Double

    public init(sourceConnectionID: ConnectionProfile.ID, targetConnectionID: ConnectionProfile.ID, tableNames: [String] = [],
                targetNames: [String: String] = [:], targetRegion: String? = nil, createsMissingTables: Bool = true, newTableBillingMode: String? = nil,
                copiesIntoTablesWithItems: Bool = true, capacityShare: Double = 0.5) {
        self.sourceConnectionID = sourceConnectionID
        self.targetConnectionID = targetConnectionID
        self.tableNames = tableNames
        self.targetNames = targetNames
        self.targetRegion = targetRegion
        self.createsMissingTables = createsMissingTables
        self.newTableBillingMode = newTableBillingMode
        self.copiesIntoTablesWithItems = copiesIntoTablesWithItems
        self.capacityShare = capacityShare
    }

    private enum CodingKeys: String, CodingKey {
        case sourceConnectionID, targetConnectionID, tableNames, targetNames, targetRegion, createsMissingTables, newTableBillingMode
        case copiesIntoTablesWithItems, capacityShare
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sourceConnectionID = try container.decode(ConnectionProfile.ID.self, forKey: .sourceConnectionID)
        targetConnectionID = try container.decode(ConnectionProfile.ID.self, forKey: .targetConnectionID)
        tableNames = (try? container.decodeIfPresent([String].self, forKey: .tableNames)) ?? []
        targetNames = (try? container.decodeIfPresent([String: String].self, forKey: .targetNames)) ?? [:]
        targetRegion = try? container.decodeIfPresent(String.self, forKey: .targetRegion)
        createsMissingTables = (try? container.decodeIfPresent(Bool.self, forKey: .createsMissingTables)) ?? true
        newTableBillingMode = try? container.decodeIfPresent(String.self, forKey: .newTableBillingMode)
        copiesIntoTablesWithItems = (try? container.decodeIfPresent(Bool.self, forKey: .copiesIntoTablesWithItems)) ?? true
        capacityShare = (try? container.decodeIfPresent(Double.self, forKey: .capacityShare)) ?? 0.5
    }

    /// The copy's tables, with the names they get.
    public var tables: [DynamoDBCopyJob.Table] {
        tableNames.map { DynamoDBCopyJob.Table(source: $0, target: targetNames[$0].flatMap { $0.isEmpty ? nil : $0 }) }
    }

    /// "Copy orders from Pug Shop into Analytics".
    func summary(connectionName: (ConnectionProfile.ID) -> String?) -> String {
        "Copy " + DynamoDBTaskText.tables(tableNames) + DynamoDBTaskText.from(connectionName(sourceConnectionID))
            + (connectionName(targetConnectionID).map { " into " + $0 } ?? "") + (targetRegion.map { " in " + $0 } ?? "")
    }
}

/// On-demand backups of Amazon DynamoDB tables, as a task: each run backs up the tables under a dated name, and may
/// delete the oldest of the backups it made, keeping a number of them. Decodes fields missing from what was saved as
/// their defaults.
public struct DynamoDBBackupTask: Hashable, Sendable, Codable {
    public var connectionID: ConnectionProfile.ID
    /// The tables it backs up; empty for every table of the region.
    public var tableNames: [String]
    /// How many of its own backups of each table to keep, the newest; nil keeps them all. Only backups named as the
    /// task names them (`<table>-YYYY-MM-DD-HHMM`) are deleted.
    public var keepsLast: Int?
    /// Waits until each backup is AVAILABLE before the run ends.
    public var waitsUntilAvailable: Bool

    public init(connectionID: ConnectionProfile.ID, tableNames: [String] = [], keepsLast: Int? = nil, waitsUntilAvailable: Bool = true) {
        self.connectionID = connectionID
        self.tableNames = tableNames
        self.keepsLast = keepsLast
        self.waitsUntilAvailable = waitsUntilAvailable
    }

    private enum CodingKeys: String, CodingKey {
        case connectionID, tableNames, keepsLast, waitsUntilAvailable
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        connectionID = try container.decode(ConnectionProfile.ID.self, forKey: .connectionID)
        tableNames = (try? container.decodeIfPresent([String].self, forKey: .tableNames)) ?? []
        keepsLast = try? container.decodeIfPresent(Int.self, forKey: .keepsLast)
        waitsUntilAvailable = (try? container.decodeIfPresent(Bool.self, forKey: .waitsUntilAvailable)) ?? true
    }

    /// "Back up orders on Pug Shop, keeping the last 7".
    func summary(connectionName: (ConnectionProfile.ID) -> String?) -> String {
        "Back up " + DynamoDBTaskText.tables(tableNames) + (connectionName(connectionID).map { " on " + $0 } ?? "")
            + (keepsLast.map { ", keeping the last \($0)" } ?? "")
    }

    /// Whether `name` is one of this task's backups of `table`: the table's name, then the date and time, and maybe
    /// " 2"-style numbers DynamoDB's names can't hold, written "-2".
    public static func isTaskBackup(_ name: String, of table: String) -> Bool {
        let prefix = DynamoDBBackupSummary.suggestedName(for: table, at: Date(timeIntervalSince1970: 0)).dropLast(15)
        guard name.hasPrefix(prefix) else { return false }
        let rest = name.dropFirst(prefix.count)
        let parts = rest.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 4 || parts.count == 5, parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { return false }
        return parts[0].count == 4 && parts[1].count == 2 && parts[2].count == 2 && parts[3].count == 4
    }
}

/// PartiQL statements run on an Amazon DynamoDB connection, as a task: one after another, a SELECT read to its last
/// page. Decodes fields missing from what was saved as their defaults.
public struct DynamoDBPartiQLTask: Hashable, Sendable, Codable {
    public var connectionID: ConnectionProfile.ID
    /// The statements, as written, separated by semicolons.
    public var statements: String
    /// Statements that change items (INSERT, UPDATE, DELETE) may run; else the run refuses them before running any.
    public var allowsChanges: Bool
    /// Ends the run at the first statement that fails; else the rest still run.
    public var stopsAtFirstError: Bool

    public init(connectionID: ConnectionProfile.ID, statements: String = "", allowsChanges: Bool = false, stopsAtFirstError: Bool = true) {
        self.connectionID = connectionID
        self.statements = statements
        self.allowsChanges = allowsChanges
        self.stopsAtFirstError = stopsAtFirstError
    }

    private enum CodingKeys: String, CodingKey {
        case connectionID, statements, allowsChanges, stopsAtFirstError
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        connectionID = try container.decode(ConnectionProfile.ID.self, forKey: .connectionID)
        statements = (try? container.decodeIfPresent(String.self, forKey: .statements)) ?? ""
        allowsChanges = (try? container.decodeIfPresent(Bool.self, forKey: .allowsChanges)) ?? false
        stopsAtFirstError = (try? container.decodeIfPresent(Bool.self, forKey: .stopsAtFirstError)) ?? true
    }

    /// "Run 3 PartiQL statements on Pug Shop".
    func summary(connectionName: (ConnectionProfile.ID) -> String?) -> String {
        let count = DynamoDBTaskStatements.split(statements).count
        let what = count == 1 ? "1 PartiQL statement" : count == 0 ? "PartiQL" : "\(count) PartiQL statements"
        return "Run " + what + (connectionName(connectionID).map { " on " + $0 } ?? "")
    }
}

/// The words DynamoDB tasks' summaries share.
enum DynamoDBTaskText {
    /// "orders", "3 tables", "every table".
    static func tables(_ names: [String]) -> String {
        switch names.count {
        case 0: "every table"
        case 1: names[0]
        default: "\(names.count) tables"
        }
    }

    /// " from Pug Shop", or nothing when the connection's name isn't known.
    static func from(_ connection: String?) -> String {
        connection.map { " from " + $0 } ?? ""
    }
}

/// PartiQL text cut into its statements.
public enum DynamoDBTaskStatements {
    /// The statements between semicolons, trimmed, empty ones (and ones of comments only) left out. A semicolon inside
    /// a string ('…'), a quoted name ("…") or a comment (-- to the end of the line, /* … */) doesn't end one.
    public static func split(_ text: String) -> [String] {
        var statements: [String] = []
        var current = ""
        var hasCode = false
        var scalars = Array(text.unicodeScalars)[...]
        func finish() {
            let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if hasCode, !trimmed.isEmpty { statements.append(trimmed) }
            current = ""
            hasCode = false
        }
        while let scalar = scalars.popFirst() {
            switch scalar {
            case ";":
                finish()
            case "'", "\"":
                hasCode = true
                current.unicodeScalars.append(scalar)
                while let next = scalars.popFirst() {
                    current.unicodeScalars.append(next)
                    if next == scalar {
                        // A doubled quote is the character itself.
                        if scalars.first == scalar {
                            current.unicodeScalars.append(scalars.removeFirst())
                        } else {
                            break
                        }
                    }
                }
            case "-" where scalars.first == "-":
                current.unicodeScalars.append(scalar)
                while let next = scalars.first, next != "\n" {
                    current.unicodeScalars.append(scalars.removeFirst())
                }
            case "/" where scalars.first == "*":
                current.unicodeScalars.append(scalar)
                current.unicodeScalars.append(scalars.removeFirst())
                while let next = scalars.popFirst() {
                    current.unicodeScalars.append(next)
                    if next == "*", scalars.first == "/" {
                        current.unicodeScalars.append(scalars.removeFirst())
                        break
                    }
                }
            default:
                if !CharacterSet.whitespacesAndNewlines.contains(scalar) { hasCode = true }
                current.unicodeScalars.append(scalar)
            }
        }
        finish()
        return statements
    }
}
