import Foundation

/// What MySQL’s administration areas share (accounts, server activity, variables, InnoDB, top queries, logs,
/// maintenance, schema health and replication): quoting names and text for MySQL, reading results by column name,
/// running reads with a sentence for each privilege they need, and the sentences for what Amazon Aurora doesn’t allow.
///
/// The administration’s queries write every value in a form no session setting changes: numbers as numbers, flags as
/// 0 or 1, times as seconds since 1970 (`UNIX_TIMESTAMP`, which reads the session’s time zone back out), and binary
/// columns (`mysql.slow_log.sql_text`, `mysql.user.x509_issuer`) converted to text with `CONVERT(… USING utf8mb4)`.
enum MySQLServerAdmin {
    // MARK: Writing SQL

    /// A name in backticks with backticks doubled, as MySQL quotes any identifier whatever `sql_mode` says:
    /// `` `order items` ``, `` `a``b` ``.
    static func quote(_ name: String) -> String {
        MySQLQuoting.name(name)
    }

    /// `` `database`.`name` ``, or `` `name` `` alone without a database.
    static func quote(database: String, name: String) -> String {
        MySQLQuoting.name(name, in: database)
    }

    /// A table’s `` `database`.`name` ``. MySQL has no schemas inside a database, so the reference’s schema is ignored.
    static func quote(_ object: RelationalObjectRef) -> String {
        quote(database: object.database, name: object.name)
    }

    /// Whether string literals must be written without backslash escapes: the session’s `sql_mode` has
    /// `NO_BACKSLASH_ESCAPES`, so a backslash stands for itself.
    static func noBackslashEscapes(_ server: MySQLServerInfo) -> Bool {
        server.sqlMode.uppercased().split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces) == "NO_BACKSLASH_ESCAPES" }
    }

    /// Text as a MySQL string literal that means exactly this text in the session’s `sql_mode`: quotes doubled, and
    /// backslashes doubled unless backslashes aren’t escapes there. `'O''Brien'`.
    static func literal(_ text: String, server: MySQLServerInfo) -> String {
        literal(text, noBackslashEscapes: noBackslashEscapes(server))
    }

    /// Text as a MySQL string literal: quotes doubled, and backslashes doubled when they are escapes. A NUL byte, which
    /// MySQL’s string literals can’t hold without an escape, is written `\0` when escapes are on.
    static func literal(_ text: String, noBackslashEscapes: Bool) -> String {
        MySQLQuoting.string(text, backslashEscapes: !noBackslashEscapes)
    }

    /// A number as MySQL writes it, without grouping.
    static func number(_ value: Int) -> String {
        String(value)
    }

    // MARK: Reading results

    /// A result’s rows, read by column name (exactly, else without regard to case).
    struct Rows {
        private let names: [String]
        private let indexes: [String: Int]
        private let rows: [RelationalRow]

        init(_ result: RelationalResult) {
            var indexes: [String: Int] = [:]
            for (index, column) in result.columns.enumerated() {
                if indexes[column.name] == nil { indexes[column.name] = index }
                let folded = column.name.lowercased()
                if indexes[folded] == nil { indexes[folded] = index }
            }
            names = result.columns.map(\.name)
            self.indexes = indexes
            rows = result.rows
        }

        /// Every row.
        var all: [Row] { rows.map { Row(names: names, indexes: indexes, values: $0) } }
        /// The first row, if there is one.
        var first: Row? { rows.first.map { Row(names: names, indexes: indexes, values: $0) } }
    }

    /// One row of a `Rows`.
    struct Row {
        /// The result’s column names, as the server wrote them, in order.
        let names: [String]
        let indexes: [String: Int]
        let values: RelationalRow

        /// Every column that isn’t NULL, by the name the server wrote (the first of repeated names).
        var dictionary: [String: String] {
            var result: [String: String] = [:]
            for (index, name) in names.enumerated() where result[name] == nil && values.indices.contains(index) {
                if let value = values[index] { result[name] = value }
            }
            return result
        }

        /// The column’s text: nil for NULL, and for a column the result doesn’t have.
        func text(_ column: String) -> String? {
            guard let index = indexes[column] ?? indexes[column.lowercased()], values.indices.contains(index) else { return nil }
            return values[index]
        }

        /// The column’s text, empty for NULL.
        func string(_ column: String) -> String {
            text(column) ?? ""
        }

        /// The column’s text with spaces taken off its ends, nil when that leaves nothing.
        func trimmed(_ column: String) -> String? {
            guard let text = text(column)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return text
        }

        /// The column’s text, which every row must have.
        func required(_ column: String) throws -> String {
            guard let text = text(column) else { throw DatabaseError.invalidReply(InvalidReplyError(field: column)) }
            return text
        }

        /// A whole number; a decimal is cut toward zero, and anything beyond 64 bits is nil.
        func int64(_ column: String) -> Int64? {
            guard let text = text(column)?.trimmingCharacters(in: .whitespaces) else { return nil }
            if let value = Int64(text) { return value }
            guard let value = Double(text), value.isFinite, abs(value) < 9.2e18 else { return nil }
            return Int64(value.rounded(.towardZero))
        }

        func int(_ column: String) -> Int? {
            int64(column).flatMap { Int(exactly: $0) }
        }

        /// An unsigned whole number, exactly: BIGINT UNSIGNED values beyond `Int64.max` included.
        func uint64(_ column: String) -> UInt64? {
            guard let text = text(column)?.trimmingCharacters(in: .whitespaces) else { return nil }
            if let value = UInt64(text) { return value }
            guard let value = Double(text), value.isFinite, value >= 0, value < 1.8e19 else { return nil }
            return UInt64(value.rounded(.towardZero))
        }

        func double(_ column: String) -> Double? {
            guard let text = text(column)?.trimmingCharacters(in: .whitespaces), let value = Double(text), value.isFinite else { return nil }
            return value
        }

        /// A flag written as 1 or 0, Y or N, ON or OFF, YES or NO, or true or false; `otherwise` for NULL and anything
        /// else.
        func flag(_ column: String, otherwise: Bool = false) -> Bool {
            MySQLServerAdmin.flag(text(column)) ?? otherwise
        }

        /// A flag, or nil for NULL.
        func optionalFlag(_ column: String) -> Bool? {
            MySQLServerAdmin.flag(text(column))
        }

        /// A time written as seconds since 1970 (`UNIX_TIMESTAMP(…)`), nil for NULL and for 0, which MySQL writes for a
        /// time it can’t convert.
        func date(_ column: String) -> Date? {
            guard let seconds = double(column), seconds > 0 else { return nil }
            return Date(timeIntervalSince1970: seconds)
        }
    }

    /// A flag as MySQL writes one in a result or a setting: 1 or 0, Y or N, ON or OFF, YES or NO, true or false. Nil for
    /// anything else.
    static func flag(_ text: String?) -> Bool? {
        switch text?.trimmingCharacters(in: .whitespaces).uppercased() {
        case "1"?, "Y"?, "ON"?, "YES"?, "TRUE"?: true
        case "0"?, "N"?, "OFF"?, "NO"?, "FALSE"?: false
        default: nil
        }
    }

    // MARK: Running

    /// MySQL’s error numbers that mean the account lacks a privilege: 1044 (a database), 1142 (a table), 1143 (a
    /// column), 1227 (a server privilege, which Aurora’s master user gets for `SET GLOBAL`), 1370 (a routine), 3530 (a role
    /// or privilege it may not grant) and 3630 (the privileges SET PERSIST_ONLY takes).
    static let privilegeErrors: Set<Int> = [1044, 1142, 1143, serverPrivilegeError, 1370, 3530, 3630]

    /// 1227: the account lacks a server privilege, which MySQL’s message names.
    static let serverPrivilegeError = 1227

    /// 1146: a table that isn’t there (a `performance_schema` or `sys` table a server’s version doesn’t have).
    static let missingTableError = 1146
    /// 1049: a database that isn’t there (the `sys` schema on a server without it).
    static let unknownDatabaseError = 1049
    /// 1305: a procedure that isn’t there (Aurora’s `mysql.rds_…` procedures on another server).
    static let missingProcedureError = 1305

    /// The error number a server error carries, from MySQL’s own errors and the shared ones alike.
    static func number(of error: any Error) -> Int? {
        (error as? any RelationalServerError)?.serverMessage.number
    }

    /// Runs SQL on a pooled connection to `database` (none for `""`) and gathers its results. A server error that says
    /// the account lacks a privilege is thrown as `refusal` (a sentence naming what’s missing) when one is given; any
    /// other server error is thrown as the server said it.
    static func results(_ sql: String, in database: String = "", session: any MySQLSession, refusal: String? = nil,
                        options: RelationalExecuteOptions = RelationalExecuteOptions()) async throws -> [RelationalResult] {
        do {
            return try await session.execute(sql, parameters: [], in: database, options: options)
        } catch let error as any RelationalServerError {
            throw translated(error, refusal: refusal)
        }
    }

    /// The rows of the last result set of running SQL (see `results`): a `CALL` ends with a count after its rows, so
    /// the last result with columns is the one read.
    static func rows(_ sql: String, in database: String = "", session: any MySQLSession, refusal: String? = nil) async throws -> [Row] {
        let results = try await results(sql, in: database, session: session, refusal: refusal)
        return results.last(where: \.hasResultSet).map { Rows($0).all } ?? []
    }

    /// Each result set of running SQL, as rows (see `results`).
    static func resultSets(_ sql: String, in database: String = "", session: any MySQLSession, refusal: String? = nil) async throws -> [[Row]] {
        try await results(sql, in: database, session: session, refusal: refusal).filter(\.hasResultSet).map { Rows($0).all }
    }

    /// A server error as the administration throws it: `refusal` when it’s about a privilege, else as it was.
    static func translated(_ error: any RelationalServerError, refusal: String?) -> any Error {
        if let refusal, let number = error.serverMessage.number, privilegeErrors.contains(number) {
            return DatabaseError.configuration(message: refusal)
        }
        return error
    }

    /// Throws `reason` as a sentence when there is one: what isn’t available on this server.
    static func require(_ reason: String?) throws {
        if let reason { throw DatabaseError.configuration(message: reason) }
    }

    // MARK: Sentences

    /// “Reading accounts needs SELECT on the mysql system schema, which this account doesn’t have.”
    static func refusal(_ action: String, needs privilege: String) -> String {
        "\(action) needs \(privilege), which this account doesn’t have."
    }

    /// Why a Performance Schema feature can’t be read on this server, or nil when it can: the Performance Schema is off
    /// (on Aurora, the instance’s parameter group turns it on; it needs a reboot either way).
    static func performanceSchemaRefusal(_ what: String, server: MySQLServerInfo) -> String? {
        guard !server.performanceSchema else { return nil }
        if server.isAurora {
            return "The Performance Schema is off on this instance, so \(what) can’t be read. Turn performance_schema on in the instance’s DB parameter group in Amazon RDS, then reboot the instance."
        }
        if server.isMariaDB { return MariaDBAdmin.performanceSchemaOff(what, server: server) }
        return "The Performance Schema is off on this server, so \(what) can’t be read. Start the server with performance_schema turned on."
    }

    /// The product’s name for a sentence: “Amazon Aurora”, “MySQL 8.4”, “MariaDB 10.11”.
    static func productName(_ server: MySQLServerInfo) -> String {
        if server.isMariaDB { return "MariaDB \(server.version.major).\(server.version.minor)" }
        return server.isAurora ? "Amazon Aurora" : "MySQL \(server.version.major).\(server.version.minor)"
    }

    /// “a”, “a and b”, “a, b and c” (or another conjunction: “a, b or c”).
    static func list(_ items: [String], conjunction: String = "and") -> String {
        guard items.count > 1, let last = items.last else { return items.first ?? "" }
        return items.dropLast().joined(separator: ", ") + " \(conjunction) " + last
    }

    /// `values` without repeats, in their first order.
    static func unique(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.filter { seen.insert($0).inserted }
    }

    /// The system databases, which health checks leave out unless asked: `mysql`, `sys`, `performance_schema` and
    /// `information_schema`.
    static let systemDatabases = ["mysql", "sys", "performance_schema", "information_schema"]

    /// A SQL condition that keeps `column` to one database, or out of the system databases when `database` is nil.
    static func databaseFilter(_ column: String, database: String?, server: MySQLServerInfo) -> String {
        if let database { return "\(column) = \(literal(database, server: server))" }
        return "\(column) NOT IN (" + systemDatabases.map { literal($0, server: server) }.joined(separator: ", ") + ")"
    }
}
