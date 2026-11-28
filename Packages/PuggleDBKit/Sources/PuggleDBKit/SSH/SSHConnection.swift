import Foundation

/// How the client proves who it is to the SSH server. Printing or dumping it never shows the password or the key.
enum SSHCredential: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    case password(String)
    case privateKey(SSHPrivateKey)

    var description: String {
        switch self {
        case .password: "SSHCredential.password(\(ConnectionString.redactionMark))"
        case .privateKey(let key): "SSHCredential.privateKey(\(key.publicKey.typeDescription))"
        }
    }

    var debugDescription: String { description }

    var customMirror: Mirror { Mirror(self, children: ["description": description]) }
}

/// One SSH connection (RFC 4251–4254): the version exchange, key exchange with rekeying, the binary packet protocol,
/// user authentication, and the connection protocol's channels, each with its own flow control.
///
/// Until the first key exchange's host key has been checked and trusted, nothing is sent but the key exchange
/// itself. The server's KEXINIT is read before the client sends its own, so the client knows whether the server does
/// strict key exchange; without it, the ciphers and MACs open to the Terrapin attack are left out of the offer.
///
/// Keepalives: after `keepaliveInterval` without a packet from the server, a `keepalive@openssh.com` global request
/// that wants a reply is sent; when `keepaliveCountMax` of them in a row get no packet back, the connection fails as
/// dead. Rekeying: after 1 GiB or 2^31 packets in either direction, or whenever the server asks.
actor SSHConnection {
    struct Configuration: Sendable {
        /// The SSH server as the profile names it: what the host key verifier is asked about.
        var host: String
        var port: Int
        var username: String
        var credential: SSHCredential
        var hostKeyVerifier: (any SSHHostKeyVerifier)?
        /// The identification line without CR LF: "SSH-2.0-PuggleDB_1.2.0".
        var clientVersion: String
        var algorithms = SSHAlgorithmPreferences()
        /// Bounds each wait on the network during the handshake; the host key question isn't bounded.
        var handshakeTimeout: Duration?
        var keepaliveInterval: Duration = .seconds(30)
        var keepaliveCountMax = 3
        var rekeyBytes: UInt64 = 1 << 30
        var rekeyPackets: UInt64 = 1 << 31
        /// The window each channel offers the server, and the largest data packet it takes.
        var channelWindow: UInt32 = 2 * 1024 * 1024
        var channelMaximumPacket: UInt32 = 32 * 1024

        init(host: String, port: Int, username: String, credential: SSHCredential, hostKeyVerifier: (any SSHHostKeyVerifier)?, clientVersion: String) {
            self.host = host
            self.port = port
            self.username = username
            self.credential = credential
            self.hostKeyVerifier = hostKeyVerifier
            self.clientVersion = clientVersion
        }

        /// "bastion.example.com", or with the port when it isn't 22, for messages.
        var serverName: String {
            port == SSHSettings.defaultPort ? host : HostAddress(host: host, port: port).displayString
        }
    }

    /// Channel data written at once: what one packet carries.
    static let writeChunk = 32 * 1024
    /// Writers wait while more than this is queued to go out on the stream.
    static let sendBufferLimit = 4 * 1024 * 1024

    let configuration: Configuration
    private let stream: any SSHByteStream
    private var sealer = SSHPacketSealer()
    private var opener = SSHPacketOpener()
    private var serverVersion: [UInt8] = []
    private var hostKeyBlob: [UInt8]?
    /// The first key exchange's hash, which every later one keeps deriving keys from.
    private var sessionID: [UInt8]?
    private var strictKeyExchange = false
    /// What the server's `server-sig-algs` extension lists, when it sent one.
    private var serverSignatureAlgorithms: [String]?
    /// The client's KEXINIT payload while an exchange it started or joined hasn't reached the client's NEWKEYS.
    private var ourKeyExchangeInit: [UInt8]?
    private var isExchangingKeys = false
    /// Messages held back until the client's NEWKEYS.
    private var held: [[UInt8]] = []
    private var failure: SSHError?
    private var lastReceivedSequenceNumber: UInt32 = 0
    private var channels: [UInt32: Channel] = [:]
    private var nextChannelID: UInt32 = 0
    private var lastActivity = ContinuousClock.now
    private var unansweredKeepalives = 0
    private var keepaliveTask: Task<Void, Never>?
    private var closeWaiters: [CheckedContinuation<SSHError, Never>] = []
    private var timer: SSHHandshakeTimer?
    private(set) var hostKey: SSHHostKey?
    /// Key exchanges finished, the first one included.
    private(set) var completedKeyExchanges = 0

    private init(stream: any SSHByteStream, configuration: Configuration) {
        self.stream = stream
        self.configuration = configuration
    }

    /// Exchanges versions, runs the first key exchange (asking the verifier about the host key), signs in, and
    /// starts serving channels. Throws `SSHError`, or `CancellationError` when the task is cancelled.
    static func connect(over stream: any SSHByteStream, configuration: Configuration) async throws -> SSHConnection {
        let connection = SSHConnection(stream: stream, configuration: configuration)
        try await withTaskCancellationHandler {
            try await connection.handshake()
        } onCancel: {
            stream.close()
        }
        return connection
    }

    /// Why the connection ended, once it has.
    var endReason: SSHError? { failure }

    /// Waits until the connection ends, and says why.
    func waitUntilEnded() async -> SSHError {
        if let failure { return failure }
        return await withCheckedContinuation { closeWaiters.append($0) }
    }

    /// Ends the connection: DISCONNECT goes to the server, and every channel ends.
    func close() {
        fail(.closedByClient)
    }

    // MARK: Handshake

    private func handshake() async throws {
        let timer = configuration.handshakeTimeout.map { SSHHandshakeTimer(limit: $0, stream: stream) }
        self.timer = timer
        defer {
            timer?.stop()
            self.timer = nil
        }
        do {
            try await exchangeVersions()
            try await firstKeyExchange()
            try await authenticate()
        } catch {
            let mapped = timer?.hasExpired == true ? .handshakeTimedOut(timer?.limit ?? .zero) : Self.sshError(error)
            fail(mapped)
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw mapped
        }
        lastActivity = .now
        let loop = Task { await self.runEventLoop() }
        _ = loop
        startKeepalive()
    }

    /// RFC 4253, section 4.2: send our line, then read the server's, skipping any lines it sends before it.
    private func exchangeVersions() async throws {
        stream.send(Array((configuration.clientVersion + "\r\n").utf8))
        var buffer: [UInt8] = []
        var otherLines = 0
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                var line = Array(buffer[..<newline])
                buffer.removeSubrange(...newline)
                if line.last == 0x0D { line.removeLast() }
                if line.starts(with: Array("SSH-".utf8)) {
                    guard line.count <= 253 else { throw SSHError.protocolViolation("its version line is too long") }
                    guard line.starts(with: Array("SSH-2.0-".utf8)) || line.starts(with: Array("SSH-1.99-".utf8)) else { throw SSHError.notSSH }
                    serverVersion = line
                    opener.append(buffer)
                    return
                }
                otherLines += 1
                guard otherLines <= 1024 else { throw SSHError.notSSH }
                continue
            }
            guard buffer.count <= 8192 else { throw SSHError.notSSH }
            buffer += try await receiveBytes()
        }
    }

    /// The first key exchange: the server's KEXINIT must come first (with strict key exchange, nothing at all may
    /// come before it), and the client answers with an offer that depends on whether the server does strict key
    /// exchange.
    private func firstKeyExchange() async throws {
        var sawOtherMessage = false
        var serverInit: [UInt8]?
        while serverInit == nil {
            let payload = try await readPacket()
            switch payload[0] {
            case SSHMessage.keyExchangeInit: serverInit = payload
            case SSHMessage.ignore, SSHMessage.debug: sawOtherMessage = true
            case SSHMessage.disconnect: throw Self.disconnectError(payload)
            default: throw SSHError.protocolViolation("it sent \(Self.name(payload[0])) before the key exchange")
            }
        }
        guard let serverInit else { return }
        let parsed = try SSHKeyExchangeInit(payload: serverInit)
        strictKeyExchange = parsed.keyExchange.contains(SSHAlgorithmPreferences.strictKeyExchangeServer)
        if strictKeyExchange, sawOtherMessage { throw SSHError.strictKeyExchangeViolation("a message before its KEXINIT") }
        try await runKeyExchange(serverInit: serverInit, initial: true)
    }

    // MARK: Key exchange

    /// Sends the client's KEXINIT, after which other messages wait until its NEWKEYS.
    private func sendKeyExchangeInit(initial: Bool) {
        let payload = configuration.algorithms.keyExchangeInit(initial: initial, strict: strictKeyExchange).payload
        ourKeyExchangeInit = payload
        stream.send(sealer.seal(payload))
    }

    /// One key exchange (RFC 4253 sections 7–8; RFC 5656 and 8731 for the elliptic curves), from the server's
    /// KEXINIT to both NEWKEYS. The first one makes the session ID and asks the verifier about the host key; later
    /// ones require the same host key.
    private func runKeyExchange(serverInit: [UInt8], initial: Bool) async throws {
        isExchangingKeys = true
        defer { isExchangingKeys = false }
        if ourKeyExchangeInit == nil { sendKeyExchangeInit(initial: initial) }
        guard let clientInit = ourKeyExchangeInit else { return }
        let negotiated = try SSHNegotiatedAlgorithms(client: try SSHKeyExchangeInit(payload: clientInit), server: try SSHKeyExchangeInit(payload: serverInit))
        var ignoresGuess = negotiated.ignoresGuessedPacket
        let method = negotiated.keyExchange
        let agreement = method.makeAgreement()
        let clientValue = agreement.publicValue
        var initMessage = SSHWriter()
        initMessage.writeByte(SSHMessage.keyExchangeClientValue)
        if method.usesMPInts { initMessage.writePositiveMPInt(clientValue) } else { initMessage.writeString(clientValue) }
        stream.send(sealer.seal(initMessage.bytes))

        let reply = try await readKeyExchangeMessage(SSHMessage.keyExchangeReply, initial: initial, ignoresGuess: &ignoresGuess)
        var reader = SSHReader(reply, offset: 1)
        let serverHostKey = try reader.readString()
        let serverValue = method.usesMPInts ? try reader.readPositiveMPInt() : try reader.readString()
        let signature = try reader.readString()
        try reader.expectEnd()

        let secret = try agreement.sharedSecret(with: serverValue)
        var encodedSecret = SSHWriter()
        encodedSecret.writePositiveMPInt(secret)
        var hashed = SSHWriter()
        hashed.writeString(Array(configuration.clientVersion.utf8))
        hashed.writeString(serverVersion)
        hashed.writeString(clientInit)
        hashed.writeString(serverInit)
        hashed.writeString(serverHostKey)
        if method.usesMPInts {
            hashed.writePositiveMPInt(clientValue)
            hashed.writePositiveMPInt(serverValue)
        } else {
            hashed.writeString(clientValue)
            hashed.writeString(serverValue)
        }
        hashed.writeRaw(encodedSecret.bytes)
        let exchangeHash = method.hash.digest(hashed.bytes)

        let publicKey: SSHPublicKey
        do {
            publicKey = try SSHPublicKey(blob: serverHostKey)
        } catch {
            throw SSHError.unusableHostKey(Self.describe(error))
        }
        guard publicKey.keyType == SSHPublicKey.keyType(forSignatureAlgorithm: negotiated.hostKey) else {
            throw SSHError.unusableHostKey("it’s an \(publicKey.keyType) key, but the server agreed to sign with \(negotiated.hostKey)")
        }
        guard publicKey.isValidSignature(signature, for: exchangeHash, algorithm: negotiated.hostKey) else { throw SSHError.hostKeySignatureInvalid }
        if initial {
            let key = SSHHostKey(algorithm: negotiated.hostKey, data: Data(serverHostKey))
            try await askAboutHostKey(key)
            hostKey = key
            hostKeyBlob = serverHostKey
            sessionID = exchangeHash
        } else if serverHostKey != hostKeyBlob {
            throw SSHError.hostKeyChanged
        }

        guard let sessionID else { return }
        let result = SSHExchangeResult(sharedSecret: encodedSecret.bytes, exchangeHash: exchangeHash, hash: method.hash)
        func protection(_ cipher: SSHCipher, _ mac: SSHMAC?, iv: Unicode.Scalar, key: Unicode.Scalar, integrity: Unicode.Scalar) throws -> SSHPacketProtection {
            try SSHPacketProtection(
                cipher: cipher, mac: mac,
                key: result.deriveKey(key, sessionID: sessionID, length: cipher.keySize),
                iv: result.deriveKey(iv, sessionID: sessionID, length: cipher.ivSize),
                macKey: mac.map { result.deriveKey(integrity, sessionID: sessionID, length: $0.keySize) } ?? []
            )
        }
        let outgoing = try protection(negotiated.cipherClientToServer, negotiated.macClientToServer, iv: "A", key: "C", integrity: "E")
        let incoming = try protection(negotiated.cipherServerToClient, negotiated.macServerToClient, iv: "B", key: "D", integrity: "F")

        stream.send(sealer.seal([SSHMessage.newKeys]))
        sealer.switchProtection(to: outgoing, resettingSequenceNumber: strictKeyExchange)
        ourKeyExchangeInit = nil
        let waiting = held
        held = []
        for payload in waiting { stream.send(sealer.seal(payload)) }

        let newKeys = try await readKeyExchangeMessage(SSHMessage.newKeys, initial: initial, ignoresGuess: &ignoresGuess)
        guard newKeys.count == 1 else { throw SSHError.protocolViolation("its NEWKEYS message has bytes after it") }
        opener.switchProtection(to: incoming, resettingSequenceNumber: strictKeyExchange)
        completedKeyExchanges += 1
    }

    /// The next message of the exchange. Transport messages in between are skipped, except during a strict first
    /// exchange, which allows nothing unexpected; anything else ends the connection.
    private func readKeyExchangeMessage(_ expected: UInt8, initial: Bool, ignoresGuess: inout Bool) async throws -> [UInt8] {
        let strict = initial && strictKeyExchange
        while true {
            let payload = try await readPacket()
            let type = payload[0]
            if ignoresGuess, (30...49).contains(type) {
                ignoresGuess = false
                continue
            }
            if type == expected { return payload }
            if type == SSHMessage.disconnect { throw Self.disconnectError(payload) }
            if strict { throw SSHError.strictKeyExchangeViolation(Self.name(type)) }
            if type == SSHMessage.ignore || type == SSHMessage.debug || type == SSHMessage.unimplemented { continue }
            throw SSHError.protocolViolation("it sent \(Self.name(type)) in the middle of a key exchange")
        }
    }

    /// Asks the verifier whether to trust `key`. The handshake timeout stops meanwhile: the person may take a while.
    private func askAboutHostKey(_ key: SSHHostKey) async throws {
        guard let verifier = configuration.hostKeyVerifier else { throw SSHError.noHostKeyVerifier }
        timer?.pause()
        let trusted = await verifier.verify(key, host: configuration.host, port: configuration.port)
        timer?.restart()
        try Task.checkCancellation()
        guard trusted else { throw SSHError.hostKeyNotTrusted(key) }
    }

    /// Whether the keys have carried enough to be renewed.
    private var needsNewKeys: Bool {
        guard sessionID != nil, !isExchangingKeys, ourKeyExchangeInit == nil, failure == nil else { return false }
        let bytes = configuration.rekeyBytes, packets = configuration.rekeyPackets
        return sealer.bytesWithKeys >= bytes || sealer.packetsWithKeys >= packets || opener.bytesWithKeys >= bytes || opener.packetsWithKeys >= packets
    }

    // MARK: Packets

    /// Encrypts and queues one message. Between the client's KEXINIT and its NEWKEYS, messages that aren't part of
    /// the key exchange wait, as RFC 4253 section 7.1 requires.
    private func sendPacket(_ payload: [UInt8]) throws {
        if let failure { throw failure }
        if ourKeyExchangeInit != nil, !SSHMessage.belongsToKeyExchange(payload[0]) {
            held.append(payload)
            return
        }
        stream.send(sealer.seal(payload))
        if needsNewKeys { sendKeyExchangeInit(initial: false) }
    }

    /// The next message's payload, reading from the stream as needed.
    private func readPacket() async throws -> [UInt8] {
        while true {
            let payload: [UInt8]?
            do {
                payload = try opener.next()
            } catch {
                throw Self.packetError(error)
            }
            if let payload {
                lastActivity = .now
                unansweredKeepalives = 0
                lastReceivedSequenceNumber = opener.sequenceNumber &- 1
                if needsNewKeys { sendKeyExchangeInit(initial: false) }
                return payload
            }
            opener.append(try await receiveBytes())
        }
    }

    private func receiveBytes() async throws -> [UInt8] {
        if let failure { throw failure }
        do {
            return try await stream.receive()
        } catch let error as DatabaseError {
            if let failure { throw failure }
            throw SSHError.transport(error)
        }
    }

    // MARK: Authentication

    /// RFC 4252: the ssh-userauth service, then "none" to learn the server's methods, then the profile's
    /// credential: a password (with keyboard-interactive when that's the only way the server takes it), or a key.
    private func authenticate() async throws {
        var service = SSHWriter()
        service.writeByte(SSHMessage.serviceRequest)
        service.writeText("ssh-userauth")
        try sendPacket(service.bytes)
        let accept = try await nextAuthenticationMessage()
        guard accept[0] == SSHMessage.serviceAccept else { throw SSHError.protocolViolation("it didn’t start the sign-in service") }

        try sendPacket(authenticationRequest(method: "none").bytes)
        let reply = try await nextAuthenticationMessage()
        if reply[0] == SSHMessage.userAuthSuccess { return }
        let (methods, _) = try Self.authenticationFailure(reply)
        switch configuration.credential {
        case .password(let password):
            if methods.contains("password") {
                try await signIn(password: password)
            } else if methods.contains("keyboard-interactive") {
                try await signInInteractively(password: password)
            } else {
                throw SSHError.authenticationMethodsUnavailable(user: configuration.username, offered: methods, have: "a password")
            }
        case .privateKey(let key):
            guard methods.contains("publickey") else {
                throw SSHError.authenticationMethodsUnavailable(user: configuration.username, offered: methods, have: "a key")
            }
            try await signIn(key: key)
        }
    }

    private func signIn(password: String) async throws {
        var request = authenticationRequest(method: "password")
        request.writeBool(false)
        request.writeText(password)
        try sendPacket(request.bytes)
        let reply = try await nextAuthenticationMessage()
        switch reply[0] {
        case SSHMessage.userAuthSuccess:
            return
        case SSHMessage.userAuthFailure:
            let (remaining, partial) = try Self.authenticationFailure(reply)
            if partial { throw SSHError.additionalAuthenticationRequired(user: configuration.username, remaining: remaining) }
            throw SSHError.passwordRefused(user: configuration.username)
        case SSHMessage.userAuthMethodSpecific:
            throw SSHError.passwordChangeRequired(user: configuration.username)
        default:
            throw SSHError.protocolViolation("it answered the password with \(Self.name(reply[0]))")
        }
    }

    /// RFC 4256, answering one hidden prompt with the password (and empty rounds with nothing). A second password
    /// prompt means the first was wrong; other prompts (a one-time code) can't be answered.
    private func signInInteractively(password: String) async throws {
        var request = authenticationRequest(method: "keyboard-interactive")
        request.writeText("")
        request.writeText("")
        try sendPacket(request.bytes)
        var answered = false
        for _ in 0..<8 {
            let reply = try await nextAuthenticationMessage()
            switch reply[0] {
            case SSHMessage.userAuthSuccess:
                return
            case SSHMessage.userAuthFailure:
                let (remaining, partial) = try Self.authenticationFailure(reply)
                if partial { throw SSHError.additionalAuthenticationRequired(user: configuration.username, remaining: remaining) }
                throw SSHError.passwordRefused(user: configuration.username)
            case SSHMessage.userAuthMethodSpecific:
                var reader = SSHReader(reply, offset: 1)
                _ = try reader.readString() // Name.
                _ = try reader.readString() // Instruction.
                _ = try reader.readString() // Language.
                let count = try reader.readUInt32()
                guard count <= 16 else { throw SSHError.protocolViolation("it asked \(count) questions at once") }
                var prompts: [(text: String, echo: Bool)] = []
                for _ in 0..<count {
                    prompts.append((String(decoding: try reader.readString(), as: UTF8.self), try reader.readBool()))
                }
                var response = SSHWriter()
                response.writeByte(SSHMessage.userAuthInfoResponse)
                if prompts.isEmpty {
                    response.writeUInt32(0)
                } else if prompts.count == 1, !prompts[0].echo {
                    guard !answered else { throw SSHError.passwordRefused(user: configuration.username) }
                    response.writeUInt32(1)
                    response.writeText(password)
                    answered = true
                } else {
                    throw SSHError.unanswerablePrompt(SSHError.sanitized(prompts.map(\.text).joined(separator: " ")))
                }
                try sendPacket(response.bytes)
            default:
                throw SSHError.protocolViolation("it answered keyboard-interactive sign-in with \(Self.name(reply[0]))")
            }
        }
        throw SSHError.protocolViolation("its keyboard-interactive sign-in didn’t end")
    }

    /// RFC 4252 section 7: the signature covers the session ID and the request. RSA keys sign with SHA-512 or
    /// SHA-256, the ones the server's `server-sig-algs` lists (both in turn when it sent none); never SHA-1.
    private func signIn(key: SSHPrivateKey) async throws {
        let algorithms = signatureAlgorithms(for: key.publicKey)
        guard !algorithms.isEmpty, let sessionID else {
            throw SSHError.authenticationMethodsUnavailable(user: configuration.username, offered: ["RSA keys with SHA-1 signatures"], have: "an RSA key signing with SHA-2")
        }
        let blob = key.publicKey.blob
        for algorithm in algorithms {
            var signed = SSHWriter()
            signed.writeString(sessionID)
            signed.writeByte(SSHMessage.userAuthRequest)
            signed.writeText(configuration.username)
            signed.writeText("ssh-connection")
            signed.writeText("publickey")
            signed.writeBool(true)
            signed.writeText(algorithm)
            signed.writeString(blob)
            let signature: [UInt8]
            do {
                signature = try key.signatureBlob(for: signed.bytes, algorithm: algorithm)
            } catch {
                throw SSHError.keyFile(.damaged("it couldn’t sign"))
            }
            var request = authenticationRequest(method: "publickey")
            request.writeBool(true)
            request.writeText(algorithm)
            request.writeString(blob)
            request.writeString(signature)
            try sendPacket(request.bytes)
            let reply = try await nextAuthenticationMessage()
            switch reply[0] {
            case SSHMessage.userAuthSuccess:
                return
            case SSHMessage.userAuthFailure:
                let (remaining, partial) = try Self.authenticationFailure(reply)
                if partial { throw SSHError.additionalAuthenticationRequired(user: configuration.username, remaining: remaining) }
                guard remaining.contains("publickey") else { break }
            default:
                throw SSHError.protocolViolation("it answered the key with \(Self.name(reply[0]))")
            }
        }
        let fingerprint = SSHHostKey(algorithm: key.publicKey.keyType, data: Data(blob)).fingerprint
        throw SSHError.keyRefused(user: configuration.username, key: "\(key.publicKey.typeDescription) \(fingerprint)")
    }

    private func signatureAlgorithms(for key: SSHPublicKey) -> [String] {
        guard case .rsa = key, let listed = serverSignatureAlgorithms else { return key.signatureAlgorithms }
        return key.signatureAlgorithms.filter(listed.contains)
    }

    private func authenticationRequest(method: String) -> SSHWriter {
        var request = SSHWriter()
        request.writeByte(SSHMessage.userAuthRequest)
        request.writeText(configuration.username)
        request.writeText("ssh-connection")
        request.writeText(method)
        return request
    }

    /// The next message during sign-in, past the ones any time allows: banners, extension info, keepalive
    /// requests, a key exchange the server starts.
    private func nextAuthenticationMessage() async throws -> [UInt8] {
        while true {
            let payload = try await readPacket()
            if try await handleTransportMessage(payload) { continue }
            if payload[0] == SSHMessage.userAuthBanner { continue }
            return payload
        }
    }

    /// The methods that can continue, and whether the last one succeeded partly.
    private static func authenticationFailure(_ payload: [UInt8]) throws -> ([String], Bool) {
        guard payload[0] == SSHMessage.userAuthFailure else { throw SSHError.protocolViolation("it answered the sign-in with \(name(payload[0]))") }
        var reader = SSHReader(payload, offset: 1)
        let methods = try reader.readNameList()
        let partial = try reader.readBool()
        return (methods, partial)
    }

    // MARK: Serving

    /// Reads and handles messages until the connection ends.
    private func runEventLoop() async {
        while failure == nil {
            do {
                let payload = try await readPacket()
                try await handle(payload)
            } catch {
                fail(Self.sshError(error))
            }
        }
    }

    /// Messages that may come at any time. Returns false for the ones the caller handles.
    private func handleTransportMessage(_ payload: [UInt8]) async throws -> Bool {
        var reader = SSHReader(payload, offset: 1)
        switch payload[0] {
        case SSHMessage.disconnect:
            throw Self.disconnectError(payload)
        case SSHMessage.ignore, SSHMessage.debug, SSHMessage.unimplemented:
            return true
        case SSHMessage.extensionInfo:
            try readExtensionInfo(&reader)
            return true
        case SSHMessage.keyExchangeInit:
            try await runKeyExchange(serverInit: payload, initial: false)
            return true
        case SSHMessage.globalRequest:
            _ = try reader.readString()
            if try reader.readBool() { try sendPacket([SSHMessage.requestFailure]) }
            return true
        case SSHMessage.requestSuccess, SSHMessage.requestFailure:
            // Answers to keepalives; any packet already counts as a sign of life.
            return true
        default:
            return false
        }
    }

    private func handle(_ payload: [UInt8]) async throws {
        if try await handleTransportMessage(payload) { return }
        var reader = SSHReader(payload, offset: 1)
        switch payload[0] {
        case SSHMessage.userAuthBanner, SSHMessage.channelSuccess, SSHMessage.channelFailure:
            return
        case SSHMessage.channelOpen:
            try refuseChannelOpen(&reader)
        case SSHMessage.channelOpenConfirmation:
            try channelOpenConfirmed(&reader)
        case SSHMessage.channelOpenFailure:
            try channelOpenFailed(&reader)
        case SSHMessage.channelWindowAdjust:
            try windowAdjusted(&reader)
        case SSHMessage.channelData:
            try receivedData(&reader, extended: false)
        case SSHMessage.channelExtendedData:
            try receivedData(&reader, extended: true)
        case SSHMessage.channelEOF:
            try receivedEOF(&reader)
        case SSHMessage.channelClose:
            try receivedClose(&reader)
        case SSHMessage.channelRequest:
            try answerChannelRequest(&reader)
        default:
            var unimplemented = SSHWriter()
            unimplemented.writeByte(SSHMessage.unimplemented)
            unimplemented.writeUInt32(lastReceivedSequenceNumber)
            try sendPacket(unimplemented.bytes)
        }
    }

    /// RFC 8308: notes `server-sig-algs`, which says which signature algorithms sign-in accepts.
    private func readExtensionInfo(_ reader: inout SSHReader) throws {
        let count = try reader.readUInt32()
        guard count <= 1024 else { throw SSHError.protocolViolation("it sent \(count) extensions") }
        for _ in 0..<count {
            let name = String(decoding: try reader.readString(), as: UTF8.self)
            let value = try reader.readString()
            if name == "server-sig-algs" {
                serverSignatureAlgorithms = String(decoding: value, as: UTF8.self).split(separator: ",").map(String.init)
            }
        }
    }

    private func startKeepalive() {
        let interval = configuration.keepaliveInterval
        keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, await self.keepaliveTick() else { return }
            }
        }
    }

    /// Sends a keepalive when the server has been quiet for an interval; fails the connection once too many in a
    /// row went unanswered. Returns false once the connection is over.
    private func keepaliveTick() -> Bool {
        guard failure == nil else { return false }
        guard lastActivity.duration(to: .now) >= configuration.keepaliveInterval else { return true }
        guard unansweredKeepalives < configuration.keepaliveCountMax else {
            fail(.keepaliveTimeout)
            return false
        }
        unansweredKeepalives += 1
        var request = SSHWriter()
        request.writeByte(SSHMessage.globalRequest)
        request.writeText("keepalive@openssh.com")
        request.writeBool(true)
        try? sendPacket(request.bytes)
        return true
    }

    // MARK: Channels

    private struct Channel {
        var remoteID: UInt32 = 0
        var isOpen = false
        var opening: CheckedContinuation<Void, any Error>?
        /// Its opener stopped waiting; it's closed as soon as the server confirms it.
        var isAbandoned = false
        var remoteWindow: UInt64 = 0
        var remoteMaximumPacket = 0
        /// What the server may still send.
        var localWindow: UInt64
        /// Delivered and read since the last window adjustment.
        var consumed: UInt64 = 0
        var sentEOF = false
        var receivedEOF = false
        var sentClose = false
        var receivedClose = false
        let inbound: AsyncThrowingStream<[UInt8], any Error>.Continuation
        var windowWaiters: [CheckedContinuation<Void, any Error>] = []
    }

    /// Opens a `direct-tcpip` channel (RFC 4254, section 7.2): the server connects to `host:port` and carries the
    /// connection. `originatorHost:originatorPort` is where the connection comes from on this Mac.
    func openDirectTCPIP(host: String, port: Int, originatorHost: String, originatorPort: Int) async throws -> SSHChannel {
        if let failure { throw failure }
        let id = nextChannelID
        nextChannelID &+= 1
        let (inbound, continuation) = AsyncThrowingStream<[UInt8], any Error>.makeStream()
        channels[id] = Channel(localWindow: UInt64(configuration.channelWindow), inbound: continuation)
        var message = SSHWriter()
        message.writeByte(SSHMessage.channelOpen)
        message.writeText("direct-tcpip")
        message.writeUInt32(id)
        message.writeUInt32(configuration.channelWindow)
        message.writeUInt32(configuration.channelMaximumPacket)
        message.writeText(host)
        message.writeUInt32(UInt32(clamping: port))
        message.writeText(originatorHost)
        message.writeUInt32(UInt32(clamping: originatorPort))
        do {
            try sendPacket(message.bytes)
        } catch {
            channels[id] = nil
            throw error
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, any Error>) in
                guard channels[id] != nil, failure == nil else {
                    waiter.resume(throwing: failure ?? SSHError.closedByClient)
                    return
                }
                channels[id]?.opening = waiter
            }
        } onCancel: {
            Task { await self.abandonOpening(id) }
        }
        return SSHChannel(id: id, connection: self, inbound: inbound)
    }

    private func abandonOpening(_ id: UInt32) {
        guard let waiter = channels[id]?.opening else { return }
        channels[id]?.opening = nil
        channels[id]?.isAbandoned = true
        waiter.resume(throwing: CancellationError())
    }

    private func channelOpenConfirmed(_ reader: inout SSHReader) throws {
        let id = try reader.readUInt32()
        let remoteID = try reader.readUInt32()
        let window = try reader.readUInt32()
        let maximumPacket = try reader.readUInt32()
        guard var channel = channels[id], !channel.isOpen, channel.opening != nil || channel.isAbandoned else {
            throw SSHError.protocolViolation("it confirmed a channel that wasn’t being opened")
        }
        guard maximumPacket > 0 else { throw SSHError.protocolViolation("it offered a channel with a maximum packet size of 0") }
        channel.isOpen = true
        channel.remoteID = remoteID
        channel.remoteWindow = UInt64(window)
        channel.remoteMaximumPacket = Int(maximumPacket)
        let waiter = channel.opening
        channel.opening = nil
        channels[id] = channel
        if channel.isAbandoned {
            closeChannel(id)
        } else {
            waiter?.resume()
        }
    }

    private func channelOpenFailed(_ reader: inout SSHReader) throws {
        let id = try reader.readUInt32()
        let reason = try reader.readUInt32()
        let description = String(decoding: try reader.readString(), as: UTF8.self)
        guard let channel = channels[id], !channel.isOpen else { throw SSHError.protocolViolation("it refused a channel that wasn’t being opened") }
        channels[id] = nil
        channel.inbound.finish()
        channel.opening?.resume(throwing: SSHChannelOpenFailure(reason: reason, description: SSHError.sanitized(description)))
    }

    /// The server's own channels (forwarded ports, agents) are never asked for, so they're refused.
    private func refuseChannelOpen(_ reader: inout SSHReader) throws {
        _ = try reader.readString()
        let senderID = try reader.readUInt32()
        var refusal = SSHWriter()
        refusal.writeByte(SSHMessage.channelOpenFailure)
        refusal.writeUInt32(senderID)
        refusal.writeUInt32(1) // SSH_OPEN_ADMINISTRATIVELY_PROHIBITED
        refusal.writeText("PuggleDB doesn’t accept channels from the server.")
        refusal.writeText("")
        try sendPacket(refusal.bytes)
    }

    private func windowAdjusted(_ reader: inout SSHReader) throws {
        let id = try reader.readUInt32()
        let bytes = try reader.readUInt32()
        guard var channel = try openChannel(id) else { return }
        // RFC 4254 section 5.2: the window must not grow past 2^32 - 1.
        guard channel.remoteWindow + UInt64(bytes) <= UInt64(UInt32.max) else { throw SSHError.protocolViolation("it grew a channel’s window past 4 GiB") }
        channel.remoteWindow += UInt64(bytes)
        let waiters = channel.windowWaiters
        channel.windowWaiters = []
        channels[id] = channel
        for waiter in waiters { waiter.resume() }
    }

    private func receivedData(_ reader: inout SSHReader, extended: Bool) throws {
        let id = try reader.readUInt32()
        if extended { _ = try reader.readUInt32() }
        let data = try reader.readString()
        try reader.expectEnd()
        guard var channel = try openChannel(id) else { return }
        guard !channel.receivedEOF else { throw SSHError.protocolViolation("it sent data after the end of a channel") }
        guard data.count <= Int(configuration.channelMaximumPacket), UInt64(data.count) <= channel.localWindow else {
            throw SSHError.protocolViolation("it sent more data than the channel’s window allows")
        }
        channel.localWindow -= UInt64(data.count)
        channels[id] = channel
        if extended || channel.sentClose {
            // Not delivered: a direct-tcpip channel has no second stream, and a closing one has no reader.
            if !channel.sentClose { consumed(data.count, on: id) }
        } else {
            channel.inbound.yield(data)
        }
    }

    private func receivedEOF(_ reader: inout SSHReader) throws {
        let id = try reader.readUInt32()
        guard var channel = try openChannel(id) else { return }
        channel.receivedEOF = true
        channels[id] = channel
        channel.inbound.finish()
    }

    private func receivedClose(_ reader: inout SSHReader) throws {
        let id = try reader.readUInt32()
        guard var channel = try openChannel(id) else { return }
        channel.receivedClose = true
        if !channel.sentClose {
            channel.sentClose = true
            var close = SSHWriter()
            close.writeByte(SSHMessage.channelClose)
            close.writeUInt32(channel.remoteID)
            try sendPacket(close.bytes)
        }
        channels[id] = nil
        channel.inbound.finish()
        for waiter in channel.windowWaiters { waiter.resume(throwing: SSHChannelClosed()) }
    }

    private func answerChannelRequest(_ reader: inout SSHReader) throws {
        let id = try reader.readUInt32()
        _ = try reader.readString()
        let wantsReply = try reader.readBool()
        guard let channel = try openChannel(id), wantsReply, !channel.sentClose else { return }
        var failure = SSHWriter()
        failure.writeByte(SSHMessage.channelFailure)
        failure.writeUInt32(channel.remoteID)
        try sendPacket(failure.bytes)
    }

    /// The open channel a server message names. A channel the server never had is a protocol violation.
    private func openChannel(_ id: UInt32) throws -> Channel? {
        guard let channel = channels[id], channel.isOpen else { throw SSHError.protocolViolation("it named channel \(id), which isn’t open") }
        return channel
    }

    /// Sends `data` on a channel, in packets no larger than the server takes, waiting for its window as needed.
    func write(_ data: [UInt8], to id: UInt32) async throws {
        var offset = 0
        while offset < data.count {
            if let failure { throw failure }
            guard let channel = channels[id], channel.isOpen, !channel.sentEOF, !channel.sentClose, !channel.receivedClose else { throw SSHChannelClosed() }
            if channel.remoteWindow == 0 {
                try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, any Error>) in
                    if channels[id] != nil, failure == nil {
                        channels[id]?.windowWaiters.append(waiter)
                    } else {
                        waiter.resume(throwing: failure ?? SSHChannelClosed())
                    }
                }
                continue
            }
            await stream.waitForSendCapacity(limit: Self.sendBufferLimit)
            if let failure { throw failure }
            guard let current = channels[id], current.isOpen, !current.sentClose, current.remoteWindow > 0 else { continue }
            let count = min(data.count - offset, Int(min(current.remoteWindow, UInt64(current.remoteMaximumPacket))), Self.writeChunk)
            var message = SSHWriter(reservingCapacity: count + 9)
            message.writeByte(SSHMessage.channelData)
            message.writeUInt32(current.remoteID)
            message.writeString(data[offset..<offset + count])
            try sendPacket(message.bytes)
            channels[id]?.remoteWindow -= UInt64(count)
            offset += count
        }
    }

    /// The reader took `count` bytes: once half the window is used up, the server may send that much more.
    func consumed(_ count: Int, on id: UInt32) {
        guard var channel = channels[id], channel.isOpen, !channel.sentClose else { return }
        channel.consumed += UInt64(count)
        if channel.consumed >= UInt64(configuration.channelWindow / 2) {
            var adjust = SSHWriter()
            adjust.writeByte(SSHMessage.channelWindowAdjust)
            adjust.writeUInt32(channel.remoteID)
            adjust.writeUInt32(UInt32(clamping: channel.consumed))
            channel.localWindow += channel.consumed
            channel.consumed = 0
            try? sendPacket(adjust.bytes)
        }
        channels[id] = channel
    }

    /// No more data will be written to the channel.
    func sendEOF(_ id: UInt32) {
        guard var channel = channels[id], channel.isOpen, !channel.sentEOF, !channel.sentClose else { return }
        channel.sentEOF = true
        channels[id] = channel
        var eof = SSHWriter()
        eof.writeByte(SSHMessage.channelEOF)
        eof.writeUInt32(channel.remoteID)
        try? sendPacket(eof.bytes)
    }

    /// Closes the channel from this side; it's forgotten once the server's CLOSE arrives too.
    func closeChannel(_ id: UInt32) {
        guard var channel = channels[id] else { return }
        guard channel.isOpen else {
            channel.isAbandoned = true
            channels[id] = channel
            return
        }
        if !channel.sentClose {
            channel.sentClose = true
            var close = SSHWriter()
            close.writeByte(SSHMessage.channelClose)
            close.writeUInt32(channel.remoteID)
            try? sendPacket(close.bytes)
        }
        let waiters = channel.windowWaiters
        channel.windowWaiters = []
        channels[id] = channel.receivedClose ? nil : channel
        channel.inbound.finish()
        for waiter in waiters { waiter.resume(throwing: SSHChannelClosed()) }
    }

    /// Open channels, for tests.
    var channelCount: Int { channels.count }

    // MARK: Ending

    /// Ends the connection with `error`: DISCONNECT goes out when the stream may still carry it, everything waiting
    /// fails, and every channel's reader gets the error.
    func fail(_ error: SSHError) {
        guard failure == nil else { return }
        failure = error
        keepaliveTask?.cancel()
        if let reason = Self.disconnectReason(for: error) {
            var message = SSHWriter()
            message.writeByte(SSHMessage.disconnect)
            message.writeUInt32(reason)
            message.writeText(error == .closedByClient ? "Closed by PuggleDB" : "PuggleDB closed the connection")
            message.writeText("")
            stream.send(sealer.seal(message.bytes))
            stream.closeAfterSending()
        } else {
            stream.close()
        }
        let ending = channels
        channels = [:]
        held = []
        for channel in ending.values {
            channel.opening?.resume(throwing: error)
            channel.inbound.finish(throwing: error)
            for waiter in channel.windowWaiters { waiter.resume(throwing: error) }
        }
        let waiters = closeWaiters
        closeWaiters = []
        for waiter in waiters { waiter.resume(returning: error) }
    }

    /// The DISCONNECT reason for ending the connection this way, or nil when the stream is gone or the server ended it.
    private static func disconnectReason(for error: SSHError) -> UInt32? {
        switch error {
        case .transport, .disconnected, .keepaliveTimeout, .handshakeTimedOut, .notSSH: nil
        case .integrityFailure: SSHDisconnectReason.macError
        case .noCommonAlgorithm, .hostKeySignatureInvalid, .unusableHostKey: SSHDisconnectReason.keyExchangeFailed
        case .hostKeyNotTrusted, .noHostKeyVerifier, .hostKeyChanged: SSHDisconnectReason.hostKeyNotVerifiable
        case .passwordRefused, .keyRefused, .passwordChangeRequired, .authenticationMethodsUnavailable, .additionalAuthenticationRequired,
             .unanswerablePrompt, .keyFile, .missingSecret: SSHDisconnectReason.noMoreAuthMethodsAvailable
        case .closedByClient, .channelOpenFailed: SSHDisconnectReason.byApplication
        case .protocolViolation, .strictKeyExchangeViolation: SSHDisconnectReason.protocolError
        }
    }

    // MARK: Errors

    static func sshError(_ error: any Error) -> SSHError {
        switch error {
        case let error as SSHError: error
        case let error as SSHWireError: .protocolViolation(error.description)
        case let error as SSHKeyExchangeError: .protocolViolation(error == .degenerateSecret ? "its key exchange value made a degenerate secret" : "its key exchange value isn’t valid")
        case let error as SSHPacketError: packetError(error)
        case let error as DatabaseError: .transport(error)
        case is CancellationError: .closedByClient
        default: .protocolViolation(error.localizedDescription)
        }
    }

    private static func packetError(_ error: any Error) -> SSHError {
        switch error as? SSHPacketError {
        case .integrityFailure?: .integrityFailure
        case .invalidLength(let length)?: .protocolViolation("it sent a packet of \(length) bytes")
        case .invalidPadding?: .protocolViolation("a packet’s padding is invalid")
        case .emptyPacket?: .protocolViolation("it sent an empty packet")
        case nil: sshError(error)
        }
    }

    private static func describe(_ error: SSHKeyError) -> String {
        switch error {
        case .malformed(let detail): detail
        case .unsupportedType(let type): "PuggleDB doesn’t check \(type) keys"
        case .weakRSA(let bits): "it’s a \(bits)-bit RSA key, which is too weak to trust"
        case .oversizedRSA(let bits): "it’s a \(bits)-bit RSA key, larger than PuggleDB checks"
        }
    }

    private static func disconnectError(_ payload: [UInt8]) -> SSHError {
        var reader = SSHReader(payload, offset: 1)
        let code = (try? reader.readUInt32()) ?? 0
        let description = SSHError.sanitized(String(decoding: (try? reader.readString()) ?? [], as: UTF8.self))
        if !description.isEmpty { return .disconnected(description) }
        let reasons: [UInt32: String] = [
            2: "a protocol error", 3: "the key exchange failed", 5: "a MAC error", 9: "the host key couldn’t be verified",
            11: "it was told to", 12: "too many connections", 13: "the sign-in was cancelled", 14: "no more sign-in methods are available",
        ]
        return .disconnected(reasons[code] ?? "reason \(code)")
    }

    private static func name(_ message: UInt8) -> String {
        switch message {
        case SSHMessage.ignore: "an IGNORE message"
        case SSHMessage.debug: "a DEBUG message"
        case SSHMessage.unimplemented: "an UNIMPLEMENTED message"
        case SSHMessage.keyExchangeInit: "a KEXINIT message"
        case SSHMessage.newKeys: "a NEWKEYS message"
        default: "message \(message)"
        }
    }
}

/// One channel of an SSH connection: here, a `direct-tcpip` channel carrying one TCP connection to a host the server
/// reaches. Data from the server arrives in `inbound` until its EOF; writes wait for the server's window.
final class SSHChannel: Sendable {
    let id: UInt32
    let inbound: AsyncThrowingStream<[UInt8], any Error>
    private let connection: SSHConnection

    init(id: UInt32, connection: SSHConnection, inbound: AsyncThrowingStream<[UInt8], any Error>) {
        self.id = id
        self.connection = connection
        self.inbound = inbound
    }

    func write(_ bytes: [UInt8]) async throws {
        try await connection.write(bytes, to: id)
    }

    /// The reader has taken `count` bytes from `inbound`, so the server may send that much more.
    func consumed(_ count: Int) async {
        await connection.consumed(count, on: id)
    }

    func sendEOF() async {
        await connection.sendEOF(id)
    }

    func close() async {
        await connection.closeChannel(id)
    }
}

/// The channel was closed, by either side.
struct SSHChannelClosed: Error {}

/// The server couldn't open a channel (RFC 4254, section 5.1), with its reason.
struct SSHChannelOpenFailure: Error, Hashable {
    var reason: UInt32
    var description: String

    /// The reason as part of a sentence: "connection refused".
    var sentence: String {
        switch reason {
        case 1: return "the server doesn’t allow forwarding connections for this user"
        case 2:
            guard !description.isEmpty else { return "the connection failed" }
            return description.prefix(1).lowercased() + description.dropFirst()
        case 3: return "the server doesn’t support forwarding connections"
        case 4: return "the server is short of resources"
        default: return description.isEmpty ? "reason \(reason)" : description
        }
    }
}

/// Bounds the handshake's waits on the network: when the limit passes, the stream is closed so the wait ends. It
/// pauses while the person is asked about the host key, then starts the limit afresh.
final class SSHHandshakeTimer: Sendable {
    let limit: Duration
    private let state: LockedValue<(deadline: ContinuousClock.Instant?, expired: Bool, stopped: Bool)>

    init(limit: Duration, stream: any SSHByteStream) {
        self.limit = limit
        let state = LockedValue<(deadline: ContinuousClock.Instant?, expired: Bool, stopped: Bool)>((ContinuousClock.now + limit, false, false))
        self.state = state
        Task.detached {
            while true {
                try? await Task.sleep(for: .milliseconds(50))
                let (fire, done) = state.withLock { value -> (Bool, Bool) in
                    if value.stopped { return (false, true) }
                    guard let deadline = value.deadline, ContinuousClock.now >= deadline else { return (false, false) }
                    value.expired = true
                    value.stopped = true
                    return (true, true)
                }
                if fire { stream.close() }
                if done { return }
            }
        }
    }

    var hasExpired: Bool { state.value.expired }

    func pause() {
        state.withLock { $0.deadline = nil }
    }

    func restart() {
        let limit = limit
        state.withLock { $0.deadline = ContinuousClock.now + limit }
    }

    func stop() {
        state.withLock { $0.stopped = true }
    }
}
