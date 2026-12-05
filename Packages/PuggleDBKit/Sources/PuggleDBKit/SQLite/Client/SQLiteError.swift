import Foundation

/// Why a SQLite database couldn't be opened, or a statement failed, in a sentence the person can act on. A statement's
/// error arrives as every kind's does (a `.message` event, thrown as `RelationalStatementError` by the conveniences that
/// gather a run), with SQLite's extended result code as the message's `number` and its name as its `code`
/// ("SQLITE_CONSTRAINT_UNIQUE"); opening a database, and the session's own calls, throw `SQLiteError`.
public struct SQLiteError: RelationalServerError, Hashable {
    /// What went wrong, for the app to act on.
    public enum Reason: Hashable, Sendable {
        /// Another connection (often another app) held a lock the statement needed for longer than the busy timeout.
        case busy
        /// The database, or the connection, can only be read.
        case readOnly
        /// The file isn't a SQLite database, or it's encrypted.
        case notADatabase
        /// The file couldn't be opened for a reason that isn't one of the others.
        case cantOpen
        /// PuggleDB may not reach the file (the profile has no bookmark, it no longer resolves, or the sandbox refused
        /// it): the person picks the file in an open panel.
        case fileAccessNeeded
        /// SQLite's files beside the database (`-wal`, `-shm`, `-journal`) can't be reached: the person gives PuggleDB the
        /// folder, which becomes the profile's `folderBookmark`.
        case folderAccessNeeded(folder: URL)
        /// The file isn't where it was, and its bookmark can't find it.
        case fileMissing
        /// The disk is full.
        case diskFull
        /// The file is damaged.
        case corrupt
        /// A constraint refused the change: the message names it when SQLite does.
        case constraint
        /// The statement was stopped (`sqlite3_interrupt`).
        case interrupted
        /// The statement ran past its time limit (`RelationalExecuteOptions.timeout`) and was stopped.
        case timeout
        /// Anything else: the message is SQLite's.
        case other
    }

    public var reason: Reason
    /// SQLite's extended result code (2067 for `SQLITE_CONSTRAINT_UNIQUE`); 0 for PuggleDB's own checks.
    public var code: Int32
    public var serverMessage: RelationalMessage

    public init(_ reason: Reason, code: Int32 = 0, message: String, detail: String? = nil) {
        self.reason = reason
        self.code = code
        serverMessage = RelationalMessage(severity: .error, code: SQLiteError.codeName(code), number: code == 0 ? nil : Int(code), message: message,
                                          detail: detail)
    }

    /// Only a statement's own time limit is a timeout: a busy database is a lock wait.
    public var isTimeout: Bool { reason == .timeout }

    public var errorDescription: String? {
        [serverMessage.message, serverMessage.detail].compactMap { $0 }.joined(separator: "\n")
    }

    /// The name of a SQLite result code, primary or extended: "SQLITE_BUSY", "SQLITE_CONSTRAINT_UNIQUE"; empty for 0.
    public static func codeName(_ code: Int32) -> String {
        code == 0 ? "" : SQLiteResultCodes.name(of: code)
    }
}
