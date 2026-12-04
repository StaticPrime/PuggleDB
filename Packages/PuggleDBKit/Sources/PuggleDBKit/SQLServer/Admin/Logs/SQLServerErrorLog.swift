import Foundation

// MARK: Logs

/// Which error log: SQL Server’s own, or SQL Server Agent’s.
public enum SQLServerLogKind: Int, Hashable, Sendable, Codable, CaseIterable {
    case sqlServer = 1
    case agent = 2

    public var displayName: String {
        switch self {
        case .sqlServer: "SQL Server"
        case .agent: "SQL Server Agent"
        }
    }
}

/// One of a log’s files: the current one (number 0) or an archive.
public struct SQLServerLogArchive: Hashable, Sendable, Identifiable {
    /// 0 for the current log, then 1, 2… from the newest archive.
    public var number: Int
    /// When its last entry was written; nil when the server doesn’t say.
    public var date: Date?
    public var sizeBytes: Int64?

    public var id: Int { number }

    /// “Current”, “Archive #1”.
    public var displayName: String { number == 0 ? "Current" : "Archive #\(number)" }

    public init(number: Int, date: Date? = nil, sizeBytes: Int64? = nil) {
        self.number = number
        self.date = date
        self.sizeBytes = sizeBytes
    }
}

/// One entry of an error log.
public struct SQLServerLogEntry: Hashable, Sendable, Identifiable {
    public var kind: SQLServerLogKind
    public var archive: Int
    /// Its place in what was read, newest first, from 0: entries can share a time.
    public var position: Int
    public var date: Date
    /// Where it came from: “spid53”, “Logon”, “Backup”, “Server” for SQL Server; “Error”, “Warning” or “Information”
    /// for SQL Server Agent.
    public var source: String
    public var message: String

    public var id: String { "\(kind.rawValue)/\(archive)/\(position)" }

    public init(kind: SQLServerLogKind = .sqlServer, archive: Int = 0, position: Int = 0, date: Date, source: String = "", message: String) {
        self.kind = kind
        self.archive = archive
        self.position = position
        self.date = date
        self.source = source
        self.message = message
    }
}

/// What to read of an error log: which log and file, up to two texts every entry must contain, a time range, and how
/// many entries a page holds.
public struct SQLServerLogQuery: Hashable, Sendable {
    public var kind: SQLServerLogKind
    public var archive: Int
    /// Up to two texts an entry must both contain (SQL Server searches; it has no wildcards). More are ignored.
    public var search: [String]
    public var from: Date?
    public var to: Date?
    public var pageSize: Int

    public init(kind: SQLServerLogKind = .sqlServer, archive: Int = 0, search: [String] = [], from: Date? = nil, to: Date? = nil, pageSize: Int = 500) {
        self.kind = kind
        self.archive = archive
        self.search = search
        self.from = from
        self.to = to
        self.pageSize = pageSize
    }
}

/// Where the next, older page starts: the time of the last entry read, and how many entries at that time were read.
public struct SQLServerLogCursor: Hashable, Sendable {
    public var before: Date
    public var skip: Int
    /// How many entries came before, for their positions.
    public var position: Int

    public init(before: Date, skip: Int, position: Int) {
        self.before = before
        self.skip = skip
        self.position = position
    }
}

/// A page of entries, newest first, and where the next one starts (nil at the start of the log).
public struct SQLServerLogPage: Hashable, Sendable {
    public var entries: [SQLServerLogEntry]
    public var next: SQLServerLogCursor?

    public init(entries: [SQLServerLogEntry] = [], next: SQLServerLogCursor? = nil) {
        self.entries = entries
        self.next = next
    }
}

// MARK: Reading

/// The error logs: `xp_readerrorlog` pages read newest first with the search and range on the server, `sp_readerrorlog`
/// when the server refuses that form, and `xp_enumerrorlogs` for the archives.
enum SQLServerErrorLogReading {
    typealias Admin = SQLServerServerAdmin

    /// The server’s offset from UTC (for reading the log’s times), then the entries, newest first, at or before the
    /// cursor’s time. The range is given in the server’s own time. A procedure’s argument takes no expression, so a
    /// search term one literal can’t hold goes in a variable declared first.
    static func pageQuery(_ query: SQLServerLogQuery, before: Date?) -> String {
        let terms = Array(query.search.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.prefix(2))
        var variables = TSQLVariables()
        let first = terms.first.map { variables.text($0) } ?? "NULL"
        let second = terms.count > 1 ? variables.text(terms[1]) : "NULL"
        let end: Date? = [before, query.to].compactMap { $0 }.min()
        func local(_ date: Date?) -> String {
            date.map { "DATEADD(second, @offset, \(Admin.utcLiteral($0)))" } ?? "NULL"
        }
        return variables.statement("""
            DECLARE @offset int = DATEDIFF(second, SYSUTCDATETIME(), SYSDATETIME());
            DECLARE @start datetime = \(local(query.from)), @end datetime = \(local(end));
            SELECT @offset AS utc_offset_seconds;
            EXEC sys.xp_readerrorlog \(max(query.archive, 0)), \(query.kind.rawValue), \(first), \(second), @start, @end, N'desc';
            """)
    }

    /// The same without a range or order, for servers that refuse `xp_readerrorlog`’s longer form.
    static func fallbackQuery(_ query: SQLServerLogQuery) -> String {
        let terms = Array(query.search.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.prefix(2))
        var variables = TSQLVariables()
        let first = terms.first.map { variables.text($0) } ?? "NULL"
        let second = terms.count > 1 ? variables.text(terms[1]) : "NULL"
        return variables.statement("""
            SELECT DATEDIFF(second, SYSUTCDATETIME(), SYSDATETIME()) AS utc_offset_seconds;
            EXEC sys.sp_readerrorlog \(max(query.archive, 0)), \(query.kind.rawValue), \(first), \(second);
            """)
    }

    /// The source column: ProcessInfo for SQL Server’s log, ErrorLevel (1 error, 2 warning, 3 information) for Agent’s.
    static func source(of row: [String: String?], kind: SQLServerLogKind) -> String {
        if kind == .agent {
            switch (row["errorlevel"] ?? nil).flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) {
            case 1: return "Error"
            case 2: return "Warning"
            case 3: return "Information"
            default: return (row["errorlevel"] ?? nil) ?? ""
            }
        }
        return ((row["processinfo"] ?? nil) ?? "").trimmingCharacters(in: .whitespaces)
    }

    /// Two log times are the same entry time: the log keeps them to the millisecond.
    static func sameTime(_ first: Date, _ second: Date) -> Bool {
        abs(first.timeIntervalSince(second)) < 0.002
    }

    /// Reads a page. The first result set is the server’s offset from UTC; then come log rows. Sorted (the long
    /// form), rows arrive newest first at or before the cursor’s time, and reading stops once the page is full, which
    /// stops the rest on the server; the cursor’s first entries at its time were on the last page and are skipped.
    /// Unsorted (the fallback), the whole log arrives oldest first and is filtered, turned round and cut here.
    static func read(_ query: SQLServerLogQuery, cursor: SQLServerLogCursor?, sql: String, sorted: Bool,
                     session: any SQLServerSession) async throws -> SQLServerLogPage {
        let size = max(query.pageSize, 1)
        var offset = 0
        var resultSets = 0
        var columns: [String] = []
        var collected: [(date: Date, source: String, message: String)] = []
        var skipped = 0
        var more = false
        var serverError: RelationalMessage?
        reading: for try await event in session.run(sql, parameters: [], in: session.defaultDatabase, options: RelationalExecuteOptions()) {
            switch event {
            case .columns(let list):
                resultSets += 1
                columns = list.map { $0.name.lowercased() }
            case .rows(let batch):
                for values in batch.rows {
                    var row: [String: String?] = [:]
                    for (index, name) in columns.enumerated() where index < values.count { row[name] = values[index] }
                    if resultSets == 1 {
                        offset = (row["utc_offset_seconds"] ?? nil).flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } ?? 0
                        continue
                    }
                    guard let date = Admin.date(row["logdate"] ?? nil, offsetSeconds: offset) else { continue }
                    let entry = (date, source(of: row, kind: query.kind), (row["text"] ?? nil) ?? "")
                    guard sorted else {
                        collected.append(entry)
                        continue
                    }
                    if let cursor, sameTime(date, cursor.before), skipped < cursor.skip {
                        skipped += 1
                        continue
                    }
                    if collected.count == size {
                        more = true
                        break reading
                    }
                    collected.append(entry)
                }
            case .message(let message) where message.isError:
                serverError = message
            default:
                break
            }
        }
        if let serverError { throw RelationalStatementError(serverError) }
        // A stopped task’s run ends early without an error: what came isn’t the page.
        try Task.checkCancellation()
        if !sorted {
            var newest = collected.filter { entry in
                (query.from.map { entry.date >= $0.addingTimeInterval(-0.001) } ?? true)
                    && (query.to.map { entry.date <= $0.addingTimeInterval(0.001) } ?? true)
                    && (cursor.map { entry.date <= $0.before.addingTimeInterval(0.001) } ?? true)
            }
            newest.reverse()
            if let cursor {
                let repeated = newest.prefix { sameTime($0.date, cursor.before) }.count
                newest.removeFirst(min(repeated, cursor.skip))
            }
            more = newest.count > size
            collected = Array(newest.prefix(size))
        }
        let start = cursor?.position ?? 0
        let entries = collected.enumerated().map { index, entry in
            SQLServerLogEntry(kind: query.kind, archive: query.archive, position: start + index, date: entry.date, source: entry.source, message: entry.message)
        }
        guard more, let last = entries.last else { return SQLServerLogPage(entries: entries) }
        let atLast = entries.reversed().prefix { sameTime($0.date, last.date) }.count
        let carried = cursor.map { sameTime($0.before, last.date) ? $0.skip : 0 } ?? 0
        return SQLServerLogPage(entries: entries, next: SQLServerLogCursor(before: last.date, skip: atLast + carried, position: start + entries.count))
    }

    /// Error numbers that mean the login may not read the error log: 229 (EXECUTE denied) and 15003 (a role it lacks).
    static let refusals: Set<Int> = [229, 15003, 297, 300]

    static func page(_ query: SQLServerLogQuery, after cursor: SQLServerLogCursor?, session: any SQLServerSession) async throws -> SQLServerLogPage {
        let refusal = Admin.refusal("Reading the error log", needs: session.server.majorVersion >= 16 ? "VIEW ANY ERROR LOG (or securityadmin)" : "securityadmin")
        do {
            return try await read(query, cursor: cursor, sql: pageQuery(query, before: cursor?.before), sorted: true, session: session)
        } catch let error as RelationalStatementError where refusals.contains(error.serverMessage.number ?? 0) {
            throw DatabaseError.configuration(message: refusal)
        } catch is RelationalStatementError {
            do {
                return try await read(query, cursor: cursor, sql: fallbackQuery(query), sorted: false, session: session)
            } catch let error as RelationalStatementError where refusals.contains(error.serverMessage.number ?? 0) {
                throw DatabaseError.configuration(message: refusal)
            }
        }
    }

    static func archivesQuery(kind: SQLServerLogKind) -> String {
        """
        SELECT DATEDIFF(second, SYSUTCDATETIME(), SYSDATETIME()) AS utc_offset_seconds;
        EXEC sys.xp_enumerrorlogs \(kind.rawValue);
        """
    }

    /// The archives `xp_enumerrorlogs` lists, the current log (0) first, which is there even when the list leaves it out.
    static func archives(from sets: [[Admin.Row]]) -> [SQLServerLogArchive] {
        let offset = sets.first?.first?.int("utc_offset_seconds") ?? 0
        let listed = (sets.dropFirst().first ?? []).compactMap { row -> SQLServerLogArchive? in
            guard let number = row.int("Archive #") else { return nil }
            return SQLServerLogArchive(number: number, date: logFileDate(row.text("Date"), offsetSeconds: offset), sizeBytes: row.int64("Log File Size (Byte)"))
        }
        let current = listed.contains { $0.number == 0 } ? [] : [SQLServerLogArchive(number: 0)]
        return (current + listed).sorted { $0.number < $1.number }
    }

    /// A log file’s date as `xp_enumerrorlogs` writes it, in the server’s local time (`offsetSeconds` east of UTC):
    /// `11/30/2026  23:20` (month first, the time with or without seconds or AM/PM), or ISO 8601 text; nil for anything
    /// else.
    static func logFileDate(_ text: String?, offsetSeconds: Int) -> Date? {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        if let date = Admin.date(text, offsetSeconds: offsetSeconds) { return date }
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        let day = words.first?.split(separator: "/").compactMap { Int($0) } ?? []
        guard day.count == 3, (1...12).contains(day[0]), (1...31).contains(day[1]), day[2] >= 1900 else { return nil }
        var hour = 0, minute = 0, second = 0
        if words.count >= 2 {
            let time = words[1].split(separator: ":").compactMap { Int($0) }
            guard time.count >= 2, time.count <= 3 else { return nil }
            (hour, minute, second) = (time[0], time[1], time.count == 3 ? time[2] : 0)
            switch words.count > 2 ? words[2].uppercased() : "" {
            case "PM" where hour < 12: hour += 12
            case "AM" where hour == 12: hour = 0
            default: break
            }
            guard hour < 24, minute < 60, second < 60 else { return nil }
        }
        let days = Admin.daysSince1970(year: day[2], month: day[0], day: day[1])
        return Date(timeIntervalSince1970: Double(days * 86_400 + hour * 3600 + minute * 60 + second - offsetSeconds))
    }
}

/// The error logs: SQL Server’s and SQL Server Agent’s, read newest first a page at a time, with up to two search texts
/// and a time range applied on the server, so a big log isn’t read whole.
public enum SQLServerErrorLog {
    typealias Admin = SQLServerServerAdmin

    /// Why a log can’t be read here (Azure SQL Database has none; an edition without SQL Server Agent has no Agent
    /// log), or nil.
    public static func unavailableReason(_ kind: SQLServerLogKind = .sqlServer, server: SQLServerServerInfo) -> String? {
        if server.isAzureSQLDatabase { return "Azure SQL Database doesn’t have an error log; its events are in Azure’s diagnostics." }
        if kind == .agent && !server.hasAgent { return "\(server.engineEdition.displayName) doesn’t have SQL Server Agent, so there’s no Agent log." }
        return nil
    }

    /// The log’s files, current first, with their dates and sizes. A read-only connection can’t list them (the
    /// procedure that does isn’t one it may run), so it gets the current log alone.
    public static func archives(of kind: SQLServerLogKind = .sqlServer, session: any SQLServerSession) async throws -> [SQLServerLogArchive] {
        try Admin.require(unavailableReason(kind, server: session.server))
        guard !session.isReadOnly else { return [SQLServerLogArchive(number: 0)] }
        let sets = try await Admin.resultSets(SQLServerErrorLogReading.archivesQuery(kind: kind), in: session.defaultDatabase, session: session,
                                              refusal: Admin.refusal("Listing the error logs", needs: "securityadmin"))
        let archives = SQLServerErrorLogReading.archives(from: sets)
        return archives.isEmpty ? [SQLServerLogArchive(number: 0)] : archives
    }

    /// A page of entries, newest first: the first page without a cursor, then each older page from the last page’s
    /// `next`. Search texts and the time range are applied by SQL Server; when it refuses that form of the call,
    /// the log is read whole and filtered here instead (without the time range on the server).
    public static func entries(_ query: SQLServerLogQuery = SQLServerLogQuery(), after cursor: SQLServerLogCursor? = nil,
                               session: any SQLServerSession) async throws -> SQLServerLogPage {
        try Admin.require(unavailableReason(query.kind, server: session.server))
        return try await SQLServerErrorLogReading.page(query, after: cursor, session: session)
    }

    /// Starts a new log file (`sp_cycle_errorlog`, or `sp_cycle_agent_errorlog` for Agent’s); the current one becomes
    /// Archive #1, and the oldest goes once there are more than the server keeps.
    public static func cycle(_ kind: SQLServerLogKind = .sqlServer) -> SQLServerAdminChange {
        let statement = kind == .agent ? "EXEC msdb.dbo.sp_cycle_agent_errorlog" : "EXEC sys.sp_cycle_errorlog"
        return SQLServerAdminChange(batches: [statement], database: "master",
                                    notes: ["The current log becomes Archive #1, and the oldest archive is deleted when there are more than the server keeps."])
    }

    /// How many pages `integrityCheckEntries` reads at most; past them, the checks found so far are the list.
    static let integrityCheckPages = 20

    /// The options DBCC CHECKDB writes in its parentheses after the database’s name (“DBCC CHECKDB (shop, noindex)”).
    static let integrityCheckOptions: Set<String> = ["noindex", "repair_allow_data_loss", "repair_fast", "repair_rebuild"]

    /// The error log’s lines about DBCC CHECKDB on a database, newest first, up to `limit`: each check’s outcome and
    /// how long it took. SQL Server’s search finds the lines that hold “(” and the name, so checks run with an option
    /// too; of those, only the ones about this database as the server compares names (`RelationalDatabaseNames.areSame`)
    /// are kept, not those of another whose name starts with this one, or differs only in how an accent is written,
    /// which a binary collation keeps apart. Pages of `limit` lines are read until `limit` are kept, the log ends, or
    /// `integrityCheckPages` pages have been read, so another database’s many checks don’t hide this one’s.
    public static func integrityCheckEntries(for database: String, limit: Int = 50, session: any SQLServerSession) async throws -> [SQLServerLogEntry] {
        let query = SQLServerLogQuery(search: ["DBCC CHECKDB", "(\(database)"], pageSize: max(limit, 1))
        var found: [SQLServerLogEntry] = []
        var cursor: SQLServerLogCursor?
        for _ in 0..<integrityCheckPages {
            let page = try await entries(query, after: cursor, session: session)
            found += page.entries.filter { isIntegrityCheck($0.message, of: database, kind: session.kind, dialect: session.dialect) }
            guard found.count < limit, let next = page.next else { break }
            cursor = next
        }
        return Array(found.prefix(max(limit, 0)))
    }

    /// Whether `message` is DBCC CHECKDB’s line about `database`: the name in the parentheses after the command, up to
    /// the closing parenthesis or to the comma before one of the command’s options, is the same name by the server’s
    /// rule. Each place the name could end is tried, as a name can hold a parenthesis or a comma; the text is read
    /// scalar by scalar, since a mark after a parenthesis would join it in one `Character`.
    static func isIntegrityCheck(_ message: String, of database: String, kind: DatabaseKind, dialect: any RelationalDialect) -> Bool {
        let scalars = message.unicodeScalars
        var rest = scalars[...]
        while let command = rest.firstRange(of: "DBCC CHECKDB (".unicodeScalars) {
            rest = scalars[command.upperBound...]
            let named = rest.indices.contains { end in
                guard rest[end] == ")" || (rest[end] == "," && isIntegrityCheckOption(rest[rest.index(after: end)...])) else { return false }
                return RelationalDatabaseNames.areSame(String(rest[..<end]), database, kind: kind, dialect: dialect)
            }
            if named { return true }
        }
        return false
    }

    /// Whether `text`, which follows a comma in DBCC CHECKDB’s parentheses, is one of the command’s options and then
    /// the closing parenthesis.
    private static func isIntegrityCheckOption(_ text: Substring.UnicodeScalarView) -> Bool {
        guard let close = text.firstIndex(of: ")") else { return false }
        return integrityCheckOptions.contains(String(text[..<close]).trimmingCharacters(in: .whitespaces).lowercased())
    }
}
