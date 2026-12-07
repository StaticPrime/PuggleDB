import Foundation
import Network
import os
import PuggleDBKit

/// One of the stand-in’s endpoints: its name, its cluster and which endpoint of the cluster it is.
struct StandInEndpoint: Hashable, Sendable {
    var name: String
    var clusterIndex: Int
    var role: StandInEndpointRole
}

/// What a session needs from the stand-in around it.
struct StandInSessionContext: Sendable {
    var endpoint: StandInEndpoint
    var cluster: AuroraStandInConfiguration.Cluster
    var backend: AuroraStandInConfiguration.Backend
    /// The instance the connection was handed to, and whether it was the writer then.
    var instance: String
    var isWriter: Bool
    /// The cluster’s schema in the backend.
    var schema: String
    var region: String
    var credentials: AWSCredentials
    var serverTLS: StandInServerTLSContext
    /// Makes sure the cluster’s schema exists in the backend.
    var ensureSchema: @Sendable () async throws -> Void
    /// Says whether a user’s password is in the caching_sha2 cache, and puts it there.
    var isCached: @Sendable (String) -> Bool
    var cache: @Sendable (String) -> Void
    var emit: @Sendable (AuroraStandInEvent) -> Void
}

/// One client connection to one of the stand-in’s endpoints, from greeting to goodbye. The stand-in connects to the
/// cluster’s MySQL server first, greets the client with that server’s version, capabilities and connection ID but a
/// scramble of its own, starts TLS when asked (and requires it for the 8.4 line and for IAM users), signs the client in
/// as Aurora would, signs in to the server, and then passes packets both ways, rewriting what the client sends so the
/// server answers as the Aurora instance.
///
/// - IAM users are asked for a token with `mysql_clear_password`, which is checked like Aurora’s, and passed on as the
///   backend’s IAM account.
/// - The master user’s password is checked by the stand-in (`mysql_native_password` on version 3; on the 8.4 line
///   `caching_sha2_password`, with the full sign-in the first time and the fast one afterwards), and passed on as the
///   backend’s admin account.
/// - Anyone else signs in to the server as themselves: the stand-in asks for a proof against the server’s scramble and
///   passes the exchange through.
final class StandInFrontSession: Sendable {
    let id: Int
    let context: StandInSessionContext
    private let client: NWConnection
    private let backendConnection = OSAllocatedUnfairLock<NWConnection?>(initialState: nil)
    private let queue = DispatchQueue(label: "AuroraStandIn.session")

    init(id: Int, client: NWConnection, context: StandInSessionContext) {
        self.id = id
        self.client = client
        self.context = context
    }

    /// Ends the connection on both sides at once.
    func close() {
        client.forceCancel()
        backendConnection.withLock { $0 }?.forceCancel()
    }

    private var endpointName: String { context.endpoint.name }

    /// Serves the connection until either side ends it.
    func run() async {
        defer { close() }
        let backend: StandInMySQLClient
        do {
            try await context.ensureSchema()
            backend = try await StandInMySQLClient.open(host: context.backend.host, port: context.backend.port, tls: StandInFraming.Verification.none,
                                                        timeout: 10)
            backendConnection.withLock { $0 = backend.channel.connection }
        } catch {
            let message = "The Aurora stand-in couldn’t reach its MySQL server at \(context.backend.host):\(context.backend.port): \(error)"
            context.emit(.refused(endpoint: endpointName, reason: message))
            await refuseBeforeGreeting(StandInServerError(code: 1105, sqlState: "HY000", message: message))
            return
        }
        do {
            try await serve(backend)
        } catch {
            // The connection ended, or broke; both sides close.
        }
    }

    /// Sends an error instead of a greeting, as a server that can’t take the connection does.
    private func refuseBeforeGreeting(_ error: StandInServerError) async {
        context.serverTLS.register(StandInPacket(sequence: 0, payload: error.payload).bytes, for: client.endpoint)
        try? await StandInNetwork.start(client, queue: queue, timeout: 2)
        context.serverTLS.forget(client.endpoint)
    }

    private func serve(_ backend: StandInMySQLClient) async throws {
        let scramble = StandInScramble.random()
        var capabilities = backend.greeting.capabilities
        capabilities.remove([.compress, .zstdCompression, .verifyServerCertificate, .rememberOptions])
        capabilities.insert([.ssl, .protocol41, .secureConnection, .pluginAuth])
        let greeting = StandInGreeting(serverVersion: backend.greeting.serverVersion, connectionID: backend.greeting.connectionID, scramble: scramble,
                                       capabilities: capabilities, characterSet: backend.greeting.characterSet, status: backend.greeting.status,
                                       authPlugin: backend.greeting.authPlugin)
        context.serverTLS.register(StandInPacket(sequence: 0, payload: greeting.payload).bytes, for: client.endpoint)
        do {
            try await StandInNetwork.start(client, queue: queue, timeout: 30)
        } catch {
            context.serverTLS.forget(client.endpoint)
            throw error
        }
        let channel = StandInPacketChannel(client)
        let answer = try await channel.read(timeout: 30)
        let usesTLS = answer.sequence == 2
        let sslRequest = context.serverTLS.takeSSLRequest(for: client.endpoint)
        let response: StandInHandshakeResponse
        do {
            // As MySQL does, the client’s capabilities, character set and largest packet are the SSLRequest’s.
            if usesTLS, let sslRequest {
                response = try StandInHandshakeResponse(payload: answer.payload, sslRequest: sslRequest)
            } else {
                response = try StandInHandshakeResponse(payload: answer.payload)
            }
        } catch {
            try? await channel.write(StandInPacket(sequence: answer.sequence &+ 1, payload: StandInServerError(code: 1043, sqlState: "08S01",
                                                                                                                 message: "Bad handshake").payload))
            throw error
        }
        var exchange = Exchange(client: channel, sequence: answer.sequence)
        let user = response.user
        let host = StandInNetwork.host(of: client.endpoint)

        if context.cluster.needsSecureTransport, !usesTLS {
            try await refuse(&exchange, StandInServerError.insecureTransport, user: user,
                             reason: "the connection doesn’t use TLS, which the cluster requires (require_secure_transport)")
            return
        }
        let signedIn: Bool
        if context.cluster.iamUsers.contains(user) {
            signedIn = try await signInWithIAM(response, exchange: &exchange, backend: backend, usesTLS: usesTLS, scramble: scramble, host: host)
        } else if user == context.cluster.masterUsername {
            signedIn = try await signInAsMaster(response, exchange: &exchange, backend: backend, usesTLS: usesTLS, scramble: scramble, host: host)
        } else {
            signedIn = try await signInAsThemselves(response, exchange: &exchange, backend: backend)
        }
        guard signedIn else { return }
        try await relay(client: channel, backend: backend.channel, capabilities: backend.capabilities)
    }

    // MARK: Signing in

    /// The client’s side of the sign-in: its channel and the sequence number of the last packet either side sent.
    private struct Exchange {
        let client: StandInPacketChannel
        var sequence: UInt8

        mutating func send(_ payload: [UInt8]) async throws {
            sequence &+= 1
            try await client.write(StandInPacket(sequence: sequence, payload: payload))
        }

        mutating func receive() async throws -> [UInt8] {
            let packet = try await client.read(timeout: 30)
            sequence = packet.sequence
            return packet.payload
        }
    }

    private func refuse(_ exchange: inout Exchange, _ error: StandInServerError, user: String, reason: String) async throws {
        context.emit(.signInRefused(endpoint: endpointName, user: user, reason: reason))
        try await exchange.send(error.payload)
    }

    /// An IAM user: a token by `mysql_clear_password` over TLS, checked as Aurora would.
    private func signInWithIAM(_ response: StandInHandshakeResponse, exchange: inout Exchange, backend: StandInMySQLClient, usesTLS: Bool,
                               scramble: [UInt8], host: String) async throws -> Bool {
        let user = response.user
        let denied = StandInServerError.accessDenied(user: user, host: host, usedPassword: true)
        guard context.cluster.iamAuthenticationEnabled else {
            try await refuse(&exchange, denied, user: user, reason: "IAM database authentication isn’t turned on for the cluster")
            return false
        }
        guard usesTLS else {
            try await refuse(&exchange, denied, user: user, reason: "IAM sign-in needs TLS, and the connection doesn’t use it")
            return false
        }
        var token = response.authResponse
        if response.authPlugin != StandInAuthPlugin.clearPassword {
            try await exchange.send(StandInAuthSwitch(plugin: StandInAuthPlugin.clearPassword, data: scramble).payload)
            token = try await exchange.receive()
        }
        if token.last == 0 { token.removeLast() }
        let check = StandInIAMTokenCheck(credentials: context.credentials, region: context.region)
        if case .refused(let reason) = check.check(String(decoding: token, as: UTF8.self), endpoint: endpointName, user: user) {
            try await refuse(&exchange, denied, user: user, reason: reason)
            return false
        }
        return try await signInToBackend(response, exchange: &exchange, backend: backend, as: context.backend.iamUser,
                                         password: context.backend.iamPassword, usedIAM: true)
    }

    /// The master user: its password checked here with the line’s plug-in.
    private func signInAsMaster(_ response: StandInHandshakeResponse, exchange: inout Exchange, backend: StandInMySQLClient, usesTLS: Bool,
                                scramble: [UInt8], host: String) async throws -> Bool {
        let user = response.user
        let plugin = context.cluster.masterUserPlugin
        let password = context.backend.adminPassword
        var proof = response.authResponse
        if (response.authPlugin ?? backend.greeting.authPlugin) != plugin {
            try await exchange.send(StandInAuthSwitch(plugin: plugin, data: scramble).payload)
            proof = try await exchange.receive()
        }
        let denied = StandInServerError.accessDenied(user: user, host: host, usedPassword: !proof.isEmpty)
        if plugin == StandInAuthPlugin.nativePassword {
            guard StandInScramble.matches(proof, StandInScramble.nativePassword(password, scramble: scramble)) else {
                try await refuse(&exchange, denied, user: user, reason: "the password is wrong")
                return false
            }
        } else {
            let key = context.cluster.identifier + "|" + user
            if !password.isEmpty, StandInScramble.matches(proof, StandInScramble.cachingSHA2(password, scramble: scramble)), context.isCached(key) {
                try await exchange.send([0x01, 0x03])
            } else if password.isEmpty, proof.isEmpty {
                // An empty password signs in at once.
            } else {
                try await exchange.send([0x01, 0x04])
                var clear = try await exchange.receive()
                guard usesTLS else {
                    try await refuse(&exchange, denied, user: user,
                                     reason: "caching_sha2_password’s full sign-in without TLS needs an RSA key, which the stand-in doesn’t have")
                    return false
                }
                if clear.last == 0 { clear.removeLast() }
                guard StandInScramble.matches(clear, Array(password.utf8)) else {
                    try await refuse(&exchange, denied, user: user, reason: "the password is wrong")
                    return false
                }
                context.cache(key)
            }
        }
        return try await signInToBackend(response, exchange: &exchange, backend: backend, as: context.backend.adminUser, password: password, usedIAM: false)
    }

    /// Signs in to the backend as `backendUser`, with the client’s capabilities, character set, database and
    /// attributes, and hands the backend’s answer to the client.
    private func signInToBackend(_ response: StandInHandshakeResponse, exchange: inout Exchange, backend: StandInMySQLClient, as backendUser: String,
                                 password: String, usedIAM: Bool) async throws -> Bool {
        var request = StandInMySQLClient.SignIn(user: backendUser, password: password, database: response.database, capabilities: response.capabilities,
                                                characterSet: response.characterSet, attributes: response.attributes)
        request.maxPacketSize = response.maxPacketSize
        switch try await backend.signIn(request) {
        case .signedIn(let ok):
            try await prepareSession(backend)
            // Recorded before the OK goes out, so a client that sees the OK finds the sign-in recorded.
            context.emit(.signedIn(endpoint: endpointName, user: response.user, usedIAM: usedIAM))
            try await exchange.send(ok.payload)
            return true
        case .refused(let error):
            let reason = StandInServerError(payload: error.payload).map { "the MySQL server refused: \($0.message)" } ?? "the MySQL server refused"
            context.emit(.signInRefused(endpoint: endpointName, user: response.user, reason: reason))
            try await exchange.send(error.payload)
            return false
        }
    }

    /// Anyone else: the client proves its password against the backend’s own scramble, and the exchange passes
    /// through.
    private func signInAsThemselves(_ response: StandInHandshakeResponse, exchange: inout Exchange, backend: StandInMySQLClient) async throws -> Bool {
        let plugin = backend.greeting.authPlugin
        try await exchange.send(StandInAuthSwitch(plugin: plugin, data: backend.greeting.scramble).payload)
        let proof = try await exchange.receive()
        var request = StandInMySQLClient.SignIn(user: response.user, password: "", database: response.database, capabilities: response.capabilities,
                                                characterSet: response.characterSet, attributes: response.attributes)
        request.maxPacketSize = response.maxPacketSize
        let flags = try await backend.prepare(for: request)
        let handshake = StandInHandshakeResponse(capabilities: flags, maxPacketSize: response.maxPacketSize, characterSet: response.characterSet,
                                                 user: response.user, authResponse: proof, database: response.database, authPlugin: plugin,
                                                 attributes: response.attributes)
        var backendSequence = backend.answerSequence
        try await backend.channel.write(StandInPacket(sequence: backendSequence, payload: handshake.payload))
        while true {
            let reply = try await backend.channel.read(timeout: 30)
            backendSequence = reply.sequence
            switch reply.payload.first {
            case 0x00:
                try await prepareSession(backend)
                // Recorded before the OK goes out, as above.
                context.emit(.signedIn(endpoint: endpointName, user: response.user, usedIAM: false))
                try await exchange.send(reply.payload)
                return true
            case 0xFF:
                let reason = StandInServerError(payload: reply.payload).map { "the MySQL server refused: \($0.message)" } ?? "the MySQL server refused"
                context.emit(.signInRefused(endpoint: endpointName, user: response.user, reason: reason))
                try await exchange.send(reply.payload)
                return false
            default:
                try await exchange.send(reply.payload)
                // caching_sha2_password’s fast-sign-in success is followed by the OK without a word from the client.
                if reply.payload == [0x01, 0x03] { continue }
                let answer = try await exchange.receive()
                backendSequence &+= 1
                try await backend.channel.write(StandInPacket(sequence: backendSequence, payload: answer))
            }
        }
    }

    /// Makes a reader’s session read-only, as Aurora’s readers are.
    private func prepareSession(_ backend: StandInMySQLClient) async throws {
        guard !context.isWriter else { return }
        try await backend.run("SET SESSION transaction_read_only = ON")
    }

    // MARK: Passing packets on

    /// What the backend’s next replies are for: the reply to a reset is passed on, the reply to the statement the
    /// stand-in sent after it is dropped.
    private enum Reply: Sendable {
        case pass
        case drop
    }

    /// Passes packets both ways until either side ends.
    private func relay(client: StandInPacketChannel, backend: StandInPacketChannel, capabilities: StandInCapabilities) async throws {
        let rewriter = AuroraQueryRewriter(.init(auroraVersion: context.cluster.auroraVersion, serverID: context.instance, isReader: !context.isWriter,
                                                 schema: context.schema))
        let pending = OSAllocatedUnfairLock<[Reply]>(initialState: [])
        let isReader = !context.isWriter
        let usesQueryAttributes = capabilities.contains(.queryAttributes)
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                var continuing = false
                while true {
                    guard let packet = try? await client.read() else { return }
                    var outgoing = packet
                    if !continuing, packet.sequence == 0, let command = packet.payload.first, !packet.continues {
                        switch command {
                        case StandInCommand.query:
                            if let rewritten = Self.rewriteQuery(packet.payload, rewriter: rewriter, attributes: usesQueryAttributes) { outgoing.payload = rewritten }
                        case StandInCommand.statementPrepare:
                            if let rewritten = rewriter.rewrite(bytes: Array(packet.payload.dropFirst())) {
                                outgoing.payload = [StandInCommand.statementPrepare] + rewritten
                            }
                        case StandInCommand.changeUser:
                            let error = StandInServerError(code: 1047, sqlState: "08S01",
                                                           message: "The Aurora stand-in doesn’t take COM_CHANGE_USER; connect again as the other user.")
                            guard (try? await client.write(StandInPacket(sequence: 1, payload: error.payload))) != nil else { return }
                            continue
                        case StandInCommand.resetConnection where isReader:
                            pending.withLock { $0 += [.pass, .drop] }
                            let again = StandInPacket(sequence: 0, payload: [StandInCommand.query] + Array("SET SESSION transaction_read_only = ON".utf8))
                            guard (try? await backend.write([packet, again])) != nil else { return }
                            continue
                        case StandInCommand.quit:
                            try? await backend.write(packet)
                            return
                        default:
                            break
                        }
                    }
                    continuing = packet.continues
                    guard (try? await backend.write(outgoing)) != nil else { return }
                }
            }
            group.addTask {
                var continuing = false
                while true {
                    guard let packet = try? await backend.read() else { return }
                    let reply = pending.withLock { $0.isEmpty ? Reply.pass : $0.removeFirst() }
                    if case .drop = reply { continue }
                    var outgoing = packet
                    if isReader, !continuing, let error = StandInServerError(payload: packet.payload), error.code == 1792 {
                        outgoing.payload = StandInServerError.readOnly.payload
                    }
                    continuing = packet.continues
                    guard (try? await client.write(outgoing)) != nil else { return }
                }
            }
            await group.next()
            client.close()
            backend.close()
            await group.waitForAll()
        }
    }

    /// A COM_QUERY payload with its statement rewritten; nil when nothing changes. With query attributes, the
    /// attributes before the statement are skipped and kept.
    static func rewriteQuery(_ payload: [UInt8], rewriter: AuroraQueryRewriter, attributes: Bool) -> [UInt8]? {
        var start = 1
        if attributes {
            guard let offset = try? queryTextOffset(payload) else { return nil }
            start = offset
        }
        guard let rewritten = rewriter.rewrite(bytes: Array(payload[start...])) else { return nil }
        return Array(payload[..<start]) + rewritten
    }

    /// Where a COM_QUERY’s statement starts when query attributes are on: after the parameter count, the parameter set
    /// count and, with parameters, the null bitmap, the types and names and the values.
    static func queryTextOffset(_ payload: [UInt8]) throws(StandInWireError) -> Int {
        var reader = StandInReader(payload)
        try reader.skip(1)
        let count = Int(try reader.lengthEncodedInteger() ?? 0)
        _ = try reader.lengthEncodedInteger()
        guard count > 0 else { return reader.offset }
        let bitmap = try reader.bytes((count + 7) / 8)
        guard try reader.byte() == 1 else { throw StandInWireError("Query attributes without their types can’t be read.") }
        var types: [MySQLFieldType] = []
        for _ in 0..<count {
            types.append(MySQLFieldType(rawValue: try reader.byte()) ?? .varString)
            try reader.skip(1)
            _ = try reader.lengthEncodedBytes()
        }
        for (index, type) in types.enumerated() where bitmap[index / 8] & (1 << (index % 8)) == 0 {
            switch type.binaryLayout {
            case .fixed(let size): try reader.skip(size)
            case .lengthByte: try reader.skip(Int(try reader.byte()))
            case .lengthEncoded: _ = try reader.lengthEncodedBytes()
            }
        }
        return reader.offset
    }
}
