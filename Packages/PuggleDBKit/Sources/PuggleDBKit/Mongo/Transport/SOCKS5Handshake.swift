import Foundation
import Network
import os

/// A SOCKS5 proxy’s handshake (RFC 1928, signing in with RFC 1929’s user name and password when the profile has
/// them), made by PuggleDB itself as the lowest protocol of a connection to the proxy, for servers that speak first: a
/// MySQL server’s greeting, an SSH server’s version line. Network.framework’s own SOCKS5 support
/// (`ProxyConfiguration`) can drop the bytes such a server sends right after the proxy’s reply, and the connection then
/// waits for a greeting that never comes; here every byte after the reply goes on up the stack. The proxy looks up
/// the target’s name itself, as it does with Network.framework’s.
///
/// One handshake belongs to one connection: it holds the target and the proxy, where the exchange is, and why it
/// failed once it has. A framer runs it (`begin`, then `advance` with each input): `SOCKS5Framer` on its own, or another
/// framer before its own work, as MySQL’s greeting framer does (a second framer below one that starts TLS makes
/// Network.framework spin when TLS writes its first flight from inside the lower framer’s input).
final class SOCKS5Handshake: Sendable {
    /// Why the handshake failed.
    enum Failure: Hashable, Sendable {
        /// The proxy signs in only with a user name and password, and the profile has none.
        case credentialsNeeded
        /// The proxy refused the user name and password.
        case credentialsRefused
        /// The proxy takes none of the sign-ins PuggleDB offered (none, or a user name and password).
        case signInNotOffered
        /// The proxy’s reply to CONNECT, by RFC 1928’s code.
        case refused(UInt8)
        /// The proxy answered in a way that isn’t SOCKS5.
        case unreadable(String)
        /// The handshake took longer than the connect timeout.
        case timedOut(Duration)
    }

    /// Where the exchange is.
    enum Stage: Sendable {
        case method
        case credentials
        case reply
        case connected
        case failed
    }

    /// What `advance` did with the input there was.
    enum Step: Hashable, Sendable {
        /// It needs this many bytes before it can go on.
        case needs(Int)
        /// The proxy connected to the target; what follows is the target’s.
        case connected
        /// The handshake failed (`failure` says why).
        case failed
    }

    /// The framer option a framer finds its handshake under.
    static let optionsKey = "PuggleDB.socks5Handshake"

    let target: HostAddress
    let proxy: ProxyOptions
    private let state = OSAllocatedUnfairLock<(failure: Failure?, isFinished: Bool, stage: Stage)>(initialState: (nil, false, .method))

    init(target: HostAddress, proxy: ProxyOptions) {
        self.target = target
        self.proxy = proxy
    }

    /// Puts the handshake at the bottom of the application protocols of `parameters`; the connection must go to
    /// `endpoint`, the proxy.
    func install(in parameters: NWParameters) {
        let options = NWProtocolFramer.Options(definition: SOCKS5Framer.definition)
        options[Self.optionsKey] = self
        parameters.defaultProtocolStack.applicationProtocols.append(options)
    }

    /// The proxy’s address, which the connection goes to.
    var endpoint: NWEndpoint {
        .hostPort(host: NWEndpoint.Host(proxy.host), port: NWEndpoint.Port(rawValue: UInt16(clamping: proxy.port)) ?? .any)
    }

    var failure: Failure? { state.withLock { $0.failure } }
    var isFinished: Bool { state.withLock { $0.isFinished } }

    /// Whether the proxy connected to the target.
    var isConnected: Bool { state.withLock { $0.stage == .connected } }

    func record(_ failure: Failure) {
        state.withLock { state in
            if state.failure == nil { state.failure = failure }
            state.isFinished = true
            state.stage = .failed
        }
    }

    private var stage: Stage {
        get { state.withLock { $0.stage } }
        set { state.withLock { $0.stage = newValue } }
    }

    // MARK: Running it in a framer

    /// Offers the sign-ins: the first thing the framer sends once TCP to the proxy is up.
    func begin(_ framer: NWProtocolFramer.Instance) {
        framer.writeOutput(data: Data(methodRequest))
    }

    /// Reads the proxy’s replies in the framer’s input and answers them, as far as the input goes. On `.connected` the
    /// reply has been taken and the input holds only what the target sent.
    func advance(_ framer: NWProtocolFramer.Instance) -> Step {
        while true {
            switch stage {
            case .method:
                guard let reply = Self.take(framer, 2) else { return .needs(2) }
                guard reply[0] == 5 else { return fail(.unreadable("its first reply isn’t SOCKS version 5")) }
                switch reply[1] {
                case 0:
                    framer.writeOutput(data: Data(connectRequest))
                    stage = .reply
                case 2 where !proxy.username.isEmpty:
                    framer.writeOutput(data: Data(credentialsRequest))
                    stage = .credentials
                case 2:
                    return fail(.credentialsNeeded)
                case 0xFF:
                    return fail(proxy.username.isEmpty ? .credentialsNeeded : .signInNotOffered)
                default:
                    return fail(.unreadable("it chose sign-in method \(reply[1]), which PuggleDB didn’t offer"))
                }
            case .credentials:
                guard let reply = Self.take(framer, 2) else { return .needs(2) }
                guard reply[1] == 0 else { return fail(.credentialsRefused) }
                framer.writeOutput(data: Data(connectRequest))
                stage = .reply
            case .reply:
                // A refusal is its code, whatever comes after it: some proxies send no address with one, or close first.
                guard let start = Self.peek(framer, 2) else { return .needs(2) }
                guard start[0] == 5 else { return fail(.unreadable("its reply isn’t SOCKS version 5")) }
                guard start[1] == 0 else { return fail(.refused(start[1])) }
                guard let head = Self.peek(framer, 5) else { return .needs(5) }
                let length: Int
                switch head[3] {
                case 1: length = 10
                case 4: length = 22
                case 3: length = 7 + Int(head[4])
                default: return fail(.unreadable("its reply holds an address of type \(head[3])"))
                }
                guard Self.take(framer, length) != nil else { return .needs(length) }
                state.withLock { state in
                    state.stage = .connected
                    state.isFinished = true
                }
                return .connected
            case .connected:
                return .connected
            case .failed:
                return .failed
            }
        }
    }

    private func fail(_ failure: Failure) -> Step {
        record(failure)
        return .failed
    }

    /// The next `count` bytes, taken; nil until they’ve all arrived.
    private static func take(_ framer: NWProtocolFramer.Instance, _ count: Int) -> [UInt8]? {
        var bytes: [UInt8]?
        _ = framer.parseInput(minimumIncompleteLength: count, maximumLength: count) { buffer, _ in
            guard let buffer, buffer.count >= count else { return 0 }
            bytes = Array(buffer.prefix(count))
            return count
        }
        return bytes
    }

    /// The next `count` bytes, left in place; nil until they’ve all arrived.
    private static func peek(_ framer: NWProtocolFramer.Instance, _ count: Int) -> [UInt8]? {
        var bytes: [UInt8]?
        _ = framer.parseInput(minimumIncompleteLength: count, maximumLength: count) { buffer, _ in
            if let buffer, buffer.count >= count { bytes = Array(buffer.prefix(count)) }
            return 0
        }
        return bytes
    }

    /// Ends the handshake when it hasn’t finished within `limit` (the proxy took the connection and then said nothing),
    /// cancelling `connection`. Cancel the task once the connection is ready.
    func watch(_ connection: NWConnection, limit: Duration?) -> Task<Void, Never>? {
        guard let limit else { return nil }
        return Task { [self] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled, !isFinished else { return }
            record(.timedOut(limit))
            connection.forceCancel()
        }
    }

    // MARK: Messages

    /// The methods PuggleDB offers: no sign-in, and a user name and password when the profile has them.
    var methodRequest: [UInt8] {
        proxy.username.isEmpty ? [5, 1, 0] : [5, 2, 0, 2]
    }

    /// RFC 1929’s sign-in: the user name and the password, each with a one-byte length.
    var credentialsRequest: [UInt8] {
        let user = Array(proxy.username.utf8.prefix(255))
        let password = Array(proxy.handshakePassword.utf8.prefix(255))
        return [1, UInt8(user.count)] + user + [UInt8(password.count)] + password
    }

    /// CONNECT to the target: an IP address as itself, a name for the proxy to look up.
    var connectRequest: [UInt8] {
        var request: [UInt8] = [5, 1, 0]
        if let address = IPv4Address(target.host) {
            request += [1] + Array(address.rawValue)
        } else if let address = IPv6Address(target.host) {
            request += [4] + Array(address.rawValue)
        } else {
            let name = Array(target.host.utf8.prefix(255))
            request += [3, UInt8(name.count)] + name
        }
        let port = UInt16(clamping: target.effectivePort)
        return request + [UInt8(port >> 8), UInt8(port & 0xFF)]
    }

    // MARK: Sentences

    /// The failure as people read it, for a connection to `place` (the server, as the sentences around it name it);
    /// nil while there’s none. Credentials are the settings’ to fix (`.configuration`); the rest is `.connection`.
    func error(place: String) -> DatabaseError? {
        guard let failure else { return nil }
        let name = proxy.displayName
        switch failure {
        case .credentialsNeeded:
            return .configuration(message: proxy.credentialsNeededSentence(place: place))
        case .credentialsRefused:
            return .configuration(message: "Couldn’t reach \(place): \(name) refused the user name or password.")
        case .signInNotOffered:
            return .configuration(message: "Couldn’t reach \(place): \(name) asks for a kind of sign-in PuggleDB doesn’t make. PuggleDB signs in to a SOCKS5 proxy with a user name and password, or without one.")
        case .refused(let code):
            return .connection(message: "Couldn’t reach \(place) through \(name): \(Self.reason(code)).")
        case .unreadable(let detail):
            return .connection(message: "Couldn’t reach \(place): \(name) didn’t answer as a SOCKS5 proxy does (\(detail)). Check the proxy’s host and port.")
        case .timedOut(let limit):
            return .connection(message: "Couldn’t reach \(place) through \(name) within \(limit.wholeSecondsText): the proxy didn’t finish connecting to it.")
        }
    }

    /// RFC 1928’s reply codes, as reasons.
    static func reason(_ code: UInt8) -> String {
        switch code {
        case 1: "the proxy failed to connect to it"
        case 2: "the proxy’s rules don’t allow the connection"
        case 3: "the proxy can’t reach its network"
        case 4: "the proxy can’t reach the host, or couldn’t find its name"
        case 5: "the server refused the proxy’s connection"
        case 6: "the proxy gave up waiting for it"
        case 7: "the proxy doesn’t make connections for its clients (CONNECT)"
        case 8: "the proxy doesn’t take that kind of address"
        default: "the proxy refused the connection (reply \(code))"
        }
    }
}

extension ProxyOptions {
    /// A proxy that asks for a user name and password when the profile has none.
    func credentialsNeededSentence(place: String) -> String {
        "Couldn’t reach \(place): \(displayName) asks for a user name and password. Enter them in the connection’s proxy settings."
    }
}

// MARK: The framer

/// Runs a `SOCKS5Handshake` on its own, as the only protocol above TCP (an SSH connection’s): offers the sign-ins,
/// signs in, asks for the target, then passes every byte through, the ones that came with the proxy’s reply first.
/// Nothing above it may start TLS (see `SOCKS5Handshake`).
final class SOCKS5Framer: NWProtocolFramerImplementation {
    static let label = "SOCKS5"
    static let definition = NWProtocolFramer.Definition(implementation: SOCKS5Framer.self)

    private var handshake: SOCKS5Handshake?
    private var isSettled = false

    required init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        handshake = framer.options[SOCKS5Handshake.optionsKey] as? SOCKS5Handshake
        guard let handshake else { return .ready }
        handshake.begin(framer)
        return .willMarkReady
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        guard !isSettled, let handshake else { return 0 }
        switch handshake.advance(framer) {
        case .needs(let count):
            return count
        case .failed:
            isSettled = true
            framer.markFailed(error: .posix(.EPROTO))
            return 0
        case .connected:
            isSettled = true
            settle(framer)
            return 0
        }
    }

    /// Hands on what came after the proxy’s reply, then passes everything through and lets the connection be ready.
    private func settle(_ framer: NWProtocolFramer.Instance) {
        var pending = Data()
        while true {
            var chunk = Data()
            _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 1 << 16) { buffer, _ in
                guard let buffer else { return 0 }
                chunk = Data(buffer)
                return buffer.count
            }
            if chunk.isEmpty { break }
            pending.append(chunk)
        }
        if !pending.isEmpty {
            framer.deliverInput(data: pending, message: NWProtocolFramer.Message(instance: framer), isComplete: false)
        }
        framer.passThroughInput()
        framer.passThroughOutput()
        framer.markReady()
    }

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {
        try? framer.writeOutputNoCopy(length: messageLength)
    }

    func wakeup(framer: NWProtocolFramer.Instance) {}

    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }

    func cleanup(framer: NWProtocolFramer.Instance) {}
}
