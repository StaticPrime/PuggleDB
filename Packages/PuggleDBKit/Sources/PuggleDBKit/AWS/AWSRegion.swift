import Foundation

/// An AWS region: its code, which endpoints, ARNs and signatures use ("us-east-1"), and the plain name AWS gives it
/// ("US East (N. Virginia)").
public struct AWSRegion: Hashable, Sendable, Codable, Identifiable {
    /// The region’s code: "us-east-1", "eu-central-1".
    public var code: String
    /// What AWS calls it: "US East (N. Virginia)", "Europe (Frankfurt)". A region PuggleDB doesn’t know is named by its
    /// code.
    public var name: String

    public init(code: String, name: String) {
        self.code = code
        self.name = name
    }

    /// The code, which is what tells regions apart.
    public var id: String { code }

    /// What a menu shows: "US East (N. Virginia) — us-east-1", or the code alone for a region PuggleDB doesn’t know.
    public var title: String { name == code ? code : name + " — " + code }

    /// Whether it’s one of AWS’s regions in China, whose endpoints are under `amazonaws.com.cn`.
    public var isChina: Bool { code.hasPrefix("cn-") }

    /// The domain its services' endpoints are under: "amazonaws.com", or "amazonaws.com.cn" in China.
    public var domain: String { isChina ? "amazonaws.com.cn" : "amazonaws.com" }

    // MARK: The regions

    /// AWS’s commercial regions at the end of 2026, in the order a menu lists them: the United States first, then the
    /// others by name. Two of the 36 are unconfirmed: me-west-1 and sa-west-1 have roots in Amazon RDS’s certificate
    /// bundle, and AWS’s own partition data gives them these names, but on 2026-12-02 AWS’s documentation didn’t list them
    /// among its open regions, so PuggleDB can’t say that every account can use them, or that they offer Aurora MySQL. A
    /// request to a region the keys’ account can’t use fails with AWS’s own error.
    public static let commercial: [AWSRegion] = [
        AWSRegion(code: "us-east-1", name: "US East (N. Virginia)"),
        AWSRegion(code: "us-east-2", name: "US East (Ohio)"),
        AWSRegion(code: "us-west-1", name: "US West (N. California)"),
        AWSRegion(code: "us-west-2", name: "US West (Oregon)"),
        AWSRegion(code: "af-south-1", name: "Africa (Cape Town)"),
        AWSRegion(code: "ap-east-1", name: "Asia Pacific (Hong Kong)"),
        AWSRegion(code: "ap-south-2", name: "Asia Pacific (Hyderabad)"),
        AWSRegion(code: "ap-southeast-3", name: "Asia Pacific (Jakarta)"),
        AWSRegion(code: "ap-southeast-5", name: "Asia Pacific (Malaysia)"),
        AWSRegion(code: "ap-southeast-4", name: "Asia Pacific (Melbourne)"),
        AWSRegion(code: "ap-south-1", name: "Asia Pacific (Mumbai)"),
        AWSRegion(code: "ap-southeast-6", name: "Asia Pacific (New Zealand)"),
        AWSRegion(code: "ap-northeast-3", name: "Asia Pacific (Osaka)"),
        AWSRegion(code: "ap-northeast-2", name: "Asia Pacific (Seoul)"),
        AWSRegion(code: "ap-southeast-1", name: "Asia Pacific (Singapore)"),
        AWSRegion(code: "ap-southeast-2", name: "Asia Pacific (Sydney)"),
        AWSRegion(code: "ap-east-2", name: "Asia Pacific (Taipei)"),
        AWSRegion(code: "ap-southeast-7", name: "Asia Pacific (Thailand)"),
        AWSRegion(code: "ap-northeast-1", name: "Asia Pacific (Tokyo)"),
        AWSRegion(code: "ca-central-1", name: "Canada (Central)"),
        AWSRegion(code: "ca-west-1", name: "Canada West (Calgary)"),
        AWSRegion(code: "eu-central-1", name: "Europe (Frankfurt)"),
        AWSRegion(code: "eu-west-1", name: "Europe (Ireland)"),
        AWSRegion(code: "eu-west-2", name: "Europe (London)"),
        AWSRegion(code: "eu-south-1", name: "Europe (Milan)"),
        AWSRegion(code: "eu-west-3", name: "Europe (Paris)"),
        AWSRegion(code: "eu-south-2", name: "Europe (Spain)"),
        AWSRegion(code: "eu-north-1", name: "Europe (Stockholm)"),
        AWSRegion(code: "eu-central-2", name: "Europe (Zurich)"),
        AWSRegion(code: "il-central-1", name: "Israel (Tel Aviv)"),
        AWSRegion(code: "mx-central-1", name: "Mexico (Central)"),
        AWSRegion(code: "me-south-1", name: "Middle East (Bahrain)"),
        AWSRegion(code: "me-west-1", name: "Middle East (Saudi Arabia)"), // Unconfirmed, as above.
        AWSRegion(code: "me-central-1", name: "Middle East (UAE)"),
        AWSRegion(code: "sa-west-1", name: "South America (Chile)"), // Unconfirmed, as above.
        AWSRegion(code: "sa-east-1", name: "South America (São Paulo)"),
    ]

    /// The regions outside AWS’s commercial partition that PuggleDB knows by name: AWS GovCloud (US) and China.
    static let others: [AWSRegion] = [
        AWSRegion(code: "us-gov-east-1", name: "AWS GovCloud (US-East)"),
        AWSRegion(code: "us-gov-west-1", name: "AWS GovCloud (US-West)"),
        AWSRegion(code: "cn-north-1", name: "China (Beijing)"),
        AWSRegion(code: "cn-northwest-1", name: "China (Ningxia)"),
    ]

    /// The region for a code as typed (any case, spaces around it ignored): with its plain name when PuggleDB knows it,
    /// otherwise named by its code, so a region newer than this list still works.
    public static func named(_ code: String) -> AWSRegion {
        let cleaned = code.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return (commercial + others).first { $0.code == cleaned } ?? AWSRegion(code: cleaned, name: cleaned)
    }
}
