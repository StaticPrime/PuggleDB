import Foundation

/// How a `$currentOp` entry is read, and how a listing of them is put in order. The shapes are MongoDB 8.0's: an
/// operation (`type: "op"`, with an `opid` while it runs), an idle connection (an "op" that isn't active, without an
/// `opid`), one of the server's own threads (`isFromUserConnection: false`, no client), an idle cursor (`type:
/// "idleCursor"`, its command in `cursor.originatingCommand`) and an idle session (`type: "idleSession"`).
enum CurrentOperationListing {
    /// What identifies an entry: its opid; for an idle cursor or session, its cursor ID or session ID; otherwise its
    /// description ("conn42", "TTLMonitor"), with the shard first on a sharded cluster. Several of the server's threads
    /// share a description, so a listing still numbers repeats (`listed(_:)`).
    static func identifier(of document: BSONDocument, opid: BSONValue?, type: String?, shard: String?) -> String {
        if let opid { return StatusReading.label(opid) }
        let place = shard.map { $0 + " " } ?? ""
        if type == "idleCursor", let cursorID = document["cursor"]?.documentValue?["cursorId"] {
            return place + "cursor " + StatusReading.label(cursorID)
        }
        if type == "idleSession", let session = document["lsid"]?.documentValue?["id"] {
            return place + "session " + StatusReading.label(session)
        }
        if let description = StatusReading.text(document["desc"]) { return place + description }
        if let connection = StatusReading.int(document["connectionId"]) { return place + "conn\(connection)" }
        return place + "operation"
    }

    /// The command an entry runs: a getMore's is the command that opened its cursor, as is an idle cursor's. An empty
    /// command (the server's own threads show `{}`) is none.
    static func command(of document: BSONDocument) -> BSONDocument? {
        let originating = document["originatingCommand"]?.documentValue
            ?? document["cursor"]?.documentValue?["originatingCommand"]?.documentValue
        var command = document["command"]?.documentValue
        if let first = command?.keys.first, first == "getMore" || first == "getmore", let originating { command = originating }
        if command == nil || command?.isEmpty == true { command = originating }
        guard let command, !command.isEmpty else { return nil }
        return command
    }

    /// Whether an entry is the server's own work, without a client connection. 8.0 says so in `isFromUserConnection`;
    /// without it, an entry with no client and no connection is the server's, except idle cursors and sessions, which
    /// belong to a client that isn't running anything.
    static func isSystem(_ document: BSONDocument, type: String?) -> Bool {
        if case .bool(let fromUser)? = document["isFromUserConnection"] { return !fromUser }
        if type == "idleSession" || type == "idleCursor" { return false }
        return document["client"] == nil && document["client_s"] == nil && document["connectionId"] == nil
    }

    /// The entries a listing shows: each with an ID no other has (repeats numbered in the server's order: "js",
    /// "js (2)"), then the longest-running first, and entries without a running time (idle ones) after, in the
    /// server's order.
    static func listed(_ entries: [CurrentOperation]) -> [CurrentOperation] {
        var used: Set<String> = []
        let named = entries.map { entry -> CurrentOperation in
            var entry = entry
            var candidate = entry.id
            var number = 1
            while used.contains(candidate) {
                number += 1
                candidate = "\(entry.id) (\(number))"
            }
            used.insert(candidate)
            entry.id = candidate
            return entry
        }
        return named.enumerated().sorted { lhs, rhs in
            switch (runningTime(lhs.element), runningTime(rhs.element)) {
            case let (left?, right?) where left != right: left > right
            case (.some, nil): true
            case (nil, .some): false
            default: lhs.offset < rhs.offset
            }
        }.map(\.element)
    }

    /// Microseconds an entry has been running, from `microsecs_running`, else `secs_running`.
    private static func runningTime(_ entry: CurrentOperation) -> Int64? {
        entry.microsecondsRunning ?? entry.secondsRunning.map { Int64($0) * 1_000_000 }
    }
}
