import Foundation

/// Where a DynamoDB connection's sign-in asks AWS, when its settings ask for FIPS or dual-stack endpoints (an AWS
/// Region or a DAX cluster's region): AWS STS (`sts-fips.us-east-1.amazonaws.com`, `sts.eu-west-1.api.aws`), IAM
/// Identity Center's OIDC service (`oidc-fips.us-east-1.api.aws`, `oidc.eu-west-1.api.aws`) and its portal
/// (`portal.sso.eu-west-1.api.aws`), each in the partition of its region. Nil is the usual regional host
/// (`sts.<region>.amazonaws.com`), which `AWSServiceEndpoints` gives, or a test's override.
enum DynamoDBSignInEndpoints {
    /// The regions where AWS STS and IAM Identity Center's OIDC service have FIPS endpoints.
    static let fipsRegions: Set<String> = ["us-east-1", "us-east-2", "us-west-1", "us-west-2", "ca-central-1", "ca-west-1"]

    /// AWS STS's address for the region on a connection with `profile`; nil for the usual host.
    static func sts(region: String, profile: DynamoDBProfile) -> URL? {
        guard let variant = variant(of: profile) else { return nil }
        let region = region.lowercased()
        let partition = DynamoDBPartition.of(region: region)
        let fips = variant.fips && fipsRegions.contains(region)
        // AWS GovCloud (US)'s regular hosts are FIPS-validated; it has no sts-fips host.
        guard fips || variant.dualStack else { return nil }
        let suffix = variant.dualStack ? partition.dualStackDNSSuffix : partition.dnsSuffix
        return URL(string: "https://" + (fips ? "sts-fips" : "sts") + ".\(region).\(suffix)")
    }

    /// IAM Identity Center's OIDC service for the region; nil for the usual host. Its FIPS hosts are dual-stack ones.
    static func oidc(region: String, profile: DynamoDBProfile) -> URL? {
        guard let variant = variant(of: profile) else { return nil }
        let region = region.lowercased()
        let partition = DynamoDBPartition.of(region: region)
        let fips = variant.fips && fipsRegions.contains(region) && partition.id == "aws"
        guard fips || variant.dualStack else { return nil }
        return URL(string: "https://" + (fips ? "oidc-fips" : "oidc") + ".\(region).\(partition.dualStackDNSSuffix)")
    }

    /// IAM Identity Center's portal for the region; nil for the usual host. It has dual-stack hosts and no FIPS ones.
    static func portal(region: String, profile: DynamoDBProfile) -> URL? {
        guard let variant = variant(of: profile), variant.dualStack else { return nil }
        let region = region.lowercased()
        return URL(string: "https://portal.sso.\(region).\(DynamoDBPartition.of(region: region).dualStackDNSSuffix)")
    }

    /// The endpoint variants a connection asks for: only an AWS Region's or a DAX cluster's connection, and only when
    /// it asks for one.
    private static func variant(of profile: DynamoDBProfile) -> (fips: Bool, dualStack: Bool)? {
        guard profile.deployment == .aws || profile.deployment == .dax, profile.usesFIPS || profile.usesDualStack else { return nil }
        return (profile.usesFIPS, profile.usesDualStack)
    }
}
