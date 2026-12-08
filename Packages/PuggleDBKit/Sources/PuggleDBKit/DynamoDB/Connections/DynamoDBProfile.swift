import Foundation

// MARK: Deployments

/// Where a DynamoDB connection's requests go.
public enum DynamoDBDeployment: String, Hashable, Sendable, Codable, CaseIterable {
    /// Amazon DynamoDB in an AWS Region, at its regional endpoint (or its FIPS, dual-stack or account-based one).
    case aws
    /// DynamoDB local on this Mac or a server the person names ("http://localhost:8000").
    case local
    /// An endpoint the person names: a VPC interface endpoint, a host reached through a proxy, a region's endpoint by
    /// another name. Requests are signed for that host and the profile's region.
    case customEndpoint
    /// A DynamoDB Accelerator (DAX) cluster for items, beside the region's DynamoDB endpoint for everything else.
    case dax

    /// What the editor calls it: "AWS Region", "DynamoDB Local".
    public var displayName: String {
        switch self {
        case .aws: "AWS Region"
        case .local: "DynamoDB Local"
        case .customEndpoint: "Custom Endpoint"
        case .dax: "DAX Cluster"
        }
    }
}

/// Whether requests go to the account-based endpoint (`123456789012.ddb.us-east-1.amazonaws.com`) when the account is
/// known. The regional endpoint always works; the account-based one is a faster path AWS offers.
public enum DynamoDBAccountIDEndpointMode: String, Hashable, Sendable, Codable, CaseIterable {
    /// The account-based endpoint when the account is known, else the regional one.
    case preferred
    /// Always the regional endpoint.
    case disabled
    /// Always the account-based endpoint; a connection whose account isn't known is refused.
    case required

    /// What the editor calls it.
    public var displayName: String {
        switch self {
        case .preferred: "When the Account Is Known"
        case .disabled: "Never"
        case .required: "Always"
        }
    }
}

/// A DAX cluster's endpoint: its cluster (discovery) endpoint, `dax://my-cluster.abc123.dax-clusters.us-east-1.amazonaws.com`
/// or `daxs://…` with TLS, as AWS writes them, or the host alone.
public struct DynamoDBDAXSettings: Hashable, Sendable, Codable {
    /// DAX's port without TLS.
    public static let plainPort = 8111
    /// DAX's port with TLS.
    public static let tlsPort = 9111

    /// The cluster endpoint as typed: a `dax://` or `daxs://` URL, or a host with an optional port.
    public var clusterEndpoint: String
    /// Connects with TLS, when the endpoint doesn't say (`daxs://` does, `dax://` doesn't).
    public var usesTLS: Bool
    /// The cluster's name, for the DAX management API; empty to take it from the endpoint's first label.
    public var clusterName: String

    public init(clusterEndpoint: String = "", usesTLS: Bool = true, clusterName: String = "") {
        self.clusterEndpoint = clusterEndpoint
        self.usesTLS = usesTLS
        self.clusterName = clusterName
    }

    private enum CodingKeys: String, CodingKey {
        case clusterEndpoint, usesTLS, clusterName
    }

    /// Fields missing from older files decode with their defaults.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        clusterEndpoint = try container.decodeIfPresent(String.self, forKey: .clusterEndpoint) ?? ""
        usesTLS = try container.decodeIfPresent(Bool.self, forKey: .usesTLS) ?? true
        clusterName = try container.decodeIfPresent(String.self, forKey: .clusterName) ?? ""
    }

    /// The endpoint's parts: its host, its port (DAX's own for the scheme when none is given) and whether it uses TLS;
    /// nil without a host.
    public var endpoint: (host: String, port: Int, usesTLS: Bool)? {
        var text = clusterEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        var tls = usesTLS
        if let range = text.range(of: "://") {
            let scheme = text[..<range.lowerBound].lowercased()
            tls = scheme == "daxs" || scheme == "https"
            text = String(text[range.upperBound...])
        }
        if let slash = text.firstIndex(of: "/") { text = String(text[..<slash]) }
        var host = text
        var port: Int?
        if let colon = text.lastIndex(of: ":"), !text.hasSuffix("]"), let number = Int(text[text.index(after: colon)...]) {
            host = String(text[..<colon])
            port = number
        }
        guard !host.isEmpty else { return nil }
        return (host, port ?? (tls ? Self.tlsPort : Self.plainPort), tls)
    }

    /// The cluster's name: the setting, else the endpoint's first label ("my-cluster").
    public var effectiveClusterName: String {
        let own = clusterName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard own.isEmpty else { return own }
        return endpoint.map { String($0.host.split(separator: ".").first ?? "") } ?? ""
    }
}

// MARK: The profile

/// A saved Amazon DynamoDB connection's settings: where requests go (an AWS Region, DynamoDB local, a custom endpoint
/// or a DAX cluster), who signs them, and how they get there. Secrets (AWS keys, tokens, the SSH and proxy secrets) are
/// never here: they're keychain items (`ConnectionSecrets`) under the same `id`.
public struct DynamoDBProfile: Hashable, Sendable, Codable, Identifiable {
    /// Connections of every kind share one kind of ID.
    public typealias ID = ConnectionProfile.ID

    /// DynamoDB local's address when nothing else is given.
    public static let defaultLocalEndpoint = "http://localhost:8000"
    /// The region DynamoDB local's requests are signed for when the profile names none.
    public static let defaultLocalRegion = "us-east-1"
    /// How long one try of a request may wait for its reply, in seconds.
    public static let defaultRequestTimeoutSeconds = 30
    /// How many times a request is tried in all before its error is shown: AWS's own number for DynamoDB.
    public static let defaultMaxAttempts = 4

    public var id: ID
    public var name: String
    public var color: ConnectionColor
    public var deployment: DynamoDBDeployment
    /// The AWS Region requests are signed for ("us-east-1"). Needed for an AWS Region and a DAX cluster; DynamoDB
    /// local takes `defaultLocalRegion` when it's empty, and a custom endpoint the region its host names.
    public var region: String
    /// DynamoDB local's address ("http://localhost:8000") or the custom endpoint ("https://vpce-…"); unused for an
    /// AWS Region.
    public var endpointURL: String
    /// The custom endpoint for DynamoDB Streams ("https://vpce-….streams.dynamodb.us-east-1.vpce.amazonaws.com");
    /// empty for the region's own. Unused for an AWS Region and DynamoDB local.
    public var streamsEndpointURL: String
    /// Sends requests to the region's FIPS endpoints (`dynamodb-fips.us-east-1.amazonaws.com`). For an AWS Region and
    /// a DAX cluster.
    public var usesFIPS: Bool
    /// Sends requests to the region's dual-stack endpoints, which take IPv6 (`dynamodb.us-east-1.api.aws`). For an AWS
    /// Region and a DAX cluster.
    public var usesDualStack: Bool
    /// Whether requests go to the account-based endpoint.
    public var accountIDEndpointMode: DynamoDBAccountIDEndpointMode
    /// The AWS account ID ("123456789012") for the account-based endpoint; empty to take it from the keys when their
    /// source says.
    public var accountID: String
    /// The DAX cluster, for a DAX connection.
    public var dax: DynamoDBDAXSettings?
    /// Who signs the requests.
    public var aws: AWSConnectionSettings
    /// The CA certificate to trust besides the Mac's (a VPC endpoint behind a TLS-inspecting proxy, a test CA), and
    /// whether to skip checks. `isEnabled` and `usesClientCertificate` don't apply.
    public var tls: TLSSettings
    public var transport: Transport
    public var ssh: SSHSettings?
    public var proxy: ProxySettings?
    /// PuggleDB changes nothing: requests that write are refused before they're sent. Only PuggleDB enforces it; the
    /// keys' own permissions are what AWS checks.
    public var isReadOnly: Bool
    /// How long one try of a request may wait for its reply, in seconds.
    public var requestTimeoutSeconds: Int
    /// How many times a request is tried in all, the first included, before its error is shown.
    public var maxAttempts: Int
    public var lastConnectedAt: Date?
    /// Link and pasted-text settings PuggleDB has no field for, kept as written.
    public var extraParameters: [String: String]

    public init(id: ID = ID(UUID()), name: String = "", color: ConnectionColor = .blue, deployment: DynamoDBDeployment = .aws, region: String = "",
                endpointURL: String = "", streamsEndpointURL: String = "", usesFIPS: Bool = false, usesDualStack: Bool = false,
                accountIDEndpointMode: DynamoDBAccountIDEndpointMode = .disabled, accountID: String = "", dax: DynamoDBDAXSettings? = nil,
                aws: AWSConnectionSettings = AWSConnectionSettings(), tls: TLSSettings = TLSSettings(), transport: Transport = .direct,
                ssh: SSHSettings? = nil, proxy: ProxySettings? = nil, isReadOnly: Bool = false,
                requestTimeoutSeconds: Int = DynamoDBProfile.defaultRequestTimeoutSeconds, maxAttempts: Int = DynamoDBProfile.defaultMaxAttempts,
                lastConnectedAt: Date? = nil, extraParameters: [String: String] = [:]) {
        self.id = id
        self.name = name
        self.color = color
        self.deployment = deployment
        self.region = region
        self.endpointURL = endpointURL
        self.streamsEndpointURL = streamsEndpointURL
        self.usesFIPS = usesFIPS
        self.usesDualStack = usesDualStack
        self.accountIDEndpointMode = accountIDEndpointMode
        self.accountID = accountID
        self.dax = dax
        self.aws = aws
        self.tls = tls
        self.transport = transport
        self.ssh = ssh
        self.proxy = proxy
        self.isReadOnly = isReadOnly
        self.requestTimeoutSeconds = requestTimeoutSeconds
        self.maxAttempts = maxAttempts
        self.lastConnectedAt = lastConnectedAt
        self.extraParameters = extraParameters
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, color, deployment, region, endpointURL, streamsEndpointURL, usesFIPS, usesDualStack, accountIDEndpointMode, accountID, dax
        case aws, tls, transport, ssh, proxy, isReadOnly, requestTimeoutSeconds, maxAttempts, lastConnectedAt, extraParameters
    }

    /// Fields missing from older files decode with their defaults, so a field added later never hides a connection.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = DynamoDBProfile(id: try container.decode(ID.self, forKey: .id))
        id = defaults.id
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? defaults.name
        color = try container.decodeIfPresent(ConnectionColor.self, forKey: .color) ?? defaults.color
        deployment = (try? container.decodeIfPresent(DynamoDBDeployment.self, forKey: .deployment)) ?? defaults.deployment
        region = try container.decodeIfPresent(String.self, forKey: .region) ?? defaults.region
        endpointURL = try container.decodeIfPresent(String.self, forKey: .endpointURL) ?? defaults.endpointURL
        streamsEndpointURL = try container.decodeIfPresent(String.self, forKey: .streamsEndpointURL) ?? defaults.streamsEndpointURL
        usesFIPS = try container.decodeIfPresent(Bool.self, forKey: .usesFIPS) ?? defaults.usesFIPS
        usesDualStack = try container.decodeIfPresent(Bool.self, forKey: .usesDualStack) ?? defaults.usesDualStack
        accountIDEndpointMode = (try? container.decodeIfPresent(DynamoDBAccountIDEndpointMode.self, forKey: .accountIDEndpointMode))
            ?? defaults.accountIDEndpointMode
        accountID = try container.decodeIfPresent(String.self, forKey: .accountID) ?? defaults.accountID
        dax = try container.decodeIfPresent(DynamoDBDAXSettings.self, forKey: .dax)
        aws = try container.decodeIfPresent(AWSConnectionSettings.self, forKey: .aws) ?? defaults.aws
        tls = try container.decodeIfPresent(TLSSettings.self, forKey: .tls) ?? defaults.tls
        transport = try container.decodeIfPresent(Transport.self, forKey: .transport) ?? defaults.transport
        ssh = try container.decodeIfPresent(SSHSettings.self, forKey: .ssh)
        proxy = try container.decodeIfPresent(ProxySettings.self, forKey: .proxy)
        isReadOnly = try container.decodeIfPresent(Bool.self, forKey: .isReadOnly) ?? defaults.isReadOnly
        requestTimeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .requestTimeoutSeconds) ?? defaults.requestTimeoutSeconds
        maxAttempts = try container.decodeIfPresent(Int.self, forKey: .maxAttempts) ?? defaults.maxAttempts
        lastConnectedAt = try container.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
        extraParameters = try container.decodeIfPresent([String: String].self, forKey: .extraParameters) ?? defaults.extraParameters
    }

    // MARK: Where requests go

    /// The region requests are signed for: the profile's, else (DynamoDB local) `us-east-1`, else (a custom endpoint)
    /// the region its host names; empty when nothing says.
    public var effectiveRegion: String {
        let own = region.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard own.isEmpty else { return own }
        switch deployment {
        case .local: return Self.defaultLocalRegion
        case .customEndpoint: return endpointHost.flatMap(DynamoDBEndpoints.region(inHost:)) ?? ""
        case .aws, .dax: return ""
        }
    }

    /// The account ID the profile names, trimmed; empty when it names none.
    public var effectiveAccountID: String {
        accountID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// DynamoDB local's or the custom endpoint's URL as typed, with `http://localhost:8000` for DynamoDB local when it's
    /// empty; nil for the other deployments and for text that isn't a URL. A missing scheme is `https://`, or
    /// `http://` for DynamoDB local.
    public var effectiveEndpointURL: URL? {
        switch deployment {
        case .local: Self.url(endpointURL.isEmpty ? Self.defaultLocalEndpoint : endpointURL, defaultScheme: "http")
        case .customEndpoint: Self.url(endpointURL, defaultScheme: "https")
        case .aws, .dax: nil
        }
    }

    /// The custom Streams endpoint's URL; nil when there's none.
    public var effectiveStreamsEndpointURL: URL? {
        deployment == .customEndpoint ? Self.url(streamsEndpointURL, defaultScheme: "https") : nil
    }

    /// The host of DynamoDB local's or the custom endpoint's URL.
    var endpointHost: String? { effectiveEndpointURL?.host }

    /// Text as a URL with an http or https scheme, `defaultScheme` added when it has none; nil for empty text or one
    /// that isn't a URL.
    static func url(_ text: String, defaultScheme: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let full = trimmed.contains("://") ? trimmed : defaultScheme + "://" + trimmed
        guard let url = URL(string: full), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    // MARK: For lists

    /// The server for lists and titles: "us-east-1", "us-east-1 (FIPS)", "localhost:8000", the custom endpoint's host,
    /// the DAX cluster's endpoint host.
    public var serverDescription: String {
        switch deployment {
        case .aws:
            let region = effectiveRegion
            guard !region.isEmpty else { return "" }
            var notes: [String] = []
            if usesFIPS { notes.append("FIPS") }
            if usesDualStack { notes.append("dual-stack") }
            return notes.isEmpty ? region : region + " (" + notes.joined(separator: ", ") + ")"
        case .local, .customEndpoint:
            guard let url = effectiveEndpointURL, let host = url.host else { return endpointURL.trimmingCharacters(in: .whitespaces) }
            return url.port.map { host + ":" + String($0) } ?? host
        case .dax:
            return dax?.endpoint?.host ?? ""
        }
    }

    /// A name for a connection that has none: "DynamoDB us-east-1", "DynamoDB local", the custom endpoint's host, the
    /// DAX cluster's name; "Amazon DynamoDB" when nothing says.
    public var suggestedName: String {
        switch deployment {
        case .aws:
            let region = effectiveRegion
            return region.isEmpty ? DatabaseKind.dynamoDB.displayName : "DynamoDB " + region
        case .local:
            return "DynamoDB local"
        case .customEndpoint:
            let server = serverDescription
            return server.isEmpty ? DatabaseKind.dynamoDB.displayName : server
        case .dax:
            let cluster = dax?.effectiveClusterName ?? ""
            return cluster.isEmpty ? DatabaseKind.dynamoDB.displayName : "DAX " + cluster
        }
    }

    /// Connections go through an SSH tunnel.
    public var usesSSH: Bool { transport == .ssh && ssh != nil }

    /// A copy with a new ID and " copy" added to the name, never connected.
    public func duplicate(id: ID) -> DynamoDBProfile {
        var copy = self
        copy.id = id
        copy.name = name.isEmpty ? "" : name + " copy"
        copy.lastConnectedAt = nil
        return copy
    }
}
