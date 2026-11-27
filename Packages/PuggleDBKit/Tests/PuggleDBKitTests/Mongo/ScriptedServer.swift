import CryptoKit
import Foundation
@testable import PuggleDBKit

/// An in-process server for tests: enough of MongoDB to drive the whole client through
/// `InMemoryTransportFactory`, plus scripted refusals and delays. It records every command it
/// receives.
struct ScriptedServer: MongoCommandHandler {
    let state: ScriptedServerState

    init(_ configure: (inout ScriptedServerState.Settings) -> Void = { _ in }) {
        var settings = ScriptedServerState.Settings()
        configure(&settings)
        state = ScriptedServerState(settings: settings)
    }

    func handle(_ command: BSONDocument) async -> BSONDocument {
        await state.handle(command)
    }

    /// A connector that reaches this server at every address.
    func connector() -> MongoClientConnector {
        MongoClientConnector(transportFactory: InMemoryTransportFactory(handler: self), dnsResolver: StaticDNSResolver(), appVersion: "9.9.9")
    }
}

actor ScriptedServerState {
    struct Settings: Sendable {
        var maxWireVersion = 21
        /// Answers `hello` with CommandNotFound, as servers before 4.4.2 do.
        var refusesHello = false
        var setName: String?
        var me = "localhost:27017"
        var isWritablePrimary = true
        var isMongos = false
        var maxBSONObjectSize = 16 * 1024 * 1024
        var maxWriteBatchSize = 100_000
        var users: [String: (password: String, mechanisms: [String])] = [:]
        /// Sends a wrong server signature at the end of SCRAM.
        var tampersServerSignature = false
        /// Leaves out `done: true` from the last SCRAM step, as servers before 4.4 do.
        var needsEmptyExchange = false
        var version = "8.0.4"
        /// The most documents in one batch, like a server's 16 MiB batch limit.
        var maxBatchSize = Int.max
        /// Leaves the cursor open after a find's limit is reached, as a sorted find with
        /// batchSize == limit did on mongod 8.2.
        var ignoresLimit = false
        /// The replica set's member list, when it isn't just `me`.
        var hosts: [String]?
        var isSecondary = false
        var primary: String?
    }

    var settings: Settings
    private(set) var commands: [BSONDocument] = []
    private(set) var killedCursors: [Int64] = []
    var collections: [String: [BSONDocument]] = [:]
    private var cursors: [Int64: (namespace: String, remaining: [BSONDocument])] = [:]
    private var nextCursorID: Int64 = 7_000_000_000
    /// Refusals to send instead of running the command, by command name, oldest first.
    private var queuedReplies: [String: [BSONDocument]] = [:]
    private var delays: [String: Duration] = [:]
    private var scram: [Int32: SCRAMServer] = [:]
    private var nextConversation: Int32 = 1

    init(settings: Settings) {
        self.settings = settings
    }

    // MARK: Scripting

    func queue(_ reply: BSONDocument, for command: String) {
        queuedReplies[command, default: []].append(reply)
    }

    func delay(_ command: String, by duration: Duration) {
        delays[command] = duration
    }

    func setDocuments(_ documents: [BSONDocument], in namespace: String) {
        collections[namespace] = documents
    }

    func update(_ change: (inout Settings) -> Void) {
        change(&settings)
    }

    /// The commands received, by name, handshakes and sign-in steps left out unless asked for.
    func received(includingHandshakes: Bool = false) -> [String] {
        commands.compactMap(\.keys.first).filter { includingHandshakes || !["hello", "isMaster", "saslStart", "saslContinue"].contains($0) }
    }

    func receivedCommands(named name: String) -> [BSONDocument] {
        commands.filter { $0.keys.first == name }
    }

    var openCursors: Int { cursors.count }

    // MARK: Handling

    func handle(_ command: BSONDocument) async -> BSONDocument {
        commands.append(command)
        guard let name = command.keys.first else { return Self.failure(59, "CommandNotFound", "no command") }
        if let delay = delays[name] {
            try? await Task.sleep(for: delay)
        }
        if var queued = queuedReplies[name], !queued.isEmpty {
            let reply = queued.removeFirst()
            queuedReplies[name] = queued
            return reply
        }
        let database = command["$db"]?.stringValue ?? "test"
        switch name {
        case "hello", "isMaster":
            return hello(command, legacy: name == "isMaster")
        case "buildInfo":
            return ["version": .string(settings.version), "ok": .double(1)]
        case "ping":
            return ["ok": .double(1)]
        case "saslStart":
            return saslStart(command, database: database)
        case "saslContinue":
            return saslContinue(command)
        case "listDatabases":
            let names = Set(collections.keys.compactMap { $0.split(separator: ".", maxSplits: 1).first.map(String.init) })
            let entries = names.sorted().map { BSONValue.document(["name": .string($0), "sizeOnDisk": .int64(4096), "empty": .bool(false)]) }
            return ["databases": .array(entries), "totalSize": .int64(0), "ok": .double(1)]
        case "listCollections":
            let prefix = database + "."
            let names = collections.keys.filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }.sorted()
            let entries = names.map { name -> BSONDocument in ["name": .string(name), "type": .string("collection"), "options": .document([:])] }
            return openCursor(entries, namespace: database + ".$cmd.listCollections", batchSize: 2)
        case "listIndexes":
            let collection = command["listIndexes"]?.stringValue ?? ""
            guard collections[database + "." + collection] != nil else { return Self.failure(26, "NamespaceNotFound", "ns does not exist") }
            let id: BSONDocument = ["v": .int32(2), "key": .document(["_id": .int32(1)]), "name": .string("_id_")]
            return openCursor([id], namespace: database + ".$cmd.listIndexes." + collection, batchSize: 101)
        case "find":
            let namespace = database + "." + (command["find"]?.stringValue ?? "")
            var documents = collections[namespace] ?? []
            let skip = command["skip"]?.exactInteger ?? 0
            documents = Array(documents.dropFirst(skip))
            if !settings.ignoresLimit, let limit = command["limit"]?.exactInteger, limit > 0 { documents = Array(documents.prefix(limit)) }
            return openCursor(documents, namespace: namespace, batchSize: command["batchSize"]?.exactInteger ?? 101)
        case "aggregate":
            let namespace = database + "." + (command["aggregate"]?.stringValue ?? "")
            return openCursor(collections[namespace] ?? [], namespace: namespace, batchSize: 101)
        case "getMore":
            return getMore(command)
        case "killCursors":
            let ids = command["cursors"]?.arrayValue?.compactMap { value -> Int64? in if case .int64(let id) = value { id } else { nil } } ?? []
            killedCursors += ids
            for id in ids { cursors[id] = nil }
            return ["cursorsKilled": .array(ids.map(BSONValue.int64)), "ok": .double(1)]
        case "count":
            let namespace = database + "." + (command["count"]?.stringValue ?? "")
            var total = (collections[namespace] ?? []).count
            total = max(total - (command["skip"]?.exactInteger ?? 0), 0)
            if let limit = command["limit"]?.exactInteger, limit > 0 { total = min(total, limit) }
            return ["n": .int32(Int32(total)), "ok": .double(1)]
        case "insert":
            return insert(command, database: database)
        case "delete":
            let namespace = database + "." + (command["delete"]?.stringValue ?? "")
            let count = (collections[namespace] ?? []).count
            collections[namespace] = []
            return ["n": .int32(Int32(count)), "ok": .double(1)]
        case "drop":
            let namespace = database + "." + (command["drop"]?.stringValue ?? "")
            guard collections.removeValue(forKey: namespace) != nil else { return Self.failure(26, "NamespaceNotFound", "ns not found") }
            return ["ok": .double(1)]
        case "create":
            collections[database + "." + (command["create"]?.stringValue ?? "")] = []
            return ["ok": .double(1)]
        case "dropIndexes":
            let names = command["index"]?.arrayValue?.compactMap(\.stringValue) ?? [command["index"]?.stringValue].compactMap { $0 }
            if names.contains("missing_1") { return Self.failure(27, "IndexNotFound", "index not found with name [missing_1]") }
            return ["ok": .double(1)]
        default:
            return Self.failure(59, "CommandNotFound", "no such command: '\(name)'")
        }
    }

    static func failure(_ code: Int, _ codeName: String, _ message: String) -> BSONDocument {
        ["ok": .double(0), "errmsg": .string(message), "code": .int32(Int32(code)), "codeName": .string(codeName)]
    }

    private func hello(_ command: BSONDocument, legacy: Bool) -> BSONDocument {
        if settings.refusesHello, !legacy { return Self.failure(59, "CommandNotFound", "no such command: 'hello'") }
        var reply: BSONDocument = [
            "helloOk": .bool(true),
            legacy ? "ismaster" : "isWritablePrimary": .bool(settings.isWritablePrimary),
            "maxBsonObjectSize": .integer(settings.maxBSONObjectSize),
            "maxMessageSizeBytes": .int32(48_000_000),
            "maxWriteBatchSize": .integer(settings.maxWriteBatchSize),
            "minWireVersion": .int32(0),
            "maxWireVersion": .integer(settings.maxWireVersion),
        ]
        if settings.isMongos { reply["msg"] = .string("isdbgrid") }
        if let setName = settings.setName {
            reply["setName"] = .string(setName)
            reply["hosts"] = .array((settings.hosts ?? [settings.me]).map(BSONValue.string))
            reply["me"] = .string(settings.me)
            reply["secondary"] = .bool(settings.isSecondary || !settings.isWritablePrimary)
            if let primary = settings.primary ?? (settings.isWritablePrimary ? settings.me : nil) { reply["primary"] = .string(primary) }
        }
        if let query = command["saslSupportedMechs"]?.stringValue, let dot = query.firstIndex(of: ".") {
            let user = String(query[query.index(after: dot)...])
            if let entry = settings.users[user] { reply["saslSupportedMechs"] = .array(entry.mechanisms.map(BSONValue.string)) }
        }
        reply["ok"] = .double(1)
        return reply
    }

    private func openCursor(_ documents: [BSONDocument], namespace: String, batchSize: Int) -> BSONDocument {
        let first = Array(documents.prefix(max(min(batchSize, settings.maxBatchSize), 0)))
        let rest = Array(documents.dropFirst(first.count))
        var id: Int64 = 0
        if !rest.isEmpty {
            nextCursorID += 1
            id = nextCursorID
            cursors[id] = (namespace, rest)
        }
        return ["cursor": .document(["firstBatch": .array(first.map(BSONValue.document)), "id": .int64(id), "ns": .string(namespace)]), "ok": .double(1)]
    }

    private func getMore(_ command: BSONDocument) -> BSONDocument {
        guard case .int64(let id)? = command["getMore"], let cursor = cursors[id] else {
            return Self.failure(43, "CursorNotFound", "cursor id not found")
        }
        let batchSize = min(command["batchSize"]?.exactInteger ?? 101, settings.maxBatchSize)
        let next = Array(cursor.remaining.prefix(batchSize))
        let rest = Array(cursor.remaining.dropFirst(next.count))
        var returnedID = id
        if rest.isEmpty {
            cursors[id] = nil
            returnedID = 0
        } else {
            cursors[id] = (cursor.namespace, rest)
        }
        return ["cursor": .document(["nextBatch": .array(next.map(BSONValue.document)), "id": .int64(returnedID), "ns": .string(cursor.namespace)]), "ok": .double(1)]
    }

    private func insert(_ command: BSONDocument, database: String) -> BSONDocument {
        let namespace = database + "." + (command["insert"]?.stringValue ?? "")
        let documents = command["documents"]?.arrayValue?.compactMap(\.documentValue) ?? []
        let ordered = command["ordered"]?.flag ?? true
        var stored = collections[namespace] ?? []
        var errors: [BSONValue] = []
        var inserted = 0
        for (index, document) in documents.enumerated() {
            if let id = document["_id"], stored.contains(where: { $0["_id"] == id }) {
                errors.append(.document([
                    "index": .int32(Int32(index)), "code": .int32(11000), "keyPattern": .document(["_id": .int32(1)]),
                    "errmsg": .string("E11000 duplicate key error collection: \(namespace) index: _id_ dup key"),
                ]))
                if ordered { break }
                continue
            }
            stored.append(document)
            inserted += 1
        }
        collections[namespace] = stored
        var reply: BSONDocument = ["n": .int32(Int32(inserted))]
        if !errors.isEmpty { reply["writeErrors"] = .array(errors) }
        reply["ok"] = .double(1)
        return reply
    }

    // MARK: SCRAM, the server's side

    private func saslStart(_ command: BSONDocument, database: String) -> BSONDocument {
        guard let mechanism = command["mechanism"]?.stringValue, case .binary(let payload)? = command["payload"] else {
            return Self.failure(2, "BadValue", "bad saslStart")
        }
        if mechanism == "PLAIN" {
            let parts = payload.data.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
            guard parts.count == 3, let entry = settings.users[parts[1]], entry.mechanisms.contains("PLAIN"), entry.password == parts[2] else {
                return Self.failure(18, "AuthenticationFailed", "Authentication failed.")
            }
            return ["conversationId": .int32(0), "done": .bool(true), "payload": .binary(BSONBinary(subtype: 0, data: Data())), "ok": .double(1)]
        }
        let text = String(decoding: payload.data, as: UTF8.self)
        guard text.hasPrefix("n,,") else { return Self.failure(2, "BadValue", "bad GS2 header") }
        let bare = String(text.dropFirst(3))
        var attributes: [String: String] = [:]
        for part in bare.split(separator: ",") { attributes[String(part.prefix(1))] = String(part.dropFirst(2)) }
        let user = (attributes["n"] ?? "").replacingOccurrences(of: "=2C", with: ",").replacingOccurrences(of: "=3D", with: "=")
        guard let entry = settings.users[user], entry.mechanisms.contains(mechanism) else {
            return Self.failure(18, "AuthenticationFailed", "Authentication failed.")
        }
        let variant: SCRAMConversation.Variant = mechanism == "SCRAM-SHA-1" ? .sha1 : .sha256
        let password = SCRAMConversation.preparedPassword(entry.password, username: user, variant: variant)
        let server = SCRAMServer(variant: variant, password: password, clientFirstBare: bare, clientNonce: attributes["r"] ?? "")
        let id = nextConversation
        nextConversation += 1
        scram[id] = server
        return [
            "conversationId": .int32(id),
            "done": .bool(false),
            "payload": .binary(BSONBinary(subtype: 0, data: Data(server.serverFirst.utf8))),
            "ok": .double(1),
        ]
    }

    private func saslContinue(_ command: BSONDocument) -> BSONDocument {
        guard case .int32(let id)? = command["conversationId"], var server = scram[id], case .binary(let payload)? = command["payload"] else {
            return Self.failure(17, "ProtocolError", "no conversation")
        }
        if server.isFinished {
            scram[id] = nil
            return ["conversationId": .int32(id), "done": .bool(true), "payload": .binary(BSONBinary(subtype: 0, data: Data())), "ok": .double(1)]
        }
        let text = String(decoding: payload.data, as: UTF8.self)
        guard let signature = server.verify(clientFinal: text) else {
            scram[id] = nil
            return Self.failure(18, "AuthenticationFailed", "Authentication failed.")
        }
        server.isFinished = true
        scram[id] = server
        let sent = settings.tampersServerSignature ? Data(repeating: 7, count: signature.count) : Data(signature)
        return [
            "conversationId": .int32(id),
            "done": .bool(!settings.needsEmptyExchange),
            "payload": .binary(BSONBinary(subtype: 0, data: Data(("v=" + sent.base64EncodedString()).utf8))),
            "ok": .double(1),
        ]
    }
}

/// The server's side of one SCRAM conversation: it knows the password, checks the client's proof
/// and proves itself in return.
struct SCRAMServer: Sendable {
    let variant: SCRAMConversation.Variant
    let saltedPassword: [UInt8]
    let clientFirstBare: String
    let serverFirst: String
    let nonce: String
    var isFinished = false

    init(variant: SCRAMConversation.Variant, password: String, clientFirstBare: String, clientNonce: String) {
        self.variant = variant
        self.clientFirstBare = clientFirstBare
        let salt = Array("puggle-salt-\(variant)".utf8)
        saltedPassword = SCRAMConversation.pbkdf2(password: password, salt: salt, iterations: 4096, variant: variant)
        nonce = clientNonce + "ServerNonce3rfcNHYJY1ZVvWVs7j"
        serverFirst = "r=\(nonce),s=\(Data(salt).base64EncodedString()),i=4096"
    }

    /// The server's signature when the client's proof is right, else nil.
    func verify(clientFinal: String) -> [UInt8]? {
        guard let proofRange = clientFinal.range(of: ",p=") else { return nil }
        let withoutProof = String(clientFinal[..<proofRange.lowerBound])
        guard withoutProof == "c=biws,r=\(nonce)", let proof = Data(base64Encoded: String(clientFinal[proofRange.upperBound...])) else { return nil }
        let authMessage = Array("\(clientFirstBare),\(serverFirst),\(withoutProof)".utf8)
        let clientKey = hmac(saltedPassword, Array("Client Key".utf8))
        let storedKey = hash(clientKey)
        let clientSignature = hmac(storedKey, authMessage)
        let recovered = zip([UInt8](proof), clientSignature).map { $0 ^ $1 }
        guard hash(recovered) == storedKey else { return nil }
        return hmac(hmac(saltedPassword, Array("Server Key".utf8)), authMessage)
    }

    private func hmac(_ key: [UInt8], _ message: [UInt8]) -> [UInt8] {
        switch variant {
        case .sha1: Array(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: SymmetricKey(data: key)))
        case .sha256: Array(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key)))
        }
    }

    private func hash(_ data: [UInt8]) -> [UInt8] {
        switch variant {
        case .sha1: Array(Insecure.SHA1.hash(data: data))
        case .sha256: Array(SHA256.hash(data: data))
        }
    }
}

/// DNS answers given by the test.
struct StaticDNSResolver: DNSResolver {
    var srv: [String: [SRVRecord]] = [:]
    var txt: [String: [String]] = [:]
    var failure: DNSLookupError?

    func srvRecords(named name: String) async throws -> [SRVRecord] {
        if let failure { throw failure }
        return srv[name] ?? []
    }

    func txtRecords(named name: String) async throws -> [String] {
        if let failure { throw failure }
        return txt[name] ?? []
    }
}

/// Reaches a different in-process server at each address, records every message sent, and can
/// drop a connection after a given command is sent, as a network would.
struct RoutingTransportFactory: MongoTransportFactory {
    let handlers: [String: any MongoCommandHandler]
    let log: MessageLog

    init(_ handlers: [String: any MongoCommandHandler], log: MessageLog = MessageLog()) {
        self.handlers = handlers
        self.log = log
    }

    func connect(to address: HostAddress, options: TransportOptions) async throws -> any MongoTransport {
        let key = ServerAddress(address).description
        guard let handler = handlers[key] else {
            throw DatabaseError.connection(message: "Couldn’t reach \(key): connection refused.")
        }
        return RecordingTransport(inner: InMemoryTransport(handler: handler, address: address), address: key, log: log)
    }

    /// A connector over these servers.
    func connector() -> MongoClientConnector {
        MongoClientConnector(transportFactory: self, dnsResolver: StaticDNSResolver(), appVersion: "9.9.9")
    }
}

/// The raw messages a test's client sent, by address.
final class MessageLog: Sendable {
    private let entries = LockedValue<[(address: String, message: [UInt8])]>([])
    /// Command names whose next request loses its connection before the reply.
    private let drops = LockedValue<[String]>([])

    func append(_ message: [UInt8], to address: String) {
        entries.withLock { $0.append((address, message)) }
    }

    /// The next `command` sent loses its connection, after the server has received it.
    func dropConnection(after command: String) {
        drops.withLock { $0.append(command) }
    }

    /// Whether this message's connection should drop, using up the request to drop it.
    func takeDrop(for message: [UInt8]) -> Bool {
        guard let name = (try? OpMsg(decoding: message))?.body, let document = try? BSONDocument(bsonBytes: name), let command = document.keys.first else {
            return false
        }
        return drops.withLock { drops in
            guard let index = drops.firstIndex(of: command) else { return false }
            drops.remove(at: index)
            return true
        }
    }

    var messages: [(address: String, message: [UInt8])] { entries.value }

    /// The decoded requests, in order.
    func requests() throws -> [OpMsg] {
        try messages.map { try OpMsg(decoding: $0.message) }
    }
}

final class RecordingTransport: MongoTransport {
    let inner: InMemoryTransport
    let address: String
    let log: MessageLog

    init(inner: InMemoryTransport, address: String, log: MessageLog) {
        self.inner = inner
        self.address = address
        self.log = log
    }

    var tlsVersion: String? { nil }

    private let dropping = LockedValue(false)

    func send(_ message: [UInt8]) async throws {
        log.append(message, to: address)
        if log.takeDrop(for: message) { dropping.set(true) }
        try await inner.send(message)
    }

    func receive(maxSize: Int) async throws -> [UInt8] {
        if dropping.value {
            inner.close()
            throw DatabaseError.connection(message: "\(address) closed the connection.")
        }
        return try await inner.receive(maxSize: maxSize)
    }

    func close() {
        inner.close()
    }
}
