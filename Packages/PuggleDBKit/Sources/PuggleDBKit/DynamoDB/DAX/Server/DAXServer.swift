import Foundation

/// A DAX cluster served in this process: DAX's protocol on one side, a DynamoDB endpoint on the other. Each item
/// operation a client sends is read (keys from the table's key schema, attributes from the cluster's attribute lists,
/// compiled expressions back into text) and handed to DynamoDB as its own request, and DynamoDB's reply or error goes
/// back as DAX sends it.
///
/// The made-up account's DAX connections run on one, its DynamoDB requests answered by the account's exchange; so
/// does the local stand-in's DAX front, over TCP. It caches nothing: every read reaches DynamoDB.
///
/// Every connection authorizes first, as with DAX: a request before `authorizeConnection`, or after five minutes, is
/// refused as unauthenticated, and with keys to check against (a list, or a lookup by access key ID) the signature is
/// checked. A server made with a lookup hands each connection's items to a backend of the keys it authorized with, so
/// a stand-in's DAX front reaches DynamoDB as the caller.
public final class DAXServer: Sendable {
    /// Keys a server checks signatures against.
    public struct Keys: Hashable, Sendable {
        public var accessKeyID: String
        public var secretAccessKey: String
        /// The session token the keys need, when they're temporary.
        public var sessionToken: String?

        public init(accessKeyID: String, secretAccessKey: String, sessionToken: String? = nil) {
            self.accessKeyID = accessKeyID
            self.secretAccessKey = secretAccessKey
            self.sessionToken = sessionToken
        }
    }

    /// What a lookup knows of an access key ID.
    public enum KeyStatus: Sendable {
        /// The keys, and the session token they need when they're temporary.
        case known(Keys)
        /// Temporary keys whose time is up.
        case expired
        case unknown
    }

    /// How long an authorization lasts.
    static let authorizationLifetime: TimeInterval = 300
    /// How far a signature's time may be from the server's.
    static let allowedSkew: TimeInterval = 900
    /// How long a table's key schema is kept before it's read again.
    static let keySchemaLifetime: TimeInterval = 10

    /// The region signatures must be for.
    public let region: String
    /// Where a connection's items are read and written, given the keys it authorized with (nil when any authorization
    /// is taken).
    private let makeBackend: @Sendable (Keys?) async throws -> DynamoDBClient
    /// What an access key ID's keys are; nil to take any well-formed authorization.
    private let lookup: (@Sendable (String) -> KeyStatus)?
    /// Where `endpoints` asks for the nodes first, when they can change (the made-up account's Add and Remove Nodes);
    /// nil, or nil from it, answers with `nodes`.
    private let nodeSource: (@Sendable () async -> [DAXEndpoint]?)?
    let now: @Sendable () -> Date
    private let state: LockedValue<State>

    private struct State: Sendable {
        var nodes: [DAXEndpoint]
        var lists: [[String]: Int] = [:]
        var names: [Int: [String]] = [:]
        var nextListID = 2
        /// Each table's key schema with when it was read, by the backend's scope and the table's name.
        var schemas: [String: (schema: DAXKeySchema, at: Date)] = [:]
        /// Each method served, by its operation's name, in order.
        var served: [String] = []
    }

    /// A server whose `nodes` are its cluster's (each with its address, port, role and zone), handing items to
    /// `backend`, checking signatures against `keys` when given, and asking `nodeSource` for the nodes each time a
    /// client asks for them, when given.
    public init(region: String, nodes: [DAXEndpoint], backend: DynamoDBClient, keys: [Keys]? = nil,
                nodeSource: (@Sendable () async -> [DAXEndpoint]?)? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.region = region
        makeBackend = { _ in backend }
        if let keys {
            lookup = { id in
                guard let known = keys.first(where: { $0.accessKeyID == id }) else { return .unknown }
                return .known(known)
            }
        } else {
            lookup = nil
        }
        self.nodeSource = nodeSource
        self.now = now
        state = LockedValue(State(nodes: nodes))
    }

    /// A server that checks each authorization against `keys` (by access key ID) and hands a connection's items to the
    /// backend `backend` makes for the keys it authorized with.
    public init(region: String, nodes: [DAXEndpoint], keys: @escaping @Sendable (String) -> KeyStatus,
                backend: @escaping @Sendable (Keys) async throws -> DynamoDBClient, now: @escaping @Sendable () -> Date = { Date() }) {
        self.region = region
        lookup = keys
        makeBackend = { caller in
            guard let caller else { throw DAXServerError(codes: [4, 23, 31, 33], message: "Authentication required",
                                                         errorCode: "MissingAuthenticationTokenException", status: 400) }
            return try await backend(caller)
        }
        nodeSource = nil
        self.now = now
        state = LockedValue(State(nodes: nodes))
    }

    /// The backend for a connection that authorized with `keys`.
    func backend(for keys: Keys?) async throws -> DynamoDBClient {
        try await makeBackend(keys)
    }

    /// The nodes as `endpoints` answers: from the node source when there is one and it knows them.
    func currentNodes() async -> [DAXEndpoint] {
        if let nodeSource, let fresh = await nodeSource(), !fresh.isEmpty {
            setNodes(fresh)
            return fresh
        }
        return nodes
    }

    /// The cluster's nodes, as `endpoints` lists them.
    public var nodes: [DAXEndpoint] {
        get { state.value.nodes }
    }

    /// Changes the nodes (the stand-in's failovers and resizes).
    public func setNodes(_ nodes: [DAXEndpoint]) {
        state.withLock { $0.nodes = nodes }
    }

    /// The operations served so far, in order ("GetItem", "DefineKeySchema"…).
    public var served: [String] { state.value.served }

    /// A new connection to one of the nodes. `output` gets the bytes to send back, in order; `close` is called when the
    /// server ends the connection (a preamble that isn't DAX's, bytes it can't read).
    public func connection(to node: DAXEndpoint, output: @escaping @Sendable ([UInt8]) -> Void, close: @escaping @Sendable () -> Void)
        -> DAXServerConnection {
        DAXServerConnection(server: self, node: node, output: output, close: close)
    }

    // MARK: Nodes made up for a cluster endpoint

    /// Nodes for a cluster endpoint, the first the leader, named as DAX names them: the cluster endpoint
    /// `shop.abc123.dax-clusters.us-west-2.amazonaws.com` has the nodes `shop-a.abc123.nodes.dax-clusters.…`,
    /// `shop-b…` (their node IDs are `shop-a`, `shop-b`), at private addresses 10.0.1.11, 10.0.2.12…, one per
    /// Availability Zone of `region`. The made-up account's clusters have these.
    public static func madeUpNodes(clusterEndpoint host: String, port: Int, region: String, count: Int = 3) -> [DAXEndpoint] {
        let labels = host.split(separator: ".").map(String.init)
        let cluster = labels.first ?? "cluster"
        let letters = Array("abcdefghijk").map(String.init)
        return (0..<max(1, min(count, letters.count))).map { index in
            let letter = letters[index]
            var hostname = "\(cluster)-\(letter)"
            if labels.count > 2 {
                hostname += "." + ([labels[1], "nodes"] + labels.dropFirst(2)).joined(separator: ".")
            } else if labels.count == 2 {
                hostname += "." + labels[1]
            }
            return DAXEndpoint(nodeID: index, hostname: hostname, address: "10.0.\(index + 1).\(11 + index)", port: port, role: index == 0 ? .leader : .replica,
                               availabilityZone: region + letters[index % 3], leaderSessionID: 1)
        }
    }

    // MARK: Shared state

    func noteServed(_ method: DAXMethod) {
        state.withLock { $0.served.append(method.operation) }
    }

    /// The number of a list of names, numbering it when it's new; 1 for none.
    func listID(_ names: [String]) -> Int {
        guard !names.isEmpty else { return 1 }
        return state.withLock { state in
            if let known = state.lists[names] { return known }
            let next = state.nextListID
            state.nextListID += 1
            state.lists[names] = next
            state.names[next] = names
            return next
        }
    }

    /// The names a list's number stands for; nil for a number never given.
    func names(_ listID: Int) -> [String]? {
        listID == 1 ? [] : state.value.names[listID]
    }

    /// A table's key schema, read with DescribeTable from `backend` and kept a few seconds for its `scope` (the
    /// account the keys reach).
    func keySchema(_ table: String, scope: String, backend: DynamoDBClient) async throws -> DAXKeySchema {
        let now = now()
        let key = scope + "\u{0}" + table
        if let known = state.value.schemas[key], now.timeIntervalSince(known.at) < Self.keySchemaLifetime { return known.schema }
        let description = try await backend.send(DynamoDBDescribeTableRequest(tableName: table))
        func attribute(_ name: String?) -> DAXKeySchema.Attribute? {
            guard let name, let type = description.attributeDefinitions.first(where: { $0.attributeName == name })?.attributeType else { return nil }
            return DAXKeySchema.Attribute(name: name, type: type)
        }
        guard let partition = attribute(description.keySchema.first { $0.keyType == .hash }?.attributeName) else {
            throw DAXServerError(codes: [4, 37, 38, 39, 46], message: "The table \(table) has no partition key.", errorCode: "ValidationException")
        }
        let schema = DAXKeySchema(partition: partition, sort: attribute(description.keySchema.first { $0.keyType == .range }?.attributeName))
        state.withLock { $0.schemas[key] = (schema, now) }
        return schema
    }

    /// Forgets a table's key schema (it was deleted, or made again).
    func forgetKeySchema(_ table: String, scope: String) {
        state.withLock { $0.schemas[scope + "\u{0}" + table] = nil }
    }

    // MARK: Authorization

    /// Why an `authorizeConnection` is refused (the codes and message the next request gets), or the keys it
    /// authorized with (nil when any authorization is taken).
    func authorize(accessKeyID: String, signature: String, stringToSign: String, sessionToken: String?) -> Result<Keys?, DAXServerError> {
        let lines = stringToSign.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let invalidSignature = DAXServerError(codes: [4, 23, 31, 32], message: "The request signature we calculated does not match the signature you provided.",
                                              errorCode: "InvalidSignatureException", status: 403)
        let invalidToken = DAXServerError(codes: [4, 23, 31, 32], message: "The security token included in the request is invalid.",
                                          errorCode: "UnrecognizedClientException", status: 400)
        guard lines.count == 4, lines[0] == "AWS4-HMAC-SHA256", let date = Self.amzDate(lines[1]) else { return .failure(invalidSignature) }
        let scope = lines[2].split(separator: "/").map(String.init)
        guard scope.count == 4, scope[0] == AWSSignatureV4.dateStamp(date), scope[1] == region, scope[2] == DAXAuthorization.service,
              scope[3] == "aws4_request" else {
            return .failure(DAXServerError(codes: [4, 23, 31, 32], message: "Credential should be scoped to a valid region and the dax service.",
                                           errorCode: "InvalidSignatureException", status: 403))
        }
        if abs(date.timeIntervalSince(now())) > Self.allowedSkew {
            return .failure(DAXServerError(codes: [4, 23, 31, 34], message: "Signature expired: \(lines[1]) is now earlier or later than the server's time.",
                                           errorCode: "InvalidSignatureException", status: 403))
        }
        guard let lookup else { return .success(nil) }
        let key: Keys
        switch lookup(accessKeyID) {
        case .unknown:
            return .failure(invalidToken)
        case .expired:
            return .failure(DAXServerError(codes: [4, 23, 31, 34], message: "The security token included in the request is expired",
                                           errorCode: "ExpiredTokenException", status: 400))
        case .known(let known):
            key = known
        }
        if let token = key.sessionToken, token != sessionToken { return .failure(invalidToken) }
        // Either form of the host may have been signed; the string sent says which.
        for host in [DAXAuthorization.signedHost, "https://" + DAXAuthorization.signedHost]
            where DAXAuthorization.stringToSign(region: region, date: date, host: host) == stringToSign {
            let expected = DAXAuthorization.signature(secretAccessKey: key.secretAccessKey, region: region, date: date, host: host)
            if Self.sameText(expected, signature) { return .success(key) }
        }
        return .failure(invalidSignature)
    }

    /// "20180227T183912Z" as a date.
    static func amzDate(_ text: String) -> Date? {
        let digits = Array(text.utf8)
        guard digits.count == 16, digits[8] == UInt8(ascii: "T"), digits[15] == UInt8(ascii: "Z") else { return nil }
        func number(_ range: Range<Int>) -> Int? { Int(String(decoding: digits[range], as: UTF8.self)) }
        guard let year = number(0..<4), let month = number(4..<6), let day = number(6..<8), let hour = number(9..<11), let minute = number(11..<13),
              let second = number(13..<15) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))
    }

    /// Compares two texts in time that doesn't depend on where they differ.
    private static func sameText(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        guard left.count == right.count else { return false }
        var difference: UInt8 = 0
        for index in left.indices { difference |= left[index] ^ right[index] }
        return difference == 0
    }

    // MARK: Errors

    /// DynamoDB's error as DAX sends it: `[4, 37, 38, 39, n]` for DynamoDB's own exceptions, `[3, 37, 54]` for its
    /// server errors, `[4, 37, 38, 42]` for a refused permission, and `[4, 37, 38, 39, 46]` with the message for the
    /// rest.
    static func serverError(_ error: DynamoDBError, reasons: [DAXServerError.Reason] = []) -> DAXServerError {
        let code = error.code
        let codes: [Int]
        if code == "InternalServerError" || code == "InternalFailure" || code == "ServiceUnavailable" {
            codes = [3, 37, 54]
        } else if code == "AccessDeniedException" {
            codes = [4, 37, 38, 42]
        } else if let fifth = DAXServerError.dynamoDBCodes.first(where: { $0.value == code })?.key {
            codes = [4, 37, 38, 39, fifth]
        } else {
            codes = [4, 37, 38, 39, 46]
        }
        let status = error.status > 0 ? error.status : (codes[0] == 4 ? 400 : 500)
        return DAXServerError(codes: codes, message: error.message, requestID: error.requestID ?? UUID().uuidString, errorCode: code, status: status,
                              cancellationReasons: reasons)
    }

    /// An error's bytes: the codes, the message, then the request's ID, DynamoDB's error code, the status and any
    /// cancellation reasons (code, message, item bytes, for each action).
    static func encode(_ error: DAXServerError) -> [UInt8] {
        var writer = DAXCBORWriter()
        writer.arrayHeader(error.codes.count)
        for code in error.codes { writer.int(code) }
        writer.text(error.message)
        writer.arrayHeader(error.cancellationReasons.isEmpty ? 3 : 4)
        writer.text(error.requestID ?? UUID().uuidString)
        if let code = error.errorCode { writer.text(code) } else { writer.null() }
        writer.int(error.httpStatus)
        if !error.cancellationReasons.isEmpty {
            writer.arrayHeader(error.cancellationReasons.count * 3)
            for reason in error.cancellationReasons {
                if let code = reason.code { writer.text(code) } else { writer.null() }
                if let message = reason.message { writer.text(message) } else { writer.null() }
                if let item = reason.item { writer.byteString(item) } else { writer.null() }
            }
        }
        return writer.bytes
    }
}

/// One client's connection to a `DAXServer`'s node: bytes in through `receive(_:)`, replies out through the
/// server's `output`, one request at a time in the order they came.
public actor DAXServerConnection {
    public let node: DAXEndpoint
    private let server: DAXServer
    private let output: @Sendable ([UInt8]) -> Void
    private let closeHandler: @Sendable () -> Void
    private var inbound = DAXCBORReader([], maximumDepth: DAXCBORReader.maximumRequestDepth)
    private var sawPreamble = false
    private var authorizedUntil: Date?
    private var refusal: DAXServerError?
    /// The keys the connection authorized with, and the backend made for them.
    private var caller: DAXServer.Keys?
    private var callerBackend: DynamoDBClient?
    private var isProcessing = false
    private(set) var isClosed = false

    init(server: DAXServer, node: DAXEndpoint, output: @escaping @Sendable ([UInt8]) -> Void, close: @escaping @Sendable () -> Void) {
        self.server = server
        self.node = node
        self.output = output
        closeHandler = close
    }

    /// Takes bytes the client sent, answering every whole request in them (and in bytes that come while it does).
    public func receive(_ bytes: [UInt8]) async {
        guard !isClosed else { return }
        inbound.append(bytes)
        guard !isProcessing else { return }
        isProcessing = true
        await process()
        isProcessing = false
    }

    /// Ends the connection from the server's side.
    public func close() {
        guard !isClosed else { return }
        isClosed = true
        closeHandler()
    }

    // MARK: Reading requests

    private enum Next {
        case item(DAXCBORItem)
        case incomplete
        case malformed
    }

    private static func next(_ reader: inout DAXCBORReader) -> Next {
        do {
            return .item(try reader.read())
        } catch .incomplete {
            return .incomplete
        } catch {
            return .malformed
        }
    }

    private func process() async {
        if !sawPreamble {
            var reader = inbound
            var items: [DAXCBORItem] = []
            while items.count < 5 {
                switch Self.next(&reader) {
                case .item(let item): items.append(item)
                case .incomplete: return
                case .malformed: return close()
                }
            }
            guard items[0].text == DAXProtocol.magic else { return close() }
            inbound = reader
            inbound.discardRead()
            sawPreamble = true
        }
        while !isClosed {
            var reader = inbound
            var head: [DAXCBORItem] = []
            while head.count < 2 {
                switch Self.next(&reader) {
                case .item(let item): head.append(item)
                case .incomplete: return
                case .malformed: return close()
                }
            }
            guard head[0].int == DAXProtocol.service, let number = head[1].int else { return close() }
            guard let method = DAXMethod(rawValue: Int64(number)) else {
                // Its arguments can't be told from the next request's, so the connection ends after the error.
                output(DAXServer.encode(DAXServerError(codes: [4, 37, 38, 44], message: "NotImplemented", errorCode: "NotImplementedException")))
                return close()
            }
            var arguments: [DAXCBORItem] = []
            while arguments.count < DAXServerHandlers.argumentCount(method) {
                switch Self.next(&reader) {
                case .item(let item): arguments.append(item)
                case .incomplete: return
                case .malformed: return close()
                }
            }
            inbound = reader
            inbound.discardRead()
            await answer(method, arguments)
        }
    }

    private func answer(_ method: DAXMethod, _ arguments: [DAXCBORItem]) async {
        if method == .authorizeConnection {
            let toSign = arguments[2].bytes.flatMap { String(bytes: $0, encoding: .utf8) } ?? arguments[2].text ?? ""
            switch server.authorize(accessKeyID: arguments[0].text ?? "", signature: arguments[1].text ?? "", stringToSign: toSign,
                                    sessionToken: arguments[3].text) {
            case .failure(let refused):
                refusal = refused
                authorizedUntil = nil
            case .success(let keys):
                refusal = nil
                authorizedUntil = server.now().addingTimeInterval(DAXServer.authorizationLifetime)
                if keys != caller {
                    caller = keys
                    callerBackend = nil
                }
            }
            return
        }
        if let refusal {
            self.refusal = nil
            output(DAXServer.encode(refusal))
            return
        }
        guard let until = authorizedUntil, until > server.now() else {
            let expired = authorizedUntil != nil
            output(DAXServer.encode(DAXServerError(codes: [4, 23, 31, expired ? 34 : 33],
                                                   message: expired ? "The connection's authorization has expired." : "Authentication required",
                                                   errorCode: expired ? "ExpiredTokenException" : "MissingAuthenticationTokenException",
                                                   status: 400)))
            return
        }
        server.noteServed(method)
        do {
            let backend: DynamoDBClient
            if let known = callerBackend {
                backend = known
            } else {
                backend = try await server.backend(for: caller)
                callerBackend = backend
            }
            var writer = DAXCBORWriter()
            writer.arrayHeader(0)
            try await DAXServerHandlers(server: server, node: node, backend: backend, scope: caller?.accessKeyID ?? "").handle(method, arguments, into: &writer)
            output(writer.bytes)
        } catch let error as DAXServerError {
            output(DAXServer.encode(error))
        } catch let error as DynamoDBError {
            output(DAXServer.encode(DAXServer.serverError(error)))
        } catch is CancellationError {
            close()
        } catch {
            output(DAXServer.encode(DAXServerError(codes: [4, 37, 38, 39, 46], message: Self.sentence(error), errorCode: "ValidationException")))
        }
    }

    private static func sentence(_ error: any Error) -> String {
        if let problem = error as? DAXKeyProblem { return problem.message }
        if let unreadable = error as? DAXAttributeValues.Unreadable { return "One or more parameter values were invalid: " + unreadable.detail }
        if let malformed = error as? DAXExpressionDecompiler.Malformed { return "Invalid expression: " + malformed.detail }
        return (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }
}
