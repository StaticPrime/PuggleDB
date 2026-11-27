import Foundation
@testable import PuggleDBKit

/// Helpers shared by the sample server's tests: documents written in shell syntax, and servers with a fixed clock,
/// so ObjectIds, dates and nonces are the same on every run.
enum SampleTest {
    /// 2026-11-02T12:00:00Z.
    static let fixedDate = Date(timeIntervalSince1970: 1_793_620_800)

    static func document(_ text: String) throws -> BSONDocument {
        try ShellSyntax.parseDocument(text)
    }

    static func value(_ text: String) throws -> BSONValue {
        try ShellSyntax.parseValue(text)
    }

    static func configuration(nonce: String? = nil) -> InMemoryMongoServer.Configuration {
        var generator: (@Sendable () -> String)?
        if let nonce { generator = { nonce } }
        return InMemoryMongoServer.Configuration(clock: { fixedDate }, nonceGenerator: generator)
    }

    /// A server with one database of collections given as shell-syntax documents.
    static func server(_ database: String = "test", collections: [String: [String]] = [:], indexes: [String: [BSONDocument]] = [:],
                       users: [SampleUser] = [], nonce: String? = nil) throws -> InMemoryMongoServer {
        var seeded: [SampleCollection] = []
        for name in collections.keys.sorted() {
            let documents = try (collections[name] ?? []).map(document)
            seeded.append(SampleCollection(name: name, documents: documents, indexes: indexes[name] ?? []))
        }
        let databases = seeded.isEmpty ? [] : [SampleDatabase(name: database, collections: seeded)]
        return InMemoryMongoServer(databases: databases, users: users, configuration: configuration(nonce: nonce))
    }

    /// Runs a command written in shell syntax against `database`.
    static func run(_ server: InMemoryMongoServer, _ text: String, on database: String = "test") async throws -> BSONDocument {
        await run(server, try document(text), on: database)
    }

    static func run(_ server: some MongoCommandHandler, _ command: BSONDocument, on database: String = "test") async -> BSONDocument {
        await server.handle(command.appending("$db", .string(database)))
    }

    /// The `_id`s of the documents a filter matches, in order.
    static func matchingIDs(_ filter: String, in documents: [BSONDocument]) throws -> [Int] {
        let matcher = try QueryMatcher(try document(filter))
        return documents.filter { matcher.matches($0) }.compactMap { $0["_id"]?.exactInteger }
    }

    /// A cursor reply's documents (first or next batch).
    static func batch(_ reply: BSONDocument) -> [BSONDocument] {
        guard case .document(let cursor)? = reply["cursor"] else { return [] }
        let batch = cursor["firstBatch"] ?? cursor["nextBatch"]
        return batch?.arrayValue?.compactMap(\.documentValue) ?? []
    }

    static func cursorID(_ reply: BSONDocument) -> Int64? {
        guard case .document(let cursor)? = reply["cursor"], case .int64(let id)? = cursor["id"] else { return nil }
        return id
    }

    static func isOK(_ reply: BSONDocument) -> Bool {
        reply["ok"] == .double(1)
    }
}

extension ServerError {
    /// The code and message, for comparing errors in tests.
    var codeAndMessage: String { "\(code ?? 0) \(message)" }
}
