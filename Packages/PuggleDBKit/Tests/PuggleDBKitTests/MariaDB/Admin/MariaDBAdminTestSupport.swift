import Foundation
@testable import PuggleDBKit

/// MariaDB servers and rows for MariaDB’s administration suites.
enum MariaDBAdminTest {
    /// MariaDB 10.11 with the Performance Schema and the binary log on.
    static let maria1011 = MySQLServerInfo(versionString: "10.11.20-MariaDB-log", version: MySQLVersion(major: 10, minor: 11, patch: 20), flavor: .mariaDB,
                                           connectionID: 7, hostName: "box", sqlMode: "STRICT_TRANS_TABLES", currentUser: "admin@%")
    /// MariaDB 12.3 with both off.
    static let maria123 = MySQLServerInfo(versionString: "12.3.4-MariaDB", version: MySQLVersion(major: 12, minor: 3, patch: 4), flavor: .mariaDB,
                                          connectionID: 7, hostName: "box", sqlMode: "STRICT_TRANS_TABLES", currentUser: "admin@%", performanceSchema: false)
    /// Amazon RDS for MariaDB 10.11.
    static let rds = MySQLServerInfo(versionString: "10.11.15-MariaDB-log", version: MySQLVersion(major: 10, minor: 11, patch: 15), flavor: .mariaDB,
                                     connectionID: 7, hostName: "ip-10-0-1-5", sqlMode: "STRICT_TRANS_TABLES", currentUser: "admin@%", isAmazonRDS: true)

    /// A result row, by column name.
    static func row(_ pairs: KeyValuePairs<String, String?>) -> MySQLServerAdmin.Row {
        let names = pairs.map(\.key)
        var indexes: [String: Int] = [:]
        for (index, name) in names.enumerated() {
            if indexes[name] == nil { indexes[name] = index }
            if indexes[name.lowercased()] == nil { indexes[name.lowercased()] = index }
        }
        return MySQLServerAdmin.Row(names: names, indexes: indexes, values: pairs.map(\.value))
    }
}
