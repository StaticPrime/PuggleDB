import Foundation

/// What an Amazon Redshift endpoint's host name says: whether it's a provisioned cluster's or a Serverless workgroup's,
/// and the cluster identifier or workgroup name, the account and the region in it.
///
/// - Provisioned: `<cluster>.<unique id>.<region>.redshift.amazonaws.com`, e.g.
///   `examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com`.
/// - Serverless: `<workgroup>.<account>.<region>.redshift-serverless.amazonaws.com`, e.g.
///   `default-workgroup.123456789012.us-east-1.redshift-serverless.amazonaws.com`.
/// - Regions in China end in `.amazonaws.com.cn`.
///
/// Any other host (a custom domain name, an IP address, a local stand-in) isn't one, and the profile's own fields say
/// which cluster or workgroup it reaches. So does a Redshift-managed VPC endpoint's name, whose first part is the
/// endpoint's, not the cluster's.
public struct RedshiftEndpoint: Hashable, Sendable {
    /// The host as given, without a trailing dot, in lower case.
    public var host: String
    public var deployment: RedshiftDeployment
    /// A provisioned cluster's identifier ("examplecluster"); nil for a workgroup.
    public var clusterIdentifier: String?
    /// A Serverless workgroup's name ("default-workgroup"); nil for a cluster.
    public var workgroupName: String?
    /// The AWS account a Serverless endpoint names ("123456789012"); nil for a cluster, whose host doesn't say.
    public var accountID: String?
    /// The region: "us-west-2", "cn-north-1".
    public var region: String
    /// The endpoint is in an AWS Region in China (`.amazonaws.com.cn`).
    public var isChina: Bool

    /// The endpoint a host name is, or nil when it isn't one of Amazon Redshift's.
    public init?(host: String) {
        var name = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while name.hasSuffix(".") { name.removeLast() }
        var labels = name.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        let isChina = labels.last == "cn"
        if isChina { labels.removeLast() }
        guard labels.count == 6, labels[4] == "amazonaws", labels[5] == "com", Self.isRegion(labels[2]),
              labels.allSatisfy({ !$0.isEmpty }) else { return nil }
        switch labels[3] {
        case "redshift":
            guard Self.isName(labels[0]), labels[1].unicodeScalars.allSatisfy(Self.isLowerAlphanumeric) else { return nil }
            deployment = .provisioned
            clusterIdentifier = labels[0]
            workgroupName = nil
            accountID = nil
        case "redshift-serverless":
            guard Self.isName(labels[0]) else { return nil }
            deployment = .serverless
            clusterIdentifier = nil
            workgroupName = labels[0]
            accountID = Self.isAccountID(labels[1]) ? labels[1] : nil
        default:
            return nil
        }
        self.host = name
        region = labels[2]
        self.isChina = isChina
    }

    /// Whether text is an AWS Region's code: "us-east-1", "us-gov-west-1", "cn-northwest-1".
    public static func isRegion(_ text: String) -> Bool {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count >= 3, let last = parts.last, !last.isEmpty, last.allSatisfy(\.isASCIIDigit),
              parts[0].count == 2 else { return false }
        return parts.dropLast().allSatisfy { !$0.isEmpty && $0.unicodeScalars.allSatisfy { ("a"..."z").contains($0) } }
    }

    /// Whether text is a twelve-digit AWS account ID.
    public static func isAccountID(_ text: String) -> Bool {
        text.count == 12 && text.allSatisfy(\.isASCIIDigit)
    }

    /// A cluster identifier's or workgroup name's characters: lower-case letters, digits and hyphens, starting with a
    /// letter or digit.
    static func isName(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first, isLowerAlphanumeric(first) else { return false }
        return text.unicodeScalars.allSatisfy { isLowerAlphanumeric($0) || $0 == "-" }
    }

    static func isLowerAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar)
    }
}
