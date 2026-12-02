import Foundation
import Network

/// What a failover looks like from a connection, so the client and the app agree on when to reconnect and for how long.
///
/// During a failover Aurora drops the writer’s connections; for a few seconds afterwards stale DNS can still send a new
/// connection to the old writer, now a reader, where writes fail as read-only. The way through is to reconnect to the
/// cluster endpoint with fresh DNS, check that `@@innodb_read_only` is 0 there, and try again for up to a minute and a
/// half. A sign-in with a secret that’s refused (1045) may mean the secret was rotated: read it again and sign in once
/// more.
public enum AuroraFailover {
    /// How long to keep trying to reach the new writer after a failover: Aurora usually needs under 30 seconds and
    /// sometimes a minute, and stale DNS adds a few seconds.
    public static let reconnectLimit: Duration = .seconds(90)
    /// How long to wait between tries.
    public static let retryInterval: Duration = .seconds(2)

    /// Whether `error` is a statement the server refused as read-only (1290, 1792, 1836). On a connection meant for the
    /// writer (the cluster endpoint, or the writer’s own endpoint) it’s what an old writer says just after a failover;
    /// on a reader it only means the instance is a reader.
    public static func isReadOnlyAfterFailover(_ error: any Error) -> Bool {
        errorNumber(error).map { MySQLServerError.readOnlyCodes.contains($0) } ?? false
    }

    /// Whether `error` means the connection is gone: the server ended it or shut down (an error such as 1053, 1927 or
    /// 4031, or any error whose SQLSTATE is a connection exception, class 08), the client lost it (2006, 2013), or the
    /// network closed it (a reset, a broken pipe, an unreachable network, a timeout, `DatabaseError.connection`).
    public static func isLostConnection(_ error: any Error) -> Bool {
        if let number = errorNumber(error), MySQLServerError.lostConnectionCodes.contains(number) { return true }
        if let state = (error as? any RelationalServerError)?.serverMessage.code, state.hasPrefix("08"), state.count == 5 { return true }
        if let code = posixCode(error), lostTransportCodes.contains(code) { return true }
        return (error as? DatabaseError)?.isConnectionFailure ?? false
    }

    /// Whether to open the connection again (to the cluster endpoint, with fresh DNS) and try again, for up to
    /// `reconnectLimit`, after a session that was working fails: after a lost connection; after a refused connection
    /// (2002, 2003, or the network’s “connection refused”), which is an instance restarting; or after a read-only
    /// refusal on a connection meant for the writer (`expectingWriter`). Never after a refused sign-in or a missing
    /// privilege, which trying again can’t fix.
    public static func shouldReconnect(after error: any Error, expectingWriter: Bool = true) -> Bool {
        if let number = errorNumber(error), MySQLServerError.accessDeniedCodes.contains(number) { return false }
        if isLostConnection(error) || (expectingWriter && isReadOnlyAfterFailover(error)) { return true }
        if let number = errorNumber(error), refusedConnectionCodes.contains(number) { return true }
        return posixCode(error) == .ECONNREFUSED
    }

    /// Whether a sign-in with a secret from AWS Secrets Manager should read the secret again and sign in once more: the
    /// server refused the user name and password (1045), which is what a rotated secret looks like. A cached password
    /// stops working when Secrets Manager rotates it; if the secret read again has the same password, the rotation may
    /// still be finishing, so wait a couple of seconds before the last try. Other refusals (no access to a database, a
    /// missing privilege) aren’t about the password.
    public static func shouldRefetchSecret(after error: any Error) -> Bool {
        errorNumber(error) == accessDeniedSignInCode
    }

    /// MySQL’s refused sign-in (ER_ACCESS_DENIED_ERROR): “Access denied for user … (using password: YES)”.
    static let accessDeniedSignInCode = 1045
    /// The client’s “can’t connect” errors (CR_CONNECTION_ERROR, CR_CONN_HOST_ERROR).
    static let refusedConnectionCodes: Set<Int> = [2002, 2003]
    /// The network’s ways of saying a connection is gone.
    static let lostTransportCodes: Set<POSIXErrorCode> = [.ECONNRESET, .EPIPE, .ENOTCONN, .ECONNABORTED, .ETIMEDOUT, .ENETDOWN, .ENETUNREACH,
                                                         .ENETRESET, .EHOSTDOWN, .EHOSTUNREACH, .ESHUTDOWN]

    /// The MySQL error number an error carries: a `MySQLServerError`’s code, or a gathered statement error’s number.
    private static func errorNumber(_ error: any Error) -> Int? {
        (error as? any RelationalServerError)?.serverMessage.number
    }

    /// The POSIX code of a network error from Network.framework or the system.
    private static func posixCode(_ error: any Error) -> POSIXErrorCode? {
        if let error = error as? NWError, case .posix(let code) = error { return code }
        return (error as? POSIXError)?.code
    }
}
