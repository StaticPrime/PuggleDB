import Foundation

/// MariaDB’s table maintenance and schema health where they differ from MySQL’s. Histograms are part of MariaDB’s own
/// statistics, collected with `ANALYZE TABLE … PERSISTENT FOR COLUMNS (…) INDEXES ()` and kept in `mysql.column_stats`;
/// the size of a histogram is the `histogram_size` setting, given for the one statement with `SET STATEMENT … FOR`, and
/// collecting with a size of 0 leaves the column’s other statistics without one. `information_schema.TABLES` calls a
/// system-versioned table `SYSTEM VERSIONED` rather than `BASE TABLE`, and reads sizes afresh each time.
enum MariaDBMaintenance {
    typealias Admin = MySQLServerAdmin

    /// The largest `histogram_size`.
    static let largestHistogram = 255

    /// The statement for histograms; nil for the operations MariaDB writes as MySQL does.
    static func statement(_ operation: MySQLMaintenanceOperation, names: String, binlog: String) -> String? {
        switch operation {
        case .updateHistogram(let columns, let buckets):
            let analyze = "ANALYZE \(binlog)TABLE \(names) PERSISTENT FOR COLUMNS (" + columns.map(Admin.quote).joined(separator: ", ") + ") INDEXES ()"
            return buckets.map { "SET STATEMENT histogram_size = \($0) FOR " + analyze } ?? analyze
        case .dropHistogram(let columns):
            return "SET STATEMENT histogram_size = 0 FOR ANALYZE \(binlog)TABLE \(names) PERSISTENT FOR COLUMNS ("
                + columns.map(Admin.quote).joined(separator: ", ") + ") INDEXES ()"
        default:
            return nil
        }
    }

    /// The sentence for a histogram size MariaDB doesn’t take.
    static let sizeProblem = "MariaDB’s histogram_size goes from 1 to 255: the number of buckets for its JSON histograms, the bytes for its older kinds."

    /// The condition that keeps base tables, system-versioned ones among them.
    static func baseTables(_ column: String) -> String {
        "\(column) IN ('BASE TABLE', 'SYSTEM VERSIONED')"
    }
}
