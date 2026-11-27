import Foundation

/// Why a database operation failed. Messages are readable, quote the server, and never contain
/// credentials.
public enum DatabaseError: Error, Hashable, Sendable, LocalizedError {
    /// The server refused the command.
    case server(ServerError)
    /// The server couldn't be reached, or the connection dropped.
    case connection(message: String)
    /// A reply lacked something the app needs.
    case invalidReply(InvalidReplyError)
    /// The profile can't be used as it is: a bad CA certificate, an untrusted server certificate,
    /// a failed SRV lookup, a missing client certificate, …
    case configuration(message: String)
    /// The profile is read-only, so the client refused the command before sending it.
    case readOnly
    /// A write the app refused before sending it, because the server would read it differently
    /// from what was meant or refuse it anyway: an update without operators, a 17 MB document, …
    case invalidWrite(message: String)
    /// A write was sent, but its answer never came: it was cancelled, the connection dropped, the
    /// reply deadline passed or the window disconnected. Some changes may have been made.
    case writeOutcomeUnknown(message: String, connectionLost: Bool)

    /// The server's `MaxTimeMSExpired`.
    public static let maxTimeExpiredCode = 50
    /// The server's `Unauthorized`.
    public static let unauthorizedCode = 13
    /// The server's `AuthenticationFailed`.
    public static let authenticationFailedCode = 18

    /// A write cancelled after it was sent.
    public static let writeStopped = DatabaseError.writeOutcomeUnknown(
        message: "The write was stopped before the server answered, so some changes may have been made.",
        connectionLost: false
    )

    /// A write in flight when its window disconnected.
    public static let writeDisconnected = DatabaseError.writeOutcomeUnknown(
        message: "The window disconnected before the server answered the write, so some changes may have been made.",
        connectionLost: false
    )

    /// A write that ended with `cause` after some of it was sent. A lost connection still
    /// offers Retry.
    public static func writeInterrupted(by cause: DatabaseError) -> DatabaseError {
        let detail = cause.errorDescription ?? "The write failed."
        return .writeOutcomeUnknown(
            message: detail + " The write’s outcome is unknown, so some changes may have been made.",
            connectionLost: cause.isConnectionFailure
        )
    }

    public var errorDescription: String? {
        switch self {
        case .server(let error): ConnectionString.redactingCredentials(in: error.detail)
        case .connection(let message): ConnectionString.redactingCredentials(in: message)
        case .invalidReply(let error): error.description
        case .configuration(let message): ConnectionString.redactingCredentials(in: message)
        case .readOnly: "This connection is read-only. PuggleDB never writes to a read-only connection."
        case .invalidWrite(let message): ConnectionString.redactingCredentials(in: message)
        case .writeOutcomeUnknown(let message, _): ConnectionString.redactingCredentials(in: message)
        }
    }

    /// The server's error code, for "(code 18, AuthenticationFailed)".
    public var serverCode: Int? {
        if case .server(let error) = self { error.code } else { nil }
    }

    /// Ran past its `maxTimeMS`: a count that timed out makes the pager say "of many".
    public var isTimeout: Bool { serverCode == Self.maxTimeExpiredCode }

    /// The server didn't accept the credentials (wrong password, unknown user, or a certificate
    /// it doesn't know).
    public var isAuthenticationFailure: Bool { serverCode == Self.authenticationFailedCode }

    /// The connection is gone, so the sidebar shows "Couldn’t Connect" with Retry.
    public var isConnectionFailure: Bool {
        switch self {
        case .connection: true
        case .writeOutcomeUnknown(_, let connectionLost): connectionLost
        default: false
        }
    }
}
