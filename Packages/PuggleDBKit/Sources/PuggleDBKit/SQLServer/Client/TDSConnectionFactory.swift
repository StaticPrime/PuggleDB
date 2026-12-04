import Foundation

/// Reads packets straight from a stream, before a connection’s reader takes over.
///
/// `@unchecked Sendable`: one task at a time uses it, while a connection signs in.
final class TDSDirectPackets: @unchecked Sendable {
    let stream: any TDSByteStream
    private(set) var splitter = TDSPacketSplitter()
    /// The session ID the server’s packets carry.
    private(set) var sessionID: UInt16 = 0

    init(stream: any TDSByteStream) {
        self.stream = stream
    }

    func next() async throws -> TDSPacket {
        while true {
            if let packet = try splitter.next() {
                if packet.sessionID != 0 { sessionID = packet.sessionID }
                return packet
            }
            splitter.append(try await stream.receive())
        }
    }

    /// The payload of one whole message.
    func message() async throws -> [UInt8] {
        var payload: [UInt8] = []
        while true {
            let packet = try await next()
            payload += packet.payload
            if packet.isEndOfMessage { return payload }
        }
    }
}

/// Opens a session’s connections, each within the connect timeout:
///
/// 1. the port: the profile’s, or the SQL Server Browser’s for a named instance (remembered for the run, and asked again
///    when the remembered one no longer works);
/// 2. the stream, to each of the host’s addresses at once with MultiSubnetFailover, with Optional encryption’s second
///    try, PRELOGIN and TLS;
/// 3. the sign-in: LOGIN7 with a SQL login’s password (changing it when asked), NTLM or Kerberos tokens (answering each
///    of the server’s), or Microsoft Entra ID’s access token (asking a server where its accounts sign in, once per run);
/// 4. routing: a server that sends the connection on (Azure’s gateway, read-only routing) gets the same sign-in at the
///    new address, up to ten times;
/// 5. then SQL Server’s interactive SET options.
///
/// A database mirroring partner is tried when the server can’t be reached, and on Azure, transient errors are tried
/// again after 5, 10, 20 and 40 seconds.
struct TDSConnectionFactory: Sendable {
    let profile: SQLServerProfile
    /// The server the profile names.
    let target: TDSTarget
    /// The database mirroring partner the profile names.
    let partner: TDSTarget?
    let plan: TDSTLSPlan
    let streams: TDSStreamOpener
    /// LOGIN7’s fields every connection shares; each fills in its database, version and sign-in.
    let login: TDSLogin.Request
    let method: TDSSignInMethod
    /// Nil means no limit.
    let connectTimeout: Duration?
    let commandTimeout: Duration?
    let readOnlyRefusal: (@Sendable (String) -> String?)?
    let services: TDSConnectServices
    /// Azure SQL’s transient errors are tried again (Azure SQL Database and Managed Instance).
    let retriesTransientErrors: Bool
    private let shared: LockedValue<Shared>

    /// The most times a connection follows routing.
    static let maxRoutes = 10

    private struct Shared: Sendable {
        var nextID = 0
        /// The password the next sign-in changes to, until one has.
        var newPassword: String?
        /// The password sign-ins use since it was changed.
        var changedPassword: String?
        /// The mirroring partner the server named, which replaces the profile’s.
        var serverPartner: TDSTarget?
        /// The partner answered last time, so it’s tried first.
        var prefersPartner = false
    }

    init(profile: SQLServerProfile, target: TDSTarget, partner: TDSTarget? = nil, plan: TDSTLSPlan, streams: TDSStreamOpener, login: TDSLogin.Request,
         method: TDSSignInMethod, connectTimeout: Duration?, commandTimeout: Duration?, readOnlyRefusal: (@Sendable (String) -> String?)?,
         services: TDSConnectServices = TDSConnectServices(), newPassword: String? = nil) {
        self.profile = profile
        self.target = target
        self.partner = partner
        self.plan = plan
        self.streams = streams
        self.login = login
        self.method = method
        self.connectTimeout = connectTimeout
        self.commandTimeout = commandTimeout
        self.readOnlyRefusal = readOnlyRefusal
        self.services = services
        retriesTransientErrors = profile.kind == .azureSQL || SQLServerSettingsInterpreter.isAzureHost(target.host)
        shared = LockedValue(Shared(newPassword: newPassword))
    }

    /// "db.example.com:1433", or "db.example.com\SQLEXPRESS" before the Browser has answered, for steps and errors.
    var place: String { target.description }

    private var isStrict: Bool { profile.encryption == .strict }

    // MARK: Opening

    /// A signed-in connection to `database` (nil: the login’s default), reporting Test Connection’s steps from
    /// `resolving` to `authenticating` when `steps` is given. Throws `DatabaseError` with a sentence, or
    /// `SQLServerPasswordChangeRequired`. `full` hears when the server refused the connection for want of room.
    func open(database: String?, steps: StepReporter? = nil, full: () -> Void = {}) async throws -> TDSClientConnection {
        var retries = 0
        while true {
            do {
                return try await openWithPartner(database: database, steps: steps)
            } catch let refusal as TDSSignInRefusal {
                guard retriesTransientErrors, let transient = refusal.transient, retries < min(transient.maxRetries, services.retryDelays.count) else {
                    if refusal.errors.contains(where: { TDSSignInRefusal.noRoomErrors.contains($0.number) }) { full() }
                    throw refusal.error
                }
                let delay = max(services.retryDelays[retries], transient.minimumDelay)
                retries += 1
                steps?.running(.authenticating, transient.reason + " Trying again in \(delay.wholeSecondsText)…")
                try await Task.sleep(for: delay)
            }
        }
    }

    /// The server, or when it can’t be reached its mirroring partner (the one that answered last time first), each with
    /// half the connect timeout.
    private func openWithPartner(database: String?, steps: StepReporter?) async throws -> TDSClientConnection {
        let (known, prefersPartner) = shared.withLock { ($0.serverPartner ?? partner, $0.prefersPartner) }
        guard let partner = known else { return try await openRouted(target, database: database, budget: connectTimeout, steps: steps) }
        let first = prefersPartner ? partner : target
        let second = prefersPartner ? target : partner
        let half = connectTimeout.map { max($0 / 2, .seconds(1)) }
        do {
            return try await openRouted(first, database: database, budget: half, steps: steps)
        } catch {
            guard Self.triesPartner(after: error) else { throw error }
            steps?.running(.connecting, "\(first) didn’t take the connection, so PuggleDB is trying its mirroring partner \(second)…")
            let connection = try await openRouted(second, database: database, budget: half, steps: steps)
            shared.withLock { $0.prefersPartner = second == partner }
            return connection
        }
    }

    /// Whether a failure on one mirroring partner is worth trying the other for: one that can’t be reached, or that
    /// refused for any reason but the account.
    private static func triesPartner(after error: any Error) -> Bool {
        switch error {
        case let refusal as TDSSignInRefusal: !refusal.isAccountRefusal && !(refusal.error is SQLServerPasswordChangeRequired)
        case let error as DatabaseError: if case .connection = error { true } else { false }
        default: false
        }
    }

    /// A connection to `start`, following routing, within `budget` from when the sign-in can start (Microsoft Entra ID’s
    /// sign-in, which may wait on the person, comes first and doesn’t count).
    private func openRouted(_ start: TDSTarget, database: String?, budget: Duration?, steps: StepReporter?) async throws -> TDSClientConnection {
        var target = start
        var database = database
        var token: String?
        var reportsPort = true
        if case .entra(let entra) = method {
            var info: TDSFedAuth.Info?
            if entra.needsServerInfo {
                info = try await fedAuthInfo(at: target, steps: steps)
                reportsPort = false
            }
            steps?.running(.authenticating, "Signing in\(method.means)…")
            token = try await entra.token(for: info, place: target.description)
        }
        let deadline = budget.map { ContinuousClock.now + $0 }
        for _ in 0...Self.maxRoutes {
            switch try await connect(to: target, database: database, deadline: deadline, entraToken: token, steps: steps, reportsPort: reportsPort) {
            case .connected(let connection):
                return connection
            case .routed(let host, let port, let routedDatabase):
                var host = host
                // A routed name with an instance connects by its port.
                if let slash = host.firstIndex(of: "\\") { host = String(host[..<slash]) }
                let next = TDSTarget(host: host, port: port, instance: nil, routedFrom: target.description)
                steps?.running(.authenticating, "\(target) sent the connection on to \(next); signing in there…")
                target = next
                database = routedDatabase.flatMap { $0.isEmpty ? nil : $0 } ?? database
            }
        }
        throw DatabaseError.connection(message: "\(start) sent the connection on more than \(Self.maxRoutes) times, so PuggleDB stopped following it.")
    }

    /// One connection to one server: its port (reported as Test Connection’s step unless `reportsPort` is false), the
    /// stream, and the sign-in.
    private func connect(to target: TDSTarget, database: String?, deadline: ContinuousClock.Instant?, entraToken: String?,
                         steps: StepReporter?, reportsPort: Bool) async throws -> TDSSignInResult {
        let (port, remembered) = try await port(of: target, steps: reportsPort ? steps : nil)
        var usedPort = port
        let opened: (stream: any TDSByteStream, prelogin: TDSPrelogin.Response?)
        do {
            opened = try await openStream(target, port: port, deadline: deadline, steps: steps)
        } catch where remembered && !(error is CancellationError) {
            // The instance may have moved since the Browser answered: ask again, and try once more if it has.
            guard let instance = target.instance else { throw error }
            TDSInstancePorts.forget(host: target.host, instance: instance)
            let (fresh, _) = try await self.port(of: target, steps: nil)
            guard fresh != port else { throw error }
            usedPort = fresh
            opened = try await openStream(target, port: fresh, deadline: deadline, steps: steps)
        } catch let error as DatabaseError where target.routedFrom != nil {
            throw routedFailure(error, target: target)
        }
        let stream = opened.stream
        let place = HostAddress(host: target.host, port: usedPort).displayString
        steps?.succeeded(.connecting, "Connected to \(place)" + (stream.tlsVersion.map { " with \($0)" } ?? " without encryption")
            + (target.routedFrom.map { ", where \($0) sent the connection" } ?? "") + ".")
        let seconds = connectTimeout?.wholeSecondsText ?? ""
        let remaining = deadline.map { max(ContinuousClock.now.duration(to: $0), .seconds(1)) }
        return try await TDSDeadline.run(remaining, expire: { stream.close() }, onTimeout: {
            DatabaseError.connection(message: "\(place) didn’t finish signing in within \(seconds).")
        }) {
            try await withTaskCancellationHandler {
                try await signIn(on: stream, prelogin: opened.prelogin, target: target, port: usedPort, database: database, entraToken: entraToken,
                                 steps: steps)
            } onCancel: {
                stream.close()
            }
        }
    }

    /// A routed address that can’t be reached, said with what routing needs: Azure’s redirect needs outbound ports 11000
    /// to 11999, and read-only routing needs the secondary replica reachable.
    private func routedFailure(_ error: DatabaseError, target: TDSTarget) -> DatabaseError {
        guard case .connection(let message) = error, let from = target.routedFrom else { return error }
        let reason = message.hasSuffix(".") ? message : message + "."
        if retriesTransientErrors {
            return .connection(message: "\(from) sent the connection on to \(target), which PuggleDB couldn’t reach: \(reason) Azure’s redirect needs outbound TCP ports 11000 to 11999: allow them, or ask an administrator to set the server’s connection policy to Proxy.")
        }
        return .connection(message: "\(from) sent the connection on to \(target) (read-only routing), which PuggleDB couldn’t reach: \(reason)")
    }

    /// The port to connect to, and whether it was remembered from an earlier Browser answer: the target’s, else the SQL
    /// Server Browser’s for its instance, else 1433.
    private func port(of target: TDSTarget, steps: StepReporter?) async throws -> (port: Int, remembered: Bool) {
        if let port = target.port {
            if target.routedFrom == nil { steps?.skipped(.resolving, "Not needed: the connection names its port.") }
            return (port, false)
        }
        guard let instance = target.instance else {
            steps?.skipped(.resolving, "Not needed: the connection uses SQL Server’s default port.")
            return (SQLServerProfile.defaultPort, false)
        }
        if let port = TDSInstancePorts.port(host: target.host, instance: instance) {
            steps?.succeeded(.resolving, "The instance \(instance) listens on port \(port), as the SQL Server Browser said earlier.")
            return (port, true)
        }
        steps?.running(.resolving, "Asking the SQL Server Browser on \(target.host) for the instance \(instance)…")
        let port = try await TDSBrowser.port(of: instance, host: target.host, browserPort: services.browserPort, parallel: profile.multiSubnetFailover,
                                             answerTimeout: services.browserAnswerTimeout)
        TDSInstancePorts.remember(port, host: target.host, instance: instance)
        steps?.succeeded(.resolving, "The instance \(instance) listens on port \(port).")
        return (port, false)
    }

    // MARK: Streams

    /// The stream to `target` at `port`: to each of its addresses at once with MultiSubnetFailover (keeping the first
    /// that opens), else to the host.
    private func openStream(_ target: TDSTarget, port: Int, deadline: ContinuousClock.Instant?,
                            steps: StepReporter?) async throws -> (stream: any TDSByteStream, prelogin: TDSPrelogin.Response?) {
        let place = HostAddress(host: target.host, port: port).displayString
        let timeout = deadline.map { max(ContinuousClock.now.duration(to: $0), .seconds(1)) } ?? connectTimeout
        // The instance goes in PRELOGIN only when the Browser gave the port, so the server can say the port is stale.
        let instance = target.port == nil ? target.instance ?? "" : ""
        var addresses: [String?] = [nil]
        if profile.multiSubnetFailover, target.routedFrom == nil, streams.tunnel == nil, streams.proxy == nil {
            let resolved = try await services.resolve(target.host)
            if resolved.count > 1 { addresses = resolved }
        }
        steps?.running(.connecting, "Connecting to \(place)" + (addresses.count > 1 ? " at its \(addresses.count) addresses at once…" : "…"))
        guard addresses.count > 1 else {
            return try await openStream(host: target.host, address: nil, port: port, instance: instance, timeout: timeout)
        }
        return try await withThrowingTaskGroup(of: (stream: any TDSByteStream, prelogin: TDSPrelogin.Response?).self) { group in
            for address in addresses {
                group.addTask {
                    try await openStream(host: target.host, address: address, port: port, instance: instance, timeout: timeout)
                }
            }
            var firstError: (any Error)?
            while let result = await group.nextResult() {
                switch result {
                case .success(let opened):
                    group.cancelAll()
                    return opened
                case .failure(let error):
                    if firstError == nil || firstError is CancellationError { firstError = error }
                }
            }
            throw firstError ?? CancellationError()
        }
    }

    /// One stream, with Optional encryption’s second try when the server offers TLS for the login alone.
    private func openStream(host: String, address: String?, port: Int, instance: String,
                            timeout: Duration?) async throws -> (stream: any TDSByteStream, prelogin: TDSPrelogin.Response?) {
        let place = HostAddress(host: host, port: port).displayString
        var encryption = TDSPrelogin.request(for: profile.encryption, knownUnforced: TDSEncryptionMemory.isUnforced(place))
        for _ in 0..<3 {
            do {
                let mode: TDSStreamOptions.Mode = isStrict ? .strict(plan: plan) : .prelogin(encryption: encryption, plan: plan, instance: instance)
                return try await streams.open(host: host, address: address, port: port, mode: mode, timeout: timeout)
            } catch let reconnect as TDSReconnect {
                if case .reconnectEncrypted = reconnect.outcome {
                    TDSEncryptionMemory.remember(unforced: place)
                    encryption = .on
                } else {
                    TDSEncryptionMemory.forget(place)
                    encryption = .off
                }
            }
        }
        throw DatabaseError.connection(message: "\(place) kept changing its answer about encryption, so PuggleDB stopped trying.")
    }

    // MARK: Signing in

    /// LOGIN7 and the login response on an open stream, with NTLM’s or Kerberos’s further legs.
    private func signIn(on stream: any TDSByteStream, prelogin: TDSPrelogin.Response?, target: TDSTarget, port: Int, database: String?,
                        entraToken: String?, steps: StepReporter?) async throws -> TDSSignInResult {
        let place = HostAddress(host: target.host, port: port).displayString
        do {
            let packets = TDSDirectPackets(stream: stream)
            let answer = try await strictPrelogin(on: stream, packets: packets, target: target, place: place) ?? prelogin
            steps?.running(.authenticating, "Signing in as \(method.account)\(method.means)…")
            var request = loginRequest(for: stream, target: target, port: port, database: database)
            var context: (any TDSSSPIContext)?
            var newPassword: String?
            switch method {
            case .sqlLogin(let user, let password):
                let (changed, pending) = shared.withLock { ($0.changedPassword, $0.newPassword) }
                request.userName = user
                request.password = changed ?? password
                request.newPassword = pending
                newPassword = pending
            case .ntlm(let credentials):
                let spn = await TDSServicePrincipal.name(host: target.host, port: port, realm: nil, profile: profile, canonicalizer: services.canonicalizer)
                let ntlm = TDSNTLMContext(credentials: credentials, workstation: TDSLogin.hostName.uppercased(), servicePrincipal: spn,
                                          channelBinding: TDSNTLMContext.channelBinding(for: stream, strict: isStrict), place: place)
                request.integratedSecurity = true
                request.sspi = try await ntlm.initialToken()
                context = ntlm
            case .kerberos(let principal):
                let realm = principal.flatMap(Self.realm(of:)) ?? services.kerberos.defaultRealm()
                let spn = await TDSServicePrincipal.name(host: target.host, port: port, realm: realm, profile: profile, canonicalizer: services.canonicalizer)
                let kerberos = try services.kerberos.context(principal: principal, servicePrincipal: spn)
                request.integratedSecurity = true
                request.sspi = try await kerberos.initialToken()
                context = kerberos
            case .entra:
                request.userName = ""
                request.password = ""
                request.features.append(TDSFedAuth.tokenFeature(entraToken ?? "", echo: answer?.fedAuthRequired == true))
            }
            for packet in TDSPackets.split(TDSLogin.message(request), type: .login7, size: TDSPackets.initialSize) {
                try await stream.send(packet)
            }
            let reader = TDSTokenReader(source: { try await packets.next() })
            var response = TDSLogin.Response()
            while true {
                reader.beginMessage()
                while let token = try await reader.nextToken() {
                    response.add(token)
                }
                // A message with an SSPI token and no LOGINACK asks for the next leg.
                guard response.loginAck == nil, response.errors.isEmpty, let token = response.sspi, let context else { break }
                response.sspi = nil
                if let reply = try await context.respond(to: token) {
                    for packet in TDSPackets.split(reply, type: .sspi, size: TDSPackets.initialSize) {
                        try await stream.send(packet)
                    }
                }
            }
            guard let ack = response.loginAck else {
                throw refusal(response.errors, target: target, place: place, database: database, stream: stream, entraToken: entraToken)
            }
            if let routing = response.routing {
                stream.close()
                return .routed(host: routing.host, port: routing.port, database: routing.database)
            }
            guard ack.tdsVersion >= TDSLogin.tds74 || ack.tdsVersion == TDSLogin.tds80 else {
                throw DatabaseError.configuration(message: "\(place) runs a SQL Server older than 2012 (TDS \(ack.tdsVersionText)), which PuggleDB doesn’t support.")
            }
            if case .entra = method, response.features[TDSLogin.Feature.fedAuth.rawValue] == nil {
                throw DatabaseError.connection(message: "\(place) signed in without confirming the Microsoft Entra ID sign-in, so PuggleDB closed the connection.")
            }
            let partner = response.mirroringPartner.flatMap { $0.isEmpty ? nil : TDSTarget(server: $0) }
            let changedTo = newPassword
            let id = shared.withLock { shared -> Int in
                if let newPassword = changedTo {
                    shared.changedPassword = newPassword
                    shared.newPassword = nil
                }
                if let partner, self.partner != nil { shared.serverPartner = partner }
                shared.nextID += 1
                return shared.nextID
            }
            steps?.succeeded(.authenticating, "Signed in as \(method.account)\(method.means)" + (newPassword != nil ? ", with the new password." : "."))
            let startup = TDSClientConnection.Startup(
                id: id, database: response.database ?? database ?? "", processID: Int(packets.sessionID), place: place, tdsVersion: ack.tdsVersionText,
                packetSize: response.packetSize ?? TDSPackets.initialSize, login: response, readOnlyRefusal: readOnlyRefusal, commandTimeout: commandTimeout
            )
            let connection = TDSClientConnection(stream: stream, splitter: packets.splitter, startup: startup)
            do {
                _ = try await connection.runInternal(TDSClientConnection.sessionDefaults)
            } catch {
                await connection.close()
                throw error
            }
            return .connected(connection)
        } catch let error as TDSProtocolError {
            stream.close()
            throw DatabaseError.connection(message: "\(place) answered the sign-in with data PuggleDB couldn’t read (\(error.reason)).")
        } catch let error as DatabaseError {
            stream.close()
            // A connection Azure broke while it signed in is worth another try, like its transient errors.
            if retriesTransientErrors, case .connection(let message) = error, message.hasSuffix("closed the connection.") {
                throw TDSSignInRefusal(errors: [], error: error, transient: .init(reason: "\(place) closed the connection while signing in.",
                                                                                  minimumDelay: .zero, maxRetries: 2))
            }
            throw error
        } catch {
            stream.close()
            throw error
        }
    }

    /// The realm of a Kerberos principal (`alice@EXAMPLE.COM`), if it names one.
    static func realm(of principal: String) -> String? {
        guard let at = principal.lastIndex(of: "@") else { return nil }
        let realm = principal[principal.index(after: at)...]
        return realm.isEmpty ? nil : String(realm)
    }

    /// LOGIN7’s fields for one connection: the shared ones, its database and TDS version, the packet size (at most what
    /// one TLS record holds), and after routing the server it was sent to.
    private func loginRequest(for stream: any TDSByteStream, target: TDSTarget, port: Int, database: String?) -> TDSLogin.Request {
        var request = login
        request.database = database ?? ""
        request.tdsVersion = isStrict ? TDSLogin.tds80 : TDSLogin.tds74
        let requested = min(max(login.packetSize, TDSPackets.minimumSize), TDSPackets.maximumSize)
        request.packetSize = stream.tlsVersion != nil ? min(requested, TDSPackets.maximumSizeWithTLS) : requested
        if target.routedFrom != nil { request.serverName = target.host + "," + String(port) }
        return request
    }

    /// TDS 8.0’s PRELOGIN, inside TLS, and its answer; nil for TDS 7.x, whose PRELOGIN went before TLS.
    private func strictPrelogin(on stream: any TDSByteStream, packets: TDSDirectPackets, target: TDSTarget, place: String) async throws -> TDSPrelogin.Response? {
        guard isStrict else { return nil }
        let instance = target.port == nil ? target.instance ?? "" : ""
        for packet in TDSPackets.split(TDSPrelogin.request(encryption: .notSupported, instance: instance), type: .prelogin, size: TDSPackets.initialSize) {
            try await stream.send(packet)
        }
        let answer = try TDSPrelogin.parse(try await packets.message())
        guard answer.instanceMatches else {
            throw DatabaseError.configuration(message: "The SQL Server listening on \(place) isn’t the named instance in the connection’s settings. Check the port.")
        }
        return answer
    }

    /// The refusal for a login response without LOGINACK: the sentence, and whether it’s worth another try.
    private func refusal(_ errors: [TDSServerMessage], target: TDSTarget, place: String, database: String?, stream: any TDSByteStream,
                         entraToken: String?) -> TDSSignInRefusal {
        if case .entra(let entra) = method, let entraToken, errors.contains(where: { $0.number == 18456 }) {
            entra.refused(entraToken)
        }
        let unbound = stream.tlsVersion != nil && TDSNTLMContext.channelBinding(for: stream, strict: isStrict) == nil
        let error = TDSLoginErrors.describe(errors, method: method, database: database ?? "", place: place, unboundTLS: unbound)
        return TDSSignInRefusal(errors: errors, error: error, transient: TDSSignInRefusal.transient(errors))
    }

    /// Where the server’s Microsoft Entra ID accounts sign in and the resource its tokens are for: remembered for the
    /// run, else asked with a sign-in that stops at FEDAUTHINFO.
    private func fedAuthInfo(at target: TDSTarget, steps: StepReporter?) async throws -> TDSFedAuth.Info {
        let (port, _) = try await port(of: target, steps: steps)
        let place = HostAddress(host: target.host, port: port).displayString
        if let known = TDSFedAuthInfoCache.info(for: place) { return known }
        let deadline = connectTimeout.map { ContinuousClock.now + $0 }
        let (stream, prelogin) = try await openStream(target, port: port, deadline: deadline, steps: steps)
        defer { stream.close() }
        steps?.succeeded(.connecting, "Connected to \(place)" + (stream.tlsVersion.map { " with \($0)" } ?? " without encryption") + ".")
        steps?.running(.authenticating, "Asking \(place) where its Microsoft Entra ID accounts sign in…")
        let seconds = connectTimeout?.wholeSecondsText ?? ""
        let remaining = deadline.map { max(ContinuousClock.now.duration(to: $0), .seconds(1)) }
        do {
            return try await TDSDeadline.run(remaining, expire: { stream.close() }, onTimeout: {
                DatabaseError.connection(message: "\(place) didn’t say where its Microsoft Entra ID accounts sign in within \(seconds).")
            }) {
                let packets = TDSDirectPackets(stream: stream)
                let answer = try await strictPrelogin(on: stream, packets: packets, target: target, place: place) ?? prelogin
                var request = loginRequest(for: stream, target: target, port: port, database: profile.database.isEmpty ? nil : profile.database)
                request.userName = ""
                request.password = ""
                request.features.append(TDSFedAuth.workflowFeature(echo: answer?.fedAuthRequired == true))
                for packet in TDSPackets.split(TDSLogin.message(request), type: .login7, size: TDSPackets.initialSize) {
                    try await stream.send(packet)
                }
                let reader = TDSTokenReader(source: { try await packets.next() })
                reader.beginMessage()
                var response = TDSLogin.Response()
                while let token = try await reader.nextToken() {
                    response.add(token)
                }
                if let body = response.fedAuthInfo {
                    let info = try TDSFedAuth.info(body)
                    TDSFedAuthInfoCache.remember(info, for: place)
                    return info
                }
                if !response.errors.isEmpty {
                    throw TDSLoginErrors.describe(response.errors, method: method, database: profile.database, place: place, unboundTLS: false)
                }
                throw DatabaseError.configuration(message: "\(place) doesn’t take Microsoft Entra ID sign-ins.")
            }
        } catch let error as TDSProtocolError {
            throw DatabaseError.connection(message: "\(place) answered the sign-in with data PuggleDB couldn’t read (\(error.reason)).")
        }
    }
}
