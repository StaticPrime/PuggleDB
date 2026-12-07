import Foundation

/// A Snowflake account identifier as Snowflake writes it: `orgname-accountname` (`myorg-myaccount`), or a legacy account
/// locator, alone in the region where it needs none (`xy12345`) or with its region and cloud (`xy12345.us-east-2.aws`).
/// Parts after the first dot (a region and cloud, `privatelink`) belong to the host, never to the account's own name.
///
/// Account names can hold underscores, which a host can't: Snowflake takes hyphens in their place in URLs. So
/// `myorg-my_account` and `myorg-my-account` are the same account: its host has hyphens
/// (`myorg-my-account.snowflakecomputing.com`) and its name for sign-ins has underscores (`MYORG-MY_ACCOUNT`), since an
/// organization's name has neither and an account's name has no hyphens.
public struct SnowflakeAccountIdentifier: Hashable, Sendable, CustomStringConvertible {
    /// The domain of Snowflake's accounts.
    public static let defaultDomain = "snowflakecomputing.com"
    /// Snowflake's domains: its accounts' and, in China, theirs.
    public static let domains = [defaultDomain, "snowflakecomputing.cn"]

    /// The identifier in lower case, as it was written: "myorg-myaccount", "xy12345.us-east-2.aws".
    public let identifier: String
    /// The organization, for an `orgname-accountname` identifier ("myorg"); nil for an account locator.
    public let organization: String?
    /// What follows the account in the identifier, after its first dot: a locator's region and cloud ("us-east-2.aws"),
    /// `privatelink`; empty when nothing does.
    public let suffix: String
    /// The domain its host is in: `snowflakecomputing.com`, or `snowflakecomputing.cn` for a host in China's.
    public let domain: String

    /// Reads an identifier as Snowflake writes it, or the host or URL of an account (`https://xy12345.us-east-2.aws.snowflakecomputing.com`).
    /// Nil for text that isn't one: empty, or with characters an identifier can't have.
    public init?(_ text: String) {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let schemeEnd = trimmed.range(of: "://") {
            trimmed = String(trimmed[schemeEnd.upperBound...])
            if let pathStart = trimmed.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) { trimmed = String(trimmed[..<pathStart]) }
            if let colon = trimmed.lastIndex(of: ":") { trimmed = String(trimmed[..<colon]) }
        }
        let lower = trimmed.lowercased()
        if let domain = Self.domains.first(where: { lower.hasSuffix("." + $0) }) {
            self.init(parts: String(lower.dropLast(domain.count + 1)), domain: domain)
        } else {
            self.init(parts: lower, domain: Self.defaultDomain)
        }
    }

    /// The identifier a host in Snowflake's domains names: "xy12345.us-east-2.aws" for
    /// "xy12345.us-east-2.aws.snowflakecomputing.com". Nil for a host outside them.
    public init?(host: String) {
        let lower = host.trimmingCharacters(in: .whitespaces).lowercased()
        guard let domain = Self.domains.first(where: { lower.hasSuffix("." + $0) }) else { return nil }
        self.init(parts: String(lower.dropLast(domain.count + 1)), domain: domain)
    }

    private init?(parts text: String, domain: String) {
        let segments = text.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard let first = segments.first, segments.allSatisfy(Self.isSegment) else { return nil }
        if let hyphen = first.firstIndex(of: "-") {
            let organization = String(first[..<hyphen])
            let account = first[first.index(after: hyphen)...]
            guard !organization.isEmpty, !account.isEmpty else { return nil }
            self.organization = organization
        } else {
            organization = nil
        }
        identifier = text
        suffix = segments.dropFirst().joined(separator: ".")
        self.domain = domain
    }

    /// Letters, digits, underscores and hyphens, not starting or ending with a hyphen.
    private static func isSegment(_ segment: String) -> Bool {
        !segment.isEmpty && !segment.hasPrefix("-") && !segment.hasSuffix("-")
            && segment.unicodeScalars.allSatisfy { ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || $0 == "_" || $0 == "-" }
    }

    /// An account locator rather than `orgname-accountname`.
    public var isAccountLocator: Bool { organization == nil }

    /// The account's name as sign-ins give it (`ACCOUNT_NAME`, a key pair's JWT), in upper case, without the region,
    /// cloud or `privatelink`: "MYORG-MY_ACCOUNT", "XY12345".
    public var accountName: String {
        let first = identifier.prefix { $0 != "." }
        guard let organization else { return first.uppercased() }
        let account = first.dropFirst(organization.count + 1).replacingOccurrences(of: "-", with: "_")
        return (organization + "-" + account).uppercased()
    }

    /// The account's host: "myorg-my-account.snowflakecomputing.com", "xy12345.us-east-2.aws.snowflakecomputing.com".
    public var host: String {
        identifier.replacingOccurrences(of: "_", with: "-") + "." + domain
    }

    public var description: String { identifier }
}
