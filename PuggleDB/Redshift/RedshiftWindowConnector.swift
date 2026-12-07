import Foundation
import PuggleDBKit

extension AppModel {
    /// Amazon Redshift's own connector, the one Redshift windows sign in with (asking in `RedshiftSignInPrompts` for the
    /// sign-ins that need the person), also while the live self-test wraps it (`RedshiftWindowConnector`); nil for the
    /// made-up account's.
    var redshiftConnector: RedshiftConnector? {
        let connector = relationalConnector(for: .redshift)
        #if DEBUG
        if let wrapped = connector as? RedshiftWindowConnector { return wrapped.base }
        #endif
        return connector as? RedshiftConnector
    }

    /// Amazon Redshift's connector over the network: Redshift's own, asking in PuggleDB's prompts for the sign-ins that
    /// need the person, with the app's known SSH hosts, and reading AWS profiles from the AWS folder PuggleDB is allowed
    /// to read (`RedshiftConnectionAWSFolder`). In the live self-test, given the local Redshift stand-in's certificate
    /// authority (`DebugLaunchOptions.redshiftTestCA`), its connections trust that authority too
    /// (`RedshiftWindowConnector`).
    static func liveRedshiftConnector() -> any RelationalConnecting {
        let connector = RedshiftConnector(interaction: RedshiftSignInPrompts(), sshHostKeys: KnownHosts.shared,
                                          awsProfileFiles: RedshiftConnectionAWSFolder.shared)
        #if DEBUG
        if let authority = DebugLaunchOptions.redshiftTestCA {
            return RedshiftWindowConnector(base: connector, standInAuthority: authority)
        }
        #endif
        return connector
    }
}

#if DEBUG
/// Debug builds only: Amazon Redshift's connector in the live self-test against a local Redshift stand-in. While the
/// stand-in's endpoint names are mapped (`NetworkHostOverrides`), every connection trusts the stand-in's certificate
/// authority beside the ones it trusts already, so a connection made the way a person makes one (in the editor, or
/// signing in with IAM) reaches the stand-in with `verify-full` as it would reach Amazon Redshift. Windows, tasks and
/// Test Connection all go through it.
nonisolated struct RedshiftWindowConnector: RelationalConnecting {
    let base: RedshiftConnector
    /// The stand-in's certificate authority, from its launch arguments (`-DBRedshiftStandIn`, or `-DBRedshiftCA`).
    let standInAuthority: CACertificate

    func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        try await base.test(trusted(saved), secrets: secrets, progress: progress)
    }

    func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        try await base.connect(trusted(saved), secrets: secrets)
    }

    /// The settings a connection connects with: as saved, with the stand-in's authority beside the connection's own CA
    /// certificate (if it has one) while the stand-in's names are mapped.
    func trusted(_ saved: SavedConnection, whileMapped mapped: Bool = NetworkHostOverrides.isActive) -> SavedConnection {
        guard mapped, var profile = saved.redshift else { return saved }
        if let own = profile.tls.caCertificate {
            guard !own.pem.contains(standInAuthority.pem) else { return saved }
            profile.tls.caCertificate = CACertificate(fileName: own.fileName, pem: own.pem + "\n" + standInAuthority.pem)
        } else {
            profile.tls.caCertificate = standInAuthority
        }
        var copy = saved
        copy.settings = .redshift(profile)
        return copy
    }
}
#endif
