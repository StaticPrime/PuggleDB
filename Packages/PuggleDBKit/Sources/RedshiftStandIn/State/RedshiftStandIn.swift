import Foundation
import PuggleDBKit

/// A local Redshift stand-in, running: a front on 127.0.0.1 for each cluster and workgroup it plays, over the PostgreSQL
/// server its configuration names, around one shared state. Tests start one in their own process to change what it
/// does; `redshift-standin` runs one on its own.
///
/// Connect to a front through `hostMap()` (each endpoint's name to 127.0.0.1 and its port), keeping the endpoint's name
/// for TLS. Sign in as the configuration's users with their passwords, with temporary credentials the state was issued,
/// or with a token from `identityProviders`.
public final class RedshiftStandIn: Sendable {
    public let state: RedshiftStandInState
    /// The test identity providers whose tokens the fronts take (code 14). Share them with the fake AWS endpoint.
    public let identityProviders: RedshiftStandInIdentityProviders
    /// The PEM of the CA that issued the fronts' certificate, for clients to trust; empty without TLS.
    public let caPEM: String
    let fronts: RedshiftStandInFronts

    private init(state: RedshiftStandInState, identityProviders: RedshiftStandInIdentityProviders, caPEM: String, fronts: RedshiftStandInFronts) {
        self.state = state
        self.identityProviders = identityProviders
        self.caPEM = caPEM
        self.fronts = fronts
    }

    public var configuration: RedshiftStandInConfiguration { state.configuration }

    /// Every event as it happens.
    public var events: AsyncStream<RedshiftStandInEvent> { state.events }

    /// Sets up the PostgreSQL server (unless `setsUpServer` is false: a test's scripted server) and opens a front for
    /// each endpoint. Throws a sentence when the identity can't be read, the server can't be set up or a port can't be
    /// opened.
    public static func start(configuration: RedshiftStandInConfiguration, setsUpServer: Bool = true) async throws -> RedshiftStandIn {
        try await start(configuration: configuration, setsUpServer: setsUpServer) { RedshiftStandInSQL().rewrite($0, session: $1) }
    }

    /// The same, with what the fronts do with each client's text in place of the stand-in's SQL: a test's own.
    static func start(configuration: RedshiftStandInConfiguration, setsUpServer: Bool = true,
                      rewrite: @escaping @Sendable (_ text: String, _ session: RedshiftStandInSQLSession) -> RedshiftStandInRewrite) async throws -> RedshiftStandIn {
        var identity: RedshiftStandInIdentity?
        if let file = configuration.identity {
            identity = try RedshiftStandInIdentity.load(pkcs12Path: file.pkcs12Path, password: file.password)
        }
        let state = RedshiftStandInState(configuration: configuration)
        let identityProviders = try RedshiftStandInIdentityProviders(configuration: configuration)
        let backend = RedshiftStandInBackend(server: configuration.backend)
        if setsUpServer {
            do {
                try await backend.setUp(configuration)
            } catch {
                await backend.close()
                let server = "\(configuration.backend.host):\(configuration.backend.port)"
                throw RedshiftStandInSetupError("The stand-in couldn’t set up the PostgreSQL server at \(server): \(error)")
            }
        }
        let fronts = RedshiftStandInFronts(state: state, backend: backend, identityProviders: identityProviders,
                                           tls: identity.map { RedshiftStandInStartFramer.serverTLS(identity: $0.identity) }, rewrite: rewrite)
        do {
            try await fronts.start()
        } catch {
            await fronts.stop()
            throw RedshiftStandInSetupError("The stand-in couldn’t open its fronts on 127.0.0.1: \(error)")
        }
        return RedshiftStandIn(state: state, identityProviders: identityProviders, caPEM: identity?.caPEM ?? "", fronts: fronts)
    }

    /// Stops listening, ends every session and closes the stand-in's connections to the PostgreSQL server; `events`
    /// ends too.
    public func stop() async {
        await fronts.stop()
        await state.finishEvents()
    }

    /// The local port of the front for the endpoint named `host`.
    public func port(of host: String) -> Int? {
        fronts.port(of: host)
    }

    /// Every endpoint with its front's port and its status now.
    public func listeningEndpoints() async -> [RedshiftStandInListeningEndpoint] {
        let controlPlane = await state.controlPlane
        let date = Date()
        return configuration.endpoints.map { endpoint in
            let status: String
            switch endpoint.deployment {
            case .provisioned: status = controlPlane.cluster(endpoint.target)?.status(at: date) ?? "available"
            case .serverless: status = controlPlane.workgroup(endpoint.target)?.status(at: date) ?? "AVAILABLE"
            }
            return RedshiftStandInListeningEndpoint(host: endpoint.host, port: port(of: endpoint.host) ?? 0, target: endpoint.target,
                                                    deployment: endpoint.deployment, status: status)
        }
    }

    /// Where each endpoint's connections go: 127.0.0.1 and its front's port. With `pausedConnect` `.unmapped`, endpoints
    /// that take no connections now are left out, so their names can't be looked up.
    public func hostMap() async -> [String: (host: String, port: Int)] {
        var map: [String: (host: String, port: Int)] = [:]
        for endpoint in configuration.endpoints {
            guard let port = port(of: endpoint.host) else { continue }
            if configuration.pausedConnect == .unmapped, case .closed = await state.admission(to: endpoint) { continue }
            map[endpoint.host] = ("127.0.0.1", port)
        }
        return map
    }

    /// Ends every session on every endpoint, as a reboot does, telling each client `reason`.
    public func endAllSessions(reason: String = "terminating connection due to administrator command") async {
        await state.endAllSessions(reason: reason)
    }

    /// What the stand-in is, for other processes: its endpoints, its fake AWS endpoint and identity providers when they
    /// run (`aws`), the CA, the test keys and users.
    public func summary(aws: RedshiftStandInAWSEndpoints? = nil) async -> RedshiftStandInSummary {
        let configuration = configuration
        let endpoints = await listeningEndpoints()
        var addresses: [String: String] = [:]
        for (name, target) in await hostMap() {
            addresses[name] = "\(target.host):\(target.port)"
        }
        let users = configuration.users.map {
            RedshiftStandInSummary.User(name: $0.name, password: $0.password, passwordForm: $0.passwordForm.rawValue, isSuperuser: $0.isSuperuser)
        }
        return RedshiftStandInSummary(endpoints: endpoints, hostMap: addresses, awsURL: aws?.awsURL, identityProviderURL: aws?.identityProviderURL, aws: aws, caPEM: caPEM,
                                      region: configuration.region, account: configuration.account, accessKeyID: configuration.accessKeyID,
                                      secretAccessKey: configuration.secretAccessKey, database: RedshiftStandInBackend.defaultDatabase,
                                      build: configuration.build, users: users, identityProviders: configuration.identityProviders)
    }
}
