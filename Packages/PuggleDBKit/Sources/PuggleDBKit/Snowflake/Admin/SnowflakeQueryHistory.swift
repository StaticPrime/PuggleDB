import Foundation

/// What Query History looks for: a time range (within the last 7 days, as Snowflake keeps it there), and a user, a
/// warehouse or a session (each read with its own table function), a status, text in the statement, and how many.
public struct SnowflakeQueryHistoryFilter: Hashable, Sendable {
    /// When the queries ended (running ones have no end, and come with any range that has none).
    public enum Range: Hashable, Sendable {
        case lastHour, last24Hours, last7Days
        /// Between two times; queries still running aren't in it.
        case between(Date, Date)

        public var title: String {
            switch self {
            case .lastHour: "Last Hour"
            case .last24Hours: "Last 24 Hours"
            case .last7Days: "Last 7 Days"
            case .between: "Between…"
            }
        }
    }

    /// The statuses a filter keeps.
    public enum Status: String, CaseIterable, Hashable, Sendable {
        case any, running, succeeded, failed

        public var title: String {
            switch self {
            case .any: "Any Status"
            case .running: "Running or Waiting"
            case .succeeded: "Succeeded"
            case .failed: "Failed"
            }
        }

        /// EXECUTION_STATUS's words for it; empty for any.
        var executionStatuses: [String] {
            switch self {
            case .any: []
            case .running: SnowflakeQueryRecord.runningStatuses
            case .succeeded: ["SUCCESS"]
            case .failed: ["FAILED_WITH_ERROR", "FAILED_WITH_INCIDENT"]
            }
        }
    }

    public var range: Range = .last24Hours
    /// A user's name as Snowflake keeps it; empty for every user the role may see.
    public var user = ""
    /// A warehouse's name; empty for every warehouse.
    public var warehouse = ""
    /// A session's number; empty for every session.
    public var session = ""
    public var status: Status = .any
    /// Text the statement contains, case ignored; empty for any.
    public var text = ""
    /// How many queries at most, from 1 to 10,000.
    public var limit = 100

    public init() {}

    /// Why the filter can't be read, in a sentence; nil when it can.
    public var problem: String? {
        if !session.trimmingCharacters(in: .whitespaces).isEmpty, UInt64(session.trimmingCharacters(in: .whitespaces)) == nil {
            return "A session is a number, as Query History lists it."
        }
        if !(1...SnowflakeQueryHistory.maxLimit).contains(limit) { return "Show from 1 to 10,000 queries." }
        if case .between(let start, let end) = range {
            if end <= start { return "The range ends before it starts." }
            if start < Date().addingTimeInterval(-7 * 86_400) { return "Snowflake keeps this history for 7 days: start within them." }
        }
        return nil
    }
}

/// A query as Snowflake's query history lists it.
public struct SnowflakeQueryRecord: Hashable, Sendable, Identifiable {
    /// EXECUTION_STATUS's words for a query not done yet.
    static let runningStatuses = ["RUNNING", "QUEUED", "BLOCKED", "RESUMING_WAREHOUSE"]

    public var queryID: String
    public var text: String
    public var database: String
    public var schema: String
    /// SELECT, INSERT, CREATE_TABLE…
    public var queryType: String
    /// The session's number.
    public var sessionID: String
    public var user: String
    public var role: String
    public var warehouse: String
    public var warehouseSize: String
    /// EXECUTION_STATUS, in capitals: RUNNING, QUEUED, BLOCKED, RESUMING_WAREHOUSE, SUCCESS, FAILED_WITH_ERROR…
    public var status: String
    public var errorCode: String
    public var errorMessage: String
    public var startTime: Date?
    public var endTime: Date?
    /// Milliseconds.
    public var elapsedMs: Double?
    public var compilationMs: Double?
    public var executionMs: Double?
    /// Waiting for the warehouse: being provisioned or repaired, or busy with other queries.
    public var queuedMs: Double?
    /// Waiting for another transaction's lock.
    public var blockedMs: Double?
    public var bytesScanned: Int64?
    public var rowsProduced: Int64?
    public var queryTag: String

    public var id: String { queryID }

    public init(queryID: String, text: String = "", database: String = "", schema: String = "", queryType: String = "", sessionID: String = "",
                user: String = "", role: String = "", warehouse: String = "", warehouseSize: String = "", status: String = "SUCCESS", errorCode: String = "",
                errorMessage: String = "", startTime: Date? = nil, endTime: Date? = nil, elapsedMs: Double? = nil, compilationMs: Double? = nil,
                executionMs: Double? = nil, queuedMs: Double? = nil, blockedMs: Double? = nil, bytesScanned: Int64? = nil, rowsProduced: Int64? = nil,
                queryTag: String = "") {
        self.queryID = queryID
        self.text = text
        self.database = database
        self.schema = schema
        self.queryType = queryType
        self.sessionID = sessionID
        self.user = user
        self.role = role
        self.warehouse = warehouse
        self.warehouseSize = warehouseSize
        self.status = status
        self.errorCode = errorCode
        self.errorMessage = errorMessage
        self.startTime = startTime
        self.endTime = endTime
        self.elapsedMs = elapsedMs
        self.compilationMs = compilationMs
        self.executionMs = executionMs
        self.queuedMs = queuedMs
        self.blockedMs = blockedMs
        self.bytesScanned = bytesScanned
        self.rowsProduced = rowsProduced
        self.queryTag = queryTag
    }

    /// Not done yet: running, queued, blocked, or waiting for its warehouse to start.
    public var isRunning: Bool { Self.runningStatuses.contains(status) }

    public var hasFailed: Bool { status.hasPrefix("FAILED") }

    /// "Running", "Queued", "Blocked", "Starting warehouse", "Succeeded", "Failed", "Failed (incident)".
    public var statusTitle: String {
        switch status {
        case "RUNNING": "Running"
        case "QUEUED": "Queued"
        case "BLOCKED": "Blocked"
        case "RESUMING_WAREHOUSE": "Starting warehouse"
        case "SUCCESS": "Succeeded"
        case "FAILED_WITH_ERROR": "Failed"
        case "FAILED_WITH_INCIDENT": "Failed (incident)"
        default: status.isEmpty ? "" : status.prefix(1) + status.dropFirst().lowercased().replacingOccurrences(of: "_", with: " ")
        }
    }

    /// How long it ran, or has run: its elapsed time, else from its start to its end (or `now`).
    public func elapsedSeconds(now: Date = Date()) -> Double? {
        if let elapsedMs, elapsedMs > 0 || !isRunning { return elapsedMs / 1000 }
        guard let startTime else { return nil }
        return max((endTime ?? now).timeIntervalSince(startTime), 0)
    }

    /// The statement on one line, its runs of white space as single spaces.
    public var oneLineText: String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// Snowflake's query history, through each database's INFORMATION_SCHEMA table functions (QUERY_HISTORY, and its
/// _BY_USER, _BY_WAREHOUSE and _BY_SESSION forms), which run on the session's warehouse: so they're read only when
/// the person asks. Running queries are the history's ones not done yet; SYSTEM$CANCEL_QUERY stops one.
public enum SnowflakeQueryHistory {
    /// The most a table function gives.
    public static let maxLimit = 10_000

    /// The columns read, in order.
    public static let columns = ["QUERY_ID", "QUERY_TEXT", "DATABASE_NAME", "SCHEMA_NAME", "QUERY_TYPE", "SESSION_ID", "USER_NAME", "ROLE_NAME",
                                 "WAREHOUSE_NAME", "WAREHOUSE_SIZE", "EXECUTION_STATUS", "ERROR_CODE", "ERROR_MESSAGE", "START_TIME", "END_TIME",
                                 "TOTAL_ELAPSED_TIME", "COMPILATION_TIME", "EXECUTION_TIME", "QUEUED_PROVISIONING_TIME", "QUEUED_REPAIR_TIME",
                                 "QUEUED_OVERLOAD_TIME", "TRANSACTION_BLOCKED_TIME", "BYTES_SCANNED", "ROWS_PRODUCED", "QUERY_TAG"]

    /// The query reading the history a filter asks for, through `database`'s INFORMATION_SCHEMA (any database the role
    /// may use: the history is the account's), newest first. Times are written in `timeZone`, with their offset.
    public static func sql(_ filter: SnowflakeQueryHistoryFilter, database: String, timeZone: TimeZone = .current) -> String {
        let user = filter.user.trimmingCharacters(in: .whitespaces)
        let warehouse = filter.warehouse.trimmingCharacters(in: .whitespaces)
        let session = filter.session.trimmingCharacters(in: .whitespaces)
        var function = "QUERY_HISTORY"
        var arguments: [String] = []
        var conditions: [String] = []
        if !session.isEmpty {
            function = "QUERY_HISTORY_BY_SESSION"
            arguments.append("SESSION_ID => \(UInt64(session).map(String.init) ?? "0")")
        } else if !user.isEmpty {
            function = "QUERY_HISTORY_BY_USER"
            arguments.append("USER_NAME => " + SnowflakeNames.literal(user))
        } else if !warehouse.isEmpty {
            function = "QUERY_HISTORY_BY_WAREHOUSE"
            arguments.append("WAREHOUSE_NAME => " + SnowflakeNames.literal(warehouse))
        }
        if !session.isEmpty, !user.isEmpty { conditions.append("USER_NAME = " + SnowflakeNames.literal(user)) }
        if function != "QUERY_HISTORY_BY_WAREHOUSE", !warehouse.isEmpty { conditions.append("WAREHOUSE_NAME = " + SnowflakeNames.literal(warehouse)) }
        switch filter.range {
        case .lastHour: arguments.append("END_TIME_RANGE_START => DATEADD('HOUR', -1, CURRENT_TIMESTAMP())")
        case .last24Hours: arguments.append("END_TIME_RANGE_START => DATEADD('HOUR', -24, CURRENT_TIMESTAMP())")
        case .last7Days: arguments.append("END_TIME_RANGE_START => DATEADD('DAY', -7, CURRENT_TIMESTAMP())")
        case .between(let start, let end):
            arguments.append("END_TIME_RANGE_START => " + timestamp(start, in: timeZone, as: "TIMESTAMP_LTZ"))
            arguments.append("END_TIME_RANGE_END => " + timestamp(end, in: timeZone, as: "TIMESTAMP_LTZ"))
        }
        let statuses = filter.status.executionStatuses
        if !statuses.isEmpty { conditions.append("UPPER(EXECUTION_STATUS) IN (" + statuses.map(SnowflakeNames.literal).joined(separator: ", ") + ")") }
        let text = filter.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { conditions.append("CONTAINS(LOWER(QUERY_TEXT), LOWER(\(SnowflakeNames.literal(text))))") }
        let limit = min(max(filter.limit, 1), maxLimit)
        // The function keeps its RESULT_LIMIT newest queries before the conditions pick from them: with conditions, it
        // reads as many as it can, and LIMIT keeps the newest that match.
        arguments.append("RESULT_LIMIT => \(conditions.isEmpty ? limit : maxLimit)")
        return select(function: function, arguments: arguments, database: database, conditions: conditions, order: "START_TIME DESC", limit: limit)
    }

    /// The query reading the queries running, queued or blocked now (the history's ones not done), oldest first.
    public static func runningSQL(database: String) -> String {
        select(function: "QUERY_HISTORY", arguments: ["RESULT_LIMIT => \(maxLimit)"], database: database,
               conditions: ["UPPER(EXECUTION_STATUS) IN (" + SnowflakeQueryRecord.runningStatuses.map(SnowflakeNames.literal).joined(separator: ", ") + ")"],
               order: "START_TIME", limit: nil)
    }

    private static func select(function: String, arguments: [String], database: String, conditions: [String], order: String, limit: Int?) -> String {
        let schema = database.isEmpty ? "INFORMATION_SCHEMA" : SnowflakeNames.quoted(database) + ".INFORMATION_SCHEMA"
        var sql = "SELECT " + columns.joined(separator: ", ") + "\nFROM TABLE(\(schema).\(function)(" + arguments.joined(separator: ", ") + "))"
        if !conditions.isEmpty { sql += "\nWHERE " + conditions.joined(separator: "\n  AND ") }
        sql += "\nORDER BY " + order
        if let limit { sql += "\nLIMIT \(limit)" }
        return sql
    }

    /// Stops a running query, from any session the role may stop: SYSTEM$CANCEL_QUERY.
    public static func cancelSQL(queryID: String) -> String {
        "SELECT SYSTEM$CANCEL_QUERY(" + SnowflakeNames.literal(queryID) + ")"
    }

    /// A time as SQL writes it: `TO_TIMESTAMP_LTZ('2026-12-06 09:30:00.000 -08:00', 'YYYY-MM-DD HH24:MI:SS.FF3 TZH:TZM')`, read
    /// the same whatever the session's input formats.
    static func timestamp(_ date: Date, in timeZone: TimeZone, as type: String) -> String {
        "TO_\(type)(" + SnowflakeNames.literal(text(of: date, in: timeZone)) + ", 'YYYY-MM-DD HH24:MI:SS.FF3 TZH:TZM')"
    }

    /// "2026-12-06 09:30:00.000 -08:00".
    static func text(of date: Date, in timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        // Whole seconds from the time rounded to the millisecond, so a fraction never reads as 249 for .25.
        let total = Int64((date.timeIntervalSince1970 * 1000).rounded())
        let seconds = total >= 0 ? total / 1000 : (total - 999) / 1000
        let millis = Int(total - seconds * 1000)
        let whole = Date(timeIntervalSince1970: Double(seconds))
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: whole)
        let offset = timeZone.secondsFromGMT(for: whole) / 60
        func two(_ value: Int?) -> String { String(format: "%02d", value ?? 0) }
        return String(format: "%04d", parts.year ?? 1970) + "-" + two(parts.month) + "-" + two(parts.day) + " " + two(parts.hour) + ":" + two(parts.minute)
            + ":" + two(parts.second) + "." + String(format: "%03d", millis) + " " + (offset < 0 ? "-" : "+") + two(abs(offset) / 60) + ":" + two(abs(offset) % 60)
    }

    // MARK: Reading

    /// The queries in a result of `sql` or `runningSQL`.
    public static func records(from result: RelationalResult) -> [SnowflakeQueryRecord] {
        let index = Dictionary(result.columns.enumerated().map { ($1.name.uppercased(), $0) }, uniquingKeysWith: { first, _ in first })
        return result.rows.compactMap { row in
            func text(_ column: String) -> String {
                guard let at = index[column], row.indices.contains(at) else { return "" }
                return row[at] ?? ""
            }
            func number(_ column: String) -> Double? { Double(text(column).trimmingCharacters(in: .whitespaces)) }
            func integer(_ column: String) -> Int64? { number(column).map { Int64($0) } }
            let id = text("QUERY_ID")
            guard !id.isEmpty else { return nil }
            let queued = ["QUEUED_PROVISIONING_TIME", "QUEUED_REPAIR_TIME", "QUEUED_OVERLOAD_TIME"].compactMap(number)
            return SnowflakeQueryRecord(
                queryID: id, text: text("QUERY_TEXT"), database: text("DATABASE_NAME"), schema: text("SCHEMA_NAME"), queryType: text("QUERY_TYPE"),
                sessionID: text("SESSION_ID"), user: text("USER_NAME"), role: text("ROLE_NAME"), warehouse: text("WAREHOUSE_NAME"),
                warehouseSize: text("WAREHOUSE_SIZE"), status: text("EXECUTION_STATUS").uppercased(), errorCode: text("ERROR_CODE"),
                errorMessage: text("ERROR_MESSAGE"), startTime: date(text("START_TIME")), endTime: date(text("END_TIME")),
                elapsedMs: number("TOTAL_ELAPSED_TIME"), compilationMs: number("COMPILATION_TIME"), executionMs: number("EXECUTION_TIME"),
                queuedMs: queued.isEmpty ? nil : queued.reduce(0, +), blockedMs: number("TRANSACTION_BLOCKED_TIME"), bytesScanned: integer("BYTES_SCANNED"),
                rowsProduced: integer("ROWS_PRODUCED"), queryTag: text("QUERY_TAG"))
        }
    }

    /// The history a filter asks for. It runs on the session's warehouse.
    public static func read(_ filter: SnowflakeQueryHistoryFilter, database: String, on session: any RelationalSession) async throws -> [SnowflakeQueryRecord] {
        records(from: try await session.query(sql(filter, database: database), in: ""))
    }

    /// The queries not done yet, but the one reading them. It runs on the session's warehouse.
    public static func running(database: String, on session: any RelationalSession) async throws -> [SnowflakeQueryRecord] {
        let sql = runningSQL(database: database)
        return records(from: try await session.query(sql, in: "")).filter { $0.text != sql }
    }

    /// What SYSTEM$CANCEL_QUERY said ("query [01b…] terminated.").
    public static func cancel(queryID: String, on session: any RelationalSession) async throws -> String {
        let result = try await session.query(cancelSQL(queryID: queryID), in: "")
        return (result.rows.first?.first ?? nil) ?? ""
    }

    /// A time Snowflake wrote (`2026-12-06 09:30:00.123 -08:00`, or without an offset in UTC); nil for anything else.
    public static func date(_ text: String) -> Date? {
        guard !text.isEmpty, let parts = SnowflakeTemporal.timestamp(text) else { return nil }
        let days = SnowflakeTemporal.daysFromCivil(parts.date)
        let seconds = days * 86_400 + parts.time.hour * 3600 + parts.time.minute * 60 + parts.time.second - (parts.offsetMinutes ?? 0) * 60
        let fraction = Double("0." + (parts.time.fraction.isEmpty ? "0" : parts.time.fraction)) ?? 0
        return Date(timeIntervalSince1970: Double(seconds) + fraction)
    }
}
