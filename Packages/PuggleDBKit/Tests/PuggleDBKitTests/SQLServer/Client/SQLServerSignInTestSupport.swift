import Foundation
import Network
import os
@testable import PuggleDBKit

// Shared by the SQL Server sign-in and topology suites; add to it rather than writing another.

/// A SQL Server Browser on a free UDP port of 127.0.0.1: answers CLNT_UCAST_INST for the instances it knows with their
/// TCP ports, and stays silent for the rest, as the real one does.
final class FakeSQLServerBrowser: Sendable {
    let port: UInt16
    private let listener: NWListener
    private let asked: LockedValue<[String]>

    private init(listener: NWListener, port: UInt16, asked: LockedValue<[String]>) {
        self.listener = listener
        self.port = port
        self.asked = asked
    }

    /// The instance names asked for, in order.
    var questions: [String] { asked.value }

    static func start(instances: [String: Int]) async throws -> FakeSQLServerBrowser {
        let parameters = NWParameters.udp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let asked = LockedValue<[String]>([])
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receiveMessage { data, _, _, _ in
                guard let data, data.first == 0x04 else { return connection.cancel() }
                let name = String(decoding: data.dropFirst().prefix { $0 != 0 }, as: UTF8.self)
                asked.withLock { $0.append(name) }
                guard let match = instances.first(where: { $0.key.caseInsensitiveCompare(name) == .orderedSame }) else { return }
                let text = "ServerName;SCRIPTED;InstanceName;\(match.key);IsClustered;No;Version;16.0.4135.4;tcp;\(match.value);;"
                let bytes = Array(text.utf8)
                let datagram: [UInt8] = [0x05, UInt8(bytes.count & 0xFF), UInt8(bytes.count >> 8)] + bytes
                connection.send(content: Data(datagram), completion: .contentProcessed { _ in })
            }
        }
        let ready = OSAllocatedUnfairLock<CheckedContinuation<UInt16, any Error>?>(initialState: nil)
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            ready.withLock { $0 = continuation }
            listener.stateUpdateHandler = { state in
                let waiting: CheckedContinuation<UInt16, any Error>?
                switch state {
                case .ready, .failed: waiting = ready.withLock { value in defer { value = nil }; return value }
                default: waiting = nil
                }
                switch state {
                case .ready: waiting?.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error): waiting?.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: DispatchQueue(label: "FakeSQLServerBrowser"))
        }
        return FakeSQLServerBrowser(listener: listener, port: port, asked: asked)
    }

    func stop() {
        listener.cancel()
    }
}

/// A TCP listener that takes connections and never answers: a server address that’s down in a way TCP can’t see.
final class SilentListener: Sendable {
    private let listener: NWListener
    private let connections = LockedValue<[NWConnection]>([])

    private init(listener: NWListener) {
        self.listener = listener
    }

    /// Listens on `host` (an address of this Mac) at `port`; nil when the port can’t be had there.
    static func start(host: NWEndpoint.Host, port: UInt16) async -> SilentListener? {
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else { return nil }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: host, port: endpointPort)
        guard let listener = try? NWListener(using: parameters) else { return nil }
        let silent = SilentListener(listener: listener)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            silent.connections.withLock { $0.append(connection) }
        }
        let ready = OSAllocatedUnfairLock<CheckedContinuation<Bool, Never>?>(initialState: nil)
        let started: Bool = await withCheckedContinuation { continuation in
            ready.withLock { $0 = continuation }
            listener.stateUpdateHandler = { state in
                let result: Bool? = switch state {
                case .ready: true
                case .failed, .waiting: false
                default: nil
                }
                guard let result else { return }
                ready.withLock { value in defer { value = nil }; return value }?.resume(returning: result)
            }
            listener.start(queue: DispatchQueue(label: "SilentListener"))
        }
        guard started else {
            listener.cancel()
            return nil
        }
        return silent
    }

    func stop() {
        listener.cancel()
        for connection in connections.value { connection.forceCancel() }
    }
}

/// Kerberos as a test plays it: the first token names the service principal, and each server token gets the answer
/// the test chose.
struct TDSScriptedKerberos: TDSKerberosProvider {
    /// The principals and service principals asked for, in order.
    let log = LockedValue<[(principal: String?, servicePrincipal: String)]>([])
    /// Server tokens seen by every context, in order.
    let serverTokens = LockedValue<[[UInt8]]>([])
    var realm: String? = "PUGS.TEST"
    /// The answer to a server token; nil sends nothing.
    var answer: @Sendable ([UInt8]) -> [UInt8]? = { _ in nil }
    /// A failure to throw instead of a context.
    var failure: DatabaseError?

    func context(principal: String?, servicePrincipal: String) throws -> any TDSSSPIContext {
        if let failure { throw failure }
        log.withLock { $0.append((principal, servicePrincipal)) }
        return Context(servicePrincipal: servicePrincipal, provider: self)
    }

    func defaultRealm() -> String? { realm }

    /// The first token a context sends for a service principal.
    static func firstToken(for servicePrincipal: String) -> [UInt8] {
        Array("AP-REQ \(servicePrincipal)".utf8)
    }

    final class Context: TDSSSPIContext, @unchecked Sendable {
        let mechanism = "Kerberos"
        let servicePrincipal: String
        let provider: TDSScriptedKerberos

        init(servicePrincipal: String, provider: TDSScriptedKerberos) {
            self.servicePrincipal = servicePrincipal
            self.provider = provider
        }

        func initialToken() async throws -> [UInt8] {
            TDSScriptedKerberos.firstToken(for: servicePrincipal)
        }

        func respond(to token: [UInt8]) async throws -> [UInt8]? {
            provider.serverTokens.withLock { $0.append(token) }
            return provider.answer(token)
        }
    }
}

/// Microsoft Entra ID’s endpoints as a test answers them, with every form posted recorded. Nothing reaches the
/// network.
final class ScriptedEntraHTTP: TDSEntraHTTP, Sendable {
    struct Post: Sendable {
        var url: URL
        var form: [String: String]
    }

    private let answer: @Sendable (URL, [String: String]) -> (status: Int, json: String)
    private let posts = LockedValue<[Post]>([])

    init(_ answer: @escaping @Sendable (URL, [String: String]) -> (status: Int, json: String)) {
        self.answer = answer
    }

    var all: [Post] { posts.value }

    func post(_ url: URL, form: [(String, String)]) async throws -> (status: Int, body: Data) {
        let fields = Dictionary(form, uniquingKeysWith: { first, _ in first })
        posts.withLock { $0.append(Post(url: url, form: fields)) }
        let (status, json) = answer(url, fields)
        return (status, Data(json.utf8))
    }

    /// A token endpoint’s answer.
    static func tokens(access: String, refresh: String? = nil, expiresIn: Int = 3_600) -> (status: Int, json: String) {
        let refreshPart = refresh.map { ", \"refresh_token\": \"\($0)\"" } ?? ""
        return (200, "{\"token_type\": \"Bearer\", \"expires_in\": \(expiresIn), \"access_token\": \"\(access)\"\(refreshPart)}")
    }
}

extension SQLServerConnector {
    /// The scripted connector with sign-in services a test controls: a fresh token cache, scripted Entra ID endpoints,
    /// Kerberos and DNS names, and short retry delays.
    static func scriptedSignIn(hooks: SQLServerSignInHooks = SQLServerSignInHooks(), http: ScriptedEntraHTTP? = nil, kerberos: TDSScriptedKerberos? = nil,
                               names: [String: String] = [:]) -> SQLServerConnector {
        var connector = SQLServerConnector.scripted()
        connector.signInHooks = hooks
        connector.entraTokens = TDSEntraTokenCache()
        if let http { connector.entraHTTP = http }
        if let kerberos { connector.services.kerberos = kerberos }
        connector.services.canonicalizer = ScriptedCanonicalizer(names: names)
        connector.services.retryDelays = [.milliseconds(50), .milliseconds(50), .milliseconds(50), .milliseconds(50)]
        return connector
    }
}
