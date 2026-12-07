import Foundation

/// Who is looking through the operations tools, and the users Redshift's system views name by number: the signed-in
/// user's name and number, whether they're a superuser, and every user PG_USER lists. PG_USER is a catalog the leader
/// node answers on its own, so it's read in a statement of its own, never joined to a system view.
///
/// **What a user sees.** Most of Redshift's system views show a regular user only their own rows: SYS_QUERY_HISTORY,
/// SYS_SESSION_HISTORY, STV_RECENTS, STV_INFLIGHT, STV_SESSIONS and STV_WLM_QUERY_STATE among them. A superuser sees
/// everyone's, and so does a user with SYSLOG ACCESS UNRESTRICTED or the sys:monitor role. Others (STV_LOCKS and the WLM
/// configuration views) show nothing at all to a regular user. The tools say so rather than show an empty list as
/// "nothing is running" (dg/cm_chap_system-tables.html, dg/r_roles-default.html).
public struct RedshiftOpsViewer: Hashable, Sendable {
    /// The signed-in user's number (`usesysid`); nil when PG_USER doesn't list them.
    public var userID: Int?
    /// The signed-in user, as Redshift names them (`CURRENT_USER`).
    public var userName: String
    public var isSuperuser: Bool
    /// Every user PG_USER lists, by number.
    public var userNames: [Int: String]

    public init(userID: Int? = nil, userName: String = "", isSuperuser: Bool = false, userNames: [Int: String] = [:]) {
        self.userID = userID
        self.userName = userName
        self.isSuperuser = isSuperuser
        self.userNames = userNames
    }

    /// The columns `sql` reads, in order.
    public static let columns = ["usesysid", "usename", "usesuper", "is_current"]

    /// Every user, with whether they're the signed-in one. The comparison is the leader node's, in the same statement,
    /// so no second statement asks who's signed in.
    public static let sql = "SELECT usesysid, usename, usesuper, CASE WHEN usename = CURRENT_USER THEN 1 ELSE 0 END AS is_current FROM pg_user"

    /// The viewer in a result of `sql`.
    public static func viewer(from result: RelationalResult) -> RedshiftOpsViewer {
        var viewer = RedshiftOpsViewer()
        for row in RedshiftOpsRows(result).all {
            guard let id = row.int("usesysid") else { continue }
            let name = row.name("usename")
            viewer.userNames[id] = name
            if row.flag("is_current") == true {
                viewer.userID = id
                viewer.userName = name
                viewer.isSuperuser = row.flag("usesuper") == true
            }
        }
        return viewer
    }

    /// Reads who's looking and the users' names, in `database` (the session's default when it's empty). On Serverless
    /// it's billed like any other statement.
    public static func read(on session: any RelationalSession, in database: String = "") async throws -> RedshiftOpsViewer {
        viewer(from: try await session.query(sql, in: RedshiftOpsSQL.database(database, on: session)))
    }

    /// A user's name by number: their name, else "user 123"; empty for no number.
    public func userName(of id: Int?) -> String {
        guard let id else { return "" }
        if let name = userNames[id], !name.isEmpty { return name }
        return "user \(id)"
    }

    /// A user's number by name, as typed (Redshift keeps names in lower case unless the cluster keeps their case, so a
    /// name is matched exactly first, then in any case); nil when PG_USER lists nobody by that name.
    public func userID(named name: String) -> Int? {
        let wanted = name.trimmingCharacters(in: .whitespaces)
        guard !wanted.isEmpty else { return nil }
        if let exact = userNames.first(where: { $0.value == wanted }) { return exact.key }
        return userNames.filter { $0.value.lowercased() == wanted.lowercased() }.map(\.key).min()
    }

    /// Whether a user is Redshift's own: `rdsdb` (number 1), which runs the cluster's maintenance (automatic vacuums and
    /// analyzes, and the like). AWS filters such rows out with `userid > 1` (dg/cm_chap_system-tables.html).
    public static func isSystemUser(id: Int?, name: String) -> Bool {
        if let id, id <= 1 { return true }
        return name == "rdsdb"
    }

    /// Whether a list the signed-in user read shows only their own rows: they aren't a superuser, and every row read was
    /// theirs (one of another user's shows they were given more, SYSLOG ACCESS UNRESTRICTED or the sys:monitor role).
    public func seesOnlyOwnRows(userIDs: [Int?], userNames names: [String] = []) -> Bool {
        guard !isSuperuser else { return false }
        if let userID, userIDs.contains(where: { $0 != nil && $0 != userID }) { return false }
        if !userName.isEmpty, names.contains(where: { !$0.isEmpty && $0 != userName }) { return false }
        return true
    }

    /// The sentence a list shows when it may hold only the signed-in user's own rows.
    public static func ownRowsNote(_ list: RedshiftOpsList) -> String {
        let widened = "Redshift shows everyone’s to a superuser, and to a user with SYSLOG ACCESS UNRESTRICTED or the sys:monitor role."
        switch list {
        case .queries: return "Only your own queries show here. " + widened
        case .sessions: return "Only your own sessions show here. " + widened
        case .transactions:
            // AWS's pages disagree on SVV_TRANSACTIONS: its own page says regular users see their own rows, the overview
            // says everyone's (dg/r_SVV_TRANSACTIONS.html, dg/cm_chap_system-tables.html).
            return "As you aren’t a superuser, Redshift may show you only your own transactions here."
        case .queuedQueries: return "Only your own queries show in the queues. " + widened
        }
    }
}

/// The lists the operations tools read that Redshift may show a regular user only their own rows of.
public enum RedshiftOpsList: Hashable, Sendable {
    /// Running queries and the query history.
    case queries
    case sessions
    /// Open transactions and their locks (SVV_TRANSACTIONS).
    case transactions
    /// The queries in WLM's queues (STV_WLM_QUERY_STATE).
    case queuedQueries
}

// MARK: Reading rows

/// A result's rows read by column name, as the operations tools read Redshift's system views. Names match in any case;
/// CHAR columns come padded with blanks, so names are trimmed; numbers and flags are read leniently; and times come as
/// seconds since 1970 (the queries select `DATE_PART('epoch', …)`), which no DateStyle setting changes. Redshift keeps
/// its system views' times in UTC, which is what the epoch counts from.
struct RedshiftOpsRows {
    let all: [RedshiftOpsRow]

    init(_ result: RelationalResult) {
        var indexes: [String: Int] = [:]
        for (index, column) in result.columns.enumerated() where indexes[column.name.lowercased()] == nil {
            indexes[column.name.lowercased()] = index
        }
        all = result.rows.map { RedshiftOpsRow(indexes: indexes, values: $0) }
    }
}

/// One row of a `RedshiftOpsRows`.
struct RedshiftOpsRow {
    let indexes: [String: Int]
    let values: RelationalRow

    /// The column's text as sent: nil for NULL, and for a column the result doesn't have.
    func raw(_ column: String) -> String? {
        guard let index = indexes[column], values.indices.contains(index) else { return nil }
        return values[index]
    }

    /// A name or a word: the text without the blanks a CHAR column pads it with; empty for NULL.
    func name(_ column: String) -> String {
        raw(column)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// A statement's or a message's text: the padding after it trimmed, the rest kept; empty for NULL.
    func text(_ column: String) -> String {
        guard let raw = raw(column) else { return "" }
        return RedshiftOpsQueryText.trimmingTrailingBlanks(raw)
    }

    func int64(_ column: String) -> Int64? {
        guard let text = raw(column)?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        if let value = Int64(text) { return value }
        // A number written with a fraction ("12.0"), as a DOUBLE column sends it.
        guard let value = Double(text), value.isFinite, abs(value) < 9.2e18 else { return nil }
        return Int64(value.rounded())
    }

    func int(_ column: String) -> Int? {
        int64(column).flatMap { Int(exactly: $0) }
    }

    /// A flag sent as `t`/`f`, `true`/`false` or `1`/`0`; nil for NULL or anything else.
    func flag(_ column: String) -> Bool? {
        switch raw(column)?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "t", "true", "1", "y", "yes": true
        case "f", "false", "0", "n", "no": false
        default: nil
        }
    }

    /// A time from seconds since 1970; nil for NULL, and for the zero time some views keep for "none".
    func date(_ column: String) -> Date? {
        guard let text = raw(column)?.trimmingCharacters(in: .whitespaces), let seconds = Double(text), seconds.isFinite, seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }
}

/// What the operations tools' readers share.
enum RedshiftOpsSQL {
    /// The database a reader's or a stop's statements run in: `database`, else the session's default. A session takes
    /// "" as a database's name, not as its default.
    static func database(_ database: String, on session: any RelationalSession) -> String {
        database.isEmpty ? session.defaultDatabase : database
    }

    /// A time as a literal Redshift reads as a UTC `timestamp` in any DateStyle: `'2026-12-07 09:30:00.250000'::timestamp`.
    /// Redshift's system views keep their times in UTC.
    static func timestamp(_ date: Date) -> String {
        let microseconds = Int64((date.timeIntervalSince1970 * 1_000_000).rounded())
        let fraction = Int(((microseconds % 1_000_000) + 1_000_000) % 1_000_000)
        let seconds = (microseconds - Int64(fraction)) / 1_000_000
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: Date(timeIntervalSince1970: Double(seconds)))
        func two(_ value: Int?) -> String { String(format: "%02d", value ?? 0) }
        let text = String(format: "%04d", parts.year ?? 1970) + "-" + two(parts.month) + "-" + two(parts.day) + " " + two(parts.hour) + ":"
            + two(parts.minute) + ":" + two(parts.second) + (fraction > 0 ? "." + String(format: "%06d", fraction) : "")
        return RedshiftLiterals.string(text) + "::timestamp"
    }

    /// Whether an error is Redshift's "column … does not exist": a view without one of the newer columns a reader asks
    /// for, on a cluster or workgroup not yet patched to have it.
    static func isMissingColumn(_ error: any Error) -> Bool {
        guard let server = error as? any RelationalServerError else { return false }
        let message = server.serverMessage
        if message.code == "42703" { return true }
        let text = message.message.lowercased()
        return text.contains("column") && text.contains("does not exist")
    }

    /// The sentence for a read that failed: what Redshift said.
    static func sentence(_ error: any Error) -> String {
        if let server = error as? any RelationalServerError { return server.serverMessage.message }
        return (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }

    /// Whether an error is Redshift refusing a view to the signed-in user: "permission denied for relation stv_locks", or
    /// SQLSTATE 42501.
    static func isPermissionDenied(_ error: any Error) -> Bool {
        guard let server = error as? any RelationalServerError else { return false }
        let message = server.serverMessage
        return message.code == "42501" || message.message.lowercased().contains("permission denied")
    }

    /// Reads `full`; when the view lacks one of the newer columns it names, reads `basic` instead.
    static func queryFallingBack(on connection: any RelationalConnection, full: String, basic: String) async throws -> RelationalResult {
        do {
            return try await connection.query(full)
        } catch where isMissingColumn(error) {
            return try await connection.query(basic)
        }
    }
}
