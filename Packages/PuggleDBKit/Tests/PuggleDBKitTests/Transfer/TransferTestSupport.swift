import Foundation
import Testing
@testable import PuggleDBKit

/// Helpers shared by the import, export and copy tests: sessions on in-memory servers, temporary folders, and a
/// document holding every BSON type.
enum TransferTest {
    /// A session on an in-memory server. Its profile names `host`, so two servers are two deployments to a copy.
    static func session(_ server: some MongoCommandHandler, host: String = "a.test", readOnly: Bool = false) async throws -> any MongoSession {
        let connector = MongoClientConnector(transportFactory: InMemoryTransportFactory(handler: server), dnsResolver: SystemDNSResolver(), appVersion: "1")
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()), name: "Transfer", endpoint: .hosts([HostAddress(host: host)]))
        profile.isReadOnly = readOnly
        return try await connector.connect(ConnectionRequest(profile: profile, secrets: ConnectionSecrets()))
    }

    static func server(_ databases: [SampleDatabase] = []) -> InMemoryMongoServer {
        InMemoryMongoServer(databases: databases, configuration: configuration())
    }

    private static let servers = LockedValue(0)

    /// A fixed clock, a second later for each server, so each is a server process of its own (`hello`'s
    /// `topologyVersion.processId` comes from its start), as two real servers are.
    static func configuration() -> InMemoryMongoServer.Configuration {
        let number = servers.withLock { count in
            count += 1
            return count
        }
        let date = SampleTest.fixedDate.addingTimeInterval(TimeInterval(number))
        return InMemoryMongoServer.Configuration(clock: { date })
    }

    /// A server with one database of collections.
    static func server(_ database: String, _ collections: [SampleCollection]) -> InMemoryMongoServer {
        server([SampleDatabase(name: database, collections: collections)])
    }

    /// `n` small documents: `{ _id: i, n: i, name: "item i" }`.
    static func numbered(_ count: Int, from start: Int = 1) -> [BSONDocument] {
        (start..<start + count).map { ["_id": .int32(Int32($0)), "n": .int32(Int32($0)), "name": .string("item \($0)")] }
    }

    /// A folder of its own in the temporary directory.
    static func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDBTransferTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// The files in a folder (hidden ones too), by name.
    static func fileNames(in folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    static func documents(_ session: any MongoSession, _ namespace: CollectionNamespace, sort: BSONDocument = ["_id": .int32(1)]) async throws -> [BSONDocument] {
        try await session.page(of: namespace, spec: QuerySpec(sort: sort), window: PageWindow(skip: 0, limit: 100_000)).documents
    }

    static let objectId = ObjectId(hex: "66f1c0a2e4b0c9a1d2f3e4a5")!

    /// A document holding every BSON type, with the edge cases of each: doubles that are whole, negative zero,
    /// infinite and NaN; dates before 1970 and after 9999; text that needs escaping.
    static let everyType: BSONDocument = [
        "_id": .objectId(objectId),
        "double": .double(1.5),
        "wholeDouble": .double(42),
        "negativeZero": .double(-0.0),
        "huge": .double(1e300),
        "tiny": .double(5e-324),
        "nan": .double(.nan),
        "infinity": .double(.infinity),
        "negativeInfinity": .double(-.infinity),
        "string": .string("Ünïcödé \"quoted\" \\ back\nslash\ttab\u{1} 名前 🐶"),
        "document": .document(["a": .int32(1), "nested": .document(["b": .array([])])]),
        "emptyDocument": .document([:]),
        "array": .array([.int32(1), .string("two"), .document(["three": .int32(3)]), .array([.null])]),
        "emptyArray": .array([]),
        "binary": .binary(BSONBinary(subtype: 0, data: Data([0, 1, 2, 255]))),
        "uuid": .binary(BSONBinary(uuid: UUID(uuidString: "73FFD264-44B3-4C69-90E8-E7D1DFC035D4")!)),
        "userBinary": .binary(BSONBinary(subtype: 0x80, data: Data([9]))),
        "oldBinary": .binary(BSONBinary(subtype: 2, data: Data([1, 2]))),
        "undefined": .undefined,
        "objectId": .objectId(objectId),
        "true": .bool(true),
        "false": .bool(false),
        "date": .date(BSONDate(millisecondsSinceEpoch: 1_709_294_400_123)),
        "epoch": .date(BSONDate(millisecondsSinceEpoch: 0)),
        "beforeEpoch": .date(BSONDate(millisecondsSinceEpoch: -86_400_001)),
        "afterYear9999": .date(BSONDate(millisecondsSinceEpoch: 253_402_300_800_000)),
        "null": .null,
        "regex": .regex(BSONRegex(pattern: "^a/b\"c[/]", options: "im")),
        "dbPointer": .dbPointer(namespace: "shop.orders", id: objectId),
        "code": .javascript("function () { return 1 }"),
        "symbol": .symbol("sym"),
        "codeWithScope": .javascriptWithScope(code: "x + y", scope: ["x": .int32(1), "y": .document(["z": .int64(2)])]),
        "int32": .int32(-2_147_483_648),
        "timestamp": .timestamp(BSONTimestamp(seconds: 1_700_000_000, increment: 7)),
        "int64": .int64(.max),
        "smallInt64": .int64(5),
        "decimal": .decimal128(Decimal128("9.990")!),
        "decimalNaN": .decimal128(.nan),
        "minKey": .minKey,
        "maxKey": .maxKey,
    ]

    /// What relaxed Extended JSON reads back as: an Int64 that fits an Int32 comes back as an Int32.
    static func relaxedReading(_ value: BSONValue) -> BSONValue {
        switch value {
        case .int64(let int): Int32(exactly: int).map(BSONValue.int32) ?? value
        case .document(let document): .document(relaxedReading(document))
        case .array(let items): .array(items.map(relaxedReading))
        case .javascriptWithScope(let code, let scope): .javascriptWithScope(code: code, scope: relaxedReading(scope))
        default: value
        }
    }

    static func relaxedReading(_ document: BSONDocument) -> BSONDocument {
        BSONDocument(elements: document.map { BSONElement(key: $0.key, value: relaxedReading($0.value)) })
    }
}

/// Collects a job's progress reports.
final class ProgressLog: Sendable {
    private let reports = LockedValue<[TransferProgress]>([])

    var all: [TransferProgress] { reports.value }
    var last: TransferProgress? { reports.value.last }

    var callback: @Sendable (TransferProgress) -> Void {
        { [reports] progress in reports.withLock { $0.append(progress) } }
    }
}

/// Passes commands to a server and keeps them, to check what was sent.
struct RecordingHandler: MongoCommandHandler {
    let server: InMemoryMongoServer
    let commands = LockedValue<[BSONDocument]>([])

    func handle(_ command: BSONDocument) async -> BSONDocument {
        commands.withLock { $0.append(command) }
        return await server.handle(command)
    }

    /// The commands sent with this name.
    func sent(_ name: String) -> [BSONDocument] {
        commands.value.filter { $0.keys.first == name }
    }
}

/// Runs a closure against a server's commands, so a test can refuse some of them.
struct InterceptingHandler: MongoCommandHandler {
    let server: InMemoryMongoServer
    let intercept: @Sendable (BSONDocument) -> BSONDocument?

    func handle(_ command: BSONDocument) async -> BSONDocument {
        if let reply = intercept(command) { return reply }
        return await server.handle(command)
    }
}
