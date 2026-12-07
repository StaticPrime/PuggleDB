import Foundation

/// Hands each connection IAM's temporary database credentials for its database: one set for each database, asked for
/// when a connection needs it and kept until a minute before it expires (or AWS's `NextRefreshTime`), so a session's
/// pooled connections and consoles share it. Connections asking at once share one request.
actor RedshiftAWSIAMCredentialProvider: RedshiftCredentialProvider {
    let settings: RedshiftIAMSettings
    let context: RedshiftSignInContext
    /// The database user they're for.
    let request: RedshiftAWSCredentialRequest
    /// Sends the AWS requests (tests shorten its waits).
    let http: AWSHTTPClient
    let keyCache: RedshiftAWSKeyCache
    /// The time kept credentials are checked against (tests move it on).
    let now: @Sendable () -> Date

    /// What AWS gave, by database.
    private var kept: [String: RedshiftAWSDatabaseCredentials] = [:]
    /// Requests under way, by database.
    private var pending: [String: Task<RedshiftAWSDatabaseCredentials, any Error>] = [:]

    /// Throws when there's no database user to ask for.
    init(settings: RedshiftIAMSettings, context: RedshiftSignInContext, http: AWSHTTPClient = AWSHTTPClient(),
         keyCache: RedshiftAWSKeyCache = .shared, now: @escaping @Sendable () -> Date = { Date() }) throws {
        self.settings = settings
        self.context = context
        request = try settings.request(for: context.profile)
        self.http = http
        self.keyCache = keyCache
        self.now = now
    }

    func credential(for database: String) async throws -> RedshiftCredential {
        let database = database.trimmingCharacters(in: .whitespacesAndNewlines)
        if let credentials = kept[database], credentials.isFresh(at: now()) { return Self.credential(credentials) }
        let task: Task<RedshiftAWSDatabaseCredentials, any Error>
        if let underway = pending[database] {
            task = underway
        } else {
            task = Task { [settings, context, request, http, keyCache] in
                try await Self.fetch(database: database, settings: settings, context: context, request: request, http: http, keyCache: keyCache)
            }
            pending[database] = task
        }
        do {
            let credentials = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            if pending[database] == task { pending[database] = nil }
            kept[database] = credentials
            return Self.credential(credentials)
        } catch {
            if pending[database] == task { pending[database] = nil }
            throw error
        }
    }

    /// Redshift refused credentials given: every database's are asked for again.
    func credentialRefused() async {
        kept.removeAll()
    }

    /// New credentials from AWS, signed with the profile's AWS keys. Keys a named AWS profile gave that AWS refuses are
    /// forgotten, so the next try gets new ones.
    private static func fetch(database: String, settings: RedshiftIAMSettings, context: RedshiftSignInContext,
                              request: RedshiftAWSCredentialRequest, http: AWSHTTPClient,
                              keyCache: RedshiftAWSKeyCache) async throws -> RedshiftAWSDatabaseCredentials {
        let aws = context.profile.aws ?? RedshiftAWSSettings()
        let client = try await aws.client(in: context, regionHint: nil, http: http, keyCache: keyCache)
        do {
            return try await client.databaseCredentials(for: context.profile.awsTarget, as: request, database: database.isEmpty ? nil : database,
                                                        durationSeconds: settings.durationSeconds)
        } catch let error as AWSServiceError where error.isCredentialFailure {
            keyCache.forgetAll()
            throw error
        }
    }

    private static func credential(_ credentials: RedshiftAWSDatabaseCredentials) -> RedshiftCredential {
        .password(RedshiftPasswordCredential(user: credentials.user, password: credentials.password, expiration: credentials.expiration))
    }
}

/// Hands each connection the database user name and password kept in an AWS Secrets Manager secret, read when a
/// connection needs it and kept for five minutes, or until Redshift refuses it (the secret's password was rotated).
/// Connections asking at once share one read.
actor RedshiftAWSSecretCredentialProvider: RedshiftCredentialProvider {
    /// How long a secret read is used before it's read again, in seconds.
    static let keptFor: TimeInterval = 300

    /// The secret's name or ARN.
    let secretID: String
    let context: RedshiftSignInContext
    /// Sends the AWS requests (tests shorten its waits).
    let http: AWSHTTPClient
    let keyCache: RedshiftAWSKeyCache
    /// The time a read's age is measured with (tests move it on).
    let now: @Sendable () -> Date

    private var kept: (credential: RedshiftPasswordCredential, readAt: Date)?
    private var pending: Task<RedshiftPasswordCredential, any Error>?

    /// Throws when no secret is named.
    init(settings: RedshiftSecretsManagerSettings, context: RedshiftSignInContext, http: AWSHTTPClient = AWSHTTPClient(),
         keyCache: RedshiftAWSKeyCache = .shared, now: @escaping @Sendable () -> Date = { Date() }) throws {
        secretID = settings.secretID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !secretID.isEmpty else {
            throw DatabaseError.configuration(message: "Enter the name or ARN of the secret in AWS Secrets Manager.")
        }
        self.context = context
        self.http = http
        self.keyCache = keyCache
        self.now = now
    }

    func credential(for database: String) async throws -> RedshiftCredential {
        if let kept, now().timeIntervalSince(kept.readAt) < Self.keptFor { return .password(kept.credential) }
        let task: Task<RedshiftPasswordCredential, any Error>
        if let underway = pending {
            task = underway
        } else {
            task = Task { [secretID, context, http, keyCache] in
                try await Self.fetch(secretID: secretID, context: context, http: http, keyCache: keyCache)
            }
            pending = task
        }
        do {
            let credential = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            if pending == task { pending = nil }
            kept = (credential, now())
            return .password(credential)
        } catch {
            if pending == task { pending = nil }
            throw error
        }
    }

    /// Redshift refused the password: the secret is read again next time.
    func credentialRefused() async {
        kept = nil
    }

    /// The secret's user name and password, read with the profile's AWS keys. A secret named by its ARN is read in the
    /// ARN's region, which also serves when the connection names none.
    private static func fetch(secretID: String, context: RedshiftSignInContext, http: AWSHTTPClient,
                              keyCache: RedshiftAWSKeyCache) async throws -> RedshiftPasswordCredential {
        let aws = context.profile.aws ?? RedshiftAWSSettings()
        let client = try await aws.client(in: context, regionHint: RedshiftAWSSettings.secretRegion(secretID), http: http, keyCache: keyCache)
        do {
            let secret = try await client.secret(secretID)
            return RedshiftPasswordCredential(user: secret.username.trimmingCharacters(in: .whitespacesAndNewlines), password: secret.password)
        } catch let error as AWSServiceError where error.isCredentialFailure {
            keyCache.forgetAll()
            throw error
        }
    }
}
