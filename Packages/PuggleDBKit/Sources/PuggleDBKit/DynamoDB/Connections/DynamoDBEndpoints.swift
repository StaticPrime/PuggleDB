import Foundation

/// Where one service's requests go for a connection, and the host and region they're signed for. The host signed is
/// the one the request is sent to (with its port when that isn't the scheme's own), except when the test hook
/// `AWSServiceEndpoints.override` sends requests elsewhere: they're still signed for the real host then.
public struct DynamoDBEndpoint: Hashable, Sendable {
    public var service: DynamoDBService
    /// Where requests are sent: "https://dynamodb.us-east-1.amazonaws.com", "http://localhost:8000".
    public var url: URL
    /// The `host` the signature covers: "dynamodb.us-east-1.amazonaws.com", "localhost:8000".
    public var signedHost: String
    /// The region the signature's scope names.
    public var signingRegion: String

    public init(service: DynamoDBService, url: URL, signedHost: String, signingRegion: String) {
        self.service = service
        self.url = url
        self.signedHost = signedHost
        self.signingRegion = signingRegion
    }

    /// The service name the signature's scope names.
    public var signingName: String { service.signingName }

    /// Whether requests go over plain HTTP.
    public var isPlainHTTP: Bool { url.scheme?.lowercased() == "http" }
}

/// An AWS partition: the domains its regions' endpoints are under.
public struct DynamoDBPartition: Hashable, Sendable {
    /// What ARNs call it: "aws", "aws-cn", "aws-us-gov".
    public var id: String
    /// "amazonaws.com", "amazonaws.com.cn".
    public var dnsSuffix: String
    /// The dual-stack endpoints' domain: "api.aws", "api.amazonwebservices.com.cn".
    public var dualStackDNSSuffix: String

    /// The partition a region belongs to, by its code; AWS's commercial partition for any region it doesn't place
    /// elsewhere, so new regions work as they come.
    public static func of(region: String) -> DynamoDBPartition {
        let code = region.lowercased()
        if code.hasPrefix("cn-") { return DynamoDBPartition(id: "aws-cn", dnsSuffix: "amazonaws.com.cn", dualStackDNSSuffix: "api.amazonwebservices.com.cn") }
        if code.hasPrefix("us-gov-") { return DynamoDBPartition(id: "aws-us-gov", dnsSuffix: "amazonaws.com", dualStackDNSSuffix: "api.aws") }
        if code.hasPrefix("eusc-") { return DynamoDBPartition(id: "aws-eusc", dnsSuffix: "amazonaws.eu", dualStackDNSSuffix: "api.amazonwebservices.eu") }
        if code.hasPrefix("us-isob-") { return DynamoDBPartition(id: "aws-iso-b", dnsSuffix: "sc2s.sgov.gov", dualStackDNSSuffix: "api.aws.scloud") }
        if code.hasPrefix("us-isof-") { return DynamoDBPartition(id: "aws-iso-f", dnsSuffix: "csp.hci.ic.gov", dualStackDNSSuffix: "api.aws.hci.ic.gov") }
        if code.hasPrefix("us-iso-") { return DynamoDBPartition(id: "aws-iso", dnsSuffix: "c2s.ic.gov", dualStackDNSSuffix: "api.aws.ic.gov") }
        if code.hasPrefix("eu-isoe-") { return DynamoDBPartition(id: "aws-iso-e", dnsSuffix: "cloud.adc-e.uk", dualStackDNSSuffix: "api.cloud-aws.adc-e.uk") }
        return DynamoDBPartition(id: "aws", dnsSuffix: "amazonaws.com", dualStackDNSSuffix: "api.aws")
    }
}

/// The endpoints a DynamoDB connection's requests go to, by deployment:
///
/// - An AWS Region (and a DAX cluster, whose requests besides items go to its region): each service's host in the
///   region, `dynamodb.us-east-1.amazonaws.com`, its FIPS form (`dynamodb-fips.…`), its dual-stack form
///   (`dynamodb.us-east-1.api.aws`) or DynamoDB's account-based form (`123456789012.ddb.us-east-1.amazonaws.com`), with
///   China's and the other partitions' domains.
/// - DynamoDB local: every service at its address, signed for it and the profile's region (`us-east-1` by default).
/// - A custom endpoint: DynamoDB (and DynamoDB Streams, when it has its own) at the endpoint, signed for that host;
///   the other services at their regional hosts.
///
/// Amazon S3's host is the region's (`s3.us-east-1.amazonaws.com`, `s3-fips.…`, `s3.dualstack.…`); a bucket goes
/// before it or in the path, as `DynamoDBS3Reader` decides.
public enum DynamoDBEndpoints {
    /// The regions where DynamoDB and DynamoDB Streams have FIPS endpoints.
    public static let fipsRegions: Set<String> = ["us-east-1", "us-east-2", "us-west-1", "us-west-2", "ca-central-1", "ca-west-1", "us-gov-east-1",
                                                  "us-gov-west-1"]

    /// The endpoint for `service`'s requests on a connection with `profile`. `accountID` is the account the keys
    /// belong to, when their source says, for the account-based endpoint; the profile's own account ID comes first.
    /// Throws `DatabaseError.configuration` with a sentence for settings that name no endpoint (no region, a FIPS
    /// endpoint the region doesn't have, an address that isn't a URL, plain HTTP to a host other than this Mac's).
    public static func endpoint(for service: DynamoDBService, profile: DynamoDBProfile, accountID: String? = nil) throws -> DynamoDBEndpoint {
        let region = profile.effectiveRegion
        switch profile.deployment {
        case .local:
            guard let url = profile.effectiveEndpointURL else {
                throw DatabaseError.configuration(message: "Enter DynamoDB local’s address, such as http://localhost:8000, in the connection’s settings.")
            }
            return DynamoDBEndpoint(service: service, url: url, signedHost: hostHeader(of: url), signingRegion: region)
        case .customEndpoint:
            guard !region.isEmpty else { throw noRegion(custom: true) }
            let named: URL?
            switch service {
            case .dynamoDB: named = profile.effectiveEndpointURL
            case .streams: named = profile.effectiveStreamsEndpointURL
            default: named = nil
            }
            if service == .dynamoDB, named == nil {
                throw DatabaseError.configuration(message: "Enter the custom endpoint’s address, such as "
                    + "https://vpce-….dynamodb.\(region).vpce.amazonaws.com, in the connection’s settings.")
            }
            if let named {
                try checkPlainHTTP(named)
                return DynamoDBEndpoint(service: service, url: named, signedHost: hostHeader(of: named), signingRegion: region)
            }
            return regional(service, region: region, usesFIPS: false, usesDualStack: false, accountID: nil)
        case .aws, .dax:
            guard !region.isEmpty else { throw noRegion(custom: false) }
            guard isRegionCode(region) else {
                throw DatabaseError.configuration(message: "“\(region)” isn’t an AWS Region’s code. Enter one such as us-east-1.")
            }
            if profile.usesFIPS, service == .dynamoDB || service == .streams, !fipsRegions.contains(region) {
                throw DatabaseError.configuration(message: "DynamoDB has no FIPS endpoint in \(region). FIPS endpoints are in us-east-1, us-east-2, "
                    + "us-west-1, us-west-2, ca-central-1, ca-west-1 and AWS GovCloud (US). Turn off FIPS, or choose one of those regions.")
            }
            let account = try accountForEndpoint(service, profile: profile, region: region, keysAccount: accountID)
            return regional(service, region: region, usesFIPS: profile.usesFIPS, usesDualStack: profile.usesDualStack, accountID: account)
        }
    }

    /// The endpoint of a service's host in a region (or the test hook's address, signed for that host).
    static func regional(_ service: DynamoDBService, region: String, usesFIPS: Bool, usesDualStack: Bool, accountID: String?) -> DynamoDBEndpoint {
        let host = host(for: service, region: region, usesFIPS: usesFIPS, usesDualStack: usesDualStack, accountID: accountID)
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        let real = components.url ?? URL(fileURLWithPath: "/")
        return DynamoDBEndpoint(service: service, url: AWSServiceEndpoints.override ?? real, signedHost: host, signingRegion: region)
    }

    /// A service's host in a region: "dynamodb.us-east-1.amazonaws.com", "dynamodb-fips.us-east-2.amazonaws.com",
    /// "streams-dynamodb.eu-west-1.api.aws", "123456789012.ddb.us-east-1.amazonaws.com",
    /// "monitoring.cn-north-1.amazonaws.com.cn". FIPS forms are used in the regions that have them (in AWS GovCloud
    /// (US), whose endpoints are all FIPS-validated, the plain host unless dual-stack too, as AWS's rules say), and an
    /// account ID only by DynamoDB itself, never with FIPS.
    public static func host(for service: DynamoDBService, region: String, usesFIPS: Bool = false, usesDualStack: Bool = false,
                            accountID: String? = nil) -> String {
        let region = region.lowercased()
        let partition = DynamoDBPartition.of(region: region)
        let suffix = usesDualStack ? partition.dualStackDNSSuffix : partition.dnsSuffix
        let fips = usesFIPS && fipsRegions.contains(region) && !(partition.id == "aws-us-gov" && !usesDualStack) && service != .daxManagement
        let name: String
        switch service {
        case .dynamoDB:
            if let accountID, !accountID.isEmpty, !usesFIPS { return "\(accountID).ddb.\(region).\(suffix)" }
            name = "dynamodb"
        case .streams:
            // The regional host has a dot ("streams.dynamodb"), the dual-stack one a hyphen ("streams-dynamodb").
            if usesDualStack { return (fips ? "streams-dynamodb-fips" : "streams-dynamodb") + ".\(region).\(suffix)" }
            return (fips ? "streams.dynamodb-fips" : "streams.dynamodb") + ".\(region).\(suffix)"
        case .applicationAutoScaling: name = "application-autoscaling"
        case .cloudWatch: name = "monitoring"
        case .kms: name = "kms"
        case .kinesis: name = "kinesis"
        case .daxManagement: name = "dax"
        case .s3:
            // Amazon S3's dual-stack hosts keep the partition's own domain ("s3.dualstack.us-east-1.amazonaws.com"), and
            // its FIPS hosts are FIPS in AWS GovCloud (US) too ("s3-fips.us-gov-west-1.amazonaws.com").
            let s3FIPS = usesFIPS && fipsRegions.contains(region)
            return (s3FIPS ? "s3-fips" : "s3") + (usesDualStack ? ".dualstack" : "") + ".\(region).\(partition.dnsSuffix)"
        }
        return name + (fips ? "-fips" : "") + ".\(region).\(suffix)"
    }

    /// The regions whose account-based endpoints have no dual-stack form.
    static let regionsWithoutDualStackAccountEndpoints: Set<String> = ["me-south-1", "me-central-1"]

    /// The account DynamoDB's endpoint names, by the profile's mode: nil for the regional endpoint, which every other
    /// service (DynamoDB Streams' account comes from each stream, not the keys) always uses.
    static func accountForEndpoint(_ service: DynamoDBService, profile: DynamoDBProfile, region: String, keysAccount: String?) throws -> String? {
        guard service == .dynamoDB else { return nil }
        let own = profile.effectiveAccountID
        let account = own.isEmpty ? keysAccount?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" : own
        switch profile.accountIDEndpointMode {
        case .disabled:
            return nil
        case .preferred:
            // The account-based endpoints are listed for AWS's commercial partition only; elsewhere the regional one is used.
            guard !profile.usesFIPS, isAccountID(account), DynamoDBPartition.of(region: region).id == "aws",
                  !(profile.usesDualStack && regionsWithoutDualStackAccountEndpoints.contains(region)) else { return nil }
            return account
        case .required:
            if profile.usesFIPS {
                throw DatabaseError.configuration(message: "DynamoDB’s account-based endpoints have no FIPS form. Turn off FIPS, or let the "
                    + "connection use the regional endpoint.")
            }
            guard !account.isEmpty else {
                throw DatabaseError.configuration(message: "The connection always uses DynamoDB’s account-based endpoint, but nothing says which AWS "
                    + "account the keys belong to. Enter the account ID in the connection’s settings.")
            }
            guard isAccountID(account) else {
                throw DatabaseError.configuration(message: "“\(account)” isn’t an AWS account ID. Enter the 12 digits of the account.")
            }
            return account
        }
    }

    /// The region a DynamoDB host names: "us-east-1" from "dynamodb.us-east-1.amazonaws.com",
    /// "vpce-0abc-1def.dynamodb.eu-west-1.vpce.amazonaws.com" or "123456789012.ddb.us-west-2.api.aws"; nil when none
    /// of its labels is a region.
    public static func region(inHost host: String) -> String? {
        host.lowercased().split(separator: ".").map(String.init).first { !$0.hasPrefix("vpce") && isRegionCode($0) }
    }

    /// Whether text is a region's code: letters, then words, then a number ("us-east-1", "us-gov-west-1",
    /// "eusc-de-east-1").
    static func isRegionCode(_ text: String) -> Bool {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count >= 3, let last = parts.last, !last.isEmpty, last.allSatisfy(\.isASCIIDigit) else { return false }
        return parts.dropLast().allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isLowercase } }
    }

    /// Whether text is an AWS account ID: 12 digits.
    static func isAccountID(_ text: String) -> Bool {
        text.count == 12 && text.allSatisfy(\.isASCIIDigit)
    }

    /// The `Host` header URLSession sends for a URL, which the signature must cover: the host in lower case, with the
    /// port when it isn't the scheme's own (an IPv6 address in brackets).
    public static func hostHeader(of url: URL) -> String {
        AWSServiceEndpoints.hostHeader(of: url)
    }

    /// Whether a host is this Mac's own: localhost, 127.x.x.x or ::1.
    public static func isLoopback(_ host: String) -> Bool {
        let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")).lowercased()
        return bare == "localhost" || bare == "::1" || bare.hasPrefix("127.")
    }

    /// Refuses plain HTTP to a custom endpoint that isn't this Mac's: AWS keys' signatures and the data would cross the
    /// network unencrypted.
    static func checkPlainHTTP(_ url: URL) throws {
        guard url.scheme?.lowercased() == "http", !isLoopback(url.host ?? "") else { return }
        throw DatabaseError.configuration(message: "PuggleDB sends DynamoDB requests over plain HTTP only to this Mac or to DynamoDB local. Use an "
            + "https:// address for the custom endpoint, or choose DynamoDB Local.")
    }

    /// The sentence for a connection whose region nothing names.
    static func noRegion(custom: Bool) -> DatabaseError {
        DatabaseError.configuration(message: custom
            ? "Enter the AWS Region in the connection’s settings: the custom endpoint’s host doesn’t say which region it’s in."
            : "Choose the AWS Region in the connection’s settings.")
    }
}
