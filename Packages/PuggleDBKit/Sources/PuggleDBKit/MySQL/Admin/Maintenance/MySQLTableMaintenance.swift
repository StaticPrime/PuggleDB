import Foundation

/// How thoroughly CHECK TABLE looks.
public enum MySQLCheckOption: String, Hashable, Sendable, Codable, CaseIterable {
    /// MySQL’s default check.
    case standard = ""
    /// Rows aren’t scanned for wrong links.
    case quick = "QUICK"
    /// Only tables that weren’t closed properly.
    case fast = "FAST"
    /// Rows are scanned to check deleted links.
    case medium = "MEDIUM"
    /// A full lookup of every key of every row: slow, but thorough.
    case extended = "EXTENDED"
    /// Only tables changed since the last check, or not closed properly.
    case changed = "CHANGED"
    /// Whether the table needs changes to work with this version of MySQL.
    case forUpgrade = "FOR UPGRADE"

    /// What a menu shows: “Standard”, “Extended (thorough)”.
    public var displayName: String {
        switch self {
        case .standard: "Standard"
        case .quick: "Quick"
        case .fast: "Fast"
        case .medium: "Medium"
        case .extended: "Extended (thorough)"
        case .changed: "Changed since the last check"
        case .forUpgrade: "For upgrade"
        }
    }
}

/// A table maintenance statement.
public enum MySQLMaintenanceOperation: Hashable, Sendable {
    /// ANALYZE TABLE: refreshes the index statistics the optimizer uses.
    case analyze
    /// ANALYZE TABLE … UPDATE HISTOGRAM ON columns [WITH n BUCKETS] (MySQL 8.0): value statistics for columns without
    /// an index. One table at a time.
    case updateHistogram(columns: [String], buckets: Int?)
    /// ANALYZE TABLE … DROP HISTOGRAM ON columns. One table at a time.
    case dropHistogram(columns: [String])
    /// OPTIMIZE TABLE: rebuilds the table to reclaim free space (InnoDB recreates and analyzes it).
    case optimize
    /// CHECK TABLE with an option.
    case check(MySQLCheckOption)
    /// CHECKSUM TABLE: a checksum of the table’s rows; EXTENDED reads every row (QUICK uses a live checksum only
    /// MyISAM keeps).
    case checksum(extended: Bool)

    /// What a menu shows: “Analyze”, “Optimize”, “Check”.
    public var displayName: String {
        switch self {
        case .analyze: "Analyze"
        case .updateHistogram: "Update Histogram"
        case .dropHistogram: "Drop Histogram"
        case .optimize: "Optimize"
        case .check: "Check"
        case .checksum: "Checksum"
        }
    }

    /// Whether it changes anything on the server (statistics, or the table itself); CHECK and CHECKSUM only read.
    public var changesServer: Bool {
        switch self {
        case .analyze, .updateHistogram, .dropHistogram, .optimize: true
        case .check, .checksum: false
        }
    }
}

/// A message a maintenance statement returned for a table.
public struct MySQLMaintenanceMessage: Hashable, Sendable, Identifiable {
    /// The table as the server names it: “shop.orders”.
    public var table: String
    /// “analyze”, “optimize”, “check”, “histogram”.
    public var operation: String
    /// “status”, “note”, “info”, “warning” or “error”.
    public var type: String
    /// “OK”, “Table does not support optimize, doing recreate + analyze instead”, “Histogram statistics created for
    /// column 'total'.”
    public var text: String
    /// The checksum, for CHECKSUM TABLE; nil otherwise, and for a table that isn’t there.
    public var checksum: String?

    public init(table: String, operation: String, type: String, text: String, checksum: String? = nil) {
        self.table = table
        self.operation = operation
        self.type = type
        self.text = text
        self.checksum = checksum
    }

    public var id: String { table + "/" + operation + "/" + type + "/" + text }

    /// The statement failed for this table.
    public var isError: Bool { type.caseInsensitiveCompare("error") == .orderedSame }
}

/// Table maintenance: ANALYZE TABLE (and histograms), OPTIMIZE TABLE, CHECK TABLE and CHECKSUM TABLE, each run on any
/// number of tables, with each table’s messages back. On Amazon Aurora they all work on the writer; a reader can only
/// check and checksum.
public enum MySQLTableMaintenance {
    typealias Admin = MySQLServerAdmin

    /// The statement for tables: `ANALYZE [NO_WRITE_TO_BINLOG] TABLE a, b`, `ANALYZE TABLE a UPDATE HISTOGRAM ON c WITH 64
    /// BUCKETS`, `OPTIMIZE …`, `CHECK TABLE a, b EXTENDED`, `CHECKSUM TABLE a EXTENDED`. `local` keeps ANALYZE and
    /// OPTIMIZE out of the binary log (so replicas don’t repeat them). On MariaDB, histograms are collected and dropped
    /// with its own statistics (`MariaDBMaintenance`).
    public static func statement(_ operation: MySQLMaintenanceOperation, tables: [RelationalObjectRef], local: Bool = false,
                                 server: MySQLServerInfo? = nil) -> String {
        let names = tables.map(Admin.quote).joined(separator: ", ")
        let binlog = local ? "NO_WRITE_TO_BINLOG " : ""
        if server?.isMariaDB == true, let statement = MariaDBMaintenance.statement(operation, names: names, binlog: binlog) { return statement }
        switch operation {
        case .analyze:
            return "ANALYZE \(binlog)TABLE \(names)"
        case .updateHistogram(let columns, let buckets):
            return "ANALYZE \(binlog)TABLE \(names) UPDATE HISTOGRAM ON " + columns.map(Admin.quote).joined(separator: ", ")
                + (buckets.map { " WITH \($0) BUCKETS" } ?? "")
        case .dropHistogram(let columns):
            return "ANALYZE \(binlog)TABLE \(names) DROP HISTOGRAM ON " + columns.map(Admin.quote).joined(separator: ", ")
        case .optimize:
            return "OPTIMIZE \(binlog)TABLE \(names)"
        case .check(let option):
            return "CHECK TABLE \(names)" + (option == .standard ? "" : " " + option.rawValue)
        case .checksum(let extended):
            return "CHECKSUM TABLE \(names)" + (extended ? " EXTENDED" : "")
        }
    }

    /// What’s wrong with running an operation, each in a sentence: no tables, histograms on more than one table or
    /// without columns, a bucket count out of range, and changes on a read-only connection or an Aurora reader.
    public static func problems(_ operation: MySQLMaintenanceOperation, tables: [RelationalObjectRef], server: MySQLServerInfo, isReadOnly: Bool = false) -> [String] {
        var problems: [String] = []
        if tables.isEmpty { problems.append("Choose at least one table.") }
        switch operation {
        case .updateHistogram(let columns, let buckets):
            if tables.count > 1 { problems.append("Histograms are made for one table at a time.") }
            if columns.isEmpty { problems.append("Choose the columns to make histograms for.") }
            if server.isMariaDB {
                if let buckets, !(1...MariaDBMaintenance.largestHistogram).contains(buckets) { problems.append(MariaDBMaintenance.sizeProblem) }
            } else if let buckets, !(1...1024).contains(buckets) {
                problems.append("A histogram has from 1 to 1,024 buckets.")
            }
        case .dropHistogram(let columns):
            if tables.count > 1 { problems.append("Histograms are dropped for one table at a time.") }
            if columns.isEmpty { problems.append("Choose the columns whose histograms to drop.") }
        default:
            break
        }
        if operation.changesServer {
            if isReadOnly { problems.append(DatabaseError.readOnly.errorDescription ?? "This connection is read-only.") }
            if server.isAurora, server.innoDBReadOnly {
                problems.append("This is an Amazon Aurora reader, which can’t change tables. Connect to the cluster’s writer endpoint to \(operation.displayName.lowercased()) them.")
            }
        }
        return problems
    }

    /// Runs an operation on tables and returns each table’s messages (CHECKSUM TABLE’s as one message per table with
    /// its checksum). Refused before sending when `problems` finds any. A table that isn’t there is a message of type
    /// “Error”, not a thrown error.
    public static func run(_ operation: MySQLMaintenanceOperation, tables: [RelationalObjectRef], local: Bool = false,
                           session: any MySQLSession) async throws -> [MySQLMaintenanceMessage] {
        let problems = problems(operation, tables: tables, server: session.server, isReadOnly: session.isReadOnly)
        if let problem = problems.first {
            if operation.changesServer, session.isReadOnly { throw DatabaseError.readOnly }
            throw DatabaseError.configuration(message: problem)
        }
        let sql = statement(operation, tables: tables, local: local, server: session.server)
        let results = try await Admin.results(sql, session: session, refusal: refusal(for: operation),
                                              options: RelationalExecuteOptions(timeout: MySQLServerAdminChange.timeout))
        let rows = results.last(where: \.hasResultSet).map { Admin.Rows($0).all } ?? []
        if case .checksum = operation {
            return rows.map { row in
                let checksum = row.text("Checksum")
                return MySQLMaintenanceMessage(table: row.string("Table"), operation: "checksum", type: checksum == nil ? "error" : "status",
                                               text: checksum == nil ? "The table isn’t there." : "OK", checksum: checksum)
            }
        }
        return rows.map { row in
            MySQLMaintenanceMessage(table: row.string("Table"), operation: row.string("Op"), type: row.string("Msg_type"), text: row.string("Msg_text"))
        }
    }

    /// The sentence for an operation the server refuses for want of a privilege.
    private static func refusal(for operation: MySQLMaintenanceOperation) -> String {
        switch operation {
        case .analyze, .updateHistogram, .dropHistogram, .optimize:
            "\(operation.displayName) needs SELECT and INSERT on the tables, which this account doesn’t have."
        case .check, .checksum:
            "\(operation.displayName) needs SELECT on the tables, which this account doesn’t have."
        }
    }
}
