import AuroraStandIn
import Foundation
import PuggleDBKit

/// The host names a request to DynamoDB may be signed for, by partition and endpoint form, and what each name is.
///
/// AWS's general reference lists DynamoDB's and DynamoDB Streams' endpoints (regional, FIPS, dual-stack under
/// `api.aws`) [gr]; account-based endpoints are `<account>.ddb.<region>.amazonaws.com` and its `api.aws` twin, in the
/// commercial partition only [acct-ep]; a VPC interface endpoint's name is used as the endpoint URL itself [vpce].
/// [gr] https://docs.aws.amazon.com/general/latest/gr/ddb.html,
/// [acct-ep] https://docs.aws.amazon.com/sdkref/latest/guide/feature-account-endpoints.html,
/// [vpce] https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/privatelink-interface-endpoints.html.
package enum DynamoDBStandInHosts {
    /// What a host name a signature was made for is.
    package enum Kind: String, Sendable, Hashable, CaseIterable {
        /// `dynamodb.us-east-1.amazonaws.com`.
        case regional
        /// `dynamodb-fips.us-east-1.amazonaws.com`.
        case fips
        /// `dynamodb.us-east-1.api.aws`.
        case dualStack = "dual-stack"
        /// `dynamodb-fips.us-east-1.api.aws`.
        case fipsDualStack = "fips-dual-stack"
        /// `123456789012.ddb.us-east-1.amazonaws.com` or its `api.aws` twin.
        case account
        /// `streams.dynamodb.us-east-1.amazonaws.com` and the other DynamoDB Streams names.
        case streams
        /// A VPC interface endpoint: `vpce-1a2b3c4d-5e6f.dynamodb.us-east-1.vpce.amazonaws.com`.
        case vpcEndpoint = "vpc-endpoint"
        /// 127.0.0.1 or localhost: a custom endpoint that is the stand-in itself.
        case loopback
        /// Any other name: another service's endpoint, or a custom name given with `--endpoint-host`.
        case other
    }

    /// The partition a region is in: "aws", "aws-cn" or "aws-us-gov".
    package static func partition(ofRegion region: String) -> String {
        if region.hasPrefix("cn-") { return "aws-cn" }
        if region.hasPrefix("us-gov-") { return "aws-us-gov" }
        return "aws"
    }

    /// The domain of a region's endpoints: "amazonaws.com", or "amazonaws.com.cn" in China.
    package static func domain(ofRegion region: String) -> String {
        partition(ofRegion: region) == "aws-cn" ? "amazonaws.com.cn" : "amazonaws.com"
    }

    /// The domain of a region's dual-stack endpoints: "api.aws", or "api.amazonwebservices.com.cn" in China.
    package static func dualStackDomain(ofRegion region: String) -> String {
        partition(ofRegion: region) == "aws-cn" ? "api.amazonwebservices.com.cn" : "api.aws"
    }

    /// Every host a request to DynamoDB or DynamoDB Streams in `region` may be signed for: regional, FIPS, dual-stack and
    /// FIPS dual-stack names of both, the account-based names of `account` (commercial partition only), then
    /// `endpointHosts` (VPC endpoint and other custom names).
    package static func dynamoDBHosts(region: String, account: String?, endpointHosts: [String]) -> [String] {
        let domain = domain(ofRegion: region)
        let dual = dualStackDomain(ofRegion: region)
        var hosts = [
            "dynamodb.\(region).\(domain)", "dynamodb-fips.\(region).\(domain)", "dynamodb.\(region).\(dual)", "dynamodb-fips.\(region).\(dual)",
            "streams.dynamodb.\(region).\(domain)", "streams.dynamodb-fips.\(region).\(domain)", "streams-dynamodb.\(region).\(dual)",
            "streams-dynamodb-fips.\(region).\(dual)",
        ]
        if let account, partition(ofRegion: region) == "aws" {
            hosts += ["\(account).ddb.\(region).amazonaws.com", "\(account).ddb.\(region).api.aws",
                      "\(account).streams-ddb.\(region).amazonaws.com", "\(account).streams-ddb.\(region).api.aws",
                      "\(account).streams-ddb-fips.\(region).amazonaws.com", "\(account).streams-ddb-fips.\(region).api.aws"]
        }
        return hosts + endpointHosts.map { $0.lowercased() }
    }

    /// The hosts another service's request may be signed for: its regional, FIPS and dual-stack names (and
    /// `sts.amazonaws.com` for AWS STS).
    package static func serviceHosts(service: String, region: String) -> [String] {
        let domain = domain(ofRegion: region)
        var hosts = [AWSServiceEndpoints.realHost(service: service, region: region), "\(service)-fips.\(region).\(domain)",
                     "\(service).\(region).\(dualStackDomain(ofRegion: region))"]
        if service == "sts" { hosts.append("sts.amazonaws.com") }
        return hosts
    }

    /// Whether a `Host` header names this machine: 127.0.0.1, localhost or ::1, with or without a port.
    package static func isLoopback(_ host: String) -> Bool {
        var name = host.lowercased()
        if name.hasPrefix("[") {
            name = String(name.dropFirst().prefix { $0 != "]" })
        } else if let colon = name.lastIndex(of: ":"), name.filter({ $0 == ":" }).count == 1 {
            name = String(name[..<colon])
        }
        return ["127.0.0.1", "localhost", "::1"].contains(name)
    }

    /// What `host` is.
    package static func kind(of host: String) -> Kind {
        let name = host.lowercased()
        if isLoopback(name) { return .loopback }
        let labels = name.split(separator: ".").map(String.init)
        guard let first = labels.first else { return .other }
        if name.contains(".vpce.") { return .vpcEndpoint }
        if first == "streams" || first.hasPrefix("streams-") || labels.dropFirst().first.map({ $0.hasPrefix("streams-ddb") }) == true {
            return .streams
        }
        if labels.count > 1, labels[1] == "ddb", first.allSatisfy(\.isNumber) { return .account }
        let isDual = name.hasSuffix(".api.aws") || name.hasSuffix(".api.amazonwebservices.com.cn")
        switch first {
        case "dynamodb": return isDual ? .dualStack : .regional
        case "dynamodb-fips": return isDual ? .fipsDualStack : .fips
        default: return .other
        }
    }
}

/// The DynamoDB front's signature check: the shared Signature Version 4 check with the host names DynamoDB's endpoints
/// have, the second account's keys, the temporary keys AWS STS gave out, and the window the configuration sets.
struct DynamoDBStandInRequestCheck: Sendable {
    let check: StandInAWSRequestCheck

    /// A check for `configuration`'s keys, taking `temporaryKeys` too (the role sessions the embedded fake AWS gave out),
    /// and `accountOfKey` to find the account an access key belongs to (for the account-based host names).
    init(configuration: DynamoDBStandInConfiguration, temporaryKeys: (@Sendable (String) -> StandInAWSTemporaryKey?)?,
         accountOfKey: @escaping @Sendable (String) -> String?) {
        var check = StandInAWSRequestCheck(credentials: configuration.account.credentials, jsonServices: DynamoDBStandInRouter.jsonServices,
                                           temporaryKeys: temporaryKeys)
        let extra = configuration.extraAccount
        check.otherKeys = { keyID in extra.flatMap { $0.accessKeyID == keyID ? $0.credentials : nil } }
        check.window = configuration.signatureWindowSeconds
        let endpointHosts = configuration.endpointHosts
        let acceptsLoopback = configuration.acceptsLoopbackHost
        check.hostCandidates = { service, region, request in
            let sent = request.header("Host")
            var hosts: [String] = []
            if let sent, !DynamoDBStandInHosts.isLoopback(sent) { hosts.append(sent) }
            if service == "dynamodb" {
                let account = Self.accessKeyID(in: request).flatMap(accountOfKey)
                hosts += DynamoDBStandInHosts.dynamoDBHosts(region: region, account: account, endpointHosts: endpointHosts)
            } else {
                hosts += DynamoDBStandInHosts.serviceHosts(service: service, region: region)
            }
            if let sent, acceptsLoopback, DynamoDBStandInHosts.isLoopback(sent) { hosts.append(sent) }
            var seen = Set<String>()
            return hosts.filter { seen.insert($0).inserted }
        }
        self.check = check
    }

    /// The access key ID in a request's `Authorization` header; nil when there's none.
    static func accessKeyID(in request: StandInHTTPServer.Request) -> String? {
        guard let authorization = request.header("Authorization"), let range = authorization.range(of: "Credential=") else { return nil }
        let key = authorization[range.upperBound...].prefix { $0 != "/" && $0 != "," }
        return key.isEmpty ? nil : String(key)
    }

    /// The service a request is signed for, from its credential scope; nil when it isn't signed.
    static func service(of request: StandInHTTPServer.Request) -> String? {
        guard let authorization = request.header("Authorization"), let range = authorization.range(of: "Credential=") else { return nil }
        let scope = authorization[range.upperBound...].prefix { $0 != "," }.split(separator: "/", omittingEmptySubsequences: false)
        return scope.count == 5 ? String(scope[3]) : nil
    }

    /// Checks `request` at `now`.
    func inspect(_ request: StandInHTTPServer.Request, now: Date) -> StandInAWSRequestCheck.Inspection {
        check.inspect(request, now: now)
    }

    /// The refusal in DynamoDB's shape: the shared check's code and words, under the rule that names its namespace and
    /// status, with the page's own words where it has them.
    static func dynamoDBError(_ refusal: StandInAWSError) -> DynamoDBStandInError {
        let rule: DynamoDBStandInRule
        switch refusal.code {
        case "MissingAuthenticationTokenException", "MissingAuthenticationToken": return DynamoDBStandInRules.missingAuthentication.error()
        case "ExpiredTokenException", "ExpiredToken": return DynamoDBStandInRules.expiredToken.error()
        case "UnrecognizedClientException", "InvalidClientTokenId": return DynamoDBStandInRules.unrecognizedClient.error()
        case "IncompleteSignatureException", "IncompleteSignature": rule = DynamoDBStandInRules.incompleteSignature
        default:
            rule = refusal.message.hasPrefix("Signature expired") || refusal.message.hasPrefix("Signature not yet current")
                ? DynamoDBStandInRules.signatureExpired : DynamoDBStandInRules.invalidSignature
        }
        return DynamoDBStandInError(code: rule.code ?? refusal.code, message: refusal.message, status: rule.status, namespace: rule.namespace,
                                    rule: rule.id)
    }
}
