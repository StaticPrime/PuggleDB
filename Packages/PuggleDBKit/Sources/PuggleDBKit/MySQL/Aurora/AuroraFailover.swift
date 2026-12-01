import Foundation

/// What a failover looks like from a connection, so the client and the app agree on when to reconnect and for how long.
///
/// During a failover Aurora drops the writer’s connections; for a few seconds afterwards stale DNS can still send a new
/// connection to the old writer, now a reader, where writes fail as read-only. The way through is to reconnect to the
/// cluster endpoint with fresh DNS, check that `@@innodb_read_only` is 0 there, and try again for up to a minute and a
/// half.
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
    /// 4031), or the network dropped it.
    public static func isLostConnection(_ error: any Error) -> Bool {
        if let number = errorNumber(error), MySQLServerError.lostConnectionCodes.contains(number) { return true }
        return (error as? DatabaseError)?.isConnectionFailure ?? false
    }

    /// Whether to open the connection again (to the cluster endpoint, with fresh DNS) and try again, for up to
    /// `reconnectLimit`: after a lost connection, or after a read-only refusal on a connection meant for the writer
    /// (`expectingWriter`). Never after a refused sign-in or a missing privilege, which trying again can’t fix.
    public static func shouldReconnect(after error: any Error, expectingWriter: Bool = true) -> Bool {
        if let number = errorNumber(error), MySQLServerError.accessDeniedCodes.contains(number) { return false }
        return isLostConnection(error) || (expectingWriter && isReadOnlyAfterFailover(error))
    }

    /// The MySQL error number an error carries: a `MySQLServerError`’s code, or a gathered statement error’s number.
    private static func errorNumber(_ error: any Error) -> Int? {
        (error as? any RelationalServerError)?.serverMessage.number
    }
}
