import Foundation
import PuggleDBKit

extension RedshiftWindowController {
    /// A client for AWS calls about a connection's cluster or workgroup (its status, pausing and resizing it, its
    /// snapshots, a workgroup's capacity and settings), signed with the keys the connection's AWS settings name, in its
    /// region; nil when the connection has no AWS settings (`RedshiftProfile.aws`).
    ///
    /// The keys are found as a sign-in finds them (an access key with its secret from the keychain, the environment's,
    /// or a named AWS profile read from the AWS folder), with the AWS settings and secrets as saved now, so keys entered
    /// in Edit Connection are used without connecting again. They're used for the cluster or workgroup the connection
    /// reached, even when the settings saved since name another.
    ///
    /// The client is kept with the connection while it's open, so tools don't find its keys again, and asks that come
    /// while they're being found wait for the same answer. They're found again once the connection's settings are
    /// saved, five minutes after temporary keys were found (those are kept in memory until shortly before they expire,
    /// so finding them again is quick), and after `forgetRedshiftAWSClient(for:)`.
    ///
    /// Throws `DatabaseError.configuration` with a sentence saying what's missing (a key, the region, access to the AWS
    /// folder), or `AWSServiceError` when AWS STS or IAM Identity Center refuses a named profile's sign-in.
    func redshiftAWSClient(for connection: RelationalOpenConnection) async throws -> RedshiftAWSClient? {
        try await RedshiftAWSClientKeeper.of(connection).client(for: connection, app: workspace.app)
    }

    /// Lets go of the client kept for a connection, so the next `redshiftAWSClient(for:)` finds its keys again: call it
    /// when AWS refused them (`AWSServiceError.isCredentialFailure`), since temporary keys may have been revoked.
    func forgetRedshiftAWSClient(for connection: RelationalOpenConnection) {
        RedshiftAWSClientKeeper.of(connection).forget()
    }
}

/// The AWS client a Redshift connection's tools share (`RedshiftWindowController.redshiftAWSClient(for:)`), kept with the
/// connection while it's open (`RelationalOpenConnection.areaState`) and let go of when it disconnects.
final class RedshiftAWSClientKeeper: RelationalAreaState {
    /// How long a client with temporary keys is kept before its keys are found again.
    static let temporaryKeysLimit: Duration = .seconds(300)

    /// A client being made, or made, from the settings of one of the library's saves (`LibraryModel.revisions`).
    private struct Kept {
        var serial: Int
        var revision: Int
        var task: Task<RedshiftAWSClient?, any Error>
        /// When its keys are found again: five minutes after temporary keys were found. Nil while they're being found,
        /// and for keys that don't expire.
        var renewal: ContinuousClock.Instant?
    }

    private var kept: Kept?
    private var serial = 0
    /// How many times keys were found for the connection.
    private(set) var finds = 0

    /// The keeper kept with a connection.
    static func of(_ connection: RelationalOpenConnection) -> RedshiftAWSClientKeeper {
        connection.areaState("cluster.awsClient") { RedshiftAWSClientKeeper() }
    }

    func client(for connection: RelationalOpenConnection, app: AppModel?) async throws -> RedshiftAWSClient? {
        let revision = app?.library.revisions[connection.id] ?? 0
        let current: Kept
        if let kept, kept.revision == revision, kept.renewal.map({ ContinuousClock.now < $0 }) ?? true {
            current = kept
        } else {
            serial += 1
            finds += 1
            current = Kept(serial: serial, revision: revision, task: Task { try await Self.find(for: connection, app: app) })
            kept = current
        }
        do {
            let client = try await current.task.value
            if kept?.serial == current.serial, kept?.renewal == nil, client?.credentials.sessionToken != nil {
                kept?.renewal = .now + Self.temporaryKeysLimit
            }
            return client
        } catch {
            if kept?.serial == current.serial { kept = nil }
            throw error
        }
    }

    /// Lets go of the client, so the next ask finds the keys again. An ask already waiting still gets its answer.
    func forget() {
        kept = nil
    }

    func close() {
        kept?.task.cancel()
        kept = nil
    }

    /// Makes the client with the settings and secrets as saved now (a save under way waited for, so a key ID never goes
    /// with another's secret), the way the connector makes its sign-ins' context; nil without AWS settings.
    private static func find(for connection: RelationalOpenConnection, app: AppModel?) async throws -> RedshiftAWSClient? {
        guard var profile = connection.redshiftProfile else { return nil }
        var secrets = ConnectionSecrets()
        if let library = app?.library {
            let now = try await library.settingsAndSecrets(for: connection.id)
            secrets = now.secrets
            if let saved = now.saved?.redshift { profile = Self.profile(connected: profile, savedNow: saved) }
        }
        guard let aws = profile.aws else { return nil }
        let connector = app?.redshiftConnector
        let context = RedshiftSignInContext(profile: profile, secrets: secrets, interaction: connector?.interaction,
                                            awsProfileFiles: connector?.awsProfileFiles)
        return try await aws.client(in: context)
    }

    /// The settings keys are found with: those saved now while they still name the cluster or workgroup the connection
    /// reached, in its region; otherwise the ones it connected with, taking the AWS settings saved now.
    static func profile(connected: RedshiftProfile, savedNow: RedshiftProfile) -> RedshiftProfile {
        let sameRegion = connected.effectiveRegion.isEmpty || connected.effectiveRegion == savedNow.effectiveRegion
        if savedNow.awsTarget == connected.awsTarget, sameRegion { return savedNow }
        var profile = connected
        profile.aws = savedNow.aws
        return profile
    }
}
