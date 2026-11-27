import Foundation
import Testing
@testable import PuggleDBKit

/// Discovery and server selection against a real replica set (`PUGGLEDB_LIVE_RS_URI`, a
/// one-member set whose member is named `127.0.0.1:<port>`).
@Suite("Live: replica set", .enabled(if: Live.replicaSetURI != nil), .timeLimit(.minutes(2)), .serialized)
struct LiveReplicaSetTests {
    private var uri: String { Live.replicaSetURI ?? "" }

    private var member: HostAddress {
        get throws {
            guard case .hosts(let hosts) = try ConnectionString.parse(uri).endpoint, let first = hosts.first else {
                throw DatabaseError.configuration(message: "PUGGLEDB_LIVE_RS_URI needs a host.")
            }
            return first
        }
    }

    @Test("Discovery finds the set, its primary and its members; Test Connection says so")
    func discovers() async throws {
        let steps = StepLog()
        let result = try await Live.connector.test(try Live.request(uri)) { steps.append($0) }
        #expect(result.server.topology == .replicaSet)
        #expect(result.server.replicaSetName == "rs0")
        let member = try member
        #expect(result.server.primary == "\(member.host):\(member.effectivePort)")
        #expect(result.server.hosts == ["\(member.host):\(member.effectivePort)"])
        let discovered = try #require(steps.entries.first { $0.kind == .discovering && $0.outcome == .succeeded })
        #expect(discovered.detail == "Replica set rs0: 1 member, primary \(member.host):\(member.effectivePort).")
    }

    @Test("A member reached under another name is used under the name the set gives it")
    func followsMemberName() async throws {
        let member = try member
        let session = try await Live.connect("mongodb://localhost:\(member.effectivePort)/?replicaSet=rs0")
        #expect(session.server.primary == "\(member.host):\(member.effectivePort)")
        #expect(try await session.databases().contains { $0.name == "admin" })
        await session.disconnect()
    }

    @Test("Every read preference reads from the lone primary except secondary, which waits and then says why")
    func readPreferences() async throws {
        for mode in [ReadPreference.primary, .primaryPreferred, .secondaryPreferred, .nearest] {
            let session = try await Live.connect(uri) { $0.readPreference = mode }
            #expect(try await session.databases().contains { $0.name == "admin" }, "\(mode)")
            await session.disconnect()
        }
        let clock = ContinuousClock()
        let start = clock.now
        let error = await #expect(throws: DatabaseError.self) {
            _ = try await Live.connect(uri) {
                $0.readPreference = .secondary
                $0.serverSelectionTimeoutMS = 1_200
            }
        }
        #expect(start.duration(to: clock.now) >= .milliseconds(1_000))
        #expect(error?.errorDescription?.contains("has no secondary") == true)
    }

    @Test("A wrong replica set name is refused, naming the set the server is in")
    func wrongSetName() async throws {
        let member = try member
        let error = await #expect(throws: DatabaseError.self) {
            _ = try await Live.connect("mongodb://\(member.host):\(member.effectivePort)/?replicaSet=other")
        }
        #expect(error?.errorDescription?.contains("replica set rs0, not other") == true)
    }

    @Test("A direct connection uses the member alone, and writes still work on the primary")
    func directConnection() async throws {
        let member = try member
        let session = try await Live.connect("mongodb://\(member.host):\(member.effectivePort)/?directConnection=true")
        #expect(session.server.topology == .replicaSet)
        let namespace = CollectionNamespace(database: Live.uniqueDatabase(), collection: "direct")
        let result = try await session.insert(try RawDocumentBatch([["n": .int32(1)]]), into: namespace, options: WriteOptions())
        #expect(result.inserted == 1)
        try await session.dropDatabase(namespace.database)
        await session.disconnect()
    }

    @Test("After the primary steps down, a read waits for the new primary and is retried once, then succeeds")
    func readAfterStepDown() async throws {
        let session = try await Live.connect(uri)
        let namespace = CollectionNamespace(database: Live.uniqueDatabase(), collection: "failover")
        _ = try await session.insert(try RawDocumentBatch([["n": .int32(1)]]), into: namespace, options: WriteOptions())
        // A one-member set can only step down by force; it stands for election again after 2 s.
        _ = try? await session.runCommand(["replSetStepDown": .int32(2), "secondaryCatchUpPeriodSecs": .int32(1), "force": .bool(true)], on: "admin")
        let page = try await session.page(of: namespace, spec: QuerySpec(), window: PageWindow(skip: 0, limit: 10))
        #expect(page.documents.count == 1)
        #expect(session.server.primary != nil)
        try await session.dropDatabase(namespace.database)
        await session.disconnect()
    }
}
