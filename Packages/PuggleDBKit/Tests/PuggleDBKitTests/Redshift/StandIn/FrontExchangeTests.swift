import Foundation
import os
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// The front's own Queries on a session's server connection (`RedshiftStandInToServer.exchange`, which a COPY's or an
/// UNLOAD's loader runs its SQL with), over a scripted server: a relay as a session has one, its replies handed over as
/// the session's reader does, and the test reading what the client would get from the outbox.
@Suite("Redshift stand-in front: the front's own Queries on a session's connection", .timeLimit(.minutes(1)))
struct RedshiftStandInFrontExchangeTests {
    /// A session's relay and its way to the server, over one connection to a scripted server or the run's.
    final class Rig: Sendable {
        /// The scripted server, when it's one.
        let scripted: ScriptedPostgresServer?
        let link: RedshiftStandInBackendLink
        let outbox = RedshiftStandInOutbox()
        let relay: RedshiftStandInRelay
        let toServer: RedshiftStandInToServer
        private let unread = OSAllocatedUnfairLock<[UInt8]>(initialState: [])

        private init(scripted: ScriptedPostgresServer?, link: RedshiftStandInBackendLink) {
            self.scripted = scripted
            self.link = link
            let shaper = RedshiftStandInShaper(level: 3, profile: .standard, database: "dev", types: RedshiftStandInTypeMap()) { _ in [:] }
            relay = RedshiftStandInRelay(shaper: shaper, outbox: outbox)
            toServer = RedshiftStandInToServer(relay: relay, stream: link.stream)
        }

        /// Runs `body` with a rig over a scripted server that answers each Query's statements with `respond`.
        static func with(_ respond: @escaping @Sendable (String) -> ScriptedPostgresServer.Reply, _ body: (Rig) async throws -> Void) async throws {
            let server = try await ScriptedPostgresServer.start { settings in
                settings.respond = { sql, _ in respond(sql) }
            }
            defer { server.stop() }
            try await with(backend: .init(host: "127.0.0.1", port: Int(server.port), user: "postgres", password: "scripted"), scripted: server, body)
        }

        /// Runs `body` with a rig over `backend`'s server, on a connection to dev as its superuser.
        static func with(backend: RedshiftStandInConfiguration.Backend, scripted: ScriptedPostgresServer? = nil, _ body: (Rig) async throws -> Void) async throws {
            let rig = Rig(scripted: scripted, link: try await RedshiftStandInBackend(server: backend).open(database: "dev"))
            let reader = Task {
                while let message = try? await rig.link.stream.readMessage() {
                    let back = await rig.relay.handle(message)
                    if !back.isEmpty { try? await rig.link.stream.send(back) }
                }
                rig.relay.serverEnded()
            }
            do {
                try await body(rig)
            } catch {
                await rig.link.close()
                _ = await reader.value
                throw error
            }
            await rig.link.close()
            _ = await reader.value
        }

        /// What the scripted server received: each Query's text, and each Parse's.
        var queries: [String] { scripted?.queries ?? [] }

        /// The messages the client gets next, up to and with the first of `kind`.
        func read(until kind: Character) async -> [RedshiftStandInWireMessage] {
            var messages: [RedshiftStandInWireMessage] = []
            while true {
                while let message = takeMessage() {
                    messages.append(message)
                    if message.kind == kind { return messages }
                }
                guard let bytes = await outbox.next() else { return messages }
                unread.withLock { $0 += bytes }
            }
        }

        /// Every other message the client gets, once nothing more can come.
        func rest() async -> [RedshiftStandInWireMessage] {
            outbox.close()
            while let bytes = await outbox.next() {
                unread.withLock { $0 += bytes }
            }
            var messages: [RedshiftStandInWireMessage] = []
            while let message = takeMessage() {
                messages.append(message)
            }
            return messages
        }

        private func takeMessage() -> RedshiftStandInWireMessage? {
            unread.withLock { bytes in
                guard bytes.count >= 5 else { return nil }
                let length = Int(bytes[1]) << 24 | Int(bytes[2]) << 16 | Int(bytes[3]) << 8 | Int(bytes[4])
                guard bytes.count >= 1 + length else { return nil }
                defer { bytes.removeFirst(1 + length) }
                return RedshiftStandInWireMessage(bytes[0], Array(bytes[5 ..< 1 + length]))
            }
        }
    }

    static let boom = PGNotice(severity: "ERROR", code: "42703", message: "column \"boom\" does not exist", position: 8)

    @Test("An exchange goes to the server after what the client sent before it and returns each statement's result; the client gets none of its replies but its ReadyForQuery's transaction status, which the front's own reply after it carries")
    func results() async throws {
        try await Rig.with({ sql in
            switch sql {
            case "SELECT 1 AS n": .text(["n"], [["1"]])
            case "SELECT 'a' AS x": .notices([PGNotice(severity: "NOTICE", code: "00000", message: "a notice of the server's")], then: .text(["x"], [["a"]]))
            default: .command("SELECT 0")
            }
        }) { rig in
            // The client's Query, collected and not sent yet.
            rig.toServer.add([RedshiftStandInWire.query("SELECT 1 AS n")], places: [.query([RedshiftStandInStatementPlan()])])
            let results = try await rig.toServer.exchange("SELECT 'a' AS x; BEGIN")
            #expect(results == [RedshiftStandInRows(columns: ["x"], rows: [["a"]], tag: "SELECT 1"), RedshiftStandInRows(tag: "BEGIN")])
            #expect(Array(rig.queries.suffix(2)) == ["SELECT 1 AS n", "SELECT 'a' AS x; BEGIN"])
            #expect(rig.relay.transactionStatus == UInt8(ascii: "T"))

            await rig.relay.expect([.local([RedshiftStandInWire.commandComplete("COPY")], endsWithReadyForQuery: true)])
            let messages = await rig.rest()
            #expect(messages.map(\.kind) == ["T", "D", "C", "Z", "C", "Z"])
            #expect(messages[3].body == [UInt8(ascii: "I")] && messages.last?.body == [UInt8(ascii: "T")])
        }
    }

    @Test("An exchange the server refuses throws its error, in its own words, once the server is ready again; the client sees none of it and the session goes on")
    func refused() async throws {
        try await Rig.with({ sql in sql == "SELECT boom" ? .error(Self.boom) : .command("SELECT 0") }) { rig in
            do {
                _ = try await rig.toServer.exchange("SELECT boom")
                Issue.record("The server's error wasn't thrown")
            } catch let refusal as RedshiftStandInBackendRefusal {
                #expect(refusal.notice.sqlState == "42703" && refusal.notice.message == Self.boom.message && refusal.notice.value("P") == "8")
            }
            #expect(try await rig.toServer.exchange("SELECT 2") == [RedshiftStandInRows(tag: "SELECT 0")])
            #expect(await rig.rest().isEmpty)
        }
    }

    @Test("After an error in the extended protocol the server skips everything until Sync: an exchange then isn't sent and throws the error the skip began with")
    func skippedUntilSync() async throws {
        try await Rig.with({ sql in sql == "SELECT boom" ? .error(Self.boom) : .command("SELECT 0") }) { rig in
            rig.toServer.add([RedshiftStandInWire.parse(name: "", sql: "SELECT boom", parameterTypes: []), RedshiftStandInWire.bind(portal: "", statement: ""),
                              RedshiftStandInWire.execute(portal: "")],
                             places: [.parse(.keep, dropsErrorContext: false), .bind, .execute(portal: "", plan: RedshiftStandInStatementPlan())])
            try await rig.toServer.flush()
            #expect(await rig.read(until: "E").map(\.kind) == ["1", "2", "E"])
            do {
                _ = try await rig.toServer.exchange("SELECT 2")
                Issue.record("An exchange the server would skip ran")
            } catch let skipped as RedshiftStandInRelay.SkippedUntilSync {
                #expect(skipped.error == Self.boom.message)
            }
            #expect(!rig.queries.contains("SELECT 2"))

            rig.toServer.add([RedshiftStandInWire.sync], places: [.sync])
            try await rig.toServer.flush()
            #expect(await rig.read(until: "Z").map(\.kind) == ["Z"])
            #expect(try await rig.toServer.exchange("SELECT 2") == [RedshiftStandInRows(tag: "SELECT 0")])
        }
    }

    @Test("An exchange waiting when the server ends the session throws that the connection was closed")
    func serverEnded() async throws {
        try await Rig.with({ sql in sql == "SELECT slowly" ? .delay(.seconds(30), then: .command("SELECT 1")) : .command("SELECT 0") }) { rig in
            async let waiting = rig.toServer.exchange("SELECT slowly")
            let deadline = ContinuousClock.now + .seconds(5)
            while !rig.queries.contains("SELECT slowly"), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            rig.scripted?.stop()
            do {
                _ = try await waiting
                Issue.record("The exchange got an answer from a server that ended the session")
            } catch {
                #expect(error is RedshiftStandInClosed)
            }
        }
    }
}

/// The front's own Queries on a session's connection to the run's PostgreSQL server, which skips a Query sent after an
/// error in the extended protocol until Sync (the scripted server runs it) and keeps the session's transaction.
@Suite("Live: Redshift stand-in front's own Queries on a session's connection", .enabled(if: RedshiftLive.hasBackend), .timeLimit(.minutes(2)))
struct RedshiftStandInFrontExchangeLiveTests {
    typealias Rig = RedshiftStandInFrontExchangeTests.Rig

    static func with(_ body: (Rig) async throws -> Void) async throws {
        let configuration = try #require(RedshiftLive.standInConfiguration())
        try await Rig.with(backend: configuration.backend, body)
    }

    @Test("An exchange sent with the client's messages after an Execute the server then refuses, before the Sync, is skipped by the server: it throws the error the skip began with, and the session goes on after the Sync")
    func skippedOnTheWay() async throws {
        try await Self.with { rig in
            rig.toServer.add([RedshiftStandInWire.parse(name: "", sql: "SELECT boom", parameterTypes: []), RedshiftStandInWire.bind(portal: "", statement: ""),
                              RedshiftStandInWire.execute(portal: "")],
                             places: [.parse(.keep, dropsErrorContext: false), .bind, .execute(portal: "", plan: RedshiftStandInStatementPlan())])
            // Sent together with the client's messages, before the server's error comes back.
            do {
                _ = try await rig.toServer.exchange("SELECT 1")
                Issue.record("A Query the server skipped got an answer")
            } catch let skipped as RedshiftStandInRelay.SkippedUntilSync {
                #expect(skipped.error == "column \"boom\" does not exist")
            }
            rig.toServer.add([RedshiftStandInWire.sync], places: [.sync])
            try await rig.toServer.flush()
            #expect(await rig.read(until: "Z").map(\.kind) == ["E", "Z"])
            #expect(try await rig.toServer.exchange("SELECT 1 AS n") == [RedshiftStandInRows(columns: ["n"], rows: [["1"]], tag: "SELECT 1")])
            #expect(await rig.rest().isEmpty)
        }
    }

    @Test("An exchange runs on the session's own connection and in its transaction: a block it begins is the session's, an error fails the block, and the status reaches the front's own reply after it")
    func transaction() async throws {
        try await Self.with { rig in
            #expect(try await rig.toServer.exchange("SELECT pg_backend_pid()::text").first?.rows == [[String(rig.link.processID)]])
            _ = try await rig.toServer.exchange("BEGIN")
            #expect(rig.relay.transactionStatus == UInt8(ascii: "T"))
            for (sql, code) in [("SELECT boom", "42703"), ("SELECT 1", "25P02")] {
                do {
                    _ = try await rig.toServer.exchange(sql)
                    Issue.record("\(sql) ran in a failed block")
                } catch let refusal as RedshiftStandInBackendRefusal {
                    #expect(refusal.notice.sqlState == code, "\(sql)")
                }
                #expect(rig.relay.transactionStatus == UInt8(ascii: "E"))
            }
            _ = try await rig.toServer.exchange("ROLLBACK")
            await rig.relay.expect([.local([RedshiftStandInWire.commandComplete("COPY 0")], endsWithReadyForQuery: true)])
            let messages = await rig.rest()
            #expect(messages.map(\.kind) == ["C", "Z"] && messages.last?.body == [UInt8(ascii: "I")])
        }
    }
}
