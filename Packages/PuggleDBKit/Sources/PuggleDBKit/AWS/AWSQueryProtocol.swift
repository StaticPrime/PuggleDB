import Foundation

/// AWS’s Query protocol, which the Amazon Redshift API and AWS STS speak as the RDS API does: a form-encoded `POST /`
/// naming the action and the API’s version, lists numbered from 1 under their items’ name (`DbGroups.DbGroup.1=…`),
/// and an XML reply, `<ActionResponse><ActionResult>…</ActionResult><ResponseMetadata>…`, whose times are ISO 8601 in UTC.
enum AWSQueryProtocol {
    /// The content type of every request.
    static let contentType = "application/x-www-form-urlencoded; charset=utf-8"

    /// The body for `action` of the API `version` with `parameters`: `Action=…&Version=…&…`, every name and value
    /// RFC 3986-encoded, in the order given.
    static func form(_ action: String, version: String, _ parameters: [(name: String, value: String)]) -> Data {
        let pairs = [("Action", action), ("Version", version)] + parameters
        return Data(pairs.map { PercentEncoding.encode($0.0) + "=" + PercentEncoding.encode($0.1) }.joined(separator: "&").utf8)
    }

    /// A list as the protocol numbers it: `DbGroups.DbGroup.1=a&DbGroups.DbGroup.2=b` for
    /// `list("DbGroups", item: "DbGroup", ["a", "b"])`; nothing for an empty list, which AWS would read as one empty item.
    static func list(_ name: String, item: String, _ values: [String]) -> [(name: String, value: String)] {
        values.enumerated().map { (name + "." + item + "." + String($0.offset + 1), $0.element) }
    }

    /// How the protocol writes a yes or no.
    static func bool(_ value: Bool) -> String {
        value ? "true" : "false"
    }

    /// The `<ActionResult>` of a reply to `action`; nil when the reply isn’t one (not XML, or another shape). A reply
    /// without a result element, from an action that returns nothing, gets an empty one.
    static func result(_ action: String, in data: Data) -> AWSXMLElement? {
        guard let root = AWSXMLElement.parse(data), root.name == action + "Response" else { return nil }
        return root.child(action + "Result") ?? AWSXMLElement(name: action + "Result")
    }
}

/// The times AWS’s replies carry, as ISO 8601 text in UTC with or without milliseconds (`2019-12-27T19:44:51.001Z`,
/// `2020-01-12T23:15:00Z`, or with an offset), or in JSON as seconds since 1970.
enum AWSTimestamp {
    /// The time in `text`; nil for anything else.
    static func date(_ text: String?) -> Date? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        if let date = try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) { return date }
        if let date = try? Date(text, strategy: Date.ISO8601FormatStyle()) { return date }
        if let seconds = Double(text), seconds.isFinite { return Date(timeIntervalSince1970: seconds) }
        return nil
    }

    /// How a request writes a time: "2026-12-07T12:00:00Z".
    static func text(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle())
    }
}

extension AWSXMLElement {
    /// The first child named `name` as a time (`2019-12-27T19:44:51.001Z`); nil when it’s missing or isn’t one.
    func date(_ name: String) -> Date? {
        AWSTimestamp.date(string(name))
    }

    /// The trimmed texts of the items of the list in the first child named `name`, empty ones left out:
    /// `<ImportTablesCompleted><member>a</member></ImportTablesCompleted>` gives `["a"]`.
    func strings(_ name: String) -> [String] {
        items(name).map(\.trimmedText).filter { !$0.isEmpty }
    }
}

extension AWSHTTPClient {
    /// Sends one Query-protocol action to `service` (its signing name, which also starts its IAM actions:
    /// "redshift"), signed, and returns the reply’s `<ActionResult>`. `changes` marks an action that changes something
    /// (a pause, a resize), tried again only when AWS throttled it. Throws `AWSServiceError`, with the code
    /// `PuggleDB.UnreadableReply` for a reply of another shape.
    func query(service: String, version: String, action: String, _ parameters: [(name: String, value: String)], region: String,
               credentials: AWSCredentials, changes: Bool = false) async throws -> AWSXMLElement {
        let reply = try await send(service: service, region: region, credentials: credentials, headers: [("content-type", AWSQueryProtocol.contentType)],
                                   body: AWSQueryProtocol.form(action, version: version, parameters), action: service + ":" + action,
                                   retriesServerErrors: !changes)
        guard let result = AWSQueryProtocol.result(action, in: reply.body) else {
            throw AWSServiceError.unreadableReply(action: service + ":" + action, status: reply.status, region: AWSRegion.named(region).code)
        }
        return result
    }

    /// The same for an action AWS takes without a signature (AWS STS’s `AssumeRoleWithSAML`), sent to the endpoint
    /// whose host starts with `endpoint` ("sts"); `iamPrefix` names its IAM actions ("sts") in sentences.
    func unsignedQuery(endpoint: String, iamPrefix: String, version: String, action: String, _ parameters: [(name: String, value: String)],
                       region: String) async throws -> AWSXMLElement {
        let reply = try await sendUnsigned(endpoint: endpoint, region: region, headers: [("content-type", AWSQueryProtocol.contentType)],
                                           body: AWSQueryProtocol.form(action, version: version, parameters), action: iamPrefix + ":" + action)
        guard let result = AWSQueryProtocol.result(action, in: reply.body) else {
            throw AWSServiceError.unreadableReply(action: iamPrefix + ":" + action, status: reply.status, region: AWSRegion.named(region).code)
        }
        return result
    }
}
