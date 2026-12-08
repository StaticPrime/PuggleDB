import Foundation

/// Hands out a DynamoDB connection's keys when their source fetches them (a role, an AWS profile, single sign-on), as
/// `DynamoDBSignInFlow` gets them:
/// - Keys with more than five minutes to go are used as they are. They're kept for the connection in this run
///   (`DynamoDBSignInMemory`), so its window, consoles and Test Connection share them.
/// - Within five minutes of their end they're fetched again without asking the person; if that fails, or needs the
///   person (an MFA code, a sign-in in the browser), the old ones serve until their last minute.
/// - In their last minute, or once AWS refused them (`refused()`), the next request fetches new ones, asking the
///   person when the source needs them. Only one fetch of a connection runs at a time; the requests that waited for it
///   take what it got, or fail as it did.
struct DynamoDBCredentialsProvider: AWSCredentialsProviding {
    let flow: DynamoDBSignInFlow

    /// How long before kept keys end they stop being used: a minute.
    static let lastMinute: TimeInterval = 60

    /// After a quiet refresh fails, how long the old keys serve before another is tried: half a minute.
    static let quietRetryInterval: TimeInterval = 30

    func credentials() async throws -> AWSCredentials {
        try await current().credentials
    }

    /// The keys to sign with, fetched again as the type describes.
    func current() async throws -> AWSTemporaryCredentials {
        let memory = flow.memory
        let now = flow.now
        if let kept = memory.keys, kept.isFresh(at: now()) { return kept }
        let flow = flow
        return try await memory.takingTurn {
            let kept = memory.keys
            if let kept, kept.isFresh(at: now()) { return kept }
            if let kept, kept.isFresh(at: now(), margin: Self.lastMinute) {
                if let failed = memory.quietRefreshFailedAt, now().timeIntervalSince(failed) < Self.quietRetryInterval { return kept }
                do {
                    let fetched = try await flow.signIn(asksPerson: false)
                    memory.setKeys(fetched)
                    return fetched
                } catch {
                    if error is CancellationError || Task.isCancelled { throw error }
                    memory.setQuietRefreshFailed(at: now())
                    return kept
                }
            }
            let fetched = try await flow.signIn(asksPerson: true)
            memory.setKeys(fetched)
            return fetched
        }
    }

    /// AWS refused the keys: they're forgotten, with the source's keys under them and the AWS profiles' kept role keys,
    /// so the next request fetches them again.
    func refused() async {
        flow.memory.forgetKeys()
        flow.keyCache.forgetAll()
    }

    /// The account the keys belong to: the connection's own account ID, else the one their source said (a role's ARN,
    /// IAM Identity Center's account, the AWS profile's `aws_account_id`); nil before they're fetched, and for keys
    /// whose source doesn't say.
    func accountID() async -> String? {
        let own = flow.profile.effectiveAccountID
        if !own.isEmpty { return own }
        return flow.memory.keys?.account
    }
}
