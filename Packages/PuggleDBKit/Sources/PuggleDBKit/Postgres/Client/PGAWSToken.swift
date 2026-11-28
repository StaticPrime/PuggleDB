import Foundation

/// The token Amazon RDS and Aurora take as a password for IAM database authentication: a URL for the `connect` action
/// on the server, presigned with AWS Signature Version 4 for the `rds-db` service, without its `https://`. It's good
/// for 15 minutes; a new one is made for each connection.
///
///     db.abc123.us-east-1.rds.amazonaws.com:5432/?Action=connect&DBUser=alice&X-Amz-Algorithm=AWS4-HMAC-SHA256&…&X-Amz-Signature=…
enum PGRDSAuthToken {
    static let service = "rds-db"
    static let lifetimeSeconds = 900

    static func make(host: String, port: Int, user: String, region: String, credentials: AWSCredentials, date: Date) -> String {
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

    /// The region in an RDS host name: `us-east-1` in `db.abc123.us-east-1.rds.amazonaws.com` (or `….amazonaws.com.cn`).
    static func region(forHost host: String) -> String? {
        let labels = host.lowercased().split(separator: ".").map(String.init)
        for index in labels.indices.dropFirst() where labels[index] == "rds" && labels.indices.contains(index + 1) && labels[index + 1] == "amazonaws" {
            return labels[index - 1]
        }
        return nil
    }
}
