import CryptoKit
import Foundation

/// Gets a named AWS profile's keys from the AWS folder's files, in the ways an app in the macOS sandbox can, and in the
/// order AWS's own tools try them:
///
/// 1. `role_arn`: the role's temporary keys from AWS STS (`AssumeRole`), asked for with the keys of `source_profile`
///    (or the environment's, for `credential_source = Environment`), with `external_id`, `role_session_name` and
///    `duration_seconds`. A profile that another takes its keys from uses its own access keys when it has them.
/// 2. `sso_session` (or the older `sso_start_url` and `sso_region` in the profile): IAM Identity Center's sign-in kept in
///    `sso/cache`, turned into the role's temporary keys (`GetRoleCredentials`) while it lasts. PuggleDB doesn't sign in
///    to IAM Identity Center itself; when the sign-in has expired, the sentence says to sign in again.
/// 3. `aws_access_key_id` and `aws_secret_access_key` (with `aws_session_token`), the credentials file's before
///    `credential_process` and the config file's after it.
///
/// `credential_process`, `web_identity_token_file`, `mfa_serial` and the other `credential_source`s need what the
/// sandbox doesn't allow or nobody to answer, so they're refused with a sentence saying why.
///
/// The files alone give a plan (`plan(ofProfile:)`), with those sentences for profiles that can't work; getting the keys
/// follows it. The editor's check of a profile is the plan, so it never disagrees with a sign-in and never asks AWS.
struct RedshiftAWSProfileResolver: Sendable {
    /// The AWS folder's config and credentials files.
    var config: RedshiftAWSSharedConfig
    /// Where IAM Identity Center's kept sign-ins are read from.
    var files: any RedshiftAWSProfileFiles
    /// Where `credential_source = Environment` finds its keys.
    var environment: [String: String]
    /// Sends the AWS STS and IAM Identity Center requests (tests shorten its waits).
    var http = AWSHTTPClient()
    /// Where keys that last only a while are kept between uses.
    var keyCache = RedshiftAWSKeyCache.shared

    /// How many profiles a role's keys may pass through (`source_profile`).
    static let longestChain = 10

    /// The region the profile names (`region`), for a connection that doesn't say; nil when it names none.
    func region(ofProfile name: String) -> String? {
        Self.setting("region", in: config.properties(of: name) ?? [:])
    }

    /// The profile's keys, for requests in `region`, which is also where AWS STS is asked for a role's keys. Keys that
    /// don't expire have `Date.distantFuture` as their expiration. Throws `DatabaseError.configuration` with a sentence
    /// when the profile can't give keys, and `AWSServiceError` when AWS STS or IAM Identity Center refuses.
    func keys(ofProfile name: String, region: String) async throws -> AWSTemporaryCredentials {
        try await keys(for: plan(ofProfile: name), region: region)
    }

    // MARK: Planning

    /// How the profile gets its keys, worked out from the files alone: nothing is sent and no sign-in is read. Throws
    /// the sentence a sign-in with the profile would give for a profile that can't work as it's written.
    func plan(ofProfile name: String) throws -> RedshiftAWSProfilePlan {
        try plan(of: name, chain: [])
    }

    /// The plan for `name`, reached through the profiles in `chain` (each the `source_profile` of the one before).
    private func plan(of name: String, chain: [String]) throws -> RedshiftAWSProfilePlan {
        guard let properties = config.properties(of: name) else { throw missingProfile(name, from: chain.last) }
        if !chain.isEmpty, let keys = try Self.accessKeys(in: properties, profile: name) {
            return .accessKeys(keys)
        }
        guard !chain.contains(name), chain.count < Self.longestChain else { throw Self.loop(chain + [name]) }
        let chain = chain + [name]
        if Self.setting("web_identity_token_file", in: properties) != nil {
            throw Self.problem("PuggleDB can’t use the AWS profile “\(name)”: it takes on its role with a web identity token read from a file "
                + "(web_identity_token_file), and the macOS app sandbox PuggleDB runs in doesn’t let it open that file. Use a profile with access "
                + "keys, a role or IAM Identity Center instead.")
        }
        if let roleARN = Self.setting("role_arn", in: properties) {
            return try rolePlan(roleARN, profile: name, properties: properties, chain: chain)
        }
        if Self.setting("sso_session", in: properties) != nil || Self.setting("sso_start_url", in: properties) != nil {
            return .identityCenter(try identityCenterRequest(profile: name, properties: properties))
        }
        if let keys = try Self.accessKeys(in: config.credentialProfiles[name] ?? [:], profile: name) {
            return .accessKeys(keys)
        }
        if Self.setting("credential_process", in: properties) != nil {
            throw Self.problem("PuggleDB can’t use the AWS profile “\(name)”: it gets its keys by running a program (credential_process), and "
                + "the macOS app sandbox PuggleDB runs in doesn’t let it run other programs. Use a profile with access keys, a role or IAM "
                + "Identity Center instead.")
        }
        if let keys = try Self.accessKeys(in: config.configProfiles[name] ?? [:], profile: name) {
            return .accessKeys(keys)
        }
        throw Self.problem("The AWS profile “\(name)” has no keys PuggleDB can use: no access keys, no role to take on and no IAM Identity "
            + "Center sign-in.")
    }

    /// A role taken on with the keys of the profile's `source_profile` or `credential_source`.
    private func rolePlan(_ roleARN: String, profile name: String, properties: [String: String], chain: [String]) throws -> RedshiftAWSProfilePlan {
        if Self.setting("mfa_serial", in: properties) != nil {
            throw Self.problem("PuggleDB can’t take on the role of the AWS profile “\(name)”: the profile asks for an MFA code (mfa_serial), "
                + "which PuggleDB doesn’t ask for. Use a profile without mfa_serial, or one that signs in through IAM Identity Center.")
        }
        var duration: Int?
        if let text = Self.setting("duration_seconds", in: properties) {
            guard let seconds = Int(text) else {
                throw Self.problem("The AWS profile “\(name)” has a duration_seconds that isn’t a number of seconds: “\(text)”.")
            }
            duration = seconds
        }
        let source: RedshiftAWSProfilePlan
        switch (Self.setting("source_profile", in: properties), Self.setting("credential_source", in: properties)) {
        case (let sourceProfile?, nil):
            source = try plan(of: sourceProfile, chain: chain)
        case (nil, let credentialSource?):
            source = try Self.credentialSourcePlan(credentialSource, profile: name)
        case (nil, nil):
            throw Self.problem("The AWS profile “\(name)” has a role to take on (role_arn) but no keys to take it on with. Add a source_profile "
                + "to it in the AWS folder’s config file.")
        case (_?, _?):
            throw Self.problem("The AWS profile “\(name)” has both a source_profile and a credential_source. Keep only one of them.")
        }
        let role = RedshiftAWSProfilePlan.Role(profile: name, roleARN: roleARN, externalID: Self.setting("external_id", in: properties),
                                               sessionName: Self.setting("role_session_name", in: properties), durationSeconds: duration)
        return .role(role, source: source)
    }

    /// The keys a `credential_source` names: the environment's for `Environment`; the others give keys only to programs
    /// running in AWS.
    static func credentialSourcePlan(_ credentialSource: String, profile name: String) throws -> RedshiftAWSProfilePlan {
        switch credentialSource.lowercased() {
        case "environment":
            return .environment(profile: name)
        case "ec2instancemetadata", "ecscontainer":
            throw problem("PuggleDB can’t use the AWS profile “\(name)”: its credential_source, “\(credentialSource)”, gives keys only to "
                + "programs running in AWS. Give the profile a source_profile instead.")
        default:
            throw problem("The AWS profile “\(name)” has a credential_source AWS doesn’t know: “\(credentialSource)”.")
        }
    }

    /// Where the profile signs in to IAM Identity Center, and the account and role it asks for: from its `sso_session`
    /// section, or from the profile itself in the older form.
    private func identityCenterRequest(profile name: String, properties: [String: String]) throws -> RedshiftAWSProfilePlan.IdentityCenter {
        let startURL: String?
        let ssoRegion: String?
        let cacheName: String?
        if let session = Self.setting("sso_session", in: properties) {
            guard let settings = config.ssoSessions[session] else {
                throw Self.problem("The AWS profile “\(name)” signs in with the IAM Identity Center session “\(session)” (sso_session), but the "
                    + "AWS folder’s config file has no [sso-session \(session)] section.")
            }
            startURL = Self.setting("sso_start_url", in: settings)
            ssoRegion = Self.setting("sso_region", in: settings)
            cacheName = session
        } else {
            startURL = Self.setting("sso_start_url", in: properties)
            ssoRegion = Self.setting("sso_region", in: properties)
            cacheName = startURL
        }
        guard let startURL, let ssoRegion, let cacheName else {
            throw Self.problem("The AWS profile “\(name)” doesn’t say where to sign in to IAM Identity Center: it needs sso_start_url and sso_region.")
        }
        guard let account = Self.setting("sso_account_id", in: properties), let role = Self.setting("sso_role_name", in: properties) else {
            throw Self.problem("The AWS profile “\(name)” doesn’t say which AWS account and role to use through IAM Identity Center: it needs "
                + "sso_account_id and sso_role_name.")
        }
        return RedshiftAWSProfilePlan.IdentityCenter(profile: name, startURL: startURL, region: ssoRegion, accountID: account, roleName: role,
                                                     cacheFileName: Self.ssoCacheFileName(for: cacheName))
    }

    // MARK: Access keys

    /// A profile's own access keys (`aws_access_key_id`, `aws_secret_access_key`, and `aws_session_token` or the older
    /// `aws_security_token`); nil when it has neither of the first two. Throws when it has only one of them.
    static func accessKeys(in properties: [String: String], profile name: String) throws -> AWSCredentials? {
        let id = setting("aws_access_key_id", in: properties)
        let secret = setting("aws_secret_access_key", in: properties)
        switch (id, secret) {
        case (nil, nil):
            return nil
        case (let id?, let secret?):
            let token = setting("aws_session_token", in: properties) ?? setting("aws_security_token", in: properties)
            return AWSCredentials(accessKeyID: id, secretAccessKey: secret, sessionToken: token)
        case (_?, nil):
            throw problem("The AWS profile “\(name)” has an access key ID but no secret access key (aws_secret_access_key).")
        case (nil, _?):
            throw problem("The AWS profile “\(name)” has a secret access key but no access key ID (aws_access_key_id).")
        }
    }

    /// Keys that don't expire, as temporary ones that last forever.
    static func lasting(_ keys: AWSCredentials) -> AWSTemporaryCredentials {
        AWSTemporaryCredentials(credentials: keys, expiration: .distantFuture)
    }

    // MARK: Getting the keys

    /// The keys a plan gives: access keys as they are, the environment's, a role's from AWS STS, or IAM Identity
    /// Center's. Keys that last only a while are kept until shortly before they expire.
    private func keys(for plan: RedshiftAWSProfilePlan, region: String) async throws -> AWSTemporaryCredentials {
        switch plan {
        case .accessKeys(let keys):
            return Self.lasting(keys)
        case .environment(let name):
            guard let keys = AWSCredentials.environment(environment) else {
                throw Self.problem("The AWS profile “\(name)” takes on its role with the environment’s keys (credential_source), and PuggleDB "
                    + "found none: AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY are there only when PuggleDB is opened from Terminal with them set.")
            }
            return Self.lasting(keys)
        case .role(let role, let source):
            return try await roleKeys(role, source: try await keys(for: source, region: region).credentials, region: region)
        case .identityCenter(let request):
            return try await identityCenterKeys(request)
        }
    }

    /// A role's temporary keys (`AssumeRole`), asked for with `source`.
    private func roleKeys(_ role: RedshiftAWSProfilePlan.Role, source: AWSCredentials, region: String) async throws -> AWSTemporaryCredentials {
        let cacheKey = ["role", role.profile, role.roleARN, role.externalID ?? "", role.sessionName ?? "", role.durationSeconds.map(String.init) ?? "",
                        AWSRegion.named(region).code, source.accessKeyID].joined(separator: "\n")
        if let kept = keyCache.keys(for: cacheKey) { return kept }
        var sts = AWSSecurityTokenService()
        sts.http = http
        let keys = try await sts.assumeRole(roleARN: role.roleARN, sessionName: role.sessionName ?? "PuggleDB-" + String(Int(Date().timeIntervalSince1970)),
                                            externalID: role.externalID, durationSeconds: role.durationSeconds, region: region, credentials: source)
        keyCache.keep(keys, for: cacheKey)
        return keys
    }

    /// The temporary keys of the account and role the profile names (`sso_account_id`, `sso_role_name`), from IAM
    /// Identity Center's portal (`GetRoleCredentials`, unsigned) with the sign-in kept in `sso/cache`.
    private func identityCenterKeys(_ request: RedshiftAWSProfilePlan.IdentityCenter) async throws -> AWSTemporaryCredentials {
        let name = request.profile
        let cacheKey = ["sso", request.startURL, request.accountID, request.roleName].joined(separator: "\n")
        if let kept = keyCache.keys(for: cacheKey) { return kept }

        let token = try await identityCenterToken(named: request.cacheFileName, profile: name)
        let reply: (status: Int, headers: [String: String], body: Data)
        do {
            reply = try await http.sendUnsigned(endpoint: "portal.sso", region: request.region, method: "GET", path: "/federation/credentials",
                                                query: [("account_id", request.accountID), ("role_name", request.roleName)],
                                                headers: [("x-amz-sso_bearer_token", token)], action: Self.roleCredentialsAction)
        } catch let error as AWSServiceError where error.code == "UnauthorizedException" {
            throw Self.problem("IAM Identity Center no longer takes the sign-in for the AWS profile “\(name)”. " + Self.signInAgain)
        } catch let error as AWSServiceError where error.code == "ForbiddenException" || error.code == "ResourceNotFoundException" {
            throw Self.problem("IAM Identity Center doesn’t give this sign-in the role “\(request.roleName)” in the AWS account \(request.accountID), "
                + "which the AWS profile “\(name)” asks for. Check sso_account_id and sso_role_name, or ask whoever manages IAM Identity Center to "
                + "assign you the role.")
        }
        guard let credentials = AWSJSONValue.parse(reply.body)?.object("roleCredentials"), let id = credentials.string("accessKeyId"),
              let secret = credentials.string("secretAccessKey"), let milliseconds = credentials.double("expiration") else {
            throw AWSServiceError.unreadableReply(action: Self.roleCredentialsAction, status: reply.status, region: AWSRegion.named(request.region).code)
        }
        let keys = AWSTemporaryCredentials(credentials: AWSCredentials(accessKeyID: id, secretAccessKey: secret,
                                                                       sessionToken: credentials.string("sessionToken")),
                                           expiration: Date(timeIntervalSince1970: milliseconds / 1000))
        keyCache.keep(keys, for: cacheKey)
        return keys
    }

    /// The access token of the sign-in kept in `sso/cache/<name>`, while it lasts. Throws a sentence saying it's
    /// missing, unreadable or expired, and that signing in to IAM Identity Center again refreshes it.
    private func identityCenterToken(named fileName: String, profile name: String) async throws -> String {
        guard let data = try await files.ssoCacheFile(named: fileName) else {
            throw Self.problem("There’s no IAM Identity Center sign-in for the AWS profile “\(name)” in the AWS folder. " + Self.signInAgain)
        }
        guard let kept = AWSJSONValue.parse(data), let token = kept.string("accessToken"),
              let expiresAt = Self.ssoExpiry(kept.string("expiresAt")) else {
            throw Self.problem("PuggleDB can’t read the IAM Identity Center sign-in for the AWS profile “\(name)” in the AWS folder. "
                + Self.signInAgain)
        }
        guard expiresAt.timeIntervalSinceNow > Self.tokenMargin else {
            throw Self.problem("The IAM Identity Center sign-in for the AWS profile “\(name)” has expired. " + Self.signInAgain)
        }
        return token
    }

    /// What every sentence about an IAM Identity Center sign-in that can't be used ends with.
    static let signInAgain = "Sign in to IAM Identity Center again with this profile: that refreshes it."

    /// How long a kept sign-in must still last, in seconds, to be used.
    static let tokenMargin: TimeInterval = 10

    /// What IAM policies call asking IAM Identity Center for a role's keys.
    static let roleCredentialsAction = "sso:GetRoleCredentials"

    /// The name of the file in `sso/cache` that keeps the sign-in for an `sso_session` (by the session's name) or an
    /// older profile (by its start URL): the name's SHA-1 in lower-case hex, then ".json".
    static func ssoCacheFileName(for name: String) -> String {
        Insecure.SHA1.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined() + ".json"
    }

    /// When a kept sign-in expires (`expiresAt`): "2026-12-07T18:30:00Z", with fractions of a second, or ending in
    /// "UTC" as older files have it.
    static func ssoExpiry(_ text: String?) -> Date? {
        guard var text = text?.trimmingCharacters(in: .whitespaces) else { return nil }
        if text.hasSuffix("UTC") { text = String(text.dropLast(3)) + "Z" }
        return AWSTimestamp.date(text)
    }

    // MARK: Sentences

    /// A setting's value; nil when it's missing or empty.
    static func setting(_ name: String, in properties: [String: String]) -> String? {
        guard let value = properties[name], !value.isEmpty else { return nil }
        return value
    }

    /// The sentence for a profile neither file has: one the connection names, or one another takes its keys from.
    private func missingProfile(_ name: String, from referrer: String?) -> DatabaseError {
        guard config.hasFiles else {
            return Self.problem("The AWS folder PuggleDB may read has no config or credentials file, so it has no AWS profile “\(name)”. Check "
                + "that it’s the AWS folder (.aws in your home folder).")
        }
        if let referrer {
            return Self.problem("The AWS profile “\(referrer)” takes its keys from the profile “\(name)” (source_profile), but the AWS folder’s "
                + "config and credentials files have no profile “\(name)”.")
        }
        return Self.problem("The AWS folder’s config and credentials files have no AWS profile “\(name)”. Check the profile’s name in the "
            + "connection’s AWS settings.")
    }

    /// The sentence for profiles that take their keys from each other in a loop, or through too many profiles.
    static func loop(_ chain: [String]) -> DatabaseError {
        let names = chain.map { "“\($0)”" }.joined(separator: " → ")
        if chain.count > longestChain {
            return problem("The AWS profiles \(names) pass their keys through too many profiles (source_profile).")
        }
        return problem("The AWS profiles \(names) take their keys from each other in a loop (source_profile), so none of them has keys to "
            + "start from.")
    }

    static func problem(_ sentence: String) -> DatabaseError {
        DatabaseError.configuration(message: sentence)
    }
}

/// How a named AWS profile gets its keys, as its files say, before anything is asked of AWS: what the editor checks a
/// profile with, and what a sign-in then follows.
indirect enum RedshiftAWSProfilePlan: Hashable, Sendable {
    /// The profile's own access keys.
    case accessKeys(AWSCredentials)
    /// The environment's keys, for the role of the profile named (`credential_source = Environment`).
    case environment(profile: String)
    /// A role taken on with the keys `source` gives.
    case role(Role, source: RedshiftAWSProfilePlan)
    /// IAM Identity Center's keys for an account and role, with the sign-in kept in `sso/cache`.
    case identityCenter(IdentityCenter)

    /// A role and how it's asked for (`AssumeRole`).
    struct Role: Hashable, Sendable {
        /// The profile that names the role.
        var profile: String
        var roleARN: String
        var externalID: String?
        /// The profile's `role_session_name`; nil for "PuggleDB-" and the time.
        var sessionName: String?
        var durationSeconds: Int?
    }

    /// Where a profile signs in to IAM Identity Center, and the account and role it asks for (`GetRoleCredentials`).
    struct IdentityCenter: Hashable, Sendable {
        /// The profile that names them.
        var profile: String
        var startURL: String
        /// IAM Identity Center's region (`sso_region`).
        var region: String
        var accountID: String
        var roleName: String
        /// The name of the file in `sso/cache` that keeps the sign-in.
        var cacheFileName: String
    }
}

/// AWS keys that last only a while (a role's, IAM Identity Center's), kept in memory until five minutes before they
/// expire, so connections and AWS calls made close together don't each ask AWS STS or IAM Identity Center again.
final class RedshiftAWSKeyCache: Sendable {
    /// The one every connection shares.
    static let shared = RedshiftAWSKeyCache()

    private let entries = LockedValue<[String: AWSTemporaryCredentials]>([:])

    /// The keys kept as `key`, while they still have five minutes to go.
    func keys(for key: String, at date: Date = Date()) -> AWSTemporaryCredentials? {
        entries.withLock { entries in
            guard let kept = entries[key] else { return nil }
            guard kept.isFresh(at: date) else {
                entries[key] = nil
                return nil
            }
            return kept
        }
    }

    func keep(_ keys: AWSTemporaryCredentials, for key: String) {
        entries.withLock { $0[key] = keys }
    }

    /// Forgets every kept key, after AWS refused some: the next request asks again.
    func forgetAll() {
        entries.set([:])
    }
}
