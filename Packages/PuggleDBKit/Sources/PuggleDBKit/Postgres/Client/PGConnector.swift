import Foundation
import os

/// Picks the server a session works with from the profile's hosts, in order, as `target_session_attrs` asks, and
/// opens the session's later connections there. When that server can't be reached any more, the choice is made again.
final class PGHostSelector: Sendable {
    let factory: PGConnectionFactory
    let hosts: [PostgresHost]
    let target: PostgresTargetSession
    private let chosen = OSAllocatedUnfairLock<PostgresHost?>(initialState: nil)

    init(factory: PGConnectionFactory, hosts: [PostgresHost], target: PostgresTargetSession) {
        self.factory = factory
        self.hosts = hosts
        self.target = target
    }

    struct Selection {
        var connection: PGClientConnection
        var host: PostgresHost
    }

    /// A connection to `database` on the chosen server. `hasOpen` says whether the session has others open on it: then a
    /// server with no room for one more refuses just this one, and `full` hears so before it’s thrown.
    func open(database: String, hasOpen: (PostgresHost) async -> Bool, full: () -> Void = {}) async throws -> PGClientConnection {
        if let host = chosen.withLock({ $0 }) {
            var isFull = false
            do {
                return try await factory.open(host, database: database, refused: { isFull = PGSignInErrors.isFull($0) })
            } catch let error as DatabaseError where error.isConnectionFailure && hosts.count > 1 {
                // There, with no room for one more: what's open stays with it, so the session does.
                if isFull, await hasOpen(host) {
                    full()
                    throw error
                }
                // Gone: maybe a failover. Choose again.
            } catch let error as DatabaseError where isFull {
                full()
                throw error
            }
        }
        return try await select(database: database, steps: nil).connection
    }

    /// Tries the hosts in order until one connects, signs in and fits the target. Network failures and servers that
    /// aren't taking connections move on to the next host; a refused sign-in stops, as with PostgreSQL's own client.
    func select(database: String, steps: StepReporter?) async throws -> Selection {
        var notes: [String] = []
        let user = factory.user
        let passes: [PostgresTargetSession] = target == .preferStandby ? [.standby, .any] : [target]
        for pass in passes {
            for host in hosts {
                steps?.running(.connecting, "Connecting to \(host.displayString)…")
                let soFar = notes
                let openSteps = steps.map { steps in
                    PGOpenSteps(
                        connected: { place, tlsVersion in
                            let detail = "Connected to \(place)" + (tlsVersion.map { " with \($0)" } ?? "") + "."
                            steps.succeeded(.connecting, ([detail] + soFar).joined(separator: " "))
                        },
                        signingIn: { steps.running(.authenticating, "Signing in as \(user)…") },
                        signedIn: { method in steps.succeeded(.authenticating, Self.signedInDetail(user: user, method: method, profile: self.factory.profile)) }
                    )
                }
                let connection: PGClientConnection
                do {
                    connection = try await factory.open(host, database: database, steps: openSteps)
                } catch let error as DatabaseError where error.isConnectionFailure && hosts.count > 1 {
                    notes.append(error.errorDescription ?? "Couldn’t reach \(host.displayString).")
                    continue
                }
                if let mismatch = try await mismatch(connection, pass) {
                    await connection.close()
                    notes.append("\(host.displayString) \(mismatch).")
                    continue
                }
                chosen.withLock { $0 = host }
                return Selection(connection: connection, host: host)
            }
        }
        steps?.running(.connecting, "Connecting to \(hosts.map(\.displayString).formatted(.list(type: .and)))…")
        throw DatabaseError.connection(message: ([Self.noServer(target)] + notes).joined(separator: " "))
    }

    private static func noServer(_ target: PostgresTargetSession) -> String {
        switch target {
        case .any, .preferStandby: "None of the servers took the connection."
        case .readWrite: "No server takes read-write sessions."
        case .readOnly: "No server is read-only."
        case .primary: "No server is a primary."
        case .standby: "No server is a standby."
        }
    }

    /// Why `connection`'s server doesn't fit `target` ("is read-only"), or nil when it does.
    private func mismatch(_ connection: PGClientConnection, _ target: PostgresTargetSession) async throws -> String? {
        switch target {
        case .any, .preferStandby: return nil
        case .readWrite: return try await isReadOnly(connection) ? "is read-only" : nil
        case .readOnly: return try await isReadOnly(connection) ? nil : "takes writes"
        case .primary: return try await isStandby(connection) ? "is a standby" : nil
        case .standby: return try await isStandby(connection) ? nil : "isn’t a standby"
        }
    }

    /// PostgreSQL 14 and later report `in_hot_standby` and `default_transaction_read_only`; older servers are asked. A
    /// read-only profile makes every transaction read-only itself, so for it only a standby counts as read-only.
    private func isReadOnly(_ connection: PGClientConnection) async throws -> Bool {
        let parameters = await connection.parameters
        if factory.profile.isReadOnly { return try await isStandby(connection) }
        if let standby = parameters["in_hot_standby"], let readOnly = parameters["default_transaction_read_only"] {
            return standby == "on" || readOnly == "on"
        }
        return try await connection.query("SHOW transaction_read_only").rows.first?.first == "on"
    }

    private func isStandby(_ connection: PGClientConnection) async throws -> Bool {
        if let standby = await connection.parameters["in_hot_standby"] { return standby == "on" }
        return try await connection.query("SELECT pg_catalog.pg_is_in_recovery()").rows.first?.first == "t"
    }

    /// "Signed in as alice with SCRAM-SHA-256."
    static func signedInDetail(user: String, method: PGSignInMethod, profile: PostgresProfile) -> String {
        switch method {
        case .none:
            "Signed in as \(user): the server asked for no password."
        case .clientCertificate:
            "Signed in as \(user) with the client certificate."
        default:
            "Signed in as \(user) with \(method.phrase)."
        }
    }
}

extension PostgresClientConnector {
    /// Opens the tunnel, picks and signs in to a server, and reads its version: Test Connection's steps up to the
    /// database list.
    func establish(_ request: PostgresConnectionRequest, steps: StepReporter) async throws -> PGClientSession {
        let profile = request.profile
        var tunnel: SSHTunnel?
        do {
            if profile.usesSSH, let ssh = profile.ssh {
                tunnel = try await openTunnel(ssh, request: request, steps: steps)
            } else if profile.transport == .ssh {
                steps.running(.tunneling, "Opening the SSH tunnel…")
                throw DatabaseError.configuration(message: "Enter the SSH server to connect through, or turn the SSH tunnel off.")
            } else {
                steps.skipped(.tunneling, "Not needed: the connection doesn’t use an SSH tunnel.")
            }
            steps.skipped(.resolving, "Not needed: the connection lists its hosts.")
            let factory: PGConnectionFactory
            do {
                factory = try makeFactory(request, tunnel: tunnel)
            } catch {
                // Settings that can't work fail the connecting step, before anything is sent.
                steps.running(.connecting, "Connecting to \(profile.hosts.first?.displayString ?? "the server")…")
                throw error
            }
            let selector = PGHostSelector(factory: factory, hosts: profile.hosts, target: profile.targetSession)
            let selection = try await selector.select(database: profile.initialDatabase, steps: steps)
            steps.skipped(.discovering, "Not needed: a PostgreSQL connection works with one server.")
            steps.running(.serverVersion, "Asking for the server’s version…")
            let version: PGServerVersion
            do {
                version = try await selection.connection.serverVersion()
            } catch {
                await selection.connection.close()
                throw error
            }
            steps.succeeded(.serverVersion, "PostgreSQL \(version.short).")
            let session = PGClientSession(
                profile: profile, serverVersion: version, first: selection.connection, host: selection.host, factory: factory,
                selector: selector, tunnel: tunnel, poolSize: poolSize, idleLimit: idleLimit, sweepInterval: sweepInterval
            )
            await session.adopt(selection.connection)
            return session
        } catch {
            await tunnel?.close()
            let mapped: any Error = Task.isCancelled ? CancellationError() : error
            steps.failCurrent(mapped)
            throw mapped
        }
    }

    /// Test Connection's first step: the SSH server, its host key and the sign-in, through the proxy when there is one.
    private func openTunnel(_ ssh: SSHSettings, request: PostgresConnectionRequest, steps: StepReporter) async throws -> SSHTunnel {
        let profile = request.profile
        steps.running(.tunneling, "Connecting to \(HostAddress(host: ssh.host, port: ssh.port).displayString)…")
        let proxy = try profile.proxy.map { settings throws(DatabaseError) in try ProxyOptions(settings: settings, secrets: request.secrets) }
        let tunnel = try await SSHTunnel.open(
            ssh, secrets: request.secrets, proxy: proxy, hostKeys: sshHostKeys, connectTimeout: Self.connectTimeout(profile), appVersion: appVersion,
            algorithms: sshAlgorithms, openStream: sshStreamOpener
        )
        steps.succeeded(.tunneling, "Signed in to \(tunnel.host) as \(tunnel.username), host key \(tunnel.hostKey.fingerprint).")
        return tunnel
    }

    /// Seconds per server: 15 by default, none for 0 (as PostgreSQL's own client), at least 2.
    static func connectTimeout(_ profile: PostgresProfile) -> Duration? {
        guard let seconds = profile.connectTimeoutSeconds else { return .seconds(15) }
        return seconds <= 0 ? nil : .seconds(max(seconds, 2))
    }

    /// Everything a session's connections are opened with, checked before anything is sent.
    func makeFactory(_ request: PostgresConnectionRequest, tunnel: SSHTunnel?) throws -> PGConnectionFactory {
        let profile = request.profile
        let secrets = request.secrets
        guard !profile.hosts.isEmpty else { throw DatabaseError.configuration(message: "Add at least one host.") }
        let tls = try PGTLSPlan(profile: profile, secrets: secrets)
        let proxy = profile.usesSSH ? nil : try profile.proxy.map { settings throws(DatabaseError) in try ProxyOptions(settings: settings, secrets: secrets) }
        let user = profile.username.isEmpty ? NSUserName() : profile.username
        let channelBinding = profile.extraParameters["channel_binding"] ?? "prefer"
        guard ["disable", "prefer", "require"].contains(channelBinding) else {
            throw DatabaseError.configuration(message: "“\(channelBinding)” isn’t a valid value for channel_binding. Use disable, prefer or require.")
        }
        let base = PGSignInExchange.Credentials(
            method: profile.auth, user: user, password: secrets.password, channelBinding: channelBinding, saltedPasswords: SaltedPasswordCache()
        )
        let credentials: @Sendable (PostgresHost) async throws -> PGSignInExchange.Credentials
        switch profile.auth {
        case .password, .none, .clientCertificate:
            credentials = { _ in base }
        case .kerberos:
            let client = signInServices.kerberos
            let service = profile.kerberosServiceName.flatMap { $0.isEmpty ? nil : $0 } ?? "postgres"
            // A user name that's a principal (alice@EXAMPLE.COM) picks that ticket; otherwise the Mac's default one.
            let principal = user.contains("@") ? user : ""
            credentials = { host in
                var credentials = base
                credentials.kerberos = (client, principal, KerberosServicePrincipal(service: service, host: host.host, realm: nil))
                return credentials
            }
        case .awsIAM:
            guard profile.sslMode != .disable, profile.sslMode != .allow else {
                throw DatabaseError.configuration(
                    message: "AWS IAM sign-in sends a token that works like a password, so it needs TLS. Choose the SSL mode require, verify-ca or verify-full."
                )
            }
            let aws = try awsCredentials(profile: profile, secrets: secrets)
            let regionSetting = profile.awsRegion.flatMap { $0.isEmpty ? nil : $0 }
            for host in profile.hosts where regionSetting == nil && PGRDSAuthToken.region(forHost: host.host) == nil {
                throw DatabaseError.configuration(message: "Enter the AWS region for \(host.host): its name doesn’t say which region it’s in.")
            }
            let now = now
            credentials = { host in
                var credentials = base
                let region = regionSetting ?? PGRDSAuthToken.region(forHost: host.host) ?? "us-east-1"
                credentials.password = PGRDSAuthToken.make(host: host.host, port: host.port, user: user, region: region, credentials: aws, date: now())
                return credentials
            }
        }
        return PGConnectionFactory(
            profile: profile, tls: tls, streams: PGStreamOpener(proxy: proxy, tunnel: tunnel), user: user,
            applicationName: profile.applicationName.flatMap { $0.isEmpty ? nil : $0 } ?? "PuggleDB \(appVersion)",
            startupOptions: PGStartupOptions.startupValue(
                searchPath: profile.searchPath, statementTimeoutSeconds: profile.statementTimeoutSeconds, extra: profile.extraParameters["options"],
                readOnly: profile.isReadOnly
            ),
            credentials: credentials, connectTimeout: Self.connectTimeout(profile), typeNames: PGTypeNames()
        )
    }

    /// The profile's access key with the secret in the password, else the environment's.
    private func awsCredentials(profile: PostgresProfile, secrets: ConnectionSecrets) throws -> AWSCredentials {
        let id = profile.awsAccessKeyID?.trimmingCharacters(in: .whitespaces) ?? ""
        let secret = secrets.password ?? ""
        let token = secrets.awsSessionToken.flatMap { $0.isEmpty ? nil : $0 }
        if !id.isEmpty {
            guard !secret.isEmpty else {
                throw DatabaseError.configuration(message: "Enter the secret access key that goes with the access key ID \(String(id.prefix(4)))….")
            }
            return AWSCredentials(accessKeyID: id, secretAccessKey: secret, sessionToken: token)
        }
        guard let environment = AWSCredentials.environment(signInServices.environment()) else {
            throw DatabaseError.configuration(message: "Enter the AWS access key ID and secret access key, or start PuggleDB where AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY are set.")
        }
        return environment
    }
}
