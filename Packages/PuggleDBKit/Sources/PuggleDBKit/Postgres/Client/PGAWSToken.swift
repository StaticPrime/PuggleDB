import Foundation

/// PostgreSQL’s name for the token Amazon RDS and Aurora PostgreSQL take as a password for IAM database
/// authentication: the shared `RDSAuthToken`, made and read the same way.
///
///     db.abc123.us-east-1.rds.amazonaws.com:5432/?Action=connect&DBUser=alice&X-Amz-Algorithm=AWS4-HMAC-SHA256&…&X-Amz-Signature=…
enum PGRDSAuthToken {
    static let service = RDSAuthToken.service
    static let lifetimeSeconds = RDSAuthToken.lifetimeSeconds

    /// A token for `host`, signed and written with the host in lower case however it’s typed, as AWS writes an endpoint’s
    /// name and its command line signs it: a token signed for `MyDB.…` isn’t one for the endpoint `mydb.…`.
    static func make(host: String, port: Int, user: String, region: String, credentials: AWSCredentials, date: Date) -> String {
        RDSAuthToken.make(host: host.lowercased(), port: port, user: user, region: region, credentials: credentials, date: date)
    }

    /// The region in an RDS host name: `us-east-1` in `db.abc123.us-east-1.rds.amazonaws.com` (or `….amazonaws.com.cn`).
    static func region(forHost host: String) -> String? {
        RDSAuthToken.region(fromHost: host)
    }
}
