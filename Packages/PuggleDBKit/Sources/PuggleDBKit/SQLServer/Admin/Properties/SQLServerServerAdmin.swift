import Foundation

/// What the server administration’s areas share (Server Status, security, properties, health, logs, reports, the
/// read-only topology views and Azure’s tools): quoting names and text for T-SQL, reading results by column name,
/// turning server times into dates, and saying in a sentence why something can’t be read.
///
/// The administration’s queries write every value they read in a form no setting changes: numbers as numbers, flags
/// as `CONVERT(int, …)`, GUIDs as text, and times as ISO 8601 text in UTC (`utcText(local:)` and its siblings).
enum SQLServerServerAdmin {
    // MARK: Writing T-SQL

    /// A name in brackets with `]` doubled, as T-SQL quotes any name: `[Order Details]`, `[a]]b]`.
    static func quote(_ name: String) -> String {
        "[" + ScalarText.doubling("]", in: name) + "]"
    }

    /// `[schema].[name]`, or `[name]` alone without a schema.
    static func quote(schema: String, name: String) -> String {
        schema.isEmpty ? quote(name) : quote(schema) + "." + quote(name)
    }

    /// An object’s `[schema].[name]`, without its database.
    static func quote(_ object: RelationalObjectRef) -> String {
        quote(schema: object.schema, name: object.name)
    }

    /// Unicode text as a T-SQL literal, with `'` doubled: `N'O''Brien'`, joined on where T-SQL would lose characters
    /// (`TSQLText.stringLiteral`).
    static func literal(_ text: String) -> String {
        TSQLText.stringLiteral(text)
    }

    /// `N'…'`, or `NULL` for nil.
    static func literal(_ text: String?) -> String {
        text.map(literal) ?? "NULL"
    }

    /// A number as T-SQL writes it, without grouping: `1048576`.
    static func number(_ value: Int64) -> String {
        String(value)
    }

    /// A decimal number for T-SQL, written without an exponent and without trailing zeros: `12.5`, `30`.
    static func decimal(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        if value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
        var text = String(format: "%.6f", value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    // MARK: Times

    /// T-SQL that writes a time the server keeps in its own time zone (`datetime`, `datetime2`: login times, create
    /// dates, the plan cache’s times) as UTC text in ISO 8601 form, `2026-11-29T13:45:12.123`. It moves the time by
    /// the server’s offset from UTC now, so a time on the other side of a daylight-saving change is an hour off,
    /// which SQL Server gives no way to avoid on every version. NULL stays NULL.
    static func utcText(local expression: String) -> String {
        "CONVERT(varchar(33), DATEADD(second, DATEDIFF(second, SYSDATETIME(), SYSUTCDATETIME()), \(expression)), 126)"
    }

    /// T-SQL that writes a time the server keeps in UTC (Azure’s resource statistics, audit records) as ISO 8601
    /// text.
    static func utcText(utc expression: String) -> String {
        "CONVERT(varchar(33), \(expression), 126)"
    }

    /// T-SQL that writes a `datetimeoffset` (Query Store’s times) as UTC text in ISO 8601 form.
    static func utcText(offset expression: String) -> String {
        "CONVERT(varchar(33), CONVERT(datetime2, SWITCHOFFSET(\(expression), '+00:00')), 126)"
    }

    /// T-SQL for a date as a UTC `datetime2` literal: `CONVERT(datetime2, '2026-11-29T13:45:12.123', 126)`.
    static func utcLiteral(_ date: Date) -> String {
        "CONVERT(datetime2, '\(isoText(date))', 126)"
    }

    /// T-SQL for a date as the server’s own time (the server’s offset from UTC now added), for procedures that take
    /// server times, such as the error log’s range.
    static func serverTimeLiteral(_ date: Date) -> String {
        "DATEADD(second, DATEDIFF(second, SYSUTCDATETIME(), SYSDATETIME()), \(utcLiteral(date)))"
    }

    /// A date as ISO 8601 text in UTC with milliseconds: `2026-11-29T13:45:12.123`.
    static func isoText(_ date: Date) -> String {
        let milliseconds = Int64((date.timeIntervalSince1970 * 1000).rounded(.down))
        let millisecond = Int(((milliseconds % 1000) + 1000) % 1000)
        let seconds = (milliseconds - Int64(millisecond)) / 1000
        let days = Int((seconds - ((seconds % 86_400) + 86_400) % 86_400) / 86_400)
        let time = Int(seconds - Int64(days) * 86_400)
        let (year, month, day) = civilDate(daysSince1970: days)
        func padded(_ value: Int, _ width: Int) -> String {
            let digits = String(value)
            return String(repeating: "0", count: max(width - digits.count, 0)) + digits
        }
        return padded(year, 4) + "-" + padded(month, 2) + "-" + padded(day, 2) + "T" + padded(time / 3600, 2) + ":" + padded(time / 60 % 60, 2) + ":"
            + padded(time % 60, 2) + "." + padded(millisecond, 3)
    }

    /// The date ISO 8601 text names: `2026-11-29T13:45:12.1234567`, `2026-11-29 13:45:12.123`, with an optional
    /// offset (`Z`, `+01:00`, ` -05:00`) and up to seven fractional digits. Text without an offset is taken to be
    /// `offsetSeconds` ahead of UTC (0: UTC). Nil for anything else.
    static func date(_ text: String?, offsetSeconds: Int = 0) -> Date? {
        guard let text else { return nil }
        let characters = Array(text.trimmingCharacters(in: .whitespaces).utf8)
        var index = 0
        func digits(_ count: Int) -> Int? {
            guard index + count <= characters.count else { return nil }
            var value = 0
            for _ in 0..<count {
                let character = characters[index]
                guard character >= 48, character <= 57 else { return nil }
                value = value * 10 + Int(character - 48)
                index += 1
            }
            return value
        }
        func skip(_ character: UInt8) -> Bool {
            guard index < characters.count, characters[index] == character else { return false }
            index += 1
            return true
        }
        guard let year = digits(4), skip(45), let month = digits(2), skip(45), let day = digits(2), (1...12).contains(month), (1...31).contains(day) else {
            return nil
        }
        var seconds = 0
        var fraction = 0.0
        if index < characters.count, characters[index] == 84 || characters[index] == 32 {
            index += 1
            guard let hour = digits(2), skip(58), let minute = digits(2), hour < 24, minute < 60 else { return nil }
            var second = 0
            if skip(58) {
                guard let value = digits(2), value < 60 else { return nil }
                second = value
            }
            seconds = hour * 3600 + minute * 60 + second
            if skip(46) {
                var scale = 0.1
                while index < characters.count, characters[index] >= 48, characters[index] <= 57 {
                    fraction += Double(characters[index] - 48) * scale
                    scale /= 10
                    index += 1
                }
            }
        }
        var offset = offsetSeconds
        _ = skip(32)
        if skip(90) {
            offset = 0
        } else if index < characters.count, characters[index] == 43 || characters[index] == 45 {
            let sign = characters[index] == 45 ? -1 : 1
            index += 1
            guard let hours = digits(2), skip(58), let minutes = digits(2) else { return nil }
            offset = sign * (hours * 3600 + minutes * 60)
        }
        guard index == characters.count else { return nil }
        let days = daysSince1970(year: year, month: month, day: day)
        return Date(timeIntervalSince1970: Double(days) * 86_400 + Double(seconds - offset) + fraction)
    }

    /// The proleptic Gregorian year, month and day of a day counted from 1970-01-01.
    static func civilDate(daysSince1970 days: Int) -> (year: Int, month: Int, day: Int) {
        let shifted = days + 719_468
        let era = (shifted >= 0 ? shifted : shifted - 146_096) / 146_097
        let dayOfEra = shifted - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let shiftedMonth = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * shiftedMonth + 2) / 5 + 1
        let month = shiftedMonth < 10 ? shiftedMonth + 3 : shiftedMonth - 9
        return (yearOfEra + era * 400 + (month <= 2 ? 1 : 0), month, day)
    }

    /// Days from 1970-01-01 to a proleptic Gregorian date.
    static func daysSince1970(year: Int, month: Int, day: Int) -> Int {
        let shiftedYear = month <= 2 ? year - 1 : year
        let era = (shiftedYear >= 0 ? shiftedYear : shiftedYear - 399) / 400
        let yearOfEra = shiftedYear - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    // MARK: Reading results

    /// A result’s rows, read by column name (exactly, else without regard to case).
    struct Rows {
        private let indexes: [String: Int]
        private let rows: [RelationalRow]

        init(_ result: RelationalResult) {
            var indexes: [String: Int] = [:]
            for (index, column) in result.columns.enumerated() {
                if indexes[column.name] == nil { indexes[column.name] = index }
                let folded = column.name.lowercased()
                if indexes[folded] == nil { indexes[folded] = index }
            }
            self.indexes = indexes
            rows = result.rows
        }

        var all: [Row] { rows.map { Row(indexes: indexes, values: $0) } }
        var first: Row? { rows.first.map { Row(indexes: indexes, values: $0) } }
        var isEmpty: Bool { rows.isEmpty }
    }

    /// One row of a `Rows`.
    struct Row {
        let indexes: [String: Int]
        let values: RelationalRow

        /// The column’s text: nil for NULL, and for a column the result doesn’t have.
        func text(_ column: String) -> String? {
            guard let index = indexes[column] ?? indexes[column.lowercased()], values.indices.contains(index) else { return nil }
            return values[index]
        }

        /// The column’s text, empty for NULL.
        func string(_ column: String) -> String {
            text(column) ?? ""
        }

        /// The column’s text with surrounding spaces taken off (SQL Server pads `nchar` columns), nil when empty.
        func trimmed(_ column: String) -> String? {
            guard let text = text(column)?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
            return text
        }

        /// The column’s text, which every row must have.
        func required(_ column: String) throws -> String {
            guard let text = text(column) else { throw DatabaseError.invalidReply(InvalidReplyError(field: column)) }
            return text
        }

        func int64(_ column: String) -> Int64? {
            guard let text = text(column)?.trimmingCharacters(in: .whitespaces) else { return nil }
            if let value = Int64(text) { return value }
            guard let value = Double(text), value.isFinite, abs(value) < 9.2e18 else { return nil }
            return Int64(value.rounded(.towardZero))
        }

        func int(_ column: String) -> Int? {
            int64(column).flatMap { Int(exactly: $0) }
        }

        func double(_ column: String) -> Double? {
            guard let text = text(column)?.trimmingCharacters(in: .whitespaces), let value = Double(text), value.isFinite else { return nil }
            return value
        }

        /// A flag written as 1 or 0 (or true or false); `otherwise` for NULL.
        func flag(_ column: String, otherwise: Bool = false) -> Bool {
            switch text(column)?.trimmingCharacters(in: .whitespaces).lowercased() {
            case "1"?, "true"?, "t"?, "yes"?: true
            case "0"?, "false"?, "f"?, "no"?: false
            default: otherwise
            }
        }

        /// A flag, or nil for NULL.
        func optionalFlag(_ column: String) -> Bool? {
            text(column) == nil ? nil : flag(column)
        }

        /// A time written as ISO 8601 text in UTC (`utcText`), nil for NULL. SQL Server’s “never” (`1900-01-01`) is
        /// kept as that date; callers decide what it means.
        func date(_ column: String) -> Date? {
            SQLServerServerAdmin.date(text(column))
        }

        /// The names in a `FOR JSON PATH` list of one-key objects (`[{"n":"sysadmin"},…]`), in order; empty for NULL.
        /// Names can hold any character, so lists travel as JSON rather than joined with a separator.
        func names(_ column: String, key: String = "n") -> [String] {
            guard let text = text(column), let data = text.data(using: .utf8),
                  let objects = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
            return objects.compactMap { $0[key] as? String }
        }
    }

    /// A T-SQL subquery that lists `column` of `source` as JSON objects with the key `n`, in `orderBy` order, for
    /// `Row.names`: `(SELECT r.name AS n FROM … ORDER BY r.name FOR JSON PATH)`.
    static func jsonNames(_ column: String, from source: String, orderBy: String? = nil) -> String {
        "(SELECT \(column) AS n FROM \(source) ORDER BY \(orderBy ?? column) FOR JSON PATH)"
    }

    // MARK: Running

    /// The database server-level reads run in: `master` on Azure SQL Database (whose other databases each have their
    /// own connection), else the session’s default database, whose pooled connections are already open.
    static func serverDatabase(_ session: any SQLServerSession) -> String {
        session.server.isAzureSQLDatabase ? "master" : session.defaultDatabase
    }

    /// Runs SQL on a pooled connection to `database` and gathers its results. A server error that says the login
    /// lacks a permission is thrown as `refusal` (a sentence naming what’s missing) when one is given; any other server
    /// error is thrown as the server said it.
    static func results(_ sql: String, in database: String, session: any SQLServerSession, refusal: String? = nil,
                        options: RelationalExecuteOptions = RelationalExecuteOptions()) async throws -> [RelationalResult] {
        do {
            return try await session.execute(sql, parameters: [], in: database, options: options)
        } catch let error as any RelationalServerError {
            throw translated(error, refusal: refusal)
        }
    }

    /// The rows of the last result of running SQL (see `results`).
    static func rows(_ sql: String, in database: String, session: any SQLServerSession, refusal: String? = nil) async throws -> [Row] {
        let results = try await results(sql, in: database, session: session, refusal: refusal)
        return results.last(where: \.hasResultSet).map { Rows($0).all } ?? []
    }

    /// Each result set of running SQL, as rows (see `results`).
    static func resultSets(_ sql: String, in database: String, session: any SQLServerSession, refusal: String? = nil) async throws -> [[Row]] {
        try await results(sql, in: database, session: session, refusal: refusal).filter(\.hasResultSet).map { Rows($0).all }
    }

    /// SQL Server’s error numbers that mean the login lacks a permission: 229 and 230 (on an object or a column), 262
    /// (in a database), 297 and 300 (server state), 916 (can’t reach a database), 2571 (DBCC), 6102 (KILL), 8189
    /// (the default trace), 15247 (a procedure), 15517 and 15406 (impersonation).
    static let permissionErrors: Set<Int> = [229, 230, 262, 297, 300, 916, 2571, 6102, 8189, 15247, 15406, 15517]

    /// A server error as the administration throws it: `refusal` when it’s about a permission, else as it was.
    static func translated(_ error: any RelationalServerError, refusal: String?) -> any Error {
        if let refusal, let number = error.serverMessage.number, permissionErrors.contains(number) {
            return DatabaseError.configuration(message: refusal)
        }
        return error
    }

    /// Throws `reason` as a sentence when there is one: what isn’t available on this server.
    static func require(_ reason: String?) throws {
        if let reason { throw DatabaseError.configuration(message: reason) }
    }

    // MARK: Permissions

    /// “Reading the server’s activity needs VIEW SERVER STATE, which this login doesn’t have.” Names the permission
    /// each platform uses: VIEW DATABASE STATE on Azure SQL Database, and from SQL Server 2022 the narrower VIEW
    /// SERVER PERFORMANCE STATE, which VIEW SERVER STATE includes.
    static func stateRefusal(_ action: String, server: SQLServerServerInfo) -> String {
        let permission: String
        if server.isAzureSQLDatabase {
            permission = "VIEW DATABASE STATE"
        } else if server.majorVersion >= 16 || server.isManagedInstance {
            permission = "VIEW SERVER PERFORMANCE STATE (or VIEW SERVER STATE)"
        } else {
            permission = "VIEW SERVER STATE"
        }
        return "\(action) needs \(permission), which this login doesn’t have."
    }

    /// “Reading logins needs <permission>, which this login doesn’t have.”
    static func refusal(_ action: String, needs permission: String) -> String {
        "\(action) needs \(permission), which this login doesn’t have."
    }

    /// The sentence for what Azure SQL Database doesn’t have: “Azure SQL Database doesn’t have an error log.”
    static func notOnAzureSQLDatabase(_ what: String) -> String {
        "Azure SQL Database doesn’t have \(what)."
    }

    /// The product’s name for a sentence: “SQL Server 2019”, “Azure SQL Managed Instance”.
    static func productName(_ server: SQLServerServerInfo) -> String {
        server.engineEdition.isCloud ? server.engineEdition.displayName : SQLServerServerInfo.productName(server.majorVersion)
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

    /// Hex text for bytes the server sent as `0x…` (or plain hex), upper case with the prefix: `0x0A1B`.
    static func hex(_ text: String?) -> String? {
        guard var text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        if text.hasPrefix("0x") || text.hasPrefix("0X") { text.removeFirst(2) }
        guard text.utf8.allSatisfy(SQLServerQueryText.isHexDigit) else { return nil }
        return "0x" + text.uppercased()
    }
}
