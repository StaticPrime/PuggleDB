import Foundation
import Network
import Testing
@testable import AuroraStandIn

/// The stand-in’s own pieces of MySQL’s protocol: packets, greetings, answers, scrambles, and TLS started after an
/// SSLRequest on both sides of a connection.
@Suite("Aurora stand-in wire", .timeLimit(.minutes(1)))
struct AuroraStandInWireTests {
    static let endpoint = "puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com"

    @Test("A greeting and a handshake answer read back as they were written: catches a field out of place that a client would misread")
    func greetingAndAnswerRoundTrip() throws {
        let scramble = StandInScramble.random()
        let greeting = StandInGreeting(serverVersion: "8.0.42", connectionID: 4242, scramble: scramble,
                                       capabilities: StandInCapabilities.clientDefault.union([.ssl, .deprecateEOF, .connectWithDatabase]), characterSet: 255,
                                       status: 2, authPlugin: StandInAuthPlugin.cachingSHA2)
        #expect(try StandInGreeting(payload: greeting.payload) == greeting)
        #expect(scramble.count == 20 && !scramble.contains(0))
        let answer = StandInHandshakeResponse(capabilities: StandInCapabilities.clientDefault.union([.connectWithDatabase, .ssl]), user: "jane_iam",
                                              authResponse: Array(repeating: 7, count: 300), database: "pugshop", authPlugin: StandInAuthPlugin.nativePassword,
                                              attributes: [StandInAttribute(key: "program_name", value: "PuggleDB")])
        let read = try StandInHandshakeResponse(payload: answer.payload)
        #expect(read.user == "jane_iam" && read.authResponse.count == 300 && read.database == "pugshop")
        #expect(read.authPlugin == StandInAuthPlugin.nativePassword && read.attributes == answer.attributes && read.capabilities == answer.capabilities)
    }

    @Test("Scrambled passwords match values worked out independently and differ for a wrong password: catches a proof the servers refuse")
    func scrambles() {
        let scramble = Array("abcdefghijklmnopqrst".utf8)
        let native = StandInScramble.nativePassword("secret", scramble: scramble)
        let sha2 = StandInScramble.cachingSHA2("secret", scramble: scramble)
        #expect(native.count == 20 && sha2.count == 32)
        #expect(StandInScramble.matches(native, StandInScramble.nativePassword("secret", scramble: scramble)))
        #expect(!StandInScramble.matches(native, StandInScramble.nativePassword("Secret", scramble: scramble)))
        #expect(StandInScramble.nativePassword("", scramble: scramble).isEmpty && StandInScramble.cachingSHA2("", scramble: scramble).isEmpty)
        // SHA1("secret") XOR SHA1(scramble + SHA1(SHA1("secret"))), worked out independently.
        #expect(native.map { String(format: "%02x", $0) }.joined() == "8817c50fa779daef010ee7577825b0847df9842e")
        // SHA256("secret") XOR SHA256(SHA256(SHA256("secret")) + scramble).
        #expect(sha2.map { String(format: "%02x", $0) }.joined() == "c76e2898612a4cf042c77fa8c4702c4c64c0c2c557c53c4d75595aaa6abae809")
    }

    @Test("TLS starts after the SSLRequest on both sides, and the answer arrives with sequence number 2: catches a stand-in that can’t do MySQL’s TLS")
    func tlsAfterSSLRequest() async throws {
        let identity = try StandInIdentity(pkcs12: AuroraStandInTestIdentity.pkcs12, password: AuroraStandInTestIdentity.password)
        #expect(identity.caPEM.hasPrefix("-----BEGIN CERTIFICATE-----"))
        let server = try await GreetingServer.start(identity: identity)
        defer { server.stop() }
        let client = try await StandInMySQLClient.open(host: "127.0.0.1", port: Int(server.port),
                                                       tls: .anchors(StandInCertificates(pem: identity.caPEM).certificates, serverName: Self.endpoint))
        #expect(client.greeting.connectionID == 99)
        let outcome = try await client.signIn(.init(user: "admin", password: "pw", database: "pugshop", capabilities: StandInCapabilities.clientDefault.union(.deprecateEOF)))
        guard case .signedIn = outcome else {
            Issue.record("Signing in failed: \(String(describing: outcome.error))")
            return
        }
        #expect(client.usesTLS && client.capabilities.contains(.deprecateEOF) && client.capabilities.contains(.connectWithDatabase))
        #expect(await server.answers.first?.sequence == 2)
        // MySQL reads the client’s capabilities from the SSLRequest only, so it must name everything the answer does.
        let request = try #require(await server.sslRequests.first)
        #expect(request.prefix(4) == (await server.answers.first?.payload.prefix(4)) && request.count == 32)
        client.close()
    }
}

/// A server that greets, reads one answer and says OK.
final class GreetingServer: Sendable {
    let listener: StandInListener
    let recorded: StandInRecorder<StandInPacket>
    let ssl: StandInRecorder<[UInt8]>
    var port: UInt16 { listener.port }
    var answers: [StandInPacket] { get async { recorded.values } }
    /// The SSLRequests the clients sent before TLS.
    var sslRequests: [[UInt8]] { get async { ssl.values } }

    private init(listener: StandInListener, recorded: StandInRecorder<StandInPacket>, ssl: StandInRecorder<[UInt8]>) {
        self.listener = listener
        self.recorded = recorded
        self.ssl = ssl
    }

    static func start(identity: StandInIdentity) async throws -> GreetingServer {
        let context = StandInServerTLSContext(tls: StandInFraming.serverTLS(identity: identity.identity))
        let recorded = StandInRecorder<StandInPacket>()
        let ssl = StandInRecorder<[UInt8]>()
        let queue = DispatchQueue(label: "GreetingServer")
        let listener = try await StandInListener.start(parameters: StandInFraming.serverParameters(context: context), label: "GreetingServer") { connection in
            let greeting = StandInGreeting(serverVersion: "8.0.42", connectionID: 99, scramble: StandInScramble.random(),
                                           capabilities: StandInCapabilities.clientDefault.union([.ssl, .deprecateEOF, .connectWithDatabase]),
                                           authPlugin: StandInAuthPlugin.nativePassword)
            context.register(StandInPacket(sequence: 0, payload: greeting.payload).bytes, for: connection.endpoint)
            Task {
                do {
                    try await StandInNetwork.start(connection, queue: queue, timeout: 10)
                    let channel = StandInPacketChannel(connection)
                    let answer = try await channel.read(timeout: 10)
                    if let request = context.takeSSLRequest(for: connection.endpoint) { ssl.append(request) }
                    recorded.append(answer)
                    try await channel.write(StandInPacket(sequence: answer.sequence &+ 1, payload: StandInOK().payload()))
                } catch {
                    connection.cancel()
                }
            }
        }
        return GreetingServer(listener: listener, recorded: recorded, ssl: ssl)
    }

    func stop() {
        listener.stop()
    }
}
