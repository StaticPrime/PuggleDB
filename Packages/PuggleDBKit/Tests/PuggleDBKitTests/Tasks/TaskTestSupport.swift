import Foundation
import Testing
@testable import PuggleDBKit

/// Helpers shared by the tasks' tests: fixed calendars and clocks, dates written as UTC text, and sessions handed out
/// by connection as the app hands them out.
enum TaskTest {
    /// A Gregorian calendar in a time zone, weeks starting on Sunday.
    static func calendar(_ zone: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        calendar.firstWeekday = 1
        return calendar
    }

    static let newYork = calendar("America/New_York")

    /// "2026-11-28T08:00:00Z" as a date.
    static func utc(_ text: String) -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = text.contains(".") ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
        return formatter.date(from: text)!
    }

    /// A date as UTC text, to compare with what a test expects.
    static func text(_ date: Date?) -> String? {
        date.map { ISO8601DateFormatter().string(from: $0) }
    }

    /// 3:00 AM in New York on Nov 28, 2026, when the runner's runs start: a dated export's names end " 2026-11-28 03.00".
    static let runTime = utc("2026-11-28T08:00:00Z")

    /// A connection's ID, by name, the same on every call.
    static func id(_ name: String) -> ConnectionProfile.ID {
        var bytes = Array(name.utf8.prefix(16))
        bytes += Array(repeating: 0, count: 16 - bytes.count)
        return ConnectionProfile.ID(UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9], bytes[10], bytes[11],
                                                bytes[12], bytes[13], bytes[14], bytes[15])))
    }

    /// A location of a file or folder that's there, or (`bookmarksFolder`) kept by its folder.
    static func location(_ url: URL, isFolder: Bool = false, bookmarksFolder: Bool = false) throws -> TaskLocation {
        try TaskLocation(url: url, isFolder: isFolder, bookmarksFolder: bookmarksFolder)
    }

    /// A location as the tasks' file keeps it, for tests that never reach it: its bookmark is any data, and a file is
    /// kept by its folder.
    static func storedLocation(_ path: String, isFolder: Bool) throws -> TaskLocation {
        var stored: [String: Any] = ["bookmark": Data([1, 2, 3]).base64EncodedString(), "path": path, "isFolder": isFolder]
        if !isFolder { stored["fileName"] = URL(fileURLWithPath: path).lastPathComponent }
        return try JSONDecoder().decode(TaskLocation.self, from: JSONSerialization.data(withJSONObject: stored))
    }

    /// A summary with plain spaces: the locale's times put a narrow no-break space before AM and PM.
    static func plain(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{202F}", with: " ")
    }
}

/// Hands out sessions by connection, as the app does, counting what was asked for; a connection it doesn't have is
/// one that was deleted.
final class SessionBook: Sendable {
    private let sessions: [ConnectionProfile.ID: any MongoSession]
    private let failure: (any Error & Sendable)?
    private let asked = LockedValue<[ConnectionProfile.ID]>([])

    init(_ sessions: [ConnectionProfile.ID: any MongoSession], failing failure: (any Error & Sendable)? = nil) {
        self.sessions = sessions
        self.failure = failure
    }

    /// The connections asked for, in order.
    var requests: [ConnectionProfile.ID] { asked.value }

    var runner: TaskRunner {
        TaskRunner(sessions: { [self] id in
            asked.withLock { $0.append(id) }
            if let failure { throw failure }
            guard let session = sessions[id] else { throw TaskRunner.MissingConnection(id) }
            return session
        }, calendar: TaskTest.newYork, now: { TaskTest.runTime })
    }
}

extension TaskRun {
    /// The reason of a failed run, or nil.
    var failure: String? {
        if case .failed(let reason) = outcome { reason } else { nil }
    }
}
