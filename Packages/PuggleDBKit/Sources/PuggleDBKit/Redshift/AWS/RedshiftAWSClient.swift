import Foundation

/// Amazon Redshift's AWS APIs in one region, signed with one set of AWS keys:
/// - the Amazon Redshift API for provisioned clusters (the Query protocol, version 2012-12-01, at
///   `redshift.<region>.amazonaws.com`);
/// - the Redshift Serverless API for workgroups and namespaces (JSON 1.1, `X-Amz-Target: RedshiftServerless.<Operation>`,
///   at `redshift-serverless.<region>.amazonaws.com`);
/// - AWS Secrets Manager, for the secrets Redshift's sign-ins keep there.
///
/// It reaches AWS only when a sign-in or a tool the person opened needs it, never to keep something alive or to look
/// around. Calls that change something (a pause, a resize, a snapshot, a capacity change) are tried again only when AWS
/// throttled them, since then AWS didn't act. Every refusal is an `AWSServiceError` whose sentence names the cluster,
/// workgroup, namespace, snapshot or secret it was about.
public struct RedshiftAWSClient: Sendable {
    /// The region every request goes to: "us-east-1".
    public var region: String
    /// The keys every request is signed with.
    public var credentials: AWSCredentials
    /// Sends the requests (tests shorten its waits).
    var http = AWSHTTPClient()

    public init(region: String, credentials: AWSCredentials) {
        self.region = AWSRegion.named(region).code
        self.credentials = credentials
    }

    /// The Amazon Redshift API's version, which every Query request names.
    static let version = "2012-12-01"
    /// What every Redshift Serverless operation's `X-Amz-Target` starts with.
    static let serverlessTarget = "RedshiftServerless"
    /// How many items each page of a list asks for: the most a page of either API holds.
    static let pageSize = 100

    // MARK: Requests

    /// Sends one Amazon Redshift API action and returns its `<ActionResult>`. `resource` (a cluster's identifier, a
    /// snapshot's) goes into the sentence of an error that's about it. `changes` marks an action that changes something.
    func redshift(_ action: String, _ parameters: [(name: String, value: String)], resource: String? = nil,
                  changes: Bool = false) async throws -> AWSXMLElement {
        do {
            return try await http.query(service: "redshift", version: Self.version, action: action, parameters, region: region,
                                        credentials: credentials, changes: changes)
        } catch var error as AWSServiceError {
            if error.resourceName == nil { error.resourceName = resource }
            throw error
        }
    }

    /// Sends one Redshift Serverless operation with `input` as its JSON object and returns the reply's object.
    /// `resource` (a workgroup's name, a namespace's) goes into the sentence of an error that's about it.
    func serverless(_ operation: String, _ input: [String: JSONInput], resource: String? = nil, changes: Bool = false) async throws -> AWSJSONValue {
        do {
            return try await http.json(service: "redshift-serverless", target: Self.serverlessTarget, operation: operation, input, region: region,
                                       credentials: credentials, changes: changes)
        } catch var error as AWSServiceError {
            if error.resourceName == nil { error.resourceName = resource }
            throw error
        }
    }

    /// Every item of an Amazon Redshift API list (`list`: "Clusters"), a page at a time, each page's `Marker` asking
    /// for the next.
    func redshiftList(_ action: String, list: String, _ parameters: [(name: String, value: String)], resource: String? = nil,
                      pageSize: Int = RedshiftAWSClient.pageSize) async throws -> [AWSXMLElement] {
        var items: [AWSXMLElement] = []
        var marker: String?
        var seen: Set<String> = []
        repeat {
            var page = parameters
            page.append(("MaxRecords", String(pageSize)))
            if let marker { page.append(("Marker", marker)) }
            let result = try await redshift(action, page, resource: resource)
            items += result.items(list)
            marker = result.string("Marker")
            // A marker seen before would only bring the same page back.
            if let next = marker, !seen.insert(next).inserted { break }
        } while marker != nil
        return items
    }

    /// Every item of a Redshift Serverless list (`list`: "workgroups"), a page at a time, each page's `nextToken`
    /// asking for the next.
    func serverlessList(_ operation: String, list: String, _ input: [String: JSONInput] = [:], resource: String? = nil) async throws -> [AWSJSONValue] {
        var items: [AWSJSONValue] = []
        var token: String?
        var seen: Set<String> = []
        repeat {
            var page = input
            page["maxResults"] = .int(Self.pageSize)
            if let token { page["nextToken"] = .string(token) }
            let reply = try await serverless(operation, page, resource: resource)
            items += reply.array(list)
            token = reply.string("nextToken")
            if let next = token, !seen.insert(next).inserted { break }
        } while token != nil
        return items
    }

    /// An error PuggleDB finds itself before asking AWS: what to enter, or what AWS's reply lacked.
    func ownError(_ code: String, _ sentence: String, action: String, resource: String? = nil) -> AWSServiceError {
        AWSServiceError(code: AWSServiceError.ownPrefix + code, message: sentence, status: 0, action: action, region: region, resourceName: resource)
    }

    /// The text with the whitespace around it taken off.
    static func trimmed(_ text: String?) -> String {
        (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: JSON input

    /// A member of a Redshift Serverless request's JSON object. Members left out of the dictionary aren't sent.
    enum JSONInput: Encodable, Sendable {
        case string(String)
        case int(Int)
        case bool(Bool)
        case list([JSONInput])
        case object([String: JSONInput])

        func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .string(let text): try container.encode(text)
            case .int(let number): try container.encode(number)
            case .bool(let value): try container.encode(value)
            case .list(let items): try container.encode(items)
            case .object(let members): try container.encode(members)
            }
        }
    }
}

/// The cluster or workgroup a sign-in or a tool asks AWS about.
public enum RedshiftAWSTarget: Hashable, Sendable {
    /// A provisioned cluster by its identifier ("examplecluster"), and the custom domain name its connections use when
    /// they use one. The identifier may be empty when only the custom domain is known; AWS then finds the cluster by
    /// the domain.
    case cluster(String, customDomain: String? = nil)
    /// A Serverless workgroup by its name ("default-workgroup"), and the custom domain name its connections use when
    /// they use one. The name may be empty when only the custom domain is known.
    case workgroup(String, customDomain: String? = nil)

    /// The cluster's identifier or the workgroup's name, trimmed; empty when only the custom domain is known.
    public var name: String {
        switch self {
        case .cluster(let identifier, _): RedshiftAWSClient.trimmed(identifier)
        case .workgroup(let name, _): RedshiftAWSClient.trimmed(name)
        }
    }

    /// The custom domain name, trimmed and without a final period; nil when there's none.
    public var customDomain: String? {
        let domain: String?
        switch self {
        case .cluster(_, let customDomain), .workgroup(_, let customDomain): domain = customDomain
        }
        var cleaned = RedshiftAWSClient.trimmed(domain).lowercased()
        while cleaned.hasSuffix(".") { cleaned.removeLast() }
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Whether it's a Serverless workgroup.
    public var isServerless: Bool {
        if case .workgroup = self { return true }
        return false
    }

    /// What sentences call it: "the Amazon Redshift cluster “examplecluster”", "the Redshift Serverless workgroup
    /// “default-workgroup”", or by its custom domain when that's all there is.
    var phrase: String {
        let kind = isServerless ? "the Redshift Serverless workgroup" : "the Amazon Redshift cluster"
        if !name.isEmpty { return kind + " “" + name + "”" }
        if let customDomain { return kind + " at “" + customDomain + "”" }
        return kind
    }
}
