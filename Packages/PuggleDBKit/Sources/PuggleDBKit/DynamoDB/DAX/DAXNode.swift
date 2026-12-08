import Foundation

/// A node of a DAX cluster as `endpoints` lists it.
public struct DAXEndpoint: Hashable, Sendable {
    public enum Role: Hashable, Sendable {
        /// The primary node, which writes go to.
        case leader
        case replica
        /// The cluster endpoint itself, when the nodes can't be reached one by one.
        case clusterEndpoint
        case unknown(Int)
    }

    public var nodeID: Int?
    /// The node's own host name, for showing.
    public var hostname: String?
    /// The address connections go to: an IP address, or the cluster endpoint's host.
    public var address: String
    public var port: Int
    public var role: Role
    public var availabilityZone: String?
    /// Changes when another node becomes the primary.
    public var leaderSessionID: Int?

    public init(nodeID: Int? = nil, hostname: String? = nil, address: String, port: Int, role: Role, availabilityZone: String? = nil,
                leaderSessionID: Int? = nil) {
        self.nodeID = nodeID
        self.hostname = hostname
        self.address = address
        self.port = port
        self.role = role
        self.availabilityZone = availabilityZone
        self.leaderSessionID = leaderSessionID
    }

    /// "10.0.1.15:8111".
    public var place: String { HostAddress(host: address, port: port).displayString }

    /// The endpoints from `endpoints`' reply: an array of maps keyed 0 node ID, 1 host name, 2 address (4 or 16
    /// bytes), 3 port, 4 role (1 primary, 2 replica), 5 Availability Zone, 6 leader session. Other keys are ignored.
    static func list(_ item: DAXCBORItem) throws -> [DAXEndpoint] {
        guard let entries = item.array else { throw DAXUnreadableReply("an endpoint list that isn't an array") }
        return try entries.map { entry in
            guard entry.map != nil, let bytes = entry.member(2)?.bytes, let port = entry.member(3)?.int else {
                throw DAXUnreadableReply("an endpoint without its address and port")
            }
            guard let address = address(bytes) else { throw DAXUnreadableReply("an endpoint address of \(bytes.count) bytes") }
            let role: Role = switch entry.member(4)?.int {
            case 1?: .leader
            case 2?: .replica
            case let other?: .unknown(other)
            case nil: .unknown(0)
            }
            return DAXEndpoint(nodeID: entry.member(0)?.int, hostname: entry.member(1)?.text, address: address, port: port, role: role,
                               availabilityZone: entry.member(5)?.text, leaderSessionID: entry.member(6)?.int)
        }
    }

    /// An IPv4 or IPv6 address's text.
    static func address(_ bytes: [UInt8]) -> String? {
        switch bytes.count {
        case 4:
            return bytes.map(String.init).joined(separator: ".")
        case 16:
            return stride(from: 0, to: 16, by: 2).map { String(UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1]), radix: 16) }.joined(separator: ":")
        default:
            return nil
        }
    }
}

/// What every node's connections share: how streams open, the keys and region they authorize with, and the limits.
struct DAXNodeSettings: Sendable {
    var opener: DAXStreamOpener
    var credentials: any AWSCredentialsProviding
    var region: String
    var connectTimeout: Duration
    var requestTimeout: Duration
    /// Connections idle this long are closed rather than used again.
    var idleLimit: Duration = .seconds(30)
    /// The most idle connections kept per node.
    var maximumIdle = 8
    /// How long a table's key schema is used before it's asked for again.
    var keySchemaLifetime: Duration = .seconds(60)
    /// The most attribute lists remembered per node, each way.
    var maximumAttributeLists = 1000
    /// The connections' session: one random number per cluster.
    var session = Int64.random(in: 1...Int64.max)
    /// Turns a request's time into its signature's; tests fix it.
    var now: @Sendable () -> Date = { Date() }
}

/// One node: a pool of connections (one request on each at a time), and what the node has said about tables' keys and
/// attribute lists, which DAX numbers per node.
actor DAXNode: DAXLookups {
    nonisolated let endpoint: DAXEndpoint
    private let settings: DAXNodeSettings
    private var idle: [DAXConnection] = []
    private var keySchemas: [String: (schema: DAXKeySchema, at: ContinuousClock.Instant)] = [:]
    private var listIDs: [[String]: Int] = [:]
    private var listNames: [Int: [String]] = [:]
    private var isClosed = false

    init(endpoint: DAXEndpoint, settings: DAXNodeSettings) {
        self.endpoint = endpoint
        self.settings = settings
    }

    /// Sends a request on a free connection (opening one when none is) and returns its reply's values. Throws
    /// `DAXServerError`, `DAXTransportError`, the keys' errors and `CancellationError`.
    func call(_ method: DAXMethod, arguments: [UInt8]) async throws -> [DAXCBORItem] {
        let credentials = try await settings.credentials.credentials()
        let connection = try await connection()
        do {
            let values = try await connection.call(method, arguments: arguments, credentials: credentials, region: settings.region,
                                                   timeout: settings.requestTimeout)
            await release(connection)
            return values
        } catch let error as DAXServerError {
            await release(connection)
            throw error
        } catch {
            await connection.close()
            throw error
        }
    }

    /// Closes every idle connection; connections in use close when their request ends.
    func close() async {
        isClosed = true
        let connections = idle
        idle = []
        for connection in connections { await connection.close() }
    }

    private func connection() async throws -> DAXConnection {
        while let candidate = idle.popLast() {
            if await candidate.isReusable(idleLimit: settings.idleLimit) { return candidate }
            await candidate.close()
        }
        guard !isClosed else { throw DAXTransportError(kind: .notSent, description: "The DAX connection was closed.", place: endpoint.place) }
        let stream: any DAXByteStream
        do {
            stream = try await settings.opener.open(host: endpoint.address, port: endpoint.port, timeout: settings.connectTimeout)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw DAXTransportError(kind: .notSent, description: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription,
                                    place: endpoint.place)
        }
        return try await DAXConnection.open(stream: stream, place: endpoint.place, session: settings.session, now: settings.now)
    }

    private func release(_ connection: DAXConnection) async {
        guard !isClosed, idle.count < settings.maximumIdle, await connection.isReusable(idleLimit: settings.idleLimit) else {
            await connection.close()
            return
        }
        idle.append(connection)
    }

    // MARK: Lookups

    func keySchema(_ table: String) async throws -> DAXKeySchema {
        if let known = keySchemas[table], ContinuousClock.now - known.at < settings.keySchemaLifetime { return known.schema }
        var writer = DAXCBORWriter()
        writer.byteString(Array(table.utf8))
        let values = try await call(.defineKeySchema, arguments: writer.bytes)
        let schema: DAXKeySchema
        do {
            schema = try DAXKeySchema(values.first ?? .null)
        } catch {
            throw DAXUnreadableReply(error)
        }
        keySchemas[table] = (schema, ContinuousClock.now)
        return schema
    }

    /// Forgets a table's key schema, after the node said the table isn't there.
    func forgetKeySchema(_ table: String) {
        keySchemas[table] = nil
    }

    func attributeListID(_ names: [String]) async throws -> Int {
        if names.isEmpty { return 1 }
        if let known = listIDs[names] { return known }
        var writer = DAXCBORWriter()
        writer.arrayHeader(names.count)
        for name in names { writer.text(name) }
        let values = try await call(.defineAttributeListId, arguments: writer.bytes)
        guard let id = values.first?.int else { throw DAXUnreadableReply("an attribute list number that isn't a number") }
        remember(id, names)
        return id
    }

    func attributeNames(_ listID: Int) async throws -> [String] {
        if listID == 1 { return [] }
        if let known = listNames[listID] { return known }
        var writer = DAXCBORWriter()
        writer.int(listID)
        let values = try await call(.defineAttributeList, arguments: writer.bytes)
        guard let entries = values.first?.array else { throw DAXUnreadableReply("an attribute list that isn't an array") }
        let names = entries.compactMap(\.text)
        guard names.count == entries.count else { throw DAXUnreadableReply("an attribute list with a name that isn't text") }
        remember(listID, names)
        return names
    }

    private func remember(_ id: Int, _ names: [String]) {
        if listIDs.count >= settings.maximumAttributeLists { listIDs = [:] }
        if listNames.count >= settings.maximumAttributeLists { listNames = [:] }
        listIDs[names] = id
        listNames[id] = names
    }

    /// The nodes the cluster lists (`endpoints`).
    func endpoints() async throws -> [DAXEndpoint] {
        let values = try await call(.endpoints, arguments: [])
        return try DAXEndpoint.list(values.first ?? .null)
    }
}
