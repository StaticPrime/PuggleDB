import Foundation

/// An IAM role a SAML sign-in may assume, as the identity provider's response offers it: the role and the identity
/// provider IAM knows it by (`arn:aws:iam::123456789012:role/Analyst,arn:aws:iam::123456789012:saml-provider/PuggleIdP`).
public struct AWSSAMLRole: Hashable, Sendable, Identifiable {
    /// The role's ARN: "arn:aws:iam::123456789012:role/Analyst".
    public var roleARN: String
    /// The ARN of IAM's SAML identity provider: "arn:aws:iam::123456789012:saml-provider/Company".
    public var principalARN: String

    public init(roleARN: String, principalARN: String) {
        self.roleARN = roleARN
        self.principalARN = principalARN
    }

    public var id: String { roleARN }

    /// The role's name, its path left out: "Analyst".
    public var name: String {
        guard let range = roleARN.range(of: ":role/") else { return roleARN }
        return roleARN[range.upperBound...].split(separator: "/").last.map(String.init) ?? roleARN
    }

    /// The AWS account the role belongs to: "123456789012".
    public var account: String {
        let parts = roleARN.split(separator: ":", omittingEmptySubsequences: false)
        return parts.count > 4 ? String(parts[4]) : ""
    }
}
