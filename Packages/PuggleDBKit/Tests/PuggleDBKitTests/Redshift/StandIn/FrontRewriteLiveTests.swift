import Foundation
import os
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// The fronts over the run's PostgreSQL server, with the stand-in's SQL objects the run's stand-in installed, each test
/// giving its fronts SQL of its own for the texts it sends: what the front does with what the stand-in's SQL says of a
/// statement, on the server the stand-in's SQL runs on.
@Suite("Live: Redshift stand-in front with the test's own SQL", .enabled(if: RedshiftLive.hasBackend && RedshiftLive.identityPath != nil),
       .timeLimit(.minutes(3)))
struct RedshiftStandInFrontRewriteLiveTests {
    typealias Client = RedshiftStandInTestClient

    /// Runs `body` with a stand-in of the test's own over the run's server, whose fronts do what `rewrite` says with the
    /// texts it knows and send the server the rest as they are, and a client signed in to its cluster as puggle over TLS.
    static func with(_ rewrite: @escaping @Sendable (_ text: String, _ session: RedshiftStandInSQLSession) -> RedshiftStandInRewrite?,
                     _ body: (RedshiftStandIn, Client, Client.Greeting) async throws -> Void) async throws {
        let configuration = try #require(RedshiftLive.standInConfiguration())
        let standIn = try await RedshiftStandIn.start(configuration: configuration, setsUpServer: false) { text, session in
            rewrite(text, session) ?? .forward(RedshiftStandInForward(sql: text, statements: [RedshiftStandInStatement(sql: text, logText: text)]))
        }
        do {
            let host = configuration.host(ofCluster: "puggledb-test")
            let port = try #require(standIn.port(of: host))
            let client = try await Client.connect(port: port, tls: .init(anchors: RedshiftStandInTestCertificates(pem: standIn.caPEM), serverName: host))
            defer { client.close() }
            let greeting = try #require(try await client.signIn(.init(user: "puggle", password: "Puggle-Test-1")).greeting)
            try await body(standIn, client, greeting)
        } catch {
            await standIn.stop()
            throw error
        }
        await standIn.stop()
    }

    /// The statement events a session recorded: each one's text, rules and what the front did.
    static func statements(of processID: Int32, in standIn: RedshiftStandIn) async -> [(text: String, rules: [String], action: String)] {
        await standIn.state.recordedEvents.compactMap { event in
            guard case .statement(let session, _, _, _, let text, let rules, let action) = event, session == processID else { return nil }
            return (text, rules, action)
        }
    }

    /// Runs `sql` on the server as its superuser while no stand-in sets the server up: a stand-in setting it up reads the
    /// list of databases, then installs its SQL in each, so a database made or dropped meanwhile would break it.
    static func betweenSetUps(_ sql: String) async throws {
        let url = try #require(RedshiftLive.backendURL)
        let backend = RedshiftStandInBackend(server: try #require(RedshiftStandInConfiguration.Backend(url: url)))
        do {
            try await backend.withLink(to: "postgres") { link in
                _ = try await link.run("SELECT pg_advisory_lock(\(RedshiftStandInBackend.setupLock))")
                do {
                    _ = try await link.run(sql)
                } catch {
                    _ = try? await link.run("SELECT pg_advisory_unlock(\(RedshiftStandInBackend.setupLock))")
                    throw error
                }
                _ = try await link.run("SELECT pg_advisory_unlock(\(RedshiftStandInBackend.setupLock))")
            }
        } catch {
            await backend.close()
            throw error
        }
        await backend.close()
    }

    /// The rows `sql` returns, run on the server as its superuser, outside the fronts.
    static func rowsOnServer(_ sql: String, database: String = "dev") async throws -> [[String?]] {
        let url = try #require(RedshiftLive.backendURL)
        let backend = RedshiftStandInBackend(server: try #require(RedshiftStandInConfiguration.Backend(url: url)))
        do {
            let rows = try await backend.withLink(to: database) { link in try await link.run(sql).first?.rows ?? [] }
            await backend.close()
            return rows
        } catch {
            await backend.close()
            throw error
        }
    }

    /// Parse of `sql` as the unnamed statement (described when `describesStatement`), Bind, Describe of the portal,
    /// Execute and Sync, and the replies up to ReadyForQuery.
    static func extended(_ client: Client, _ sql: String, describesStatement: Bool = false) async throws -> [RedshiftStandInWireMessage] {
        var messages = [RedshiftStandInWire.parse(name: "", sql: sql, parameterTypes: [])]
        if describesStatement { messages.append(RedshiftStandInWire.describe("S", name: "")) }
        messages += [RedshiftStandInWire.bind(portal: "", statement: ""), RedshiftStandInWire.describe("P", name: ""), RedshiftStandInWire.execute(portal: ""),
                     RedshiftStandInWire.sync]
        try await client.send(messages)
        return try await client.readUntilReady()
    }

    @Test("Error positions come back into the client's text through the stretches of it the stand-in's SQL kept, by simple query and through the extended protocol")
    func spans() async throws {
        let text = "SELECT nosuchcolumn FROM pg_class"
        let kept = "nosuchcolumn FROM pg_class"
        let sql = "SELECT /* written by the stand-in */ " + kept
        let spans = [RedshiftStandInSpan(sqlOffset: 0, textOffset: 0, length: 7),
                     RedshiftStandInSpan(sqlOffset: sql.unicodeScalars.count - kept.unicodeScalars.count, textOffset: 7, length: kept.unicodeScalars.count)]
        try await Self.with({ candidate, _ in
            candidate == text ? .forward(RedshiftStandInForward(sql: sql, statements: [RedshiftStandInStatement(sql: sql, logText: text)], spans: spans)) : nil
        }) { _, client, _ in
            let notice = try #require(try await client.query(text).first?.notice)
            #expect(notice.value("C") == "42703" && notice.value("P") == "8", "\(notice.value("M") ?? "")")
            // The server finds the missing column as it parses.
            let extended = try await Self.extended(client, text)
            #expect(extended.map(\.kind) == ["E", "Z"])
            #expect(extended.first?.notice?.value("C") == "42703" && extended.first?.notice?.value("P") == "8")
        }
    }

    @Test("A refusal gives the client its INFO notices, then its error, never the RowDescription or rows of the SELECT the server runs in its place: by simple query and through the extended protocol, whose Describes answer NoData; refusing a whole text or one statement of it; inside a transaction block, which it fails, and outside one; each logged and evented as refused, a gap with an event of its own")
    func refusals() async throws {
        let notice = RedshiftStandInNotice(message: "The function runs on the leader node only.")
        func refusal(_ word: String, at position: Int, isGap: Bool = false, in text: String) -> RedshiftStandInRefusal {
            RedshiftStandInRefusal(code: "0A000", message: isGap ? "The local Redshift stand-in doesn't support \(word) here." : "\(word) isn't supported.",
                                   position: position, notices: [notice], isGap: isGap, rule: word.lowercased(), logText: text)
        }
        let listen = refusal("LISTEN", at: 1, in: "LISTEN x")
        // The same refusal as the second statement of "SELECT 1; LISTEN y", and a gap there.
        let listenLater = refusal("LISTEN", at: 11, in: "SELECT 1; LISTEN y")
        let unload = refusal("UNLOAD", at: 11, isGap: true, in: "SELECT 1; UNLOAD y")
        try await Self.with({ text, _ in
            switch text {
            case "LISTEN x":
                return .refuse(listen)
            case "LISTEN y":
                return .forward(RedshiftStandInForward(sql: listen.backendSQL, statements: [
                    RedshiftStandInStatement(sql: listen.backendSQL, refusal: listen, logText: text, rules: ["listen"])]))
            case "SELECT 1; LISTEN y", "SELECT 1; UNLOAD y":
                let refused = text.hasSuffix("LISTEN y") ? listenLater : unload
                return .forward(RedshiftStandInForward(sql: "SELECT 1; " + refused.backendSQL, statements: [
                    RedshiftStandInStatement(sql: "SELECT 1", logText: "SELECT 1", queryType: "SELECT"),
                    RedshiftStandInStatement(sql: refused.backendSQL, refusal: refused, logText: String(text.dropFirst(10)), rules: [refused.rule]),
                ]))
            default:
                return nil
            }
        }) { standIn, client, greeting in
            /// The refusal's notice, then its error pointing at its position, after `before`; then ReadyForQuery.
            func expectRefused(_ messages: [RedshiftStandInWireMessage], _ refused: RedshiftStandInRefusal, before: [Character] = [],
                               status: Character, _ comment: Comment) {
                #expect(messages.map(\.kind) == before + ["N", "E", "Z"], comment)
                guard messages.count == before.count + 3 else { return }
                let info = messages[before.count].notice
                #expect(info?.severity == "INFO" && info?.message == notice.message, comment)
                #expect(info?.value("P") == nil && info?.value("W") == nil, comment)
                let error = messages[before.count + 1].notice
                #expect(error?.value("C") == refused.code && error?.message == refused.message, comment)
                #expect(error?.value("P") == refused.position.map(String.init), comment)
                #expect(error?.value("W") == nil && error?.value("p") == nil && error?.value("q") == nil, comment)
                #expect(messages.last?.body == [status.asciiValue ?? 0], comment)
            }
            /// Ends the failed block and begins another.
            func restart() async throws {
                _ = try await client.query("ROLLBACK")
                _ = try await client.query("BEGIN")
            }

            for (block, status) in [(false, Character("I")), (true, Character("E"))] {
                let place = block ? "in a block" : "outside a block"
                if block { _ = try await client.query("BEGIN") }
                expectRefused(try await client.query("LISTEN x"), listen, status: status, "a whole text by simple query, \(place)")
                if block { try await restart() }
                expectRefused(try await client.query("SELECT 1; LISTEN y"), listenLater, before: ["T", "D", "C"], status: status,
                              "a statement by simple query, \(place)")
                if block { try await restart() }
                expectRefused(try await Self.extended(client, "LISTEN x"), listen, status: status, "a whole text through the extended protocol, \(place)")
                if block { try await restart() }
                expectRefused(try await Self.extended(client, "LISTEN y", describesStatement: true), listen, before: ["1", "t", "n", "2", "n"],
                              status: status, "a statement through the extended protocol, \(place)")
                if block { _ = try await client.query("ROLLBACK") }
            }
            expectRefused(try await client.query("SELECT 1; UNLOAD y"), unload, before: ["T", "D", "C"], status: "I", "a gap")

            let skipped = ["SELECT 1", "BEGIN", "ROLLBACK"]
            let log = await standIn.state.queryLog.filter { !skipped.contains($0.text) }
            #expect(log.map(\.text) == ["LISTEN x", "LISTEN y", "LISTEN x", "LISTEN y", "LISTEN x", "LISTEN y", "LISTEN x", "LISTEN y", "UNLOAD y"])
            #expect(log.allSatisfy { $0.status == .failed })
            #expect(log.map(\.error) == Array(repeating: listen.message, count: 8) + [unload.message])
            let events = await Self.statements(of: greeting.processID, in: standIn).filter { !skipped.contains($0.text) }
            #expect(events.map(\.action) == Array(repeating: "refuse", count: 8) + ["gap"])
            #expect(events.map(\.rules) == Array(repeating: ["listen"], count: 8) + [["unload"]])
            #expect(await standIn.state.recordedEvents.contains(.gap(session: greeting.processID, message: unload.message)))
        }
    }

    @Test("A statement sent to another database runs there on a connection of the session's own, as its user: its rows come back with the statement's tag, a refusal there with its notices and error only; through the extended protocol, a refusal there fails the Parse")
    func otherDatabase() async throws {
        let database = "puggledb_t_other_" + String(UInt32.random(in: 0 ... .max), radix: 36)
        let refusal = RedshiftStandInRefusal(code: "0A000", message: "SHOW TABLES isn't supported there.", position: 1,
                                             notices: [RedshiftStandInNotice(message: "Read from another database.")], rule: "show-tables",
                                             logText: "SHOW TABLES FROM DATABASE other")
        try await Self.betweenSetUps("CREATE DATABASE \(database)")
        do {
            try await Self.with({ text, _ in
                switch text {
                case "SHOW DATABASE other":
                    .forward(RedshiftStandInForward(sql: "SELECT current_database()::text, current_user::text", statements: [
                        RedshiftStandInStatement(sql: "SELECT current_database()::text, current_user::text", commandTag: "SHOW", logText: text,
                                                 queryType: "UTILITY")], database: database))
                case "SHOW TABLES FROM DATABASE other":
                    .forward(RedshiftStandInForward(sql: refusal.backendSQL, statements: [
                        RedshiftStandInStatement(sql: refusal.backendSQL, refusal: refusal, logText: text, rules: ["show-tables"])], database: database))
                case "SHOW DATABASE none":
                    .forward(RedshiftStandInForward(sql: "SELECT current_database()::text", statements: [
                        RedshiftStandInStatement(sql: "SELECT current_database()::text", commandTag: "SHOW", logText: text, queryType: "UTILITY")],
                                                    database: database + "_none"))
                default:
                    nil
                }
            }) { standIn, client, _ in
                let shown = try await client.query("SHOW DATABASE other")
                #expect(shown.map(\.kind) == ["T", "D", "C", "Z"])
                #expect(shown.first { $0.kind == "D" }?.values == [database, "puggle"] && shown.first { $0.kind == "C" }?.tag == "SHOW")

                let refused = try await client.query("SHOW TABLES FROM DATABASE other")
                #expect(refused.map(\.kind) == ["N", "E", "Z"])
                #expect(refused.first?.notice?.message == "Read from another database." && refused.first?.notice?.value("W") == nil)
                #expect(refused.dropFirst().first?.notice?.message == refusal.message && refused.dropFirst().first?.notice?.value("P") == "1")

                let parsed = try await Self.extended(client, "SHOW TABLES FROM DATABASE other", describesStatement: true)
                #expect(parsed.map(\.kind) == ["N", "E", "Z"])
                #expect(parsed.dropFirst().first?.notice?.message == refusal.message)

                let log = await standIn.state.queryLog
                #expect(log.map(\.text) == ["SHOW DATABASE other", "SHOW TABLES FROM DATABASE other", "SHOW TABLES FROM DATABASE other"])
                #expect(log.map(\.status) == [.success, .failed, .failed])

                // A database that isn't there refuses the sign-in with FATAL, which ends only that connection: an ERROR to the
                // client, whose session goes on, by simple query and through the extended protocol.
                let missing = try await client.query("SHOW DATABASE none")
                #expect(missing.map(\.kind) == ["E", "Z"] && missing.last?.body == [UInt8(ascii: "I")])
                #expect(missing.first?.notice?.severity == "ERROR" && missing.first?.notice?.value("C") == "3D000")
                let parsedMissing = try await Self.extended(client, "SHOW DATABASE none")
                #expect(parsedMissing.map(\.kind) == ["E", "Z"] && parsedMissing.first?.notice?.severity == "ERROR")
                #expect(try await client.query("SELECT 1").map(\.kind) == ["T", "D", "C", "Z"])
            }
        } catch {
            try? await Self.betweenSetUps("DROP DATABASE IF EXISTS \(database) WITH (FORCE)")
            throw error
        }
        try await Self.betweenSetUps("DROP DATABASE IF EXISTS \(database) WITH (FORCE)")
    }

    @Test("A statement whose result is its tag gives the client only the tag, by simple query and through the extended protocol, where Describe says it has no rows")
    func tagFromResult() async throws {
        let text = "ANALYZE puggledb_t_tagged"
        let sql = "SELECT 'ANALYZE SKIP'::text"
        try await Self.with({ candidate, _ in
            candidate == text ? .forward(RedshiftStandInForward(sql: sql, statements: [
                RedshiftStandInStatement(sql: sql, commandTagFromResult: true, logText: text, queryType: "UTILITY")])) : nil
        }) { standIn, client, _ in
            let simple = try await client.query(text)
            #expect(simple.map(\.kind) == ["C", "Z"] && simple.first?.tag == "ANALYZE SKIP")
            let extended = try await Self.extended(client, text, describesStatement: true)
            #expect(extended.map(\.kind) == ["1", "t", "n", "2", "n", "C", "Z"])
            #expect(extended.first { $0.kind == "C" }?.tag == "ANALYZE SKIP")
            let log = await standIn.state.queryLog
            #expect(log.map(\.status) == [.success, .success] && log.map(\.rows) == [1, 1])
        }
    }

    @Test("A statement that runs only on Redshift's leader node leaves the last query IDs the stand-in's SQL is told as they were")
    func leaderNodeOnly() async throws {
        let sessions = OSAllocatedUnfairLock<[String: RedshiftStandInSQLSession]>(initialState: [:])
        try await Self.with({ text, session in
            sessions.withLock { $0[text] = session }
            return text == "SELECT current_user" ? .forward(RedshiftStandInForward(sql: text, statements: [
                RedshiftStandInStatement(sql: text, isLeaderNodeOnly: true, logText: text)])) : nil
        }) { standIn, client, _ in
            for text in ["SELECT 1", "SELECT current_user", "SELECT 2"] {
                _ = try await client.query(text)
            }
            let log = await standIn.state.queryLog
            try #require(log.count == 3)
            #expect(sessions.withLock { $0["SELECT current_user"]?.lastQueryID } == log[0].id)
            #expect(sessions.withLock { $0["SELECT 2"]?.lastQueryID } == log[0].id)
            #expect(sessions.withLock { $0["SELECT 2"]?.lastUserQueryID } == log[0].id)
        }
    }

    @Test("SQL the stand-in runs as the server's superuser once a statement ran does so before the client hears the statement ended, on a connection of its own to the session's database that waits at most 30 seconds for a lock and commits at once, so the client's ROLLBACK leaves it; when it fails, the client still hears the statement ended and a gap is recorded")
    func superuserSQL() async throws {
        let table = "puggledb_t_superuser_" + String(UInt32.random(in: 0 ... .max), radix: 36)
        let superuser = try #require(RedshiftLive.standInConfiguration()).backend.user
        let made = "CREATE TABLE public.\(table) AS SELECT current_database()::text AS database, current_setting('lock_timeout') AS lock_timeout"
        let check = "SELECT c.relowner::regrole::text, t.database, t.lock_timeout FROM public.\(table) t, pg_catalog.pg_class c WHERE c.oid = 'public.\(table)'::regclass"
        try await Self.with({ text, _ in
            switch text {
            case "VACUUM made", "VACUUM failing":
                .forward(RedshiftStandInForward(sql: "SELECT 1", statements: [
                    RedshiftStandInStatement(sql: "SELECT 1", commandTag: "VACUUM",
                                             effects: [.superuserSQL(text == "VACUUM made" ? made : "SELECT pg_standin.no_such_function()")],
                                             logText: text, queryType: "UTILITY")]))
            default:
                nil
            }
        }) { standIn, client, greeting in
            do {
                _ = try await client.query("BEGIN")
                let vacuumed = try await client.query("VACUUM made")
                #expect(vacuumed.compactMap(\.tag) == ["VACUUM"] && !vacuumed.contains { $0.kind == "E" })
                // Made before the client heard the statement ended, and kept when the client's block is rolled back.
                #expect(try await Self.rowsOnServer(check) == [[superuser, "dev", "30s"]])
                _ = try await client.query("ROLLBACK")
                #expect(try await Self.rowsOnServer(check) == [[superuser, "dev", "30s"]])

                let failing = try await client.query("VACUUM failing")
                #expect(failing.compactMap(\.tag) == ["VACUUM"] && !failing.contains { $0.kind == "E" } && failing.last?.kind == "Z")
                #expect(await standIn.state.recordedEvents.contains { event in
                    if case .gap(let session, let message) = event { return session == greeting.processID && message.contains("no_such_function") }
                    return false
                })
                #expect(await standIn.state.queryLog.filter { $0.text.hasPrefix("VACUUM") }.map(\.status) == [.success, .success])
            } catch {
                try? await RedshiftStandInFrontLiveTests.onServer("DROP TABLE IF EXISTS public.\(table)")
                throw error
            }
            try await RedshiftStandInFrontLiveTests.onServer("DROP TABLE IF EXISTS public.\(table)")
        }
    }

    @Test("A statement whose warnings the test's SQL drops gives the client the server's other notices and none of its warnings: a VACUUM of the user's own table and of one it may not vacuum, by simple query and through the extended protocol; sent as it is, the same VACUUM's warning arrives")
    func dropsWarnings() async throws {
        let table = "puggledb_t_vacuum_" + String(UInt32.random(in: 0 ... .max), radix: 36)
        // VERBOSE, so the server has notices besides its warning to send.
        let vacuum = "VACUUM (VERBOSE) public.\(table), pg_catalog.pg_class"
        try await Self.with({ text, _ in
            text == "VACUUM" ? .forward(RedshiftStandInForward(sql: vacuum, statements: [
                RedshiftStandInStatement(sql: vacuum, logText: text, queryType: "UTILITY", dropsWarnings: true)])) : nil
        }) { _, client, _ in
            _ = try await client.query("CREATE TABLE public.\(table) (n int)")
            do {
                // As the server tells puggle, who owns the table and isn't a superuser.
                let sent = try await client.query(vacuum).compactMap(\.notice)
                #expect(sent.contains { $0.severity == "WARNING" && $0.message == "permission denied to vacuum \"pg_class\", skipping it" })
                let others = sent.filter { $0.severity != "WARNING" }.map(\.severity)
                #expect(others.contains("INFO"))

                let simple = try await client.query("VACUUM")
                #expect(simple.compactMap(\.tag) == ["VACUUM"] && !simple.contains { $0.kind == "E" })
                #expect(simple.compactMap(\.notice).map(\.severity) == others)
                #expect(simple.compactMap(\.notice).contains { $0.message.contains(table) })
                let extended = try await Self.extended(client, "VACUUM")
                #expect(extended.compactMap(\.tag) == ["VACUUM"] && !extended.contains { $0.kind == "E" })
                #expect(extended.compactMap(\.notice).map(\.severity) == others)
            } catch {
                try? await RedshiftStandInFrontLiveTests.onServer("DROP TABLE IF EXISTS public.\(table)")
                throw error
            }
            try await RedshiftStandInFrontLiveTests.onServer("DROP TABLE IF EXISTS public.\(table)")
        }
    }

    @Test("A client's DROP DATABASE succeeds once no user's session is on the database, as on Redshift, though the front kept connections of its own there: for a session that signed in there and for a statement sent there from another database")
    func dropDatabase() async throws {
        let database = "puggledb_t_drop_" + String(UInt32.random(in: 0 ... .max), radix: 36)
        try await Self.betweenSetUps("CREATE DATABASE \(database)")
        do {
            try await Self.betweenSetUps("ALTER DATABASE \(database) OWNER TO puggle")
            try await Self.with({ text, _ in
                text == "SHOW DATABASE other" ? .forward(RedshiftStandInForward(sql: "SELECT current_database()::text", statements: [
                    RedshiftStandInStatement(sql: "SELECT current_database()::text", commandTag: "SHOW", logText: text, queryType: "UTILITY")],
                                                                                database: database, readsQueryLog: true)) : nil
            }) { standIn, client, _ in
                // A session of its own there, which the front reads the database's types for, ended.
                let configuration = try #require(RedshiftLive.standInConfiguration())
                let host = configuration.host(ofCluster: "puggledb-test")
                let there = try await Client.connect(port: try #require(standIn.port(of: host)),
                                                     tls: .init(anchors: RedshiftStandInTestCertificates(pem: standIn.caPEM), serverName: host))
                #expect(try await there.signIn(.init(user: "puggle", password: "Puggle-Test-1", database: database)).greeting != nil)
                #expect(try await there.query("SELECT 1").map(\.kind) == ["T", "D", "C", "Z"])
                there.close()
                // A statement sent there from dev, whose query log the front brings up to date there first.
                #expect(try await client.query("SHOW DATABASE other").first { $0.kind == "D" }?.values == [database])
                let kept = "SELECT count(*) FROM pg_catalog.pg_stat_activity WHERE datname = '\(database)' AND usename = current_user"
                #expect(try await Self.rowsOnServer(kept) != [["0"]])

                let dropped = try await client.query("DROP DATABASE \(database)")
                #expect(dropped.compactMap(\.tag) == ["DROP DATABASE"], "\(dropped.first { $0.kind == "E" }?.notice?.message ?? "")")
                #expect(try await Self.rowsOnServer("SELECT count(*) FROM pg_catalog.pg_database WHERE datname = '\(database)'") == [["0"]])
            }
        } catch {
            try? await Self.betweenSetUps("DROP DATABASE IF EXISTS \(database) WITH (FORCE)")
            throw error
        }
        try await Self.betweenSetUps("DROP DATABASE IF EXISTS \(database) WITH (FORCE)")
    }
}
