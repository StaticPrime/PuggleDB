import Foundation
@testable import PuggleDBKit

// An in-process DAX cluster for the client's tests: it reads DAX's requests from the bytes the client sends and
// answers from tables in memory, with errors, slow nodes and unreachable nodes on request. Expressions are evaluated
// as far as the tests use them: comparisons, BETWEEN, begins_with, AND, attribute_exists and attribute_not_exists in
// conditions; SET (with +), REMOVE in updates; top-level and nested paths in projections.

/// Hex text ("c1 1c 00 00" or "c11c0000") as bytes.
func daxBytes(_ hex: String) -> [UInt8] {
    let digits = hex.filter(\.isHexDigit)
    var bytes: [UInt8] = []
    var index = digits.startIndex
    while index < digits.endIndex {
        let next = digits.index(index, offsetBy: 2)
        bytes.append(UInt8(digits[index..<next], radix: 16)!)
        index = next
    }
    return bytes
}

/// Bytes as hex text, "c1 1c 00 00".
func daxHex(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
}

/// A text's UTF-8 as hex, for writing vectors with strings in them.
func daxText(_ text: String) -> String {
    daxHex(Array(text.utf8))
}

/// Keys that never change.
struct DAXTestCredentials: AWSCredentialsProviding {
    var keys = AWSCredentials(accessKeyID: "AKIDEXAMPLE", secretAccessKey: "secret")
    func credentials() async throws -> AWSCredentials { keys }
    func refused() async {}
}

/// Lookups answered from fixed schemas and lists, for encoding tests without a node.
final class DAXTestLookups: DAXLookups {
    let schemas: [String: DAXKeySchema]
    private let lists = LockedValue<[[String]: Int]>([:])

    init(_ schemas: [String: DAXKeySchema]) {
        self.schemas = schemas
    }

    func keySchema(_ table: String) async throws -> DAXKeySchema {
        guard let schema = schemas[table] else { throw DAXServerError(codes: [4, 37, 38, 39, 41], message: "Requested resource not found") }
        return schema
    }

    func attributeListID(_ names: [String]) async throws -> Int {
        lists.withLock { lists in
            if let known = lists[names] { return known }
            let next = lists.count + 2
            lists[names] = next
            return next
        }
    }

    func attributeNames(_ listID: Int) async throws -> [String] {
        lists.withLock { lists in lists.first { $0.value == listID }?.key ?? [] }
    }
}

/// A table of the fake cluster.
struct DAXFakeTable {
    var schema: DAXKeySchema
    /// Items in the order they sort by key.
    var items: [DynamoDBItem] = []

    func index(of key: DynamoDBItem) -> Int? {
        items.firstIndex { item in schema.names.allSatisfy { item[$0] == key[$0] } }
    }

    mutating func sort() {
        items.sort { DAXFakeTable.precedes($0, $1, schema: schema) }
    }

    static func precedes(_ lhs: DynamoDBItem, _ rhs: DynamoDBItem, schema: DAXKeySchema) -> Bool {
        for name in schema.names {
            guard let left = lhs[name], let right = rhs[name], left != right else { continue }
            return DAXFakeEvaluator.compare(left, right) < 0
        }
        return false
    }
}

/// The fake cluster's state, shared by its connections.
final class DAXFakeCluster: @unchecked Sendable {
    private let lock = NSLock()
    var tables: [String: DAXFakeTable] = [:]
    var lists: [Int: [String]] = [:]
    var endpoints: [DAXEndpoint] = []
    /// Addresses that refuse connections.
    var unreachable: Set<String> = []
    /// Errors sent instead of the next replies to a method, first first.
    var scriptedErrors: [DAXMethod: [DAXServerError]] = [:]
    /// Requests are refused with [4, 23, 31, 33] until the connection authorizes.
    var requiresAuthorization = true
    /// Every request received: the address and port it came to, and its method.
    var received: [(place: String, method: DAXMethod)] = []
    /// Every authorization: the key ID, the signature, the string signed and the session token.
    var authorizations: [(keyID: String, signature: String, stringToSign: String, token: String?)] = []
    /// Every preamble's session and user agent.
    var preambles: [(session: DAXCBORItem, userAgent: String?)] = []
    /// The most items a BatchGetItem reads per call; the rest come back unprocessed.
    var batchGetLimit = 100
    /// Replies to these methods never come.
    var silentMethods: Set<DAXMethod> = []

    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// A table with a partition key and maybe a sort key.
    func addTable(_ name: String, partition: (String, DynamoDBValueType), sort: (String, DynamoDBValueType)? = nil) {
        locked {
            tables[name] = DAXFakeTable(schema: DAXKeySchema(partition: .init(name: partition.0, type: partition.1),
                                                             sort: sort.map { .init(name: $0.0, type: $0.1) }))
        }
    }

    func put(_ item: DynamoDBItem, in table: String) {
        locked {
            if let index = tables[table]?.index(of: item) {
                tables[table]?.items[index] = item
            } else {
                tables[table]?.items.append(item)
            }
            tables[table]?.sort()
        }
    }

    func item(_ key: DynamoDBItem, in table: String) -> DynamoDBItem? {
        locked { tables[table].flatMap { table in table.index(of: key).map { table.items[$0] } } }
    }

    func methods(at place: String? = nil) -> [DAXMethod] {
        locked { received.filter { place == nil || $0.place == place }.map(\.method) }
    }

    /// Opens a connection, as `DAXStreamOpener.replacement`.
    func open(host: String, port: Int) throws -> any DAXByteStream {
        let place = HostAddress(host: host, port: port).displayString
        if locked({ unreachable.contains(host) }) {
            throw DatabaseError.connection(message: "\(place) refused the connection.")
        }
        return DAXFakeStream(cluster: self, place: place)
    }

    /// A stream opener for the fake.
    var opener: DAXStreamOpener {
        DAXStreamOpener(replacement: { [self] host, port in try open(host: host, port: port) })
    }

    /// Node settings for the fake, with short limits.
    func settings(region: String = "us-east-1", credentials: any AWSCredentialsProviding = DAXTestCredentials(),
                  requestTimeout: Duration = .seconds(5)) -> DAXNodeSettings {
        DAXNodeSettings(opener: opener, credentials: credentials, region: region, connectTimeout: .seconds(1), requestTimeout: requestTimeout)
    }

    // MARK: Attribute lists

    func listID(_ names: [String]) -> Int {
        if names.isEmpty { return 1 }
        if let known = lists.first(where: { $0.value == names })?.key { return known }
        let next = (lists.keys.max() ?? 1) + 1
        lists[next] = names
        return next
    }

    func valueBytes(_ item: DynamoDBItem, schema: DAXKeySchema) -> [UInt8] {
        let names = DAXKeys.nonKeyNames(of: item, schema: schema)
        return DAXKeys.encodeValues(item, names: names, listID: listID(names))
    }

    func readValues(_ bytes: [UInt8], key: DynamoDBItem) throws -> DynamoDBItem {
        let decoded = try DAXKeys.decodeValues(bytes)
        let names = decoded.listID == 1 ? [] : lists[decoded.listID] ?? []
        guard names.count == decoded.values.count else { throw DAXFakeFailure.validation("bad attribute list") }
        var item = key
        for (name, value) in zip(names, decoded.values) { item[name] = value }
        return item
    }
}

/// Why the fake refuses a request.
enum DAXFakeFailure: Error {
    case validation(String)
    case notFound
    case conditionFailed
    case server(DAXServerError)
}

/// One connection to the fake: requests are answered as soon as they're sent.
final class DAXFakeStream: DAXByteStream, @unchecked Sendable {
    private let cluster: DAXFakeCluster
    private let place: String
    private let lock = NSLock()
    private var inbound = DAXCBORReader([])
    private var outbound: [UInt8] = []
    private var sawPreamble = false
    private var isAuthorized = false
    private var closed = false
    private var waiting: CheckedContinuation<[UInt8], any Error>?

    init(cluster: DAXFakeCluster, place: String) {
        self.cluster = cluster
        self.place = place
    }

    var hasEnded: Bool { lock.withLock { closed } }

    func send(_ bytes: [UInt8]) async throws {
        try lock.withLock {
            if closed { throw DatabaseError.connection(message: "\(place) closed the connection.") }
            inbound.append(bytes)
            process()
        }
    }

    func receive() async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock {
                if !outbound.isEmpty {
                    let bytes = outbound
                    outbound = []
                    continuation.resume(returning: bytes)
                } else if closed {
                    continuation.resume(throwing: DatabaseError.connection(message: "\(place) closed the connection."))
                } else {
                    waiting = continuation
                }
            }
        }
    }

    func close() {
        lock.withLock {
            closed = true
            waiting?.resume(throwing: DatabaseError.connection(message: "\(place) closed the connection."))
            waiting = nil
        }
    }

    // MARK: Requests

    private func process() {
        if !sawPreamble {
            var reader = inbound
            guard let items = try? (0..<5).map({ _ in try reader.read() }) else { return }
            inbound = reader
            inbound.discardRead()
            sawPreamble = true
            let agent = items[3].map?.first { $0.key.text == "UserAgent" }?.value.text
            cluster.locked { cluster.preambles.append((items[2], agent)) }
        }
        while true {
            var reader = inbound
            guard let service = try? reader.read(), service.int == 1, let methodItem = try? reader.read(), let number = methodItem.int,
                  let method = DAXMethod(rawValue: Int64(number)) else { return }
            var arguments: [DAXCBORItem] = []
            for _ in 0..<Self.argumentCount(method) {
                guard let argument = try? reader.read() else { return }
                arguments.append(argument)
            }
            inbound = reader
            inbound.discardRead()
            answer(method, arguments)
        }
    }

    static func argumentCount(_ method: DAXMethod) -> Int {
        switch method {
        case .authorizeConnection: 5
        case .defineAttributeList, .defineAttributeListId, .defineKeySchema: 1
        case .endpoints: 0
        case .getItem, .deleteItem, .updateItem, .query: 3
        case .putItem, .transactGetItems: 4
        case .scan, .batchGetItem, .batchWriteItem: 2
        case .transactWriteItems: 9
        }
    }

    private func answer(_ method: DAXMethod, _ arguments: [DAXCBORItem]) {
        if method == .authorizeConnection {
            isAuthorized = true
            let toSign = arguments[2].bytes.flatMap { String(bytes: $0, encoding: .utf8) } ?? ""
            cluster.locked {
                cluster.authorizations.append((arguments[0].text ?? "", arguments[1].text ?? "", toSign, arguments[3].text))
            }
            return
        }
        let (scripted, silent, requiresAuthorization) = cluster.locked { () -> (DAXServerError?, Bool, Bool) in
            cluster.received.append((place, method))
            var error: DAXServerError?
            if var queue = cluster.scriptedErrors[method], !queue.isEmpty {
                error = queue.removeFirst()
                cluster.scriptedErrors[method] = queue
            }
            return (error, cluster.silentMethods.contains(method), cluster.requiresAuthorization)
        }
        if silent { return }
        if requiresAuthorization, !isAuthorized {
            writeError(DAXServerError(codes: [4, 23, 31, 33], message: "Authentication required", errorCode: "AuthenticationRequiredException"))
            return
        }
        if let scripted {
            writeError(scripted)
            return
        }
        do {
            var writer = DAXCBORWriter()
            writer.arrayHeader(0)
            try cluster.locked { try DAXFakeHandlers(cluster: cluster).handle(method, arguments, into: &writer) }
            deliver(writer.bytes)
        } catch DAXFakeFailure.validation(let message) {
            writeError(DAXServerError(codes: [4, 37, 38, 39, 46], message: message))
        } catch DAXFakeFailure.notFound {
            writeError(DAXServerError(codes: [4, 37, 38, 39, 41], message: "Requested resource not found"))
        } catch DAXFakeFailure.conditionFailed {
            writeError(DAXServerError(codes: [4, 37, 38, 39, 43], message: "The conditional request failed"))
        } catch DAXFakeFailure.server(let error) {
            writeError(error)
        } catch {
            writeError(DAXServerError(codes: [4, 37, 38, 39, 46], message: "\(error)"))
        }
    }

    private func writeError(_ error: DAXServerError) {
        var writer = DAXCBORWriter()
        writer.arrayHeader(error.codes.count)
        for code in error.codes { writer.int(code) }
        writer.text(error.message)
        writer.arrayHeader(error.cancellationReasons.isEmpty ? 3 : 4)
        writer.text("request-1")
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
        deliver(writer.bytes)
    }

    private func deliver(_ bytes: [UInt8]) {
        if let waiting {
            self.waiting = nil
            waiting.resume(returning: bytes)
        } else {
            outbound += bytes
        }
    }
}

/// The fake's answers, run under the cluster's lock.
struct DAXFakeHandlers {
    let cluster: DAXFakeCluster

    func handle(_ method: DAXMethod, _ arguments: [DAXCBORItem], into writer: inout DAXCBORWriter) throws {
        switch method {
        case .authorizeConnection:
            break
        case .endpoints:
            writer.arrayHeader(cluster.endpoints.count)
            for endpoint in cluster.endpoints {
                writer.mapHeader(7)
                writer.int(0); writer.int(endpoint.nodeID ?? 0)
                writer.int(1); writer.text(endpoint.hostname ?? endpoint.address)
                writer.int(2); writer.byteString(endpoint.address.split(separator: ".").compactMap { UInt8($0) })
                writer.int(3); writer.int(endpoint.port)
                writer.int(4); writer.int(endpoint.role == .leader ? 1 : 2)
                writer.int(5); writer.text(endpoint.availabilityZone ?? "us-east-1a")
                writer.int(6); writer.int(endpoint.leaderSessionID ?? 0)
            }
        case .defineKeySchema:
            let schema = try table(arguments[0]).schema
            writer.mapHeader(schema.names.count)
            writer.text(schema.partition.name); writer.text(schema.partition.type.rawValue)
            if let sort = schema.sort { writer.text(sort.name); writer.text(sort.type.rawValue) }
        case .defineAttributeListId:
            writer.int(cluster.listID((arguments[0].array ?? []).compactMap(\.text)))
        case .defineAttributeList:
            let names = cluster.lists[arguments[0].int ?? 0] ?? []
            writer.arrayHeader(names.count)
            for name in names { writer.text(name) }
        case .getItem:
            let name = tableName(arguments[0])
            let table = try self.table(arguments[0])
            let key = try DAXKeys.decode(arguments[1].bytes ?? [], schema: table.schema)
            let item = table.index(of: key).map { table.items[$0] }
            let projection = try paths(arguments[2].member(0))
            writer.mapHeader(arguments[2].member(3) == nil ? 1 : 2)
            writer.int(0)
            writeItem(item, schema: table.schema, projection: projection, into: &writer)
            if arguments[2].member(3) != nil {
                writer.int(1)
                writeCapacity(name, units: 0.5, into: &writer)
            }
        case .putItem:
            let name = tableName(arguments[0])
            var table = try self.table(arguments[0])
            let key = try DAXKeys.decode(arguments[1].bytes ?? [], schema: table.schema)
            let item = try cluster.readValues(arguments[2].bytes ?? [], key: key)
            let old = table.index(of: key).map { table.items[$0] }
            try check(arguments[3].member(4), on: old)
            if let index = table.index(of: key) { table.items[index] = item } else { table.items.append(item) }
            table.sort()
            cluster.tables[name] = table
            writeWriteReply(old: old, new: item, schema: table.schema, kwargs: arguments[3], into: &writer)
        case .updateItem:
            let name = tableName(arguments[0])
            var table = try self.table(arguments[0])
            let key = try DAXKeys.decode(arguments[1].bytes ?? [], schema: table.schema)
            let old = table.index(of: key).map { table.items[$0] }
            try check(arguments[2].member(4), on: old)
            var item = old ?? key
            var changed: [String] = []
            if let update = try compiled(arguments[2].member(8)) {
                for action in update.expression.array ?? [] {
                    let parts = action.array ?? []
                    let path = DAXFakeEvaluator.path(parts[1])
                    changed.append(path.first ?? "")
                    switch parts.first?.int {
                    case 19: item = DAXFakeEvaluator.set(item, path: path, to: try DAXFakeEvaluator.operand(parts[2], item: item, values: update.values))
                    case 22: item = DAXFakeEvaluator.set(item, path: path, to: nil)
                    default: throw DAXFakeFailure.validation("unsupported update action")
                    }
                }
            }
            if let index = table.index(of: key) { table.items[index] = item } else { table.items.append(item) }
            table.sort()
            cluster.tables[name] = table
            writeWriteReply(old: old, new: item, schema: table.schema, kwargs: arguments[2], changed: changed, into: &writer)
        case .deleteItem:
            let name = tableName(arguments[0])
            var table = try self.table(arguments[0])
            let key = try DAXKeys.decode(arguments[1].bytes ?? [], schema: table.schema)
            let old = table.index(of: key).map { table.items[$0] }
            try check(arguments[2].member(4), on: old)
            if let index = table.index(of: key) { table.items.remove(at: index) }
            cluster.tables[name] = table
            writeWriteReply(old: old, new: nil, schema: table.schema, kwargs: arguments[2], into: &writer)
        case .query:
            let table = try self.table(arguments[0])
            guard let condition = try compiled(arguments[1]) else { throw DAXFakeFailure.validation("a query needs a key condition") }
            var items = try table.items.filter { try DAXFakeEvaluator.holds(condition.expression, item: $0, values: condition.values) }
            if arguments[2].member(14)?.int == 0 { items.reverse() }
            try writePage(items, table: table, kwargs: arguments[2], into: &writer)
        case .scan:
            let table = try self.table(arguments[0])
            try writePage(table.items, table: table, kwargs: arguments[1], into: &writer)
        case .batchGetItem:
            var responses: [(String, [DynamoDBItem], [DynamoDBAttributePath]?)] = []
            var unprocessed: [(String, [[UInt8]])] = []
            var read = 0
            for pair in arguments[0].map ?? [] {
                let name = pair.key.text ?? ""
                guard let table = cluster.tables[name] else { throw DAXFakeFailure.notFound }
                let parts = pair.value.array ?? []
                let projection = try paths(parts[1].isNull ? nil : parts[1])
                var found: [DynamoDBItem] = []
                var left: [[UInt8]] = []
                for keyItem in parts[2].array ?? [] {
                    let bytes = keyItem.bytes ?? []
                    if read >= cluster.batchGetLimit {
                        left.append(bytes)
                        continue
                    }
                    read += 1
                    let key = try DAXKeys.decode(bytes, schema: table.schema)
                    if let index = table.index(of: key) { found.append(table.items[index]) }
                }
                responses.append((name, found, projection))
                if !left.isEmpty { unprocessed.append((name, left)) }
            }
            writer.arrayHeader(2)
            writer.mapHeader(responses.count)
            for (name, items, projection) in responses {
                writer.text(name)
                let schema = cluster.tables[name]!.schema
                if let projection {
                    writer.arrayHeader(items.count)
                    for item in items { writeProjected(item, paths: projection, into: &writer) }
                } else {
                    writer.arrayHeader(items.count * 2)
                    for item in items {
                        writer.byteString(try DAXKeys.encode(item.only(schema.names), schema: schema))
                        writer.byteString(cluster.valueBytes(item, schema: schema))
                    }
                }
            }
            writer.mapHeader(unprocessed.count)
            for (name, keys) in unprocessed {
                writer.text(name)
                writer.arrayHeader(keys.count)
                for key in keys { writer.byteString(key) }
            }
            writer.arrayHeader(0)
        case .batchWriteItem:
            for pair in arguments[0].map ?? [] {
                let name = pair.key.text ?? ""
                guard var table = cluster.tables[name] else { throw DAXFakeFailure.notFound }
                let entries = pair.value.array ?? []
                for index in stride(from: 0, to: entries.count, by: 2) {
                    let key = try DAXKeys.decode(entries[index].bytes ?? [], schema: table.schema)
                    if let values = entries[index + 1].bytes {
                        let item = try cluster.readValues(values, key: key)
                        if let at = table.index(of: key) { table.items[at] = item } else { table.items.append(item) }
                    } else if let at = table.index(of: key) {
                        table.items.remove(at: at)
                    }
                }
                table.sort()
                cluster.tables[name] = table
            }
            writer.null()
            writer.arrayHeader(0)
            writer.mapHeader(0)
        case .transactGetItems:
            let names = arguments[0].array ?? []
            let keys = arguments[1].array ?? []
            let projections = arguments[2].array ?? []
            writer.arrayHeader(2)
            writer.arrayHeader(names.count)
            for index in names.indices {
                let table = try self.table(names[index])
                let key = try DAXKeys.decode(keys[index].bytes ?? [], schema: table.schema)
                let item = table.index(of: key).map { table.items[$0] }
                writeItem(item, schema: table.schema, projection: try paths(projections[index].isNull ? nil : projections[index]), into: &writer)
            }
            writer.arrayHeader(0)
        case .transactWriteItems:
            let operations = arguments[0].array ?? []
            let names = arguments[1].array ?? []
            let keys = arguments[2].array ?? []
            let values = arguments[3].array ?? []
            let returns = arguments[5].array ?? []
            let conditions = arguments[6].array ?? []
            let updates = arguments[7].array ?? []
            var reasons: [DAXServerError.Reason] = []
            var failed = false
            for index in operations.indices {
                let table = try self.table(names[index])
                let key = try DAXKeys.decode(keys[index].bytes ?? [], schema: table.schema)
                let old = table.index(of: key).map { table.items[$0] }
                do {
                    try check(conditions[index], on: old)
                    reasons.append(.init(code: "None"))
                } catch DAXFakeFailure.conditionFailed {
                    failed = true
                    let item = returns[index].int == 2 ? old.map { cluster.valueBytes($0, schema: table.schema) } : nil
                    reasons.append(.init(code: "ConditionalCheckFailed", message: "The conditional request failed", item: item))
                }
            }
            if failed {
                throw DAXFakeFailure.server(DAXServerError(codes: [4, 37, 38, 39, 58],
                                                           message: "Transaction cancelled, please refer cancellation reasons for specific reasons",
                                                           cancellationReasons: reasons))
            }
            for index in operations.indices {
                let name = tableName(names[index])
                var table = try self.table(names[index])
                let key = try DAXKeys.decode(keys[index].bytes ?? [], schema: table.schema)
                switch operations[index].int {
                case 2:
                    let item = try cluster.readValues(values[index].bytes ?? [], key: key)
                    if let at = table.index(of: key) { table.items[at] = item } else { table.items.append(item) }
                case 7:
                    if let at = table.index(of: key) { table.items.remove(at: at) }
                case 9:
                    var item = table.index(of: key).map { table.items[$0] } ?? key
                    if let update = try compiled(updates[index]) {
                        for action in update.expression.array ?? [] {
                            let parts = action.array ?? []
                            let path = DAXFakeEvaluator.path(parts[1])
                            item = DAXFakeEvaluator.set(item, path: path,
                                                        to: parts.first?.int == 19 ? try DAXFakeEvaluator.operand(parts[2], item: item, values: update.values) : nil)
                        }
                    }
                    if let at = table.index(of: key) { table.items[at] = item } else { table.items.append(item) }
                default:
                    break
                }
                table.sort()
                cluster.tables[name] = table
            }
            writer.arrayHeader(3)
            writer.arrayHeader(0)
            writer.arrayHeader(0)
            writer.mapHeader(0)
        }
    }

    // MARK: Pieces

    private func tableName(_ item: DAXCBORItem) -> String {
        item.bytes.flatMap { String(bytes: $0, encoding: .utf8) } ?? item.text ?? ""
    }

    private func table(_ item: DAXCBORItem) throws -> DAXFakeTable {
        guard let table = cluster.tables[tableName(item)] else { throw DAXFakeFailure.notFound }
        return table
    }

    /// A compiled expression's sexpr and values.
    private func compiled(_ item: DAXCBORItem?) throws -> (expression: DAXCBORItem, values: [DynamoDBValue])? {
        guard let item, let bytes = item.bytes else { return nil }
        var reader = DAXCBORReader(bytes)
        let whole = try reader.read()
        guard let parts = whole.array, parts.count == 3, parts[0].int == 1 else { throw DAXFakeFailure.validation("a compiled expression isn't [1, e, v]") }
        return (parts[1], try (parts[2].array ?? []).map { try DAXAttributeValues.value($0) })
    }

    /// A compiled projection's paths.
    private func paths(_ item: DAXCBORItem?) throws -> [DynamoDBAttributePath]? {
        guard let item, let bytes = item.bytes else { return nil }
        var reader = DAXCBORReader(bytes)
        guard let parts = try reader.read().array, parts.count == 2, parts[0].int == 1 else { throw DAXFakeFailure.validation("bad projection") }
        return (parts[1].array ?? []).compactMap { DAXFakeEvaluator.attributePath($0) }
    }

    private func check(_ condition: DAXCBORItem?, on item: DynamoDBItem?) throws {
        guard let condition = try compiled(condition) else { return }
        if try !DAXFakeEvaluator.holds(condition.expression, item: item ?? [:], values: condition.values) { throw DAXFakeFailure.conditionFailed }
    }

    private func writeItem(_ item: DynamoDBItem?, schema: DAXKeySchema, projection: [DynamoDBAttributePath]?, into writer: inout DAXCBORWriter) {
        guard let item else {
            writer.null()
            return
        }
        if let projection {
            writeProjected(item, paths: projection, into: &writer)
        } else {
            writer.byteString(cluster.valueBytes(item, schema: schema))
        }
    }

    private func writeProjected(_ item: DynamoDBItem, paths: [DynamoDBAttributePath], into writer: inout DAXCBORWriter) {
        let found = paths.enumerated().compactMap { index, path in DAXFakeEvaluator.value(at: path, in: item).map { (index, $0) } }
        writer.mapHeader(found.count)
        for (index, value) in found {
            writer.int(index)
            DAXAttributeValues.write(value, to: &writer)
        }
    }

    private func writeCapacity(_ table: String, units: Double, into writer: inout DAXCBORWriter) {
        var inner = DAXCBORWriter()
        inner.text(table)
        inner.double(units)
        inner.double(units)
        inner.null()
        inner.null()
        writer.byteString(inner.bytes)
    }

    private func writeWriteReply(old: DynamoDBItem?, new: DynamoDBItem?, schema: DAXKeySchema, kwargs: DAXCBORItem, changed: [String] = [],
                                 into writer: inout DAXCBORWriter) {
        let returnValues = kwargs.member(7)?.int ?? 1
        let returned: DynamoDBItem? = switch returnValues {
        case 2, 3: old
        case 4, 5: new
        default: nil
        }
        guard let returned else {
            writer.mapHeader(0)
            return
        }
        writer.mapHeader(1)
        writer.int(2)
        if returnValues == 3 || returnValues == 5 {
            let names = changed.filter { returned[$0] != nil }
            var inner = DAXCBORWriter()
            inner.int(cluster.listID(names))
            inner.mapHeader(names.count)
            for (index, name) in names.enumerated() {
                inner.int(index)
                DAXAttributeValues.write(returned[name]!, to: &inner)
            }
            writer.byteString(inner.bytes)
        } else {
            writer.byteString(cluster.valueBytes(returned, schema: schema))
        }
    }

    private func writePage(_ all: [DynamoDBItem], table: DAXFakeTable, kwargs: DAXCBORItem, into writer: inout DAXCBORWriter) throws {
        var items = all
        if let start = kwargs.member(9)?.bytes {
            let key = try DAXKeys.decode(start, schema: table.schema)
            if let index = items.firstIndex(where: { item in table.schema.names.allSatisfy { item[$0] == key[$0] } }) {
                items = Array(items[(index + 1)...])
            }
        }
        var lastKey: DynamoDBItem?
        if let limit = kwargs.member(13)?.int, items.count > limit {
            items = Array(items.prefix(limit))
            lastKey = items.last?.only(table.schema.names)
        }
        let scanned = items.count
        if let filter = try compiled(kwargs.member(10)) {
            items = try items.filter { try DAXFakeEvaluator.holds(filter.expression, item: $0, values: filter.values) }
        }
        let projection = try paths(kwargs.member(0))
        let isCount = kwargs.member(15)?.int == 3
        writer.indefiniteMapStart()
        if !isCount {
            writer.int(7)
            writer.arrayHeader(items.count)
            for item in items {
                if let projection {
                    writeProjected(item, paths: projection, into: &writer)
                } else {
                    writer.arrayHeader(2)
                    writer.byteString(try DAXKeys.encode(item.only(table.schema.names), schema: table.schema))
                    writer.byteString(cluster.valueBytes(item, schema: table.schema))
                }
            }
        }
        writer.int(8)
        writer.int(items.count)
        writer.int(10)
        writer.int(scanned)
        if let lastKey {
            writer.int(9)
            writer.byteString(try DAXKeys.encode(lastKey, schema: table.schema))
        }
        writer.end()
    }
}

/// Evaluates the compiled expressions the tests use.
enum DAXFakeEvaluator {
    static func path(_ item: DAXCBORItem) -> [String] {
        (item.array ?? []).dropFirst().compactMap(\.text)
    }

    static func attributePath(_ item: DAXCBORItem) -> DynamoDBAttributePath? {
        guard let parts = item.array, parts.first?.int == 18 else { return nil }
        var elements: [DynamoDBAttributePath.Element] = []
        for part in parts.dropFirst() {
            if let name = part.text {
                elements.append(.name(name))
            } else if case .tag(DAXAttributeValues.listIndexTag, let index) = part, let position = index.int {
                elements.append(.index(position))
            }
        }
        return DynamoDBAttributePath(elements: elements)
    }

    static func value(at path: DynamoDBAttributePath, in item: DynamoDBItem) -> DynamoDBValue? {
        var current: DynamoDBValue = .map(item)
        for element in path.elements {
            switch (element, current) {
            case (.name(let name), .map(let map)):
                guard let next = map[name] else { return nil }
                current = next
            case (.index(let index), .list(let list)):
                guard list.indices.contains(index) else { return nil }
                current = list[index]
            default:
                return nil
            }
        }
        return current
    }

    static func set(_ item: DynamoDBItem, path: [String], to value: DynamoDBValue?) -> DynamoDBItem {
        var item = item
        guard let first = path.first else { return item }
        item[first] = value
        return item
    }

    static func operand(_ expression: DAXCBORItem, item: DynamoDBItem, values: [DynamoDBValue]) throws -> DynamoDBValue? {
        guard let parts = expression.array, let code = parts.first?.int else { throw DAXFakeFailure.validation("bad operand") }
        switch code {
        case 17:
            return values[parts[1].int ?? 0]
        case 18:
            return attributePath(expression).flatMap { value(at: $0, in: item) }
        case 25, 26:
            guard case .number(let left)? = try operand(parts[1], item: item, values: values),
                  case .number(let right)? = try operand(parts[2], item: item, values: values),
                  let a = left.decimalValue, let b = right.decimalValue else { throw DAXFakeFailure.validation("arithmetic on a non-number") }
            let result = code == 25 ? a + b : a - b
            return .number(DynamoDBNumber("\(result)")!)
        default:
            throw DAXFakeFailure.validation("unsupported operand \(code)")
        }
    }

    static func holds(_ expression: DAXCBORItem, item: DynamoDBItem, values: [DynamoDBValue]) throws -> Bool {
        guard let parts = expression.array, let code = parts.first?.int else { throw DAXFakeFailure.validation("bad condition") }
        switch code {
        case 0...5:
            guard let left = try operand(parts[1], item: item, values: values), let right = try operand(parts[2], item: item, values: values) else {
                return false
            }
            let order = compare(left, right)
            return [order == 0, order != 0, order < 0, order >= 0, order > 0, order <= 0][code]
        case 6:
            return try holds(parts[1], item: item, values: values) && holds(parts[2], item: item, values: values)
        case 7:
            return try holds(parts[1], item: item, values: values) || holds(parts[2], item: item, values: values)
        case 8:
            return try !holds(parts[1], item: item, values: values)
        case 9:
            guard let value = try operand(parts[1], item: item, values: values), let low = try operand(parts[2], item: item, values: values),
                  let high = try operand(parts[3], item: item, values: values) else { return false }
            return compare(value, low) >= 0 && compare(value, high) <= 0
        case 11:
            return try operand(parts[1], item: item, values: values) != nil
        case 12:
            return try operand(parts[1], item: item, values: values) == nil
        case 14:
            guard case .string(let text)? = try operand(parts[1], item: item, values: values),
                  case .string(let prefix)? = try operand(parts[2], item: item, values: values) else { return false }
            return text.hasPrefix(prefix)
        default:
            throw DAXFakeFailure.validation("unsupported condition \(code)")
        }
    }

    /// −1, 0 or 1.
    static func compare(_ lhs: DynamoDBValue, _ rhs: DynamoDBValue) -> Int {
        switch (lhs, rhs) {
        case (.number(let a), .number(let b)): a < b ? -1 : (a == b ? 0 : 1)
        case (.string(let a), .string(let b)): a.utf8.lexicographicallyPrecedes(b.utf8) ? -1 : (a == b ? 0 : 1)
        case (.binary(let a), .binary(let b)): a.lexicographicallyPrecedes(b) ? -1 : (a == b ? 0 : 1)
        default: lhs == rhs ? 0 : 1
        }
    }
}
