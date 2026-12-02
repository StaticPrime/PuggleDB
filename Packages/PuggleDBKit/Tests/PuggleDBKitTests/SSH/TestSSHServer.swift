import CryptoKit
import Foundation
import os
@testable import PuggleDBKit

/// One end of an in-memory byte pipe. What one end sends, the other receives, in order. A tamper hook can change the
/// bytes going one way, as a hostile network would.
final class MemoryStream: SSHByteStream {
    private struct State {
        var chunks: [[UInt8]] = []
        var receiver: CheckedContinuation<[UInt8], any Error>?
        var isClosed = false
        var sentBytes = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let peer = OSAllocatedUnfairLock<MemoryStream?>(initialState: nil)
    /// Changes outgoing chunks; given the bytes sent so far, before this chunk.
    let tamper = OSAllocatedUnfairLock<(@Sendable (_ offset: Int, _ chunk: inout [UInt8]) -> Void)?>(initialState: nil)

    static func pair() -> (client: MemoryStream, server: MemoryStream) {
        let client = MemoryStream(), server = MemoryStream()
        client.peer.withLock { $0 = server }
        server.peer.withLock { $0 = client }
        return (client, server)
    }

    func send(_ bytes: [UInt8]) {
        guard !state.withLock({ $0.isClosed }) else { return }
        var chunk = bytes
        let offset = state.withLock { state -> Int in
            defer { state.sentBytes += bytes.count }
            return state.sentBytes
        }
        if let tamper = tamper.withLock({ $0 }) { tamper(offset, &chunk) }
        peer.withLock { $0 }?.deliver(chunk)
    }

    private func deliver(_ bytes: [UInt8]) {
        let receiver = state.withLock { state -> CheckedContinuation<[UInt8], any Error>? in
            guard !state.isClosed else { return nil }
            if let receiver = state.receiver {
                state.receiver = nil
                return receiver
            }
            state.chunks.append(bytes)
            return nil
        }
        receiver?.resume(returning: bytes)
    }

    func receive() async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { continuation in
            let result = state.withLock { state -> Result<[UInt8], any Error>? in
                if !state.chunks.isEmpty { return .success(state.chunks.removeFirst()) }
                if state.isClosed { return .failure(DatabaseError.connection(message: "The in-memory peer closed the connection.")) }
                state.receiver = continuation
                return nil
            }
            if let result { continuation.resume(with: result) }
        }
    }

    func waitForSendCapacity(limit: Int) async {}

    func close() {
        closeThisEnd()
        peer.withLock { $0 }?.closeThisEnd()
    }

    func closeAfterSending() {
        close()
    }

    private func closeThisEnd() {
        let receiver = state.withLock { state -> CheckedContinuation<[UInt8], any Error>? in
            state.isClosed = true
            defer { state.receiver = nil }
            return state.receiver
        }
        receiver?.resume(throwing: DatabaseError.connection(message: "The in-memory peer closed the connection."))
    }

    var isClosed: Bool { state.withLock { $0.isClosed } }
}

/// What a test SSH server's `direct-tcpip` channel connects to.
protocol SSHTestTarget: Sendable {
    /// Bytes from the client; `reply` sends bytes back on the channel.
    func received(_ bytes: [UInt8], reply: @escaping @Sendable ([UInt8]) async -> Void) async
    /// The channel was confirmed: a target whose server speaks first (MySQL’s greeting) can send with `reply` now.
    func opened(reply: @escaping @Sendable ([UInt8]) async -> Void) async
}

extension SSHTestTarget {
    func opened(reply: @escaping @Sendable ([UInt8]) async -> Void) async {}
}

/// Sends back what it receives.
struct EchoTarget: SSHTestTarget {
    func received(_ bytes: [UInt8], reply: @escaping @Sendable ([UInt8]) async -> Void) async {
        await reply(bytes)
    }
}

/// A MongoDB server in the test's process, behind the channel: whole wire messages go to an `InMemoryTransport`.
final class MongoWireTarget: SSHTestTarget {
    private let transport: InMemoryTransport
    private let buffer = LockedValue<[UInt8]>([])

    init(handler: any MongoCommandHandler, address: HostAddress) {
        transport = InMemoryTransport(handler: handler, address: address)
    }

    func received(_ bytes: [UInt8], reply: @escaping @Sendable ([UInt8]) async -> Void) async {
        let messages = buffer.withLock { buffer -> [[UInt8]] in
            buffer += bytes
            var messages: [[UInt8]] = []
            while buffer.count >= 4 {
                let length = Int(UInt32(buffer[0]) | UInt32(buffer[1]) << 8 | UInt32(buffer[2]) << 16 | UInt32(buffer[3]) << 24)
                guard buffer.count >= length else { break }
                messages.append(Array(buffer[0..<length]))
                buffer.removeFirst(length)
            }
            return messages
        }
        for message in messages {
            do {
                try await transport.send(message)
                await reply(try await transport.receive(maxSize: 48_000_000))
            } catch {
                return
            }
        }
    }
}

/// An SSH server in the test's process, built on the client's own primitives with the directions swapped, that can
/// misbehave on purpose. It proves the client's protocol logic and error paths; interoperability is what the live
/// suite proves, against a real server.
actor TestSSHServer {
    struct Behavior: Sendable {
        var hostKey: SSHPrivateKey
        var keyExchange = SSHKeyExchangeMethod.allCases.map(\.rawValue)
        var hostKeyAlgorithms = SSHAlgorithmPreferences.hostKeyAlgorithms
        var ciphers = SSHCipher.allCases.map(\.rawValue)
        var macs = SSHMAC.allCases.map(\.rawValue)
        var strict = true
        var sendsExtensionInfo = true
        var serverSignatureAlgorithms = ["ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "rsa-sha2-512", "rsa-sha2-256"]
        var ignoreBeforeKeyExchangeInit = false
        var ignoreDuringKeyExchange = false
        var corruptsSignature = false
        /// A later key exchange signs with this key instead.
        var rekeyHostKey: SSHPrivateKey?
        /// Starts a key exchange of its own after this many packets from the client.
        var rekeyAfterPackets: Int?
        var methods = ["publickey", "password", "keyboard-interactive"]
        var user = "deploy"
        var password = "tunnel-password"
        var authorizedKeys: [SSHPublicKey] = []
        var asksForPasswordChange = false
        /// Keyboard-interactive asks these instead of "Password:".
        var interactivePrompts: [(String, Bool)]?
        var partialSuccessFor: String?
        var refusesChannels: (reason: UInt32, description: String)?
        /// Confirms channels only after this long.
        var confirmsChannelsAfter: Duration?
        var channelWindow: UInt32 = 64 * 1024
        var channelMaximumPacket: UInt32 = 16 * 1024
        /// After sign-in, the server stops reading or answering.
        var goesSilentAfterSignIn = false
        /// Never sends its version line.
        var staysMute = false
        var targets: @Sendable (_ host: String, _ port: Int) -> (any SSHTestTarget)? = { _, _ in EchoTarget() }

        init(hostKey: SSHPrivateKey) {
            self.hostKey = hostKey
        }
    }

    private let behavior: Behavior
    private let stream: MemoryStream
    private var sealer = SSHPacketSealer()
    private var opener = SSHPacketOpener()
    private var clientVersion: [UInt8] = []
    private let serverVersion = Array("SSH-2.0-PuggleDBTestServer_1.0".utf8)
    private var sessionID: [UInt8]?
    private var strict = false
    private var ourInit: [UInt8]?
    private var packetsSinceKeys = 0
    private var channels: [UInt32: Channel] = [:]
    private var nextChannel: UInt32 = 100

    /// What the server saw, for the tests' checks.
    private(set) var receivedTypes: [UInt8] = []
    private(set) var clientKeyExchangeInit: SSHKeyExchangeInit?
    private(set) var keyExchanges = 0
    private(set) var signedInUser: String?
    private(set) var signatureAlgorithmUsed: String?
    private(set) var firstSequenceNumberAfterNewKeys: UInt32?
    private(set) var disconnectReceived = false
    private(set) var keepalivesAnswered = 0
    private(set) var openedTargets: [String] = []

    private struct Channel {
        var clientID: UInt32
        var clientWindow: UInt64
        var clientMaximumPacket: Int
        var pending: [UInt8] = []
        var localWindow: UInt64
        /// The client's bytes, handed to the target in order by one task.
        let feed: AsyncStream<[UInt8]>.Continuation
    }

    /// Messages held back between the server's KEXINIT and its NEWKEYS.
    private var held: [[UInt8]] = []

    init(behavior: Behavior, stream: MemoryStream) {
        self.behavior = behavior
        self.stream = stream
    }

    /// A server on a fresh pipe, running; the client's end is returned.
    static func start(_ behavior: Behavior) -> (server: TestSSHServer, clientStream: MemoryStream) {
        let (client, server) = MemoryStream.pair()
        let instance = TestSSHServer(behavior: behavior, stream: server)
        Task { await instance.run() }
        return (instance, client)
    }

    static func fixtureKey(_ name: String = "ed25519") -> SSHPrivateKey {
        // The fixture keys are test-only; reading them can't fail unless the bundle is broken.
        try! SSHFixtures.key(name)
    }

    func run() async {
        do {
            if behavior.staysMute { return }
            stream.send(serverVersion + [0x0D, 0x0A])
            try await readVersion()
            if behavior.ignoreBeforeKeyExchangeInit { send([SSHMessage.ignore, 0, 0, 0, 0]) }
            sendKeyExchangeInit()
            while true {
                let payload = try await readPacket()
                try await handle(payload)
            }
        } catch {
            stream.close()
        }
    }

    // MARK: Transport

    private func readVersion() async throws {
        var buffer: [UInt8] = []
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                clientVersion = Array(buffer[..<newline])
                if clientVersion.last == 0x0D { clientVersion.removeLast() }
                opener.append(buffer[(newline + 1)...])
                return
            }
            buffer += try await stream.receive()
        }
    }

    private func readPacket() async throws -> [UInt8] {
        while true {
            if let payload = try opener.next() {
                receivedTypes.append(payload[0])
                return payload
            }
            opener.append(try await stream.receive())
        }
    }

    private func send(_ payload: [UInt8]) {
        if ourInit != nil, !SSHMessage.belongsToKeyExchange(payload[0]) {
            held.append(payload)
            return
        }
        stream.send(sealer.seal(payload))
    }

    private func sendKeyExchangeInit() {
        var kex = behavior.keyExchange + ["ext-info-s"]
        if behavior.strict { kex.append(SSHAlgorithmPreferences.strictKeyExchangeServer) }
        let message = SSHKeyExchangeInit(cookie: secureRandomBytes(16), keyExchange: kex, hostKey: behavior.hostKeyAlgorithms, ciphers: behavior.ciphers, macs: behavior.macs)
        ourInit = message.payload
        send(message.payload)
    }

    private func handle(_ payload: [UInt8]) async throws {
        packetsSinceKeys += 1
        if let limit = behavior.rekeyAfterPackets, sessionID != nil, ourInit == nil, packetsSinceKeys >= limit {
            packetsSinceKeys = 0
            sendKeyExchangeInit()
        }
        if behavior.goesSilentAfterSignIn, signedInUser != nil { return }
        var reader = SSHReader(payload, offset: 1)
        switch payload[0] {
        case SSHMessage.keyExchangeInit:
            try await keyExchange(clientInit: payload)
        case SSHMessage.disconnect:
            disconnectReceived = true
            throw CancellationError()
        case SSHMessage.ignore, SSHMessage.debug, SSHMessage.unimplemented:
            return
        case SSHMessage.serviceRequest:
            var accept = SSHWriter()
            accept.writeByte(SSHMessage.serviceAccept)
            accept.writeString(try reader.readString())
            send(accept.bytes)
        case SSHMessage.userAuthRequest:
            try authenticate(&reader)
        case SSHMessage.userAuthInfoResponse:
            try interactiveResponse(&reader)
        case SSHMessage.globalRequest:
            _ = try reader.readString()
            if try reader.readBool() {
                keepalivesAnswered += 1
                send([SSHMessage.requestFailure])
            }
        case SSHMessage.channelOpen:
            try openChannel(&reader)
        case SSHMessage.channelData:
            try channelData(&reader)
        case SSHMessage.channelWindowAdjust:
            let id = try reader.readUInt32()
            channels[id]?.clientWindow += UInt64(try reader.readUInt32())
            flush(id)
        case SSHMessage.channelEOF:
            return
        case SSHMessage.channelClose:
            let id = try reader.readUInt32()
            if let channel = channels.removeValue(forKey: id) {
                channel.feed.finish()
                var close = SSHWriter()
                close.writeByte(SSHMessage.channelClose)
                close.writeUInt32(channel.clientID)
                send(close.bytes)
            }
        default:
            return
        }
    }

    private func keyExchange(clientInit: [UInt8]) async throws {
        let client = try SSHKeyExchangeInit(payload: clientInit)
        let initial = sessionID == nil
        if initial { clientKeyExchangeInit = client }
        if ourInit == nil { sendKeyExchangeInit() }
        guard let serverInit = ourInit else { return }
        let negotiated = try SSHNegotiatedAlgorithms(client: client, server: try SSHKeyExchangeInit(payload: serverInit))
        if behavior.ignoreDuringKeyExchange { send([SSHMessage.ignore, 0, 0, 0, 0]) }
        let request = try await readPacket()
        guard request[0] == SSHMessage.keyExchangeClientValue else { throw SSHWireError("expected the client's key exchange value") }
        var reader = SSHReader(request, offset: 1)
        let method = negotiated.keyExchange
        let clientValue = method.usesMPInts ? try reader.readPositiveMPInt() : try reader.readString()
        let agreement = method.makeAgreement()
        let serverValue = agreement.publicValue
        let secret = try agreement.sharedSecret(with: clientValue)
        var encodedSecret = SSHWriter()
        encodedSecret.writePositiveMPInt(secret)
        let hostKey = (!initial ? behavior.rekeyHostKey : nil) ?? behavior.hostKey
        let hostKeyBlob = hostKey.publicKey.blob
        var hashed = SSHWriter()
        hashed.writeString(clientVersion)
        hashed.writeString(serverVersion)
        hashed.writeString(clientInit)
        hashed.writeString(serverInit)
        hashed.writeString(hostKeyBlob)
        if method.usesMPInts {
            hashed.writePositiveMPInt(clientValue)
            hashed.writePositiveMPInt(serverValue)
        } else {
            hashed.writeString(clientValue)
            hashed.writeString(serverValue)
        }
        hashed.writeRaw(encodedSecret.bytes)
        let exchangeHash = method.hash.digest(hashed.bytes)
        if initial {
            sessionID = exchangeHash
            strict = behavior.strict && client.keyExchange.contains(SSHAlgorithmPreferences.strictKeyExchangeClient)
        }
        var signature = try hostKey.signatureBlob(for: exchangeHash, algorithm: negotiated.hostKey)
        if behavior.corruptsSignature { signature[signature.count - 3] ^= 0x10 }
        var reply = SSHWriter()
        reply.writeByte(SSHMessage.keyExchangeReply)
        reply.writeString(hostKeyBlob)
        if method.usesMPInts { reply.writePositiveMPInt(serverValue) } else { reply.writeString(serverValue) }
        reply.writeString(signature)
        send(reply.bytes)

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
        send([SSHMessage.newKeys])
        sealer.switchProtection(to: try protection(negotiated.cipherServerToClient, negotiated.macServerToClient, iv: "B", key: "D", integrity: "F"), resettingSequenceNumber: strict)
        ourInit = nil
        let waiting = held
        held = []
        for payload in waiting { send(payload) }
        let newKeys = try await readPacket()
        guard newKeys[0] == SSHMessage.newKeys else { throw SSHWireError("expected NEWKEYS") }
        opener.switchProtection(to: try protection(negotiated.cipherClientToServer, negotiated.macClientToServer, iv: "A", key: "C", integrity: "E"), resettingSequenceNumber: strict)
        if initial {
            firstSequenceNumberAfterNewKeys = opener.sequenceNumber
            if behavior.sendsExtensionInfo, client.keyExchange.contains(SSHAlgorithmPreferences.extensionInfoClient) {
                var info = SSHWriter()
                info.writeByte(SSHMessage.extensionInfo)
                info.writeUInt32(1)
                info.writeText("server-sig-algs")
                info.writeNameList(behavior.serverSignatureAlgorithms)
                send(info.bytes)
            }
        }
        keyExchanges += 1
        packetsSinceKeys = 0
    }

    // MARK: Authentication

    private func failure(partial: Bool = false, methods: [String]? = nil) {
        var reply = SSHWriter()
        reply.writeByte(SSHMessage.userAuthFailure)
        reply.writeNameList(methods ?? behavior.methods)
        reply.writeBool(partial)
        send(reply.bytes)
    }

    private func succeed(_ user: String) {
        if let partialMethod = behavior.partialSuccessFor, partialMethod != "done" {
            failure(partial: true, methods: [partialMethod])
            return
        }
        signedInUser = user
        send([SSHMessage.userAuthSuccess])
    }

    private var interactiveUser: String?

    private func authenticate(_ reader: inout SSHReader) throws {
        let user = try reader.readText()
        _ = try reader.readText()
        let method = try reader.readText()
        guard user == behavior.user, behavior.methods.contains(method) else {
            failure()
            return
        }
        switch method {
        case "password":
            _ = try reader.readBool()
            let password = try reader.readText()
            if behavior.asksForPasswordChange {
                var change = SSHWriter()
                change.writeByte(SSHMessage.userAuthMethodSpecific)
                change.writeText("Password expired")
                change.writeText("")
                send(change.bytes)
            } else if password == behavior.password {
                succeed(user)
            } else {
                failure()
            }
        case "publickey":
            let signed = try reader.readBool()
            let algorithm = try reader.readText()
            let blob = try reader.readString()
            guard signed, let sessionID, let key = behavior.authorizedKeys.first(where: { $0.blob == blob }) else {
                failure()
                return
            }
            let signature = try reader.readString()
            var data = SSHWriter()
            data.writeString(sessionID)
            data.writeByte(SSHMessage.userAuthRequest)
            data.writeText(user)
            data.writeText("ssh-connection")
            data.writeText("publickey")
            data.writeBool(true)
            data.writeText(algorithm)
            data.writeString(blob)
            let accepted = behavior.serverSignatureAlgorithms.contains(algorithm)
            if accepted, key.isValidSignature(signature, for: data.bytes, algorithm: algorithm) {
                signatureAlgorithmUsed = algorithm
                succeed(user)
            } else {
                failure()
            }
        case "keyboard-interactive":
            interactiveUser = user
            sendInfoRequest(behavior.interactivePrompts ?? [("Password: ", false)])
        default:
            failure()
        }
    }

    private func sendInfoRequest(_ prompts: [(String, Bool)]) {
        var request = SSHWriter()
        request.writeByte(SSHMessage.userAuthMethodSpecific)
        request.writeText("")
        request.writeText("")
        request.writeText("")
        request.writeUInt32(UInt32(prompts.count))
        for (prompt, echo) in prompts {
            request.writeText(prompt)
            request.writeBool(echo)
        }
        send(request.bytes)
    }

    private func interactiveResponse(_ reader: inout SSHReader) throws {
        let count = try reader.readUInt32()
        guard count == 1, let user = interactiveUser else {
            failure()
            return
        }
        if try reader.readText() == behavior.password {
            succeed(user)
        } else {
            failure()
        }
    }

    // MARK: Channels

    private func openChannel(_ reader: inout SSHReader) throws {
        let type = try reader.readText()
        let clientID = try reader.readUInt32()
        let window = try reader.readUInt32()
        let maximumPacket = try reader.readUInt32()
        let host = try reader.readText()
        let port = Int(try reader.readUInt32())
        openedTargets.append(HostAddress(host: host, port: port).displayString)
        guard type == "direct-tcpip", behavior.refusesChannels == nil, let target = behavior.targets(host, port) else {
            var refusal = SSHWriter()
            refusal.writeByte(SSHMessage.channelOpenFailure)
            refusal.writeUInt32(clientID)
            refusal.writeUInt32(behavior.refusesChannels?.reason ?? 2)
            refusal.writeText(behavior.refusesChannels?.description ?? "Connection refused")
            refusal.writeText("")
            send(refusal.bytes)
            return
        }
        let id = nextChannel
        nextChannel += 1
        let (stream, feed) = AsyncStream<[UInt8]>.makeStream()
        Task { [weak self] in
            for await data in stream {
                let server = self
                await target.received(data) { reply in await server?.write(reply, on: id) }
            }
        }
        channels[id] = Channel(clientID: clientID, clientWindow: UInt64(window), clientMaximumPacket: Int(maximumPacket), localWindow: UInt64(behavior.channelWindow), feed: feed)
        var confirmation = SSHWriter()
        confirmation.writeByte(SSHMessage.channelOpenConfirmation)
        confirmation.writeUInt32(clientID)
        confirmation.writeUInt32(id)
        confirmation.writeUInt32(behavior.channelWindow)
        confirmation.writeUInt32(behavior.channelMaximumPacket)
        if let delay = behavior.confirmsChannelsAfter {
            let message = confirmation.bytes
            Task { [weak self] in
                try? await Task.sleep(for: delay)
                await self?.sendRaw(message)
                let server = self
                await target.opened { reply in await server?.write(reply, on: id) }
            }
        } else {
            send(confirmation.bytes)
            Task { [weak self] in
                let server = self
                await target.opened { reply in await server?.write(reply, on: id) }
            }
        }
    }

    private func channelData(_ reader: inout SSHReader) throws {
        let id = try reader.readUInt32()
        let data = try reader.readString()
        guard var channel = channels[id] else { throw SSHWireError("data for an unknown channel") }
        guard UInt64(data.count) <= channel.localWindow, data.count <= Int(behavior.channelMaximumPacket) else {
            throw SSHWireError("the client overran the channel's window")
        }
        channel.localWindow -= UInt64(data.count)
        if channel.localWindow < UInt64(behavior.channelWindow / 2) {
            let grant = UInt64(behavior.channelWindow) - channel.localWindow
            channel.localWindow += grant
            var adjust = SSHWriter()
            adjust.writeByte(SSHMessage.channelWindowAdjust)
            adjust.writeUInt32(channel.clientID)
            adjust.writeUInt32(UInt32(grant))
            send(adjust.bytes)
        }
        channels[id] = channel
        channel.feed.yield(data)
    }

    /// Sends data to the client within its window; the rest waits for its WINDOW_ADJUST.
    func write(_ data: [UInt8], on id: UInt32) {
        channels[id]?.pending += data
        flush(id)
    }

    private func flush(_ id: UInt32) {
        guard var channel = channels[id] else { return }
        while !channel.pending.isEmpty, channel.clientWindow > 0 {
            let count = min(channel.pending.count, Int(min(channel.clientWindow, UInt64(channel.clientMaximumPacket))))
            var data = SSHWriter()
            data.writeByte(SSHMessage.channelData)
            data.writeUInt32(channel.clientID)
            data.writeString(channel.pending[0..<count])
            send(data.bytes)
            channel.pending.removeFirst(count)
            channel.clientWindow -= UInt64(count)
        }
        channels[id] = channel
    }

    /// Sends a raw message, for tests that break the protocol on purpose.
    func sendRaw(_ payload: [UInt8]) {
        send(payload)
    }

    /// Ends the connection without a word, as a network failure would.
    func drop() {
        stream.close()
    }

    var openChannelIDs: [UInt32: UInt32] { channels.mapValues(\.clientID) }

    /// The server's end of the pipe.
    nonisolated var streamForTests: MemoryStream { stream }
}
