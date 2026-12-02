import Foundation

/// Reads which Aurora instance a connection reached and the cluster’s topology: `@@aurora_version`,
/// `@@aurora_server_id` and `@@innodb_read_only` in one query, then `information_schema.replica_host_status`.
///
/// Topology rows an instance stopped updating more than five minutes before the newest row are left out (an instance
/// removed from the cluster keeps its last row for a while); the writer’s row always stays. The cutoff compares the
/// rows with each other rather than with the clock, so it holds whatever time zone the session or the cluster uses.
public struct AuroraTopologyReader: Sendable {
    /// The instance’s facts, in one query. On a server that isn’t Aurora it fails with error 1193 (unknown system
    /// variable) naming `aurora_version`.
    static let instanceQuery = "SELECT @@aurora_version, @@aurora_server_id, @@innodb_read_only"
    /// The topology, with only the documented columns.
    static let topologyQuery = "SELECT SERVER_ID, SESSION_ID, CPU, REPLICA_LAG_IN_MILLISECONDS, LAST_UPDATE_TIMESTAMP FROM information_schema.replica_host_status"
    /// How far behind the newest row a reader’s row may be before it’s left out, in seconds.
    static let staleAfterSeconds: TimeInterval = 300
    /// MySQL’s error for an unknown system variable (ER_UNKNOWN_SYSTEM_VARIABLE).
    static let unknownVariableError = 1193

    public init() {}

    /// The instance and topology, or nil on a server that isn’t Aurora (`@@aurora_version` is an unknown variable
    /// there), without an error. A topology the server won’t show (a server error on `replica_host_status`) is empty
    /// rather than an error. Throws the server’s error for anything else that fails, a lost connection among them.
    public func info(on connection: any MySQLConnection) async throws -> AuroraInstanceInfo? {
        try await info(reading: connection)
    }

    /// The same as `info(on:)`, on any connection to MySQL.
    func info(reading connection: any RelationalConnection) async throws -> AuroraInstanceInfo? {
        let row: [String?]
        do {
            row = try await connection.query(Self.instanceQuery).rows.first ?? []
        } catch let error as any RelationalServerError where error.serverMessage.number == Self.unknownVariableError {
            guard !error.serverMessage.message.localizedCaseInsensitiveContains("aurora_version") else { return nil }
            // Another of the three is unknown here: read them one by one.
            guard let version = try await variable("aurora_version", on: connection) else { return nil }
            row = [version, try await variable("aurora_server_id", on: connection), try await variable("innodb_read_only", on: connection)]
        }
        guard let version = row.first ?? nil, !version.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        let serverID = row.count > 1 ? row[1] ?? "" : ""
        let isReadOnly = row.count > 2 ? Self.flag(row[2]) : false
        let topology = try await topology(reading: connection)
        return AuroraInstanceInfo(auroraVersion: version.trimmingCharacters(in: .whitespaces), serverID: serverID, isWriter: !isReadOnly,
                                  topology: topology, readAt: Date())
    }

    /// The cluster’s instances as the connection’s instance sees them: the writer first, then the readers by name.
    /// Empty when the server won’t show `replica_host_status`.
    func topology(reading connection: any RelationalConnection) async throws -> [AuroraReplicaStatus] {
        let result: RelationalResult
        do {
            result = try await connection.query(Self.topologyQuery)
        } catch let error as any RelationalServerError where !error.isTimeout && !AuroraFailover.isLostConnection(error) {
            return []
        }
        return Self.current(result.rows.compactMap(Self.status(from:)))
    }

    /// One system variable’s value; nil when the server doesn’t know it.
    private func variable(_ name: String, on connection: any RelationalConnection) async throws -> String? {
        do {
            return try await connection.query("SELECT @@" + name).rows.first?.first ?? nil
        } catch let error as any RelationalServerError where error.serverMessage.number == Self.unknownVariableError {
            return nil
        }
    }

    // MARK: Reading rows

    /// A topology row: `SERVER_ID`, `SESSION_ID`, `CPU`, `REPLICA_LAG_IN_MILLISECONDS`, `LAST_UPDATE_TIMESTAMP`; nil
    /// for a row without a server ID.
    static func status(from row: RelationalRow) -> AuroraReplicaStatus? {
        func value(_ index: Int) -> String? {
            guard row.indices.contains(index), let text = row[index]?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
            return text
        }
        guard let serverID = value(0) else { return nil }
        return AuroraReplicaStatus(serverID: serverID, sessionID: value(1) ?? "", replicaLagMs: value(3).flatMap(Double.init),
                                   cpuPercent: value(2).flatMap(Double.init), lastUpdate: value(4).flatMap(utcDate))
    }

    /// The rows that are current, one per instance (its newest), the writer first and then the readers by name.
    static func current(_ statuses: [AuroraReplicaStatus]) -> [AuroraReplicaStatus] {
        var newestByServer: [String: AuroraReplicaStatus] = [:]
        for status in statuses {
            if let kept = newestByServer[status.serverID], (kept.lastUpdate ?? .distantPast) >= (status.lastUpdate ?? .distantPast) { continue }
            newestByServer[status.serverID] = status
        }
        let newest = newestByServer.values.compactMap(\.lastUpdate).max()
        let kept = newestByServer.values.filter { status in
            guard !status.isWriter, let newest, let updated = status.lastUpdate else { return true }
            return newest.timeIntervalSince(updated) <= staleAfterSeconds
        }
        return kept.sorted { lhs, rhs in
            if lhs.isWriter != rhs.isWriter { return lhs.isWriter }
            if lhs.isWriter { return (lhs.lastUpdate ?? .distantPast) > (rhs.lastUpdate ?? .distantPast) }
            return lhs.serverID < rhs.serverID
        }
    }

    /// Whether a variable’s value means on: "1", "ON", "TRUE" in any case.
    static func flag(_ text: String?) -> Bool {
        guard let text = text?.trimmingCharacters(in: .whitespaces).uppercased() else { return false }
        return text == "1" || text == "ON" || text == "TRUE"
    }

    /// A `DATETIME(6)` read as UTC: "2026-12-01 12:00:00.123456" (or with a "T"), fractional seconds optional.
    static func utcDate(_ text: String) -> Date? {
        let parts = text.split(whereSeparator: { $0 == " " || $0 == "T" })
        guard parts.count == 2 else { return nil }
        let day = parts[0].split(separator: "-")
        let time = parts[1].split(separator: ":")
        guard day.count == 3, time.count == 3, let year = Int(day[0]), let month = Int(day[1]), let dayOfMonth = Int(day[2]), let hour = Int(time[0]),
              let minute = Int(time[1]) else { return nil }
        let secondParts = time[2].split(separator: ".", maxSplits: 1)
        guard let second = secondParts.first.flatMap({ Int($0) }) else { return nil }
        var fraction = 0.0
        if secondParts.count == 2 {
            guard let value = Double("0." + secondParts[1]) else { return nil }
            fraction = value
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let components = DateComponents(year: year, month: month, day: dayOfMonth, hour: hour, minute: minute, second: second)
        return calendar.date(from: components)?.addingTimeInterval(fraction)
    }
}
