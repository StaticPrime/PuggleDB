import Foundation
import Testing
@testable import PuggleDBKit

/// Connects clients to in-process test servers.
enum SSHHarness {
    static let password = "tunnel-password"

    static func configuration(
        verifier: any SSHHostKeyVerifier = RecordingHostKeyVerifier(),
        credential: SSHCredential = .password(password),
        user: String = "deploy"
    ) -> SSHConnection.Configuration {
        var configuration = SSHConnection.Configuration(
            host: "bastion.example.com", port: 22, username: user, credential: credential, hostKeyVerifier: verifier, clientVersion: "SSH-2.0-PuggleDB_tests"
        )
        // The 4096- and 8192-bit Diffie-Hellman groups take seconds in a debug build on a busy Mac; tests of timing
        // out set their own.
        configuration.handshakeTimeout = .seconds(60)
        return configuration
    }

    static func behavior(_ configure: (inout TestSSHServer.Behavior) -> Void = { _ in }) -> TestSSHServer.Behavior {
        var behavior = TestSSHServer.Behavior(hostKey: TestSSHServer.fixtureKey())
        configure(&behavior)
        return behavior
    }

    /// A client connected to a server with `behavior`.
    static func connect(
        _ behavior: TestSSHServer.Behavior = behavior(),
        _ configure: (inout SSHConnection.Configuration) -> Void = { _ in }
    ) async throws -> (client: SSHConnection, server: TestSSHServer) {
        let (server, stream) = TestSSHServer.start(behavior)
        var configuration = configuration()
        configure(&configuration)
        let client = try await SSHConnection.connect(over: stream, configuration: configuration)
        return (client, server)
    }

    /// The error a failed connect throws, as an `SSHError`.
    static func connectError(
        _ behavior: TestSSHServer.Behavior,
        _ configure: (inout SSHConnection.Configuration) -> Void = { _ in }
    ) async -> (error: SSHError?, server: TestSSHServer) {
        let (server, stream) = TestSSHServer.start(behavior)
        var configuration = configuration()
        configure(&configuration)
        do {
            let client = try await SSHConnection.connect(over: stream, configuration: configuration)
            await client.close()
            return (nil, server)
        } catch {
            return (error as? SSHError, server)
        }
    }

    /// Writes `data` on a fresh echo channel and reads it all back.
    static func echo(_ data: [UInt8], over client: SSHConnection) async throws -> [UInt8] {
        let channel = try await client.openDirectTCPIP(host: "echo", port: 7, originatorHost: "127.0.0.1", originatorPort: 50_000)
        async let written: Void = channel.write(data)
        var received: [UInt8] = []
        for try await chunk in channel.inbound {
            received += chunk
            await channel.consumed(chunk.count)
            if received.count >= data.count { break }
        }
        try await written
        await channel.close()
        return received
    }
}

@Suite("SSH: key exchange and host keys", .timeLimit(.minutes(1)))
struct SSHKeyExchangeTests {
    @Test("The verifier is asked once, about the server's own key, its algorithm, the host and the port")
    func verifierQuestion() async throws {
        let verifier = RecordingHostKeyVerifier()
        let (client, server) = try await SSHHarness.connect { $0.hostKeyVerifier = verifier }
        let question = try #require(verifier.questions.first)
        #expect(verifier.questions.count == 1)
        #expect(question.key.data == Data(TestSSHServer.fixtureKey().publicKey.blob))
        #expect(question.key.algorithm == "ssh-ed25519")
        #expect(question.key.fingerprint == SSHHostKey(algorithm: "ssh-ed25519", data: Data(try SSHFixtures.publicBlob("ed25519"))).fingerprint)
        #expect(question.host == "bastion.example.com")
        #expect(question.port == 22)
        #expect(await client.hostKey == question.key)
        #expect(await server.signedInUser == "deploy")
        await client.close()
    }

    @Test("A distrusted host key ends the connection before anything but the key exchange was sent: catches signing in to an impostor")
    func distrusted() async throws {
        let verifier = RecordingHostKeyVerifier(answer: false)
        let (error, server) = await SSHHarness.connectError(SSHHarness.behavior()) { $0.hostKeyVerifier = verifier }
        let key = try #require(verifier.questions.first?.key)
        #expect(error == .hostKeyNotTrusted(key))
        // Waits for the server to read what was sent (it may lag on a busy machine), then looks for anything more.
        _ = try await Live.eventually(within: .seconds(5)) { await server.receivedTypes.count >= 2 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await server.receivedTypes.filter { $0 != SSHMessage.disconnect } == [SSHMessage.keyExchangeInit, SSHMessage.keyExchangeClientValue])
        #expect(error?.databaseError(server: "bastion.example.com").errorDescription?.hasPrefix("The host key of bastion.example.com (Ed25519, SHA256:") == true)
    }

    @Test("Without a verifier the connection is refused once the host key arrives, with nothing else sent")
    func noVerifier() async throws {
        let (error, server) = await SSHHarness.connectError(SSHHarness.behavior()) { $0.hostKeyVerifier = nil }
        #expect(error == .noHostKeyVerifier)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await !server.receivedTypes.contains(SSHMessage.newKeys))
    }

    @Test("A signature over the exchange that doesn't verify is refused before the verifier is asked: catches trusting an unproven key")
    func badSignature() async throws {
        let verifier = RecordingHostKeyVerifier()
        let (error, _) = await SSHHarness.connectError(SSHHarness.behavior { $0.corruptsSignature = true }) { $0.hostKeyVerifier = verifier }
        #expect(error == .hostKeySignatureInvalid)
        #expect(verifier.questions.isEmpty)
    }

    @Test("Each host key type and signature algorithm verifies the exchange", arguments: [
        ("ed25519", "ssh-ed25519"), ("ecdsa-p256", "ecdsa-sha2-nistp256"), ("ecdsa-p384", "ecdsa-sha2-nistp384"),
        ("ecdsa-p521", "ecdsa-sha2-nistp521"), ("rsa-3072", "rsa-sha2-512"), ("rsa-3072", "rsa-sha2-256"),
    ])
    func hostKeyTypes(_ fixture: String, _ algorithm: String) async throws {
        let verifier = RecordingHostKeyVerifier()
        let behavior = SSHHarness.behavior {
            $0.hostKey = TestSSHServer.fixtureKey(fixture)
            $0.hostKeyAlgorithms = [algorithm]
        }
        let (client, _) = try await SSHHarness.connect(behavior) { $0.hostKeyVerifier = verifier }
        #expect(verifier.questions.first?.key.algorithm == algorithm)
        await client.close()
    }

    @Test("Each key exchange method agrees on keys with the server", arguments: SSHKeyExchangeMethod.allCases)
    func methods(_ method: SSHKeyExchangeMethod) async throws {
        let (client, server) = try await SSHHarness.connect(SSHHarness.behavior { $0.keyExchange = [method.rawValue] })
        #expect(try await SSHHarness.echo(Array("hello".utf8), over: client) == Array("hello".utf8))
        #expect(await server.keyExchanges == 1)
        await client.close()
    }

    @Test("Strict key exchange: a message before the server's KEXINIT, or inside the first exchange, ends the connection; without it they're skipped")
    func strictKeyExchange() async throws {
        let before = await SSHHarness.connectError(SSHHarness.behavior { $0.ignoreBeforeKeyExchangeInit = true })
        #expect(before.error == .strictKeyExchangeViolation("a message before its KEXINIT"))
        let during = await SSHHarness.connectError(SSHHarness.behavior { $0.ignoreDuringKeyExchange = true })
        #expect(during.error == .strictKeyExchangeViolation("an IGNORE message"))
        let lenientBefore = await SSHHarness.connectError(SSHHarness.behavior {
            $0.strict = false
            $0.ignoreBeforeKeyExchangeInit = true
        })
        #expect(lenientBefore.error == nil)
        let lenientDuring = await SSHHarness.connectError(SSHHarness.behavior {
            $0.strict = false
            $0.ignoreDuringKeyExchange = true
        })
        #expect(lenientDuring.error == nil)
    }

    @Test("Strict key exchange restarts sequence numbers after NEWKEYS, and without it they keep counting: checked with ciphers whose MAC covers the number")
    func sequenceNumbers() async throws {
        let strict = try await SSHHarness.connect(SSHHarness.behavior { $0.ciphers = [SSHCipher.chaCha20Poly1305.rawValue] })
        #expect(await strict.server.firstSequenceNumberAfterNewKeys == 0)
        #expect(try await SSHHarness.echo([1, 2, 3], over: strict.client) == [1, 2, 3])
        await strict.client.close()

        let lenient = try await SSHHarness.connect(SSHHarness.behavior {
            $0.strict = false
            $0.ciphers = [SSHCipher.aes128CTR.rawValue]
            $0.macs = [SSHMAC.hmacSHA256.rawValue]
        })
        // KEXINIT, the key exchange value and NEWKEYS were packets 0, 1 and 2.
        #expect(await lenient.server.firstSequenceNumberAfterNewKeys == 3)
        #expect(try await SSHHarness.echo([4, 5, 6], over: lenient.client) == [4, 5, 6])
        await lenient.client.close()
    }

    @Test("Without strict key exchange on the server, ChaCha20-Poly1305 and encrypt-then-MAC aren't offered: catches a Terrapin-open connection")
    func terrapinSafeOffer() async throws {
        let lenient = try await SSHHarness.connect(SSHHarness.behavior { $0.strict = false })
        let offer = try #require(await lenient.server.clientKeyExchangeInit)
        #expect(!offer.ciphersClientToServer.contains(SSHCipher.chaCha20Poly1305.rawValue))
        #expect(!offer.macsClientToServer.contains { $0.contains("-etm@") })
        #expect(offer.keyExchange.suffix(2) == [SSHAlgorithmPreferences.extensionInfoClient, SSHAlgorithmPreferences.strictKeyExchangeClient])
        await lenient.client.close()

        let strict = try await SSHHarness.connect()
        let strictOffer = try #require(await strict.server.clientKeyExchangeInit)
        #expect(strictOffer.ciphersClientToServer == SSHCipher.allCases.map(\.rawValue))
        #expect(strictOffer.macsClientToServer == SSHMAC.allCases.map(\.rawValue))
        await strict.client.close()
    }

    @Test("Each cipher and MAC carries data both ways", arguments: [
        (SSHCipher.aes256GCM, nil), (.aes128GCM, nil), (.chaCha20Poly1305, nil),
        (.aes256CTR, SSHMAC.hmacSHA256ETM), (.aes256CTR, .hmacSHA512ETM), (.aes128CTR, .hmacSHA256), (.aes128CTR, .hmacSHA512),
    ] as [(SSHCipher, SSHMAC?)])
    func ciphers(_ cipher: SSHCipher, _ mac: SSHMAC?) async throws {
        let behavior = SSHHarness.behavior {
            $0.ciphers = [cipher.rawValue]
            if let mac { $0.macs = [mac.rawValue] }
        }
        let (client, _) = try await SSHHarness.connect(behavior)
        let data = secureRandomBytes(100_000)
        #expect(try await SSHHarness.echo(data, over: client) == data)
        await client.close()
    }

    @Test("No cipher in common reads as such, naming what the server offers")
    func noCommonCipher() async {
        let (error, _) = await SSHHarness.connectError(SSHHarness.behavior { $0.ciphers = ["3des-cbc", "aes128-cbc"] })
        #expect(error == .noCommonAlgorithm(kind: "cipher", serverOffers: ["3des-cbc", "aes128-cbc"]))
        #expect(error?.databaseError(server: "bastion.example.com") == .configuration(
            message: "PuggleDB and the SSH server bastion.example.com have no cipher in common. The server offers: 3des-cbc, aes128-cbc."
        ))
    }

    @Test("A packet changed on the way fails its integrity check and ends the connection: catches decrypting unauthenticated data")
    func tampering() async throws {
        for cipher in [SSHCipher.aes256GCM, .chaCha20Poly1305, .aes256CTR] {
            let (server, stream) = TestSSHServer.start(SSHHarness.behavior { $0.ciphers = [cipher.rawValue] })
            let client = try await SSHConnection.connect(over: stream, configuration: SSHHarness.configuration())
            let armed = LockedValue(true)
            await server.tamperOutgoing { _, chunk in
                guard armed.withLock({ value in defer { value = false }; return value }) else { return }
                chunk[chunk.count - 1] ^= 0x01
            }
            await #expect(throws: (any Error).self) { _ = try await SSHHarness.echo([9, 9, 9], over: client) }
            #expect(await client.endReason == .integrityFailure)
        }
    }

    @Test("The server can renew the keys mid-session, and data keeps flowing")
    func serverRekeys() async throws {
        let (client, server) = try await SSHHarness.connect(SSHHarness.behavior { $0.rekeyAfterPackets = 8 })
        let data = secureRandomBytes(200_000)
        #expect(try await SSHHarness.echo(data, over: client) == data)
        #expect(await server.keyExchanges >= 2)
        #expect(await client.completedKeyExchanges == server.keyExchanges)
        await client.close()
    }

    @Test("The client renews the keys after its traffic limit, and data keeps flowing")
    func clientRekeys() async throws {
        let (client, server) = try await SSHHarness.connect { $0.rekeyBytes = 16 * 1024 }
        let data = secureRandomBytes(150_000)
        #expect(try await SSHHarness.echo(data, over: client) == data)
        #expect(await client.completedKeyExchanges >= 4)
        #expect(await server.keyExchanges == client.completedKeyExchanges)
        await client.close()
    }

    @Test("A later key exchange that presents another host key ends the connection, during sign-in or after: catches a switched server",
          arguments: [3, 8])
    func hostKeyChange(afterPackets: Int) async throws {
        let behavior = SSHHarness.behavior {
            $0.rekeyAfterPackets = afterPackets
            $0.rekeyHostKey = TestSSHServer.fixtureKey("ed25519-pkcs8")
        }
        let (server, stream) = TestSSHServer.start(behavior)
        do {
            let client = try await SSHConnection.connect(over: stream, configuration: SSHHarness.configuration())
            _ = try? await SSHHarness.echo(secureRandomBytes(50_000), over: client)
            #expect(await client.waitUntilEnded() == .hostKeyChanged)
        } catch {
            #expect(error as? SSHError == .hostKeyChanged)
        }
        #expect(await server.keyExchanges == 1)
    }
}

@Suite("SSH: sign-in", .timeLimit(.minutes(1)))
struct SSHAuthenticationTests {
    @Test("A password signs in; a wrong one is refused naming the user")
    func password() async throws {
        let (client, server) = try await SSHHarness.connect()
        #expect(await server.signedInUser == "deploy")
        await client.close()
        let (error, _) = await SSHHarness.connectError(SSHHarness.behavior()) { $0.credential = .password("wrong") }
        #expect(error == .passwordRefused(user: "deploy"))
        #expect(error?.databaseError(server: "bastion.example.com") == .configuration(message: "The SSH server bastion.example.com refused the password for deploy."))
    }

    @Test("A server that only takes keyboard-interactive gets the password at its prompt; another kind of prompt isn't answered")
    func keyboardInteractive() async throws {
        let (client, server) = try await SSHHarness.connect(SSHHarness.behavior { $0.methods = ["keyboard-interactive"] })
        #expect(await server.signedInUser == "deploy")
        await client.close()
        let (wrong, _) = await SSHHarness.connectError(SSHHarness.behavior { $0.methods = ["keyboard-interactive"] }) { $0.credential = .password("wrong") }
        #expect(wrong == .passwordRefused(user: "deploy"))
        let (code, _) = await SSHHarness.connectError(SSHHarness.behavior {
            $0.methods = ["keyboard-interactive"]
            $0.interactivePrompts = [("Verification code: ", true)]
        })
        #expect(code == .unanswerablePrompt("Verification code:"))
    }

    @Test("A request for a new password, a second method required, or no usable method each read as such")
    func otherOutcomes() async throws {
        #expect(await SSHHarness.connectError(SSHHarness.behavior { $0.asksForPasswordChange = true }).error == .passwordChangeRequired(user: "deploy"))
        #expect(await SSHHarness.connectError(SSHHarness.behavior { $0.partialSuccessFor = "publickey" }).error
            == .additionalAuthenticationRequired(user: "deploy", remaining: ["publickey"]))
        #expect(await SSHHarness.connectError(SSHHarness.behavior { $0.methods = ["publickey"] }).error
            == .authenticationMethodsUnavailable(user: "deploy", offered: ["publickey"], have: "a password"))
        #expect(await SSHHarness.connectError(SSHHarness.behavior()) { $0.username = "nobody" }.error == .passwordRefused(user: "nobody"))
    }

    @Test("Each key type signs in; a key the server doesn't know is refused, naming its type and fingerprint", arguments: ["ed25519", "ecdsa-p256", "ecdsa-p384", "ecdsa-p521", "rsa-3072"])
    func keys(_ fixture: String) async throws {
        let key = try SSHFixtures.key(fixture)
        let (client, server) = try await SSHHarness.connect(SSHHarness.behavior { $0.authorizedKeys = [key.publicKey] }) { $0.credential = .privateKey(key) }
        #expect(await server.signedInUser == "deploy")
        await client.close()
        let (error, _) = await SSHHarness.connectError(SSHHarness.behavior()) { $0.credential = .privateKey(key) }
        let fingerprint = SSHHostKey(algorithm: key.publicKey.keyType, data: Data(key.publicKey.blob)).fingerprint
        #expect(error == .keyRefused(user: "deploy", key: "\(key.publicKey.typeDescription) \(fingerprint)"))
    }

    @Test("RSA keys sign with SHA-2 as server-sig-algs allows, falling back from SHA-512 to SHA-256 without it, and never with SHA-1")
    func rsaSignatureAlgorithms() async throws {
        let key = try SSHFixtures.key("rsa-3072")
        let listed = try await SSHHarness.connect(SSHHarness.behavior {
            $0.authorizedKeys = [key.publicKey]
            $0.serverSignatureAlgorithms = ["ssh-ed25519", "rsa-sha2-256"]
        }) { $0.credential = .privateKey(key) }
        #expect(await listed.server.signatureAlgorithmUsed == "rsa-sha2-256")
        await listed.client.close()

        let unlisted = try await SSHHarness.connect(SSHHarness.behavior {
            $0.authorizedKeys = [key.publicKey]
            $0.sendsExtensionInfo = false
            $0.serverSignatureAlgorithms = ["rsa-sha2-256"]
        }) { $0.credential = .privateKey(key) }
        #expect(await unlisted.server.signatureAlgorithmUsed == "rsa-sha2-256")
        await unlisted.client.close()

        let sha1Only = await SSHHarness.connectError(SSHHarness.behavior {
            $0.authorizedKeys = [key.publicKey]
            $0.serverSignatureAlgorithms = ["ssh-rsa"]
        }) { $0.credential = .privateKey(key) }
        #expect(sha1Only.error == .authenticationMethodsUnavailable(user: "deploy", offered: ["RSA keys with SHA-1 signatures"], have: "an RSA key signing with SHA-2"))
    }
}

@Suite("SSH: channels and the connection's life", .timeLimit(.minutes(1)))
struct SSHChannelTests {
    @Test("A megabyte each way through a 64 KiB window arrives whole and in order: catches a stalled or overrun window")
    func flowControl() async throws {
        let (client, _) = try await SSHHarness.connect()
        let data = secureRandomBytes(1_048_576)
        #expect(try await SSHHarness.echo(data, over: client) == data)
        await client.close()
    }

    @Test("Twenty channels at once each carry their own data")
    func manyChannels() async throws {
        let (client, _) = try await SSHHarness.connect()
        try await withThrowingTaskGroup(of: Bool.self) { group in
            for index in 0..<20 {
                group.addTask {
                    let data = [UInt8](repeating: UInt8(index), count: 50_000 + index)
                    return try await SSHHarness.echo(data, over: client) == data
                }
            }
            for try await same in group { #expect(same) }
        }
        #expect(try await Live.eventually(within: .seconds(5)) { await client.channelCount == 0 })
        await client.close()
    }

    @Test("A refused channel reads as the server's reason")
    func refusedChannel() async throws {
        let (client, _) = try await SSHHarness.connect(SSHHarness.behavior { $0.refusesChannels = (2, "Connection refused") })
        let error = await #expect(throws: SSHChannelOpenFailure.self) {
            _ = try await client.openDirectTCPIP(host: "db", port: 27017, originatorHost: "127.0.0.1", originatorPort: 1)
        }
        #expect(error?.sentence == "connection refused")
        #expect(SSHChannelOpenFailure(reason: 1, description: "open failed").sentence == "the server doesn’t allow forwarding connections for this user")
        // The connection itself is fine.
        #expect(await client.endReason == nil)
        await client.close()
    }

    @Test("A channel its opener stopped waiting for is closed as soon as the server confirms it: catches leaking channels on the server")
    func abandonedOpen() async throws {
        // The server confirms long after the cancel, even on a busy machine.
        let (client, server) = try await SSHHarness.connect(SSHHarness.behavior { $0.confirmsChannelsAfter = .seconds(1) })
        let opening = Task { try await client.openDirectTCPIP(host: "echo", port: 7, originatorHost: "127.0.0.1", originatorPort: 1) }
        try await Task.sleep(for: .milliseconds(50))
        opening.cancel()
        await #expect(throws: CancellationError.self) { _ = try await opening.value }
        let closed = try await Live.eventually(within: .seconds(10)) {
            let serverChannels = await server.openChannelIDs.count
            let clientChannels = await client.channelCount
            return serverChannels == 0 && clientChannels == 0
        }
        #expect(closed)
        #expect(await client.endReason == nil)
        await client.close()
    }

    @Test("An idle connection sends keepalives and stays up while the server answers; a silent server ends it")
    func keepalives() async throws {
        let (client, server) = try await SSHHarness.connect {
            $0.keepaliveInterval = .milliseconds(100)
            $0.keepaliveCountMax = 2
        }
        // Waits for the answers rather than a fixed time, so a busy machine (the whole suite in parallel) can't fail it.
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(10)
        while await server.keepalivesAnswered < 2, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(await server.keepalivesAnswered >= 2)
        #expect(await client.endReason == nil)
        await client.close()

        let (silent, _) = try await SSHHarness.connect(SSHHarness.behavior { $0.goesSilentAfterSignIn = true }) {
            $0.keepaliveInterval = .milliseconds(100)
            $0.keepaliveCountMax = 2
        }
        let start = clock.now
        #expect(await silent.waitUntilEnded() == .keepaliveTimeout)
        // About 0.3 s; the bound only catches a connection that never gives up.
        #expect(start.duration(to: clock.now) < .seconds(10))
    }

    @Test("A server that never answers fails the handshake within the timeout; time spent on the host key question doesn't count")
    func handshakeTimeout() async throws {
        let (mute, _) = await SSHHarness.connectError(SSHHarness.behavior { $0.staysMute = true }) { $0.handshakeTimeout = .milliseconds(300) }
        #expect(mute == .handshakeTimedOut(.milliseconds(300)))
        // The question takes twice the limit; the rest of the handshake has plenty of room, even on a busy machine.
        let slow = SlowVerifier(delay: .seconds(3))
        let (client, _) = try await SSHHarness.connect { configuration in
            configuration.handshakeTimeout = .milliseconds(1500)
            configuration.hostKeyVerifier = slow
        }
        #expect(await client.endReason == nil)
        await client.close()
    }

    @Test("Messages that break the protocol end the connection with a sentence instead of a crash")
    func protocolViolations() async throws {
        var unknownChannel = SSHWriter()
        unknownChannel.writeByte(SSHMessage.channelData)
        unknownChannel.writeUInt32(999)
        unknownChannel.writeString([1, 2, 3])
        var truncated = SSHWriter()
        truncated.writeByte(SSHMessage.channelWindowAdjust)
        truncated.writeByte(1)
        var disconnect = SSHWriter()
        disconnect.writeByte(SSHMessage.disconnect)
        disconnect.writeUInt32(11)
        disconnect.writeText("Too many\u{07} sessions")
        disconnect.writeText("")
        let cases: [([UInt8], SSHError)] = [
            (unknownChannel.bytes, .protocolViolation("it named channel 999, which isn’t open")),
            (truncated.bytes, .protocolViolation("the message ends early")),
            (disconnect.bytes, .disconnected("Too many sessions")),
        ]
        for (message, expected) in cases {
            let (client, server) = try await SSHHarness.connect()
            await server.sendRaw(message)
            #expect(await client.waitUntilEnded() == expected)
        }
        #expect(SSHError.disconnected("Too many sessions").databaseError(server: "bastion.example.com")
            == .connection(message: "The SSH server bastion.example.com closed the connection: Too many sessions."))
    }

    @Test("Closing says goodbye to the server, and later channel opens fail")
    func close() async throws {
        let (client, server) = try await SSHHarness.connect()
        await client.close()
        #expect(try await Live.eventually(within: .seconds(5)) { await server.disconnectReceived })
        await #expect(throws: SSHError.closedByClient) {
            _ = try await client.openDirectTCPIP(host: "db", port: 1, originatorHost: "127.0.0.1", originatorPort: 1)
        }
    }
}

/// Takes its time to answer, as a person reading the "trust this host key?" prompt does.
struct SlowVerifier: SSHHostKeyVerifier {
    var delay: Duration

    func verify(_ key: SSHHostKey, host: String, port: Int) async -> Bool {
        try? await Task.sleep(for: delay)
        return true
    }
}

extension TestSSHServer {
    /// Changes what the server sends from now on.
    func tamperOutgoing(_ change: @escaping @Sendable (_ offset: Int, _ chunk: inout [UInt8]) -> Void) {
        streamForTests.tamper.withLock { $0 = change }
    }
}
