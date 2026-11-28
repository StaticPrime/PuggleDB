import Foundation
import Network
@testable import PuggleDBKit

/// A server that knows which connection each command arrives on, for sign-ins whose state lives with the connection.
protocol ConnectionAwareHandler: Sendable {
    func handle(_ command: BSONDocument, connection: Int) async -> BSONDocument
}

/// Numbers each connection on its way to a connection-aware server in the test's own process.
struct NumberedTransportFactory: MongoTransportFactory {
    let server: any ConnectionAwareHandler
    private let numbers = LockedValue(0)

    init(_ server: any ConnectionAwareHandler) {
        self.server = server
    }

    func connect(to address: HostAddress, options: TransportOptions) async throws -> any MongoTransport {
        let number = numbers.withLock { value in
            value += 1
            return value
        }
        return InMemoryTransport(handler: NumberedHandler(server: server, connection: number), address: address)
    }

    /// A connector over this server with the given sign-in parts.
    func connector(oidcSignIn: (any OIDCSignIn)? = nil, services: SignInServices = SignInServices()) -> MongoClientConnector {
        var connector = MongoClientConnector(transportFactory: self, dnsResolver: StaticDNSResolver(), appVersion: "9.9.9", oidcSignIn: oidcSignIn)
        connector.signInServices = services
        return connector
    }
}

private struct NumberedHandler: MongoCommandHandler {
    let server: any ConnectionAwareHandler
    let connection: Int

    func handle(_ command: BSONDocument) async -> BSONDocument {
        await server.handle(command, connection: connection)
    }
}

enum AuthTestSupport {
    static func request(
        _ uri: String,
        password: String? = nil,
        awsSessionToken: String? = nil,
        configure: (inout ConnectionProfile) -> Void = { _ in }
    ) throws -> ConnectionRequest {
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()), name: "Orders")
        profile.apply(try ConnectionString.parse(uri))
        profile.connectTimeoutMS = 5_000
        configure(&profile)
        return ConnectionRequest(profile: profile, secrets: ConnectionSecrets(password: password, awsSessionToken: awsSessionToken))
    }

    static func failure(_ code: Int, _ codeName: String, _ message: String) -> BSONDocument {
        ScriptedServerState.failure(code, codeName, message)
    }

    static func binary(_ bytes: [UInt8]) -> BSONValue {
        .binary(BSONBinary(subtype: 0, data: Data(bytes)))
    }

    static func bytes(_ value: BSONValue?) -> [UInt8] {
        guard case .binary(let binary)? = value else { return [] }
        return [UInt8](binary.data)
    }

    /// The steps Test Connection reported, by kind, last report wins.
    final class StepLog: Sendable {
        private let steps = LockedValue<[ConnectionTestStep]>([])

        func record(_ step: ConnectionTestStep) {
            steps.withLock { $0.append(step) }
        }

        func last(_ kind: ConnectionTestStep.Kind) -> ConnectionTestStep? {
            steps.value.last { $0.kind == kind }
        }
    }
}

/// A small HTTP/1.1 server on 127.0.0.1 for tests: one request per connection, answered by `respond`, then closed.
final class TestHTTPServer: @unchecked Sendable {
    struct Request: Sendable {
        var method: String
        var path: String
        var query: [String: String]
        var headers: [String: String]
        var body: Data

        /// The body read as `application/x-www-form-urlencoded`.
        var form: [String: String] {
            var components = URLComponents()
            components.percentEncodedQuery = String(decoding: body, as: UTF8.self).replacingOccurrences(of: "+", with: "%20")
            return Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, last in last })
        }
    }

    struct Response: Sendable {
        var status: Int
        var headers: [String: String] = [:]
        var body = Data()

        static func json(_ text: String, status: Int = 200) -> Response {
            Response(status: status, headers: ["Content-Type": "application/json"], body: Data(text.utf8))
        }

        static func redirect(to location: String) -> Response {
            Response(status: 302, headers: ["Location": location])
        }

        static let notFound = Response(status: 404)
    }

    private let queue = DispatchQueue(label: "TestHTTPServer")
    private let listener: NWListener
    private let respond: @Sendable (Request) async -> Response
    private let boundPort = LockedValue<UInt16>(0)

    private init(respond: @escaping @Sendable (Request) async -> Response) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        self.respond = respond
    }

    /// A server listening on a free port of 127.0.0.1.
    static func start(_ respond: @escaping @Sendable (Request) async -> Response) async throws -> TestHTTPServer {
        let server = try TestHTTPServer(respond: respond)
        try await server.listen()
        return server
    }

    var port: UInt16 { boundPort.value }

    private func listen() async throws {
        let listener = listener
        let boundPort = boundPort
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let resumed = LockedValue(false)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    boundPort.set(listener.port?.rawValue ?? 0)
                    if !resumed.withLock({ value in defer { value = true }; return value }) { continuation.resume() }
                case .failed(let error):
                    if !resumed.withLock({ value in defer { value = true }; return value }) { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.start(queue: queue)
        }
    }

    var baseURL: String { "http://127.0.0.1:\(port)" }

    func stop() {
        listener.cancel()
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        read(connection, buffered: Data())
    }

    private func read(_ connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            var buffer = buffered
            if let data { buffer.append(data) }
            if let request = Self.parse(buffer) {
                let respond = self.respond
                Task {
                    let response = await respond(request)
                    connection.send(content: Self.encode(response), completion: .contentProcessed { _ in connection.cancel() })
                }
            } else if error != nil || isComplete {
                connection.cancel()
            } else {
                self.read(connection, buffered: buffer)
            }
        }
    }

    /// The request once its head and its body (by Content-Length) are in, else nil.
    private static func parse(_ buffer: Data) -> Request? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count == 3 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let body = buffer[end.upperBound...]
        guard body.count >= length else { return nil }
        let components = URLComponents(string: "http://127.0.0.1" + requestLine[1])
        let query = Dictionary((components?.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, last in last })
        return Request(method: String(requestLine[0]), path: components?.path ?? "", query: query, headers: headers, body: Data(body.prefix(length)))
    }

    private static func encode(_ response: Response) -> Data {
        var head = "HTTP/1.1 \(response.status) Status\r\nContent-Length: \(response.body.count)\r\nConnection: close\r\n"
        for (name, value) in response.headers { head += "\(name): \(value)\r\n" }
        return Data((head + "\r\n").utf8) + response.body
    }
}

/// The app's side of OIDC sign-in, scripted: it agrees or not when asked, and "opens" the sign-in page by fetching it
/// as a browser would, following the identity provider's redirect back to PuggleDB's listener.
final class ScriptedBrowser: OIDCSignIn, Sendable {
    let agrees: Bool
    /// False leaves the page open without signing in, as a person who walked away would.
    let finishesSignIn: Bool
    private let confirmationLog = LockedValue<[(provider: OIDCProviderInfo, connection: String)]>([])
    private let openedLog = LockedValue<[URL]>([])
    private let pages = LockedValue<[String]>([])

    init(agrees: Bool = true, finishesSignIn: Bool = true) {
        self.agrees = agrees
        self.finishesSignIn = finishesSignIn
    }

    var confirmations: [(provider: OIDCProviderInfo, connection: String)] { confirmationLog.value }
    var opened: [URL] { openedLog.value }
    /// The pages the listener answered the browser with.
    var shownPages: [String] { pages.value }

    func open(_ url: URL) async {
        openedLog.withLock { $0.append(url) }
        guard finishesSignIn else { return }
        let session = URLSession(configuration: .ephemeral)
        if let (data, _) = try? await session.data(from: url) {
            let page = String(decoding: data, as: UTF8.self)
            pages.withLock { $0.append(page) }
        }
    }

    func confirm(_ provider: OIDCProviderInfo, connectionName: String) async -> Bool {
        confirmationLog.withLock { $0.append((provider, connectionName)) }
        return agrees
    }
}
