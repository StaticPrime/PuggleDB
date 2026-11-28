import Foundation

/// The connection itself failed: it closed, reset, timed out, or sent something unreadable. The
/// connection can't be used again; a read may be retried on another.
struct NetworkFailure: Error, Sendable {
    var error: DatabaseError
    /// The reply deadline (or the connect timeout) passed.
    var isTimeout = false
}

/// Turns what the client's parts throw into `DatabaseError`, the only error the session reports
/// besides `CancellationError`.
enum ErrorMapping {
    /// Codes for a server that isn't the primary, or stopped being one. The first three refuse an
    /// operation before it runs; the others interrupt one that was running.
    static let notPrimaryCodes: Set<Int> = [10107, 13435, 13436]
    static let steppedDownCodes: Set<Int> = [189, 11602]
    /// Codes for a server shutting down, which a read can retry on another member.
    static let shutdownCodes: Set<Int> = [91, 11600]
    static let notPrimaryCodeNames: Set<String> = [
        "NotWritablePrimary", "NotPrimaryNoSecondaryOk", "NotPrimaryOrSecondary", "NotMaster", "NotMasterNoSlaveOk",
        "NotMasterOrSecondary", "PrimarySteppedDown", "InterruptedDueToReplStateChange", "ShutdownInProgress",
        "InterruptedAtShutdown",
    ]
    /// Interruptions, which the server reports by failing the whole command after earlier
    /// statements were already made: MaxTimeMSExpired, ShutdownInProgress, ExceededTimeLimit,
    /// ClientDisconnect, InterruptedAtShutdown, Interrupted.
    static let interruptedCodes: Set<Int> = [50, 91, 262, 279, 11600, 11601]

    /// The server's NamespaceNotFound: a missing collection.
    static let namespaceNotFoundCode = 26
    /// The server's IndexNotFound: a missing index.
    static let indexNotFoundCode = 27
    /// The server's CommandNotFound, which servers before 4.4.2 answer `hello` with.
    static let commandNotFoundCode = 59
    /// The server's MechanismUnavailable.
    static let mechanismUnavailableCode = 334
    /// The server's UserNotFound, which X.509 sign-in answers for an unknown subject.
    static let userNotFoundCode = 11
    /// The server's ReauthenticationRequired: the connection's sign-in expired (an OIDC access token), so it ran
    /// nothing.
    static let reauthenticationRequiredCode = 391

    static func databaseError(_ error: any Error) -> any Error {
        switch error {
        case is CancellationError: return CancellationError()
        case let error as DatabaseError: return error
        case let error as NetworkFailure: return error.error
        case let error as ServerError: return DatabaseError.server(error)
        case let error as InvalidReplyError: return DatabaseError.invalidReply(error)
        case let error as BSONDecodingError: return DatabaseError.invalidReply(InvalidReplyError(field: "a document (\(error.reason))"))
        case let error as ConnectionStringError: return DatabaseError.configuration(message: error.localizedDescription)
        case let error as WireProtocolError: return DatabaseError.connection(message: error.description)
        default: return DatabaseError.connection(message: "The operation failed: \(error.localizedDescription)")
        }
    }

    /// A refusal that says the server isn't (or stopped being) the primary, or is shutting down.
    static func isNotPrimary(_ error: any Error) -> Bool {
        guard let refusal = serverRefusal(error) else { return false }
        if let code = refusal.code {
            return notPrimaryCodes.contains(code) || steppedDownCodes.contains(code) || shutdownCodes.contains(code)
        }
        if let name = refusal.codeName, notPrimaryCodeNames.contains(name) { return true }
        // Servers too old to send codes said so in words.
        let message = refusal.message.lowercased()
        return message.contains("not master") || message.contains("not primary") || message.contains("node is recovering")
    }

    /// The connection failed (as opposed to the server refusing the command).
    static func isNetworkFailure(_ error: any Error) -> Bool {
        error is NetworkFailure
    }

    /// The server's refusal in `error`, if that's what it is.
    static func serverRefusal(_ error: any Error) -> ServerError? {
        switch error {
        case let error as ServerError: error
        case let error as DatabaseError: if case .server(let refusal) = error { refusal } else { nil }
        default: nil
        }
    }

    // MARK: Writes

    /// A write's error. Before anything was sent it maps as any call's does. After, a cancel, a
    /// disconnect, a lost connection or an unreadable reply leaves the outcome unknown, and a
    /// server that's no longer the primary is a connection failure, so Retry reconnects.
    static func writeError(_ error: any Error, host: ServerAddress, sent: Bool, disconnected: Bool) -> any Error {
        guard sent else { return disconnected ? CancellationError() : databaseError(error) }
        if case .writeOutcomeUnknown? = error as? DatabaseError { return error }
        // A refusal that arrived is a known outcome, even when a cancel or disconnect came with it.
        if let refusal = serverRefusal(error) { return writeRefusal(refusal, host: host) }
        if disconnected { return DatabaseError.writeDisconnected }
        if error is CancellationError || Task.isCancelled { return DatabaseError.writeStopped }
        guard let mapped = databaseError(error) as? DatabaseError else { return DatabaseError.writeStopped }
        switch mapped {
        case .connection, .invalidReply:
            return DatabaseError.writeInterrupted(by: mapped)
        default:
            return mapped
        }
    }

    /// A sent write's refusal: a server that isn't the primary is a connection failure, and one
    /// interrupted mid-write leaves the outcome unknown.
    static func writeRefusal(_ refusal: ServerError, host: ServerAddress) -> DatabaseError {
        let code = refusal.code ?? 0
        let notPrimary = ConnectionString.redactingCredentials(in: refusal.detail)
            + ". \(host) isn’t the primary any more; Retry reconnects to the current one."
        if notPrimaryCodes.contains(code) { return .connection(message: notPrimary) }
        if steppedDownCodes.contains(code) { return .writeInterrupted(by: .connection(message: notPrimary)) }
        if interruptedCodes.contains(code) { return .writeInterrupted(by: .server(refusal)) }
        return .server(refusal)
    }

    // MARK: Authentication

    /// A refusal while signing in, with a sentence that says what to check. The server's code
    /// stays, so the message still reads "(code 18, AuthenticationFailed)".
    static func authenticationError(_ refusal: ServerError, mechanism: Authentication.Mechanism) -> DatabaseError {
        switch refusal.code {
        case DatabaseError.authenticationFailedCode?:
            let message = switch mechanism {
            case .x509:
                "Authentication failed: the server didn’t accept the client certificate. Check that $external has a user named after the certificate’s subject."
            case .plain:
                "Authentication failed: the LDAP server refused the user name or password."
            case .gssapi:
                "Authentication failed: the server didn’t accept the Kerberos ticket. Check that $external has a user named after the user principal."
            case .aws:
                "Authentication failed: AWS didn’t accept the credentials, or $external has no user for their IAM ARN. "
                    + "Check the access key ID, the secret access key and, for temporary credentials, the session token."
            case .oidc:
                "Authentication failed: the server didn’t accept the identity provider’s token. "
                    + "Check that the deployment trusts this identity provider and that your account may use the database."
            default:
                "Authentication failed: the user name or password is wrong."
            }
            return .server(ServerError(code: refusal.code, codeName: refusal.codeName ?? "AuthenticationFailed", message: message))
        case userNotFoundCode?:
            // X.509 names the subject it looked for; SCRAM never says a user is missing.
            let message = switch mechanism {
            case .x509: "Authentication failed: \(refusal.message). Create that user in $external, or choose another certificate."
            case .gssapi, .aws, .oidc: "Authentication failed: $external has no user for this identity. Ask the deployment’s administrator to add one."
            default: "Authentication failed: the user name or password is wrong."
            }
            return .server(ServerError(code: refusal.code, codeName: refusal.codeName ?? "UserNotFound", message: message))
        case mechanismUnavailableCode?:
            let name = mechanism == .automatic ? "the mechanism it offered" : mechanism.rawValue
            return .server(ServerError(
                code: refusal.code,
                codeName: refusal.codeName,
                message: "Authentication failed: the server doesn’t offer \(name) for this user. Choose another mechanism, or Automatic."
            ))
        default:
            return .server(refusal)
        }
    }
}

/// Whether any part of a write has gone to the server, which decides how its failure reads.
final class SentMark: Sendable {
    private let sent = LockedValue(false)

    func mark() {
        sent.set(true)
    }

    var isSent: Bool { sent.value }
}
