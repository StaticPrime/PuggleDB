import Foundation
import Observation
import PuggleDBKit

/// The app's connector for Amazon Aurora MySQL and MySQL connections (`AppModel.relationalConnectors[.mySQL]`):
/// PuggleDB's MySQL client, with what each connection is doing as it connects reported to `MySQLConnectActivity`, so
/// the windows can say so (the explorer's “Waking the database up (20 seconds so far)…”, the toolbar's Aurora badge), and
/// a new password asked for when a window's connection meets an account whose password has expired
/// (`MySQLExpiredPassword`). Windows, tasks and Test Connection all go through it.
nonisolated struct MySQLWindowConnector: RelationalConnecting {
    let base: MySQLConnector
    #if DEBUG
    /// Debug builds only: the Aurora stand-in's certificate authority, from its launch arguments. While the stand-in's
    /// host names are mapped (`NetworkHostOverrides`), a connection that trusts Amazon RDS's authorities, as an Aurora
    /// connection does unless told otherwise, trusts it beside them, so a connection made the way a person makes one
    /// for Aurora reaches the stand-in as it would reach Aurora.
    var standInAuthority: CACertificate?
    #endif

    func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        try await base.test(trusted(saved), secrets: secrets, progress: progress)
    }

    func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        try await MySQLExpiredPassword.connecting(saved, secrets: secrets, changer: self) { secrets in
            try await attempt(saved, secrets: secrets)
        }
    }

    /// One attempt at connecting, with what it's doing reported to `MySQLConnectActivity`.
    private func attempt(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        let saved = trusted(saved)
        guard let profile = saved.mySQL else { return try await base.connect(saved, secrets: secrets) }
        let id = saved.id
        let attempt = UUID()
        await MySQLConnectActivity.begin(id, attempt: attempt)
        do {
            let session = try await base.connect(profile, secrets: secrets) { step in
                Task { @MainActor in MySQLConnectActivity.shared.report(step, for: id, attempt: attempt) }
            }
            await MySQLConnectActivity.finish(id, attempt: attempt)
            return session
        } catch {
            await MySQLConnectActivity.finish(id, attempt: attempt)
            throw error
        }
    }

    /// The settings a connection connects with: as saved, except in a debug build talking to the Aurora stand-in, where
    /// Amazon RDS's authorities have the stand-in's beside them (`standInAuthority`).
    func trusted(_ saved: SavedConnection) -> SavedConnection {
        #if DEBUG
        guard let authority = standInAuthority, NetworkHostOverrides.isActive, var profile = saved.mySQL,
              profile.certificateAuthorities == .amazonRDS else { return saved }
        let roots = AmazonRDSCertificates.bundle
        profile.certificateAuthorities = .custom(CACertificate(fileName: roots.fileName, pem: roots.pem + authority.pem))
        var copy = saved
        copy.settings = .mySQL(profile)
        return copy
        #else
        return saved
        #endif
    }
}

/// What Amazon Aurora MySQL and MySQL connections are doing while they connect, by connection: the latest step their
/// connector reported (`MySQLConnectProgress`), gone once each is connected or has failed. A serverless Aurora instance
/// that was paused takes 15 to 45 seconds to wake up, and the windows say so rather than sitting on “Connecting…”.
@MainActor
@Observable
final class MySQLConnectActivity {
    static let shared = MySQLConnectActivity()

    /// Each connecting connection's latest step, by its ID.
    private(set) var progress: [ConnectionProfile.ID: MySQLConnectProgress] = [:]
    /// The attempt each connection's steps belong to, so a step that arrives after its attempt finished is dropped.
    @ObservationIgnored private var attempts: [ConnectionProfile.ID: UUID] = [:]

    /// A connection starts connecting (again): what an earlier attempt reported is forgotten.
    static func begin(_ id: ConnectionProfile.ID, attempt: UUID) {
        shared.attempts[id] = attempt
        shared.progress[id] = nil
    }

    /// A connection's attempt is over, connected or not.
    static func finish(_ id: ConnectionProfile.ID, attempt: UUID) {
        guard shared.attempts[id] == attempt else { return }
        shared.attempts[id] = nil
        shared.progress[id] = nil
    }

    /// A step of a connection's attempt, unless a newer attempt has started or it has finished.
    func report(_ step: MySQLConnectProgress, for id: ConnectionProfile.ID, attempt: UUID) {
        guard attempts[id] == attempt else { return }
        progress[id] = step
    }

    /// Whether a connection is waiting for a paused serverless instance to wake up.
    func isWakingUp(_ id: ConnectionProfile.ID) -> Bool {
        if case .waitingForServer? = progress[id] { true } else { false }
    }
}
