import Foundation

/// The token Amazon RDS and Amazon Aurora take as a password for IAM database authentication: a URL for the `connect`
/// action on the server, presigned with AWS Signature Version 4 for the `rds-db` service, without its `https://`. It’s
/// good for 15 minutes and is checked only when signing in, so a session outlives it; a new one is made for each
/// connection (or reused for a few minutes, as AWS advises).
///
///     db.abc123.us-east-1.rds.amazonaws.com:3306/?Action=connect&DBUser=alice&X-Amz-Algorithm=AWS4-HMAC-SHA256&…&X-Amz-Signature=…
///
/// The signed request is `GET /` with only the `host` header (`host:port`, the port always written) and an empty body;
/// its query is `Action`, `DBUser`, the algorithm, the credential scope, the date, `X-Amz-Expires=900`, the signed
/// headers and, for temporary credentials, `X-Amz-Security-Token`, sorted and percent-encoded, with the signature last.
/// A MySQL sign-in sends it in clear, with the `mysql_clear_password` plug-in, so PuggleDB sends it only over TLS:
/// neither MySQL nor AWS promises that the server asks for it only over TLS.
public enum RDSAuthToken {
    /// The service the token is signed for.
    public static let service = "rds-db"
    /// How long a token is good for, in seconds (`X-Amz-Expires`).
    public static let lifetimeSeconds = 900

    /// A token for signing in to `host:port` as the database user `user`, signed with `credentials` for `region` at
    /// `date`. The host is signed as it’s given, so pass the endpoint’s name as AWS writes it, the one connected to:
    /// AWS refuses a token made for an IP address or for a DNS name of your own.
    public static func make(host: String, port: Int, user: String, region: String, credentials: AWSCredentials, date: Date = Date()) -> String {
        let hostPort = "\(host):\(port)"
        let scope = AWSSignatureV4.Scope(date: date, region: region, service: service)
        var query: [(name: String, value: String)] = [
            ("Action", "connect"),
            ("DBUser", user),
            ("X-Amz-Algorithm", AWSSignatureV4.algorithm),
            ("X-Amz-Credential", "\(credentials.accessKeyID)/\(scope.text)"),
            ("X-Amz-Date", AWSSignatureV4.amzDate(date)),
            ("X-Amz-Expires", String(lifetimeSeconds)),
            ("X-Amz-SignedHeaders", "host"),
        ]
        if let token = credentials.sessionToken { query.append(("X-Amz-Security-Token", token)) }
        let request = AWSSignatureV4.Request(method: "GET", path: "/", query: query, headers: [("host", hostPort)])
        let signature = AWSSignatureV4.signature(for: request, secretAccessKey: credentials.secretAccessKey, scope: scope)
        var pairs: [(name: String, value: String)] = []
        for item in query {
            pairs.append((PercentEncoding.encode(item.name), PercentEncoding.encode(item.value)))
        }
        pairs.sort { lhs, rhs in lhs.name == rhs.name ? lhs.value < rhs.value : lhs.name < rhs.name }
        var parts: [String] = pairs.map { pair in pair.name + "=" + pair.value }
        parts.append("X-Amz-Signature=" + signature)
        return hostPort + "/?" + parts.joined(separator: "&")
    }

    /// The region in an RDS host name: `us-east-1` in `db.abc123.us-east-1.rds.amazonaws.com` (or `….amazonaws.com.cn`),
    /// whether it’s an instance’s, a cluster’s (`….cluster-abc123.…`), a reader’s or a custom endpoint’s; nil for any
    /// other name.
    public static func region(fromHost host: String) -> String? {
        let labels = host.lowercased().split(separator: ".").map(String.init)
        for index in labels.indices.dropFirst() where labels[index] == "rds" && labels.indices.contains(index + 1) && labels[index + 1] == "amazonaws" {
            return labels[index - 1]
        }
        return nil
    }
}
