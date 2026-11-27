import Foundation
import Testing
@testable import PuggleDBKit

/// How failures become `DatabaseError`s: which ones a read may retry, what a sent write's failure
/// means, and the sentences sign-in failures show.
@Suite("Error mapping")
struct ErrorMappingTests {
    private static func refusal(_ code: Int?, _ name: String? = nil, _ message: String = "refused") -> ServerError {
        ServerError(code: code, codeName: name, message: message)
    }

    @Test("Not-primary, stepped-down and shutting-down refusals are recognized by code, name or old servers' words",
          arguments: [10107, 13435, 13436, 189, 11602, 91, 11600])
    func notPrimaryCodes(_ code: Int) {
        #expect(ErrorMapping.isNotPrimary(Self.refusal(code)))
        #expect(ErrorMapping.isNotPrimary(DatabaseError.server(Self.refusal(code))))
    }

    @Test("Code names and old servers' messages count too; other refusals and network failures don't")
    func notPrimaryOthers() {
        #expect(ErrorMapping.isNotPrimary(Self.refusal(nil, "NotPrimaryNoSecondaryOk")))
        #expect(ErrorMapping.isNotPrimary(Self.refusal(nil, "NotWritablePrimary")))
        #expect(ErrorMapping.isNotPrimary(Self.refusal(nil, nil, "not master and slaveOk=false")))
        #expect(ErrorMapping.isNotPrimary(Self.refusal(nil, nil, "node is recovering")))
        #expect(!ErrorMapping.isNotPrimary(Self.refusal(2, "BadValue")))
        #expect(!ErrorMapping.isNotPrimary(NetworkFailure(error: .connection(message: "closed"))))
        #expect(ErrorMapping.isNetworkFailure(NetworkFailure(error: .connection(message: "closed"))))
        #expect(!ErrorMapping.isNetworkFailure(Self.refusal(6, "HostUnreachable")))
    }

    @Test("Each kind of failure maps to its DatabaseError; a cancel stays a cancel")
    func mapping() {
        #expect(ErrorMapping.databaseError(CancellationError()) is CancellationError)
        #expect(ErrorMapping.databaseError(Self.refusal(2, "BadValue")) as? DatabaseError == .server(Self.refusal(2, "BadValue")))
        #expect(ErrorMapping.databaseError(NetworkFailure(error: .connection(message: "gone"))) as? DatabaseError == .connection(message: "gone"))
        #expect(ErrorMapping.databaseError(InvalidReplyError(field: "n")) as? DatabaseError == .invalidReply(InvalidReplyError(field: "n")))
        let protocolError = ErrorMapping.databaseError(WireProtocolError("bad")) as? DatabaseError
        #expect(protocolError?.isConnectionFailure == true)
    }

    @Test("A write's failure before sending maps as usual; after sending, a lost connection or a cancel leaves the outcome unknown")
    func writeErrors() {
        let host = ServerAddress(host: "db1", port: 27017)
        let lost = NetworkFailure(error: .connection(message: "The connection to db1:27017 was closed."))
        #expect(ErrorMapping.writeError(lost, host: host, sent: false, disconnected: false) as? DatabaseError == .connection(message: "The connection to db1:27017 was closed."))
        guard case .writeOutcomeUnknown(_, let connectionLost)? = ErrorMapping.writeError(lost, host: host, sent: true, disconnected: false) as? DatabaseError else {
            Issue.record("A lost connection after sending should leave the outcome unknown")
            return
        }
        #expect(connectionLost)
        #expect(ErrorMapping.writeError(CancellationError(), host: host, sent: true, disconnected: false) as? DatabaseError == .writeStopped)
        #expect(ErrorMapping.writeError(lost, host: host, sent: true, disconnected: true) as? DatabaseError == .writeDisconnected)
        #expect(ErrorMapping.writeError(CancellationError(), host: host, sent: false, disconnected: true) is CancellationError)
    }

    @Test("A sent write's refusal: not primary is a connection failure, interruptions leave the outcome unknown, others are refusals",
          arguments: [(10107, "connection"), (189, "unknown"), (50, "unknown"), (262, "unknown"), (279, "unknown"), (11601, "unknown"), (121, "server")])
    func writeRefusals(_ code: Int, _ expected: String) {
        let mapped = ErrorMapping.writeError(Self.refusal(code), host: ServerAddress(host: "db1", port: 1), sent: true, disconnected: false) as? DatabaseError
        switch (mapped, expected) {
        case (.connection?, "connection"), (.writeOutcomeUnknown?, "unknown"), (.server?, "server"): break
        default: Issue.record("Code \(code) mapped to \(String(describing: mapped)), expected \(expected)")
        }
    }

    @Test("Sign-in refusals read as sentences that say what to check, keeping the server's code")
    func authentication() {
        let failed = ErrorMapping.authenticationError(Self.refusal(18, "AuthenticationFailed", "Authentication failed."), mechanism: .scramSHA256)
        #expect(failed.errorDescription == "Authentication failed: the user name or password is wrong. (code 18, AuthenticationFailed)")
        #expect(failed.isAuthenticationFailure)
        let x509 = ErrorMapping.authenticationError(Self.refusal(11, "UserNotFound", "Could not find user \"CN=x\" for db \"$external\""), mechanism: .x509)
        #expect(x509.errorDescription?.hasPrefix("Authentication failed: Could not find user") == true)
        let unavailable = ErrorMapping.authenticationError(Self.refusal(334, "MechanismUnavailable"), mechanism: .scramSHA1)
        #expect(unavailable.errorDescription?.contains("doesn’t offer SCRAM-SHA-1 for this user") == true)
        #expect(ErrorMapping.authenticationError(Self.refusal(13, "Unauthorized"), mechanism: .plain) == .server(Self.refusal(13, "Unauthorized")))
    }

    @Test("A server error carries its error labels")
    func labels() {
        let error = ServerError(reply: ["ok": .double(0), "errmsg": .string("x"), "code": .int32(112), "errorLabels": .array([.string("TransientTransactionError")])])
        #expect(error.errorLabels == ["TransientTransactionError"])
        #expect(error.hasLabel("TransientTransactionError"))
        #expect(ServerError(reply: ["ok": .double(0)]).message == "The server refused the command without giving a reason.")
    }
}

/// What a read-only connection refuses in `runCommand`.
@Suite("Read-only commands")
struct ReadOnlyCommandsTests {
    struct Classification: Sendable, CustomTestStringConvertible {
        var command: BSONDocument
        var writes: Bool
        var testDescription: String { command.keys.first ?? "(empty)" }
    }

    static let classifications: [Classification] = {
        let writes: [BSONDocument] = [
            ["insert": .string("c")], ["findAndModify": .string("c")], ["drop": .string("c")],
            ["createIndexes": .string("c")], ["createUser": .string("u")], ["shutdown": .int32(1)],
        ]
        let reads: [BSONDocument] = [
            ["find": .string("c")], ["aggregate": .string("c"), "pipeline": .array([])], ["count": .string("c")],
            ["listCollections": .int32(1)], ["dbStats": .int32(1)], ["explain": .document(["delete": .string("c")])],
            ["serverStatus": .int32(1)], [:],
        ]
        return writes.map { Classification(command: $0, writes: true) } + reads.map { Classification(command: $0, writes: false) }
    }()

    @Test("Writes, schema, user and deployment changes are refused; reads pass", arguments: classifications)
    func classification(_ testCase: Classification) {
        #expect(ReadOnlyCommands.writes(testCase.command) == testCase.writes)
    }


    @Test("An aggregation that ends in $out or $merge writes, as does a map-reduce that isn't inline and profile with a level")
    func specialCases() {
        #expect(ReadOnlyCommands.writes(["aggregate": .string("c"), "pipeline": .array([.document(["$out": .string("x")])])]))
        #expect(ReadOnlyCommands.writes(["aggregate": .string("c"), "pipeline": .array([.document(["$merge": .document(["into": .string("x")])])])]))
        #expect(ReadOnlyCommands.writes(["mapReduce": .string("c"), "out": .string("x")]))
        #expect(!ReadOnlyCommands.writes(["mapReduce": .string("c"), "out": .document(["inline": .int32(1)])]))
        #expect(ReadOnlyCommands.writes(["profile": .int32(2)]))
        #expect(!ReadOnlyCommands.writes(["profile": .int32(-1)]))
    }
}

/// The connection tree's listings, read from replies.
@Suite("Catalog replies")
struct CatalogRepliesTests {
    @Test("Databases keep the server's order and carry sizes and emptiness when sent")
    func databases() throws {
        let reply: BSONDocument = ["databases": .array([
            .document(["name": .string("shop"), "sizeOnDisk": .int64(8192), "empty": .bool(false)]),
            .document(["name": .string("admin"), "sizeOnDisk": .double(4096)]),
            .document(["name": .string("names")]),
        ]), "ok": .double(1)]
        #expect(try CommandReplies.databaseInfos(reply) == [
            DatabaseInfo(name: "shop", sizeOnDisk: 8192, isEmpty: false),
            DatabaseInfo(name: "admin", sizeOnDisk: 4096),
            DatabaseInfo(name: "names"),
        ])
        #expect(throws: InvalidReplyError(field: "databases.name")) { try CommandReplies.databaseInfos(["databases": .array([.document([:])])]) }
    }

    @Test("Collections are sorted as people read names, system.* kept, with kinds, options and read-only views")
    func collections() throws {
        let documents: [BSONDocument] = [
            ["name": .string("orders10"), "type": .string("collection"), "options": .document(["capped": .bool(true)])],
            ["name": .string("system.views"), "type": .string("collection")],
            ["name": .string("Orders2"), "type": .string("view"), "options": .document(["viewOn": .string("orders10")])],
            ["name": .string("metrics"), "type": .string("timeseries"), "info": .document(["readOnly": .bool(true)])],
            ["name": .string("orders"), "type": .string("collection")],
        ]
        let infos = try CommandReplies.collectionInfos(documents)
        #expect(infos.map(\.name) == ["metrics", "orders", "Orders2", "orders10", "system.views"])
        #expect(infos[2].kind == .view)
        #expect(infos[2].isReadOnly)
        #expect(infos[2].options["viewOn"] == .string("orders10"))
        #expect(infos[0].kind == .timeseries)
        #expect(infos[0].isReadOnly)
        #expect(!infos[1].isReadOnly)
        #expect(infos[4].isSystem)
        #expect(throws: InvalidReplyError(field: "name")) { try CommandReplies.collectionInfos([["type": .string("view")]]) }
    }

    @Test("Indexes keep their key order and the whole entry")
    func indexes() throws {
        let entry: BSONDocument = ["v": .int32(2), "key": .document(["b": .int32(1), "a": .int32(-1)]), "name": .string("b_1_a_-1"), "unique": .bool(true)]
        let infos = try CommandReplies.indexInfos([entry])
        #expect(infos == [IndexInfo(name: "b_1_a_-1", keys: ["b": .int32(1), "a": .int32(-1)], document: entry)])
        #expect(infos[0].keys.keys == ["b", "a"])
        #expect(throws: InvalidReplyError(field: "key")) { try CommandReplies.indexInfos([["name": .string("x")]]) }
    }
}
