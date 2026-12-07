import Foundation

/// An Amazon Redshift connection's AWS settings: where the AWS keys come from. They sign the AWS calls a connection
/// makes: IAM credentials and AWS Secrets Manager when it signs in with them, and the cluster's or workgroup's tools
/// even when it signs in with a password. The region, cluster and workgroup are the profile's.
public struct RedshiftAWSSettings: Hashable, Sendable, Codable {
    /// Where the AWS keys come from.
    public var credentials: RedshiftAWSCredentialSource

    public init(credentials: RedshiftAWSCredentialSource = .accessKey(accessKeyID: "")) {
        self.credentials = credentials
    }

    private enum CodingKeys: String, CodingKey {
        case credentials
    }

    /// A source of keys a later version added, which this one doesn't know, reads as an empty access key, so the
    /// connection is still there to fix.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        credentials = (try? container.decodeIfPresent(RedshiftAWSCredentialSource.self, forKey: .credentials)) ?? .accessKey(accessKeyID: "")
    }

    /// The secrets these settings use: the secret access key and session token for an access key.
    public var secretKinds: [SecretKind] {
        switch credentials {
        case .accessKey: [.awsSecretAccessKey, .awsSessionToken]
        case .environment, .profile: []
        }
    }

    // MARK: AWS keys

    /// Every profile's name in the AWS folder's config and credentials files, `default` first and then the rest in
    /// alphabetical order: what the editor offers. Throws what `files` throws.
    public static func profileNames(in files: any RedshiftAWSProfileFiles) async throws -> [String] {
        try await RedshiftAWSSharedConfig.read(files).profileNames
    }

    /// Why the AWS profile `name` can't give PuggleDB keys, in the sentence a sign-in with it would give, or nil when it
    /// may work. The files are read and the profile's `source_profile` chain followed, but nothing is sent to AWS and
    /// no IAM Identity Center sign-in is read, so choosing a profile never calls AWS. Whether a kept IAM Identity Center
    /// sign-in has expired, and whether AWS takes the keys, is known only when a sign-in uses them. A file that can't be
    /// read gives its own sentence.
    public static func profileProblem(named name: String, in files: any RedshiftAWSProfileFiles) async -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return noProfile.localizedDescription }
        do {
            let resolver = RedshiftAWSProfileResolver(config: try await RedshiftAWSSharedConfig.read(files), files: files, environment: [:])
            _ = try resolver.plan(ofProfile: name)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// A client for AWS calls about the context's cluster or workgroup, signed with these settings' keys, in the
    /// profile's region (else, for a named AWS profile, the region it names; else the region of the AWS Secrets Manager
    /// secret the profile signs in with, when it's named by its ARN).
    ///
    /// - An access key: its ID here, with the secret access key and session token from the context's secrets.
    /// - The environment: `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and `AWS_SESSION_TOKEN`.
    /// - A named AWS profile, read from the context's `awsProfileFiles`: its access keys, a role's temporary keys (AWS
    ///   STS), or IAM Identity Center's for the sign-in kept in the AWS folder. Temporary keys are kept in memory and
    ///   reused until five minutes before they expire, so asking again is cheap.
    ///
    /// Throws `DatabaseError.configuration` with a sentence saying what's missing (a key, the region, access to the
    /// AWS folder), and `AWSServiceError` when AWS STS or IAM Identity Center refuses a profile's sign-in.
    public func client(in context: RedshiftSignInContext) async throws -> RedshiftAWSClient {
        try await client(in: context, regionHint: Self.regionHint(of: context.profile), http: AWSHTTPClient(), keyCache: .shared)
    }

    /// The region a profile's AWS calls fall back on when neither the profile, its host nor its AWS profile names one:
    /// that of the AWS Secrets Manager secret it signs in with, when the secret is named by its ARN.
    static func regionHint(of profile: RedshiftProfile) -> String? {
        guard case .secretsManager(let settings) = profile.authentication else { return nil }
        return secretRegion(settings.secretID)
    }

    /// The region an AWS Secrets Manager ARN names; nil for a secret's name or another service's ARN.
    static func secretRegion(_ secretID: String) -> String? {
        guard let arn = AWSARN(secretID.trimmingCharacters(in: .whitespacesAndNewlines)), arn.service == "secretsmanager", !arn.region.isEmpty else {
            return nil
        }
        return arn.region
    }

    /// `client(in:)`, taking `regionHint` (a secret's ARN's region) when neither the profile nor the AWS profile names
    /// one, and sending with `http` (tests shorten its waits).
    func client(in context: RedshiftSignInContext, regionHint: String?, http: AWSHTTPClient, keyCache: RedshiftAWSKeyCache) async throws
        -> RedshiftAWSClient {
        let profile = context.profile
        var region = profile.effectiveRegion
        let keys: AWSCredentials
        switch credentials {
        case .accessKey, .environment:
            if region.isEmpty { region = regionHint ?? "" }
            guard !region.isEmpty else { throw Self.noRegion(for: profile) }
            keys = try accessKeys(secrets: context.secrets, environment: context.environment)
        case .profile(let name):
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw Self.noProfile }
            guard let files = context.awsProfileFiles else { throw Self.needsFolder(for: name) }
            let resolver = RedshiftAWSProfileResolver(config: try await RedshiftAWSSharedConfig.read(files), files: files,
                                                      environment: context.environment, http: http, keyCache: keyCache)
            if region.isEmpty { region = resolver.region(ofProfile: name) ?? regionHint ?? "" }
            guard !region.isEmpty else { throw Self.noRegion(for: profile, awsProfile: name) }
            keys = try await resolver.keys(ofProfile: name, region: region).credentials
        }
        var client = RedshiftAWSClient(region: region, credentials: keys)
        client.http = http
        return client
    }

    /// An access key's or the environment's keys. Throws `DatabaseError.configuration` with a sentence saying what's
    /// missing; a named AWS profile's keys need the AWS folder's files, which `client(in:)` reads.
    func accessKeys(secrets: ConnectionSecrets, environment: [String: String]) throws -> AWSCredentials {
        switch credentials {
        case .accessKey(let accessKeyID):
            let id = accessKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else {
                throw DatabaseError.configuration(message: "Enter the AWS access key ID in the connection’s AWS settings.")
            }
            guard let secret = secrets.awsSecretAccessKey, !secret.isEmpty else {
                throw DatabaseError.configuration(message: "Enter the secret access key for \(String(id.prefix(4)))… in the connection’s AWS settings.")
            }
            let token = secrets.awsSessionToken.flatMap { $0.isEmpty ? nil : $0 }
            return AWSCredentials(accessKeyID: id, secretAccessKey: secret, sessionToken: token)
        case .environment:
            guard let found = AWSCredentials.fromEnvironment(environment) else {
                throw DatabaseError.configuration(message: "PuggleDB found no AWS keys in its environment. AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY "
                    + "are there only when PuggleDB is opened from Terminal with them set; enter an access key in the connection’s AWS settings instead.")
            }
            return found
        case .profile(let name):
            throw Self.needsFolder(for: name)
        }
    }

    /// The sentence for AWS keys from a named profile when no profile is chosen.
    static let noProfile = DatabaseError.configuration(message: "Choose the AWS profile to use in the connection’s AWS settings.")

    /// The sentence for a named AWS profile when PuggleDB may not read the AWS folder.
    static func needsFolder(for profile: String) -> DatabaseError {
        DatabaseError.configuration(message: "To use the AWS profile “\(profile)”, allow PuggleDB to read the AWS folder: choose Allow Access to "
            + "the AWS Folder… in the connection’s AWS settings.")
    }

    /// The sentence for a connection whose region nothing names.
    static func noRegion(for profile: RedshiftProfile, awsProfile: String? = nil) -> DatabaseError {
        let thing = profile.deployment == .serverless ? "workgroup" : "cluster"
        let advice = awsProfile.map { ", or add a region to the AWS profile “\($0)”" } ?? ""
        return DatabaseError.configuration(message: "Enter the AWS Region in the connection’s settings\(advice): the host name doesn’t say which "
            + "region the \(thing) is in.")
    }

    // MARK: Why a connection failed

    /// A sentence saying why a connection couldn't reach its cluster or workgroup, as AWS tells it ("The Amazon
    /// Redshift cluster “examplecluster” is paused…"), or nil when AWS can't tell (no keys, keys that may not ask, AWS
    /// out of reach). Asked only after a connection failed. A named AWS profile's keys are read from the context's
    /// `awsProfileFiles`.
    public func unreachableExplanation(in context: RedshiftSignInContext) async -> String? {
        await unreachableExplanation(in: context, http: AWSHTTPClient(), keyCache: .shared)
    }

    /// `unreachableExplanation(in:)` sending with `http`.
    func unreachableExplanation(in context: RedshiftSignInContext, http: AWSHTTPClient, keyCache: RedshiftAWSKeyCache) async -> String? {
        guard let client = try? await client(in: context, regionHint: Self.regionHint(of: context.profile), http: http, keyCache: keyCache) else {
            return nil
        }
        return await client.unavailability(of: context.profile.awsTarget)
    }

    /// `unreachableExplanation(in:)` without the AWS folder's files, so a connection whose keys come from a named AWS
    /// profile gets nil.
    public func unreachableExplanation(for profile: RedshiftProfile, secrets: ConnectionSecrets, environment: [String: String]) async -> String? {
        await unreachableExplanation(in: RedshiftSignInContext(profile: profile, secrets: secrets, environment: environment))
    }
}

/// Where an Amazon Redshift connection's AWS keys come from.
public enum RedshiftAWSCredentialSource: Hashable, Sendable {
    /// An access key: its ID here, and its secret access key (with a session token for temporary keys) in the keychain
    /// as `ConnectionSecrets.awsSecretAccessKey` and `.awsSessionToken`.
    case accessKey(accessKeyID: String)
    /// The environment's `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and `AWS_SESSION_TOKEN`, read again each time
    /// they're needed; a Mac app sees them only when it's opened from Terminal with them set.
    case environment
    /// A named profile in the AWS folder's config and credentials files, read through `RedshiftAWSProfileFiles` from
    /// the folder the person allowed PuggleDB to read.
    case profile(name: String)

    /// What the editor calls it: "Access Key", "Environment Variables", "AWS Profile".
    public var displayName: String {
        switch self {
        case .accessKey: "Access Key"
        case .environment: "Environment Variables"
        case .profile: "AWS Profile"
        }
    }
}

/// Kept as `{ "kind": "accessKey", "accessKeyID": "AKIA…" }`, `{ "kind": "environment" }` or
/// `{ "kind": "profile", "name": "analytics" }`.
extension RedshiftAWSCredentialSource: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind, accessKeyID, name
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "accessKey": self = .accessKey(accessKeyID: try container.decodeIfPresent(String.self, forKey: .accessKeyID) ?? "")
        case "environment": self = .environment
        case "profile": self = .profile(name: try container.decodeIfPresent(String.self, forKey: .name) ?? "")
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "AWS keys this version doesn’t know: \(kind).")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .accessKey(let accessKeyID):
            try container.encode("accessKey", forKey: .kind)
            try container.encode(accessKeyID, forKey: .accessKeyID)
        case .environment:
            try container.encode("environment", forKey: .kind)
        case .profile(let name):
            try container.encode("profile", forKey: .kind)
            try container.encode(name, forKey: .name)
        }
    }
}

// MARK: IAM credentials

/// Temporary database credentials from IAM: GetClusterCredentials (as a database user, created when it's missing if
/// `autoCreate`), GetClusterCredentialsWithIAM (as the IAM identity itself), or a Serverless workgroup's GetCredentials.
/// The AWS keys that ask for them are the profile's AWS settings'.
public struct RedshiftIAMSettings: Hashable, Sendable, Codable {
    /// The database user the credentials are for; empty for the profile's user.
    public var databaseUser: String
    /// Creates the database user when it doesn't exist.
    public var autoCreate: Bool
    /// The database groups the user joins for the session.
    public var databaseGroups: [String]
    /// How long the credentials last, in seconds (900 to 3600).
    public var durationSeconds: Int
    /// Signs in as the IAM identity rather than as `databaseUser` (GetClusterCredentialsWithIAM).
    public var usesIAMIdentity: Bool

    public init(databaseUser: String = "", autoCreate: Bool = false, databaseGroups: [String] = [], durationSeconds: Int = 900,
                usesIAMIdentity: Bool = false) {
        self.databaseUser = databaseUser
        self.autoCreate = autoCreate
        self.databaseGroups = databaseGroups
        self.durationSeconds = durationSeconds
        self.usesIAMIdentity = usesIAMIdentity
    }

    private enum CodingKeys: String, CodingKey {
        case databaseUser, autoCreate, databaseGroups, durationSeconds, usesIAMIdentity
    }

    /// Fields missing from older files decode with their defaults.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = RedshiftIAMSettings()
        databaseUser = try container.decodeIfPresent(String.self, forKey: .databaseUser) ?? defaults.databaseUser
        autoCreate = try container.decodeIfPresent(Bool.self, forKey: .autoCreate) ?? defaults.autoCreate
        databaseGroups = try container.decodeIfPresent([String].self, forKey: .databaseGroups) ?? defaults.databaseGroups
        durationSeconds = try container.decodeIfPresent(Int.self, forKey: .durationSeconds) ?? defaults.durationSeconds
        usesIAMIdentity = try container.decodeIfPresent(Bool.self, forKey: .usesIAMIdentity) ?? defaults.usesIAMIdentity
    }

    /// Which database user the credentials are for: the IAM identity's, or `databaseUser` (else the profile's user)
    /// with its groups. Throws when there's no user to ask for.
    public func request(for profile: RedshiftProfile) throws -> RedshiftAWSCredentialRequest {
        if usesIAMIdentity { return .iamIdentity }
        let own = databaseUser.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = own.isEmpty ? profile.user.trimmingCharacters(in: .whitespacesAndNewlines) : own
        guard !user.isEmpty else {
            throw DatabaseError.configuration(message: "Enter the database user to sign in to Amazon Redshift as with IAM credentials, or choose to "
                + "sign in as the IAM identity.")
        }
        return .databaseUser(user, autoCreate: autoCreate, groups: databaseGroups)
    }

    /// The provider that gets the credentials when the client signs in: one set for each database, asked for when a
    /// connection needs it and kept until a minute before it expires. Throws when there's no user to ask for.
    public func credentialProvider(in context: RedshiftSignInContext) throws -> any RedshiftCredentialProvider {
        try RedshiftAWSIAMCredentialProvider(settings: self, context: context)
    }
}

// MARK: AWS Secrets Manager

/// A database user name and password kept in an AWS Secrets Manager secret. The AWS keys that read it are the profile's
/// AWS settings'.
public struct RedshiftSecretsManagerSettings: Hashable, Sendable, Codable {
    /// The secret's name or ARN.
    public var secretID: String

    public init(secretID: String = "") {
        self.secretID = secretID
    }

    private enum CodingKeys: String, CodingKey {
        case secretID
    }

    /// A missing field decodes as empty.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        secretID = try container.decodeIfPresent(String.self, forKey: .secretID) ?? ""
    }

    /// The provider that reads the secret when the client signs in, keeping what it read for a few minutes, or until
    /// Redshift refuses it (a rotated password). Throws when there's no secret named.
    public func credentialProvider(in context: RedshiftSignInContext) throws -> any RedshiftCredentialProvider {
        try RedshiftAWSSecretCredentialProvider(settings: self, context: context)
    }
}

// MARK: The cluster or workgroup

extension RedshiftProfile {
    /// The cluster or workgroup AWS calls are about: the profile's deployment with its cluster identifier or workgroup
    /// name (the profile's, else the host's), and the host as its custom domain name when it isn't one of Amazon
    /// Redshift's endpoints, an IP address or a name without a dot.
    public var awsTarget: RedshiftAWSTarget {
        switch deployment {
        case .provisioned: .cluster(effectiveClusterIdentifier, customDomain: customDomainName)
        case .serverless: .workgroup(effectiveWorkgroupName, customDomain: customDomainName)
        }
    }

    /// The host, when it may be a custom domain name for the cluster or workgroup.
    private var customDomainName: String? {
        var host = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        guard host.contains("."), !host.contains(":"), endpoint == nil, !host.hasSuffix(".amazonaws.com"), !host.hasSuffix(".amazonaws.com.cn"),
              !host.split(separator: ".").allSatisfy({ $0.allSatisfy(\.isASCIIDigit) }) else { return nil }
        return host
    }
}
