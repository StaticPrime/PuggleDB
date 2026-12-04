import Foundation

// MARK: Errors

/// Why one of SQL Server’s server tools (backups and restores, the server’s files, database tasks, SQL Server Agent,
/// Extended Events, Query Store) couldn’t do what was asked, as a sentence the app shows as it is.
public struct SQLServerToolsError: Error, Hashable, Sendable, LocalizedError {
    /// What kind of problem it is.
    public enum Kind: String, Hashable, Sendable {
        /// The server doesn’t have the feature: Azure SQL Database has no SQL Server Agent, Express has no compression.
        case unavailable
        /// The login may not do it.
        case notPermitted
        /// What was asked about isn’t there (any more): a job, an event session, a backup file.
        case notFound
        /// What was asked for can’t be done as it is: a log backup of a database in the simple recovery model.
        case invalid
        /// The server refused or failed it; `serverMessage` holds what it said.
        case failed
    }

    /// What kind of problem it is.
    public var kind: Kind
    /// The sentence the app shows.
    public var message: String
    /// What the server said, when the server refused it.
    public var serverMessage: RelationalMessage?

    public init(_ kind: Kind, _ message: String, serverMessage: RelationalMessage? = nil) {
        self.kind = kind
        self.message = message
        self.serverMessage = serverMessage
    }

    /// The sentence the app shows.
    public var errorDescription: String? { message }
}

/// Turns the server’s refusals into sentences about what was being done.
enum AdminDataFailure {
    /// Error numbers that mean the login lacks a permission.
    static let permissionNumbers: Set<Int> = [229, 230, 262, 297, 300, 916, 14_260, 15_247]
    /// Error numbers that mean an object, procedure or view isn’t there (or can’t be seen).
    static let missingNumbers: Set<Int> = [208, 1088, 2812, 14_262, 15_151]
    /// Error numbers that mean the server doesn’t take the statement at all: Azure SQL Database’s refusals of `USE`, of
    /// other databases’ names and of options its version doesn’t have.
    static let unsupportedNumbers: Set<Int> = [40_508, 40_515, 40_517]

    /// Runs `body`, turning a server error into a sentence about `action` ("read SQL Server Agent’s jobs"); `permission`
    /// says what the login needs ("a sysadmin or a member of msdb’s SQLAgentReaderRole"). Timeouts, cancellation and
    /// lost connections go through as they are.
    static func explaining<T: Sendable>(_ action: String, permission: String? = nil, _ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let error as any RelationalServerError where !error.isTimeout {
            throw sentence(for: error.serverMessage, action: action, permission: permission)
        }
    }

    /// The sentence for one of the server’s error messages, about `action`.
    static func sentence(for message: RelationalMessage, action: String, permission: String? = nil) -> SQLServerToolsError {
        let number = message.number ?? Int(message.code) ?? 0
        if permissionNumbers.contains(number) {
            let needs = permission.map { " It needs to be \($0)." } ?? ""
            return SQLServerToolsError(.notPermitted, "Your login isn’t allowed to \(action).\(needs) The server said: \(message.message)", serverMessage: message)
        }
        if unsupportedNumbers.contains(number) {
            return SQLServerToolsError(.unavailable, "This server can’t \(action): \(message.message)", serverMessage: message)
        }
        if missingNumbers.contains(number) {
            return SQLServerToolsError(.notFound, "PuggleDB couldn’t \(action): \(message.message)", serverMessage: message)
        }
        return SQLServerToolsError(.failed, "PuggleDB couldn’t \(action): \(message.message)", serverMessage: message)
    }

    /// The text of a run’s error messages: the first error that says why, without SQL Server’s generic “terminating
    /// abnormally” line when a more telling one came before it.
    static func reason(of errors: [RelationalMessage]) -> String {
        let telling = errors.filter { ![3013, 3271].contains($0.number ?? 0) }
        let chosen = telling.isEmpty ? errors : telling
        return chosen.map(\.message).joined(separator: " ")
    }
}

// MARK: The server’s clock

/// The server’s clock and its offset from UTC, read when it’s needed. SQL Server keeps backup history and SQL Server
/// Agent’s times in its own local time, without an offset; PuggleDB reads them in `timeZone` (the server’s offset now)
/// and writes them back the same way, so a time shown is the time the server recorded, and a time chosen (a restore’s
/// STOPAT) is sent as the server will read it.
public struct SQLServerServerClock: Hashable, Sendable {
    /// The server’s time when it was read.
    public var now: Date
    /// The server’s offset from UTC, in seconds east (−18000 for New York in winter).
    public var utcOffsetSeconds: Int
    /// The server’s time zone as it names it ("(UTC) Coordinated Universal Time"), on SQL Server 2019 and later and in
    /// Azure; nil otherwise.
    public var timeZoneName: String?

    public init(now: Date, utcOffsetSeconds: Int = 0, timeZoneName: String? = nil) {
        self.now = now
        self.utcOffsetSeconds = utcOffsetSeconds
        self.timeZoneName = timeZoneName
    }

    /// The zone the server’s local times are read in: a fixed offset, the server’s now.
    public var timeZone: TimeZone { TimeZone(secondsFromGMT: utcOffsetSeconds) ?? TimeZone(identifier: "UTC")! }

    /// "UTC", "UTC−05:00", "UTC+05:30".
    public var offsetText: String {
        guard utcOffsetSeconds != 0 else { return "UTC" }
        let minutes = abs(utcOffsetSeconds) / 60
        return "UTC" + (utcOffsetSeconds < 0 ? "−" : "+") + AdminDataTime.padded(minutes / 60, 2) + ":" + AdminDataTime.padded(minutes % 60, 2)
    }

    /// A local time as the server writes it ("2026-11-29T09:45:00", "2026-11-29 09:45:00.123") as a date; nil for text
    /// that isn’t one.
    public func date(fromServerTime text: String) -> Date? {
        AdminDataTime.date(local: text, offsetSeconds: utcOffsetSeconds)
    }

    /// A date as the server’s local time, as T-SQL takes it: "2026-11-29T09:45:00", with milliseconds when it has them.
    public func serverTime(_ date: Date) -> String {
        AdminDataTime.localText(date, offsetSeconds: utcOffsetSeconds)
    }

    /// The server’s local date and time parts of a date, for file names: year, month, day, hour, minute and second.
    public func parts(of date: Date) -> (year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int) {
        let seconds = Int((date.timeIntervalSince1970 + Double(utcOffsetSeconds)).rounded(.down))
        let days = Int((Double(seconds) / 86_400).rounded(.down))
        let time = seconds - days * 86_400
        let (year, month, day) = AdminDataTime.civil(fromDays: days)
        return (year, month, day, time / 3600, time / 60 % 60, time % 60)
    }

    /// Reads the server’s clock: its local time, its offset from UTC, and (SQL Server 2019 and later, Azure) its zone’s
    /// name.
    public static func read(session: any SQLServerSession) async throws -> SQLServerServerClock {
        let zone = session.server.majorVersion >= 15 || session.server.engineEdition.isCloud
        let sql = """
            SELECT \(AdminDataSQL.localTime("SYSDATETIME()")) AS local_now, DATEPART(TZOFFSET, SYSDATETIMEOFFSET()) AS offset_minutes\
            \(zone ? ", CURRENT_TIMEZONE() AS zone_name" : "")
            """
        let result = try await session.query(sql, in: AdminDataSQL.serverDatabase(session))
        guard let row = AdminDataRows(result).all.first, let minutes = row.int("offset_minutes"), let text = row.text("local_now"),
              let now = AdminDataTime.date(local: text, offsetSeconds: minutes * 60) else {
            throw SQLServerToolsError(.failed, "PuggleDB couldn’t read the server’s clock.")
        }
        return SQLServerServerClock(now: now, utcOffsetSeconds: minutes * 60, timeZoneName: row.text("zone_name"))
    }
}

// MARK: T-SQL text

/// The T-SQL the server tools write: names in brackets, text as N'…' literals, and conversions that make every value
/// read the same way whatever the client’s value text is (dates in style 126, GUIDs as text, bits as numbers).
enum AdminDataSQL {
    /// `[name]`, with `]` doubled.
    static func name(_ name: String) -> String {
        "[" + ScalarText.doubling("]", in: name) + "]"
    }

    /// `N'text'`, with `'` doubled, joined on where T-SQL would lose characters (`TSQLText.stringLiteral`).
    static func literal(_ text: String) -> String {
        TSQLText.stringLiteral(text)
    }

    /// `N'text'`, or NULL.
    static func literal(_ text: String?) -> String {
        text.map { literal($0) } ?? "NULL"
    }

    /// A datetime or datetime2 expression as local time text in style 126 ("2026-11-29T09:45:00.123").
    static func localTime(_ expression: String) -> String {
        "CONVERT(varchar(33), \(expression), 126)"
    }

    /// A datetimeoffset expression as milliseconds since 1970 in UTC.
    static func utcMilliseconds(_ expression: String) -> String {
        "DATEDIFF_BIG(millisecond, CONVERT(datetime2(3), '1970-01-01'), CONVERT(datetime2(3), SWITCHOFFSET(\(expression), '+00:00')))"
    }

    /// A uniqueidentifier expression as text.
    static func guid(_ expression: String) -> String {
        "CONVERT(nvarchar(36), \(expression))"
    }

    /// A bit expression as 0 or 1.
    static func flag(_ expression: String) -> String {
        "CONVERT(int, \(expression))"
    }

    /// A date as a datetimeoffset literal in UTC: `CONVERT(datetimeoffset(3), N'2026-11-29 14:45:00.000 +00:00')`.
    static func utcLiteral(_ date: Date) -> String {
        "CONVERT(datetimeoffset(3), N'" + AdminDataTime.localText(date, offsetSeconds: 0, separator: " ", alwaysMilliseconds: true) + " +00:00')"
    }

    /// The database server-level reads run in: master, or on Azure SQL Database (which has no `USE` and keeps each
    /// database to itself) the session’s own database.
    static func serverDatabase(_ session: any SQLServerSession) -> String {
        session.server.isAzureSQLDatabase ? session.defaultDatabase : "master"
    }

    /// Options for statements that can run for hours (backups, restores, shrinks): a week before the client gives up.
    static let longRunning = RelationalExecuteOptions(timeout: .seconds(604_800))

    /// A procedure argument’s value as T-SQL.
    enum Argument: Hashable, Sendable {
        case text(String?)
        case number(Int?)
        case flag(Bool)
        /// T-SQL written as it is: a variable (`@jobId`), `@jobId OUTPUT`.
        case raw(String)

        var sql: String {
            switch self {
            case .text(let value): literal(value)
            case .number(let value): value.map(String.init) ?? "NULL"
            case .flag(let value): value ? "1" : "0"
            case .raw(let text): text
            }
        }
    }

    /// `EXEC msdb.dbo.sp_x @a = N'…', @b = 1;`, the arguments in the order given, after the DECLAREs they need
    /// (`arguments(_:counting:)`).
    static func exec(_ procedure: String, _ arguments: [(String, Argument)]) -> String {
        guard !arguments.isEmpty else { return "EXEC \(procedure);" }
        var count = 0
        let written = Self.arguments(arguments, counting: &count)
        return written.declarations + "EXEC \(procedure) " + written.list + ";"
    }

    /// Arguments as `@a = N'…', @b = 1`, and the DECLAREs to put before the call. A procedure’s argument can only be a
    /// constant or a variable, so text written as pieces joined on (`TSQLText.needsJoining`) is set in a variable of its
    /// own (`TSQLVariables`), `@text1` and on: `count` counts the batch’s variables so far.
    static func arguments(_ arguments: [(String, Argument)], counting count: inout Int) -> (declarations: String, list: String) {
        var variables = TSQLVariables(after: count)
        let list = arguments.map { name, argument in
            if case .text(let value?) = argument { return "@\(name) = " + variables.text(value) }
            return "@\(name) = \(argument.sql)"
        }
        count = variables.count
        return (variables.declarations, list.joined(separator: ", "))
    }
}

// MARK: Rows

/// A result’s rows, read by column name without regard to case: the server tools’ queries name every column they read,
/// and the results of RESTORE HEADERONLY and the like change their columns between versions.
struct AdminDataRows {
    private let indexes: [String: Int]
    private let rows: [RelationalRow]

    init(_ result: RelationalResult) {
        var indexes: [String: Int] = [:]
        for (index, column) in result.columns.enumerated() where indexes[column.name.lowercased()] == nil {
            indexes[column.name.lowercased()] = index
        }
        self.indexes = indexes
        rows = result.rows
    }

    var all: [AdminDataRow] { rows.map { AdminDataRow(indexes: indexes, values: $0) } }

    /// Whether the result has the column.
    func has(_ column: String) -> Bool { indexes[column.lowercased()] != nil }
}

/// One row of an `AdminDataRows`.
struct AdminDataRow {
    let indexes: [String: Int]
    let values: RelationalRow

    /// The column’s text: nil for NULL, and for a column the result doesn’t have.
    func text(_ column: String) -> String? {
        guard let index = indexes[column.lowercased()], values.indices.contains(index) else { return nil }
        return values[index]
    }

    /// The column’s text, empty for NULL.
    func string(_ column: String) -> String { text(column) ?? "" }

    /// The column’s text, nil for NULL or empty text.
    func nonEmpty(_ column: String) -> String? {
        guard let text = text(column)?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        return text
    }

    /// A whole number, from integer or decimal text ("12", "12.000").
    func int64(_ column: String) -> Int64? {
        guard let text = text(column)?.trimmingCharacters(in: .whitespaces) else { return nil }
        if let value = Int64(text) { return value }
        if let dot = text.firstIndex(of: "."), text[text.index(after: dot)...].allSatisfy({ $0 == "0" }) { return Int64(text[..<dot]) }
        return Double(text).flatMap { $0.isFinite && abs($0) < 9.2e18 ? Int64($0) : nil }
    }

    func int(_ column: String) -> Int? { int64(column).map { Int($0) } }

    func double(_ column: String) -> Double? {
        text(column).flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// A bit or a yes-or-no column ("1", "0", "true", "false"); `otherwise` for NULL.
    func flag(_ column: String, otherwise: Bool = false) -> Bool {
        guard let text = text(column)?.trimmingCharacters(in: .whitespaces).lowercased() else { return otherwise }
        switch text {
        case "1", "true", "yes", "on": return true
        case "0", "false", "no", "off": return false
        default: return Int(text).map { $0 != 0 } ?? otherwise
        }
    }

    func uuid(_ column: String) -> UUID? {
        text(column).flatMap { UUID(uuidString: $0.trimmingCharacters(in: CharacterSet(charactersIn: "{} "))) }
    }
}

// MARK: Times

/// Date and time arithmetic on the server’s local times, done by hand so it reads every form the server writes and never
/// depends on the Mac’s calendar settings.
enum AdminDataTime {
    /// "2026-11-29T09:45:00", "2026-11-29 09:45:00.1234567", "2026-11-29" (midnight), and with a trailing offset
    /// ("+05:30", "Z") that’s left out, as parts with nanoseconds.
    static func parts(_ text: String) -> (year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int, nanosecond: Int)? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let characters = Array(trimmed)
        guard characters.count >= 10, characters[4] == "-", characters[7] == "-",
              let year = Int(String(characters[0..<4])), let month = Int(String(characters[5..<7])), let day = Int(String(characters[8..<10])),
              (1...12).contains(month), (1...31).contains(day) else { return nil }
        guard characters.count > 10 else { return (year, month, day, 0, 0, 0, 0) }
        guard characters[10] == "T" || characters[10] == " ", characters.count >= 19, characters[13] == ":", characters[16] == ":",
              let hour = Int(String(characters[11..<13])), let minute = Int(String(characters[14..<16])), let second = Int(String(characters[17..<19])),
              hour < 24, minute < 60, second < 61 else { return nil }
        var nanosecond = 0
        if characters.count > 19, characters[19] == "." {
            let digits = characters[20...].prefix { $0.isASCII && $0.isNumber }
            let padded = (String(digits) + "000000000").prefix(9)
            nanosecond = Int(padded) ?? 0
        }
        return (year, month, day, hour, minute, second, nanosecond)
    }

    /// A local time’s text as a date, read at `offsetSeconds` east of UTC.
    static func date(local text: String, offsetSeconds: Int) -> Date? {
        guard let parts = parts(text) else { return nil }
        let days = daysFromCivil(parts.year, parts.month, parts.day)
        let seconds = Double(days) * 86_400 + Double(parts.hour * 3600 + parts.minute * 60 + parts.second) - Double(offsetSeconds)
        return Date(timeIntervalSince1970: seconds + Double(parts.nanosecond) / 1_000_000_000)
    }

    /// A date as local time text at `offsetSeconds` east of UTC: "2026-11-29T09:45:00", with milliseconds when it has
    /// them (or always).
    static func localText(_ date: Date, offsetSeconds: Int, separator: Character = "T", alwaysMilliseconds: Bool = false) -> String {
        let total = ((date.timeIntervalSince1970 + Double(offsetSeconds)) * 1000).rounded()
        let milliseconds = Int64(total)
        let fraction = Int(((milliseconds % 1000) + 1000) % 1000)
        let seconds = (milliseconds - Int64(fraction)) / 1000
        let days = Int((Double(seconds) / 86_400).rounded(.down))
        let time = Int(seconds - Int64(days) * 86_400)
        let (year, month, day) = civil(fromDays: days)
        var text = padded(year, 4) + "-" + padded(month, 2) + "-" + padded(day, 2) + String(separator)
            + padded(time / 3600, 2) + ":" + padded(time / 60 % 60, 2) + ":" + padded(time % 60, 2)
        if fraction > 0 || alwaysMilliseconds { text += "." + padded(fraction, 3) }
        return text
    }

    /// SQL Server Agent’s date (yyyyMMdd) and time (HHmmss) numbers as a date, read at `offsetSeconds`; nil for 0, which
    /// means never.
    static func agentDate(_ date: Int?, _ time: Int?, offsetSeconds: Int) -> Date? {
        guard let date, date > 19_000_000 else { return nil }
        let time = time ?? 0
        let text = padded(date / 10_000, 4) + "-" + padded(date / 100 % 100, 2) + "-" + padded(date % 100, 2) + "T"
            + padded(time / 10_000, 2) + ":" + padded(time / 100 % 100, 2) + ":" + padded(time % 100, 2)
        return Self.date(local: text, offsetSeconds: offsetSeconds)
    }

    /// SQL Server Agent’s duration number (HHMMSS, hours past 99 allowed: 1023000 is 102 h 30 min) in seconds.
    static func agentDuration(_ value: Int) -> Int {
        let value = max(value, 0)
        return value / 10_000 * 3600 + value / 100 % 100 * 60 + value % 100
    }

    /// Days from 1970-01-01 to a proleptic Gregorian date.
    static func daysFromCivil(_ year: Int, _ month: Int, _ day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yearOfEra = y - era * 400
        let shiftedMonth = month > 2 ? month - 3 : month + 9
        let dayOfYear = (153 * shiftedMonth + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    /// The proleptic Gregorian date of a day counted from 1970-01-01.
    static func civil(fromDays days: Int) -> (year: Int, month: Int, day: Int) {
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

    /// A number with leading zeros to `width` digits.
    static func padded(_ value: Int, _ width: Int) -> String {
        let digits = String(abs(value))
        return (value < 0 ? "-" : "") + String(repeating: "0", count: max(width - digits.count, 0)) + digits
    }

    /// A date and time in words, in `zone` and `locale`: "Nov 29, 2026 at 9:45 AM".
    static func words(_ date: Date, zone: TimeZone, locale: Locale) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = zone
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    /// A time of day in words, in `zone` and `locale`: "9:45 AM", with seconds when it has them.
    static func timeWords(_ date: Date, zone: TimeZone, locale: Locale) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = zone
        let seconds = Int(date.timeIntervalSince1970.rounded(.down)) % 60
        formatter.timeStyle = seconds == 0 ? .short : .medium
        return formatter.string(from: date)
    }
}

// MARK: Numbers in words

/// Numbers as the server tools’ sentences write them.
enum AdminDataText {
    /// "1,234", grouped the same way everywhere.
    static func number(_ value: Int) -> String {
        let digits = String(abs(value))
        var grouped = ""
        for (index, character) in digits.enumerated() {
            if index > 0, (digits.count - index) % 3 == 0 { grouped.append(",") }
            grouped.append(character)
        }
        return (value < 0 ? "-" : "") + grouped
    }

    /// "1 backup", "3 backups".
    static func count(_ value: Int, _ singular: String, _ plural: String? = nil) -> String {
        number(value) + " " + (value == 1 ? singular : plural ?? singular + "s")
    }

    /// A decimal with at most `digits` fractional digits, without trailing zeros: "0.5", "19.3".
    static func decimal(_ value: Double, digits: Int = 1) -> String {
        guard value.isFinite else { return "0" }
        var text = String(format: "%.\(digits)f", value)
        if text.contains(".") {
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
        }
        return text
    }

    /// "a, b and c".
    static func list(_ items: [String]) -> String {
        switch items.count {
        case 0: ""
        case 1: items[0]
        default: items.dropLast().joined(separator: ", ") + " and " + items[items.count - 1]
        }
    }
}
