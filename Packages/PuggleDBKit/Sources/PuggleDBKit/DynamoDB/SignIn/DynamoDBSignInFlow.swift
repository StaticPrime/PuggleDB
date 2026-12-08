import Foundation

extension AWSKeyCache {
    /// The cache DynamoDB connections' AWS profiles share: AWS refusing a DynamoDB connection's keys empties it without
    /// touching Amazon Redshift's.
    static let dynamoDB = AWSKeyCache()
}

/// How a DynamoDB connection gets the keys it signs with, each time its credentials provider needs new ones:
/// 1. the source's keys (`AWSKeySource`): an access key, the environment's, a named AWS profile's (roles, IAM Identity
///    Center, an MFA code), IAM Identity Center's from a sign-in in the browser, a SAML or OpenID Connect sign-in's role
///    (AWS STS AssumeRoleWithSAML or AssumeRoleWithWebIdentity), or DynamoDB local's placeholder key;
/// 2. then, when the AWS settings name a role (`AWSAssumeRoleSettings`), that role's (AWS STS AssumeRole, signed with
///    the source's keys), with the external ID and an MFA code asked of the person when its trust policy asks for them.
///
/// Requests to AWS STS, IAM Identity Center and identity providers go through the connection's own URLSession (its SSH
/// tunnel, proxy and TLS settings), to the FIPS or dual-stack hosts its settings ask for. What's worth keeping is kept
/// for the connection in this run (`DynamoDBSignInMemory`), and refresh tokens in the keychain through the interaction.
struct DynamoDBSignInFlow: Sendable {
    let profile: DynamoDBProfile
    let secrets: ConnectionSecrets
    /// The person; nil when there's nobody to ask (a task on a schedule, or a refresh that mustn't ask).
    var interaction: (any DynamoDBSignInInteraction)?
    let environment: [String: String]
    let awsProfileFiles: (any AWSProfileFiles)?
    let subject: DynamoDBSignInSubject
    /// What the connection's sign-ins share in this run.
    var memory: DynamoDBSignInMemory
    /// Sends AWS STS's and IAM Identity Center's requests (tests shorten its waits), through `route`'s URLSession
    /// unless it has one of its own.
    var awsClient = AWSHTTPClient()
    /// Sends the requests to identity providers; nil for `route`'s URLSession.
    var identityProviders: (any AWSSignInHTTP)?
    /// The URLSession requests go through: the connection's, once its transport is open.
    let route: LockedValue<URLSession?>
    /// How long a request to an identity provider may wait for its reply, in seconds.
    var timeout: TimeInterval = 30
    /// Where AWS profiles' role keys are kept between uses.
    var keyCache = AWSKeyCache.dynamoDB
    /// Runs an AWS profile's `credential_process` (tests shorten its time limit).
    var credentialProcess = AWSCredentialProcess()
    /// The time expiries are checked against.
    var now: @Sendable () -> Date = { Date() } {
        didSet { memory.now = now }
    }

    init(context: DynamoDBSignInContext) {
        profile = context.profile
        secrets = context.secrets
        interaction = context.interaction
        environment = context.environment
        awsProfileFiles = context.awsProfileFiles
        subject = context.subject
        memory = DynamoDBSignInMemory(profile: context.profile, secrets: context.secrets)
        route = context.route
    }

    /// The client AWS STS's and IAM Identity Center's requests go through now.
    var aws: AWSHTTPClient {
        var client = awsClient
        if client.session == nil { client.session = route.value }
        return client
    }

    /// What the requests to identity providers go through now.
    var http: any AWSSignInHTTP {
        if let identityProviders { return identityProviders }
        var http = AWSURLSessionSignInHTTP()
        http.session = route.value
        return http
    }

    /// Whether the AWS settings' role is taken on: it names a role.
    static func isUsed(_ layer: AWSAssumeRoleSettings) -> Bool {
        !layer.roleARN.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The region AWS STS is asked in: the connection's.
    var region: String { profile.effectiveRegion }

    // MARK: Signing in

    /// The keys the connection signs with: the source's, then the role's when the settings name one. With
    /// `asksPerson` false (a refresh before the keys run out) nothing is asked of the person: a source that needs them
    /// fails with `AWSSignInError.Reason.needsPerson`.
    func signIn(asksPerson: Bool) async throws -> AWSTemporaryCredentials {
        var flow = self
        if !asksPerson { flow.interaction = nil }
        return try await flow.keys()
    }

    private func keys() async throws -> AWSTemporaryCredentials {
        guard let layer = profile.aws.assumeRole, Self.isUsed(layer) else {
            return try await baseKeys().keys
        }
        if let kept = memory.baseKeys {
            do {
                return try await roleKeys(layer, base: BaseKeys(keys: kept, isRoleSession: sourceGivesRoleKeys))
            } catch let error as AWSServiceError where error.isCredentialFailure {
                // The source's kept keys no longer work: they're fetched again below.
                memory.setBaseKeys(nil)
            }
        }
        let base = try await baseKeys()
        if base.keys.expiration != .distantFuture { memory.setBaseKeys(base.keys) }
        return try await roleKeys(layer, base: base)
    }

    /// A source's keys, and whether they're a role's (so a role taken on with them is chained, and lasts at most an
    /// hour).
    struct BaseKeys: Sendable {
        var keys: AWSTemporaryCredentials
        var isRoleSession: Bool
    }

    /// Whether the source's keys are a role's: IAM Identity Center's, a SAML or OpenID Connect sign-in's, or an AWS
    /// profile's that takes on a role or signs in with IAM Identity Center (known once its keys were fetched).
    private var sourceGivesRoleKeys: Bool {
        switch profile.aws.keys {
        case .identityCenter, .saml, .webIdentity, .profile: true
        case .accessKey, .environment, .localPlaceholder: false
        }
    }

    /// The source's keys. Keys that don't expire have `Date.distantFuture` as their expiration.
    func baseKeys() async throws -> BaseKeys {
        switch profile.aws.keys {
        case .accessKey(let accessKeyID):
            return BaseKeys(keys: Self.lasting(try DynamoDBSignIn.accessKey(accessKeyID, secrets: secrets)), isRoleSession: false)
        case .environment:
            return BaseKeys(keys: Self.lasting(try DynamoDBSignIn.environmentKeys(environment)), isRoleSession: false)
        case .localPlaceholder(let accessKeyID):
            return BaseKeys(keys: Self.lasting(AWSStaticCredentialsProvider.localPlaceholder(accessKeyID: accessKeyID).keys), isRoleSession: false)
        case .profile(let name):
            return try await profileKeys(name)
        case .identityCenter(let settings):
            return BaseKeys(keys: try await identityCenterKeys(settings), isRoleSession: true)
        case .saml(let settings):
            return BaseKeys(keys: try await samlKeys(settings), isRoleSession: true)
        case .webIdentity(let settings):
            return BaseKeys(keys: try await webIdentityKeys(settings), isRoleSession: true)
        }
    }

    /// Keys that don't expire, as temporary ones that last forever.
    static func lasting(_ keys: AWSCredentials) -> AWSTemporaryCredentials {
        AWSTemporaryCredentials(credentials: keys, expiration: .distantFuture)
    }

    // MARK: Checking the settings

    /// Checks what can be checked before anything is sent: the role's ARN, external ID, session name and duration, an
    /// AWS profile's files (that it's there and can work, without reading any sign-in), and what single sign-on needs.
    /// Throws `DatabaseError.configuration` or `AWSSignInError` with a sentence.
    func check() async throws {
        if let layer = profile.aws.assumeRole, Self.isUsed(layer) { _ = try Self.checkedRole(layer) }
        switch profile.aws.keys {
        case .profile(let name):
            let resolver = try await resolver(for: name)
            let plan = try resolver.plan(ofProfile: Self.cleaned(name) ?? name)
            if profile.deployment == .local, !plan.isAccessKeys {
                throw DatabaseError.configuration(message: DynamoDBSignIn.localSignInRefused)
            }
        case .identityCenter(let settings):
            _ = try identityCenterInstance(settings)
        case .saml(let settings):
            _ = try samlLoginURL(settings)
        case .webIdentity(let settings):
            _ = try webIdentityRole(settings)
            guard Self.cleaned(settings.clientID) != nil else {
                throw AWSSignInError.configuration("Enter the client ID the identity provider gave PuggleDB’s sign-in.")
            }
        case .accessKey, .environment, .localPlaceholder:
            break
        }
    }

    // MARK: The role

    /// The role settings as AWS STS takes them. Throws a sentence for an ARN, external ID, session name or duration AWS
    /// would refuse.
    static func checkedRole(_ layer: AWSAssumeRoleSettings) throws -> (roleARN: String, externalID: String?, serial: String?, sessionName: String?,
                                                                     duration: Int?) {
        guard let roleARN = cleaned(layer.roleARN), let arn = AWSARN(roleARN), arn.service == "iam", arn.resource.hasPrefix("role/") else {
            throw DatabaseError.configuration(message: "Enter the ARN of the IAM role to take on, like arn:aws:iam::123456789012:role/Analyst.")
        }
        let externalID = cleaned(layer.externalID)
        if let externalID, !isExternalID(externalID) {
            throw DatabaseError.configuration(message: "The external ID must be 2 to 1,224 letters, digits and the characters + = , . @ : / - with "
                + "no spaces.")
        }
        let sessionName = cleaned(layer.roleSessionName)
        if let sessionName, !isSessionName(sessionName) {
            throw DatabaseError.configuration(message: "The role session name must be 2 to 64 letters, digits and the characters + = , . @ - with "
                + "no spaces.")
        }
        if let duration = layer.durationSeconds, !(900...43_200).contains(duration) {
            throw DatabaseError.configuration(message: "A role session lasts from 15 minutes to 12 hours (900 to 43,200 seconds).")
        }
        return (roleARN, externalID, cleaned(layer.mfaSerial), sessionName, layer.durationSeconds)
    }

    /// Whether text is an external ID AWS STS takes: 2 to 1224 of `[\w+=,.@:/-]`.
    static func isExternalID(_ text: String) -> Bool {
        (2...1224).contains(text.count) && text.unicodeScalars.allSatisfy { isWordScalar($0) || "+=,.@:/-".unicodeScalars.contains($0) }
    }

    /// Whether text is a role session name AWS STS takes: 2 to 64 of `[\w+=,.@-]`.
    static func isSessionName(_ text: String) -> Bool {
        (2...64).contains(text.count) && text.unicodeScalars.allSatisfy { isWordScalar($0) || "+=,.@-".unicodeScalars.contains($0) }
    }

    private static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "_")
    }

    /// The most seconds AWS gives a role taken on with another role's keys.
    static let chainedRoleLimit = 3600

    /// How many MFA codes are asked for before AWS's refusal is shown.
    static let mfaTries = 3

    /// The role's keys (AssumeRole, signed with the source's keys), with the MFA code asked of the person when the
    /// settings name an MFA device: again, saying why, when AWS refuses it, at most three times. A role taken on with
    /// another role's keys asks for at most an hour.
    func roleKeys(_ layer: AWSAssumeRoleSettings, base: BaseKeys) async throws -> AWSTemporaryCredentials {
        let role = try Self.checkedRole(layer)
        var duration = role.duration
        if base.isRoleSession, let asked = duration, asked > Self.chainedRoleLimit { duration = Self.chainedRoleLimit }
        let sts = securityTokenService(signed: true)
        let sessionName = role.sessionName ?? "PuggleDB-" + String(Int(now().timeIntervalSince1970))
        guard let serial = role.serial else {
            return try await sts.assumeRole(roleARN: role.roleARN, sessionName: sessionName, externalID: role.externalID, durationSeconds: duration,
                                            region: try stsRegion(), credentials: base.keys.credentials)
        }
        let codes = DynamoDBMFACodes(interaction: interaction, subject: subject)
        var problem: String?
        var tries = 0
        while true {
            let code = try await codes.mfaCode(serial: serial, roleARN: role.roleARN, problem: problem)
            let digits = code.filter { !$0.isWhitespace }
            guard AWSSecurityTokenService.isMFACode(digits) else {
                problem = "Enter the six digits the MFA device shows."
                continue
            }
            do {
                return try await sts.assumeRole(roleARN: role.roleARN, sessionName: sessionName, externalID: role.externalID, durationSeconds: duration,
                                                serialNumber: serial, tokenCode: digits, region: try stsRegion(), credentials: base.keys.credentials)
            } catch let error as AWSServiceError where AWSSecurityTokenService.refusedMFACode(error) && tries < Self.mfaTries - 1 {
                tries += 1
                problem = "AWS didn’t take the code \(digits). Enter the code the MFA device shows now; each code works once."
            }
        }
    }

    /// The region AWS STS is asked in; a sentence when the connection names none.
    func stsRegion() throws -> String {
        guard !region.isEmpty else {
            throw DatabaseError.configuration(message: "Enter the AWS Region in the connection’s settings: signing in asks AWS STS there.")
        }
        return region
    }

    /// AWS STS, through the connection's URLSession, at the FIPS or dual-stack host its settings ask for (signed for
    /// that host when `signed`).
    func securityTokenService(signed: Bool) -> AWSSecurityTokenService {
        var sts = AWSSecurityTokenService()
        sts.http = aws
        if AWSServiceEndpoints.override == nil, let endpoint = DynamoDBSignInEndpoints.sts(region: region, profile: profile) {
            sts.http.endpoint = endpoint
            sts.http.signsSentHost = signed
        }
        return sts
    }

    // MARK: AWS profiles

    /// A named AWS profile's keys, as AWS's own tools read the profile, with DynamoDB's additions: an MFA code asked of
    /// the person for `mfa_serial`, PuggleDB's own IAM Identity Center sign-in when the AWS folder's has expired,
    /// `login_session` profiles' unexpired keys, and chained roles capped at an hour.
    func profileKeys(_ name: String) async throws -> BaseKeys {
        let resolver = try await resolver(for: name)
        let name = Self.cleaned(name) ?? name
        let plan = try resolver.plan(ofProfile: name)
        if profile.deployment == .local, !plan.isAccessKeys {
            throw DatabaseError.configuration(message: DynamoDBSignIn.localSignInRefused)
        }
        var keys = try await resolver.keys(ofProfile: name, region: try stsRegion())
        if keys.account == nil { keys.accountID = resolver.accountID(ofProfile: name) }
        return BaseKeys(keys: keys, isRoleSession: plan.givesRoleKeys)
    }

    /// The resolver for the AWS folder's profiles, with DynamoDB's options. Throws a sentence for no profile name, or
    /// when PuggleDB may not read the AWS folder.
    func resolver(for name: String) async throws -> AWSProfileResolver {
        guard let name = Self.cleaned(name) else {
            throw DatabaseError.configuration(message: "Choose the AWS profile to use in the connection’s AWS settings.")
        }
        guard let files = awsProfileFiles else {
            throw DatabaseError.configuration(message: "To use the AWS profile “\(name)”, allow PuggleDB to read the AWS folder: choose Allow Access "
                + "to the AWS Folder… in the connection’s AWS settings.")
        }
        var resolver = AWSProfileResolver(config: try await AWSSharedConfig.read(files), files: files, environment: environment, http: aws,
                                          keyCache: keyCache)
        resolver.options = profileOptions
        return resolver
    }

    /// What DynamoDB reads in an AWS profile that Amazon Redshift doesn't, the same for a sign-in and for the editor's
    /// check of a profile: an MFA code for `mfa_serial` (asked of `mfaCodes`), `login_session` keys, `credential_process`
    /// run for its keys (`process`), a role taken on with a web identity token file, roles chained through profiles held
    /// to an hour, and an `sso_session` that must agree with its profile.
    static func profilePlanOptions(mfaCodes: any AWSMFACodeSource, process: AWSCredentialProcess = AWSCredentialProcess())
        -> AWSProfileResolver.Options {
        var options = AWSProfileResolver.Options()
        options.mfaCodes = mfaCodes
        options.readsLoginSessions = true
        options.capsChainedRoles = true
        options.checksSSOSessionAgreement = true
        options.credentialProcess = process
        options.readsWebIdentityTokens = true
        return options
    }

    /// DynamoDB's way with AWS profiles.
    var profileOptions: AWSProfileResolver.Options {
        var options = Self.profilePlanOptions(mfaCodes: DynamoDBMFACodes(interaction: interaction, subject: subject), process: credentialProcess)
        options.identityCenterSignIn = DynamoDBProfileIdentityCenter(flow: self)
        let profile = profile
        // A test's override of every AWS endpoint wins over the FIPS and dual-stack hosts.
        options.stsEndpoint = { region in AWSServiceEndpoints.override == nil ? DynamoDBSignInEndpoints.sts(region: region, profile: profile) : nil }
        options.portalEndpoint = { region in
            AWSServiceEndpoints.override == nil ? DynamoDBSignInEndpoints.portal(region: region, profile: profile) : nil
        }
        return options
    }

    // MARK: The person

    /// The person, for what only they can do; throws a sentence saying so when there's nobody to ask.
    func person() throws -> any DynamoDBSignInInteraction {
        guard let interaction else { throw Self.needsPerson(subject) }
        return interaction
    }

    /// The sentence for a sign-in that needs someone at the Mac when there's nobody to ask.
    static func needsPerson(_ subject: DynamoDBSignInSubject) -> AWSSignInError {
        AWSSignInError(.needsPerson, "“\(subject.connectionName)” signs in to AWS in a way that needs someone at the Mac. Connect from its window "
            + "first; PuggleDB then reuses the sign-in until it expires.")
    }

    /// Sends the person to the browser at the address `address` makes for the listener's port, shows that the sign-in
    /// waits for them, and returns what the browser brought back to the listener on 127.0.0.1. The wait ends after
    /// `timeoutSeconds` (at least 10), or with `CancellationError` when the person cancels.
    func browserSignIn(port: Int, timeoutSeconds: Int, expecting expected: AWSSignInListener.Expected, interaction: any DynamoDBSignInInteraction,
                       address: (UInt16) async throws -> URL) async throws -> AWSSignInListener.Received {
        let subject = subject
        return try await AWSBrowserSignIn.run(port: port, timeoutSeconds: timeoutSeconds, expecting: expected, address: address,
                                              waiting: { url in await interaction.signInWaiting(url.map { .browser($0) }, for: subject) },
                                              open: { url in try await interaction.openInBrowser(url, for: subject) })
    }

    // MARK: Refresh tokens

    /// Keeps a refresh token (with what it belongs to, as text): for this run, and in the keychain through the
    /// interaction.
    func keepRefreshToken(_ kept: String?) async {
        guard let kept, !kept.isEmpty else { return }
        memory.setRefreshToken(kept)
        await interaction?.keep(kept, as: .oauthRefreshToken, for: subject)
    }

    /// Forgets the refresh token that was refused, here and in the keychain, so it isn't tried again.
    func forgetRefreshToken() async {
        memory.setRefreshToken(nil)
        await interaction?.keep(nil, as: .oauthRefreshToken, for: subject)
    }

    // MARK: Support

    /// The text trimmed; nil when that leaves nothing.
    static func cleaned(_ text: String?) -> String? {
        AWSBrowserSignIn.cleaned(text)
    }
}

extension AWSProfilePlan {
    /// Whether the profile's keys are its own access keys, used as they are.
    var isAccessKeys: Bool {
        if case .accessKeys = self { return true }
        return false
    }
}

/// The MFA codes an AWS profile's role or the connection's role asks for, from the person.
struct DynamoDBMFACodes: AWSMFACodeSource {
    let interaction: (any DynamoDBSignInInteraction)?
    let subject: DynamoDBSignInSubject

    func mfaCode(serial: String, roleARN: String, problem: String?) async throws -> String {
        guard let interaction else { throw DynamoDBSignInFlow.needsPerson(subject) }
        return try await interaction.mfaCode(DynamoDBMFARequest(serial: serial, roleARN: roleARN, problem: problem), for: subject)
    }
}
