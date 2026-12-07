import Foundation

/// What a local Redshift stand-in saw, in order, for tests to check what a client did: `redshift-standin` writes each as
/// a JSON line on standard error, and the `statement` events are the corpus a live round replays against Redshift.
public enum RedshiftStandInEvent: Sendable, Hashable {
    /// A client connected to an endpoint (its host name).
    case connected(endpoint: String)
    /// A connection was turned away before any sign-in: a paused cluster, a stand-in that's stopping, too many sessions.
    case refused(endpoint: String, reason: String)
    /// A sign-in: who, how (`cleartext`, `md5`, `sha256`, `token`), and "ok" or why it was refused.
    case signIn(endpoint: String, user: String, method: String, outcome: String)
    /// A session began after its sign-in: its process ID, database, sign-in method (as `signIn` names it) and protocol
    /// level, and the startup parameters the client sent (`application_name`, `driver_version`, `os_version`,
    /// `plugin_name`…), as Redshift's connection log keeps them.
    case sessionStarted(endpoint: String, user: String, session: Int32, database: String, method: String, protocolLevel: Int, parameters: [String: String])
    /// A statement a session sent, one for each the query log records: the session's process ID, the database user it
    /// runs as, its database, the statement's query ID in the log (nil when it has none), its text as the log keeps it
    /// (passwords masked), the rules that fired, and what the front did with it (`forward`, `answer`, `refuse`, `gap`, or
    /// `load` for a COPY or UNLOAD the stand-in's loader ran).
    case statement(session: Int32, user: String, database: String, query: Int64?, text: String, rules: [String], action: String)
    /// Something Redshift does that the stand-in doesn't.
    case gap(session: Int32, message: String)
    /// A request reached the fake AWS endpoint: the service ("redshift", "redshift-serverless", "sts"…), the action and
    /// the status sent.
    case awsRequest(service: String, action: String, status: Int)
    /// A cluster, workgroup, namespace or snapshot changed state: its name and its new state, as AWS spells it.
    case stateChanged(resource: String, status: String)
    /// A session ended: whose, and why ("the client left", "the cluster is pausing").
    case sessionEnded(endpoint: String, user: String, reason: String)

    /// The event as one JSON object on one line: `{"event":"signIn","endpoint":…}`.
    public var jsonLine: String {
        var fields: [String: Any]
        switch self {
        case .connected(let endpoint): fields = ["event": "connected", "endpoint": endpoint]
        case .refused(let endpoint, let reason): fields = ["event": "refused", "endpoint": endpoint, "reason": reason]
        case .signIn(let endpoint, let user, let method, let outcome):
            fields = ["event": "signIn", "endpoint": endpoint, "user": user, "method": method, "outcome": outcome]
        case .sessionStarted(let endpoint, let user, let session, let database, let method, let protocolLevel, let parameters):
            fields = ["event": "sessionStarted", "endpoint": endpoint, "user": user, "session": Int(session), "database": database,
                      "method": method, "protocolLevel": protocolLevel, "parameters": parameters]
        case .statement(let session, let user, let database, let query, let text, let rules, let action):
            fields = ["event": "statement", "session": Int(session), "user": user, "database": database, "text": text, "rules": rules, "action": action]
            if let query { fields["query"] = query }
        case .gap(let session, let message): fields = ["event": "gap", "session": Int(session), "message": message]
        case .awsRequest(let service, let action, let status): fields = ["event": "awsRequest", "service": service, "action": action, "status": status]
        case .stateChanged(let resource, let status): fields = ["event": "state", "resource": resource, "status": status]
        case .sessionEnded(let endpoint, let user, let reason): fields = ["event": "sessionEnded", "endpoint": endpoint, "user": user, "reason": reason]
        }
        let data = (try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
