import Foundation

/// Who signs a connection's AWS requests: where the keys come from, and optionally an IAM role taken on with them.
/// Kept as `{ "keys": { … }, "assumeRole": { … } }`.
public struct AWSConnectionSettings: Hashable, Sendable, Codable {
    /// Where the keys come from.
    public var keys: AWSKeySource
    /// An IAM role taken on with the keys (AWS STS AssumeRole); nil to sign with the keys as they are.
    public var assumeRole: AWSAssumeRoleSettings?

    public init(keys: AWSKeySource = .accessKey(accessKeyID: ""), assumeRole: AWSAssumeRoleSettings? = nil) {
        self.keys = keys
        self.assumeRole = assumeRole
    }

    private enum CodingKeys: String, CodingKey {
        case keys, assumeRole
    }

    /// Fields missing from older files decode with their defaults; keys of a kind this version doesn't know read as an
    /// empty access key.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        keys = (try? container.decodeIfPresent(AWSKeySource.self, forKey: .keys)) ?? .accessKey(accessKeyID: "")
        assumeRole = try container.decodeIfPresent(AWSAssumeRoleSettings.self, forKey: .assumeRole)
    }

    /// The secrets these settings keep in the keychain: the key source's.
    public var secretKinds: [SecretKind] { keys.secretKinds }
}

/// An IAM role taken on with a connection's keys (AWS STS AssumeRole), with an external ID and an MFA device when the
/// role's trust policy asks for them. The MFA code is asked for at sign-in and never kept.
public struct AWSAssumeRoleSettings: Hashable, Sendable, Codable {
    /// The role's ARN: "arn:aws:iam::123456789012:role/Analyst".
    public var roleARN: String
    /// The external ID the role's trust policy asks for; empty for none. It isn't a secret.
    public var externalID: String
    /// The MFA device's ARN or a hardware device's serial number; empty for none.
    public var mfaSerial: String
    /// The role session's name; empty for one PuggleDB makes.
    public var roleSessionName: String
    /// How long the role's keys last, in seconds (900 to 43200); nil for AWS's default (an hour). A role taken on with
    /// another role's keys lasts at most an hour.
    public var durationSeconds: Int?

    public init(roleARN: String = "", externalID: String = "", mfaSerial: String = "", roleSessionName: String = "", durationSeconds: Int? = nil) {
        self.roleARN = roleARN
        self.externalID = externalID
        self.mfaSerial = mfaSerial
        self.roleSessionName = roleSessionName
        self.durationSeconds = durationSeconds
    }

    private enum CodingKeys: String, CodingKey {
        case roleARN, externalID, mfaSerial, roleSessionName, durationSeconds
    }

    /// Fields missing from older files decode with their defaults.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        roleARN = try container.decodeIfPresent(String.self, forKey: .roleARN) ?? ""
        externalID = try container.decodeIfPresent(String.self, forKey: .externalID) ?? ""
        mfaSerial = try container.decodeIfPresent(String.self, forKey: .mfaSerial) ?? ""
        roleSessionName = try container.decodeIfPresent(String.self, forKey: .roleSessionName) ?? ""
        durationSeconds = try container.decodeIfPresent(Int.self, forKey: .durationSeconds)
    }

    /// Whether taking on the role asks the person for an MFA code.
    public var needsMFACode: Bool {
        !mfaSerial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
