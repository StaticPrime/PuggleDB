import Foundation

/// Who is signing in, for what a sign-in shows the person.
public struct DynamoDBSignInSubject: Hashable, Sendable {
    public var connectionID: ConnectionProfile.ID
    /// The connection's name, or one made from its settings.
    public var connectionName: String
    /// The server as the connection list names it: "us-east-1", "localhost:8000", the DAX cluster's host.
    public var server: String

    public init(connectionID: ConnectionProfile.ID, connectionName: String, server: String) {
        self.connectionID = connectionID
        self.connectionName = connectionName
        self.server = server
    }

    /// The subject for a connection's profile.
    public init(profile: DynamoDBProfile) {
        let name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(connectionID: profile.id, connectionName: name.isEmpty ? profile.suggestedName : name, server: profile.serverDescription)
    }
}

/// What a sign-in waits for the person to do.
public enum DynamoDBSignInWait: Hashable, Sendable {
    /// The browser was opened at this address to sign in there.
    case browser(URL)
}

/// An MFA code a sign-in asks for, to take on an IAM role whose trust policy asks for MFA.
public struct DynamoDBMFARequest: Hashable, Sendable {
    /// The MFA device: its ARN ("arn:aws:iam::123456789012:mfa/alice"), or a hardware device's serial number.
    public var serial: String
    /// The role taken on with the code.
    public var roleARN: String
    /// Why the code is asked again (a code AWS didn't take); nil the first time.
    public var problem: String?

    public init(serial: String, roleARN: String, problem: String? = nil) {
        self.serial = serial
        self.roleARN = roleARN
        self.problem = problem
    }

    /// The role's name: "Analyst" for "arn:aws:iam::123456789012:role/team/Analyst".
    public var roleName: String {
        guard let slash = roleARN.lastIndex(of: "/") else { return roleARN }
        return String(roleARN[roleARN.index(after: slash)...])
    }

    /// What the prompt says: "Enter the code from the MFA device arn:aws:iam::123456789012:mfa/alice to take on the role
    /// Analyst."
    public var message: String {
        "Enter the code from the MFA device \(serial) to take on the role \(roleName)."
    }
}

/// What a DynamoDB connection's sign-in asks of the person, given to the connector by the app: the browser, an MFA
/// code, a choice of role. Every call may come from any task; a sign-in waiting on one is stopped by cancelling its task
/// (the app's Cancel cancels the task it connects in), and then the call ends with `CancellationError`.
public protocol DynamoDBSignInInteraction: Sendable {
    /// The sign-in waits for the person (`wait`), or no longer does (nil): the app shows what to do, with a way to
    /// cancel, until it's called again with nil.
    func signInWaiting(_ wait: DynamoDBSignInWait?, for subject: DynamoDBSignInSubject) async

    /// Opens an address in the person's browser. Throws when it can't be opened.
    func openInBrowser(_ url: URL, for subject: DynamoDBSignInSubject) async throws

    /// Asks which IAM role to sign in with, when the identity provider's SAML response offers several and the
    /// connection names none. Throws `CancellationError` when the person cancels.
    func chooseRole(from roles: [AWSSAMLRole], for subject: DynamoDBSignInSubject) async throws -> AWSSAMLRole

    /// Asks which AWS account and role to sign in with, when IAM Identity Center gives several and the connection names
    /// none. Throws `CancellationError` when the person cancels.
    func chooseAccountRole(from assignments: [AWSIdentityCenterAssignment], for subject: DynamoDBSignInSubject) async throws
        -> AWSIdentityCenterAssignment

    /// Asks for the six digits an MFA device shows. Throws `CancellationError` when the person cancels.
    func mfaCode(_ request: DynamoDBMFARequest, for subject: DynamoDBSignInSubject) async throws -> String

    /// Keeps a token a sign-in gave (a refresh token, with what it belongs to) with the connection's secrets in the
    /// keychain, or forgets the kept one (nil) when it no longer works.
    func keep(_ token: String?, as kind: SecretKind, for subject: DynamoDBSignInSubject) async
}

/// What a DynamoDB connection's sign-in works with: the profile, its secrets, the person, the environment and the AWS
/// folder's files.
public struct DynamoDBSignInContext: Sendable {
    public var profile: DynamoDBProfile
    public var secrets: ConnectionSecrets
    /// What the sign-in may ask of the person; nil where nobody can answer (a task running on a schedule).
    public var interaction: (any DynamoDBSignInInteraction)?
    /// The environment AWS keys may come from.
    public var environment: [String: String]
    /// The AWS folder's files that named AWS profiles are read from; nil when the person hasn't allowed PuggleDB to read
    /// the folder.
    public var awsProfileFiles: (any AWSProfileFiles)?
    /// The URLSession the sign-in's requests to AWS STS, IAM Identity Center and identity providers go through, read
    /// each time one is sent: the connection's own once its transport is open (its SSH tunnel, proxy and TLS settings),
    /// or one that answers in place of the network; nil for a shared ephemeral session.
    let route: LockedValue<URLSession?>

    public init(profile: DynamoDBProfile, secrets: ConnectionSecrets, interaction: (any DynamoDBSignInInteraction)? = nil,
                environment: [String: String] = ProcessInfo.processInfo.environment, awsProfileFiles: (any AWSProfileFiles)? = nil,
                session: URLSession? = nil) {
        self.profile = profile
        self.secrets = secrets
        self.interaction = interaction
        self.environment = environment
        self.awsProfileFiles = awsProfileFiles
        route = LockedValue(session)
    }

    /// The URLSession the sign-in's requests go through from now on (the connection's, once its transport is open).
    public func send(through session: URLSession?) {
        route.set(session)
    }

    /// Who signs in, for what the sign-in shows.
    public var subject: DynamoDBSignInSubject { DynamoDBSignInSubject(profile: profile) }
}

/// Makes the provider of a connection's AWS keys from its settings: an access key, the environment's keys, a named AWS
/// profile, IAM Identity Center, SAML or OpenID Connect single sign-on, or DynamoDB local's placeholder key, with an IAM
/// role taken on with them when the settings name one.
public enum DynamoDBSignIn {
    /// The provider for the context's profile. Keys that never change are handed out as they are; any other source's
    /// are fetched when a request first needs them, kept for the connection in this run, and fetched again five
    /// minutes before they expire (`DynamoDBCredentialsProvider`). Throws `DatabaseError.configuration` with a sentence
    /// for settings that can't work: a missing key or secret, no environment keys, a source that signs in to AWS on a
    /// DynamoDB local connection.
    public static func credentialsProvider(in context: DynamoDBSignInContext) async throws -> any AWSCredentialsProviding {
        let profile = context.profile
        let accountID = profile.effectiveAccountID.isEmpty ? nil : profile.effectiveAccountID
        if profile.deployment == .local { try checkLocal(context) }
        if profile.aws.assumeRole.map(DynamoDBSignInFlow.isUsed) != true {
            switch profile.aws.keys {
            case .accessKey(let accessKeyID):
                return AWSStaticCredentialsProvider(try accessKey(accessKeyID, secrets: context.secrets), accountID: accountID)
            case .environment:
                return AWSStaticCredentialsProvider(try environmentKeys(context.environment), accountID: accountID)
            case .localPlaceholder(let accessKeyID):
                return AWSStaticCredentialsProvider.localPlaceholder(accessKeyID: accessKeyID)
            case .profile, .identityCenter, .saml, .webIdentity:
                break
            }
        }
        let flow = DynamoDBSignInFlow(context: context)
        try await flow.check()
        return DynamoDBCredentialsProvider(flow: flow)
    }

    /// Whether a connection's keys come from a sign-in (an AWS profile, IAM Identity Center, SAML or OpenID Connect) or
    /// a role, which Sign In Again starts afresh; not an access key, the environment's or the placeholder key alone.
    public static func signsIn(_ settings: AWSConnectionSettings) -> Bool {
        if let layer = settings.assumeRole, DynamoDBSignInFlow.isUsed(layer) { return true }
        switch settings.keys {
        case .profile, .identityCenter, .saml, .webIdentity: return true
        case .accessKey, .environment, .localPlaceholder: return false
        }
    }

    /// Forgets what a connection's sign-ins kept in this run (its keys, tokens and the role or account chosen) and the
    /// role keys kept for AWS profiles, so the next request signs in afresh. The refresh token in the keychain stays.
    public static func forgetSignIns(of connectionID: ConnectionProfile.ID) {
        DynamoDBSignInMemory.forget(connectionID)
        AWSKeyCache.dynamoDB.forgetAll()
    }

    /// The AWS folder's profiles, `default` first: the AWS tab's choices.
    public static func profileNames(in files: any AWSProfileFiles) async throws -> [String] {
        try await AWSSharedConfig.read(files).profileNames
    }

    /// Why the AWS profile `name` can't give a connection to `deployment` its keys, in the sentence a sign-in with it
    /// would give, or nil when it may work. The files are read and the profile's `source_profile` chain followed, but
    /// nothing is sent to AWS and no kept sign-in is read, so choosing a profile never calls AWS.
    public static func profileProblem(named name: String, in files: any AWSProfileFiles, deployment: DynamoDBDeployment) async -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return "Choose the AWS profile to use in the connection’s AWS settings." }
        do {
            var resolver = AWSProfileResolver(config: try await AWSSharedConfig.read(files), files: files, environment: [:])
            // Planning asks nobody anything, so the MFA codes' source is never asked.
            resolver.options = DynamoDBSignInFlow.profilePlanOptions(mfaCodes: DynamoDBMFACodes(interaction: nil, subject: planningSubject))
            let plan = try resolver.plan(ofProfile: name)
            return deployment == .local && !plan.isAccessKeys ? localSignInRefused : nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Whom the editor's check of an AWS profile is for: nobody is asked anything while planning.
    private static let planningSubject = DynamoDBSignInSubject(connectionID: ConnectionProfile.ID(UUID()), connectionName: "", server: "")

    /// The sentence for a DynamoDB local connection whose keys would come from AWS.
    static let localSignInRefused = "DynamoDB local doesn’t check AWS keys, so PuggleDB won’t sign in to AWS for it. Choose an access key or a "
        + "profile with access keys (its key ID names the local database file), or the placeholder key."

    /// DynamoDB local takes any key, and has no AWS STS or IAM Identity Center to sign in with: a source that would ask
    /// AWS (a role, single sign-on, a profile that isn't plain access keys) is refused with a sentence.
    static func checkLocal(_ context: DynamoDBSignInContext) throws {
        if let layer = context.profile.aws.assumeRole, DynamoDBSignInFlow.isUsed(layer) {
            throw DatabaseError.configuration(message: localSignInRefused)
        }
        switch context.profile.aws.keys {
        case .accessKey, .environment, .localPlaceholder, .profile:
            return
        case .identityCenter, .saml, .webIdentity:
            throw DatabaseError.configuration(message: localSignInRefused)
        }
    }

    /// The access key with its secret (and session token) from the secrets.
    static func accessKey(_ accessKeyID: String, secrets: ConnectionSecrets) throws -> AWSCredentials {
        let id = accessKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else {
            throw DatabaseError.configuration(message: "Enter the AWS access key ID in the connection’s AWS settings.")
        }
        guard let secret = secrets.awsSecretAccessKey, !secret.isEmpty else {
            throw DatabaseError.configuration(message: "Enter the secret access key for \(String(id.prefix(4)))… in the connection’s AWS settings.")
        }
        let token = secrets.awsSessionToken.flatMap { $0.isEmpty ? nil : $0 }
        return AWSCredentials(accessKeyID: id, secretAccessKey: secret, sessionToken: token)
    }

    /// The environment's keys (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`).
    static func environmentKeys(_ environment: [String: String]) throws -> AWSCredentials {
        guard let keys = AWSCredentials.fromEnvironment(environment) else {
            throw DatabaseError.configuration(message: "PuggleDB found no AWS keys in its environment. AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY "
                + "are there only when PuggleDB is opened from Terminal with them set; enter an access key in the connection’s AWS settings instead.")
        }
        return keys
    }
}
