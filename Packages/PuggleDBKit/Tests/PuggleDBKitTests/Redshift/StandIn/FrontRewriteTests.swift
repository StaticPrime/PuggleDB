import Foundation
import os
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// The fronts with the stand-in's SQL between client and server, in front of a scripted PostgreSQL server. Each test
/// gives the fronts its own rewrite, so what the front does with each kind of answer is checked whatever the rules say:
/// statements sent in the client's place, ones the stand-in adds, answers and refusals the front makes itself, what
/// statements change, and the extended protocol.
@Suite("Redshift stand-in front: the stand-in's SQL", .timeLimit(.minutes(2)))
struct RedshiftStandInFrontRewriteTests {
    typealias Harness = RedshiftStandInFrontHarness
    typealias Rewrite = @Sendable (String, RedshiftStandInSQLSession) -> RedshiftStandInRewrite

    /// What the scripted server answers: `replies` by statement, then the stand-in's type lookup and refusals, then nothing.
    static func scripted(_ replies: [String: ScriptedPostgresServer.Reply]) -> (inout ScriptedPostgresServer.Settings) -> Void {
        { settings in
            settings.respond = { sql, _ in replies[sql] ?? RedshiftStandInScriptedTypes.reply(sql) ?? .command("SELECT 0") }
        }
    }

    /// `rewrite` for the texts it knows; any other text goes to the server as it is, as one statement.
    static func rewriting(_ rewrite: @escaping @Sendable (String) -> RedshiftStandInRewrite?) -> Rewrite {
        { text, _ in rewrite(text) ?? .forward(RedshiftStandInForward(sql: text, statements: [RedshiftStandInStatement(sql: text, logText: text)])) }
    }

    /// The statement events a session recorded: each one's text, rules and what the front did.
    static func statements(of processID: Int32, in harness: Harness) async -> [(text: String, rules: [String], action: String)] {
        await harness.standIn.state.recordedEvents.compactMap { event in
            guard case .statement(let session, _, _, _, let text, let rules, let action) = event, session == processID else { return nil }
            return (text, rules, action)
        }
    }

    static let showAnswer = RedshiftStandInAnswer(columns: [.init(name: "search_path", typeOID: 1043)], rows: [["$user, public"]], commandTag: "SHOW",
                                                  logText: "SHOW search_path", rules: ["show"])
    static let listenRefusal = RedshiftStandInRefusal(code: "0A000", message: "LISTEN isn't supported.", position: 1, rule: "listen", logText: "LISTEN x")

    @Test("Statements reach the server as the stand-in's SQL wrote them; one it added stays unseen; each comes back with its own tag and notices, and is logged and evented with its text, kind and rules")
    func forwarded() async throws {
        let rewrite = Self.rewriting { text in
            guard text == "TRUNCATE t; SHOW x" else { return nil }
            return .forward(RedshiftStandInForward(sql: "COMMIT; TRUNCATE t; SELECT 'on' AS x", statements: [
                RedshiftStandInStatement(sql: "COMMIT", isHidden: true, logText: ""),
                RedshiftStandInStatement(sql: "TRUNCATE t", notices: [RedshiftStandInNotice(message: "TRUNCATE commits the open transaction.")],
                                         logText: "TRUNCATE t", queryType: "DDL", rules: ["truncate-commits"]),
                RedshiftStandInStatement(sql: "SELECT 'on' AS x", commandTag: "SHOW", logText: "SHOW x", queryType: "UTILITY", rules: ["show"]),
            ]))
        }
        let replies: [String: ScriptedPostgresServer.Reply] = ["COMMIT": .command("COMMIT"), "TRUNCATE t": .command("TRUNCATE TABLE"),
                                                               "SELECT 'on' AS x": .text(["x"], [["on"]])]
        try await Harness.with(server: Self.scripted(replies), rewrite: rewrite) { harness in
            let (client, greeting) = try await harness.signedIn()
            defer { client.close() }
            let messages = try await client.query("TRUNCATE t; SHOW x")
            try #require(messages.count == 6)
            #expect(messages.map(\.kind) == ["N", "C", "T", "D", "C", "Z"])
            #expect(messages[0].notice?.severity == "INFO" && messages[0].notice?.message == "TRUNCATE commits the open transaction.")
            #expect(messages.compactMap(\.tag) == ["TRUNCATE TABLE", "SHOW"])
            #expect(messages[3].values == ["on"])
            #expect(harness.server.events.contains(.query("COMMIT; TRUNCATE t; SELECT 'on' AS x")))

            let log = await harness.standIn.state.queryLog
            #expect(log.map(\.text) == ["TRUNCATE t", "SHOW x"])
            #expect(log.map(\.queryType) == ["DDL", "UTILITY"])
            #expect(log.map(\.status) == [.success, .success])
            let events = await Self.statements(of: greeting.processID, in: harness)
            #expect(events.map(\.text) == ["TRUNCATE t", "SHOW x"])
            #expect(events.map(\.rules) == [["truncate-commits"], ["show"]])
            #expect(events.map(\.action) == ["forward", "forward"])
        }
    }

    @Test("Errors point into the client's text: as the server says when it got the text as it was, through the stretches the stand-in's SQL kept of it, nowhere when it got other text or the error points outside them; statements run through the stand-in's routines lose what would name them")
    func positions() async throws {
        // "SELECT " and "boom FROM t2" are the client's own characters; the comment between them isn't.
        let spans = [RedshiftStandInSpan(sqlOffset: 0, textOffset: 0, length: 7), RedshiftStandInSpan(sqlOffset: 13, textOffset: 7, length: 12)]
        let rewrite = Self.rewriting { text in
            switch text {
            case "SELECT boom FROM t":
                return .forward(RedshiftStandInForward(sql: "SELECT boom FROM pg_catalog.t", statements: [
                    RedshiftStandInStatement(sql: "SELECT boom FROM pg_catalog.t", logText: text)]))
            case "SELECT boom FROM t2", "SELECT bam1 FROM t2":
                let sql = "SELECT /*x*/ " + text.dropFirst(7)
                return .forward(RedshiftStandInForward(sql: sql, statements: [RedshiftStandInStatement(sql: sql, logText: text)], spans: spans))
            case "CALL make_it()":
                return .forward(RedshiftStandInForward(sql: text, statements: [RedshiftStandInStatement(sql: text, dropsErrorContext: true, logText: text)]))
            default:
                return nil
            }
        }
        func missing(at position: Int) -> ScriptedPostgresServer.Reply {
            .error(PGNotice(severity: "ERROR", code: "42703", message: "column \"boom\" does not exist", position: position,
                            context: "PL/pgSQL function make_it() line 3 at SQL statement"))
        }
        let replies: [String: ScriptedPostgresServer.Reply] = ["SELECT boom": missing(at: 8), "SELECT boom FROM pg_catalog.t": missing(at: 8),
                                                               "CALL make_it()": missing(at: 8),
                                                               // At "boom", and at the comment.
                                                               "SELECT /*x*/ boom FROM t2": missing(at: 14), "SELECT /*x*/ bam1 FROM t2": missing(at: 9)]
        try await Harness.with(server: Self.scripted(replies), rewrite: rewrite) { harness in
            let (client, _) = try await harness.signedIn()
            defer { client.close() }
            let kept = try await client.query("SELECT boom")
            #expect(kept.first?.notice?.value("P") == "8" && kept.first?.notice?.value("W") != nil)
            let rewritten = try await client.query("SELECT boom FROM t")
            #expect(rewritten.first?.notice?.value("C") == "42703" && rewritten.first?.notice?.value("P") == nil)
            let routine = try await client.query("CALL make_it()")
            #expect(routine.first?.notice?.value("C") == "42703" && routine.first?.notice?.value("P") == "8")
            #expect(routine.first?.notice?.value("W") == nil)

            let mapped = try await client.query("SELECT boom FROM t2")
            #expect(mapped.first?.notice?.value("C") == "42703" && mapped.first?.notice?.value("P") == "8")
            let outside = try await client.query("SELECT bam1 FROM t2")
            #expect(outside.first?.notice?.value("C") == "42703" && outside.first?.notice?.value("P") == nil)
            // The same through the extended protocol, where the error comes from Execute.
            try await client.send(RedshiftStandInWire.parse(name: "", sql: "SELECT boom FROM t2", parameterTypes: []),
                                  RedshiftStandInWire.bind(portal: "", statement: ""), RedshiftStandInWire.execute(portal: ""), RedshiftStandInWire.sync)
            let extended = try await client.readUntilReady()
            #expect(extended.map(\.kind) == ["1", "2", "E", "Z"])
            #expect(extended.first { $0.kind == "E" }?.notice?.value("P") == "8")
        }
    }

    @Test("An answer comes from the front itself, and a refusal outside a transaction block too, neither reaching the server; in a block the server fails the block with the refusal's own statement; each is logged with what the front did, and a gap is an event of its own")
    func answeredAndRefused() async throws {
        let gap = RedshiftStandInRefusal(code: "0A000", message: "The local Redshift stand-in doesn't support UNLOAD here.", isGap: true, rule: "unload",
                                         logText: "UNLOAD ('SELECT 1') TO 'x'")
        let rewrite = Self.rewriting { text in
            switch text {
            case "SHOW search_path": .answer(Self.showAnswer)
            case "LISTEN x": .refuse(Self.listenRefusal)
            case "UNLOAD ('SELECT 1') TO 'x'": .refuse(gap)
            default: nil
            }
        }
        let replies: [String: ScriptedPostgresServer.Reply] = [
            Self.listenRefusal.backendSQL: .error(PGNotice(severity: "ERROR", code: "0A000", message: "LISTEN isn't supported.")),
        ]
        try await Harness.with(server: Self.scripted(replies), rewrite: rewrite) { harness in
            let (client, greeting) = try await harness.signedIn()
            defer { client.close() }
            let shown = try await client.query("SHOW search_path")
            try #require(shown.count == 4)
            #expect(shown.map(\.kind) == ["T", "D", "C", "Z"])
            let columns = try RedshiftStandInWire.rowDescription(body: shown[0].body)
            #expect(columns.map(\.name) == ["search_path"] && columns.map(\.typeOID) == [1043])
            #expect(shown[1].values == ["$user, public"] && shown[2].tag == "SHOW" && shown[3].body == [UInt8(ascii: "I")])

            let refused = try await client.query("LISTEN x")
            try #require(refused.count == 2)
            #expect(refused[0].notice?.value("C") == "0A000" && refused[0].notice?.value("M") == "LISTEN isn't supported.")
            #expect(refused[0].notice?.value("P") == "1" && refused[1].body == [UInt8(ascii: "I")])
            let unloaded = try await client.query("UNLOAD ('SELECT 1') TO 'x'")
            #expect(unloaded.first?.notice?.value("M") == gap.message && unloaded.last?.body == [UInt8(ascii: "I")])
            let sent = harness.server.queries
            #expect(!sent.contains { ["SHOW search_path", "LISTEN x", "UNLOAD ('SELECT 1') TO 'x'", Self.listenRefusal.backendSQL].contains($0) })

            // In a block, the server fails it.
            #expect(try await client.query("BEGIN").last?.body == [UInt8(ascii: "T")])
            let failed = try await client.query("LISTEN x")
            try #require(failed.count == 2)
            #expect(failed[0].notice?.value("C") == "0A000" && failed[0].notice?.value("P") == "1")
            #expect(failed[1].body == [UInt8(ascii: "E")])
            #expect(harness.server.events.contains(.query(Self.listenRefusal.backendSQL)))

            let log = await harness.standIn.state.queryLog
            #expect(log.map(\.text) == ["SHOW search_path", "LISTEN x", "UNLOAD ('SELECT 1') TO 'x'", "BEGIN", "LISTEN x"])
            #expect(log.map(\.status) == [.success, .failed, .failed, .success, .failed])
            #expect(log.map(\.error) == [nil, "LISTEN isn't supported.", gap.message, nil, "LISTEN isn't supported."])
            let events = await Self.statements(of: greeting.processID, in: harness)
            #expect(events.map(\.action) == ["answer", "refuse", "gap", "forward", "refuse"])
            #expect(events.map(\.rules) == [["show"], ["listen"], ["unload"], [], ["listen"]])
            #expect(await harness.waitFor { $0 == .gap(session: greeting.processID, message: gap.message) })
        }
    }

    @Test("What statements change reaches the front: a query group labels the statements after it, case-sensitive names and the last query ID reach the stand-in's SQL, a CANCEL's message is left before the CANCEL runs, and users made, renamed and dropped by SQL reach the stand-in's users")
    func effects() async throws {
        let sessions = OSAllocatedUnfairLock<[String: RedshiftStandInSQLSession]>(initialState: [:])
        let verifier = RedshiftStandInPasswordVerifier.md5(password: "Made-By-Sql-1", user: "newbie")
        let rewrite: Rewrite = { text, session in
            sessions.withLock { $0[text] = session }
            let effects: [RedshiftStandInSQLEffect] = switch text {
            case "SET query_group TO 'nightly'": [.setting(name: "query_group", value: "nightly")]
            case "SET enable_case_sensitive_identifier TO on": [.setting(name: "enable_case_sensitive_identifier", value: "on")]
            case "CANCEL 4242 'Stopped by the nightly job.'": [.cancelMessage(processID: 4242, message: "Stopped by the nightly job.")]
            case "CREATE USER newbie PASSWORD 'Made-By-Sql-1'": [.userCreated(name: "newbie", verifier: verifier, backendPassword: "")]
            case "ALTER USER newbie RENAME TO oldie": [.userRenamed(from: "newbie", to: "oldie")]
            case "DROP USER oldie": [.userDropped("oldie")]
            default: []
            }
            return .forward(RedshiftStandInForward(sql: text, statements: [RedshiftStandInStatement(sql: text, effects: effects, logText: text)]))
        }
        try await Harness.with(server: Self.scripted([:]), rewrite: rewrite) { harness in
            let (client, greeting) = try await harness.signedIn()
            defer { client.close() }
            let state = harness.standIn.state
            for text in ["SELECT 1", "SET query_group TO 'nightly'", "SELECT 2", "SET enable_case_sensitive_identifier TO on", "SELECT 3"] {
                _ = try await client.query(text)
            }
            let log = await state.queryLog
            try #require(log.count == 5)
            #expect(log.map(\.label) == [nil, nil, "nightly", "nightly", "nightly"])
            let first = try #require(sessions.withLock { $0["SELECT 1"] })
            #expect(first.user == "puggle" && first.database == "dev" && first.processID == greeting.processID && first.deployment == .provisioned)
            #expect(first.isSuperuser && first.transactionStatus == UInt8(ascii: "I") && !first.isExtendedQuery)
            #expect(first.lastQueryID == -1 && first.lastUserQueryID == -1)
            #expect(sessions.withLock { $0["SELECT 2"]?.lastQueryID } == log[1].id)
            #expect(sessions.withLock { $0["SELECT 2"]?.caseSensitiveIdentifiers } == false)
            #expect(sessions.withLock { $0["SELECT 3"]?.caseSensitiveIdentifiers } == true)

            _ = try await client.query("CANCEL 4242 'Stopped by the nightly job.'")
            #expect(harness.standIn.fronts.takeCancelMessage(for: 4242) == "Stopped by the nightly job.")

            _ = try await client.query("CREATE USER newbie PASSWORD 'Made-By-Sql-1'")
            let made = await state.user(named: "newbie")
            #expect(made?.verifier == verifier && made?.backendPassword == state.backendPassword(for: "newbie"))
            _ = try await client.query("ALTER USER newbie RENAME TO oldie")
            #expect(await state.user(named: "newbie") == nil)
            #expect(await state.user(named: "oldie")?.verifier == .disabled)
            _ = try await client.query("DROP USER oldie")
            #expect(await state.user(named: "oldie") == nil)
        }
    }

    @Test("In the extended protocol a statement the front answers never reaches the server; a refusal outside a block answers its Parse and drops the rest until Sync; statements the stand-in adds run before each Bind under the front's own names")
    func extendedProtocol() async throws {
        let rewrite = Self.rewriting { text in
            switch text {
            case "SHOW search_path": .answer(Self.showAnswer)
            case "LISTEN x": .refuse(Self.listenRefusal)
            case "TRUNCATE t":
                .forward(RedshiftStandInForward(sql: text, statements: [RedshiftStandInStatement(sql: "COMMIT", isHidden: true, logText: ""),
                                                                        RedshiftStandInStatement(sql: text, logText: text, queryType: "DDL")]))
            default: nil
            }
        }
        let replies: [String: ScriptedPostgresServer.Reply] = ["COMMIT": .command("COMMIT"), "TRUNCATE t": .command("TRUNCATE TABLE")]
        try await Harness.with(server: Self.scripted(replies), rewrite: rewrite) { harness in
            let (client, greeting) = try await harness.signedIn()
            defer { client.close() }
            try await client.send(RedshiftStandInWire.parse(name: "a", sql: "SHOW search_path", parameterTypes: []), RedshiftStandInWire.bind(portal: "", statement: "a"),
                                  RedshiftStandInWire.describe("P", name: ""), RedshiftStandInWire.execute(portal: ""), RedshiftStandInWire.sync)
            let answered = try await client.readUntilReady()
            try #require(answered.count == 6)
            #expect(answered.map(\.kind) == ["1", "2", "T", "D", "C", "Z"])
            #expect(answered[3].values == ["$user, public"] && answered[4].tag == "SHOW")

            try await client.send(RedshiftStandInWire.parse(name: "r", sql: "LISTEN x", parameterTypes: []), RedshiftStandInWire.bind(portal: "", statement: "r"),
                                  RedshiftStandInWire.execute(portal: ""), RedshiftStandInWire.sync)
            let refused = try await client.readUntilReady()
            try #require(refused.count == 2)
            #expect(refused[0].notice?.value("C") == "0A000" && refused[1].kind == "Z")
            #expect(!harness.server.events.contains { event in
                switch event {
                case .parse, .bind, .execute: true
                default: false
                }
            })

            try await client.send(RedshiftStandInWire.parse(name: "t", sql: "TRUNCATE t", parameterTypes: []), RedshiftStandInWire.bind(portal: "", statement: "t"),
                                  RedshiftStandInWire.execute(portal: ""), RedshiftStandInWire.sync)
            let truncated = try await client.readUntilReady()
            #expect(truncated.map(\.kind) == ["1", "2", "C", "Z"])
            #expect(truncated.compactMap(\.tag) == ["TRUNCATE TABLE"])
            let own = RedshiftStandInStatements.ownName
            let events = harness.server.events
            let parsed = try #require(events.firstIndex(of: .parse(name: "t", sql: "TRUNCATE t")))
            let ownParse = try #require(events.firstIndex(of: .parse(name: own, sql: "COMMIT")))
            let ownBind = try #require(events.firstIndex(of: .bind(portal: own, parameters: [])))
            let bound = try #require(events.lastIndex(of: .bind(portal: "", parameters: [])))
            #expect(parsed < ownParse && ownParse < ownBind && ownBind < bound)
            #expect(events.contains(.execute(portal: own, maxRows: 0)))

            let log = await harness.standIn.state.queryLog
            #expect(log.map(\.text) == ["SHOW search_path", "LISTEN x", "TRUNCATE t"])
            #expect(log.map(\.status) == [.success, .failed, .success])
            #expect(await Self.statements(of: greeting.processID, in: harness).map(\.action) == ["answer", "refuse", "forward"])
        }
    }

    @Test("An error of a statement the stand-in adds loses what would name the stand-in's routines when the stand-in's SQL says so: by simple query, and through the extended protocol, where the front runs it before each Bind")
    func hiddenErrorContext() async throws {
        let hidden = "SELECT pg_standin.check_it()"
        let text = "CREATE VIEW v AS SELECT 1"
        // As the stand-in's SQL does it: the statement it adds goes in a Query's text, and before each Bind of a Parse's.
        let rewrite: Rewrite = { written, session in
            guard written == text else {
                return .forward(RedshiftStandInForward(sql: written, statements: [RedshiftStandInStatement(sql: written, logText: written)]))
            }
            return .forward(RedshiftStandInForward(sql: session.isExtendedQuery ? text : "\(hidden); \(text)", statements: [
                RedshiftStandInStatement(sql: hidden, isHidden: true, dropsErrorContext: true, logText: hidden),
                RedshiftStandInStatement(sql: text, logText: text)]))
        }
        let refusal = ScriptedPostgresServer.Reply.error(PGNotice(severity: "ERROR", code: "42501", message: "must be owner of relation v",
                                                                  context: "PL/pgSQL function pg_standin.check_it() line 3 at RAISE"))
        try await Harness.with(server: Self.scripted([hidden: refusal]), rewrite: rewrite) { harness in
            let (client, _) = try await harness.signedIn()
            defer { client.close() }
            let simple = try await client.query(text)
            let error = simple.first { $0.kind == "E" }?.notice
            #expect(error?.value("C") == "42501" && error?.message == "must be owner of relation v", "\(simple.map(\.kind))")
            #expect(error?.value("W") == nil)

            try await client.send(RedshiftStandInWire.parse(name: "", sql: text, parameterTypes: []), RedshiftStandInWire.bind(portal: "", statement: ""),
                                  RedshiftStandInWire.execute(portal: ""), RedshiftStandInWire.sync)
            let extended = try await client.readUntilReady()
            let extendedError = extended.first { $0.kind == "E" }?.notice
            #expect(extendedError?.value("C") == "42501" && extendedError?.value("W") == nil, "\(extended.map(\.kind))")
            #expect(extended.last?.kind == "Z")
        }
    }

    @Test("A refusal gives the client its notices, then its error, never the columns or rows of what the server runs in its place: by simple query and through the extended protocol, refusing a whole text or one statement of it, inside a transaction block and outside one; each is logged and evented as refused, and a gap has an event of its own")
    func refusals() async throws {
        let notice = RedshiftStandInNotice(message: "The function is a leader-node function.")
        func refusal(_ word: String, at position: Int, isGap: Bool = false, in text: String) -> RedshiftStandInRefusal {
            RedshiftStandInRefusal(code: "0A000", message: isGap ? "The local Redshift stand-in doesn't support \(word) here." : "\(word) isn't supported.",
                                   position: position, notices: [notice], isGap: isGap, rule: word.lowercased(), logText: text)
        }
        let listen = refusal("LISTEN", at: 1, in: "LISTEN x")
        // The same refusal as the second statement of "SELECT 1; LISTEN y", and a gap there.
        let listenLater = refusal("LISTEN", at: 11, in: "SELECT 1; LISTEN y")
        let unload = refusal("UNLOAD", at: 11, isGap: true, in: "SELECT 1; UNLOAD y")
        let rewrite = Self.rewriting { text in
            switch text {
            case "LISTEN x":
                return .refuse(listen)
            case "LISTEN y":
                return .forward(RedshiftStandInForward(sql: listen.backendSQL, statements: [
                    RedshiftStandInStatement(sql: listen.backendSQL, refusal: listen, logText: text, rules: ["listen"])]))
            case "SELECT 1; LISTEN y", "SELECT 1; UNLOAD y":
                let refused = text.hasSuffix("LISTEN y") ? listenLater : unload
                return .forward(RedshiftStandInForward(sql: "SELECT 1; " + refused.backendSQL, statements: [
                    RedshiftStandInStatement(sql: "SELECT 1", logText: "SELECT 1"),
                    RedshiftStandInStatement(sql: refused.backendSQL, refusal: refused, logText: String(text.dropFirst(10)), rules: [refused.rule]),
                ]))
            default:
                return nil
            }
        }
        // As the server raises a refusal: its notices, then its error, both naming the stand-in's routine.
        func raised(_ refused: RedshiftStandInRefusal) -> ScriptedPostgresServer.Reply {
            let routine = "PL/pgSQL function pg_standin.refuse(text,text,text,text,text[]) line 7 at RAISE"
            return .notices([PGNotice(severity: "INFO", code: "00000", message: notice.message, position: 3, context: routine)],
                            then: .error(PGNotice(severity: "ERROR", code: refused.code, message: refused.message, position: 8, context: routine)))
        }
        let replies: [String: ScriptedPostgresServer.Reply] = ["SELECT 1": .text(["?column?"], [["1"]]), listen.backendSQL: raised(listen),
                                                               unload.backendSQL: raised(unload)]
        try await Harness.with(server: Self.scripted(replies), rewrite: rewrite) { harness in
            let (client, greeting) = try await harness.signedIn()
            defer { client.close() }
            /// The refusal's notice, then its error pointing at `position`, after `before`; then ReadyForQuery.
            func expectRefused(_ messages: [RedshiftStandInWireMessage], _ refused: RedshiftStandInRefusal, before: [Character] = [],
                               status: Character, _ comment: Comment) {
                #expect(messages.map(\.kind) == before + ["N", "E", "Z"], comment)
                guard messages.count == before.count + 3 else { return }
                let info = messages[before.count].notice
                #expect(info?.severity == "INFO" && info?.message == notice.message, comment)
                #expect(info?.value("P") == nil && info?.value("W") == nil, comment)
                let error = messages[before.count + 1].notice
                #expect(error?.value("C") == refused.code && error?.message == refused.message, comment)
                #expect(error?.value("P") == refused.position.map(String.init) && error?.value("W") == nil, comment)
                #expect(messages.last?.body == [status.asciiValue ?? 0], comment)
            }
            func extended(_ sql: String, describesStatement: Bool = false) async throws -> [RedshiftStandInWireMessage] {
                var messages = [RedshiftStandInWire.parse(name: "", sql: sql, parameterTypes: [])]
                if describesStatement { messages.append(RedshiftStandInWire.describe("S", name: "")) }
                messages += [RedshiftStandInWire.bind(portal: "", statement: ""), RedshiftStandInWire.describe("P", name: ""),
                             RedshiftStandInWire.execute(portal: ""), RedshiftStandInWire.sync]
                try await client.send(messages)
                return try await client.readUntilReady()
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
                expectRefused(try await extended("LISTEN x"), listen, status: status, "a whole text through the extended protocol, \(place)")
                if block { try await restart() }
                expectRefused(try await extended("LISTEN y", describesStatement: true), listen, before: ["1", "t", "n", "2", "n"], status: status,
                              "a statement through the extended protocol, \(place)")
                if block { _ = try await client.query("ROLLBACK") }
            }
            expectRefused(try await client.query("SELECT 1; UNLOAD y"), unload, before: ["T", "D", "C"], status: "I", "a gap")
            // Outside a block the front refuses a whole text itself.
            #expect(harness.server.events.filter { $0 == .query(listen.backendSQL) }.count == 1)

            let log = await harness.standIn.state.queryLog.filter { !["SELECT 1", "BEGIN", "ROLLBACK"].contains($0.text) }
            #expect(log.map(\.text) == ["LISTEN x", "LISTEN y", "LISTEN x", "LISTEN y", "LISTEN x", "LISTEN y", "LISTEN x", "LISTEN y", "UNLOAD y"])
            #expect(log.allSatisfy { $0.status == .failed })
            #expect(log.map(\.error) == Array(repeating: listen.message, count: 8) + [unload.message])
            let events = await Self.statements(of: greeting.processID, in: harness).filter { !["SELECT 1", "BEGIN", "ROLLBACK"].contains($0.text) }
            #expect(events.map(\.action) == Array(repeating: "refuse", count: 8) + ["gap"])
            #expect(events.map(\.rules) == Array(repeating: ["listen"], count: 8) + [["unload"]])
            #expect(await harness.waitFor { $0 == .gap(session: greeting.processID, message: unload.message) })
        }
    }

    @Test("A statement the stand-in's SQL sends to another database runs on a connection of the session's own there: its result comes back shaped as the session's, a refused one's without its columns; through the extended protocol, its error fails the Parse")
    func otherDatabase() async throws {
        let refusal = RedshiftStandInRefusal(code: "0A000", message: "SHOW TABLES isn't supported there.", position: 1,
                                             notices: [RedshiftStandInNotice(message: "Read from another database.")], rule: "show-tables",
                                             logText: "SHOW TABLES FROM DATABASE other")
        let rewrite = Self.rewriting { text in
            switch text {
            case "SHOW SCHEMAS FROM DATABASE other":
                .forward(RedshiftStandInForward(sql: "SELECT nspname FROM pg_namespace", statements: [
                    RedshiftStandInStatement(sql: "SELECT nspname FROM pg_namespace", commandTag: "SHOW", logText: text, queryType: "UTILITY")],
                                                database: "other"))
            case "SHOW TABLES FROM DATABASE other":
                .forward(RedshiftStandInForward(sql: refusal.backendSQL, statements: [
                    RedshiftStandInStatement(sql: refusal.backendSQL, refusal: refusal, logText: text, rules: ["show-tables"])], database: "other"))
            case "SHOW COLUMNS FROM DATABASE other":
                .forward(RedshiftStandInForward(sql: "SELECT boom", statements: [RedshiftStandInStatement(sql: "SELECT boom", logText: text)],
                                                database: "other"))
            case "SHOW SCHEMAS FROM DATABASE gone":
                .forward(RedshiftStandInForward(sql: "SELECT nspname FROM pg_namespace", statements: [
                    RedshiftStandInStatement(sql: "SELECT nspname FROM pg_namespace", commandTag: "SHOW", logText: text, queryType: "UTILITY")],
                                                database: "gone"))
            default:
                nil
            }
        }
        let replies: [String: ScriptedPostgresServer.Reply] = [
            "SELECT nspname FROM pg_namespace": .text(["nspname"], [["public"]]),
            refusal.backendSQL: .notices([PGNotice(severity: "INFO", code: "00000", message: "Read from another database.", context: "PL/pgSQL function")],
                                         then: .error(PGNotice(severity: "ERROR", code: "0A000", message: refusal.message, context: "PL/pgSQL function"))),
            "SELECT boom": .error(PGNotice(severity: "ERROR", code: "42703", message: "column \"boom\" does not exist", position: 8)),
        ]
        let server = OSAllocatedUnfairLock<ScriptedPostgresServer?>(initialState: nil)
        let scripted: (inout ScriptedPostgresServer.Settings) -> Void = { settings in
            Self.scripted(replies)(&settings)
            settings.startupRefusal = {
                guard server.withLock({ $0 })?.startups.last?["database"] == "gone" else { return nil }
                return PGNotice(severity: "FATAL", code: "3D000", message: "database \"gone\" does not exist")
            }
        }
        try await Harness.with(server: scripted, rewrite: rewrite) { harness in
            server.withLock { $0 = harness.server }
            let (client, _) = try await harness.signedIn()
            defer { client.close() }
            let shown = try await client.query("SHOW SCHEMAS FROM DATABASE other")
            #expect(shown.map(\.kind) == ["T", "D", "C", "Z"])
            #expect(shown[1].values == ["public"] && shown[2].tag == "SHOW")
            #expect(harness.server.startups.contains { $0["database"] == "other" && $0["user"] == "puggle" })

            let refused = try await client.query("SHOW TABLES FROM DATABASE other")
            #expect(refused.map(\.kind) == ["N", "E", "Z"])
            #expect(refused.first?.notice?.value("W") == nil && refused.dropFirst().first?.notice?.value("P") == "1")

            for text in ["SHOW TABLES FROM DATABASE other", "SHOW COLUMNS FROM DATABASE other"] {
                try await client.send(RedshiftStandInWire.parse(name: "", sql: text, parameterTypes: []), RedshiftStandInWire.bind(portal: "", statement: ""),
                                      RedshiftStandInWire.describe("P", name: ""), RedshiftStandInWire.execute(portal: ""), RedshiftStandInWire.sync)
                let failed = try await client.readUntilReady()
                #expect(failed.map(\.kind) == (text.contains("TABLES") ? ["N", "E", "Z"] : ["E", "Z"]), "\(text)")
            }
            let log = await harness.standIn.state.queryLog
            #expect(log.map(\.text) == ["SHOW SCHEMAS FROM DATABASE other", "SHOW TABLES FROM DATABASE other", "SHOW TABLES FROM DATABASE other"])
            #expect(log.map(\.status) == [.success, .failed, .failed])

            // A database that isn't there refuses the sign-in with FATAL, which ends only that connection: the client
            // gets an ERROR and the session goes on, by simple query and through the extended protocol.
            let missing = try await client.query("SHOW SCHEMAS FROM DATABASE gone")
            #expect(missing.map(\.kind) == ["E", "Z"] && missing.last?.body == [UInt8(ascii: "I")])
            #expect(missing.first?.notice?.severity == "ERROR" && missing.first?.notice?.value("C") == "3D000")
            try await client.send(RedshiftStandInWire.parse(name: "", sql: "SHOW SCHEMAS FROM DATABASE gone", parameterTypes: []),
                                  RedshiftStandInWire.bind(portal: "", statement: ""), RedshiftStandInWire.execute(portal: ""), RedshiftStandInWire.sync)
            let parsed = try await client.readUntilReady()
            #expect(parsed.map(\.kind) == ["E", "Z"] && parsed.first?.notice?.severity == "ERROR" && parsed.first?.notice?.value("C") == "3D000")
            #expect(try await client.query("SELECT 1").last?.kind == "Z")
        }
    }

    @Test("The database a DROP DATABASE drops is read as the server reads its name: in lower case, or as written in double quotes")
    func droppedDatabase() {
        #expect(RedshiftStandInStatements.droppedDatabase("DROP DATABASE App_Other") == "app_other")
        #expect(RedshiftStandInStatements.droppedDatabase("  drop database if exists sales;") == "sales")
        #expect(RedshiftStandInStatements.droppedDatabase("DROP DATABASE \"Sales \"\"2026\"\"\" WITH (FORCE)") == "Sales \"2026\"")
        #expect(RedshiftStandInStatements.droppedDatabase("DROP DATABASE sales WITH (FORCE)") == "sales")
        #expect(RedshiftStandInStatements.droppedDatabase("DROP TABLE sales") == nil)
        #expect(RedshiftStandInStatements.droppedDatabase("SELECT 'DROP DATABASE sales'") == nil)
    }

    @Test("A statement whose result is its tag gives the client only the tag: by simple query, and through the extended protocol, where Describe says it returns no rows")
    func tagFromResult() async throws {
        let sql = "SELECT 'ANALYZE SKIP'"
        let rewrite = Self.rewriting { text in
            text == "ANALYZE t" ? .forward(RedshiftStandInForward(sql: sql, statements: [
                RedshiftStandInStatement(sql: sql, commandTagFromResult: true, logText: text, queryType: "UTILITY")])) : nil
        }
        try await Harness.with(server: Self.scripted([sql: .text(["tag"], [["ANALYZE SKIP"]])]), rewrite: rewrite) { harness in
            let (client, _) = try await harness.signedIn()
            defer { client.close() }
            let simple = try await client.query("ANALYZE t")
            #expect(simple.map(\.kind) == ["C", "Z"] && simple.first?.tag == "ANALYZE SKIP")
            try await client.send(RedshiftStandInWire.parse(name: "", sql: "ANALYZE t", parameterTypes: []), RedshiftStandInWire.bind(portal: "", statement: ""),
                                  RedshiftStandInWire.describe("P", name: ""), RedshiftStandInWire.execute(portal: ""), RedshiftStandInWire.sync)
            let extended = try await client.readUntilReady()
            #expect(extended.map(\.kind) == ["1", "2", "n", "C", "Z"])
            #expect(extended.first { $0.kind == "C" }?.tag == "ANALYZE SKIP")
            let log = await harness.standIn.state.queryLog
            #expect(log.map(\.status) == [.success, .success] && log.map(\.rows) == [1, 1])
        }
    }

    @Test("A statement only Redshift's leader node runs leaves the last query IDs the stand-in's SQL is told where they were")
    func leaderNodeOnly() async throws {
        let sessions = OSAllocatedUnfairLock<[String: RedshiftStandInSQLSession]>(initialState: [:])
        let rewrite: Rewrite = { text, session in
            sessions.withLock { $0[text] = session }
            return .forward(RedshiftStandInForward(sql: text, statements: [
                RedshiftStandInStatement(sql: text, isLeaderNodeOnly: text == "SHOW search_path", logText: text)]))
        }
        try await Harness.with(server: Self.scripted([:]), rewrite: rewrite) { harness in
            let (client, _) = try await harness.signedIn()
            defer { client.close() }
            for text in ["SELECT 1", "SHOW search_path", "SELECT 2"] {
                _ = try await client.query(text)
            }
            let log = await harness.standIn.state.queryLog
            try #require(log.count == 3)
            #expect(sessions.withLock { $0["SHOW search_path"]?.lastQueryID } == log[0].id)
            #expect(sessions.withLock { $0["SELECT 2"]?.lastQueryID } == log[0].id)
            #expect(sessions.withLock { $0["SELECT 2"]?.lastUserQueryID } == log[0].id)
        }
    }

    @Test("SQL the stand-in runs as the server's superuser once a statement ran does so on a connection of its own to the session's database, waiting at most 30 seconds for a lock, before the client hears the statement ended; when it fails, the client still hears it ended and a gap is recorded")
    func superuserSQL() async throws {
        let recorded = "SELECT pg_standin.record_vacuum('t')"
        let failing = "SELECT pg_standin.record_vacuum('u')"
        let rewrite = Self.rewriting { text in
            switch text {
            case "VACUUM t", "VACUUM u":
                .forward(RedshiftStandInForward(sql: text, statements: [
                    RedshiftStandInStatement(sql: text, commandTag: "VACUUM", effects: [.superuserSQL(text == "VACUUM t" ? recorded : failing)],
                                             logText: text, queryType: "UTILITY")]))
            default:
                nil
            }
        }
        let replies: [String: ScriptedPostgresServer.Reply] = [
            recorded: .command("SELECT 1"),
            failing: .error(PGNotice(severity: "ERROR", code: "42883", message: "function pg_standin.record_vacuum(unknown) does not exist")),
        ]
        try await Harness.with(server: Self.scripted(replies), rewrite: rewrite) { harness in
            let (client, greeting) = try await harness.signedIn()
            defer { client.close() }
            let vacuumed = try await client.query("VACUUM t")
            #expect(vacuumed.map(\.kind) == ["C", "Z"] && vacuumed.first?.tag == "VACUUM")
            // The client heard the statement ended only after the server ran the stand-in's SQL.
            #expect(harness.server.events.contains(.query(recorded)))
            #expect(harness.server.startups.contains { $0["user"] == "postgres" && $0["database"] == "dev" && $0["lock_timeout"] == "30s" })

            let failed = try await client.query("VACUUM u")
            #expect(failed.map(\.kind) == ["C", "Z"] && failed.first?.tag == "VACUUM")
            #expect(await harness.waitFor { event in
                if case .gap(let session, let message) = event { return session == greeting.processID && message.contains("record_vacuum") }
                return false
            })
            #expect(await harness.standIn.state.queryLog.map(\.status) == [.success, .success])
        }
    }

    @Test("A statement whose warnings the stand-in's SQL drops gives the client the server's other notices and none of its warnings, by simple query and through the extended protocol; another statement's warnings still arrive")
    func dropsWarnings() async throws {
        let rewrite = Self.rewriting { text in
            text == "VACUUM" ? .forward(RedshiftStandInForward(sql: text, statements: [
                RedshiftStandInStatement(sql: text, logText: text, queryType: "UTILITY", dropsWarnings: true)])) : nil
        }
        // What PostgreSQL tells a user who may vacuum only some of the tables.
        let vacuumed = ScriptedPostgresServer.Reply.notices([
            PGNotice(severity: "WARNING", code: "42501", message: "permission denied to vacuum \"pg_class\", skipping it"),
            PGNotice(severity: "INFO", code: "00000", message: "vacuuming \"dev.public.t\""),
            PGNotice(severity: "WARNING", code: "42501", message: "permission denied to vacuum \"pg_proc\", skipping it"),
            PGNotice(severity: "NOTICE", code: "00000", message: "a notice of the server's"),
        ], then: .command("VACUUM"))
        try await Harness.with(server: Self.scripted(["VACUUM": vacuumed, "VACUUM t": vacuumed]), rewrite: rewrite) { harness in
            let (client, _) = try await harness.signedIn()
            defer { client.close() }
            let simple = try await client.query("VACUUM")
            #expect(simple.map(\.kind) == ["N", "N", "C", "Z"])
            #expect(simple.compactMap(\.notice).map(\.severity) == ["INFO", "NOTICE"])
            try await client.send(RedshiftStandInWire.parse(name: "", sql: "VACUUM", parameterTypes: []), RedshiftStandInWire.bind(portal: "", statement: ""),
                                  RedshiftStandInWire.execute(portal: ""), RedshiftStandInWire.sync)
            let extended = try await client.readUntilReady()
            #expect(extended.map(\.kind) == ["1", "2", "N", "N", "C", "Z"])
            #expect(extended.compactMap(\.notice).map(\.message) == ["vacuuming \"dev.public.t\"", "a notice of the server's"])
            let other = try await client.query("VACUUM t")
            #expect(other.compactMap(\.notice).map(\.severity) == ["WARNING", "INFO", "WARNING", "NOTICE"])
        }
    }

    @Test("Each session tells the server its cluster's or its workgroup's namespace, which the stand-in's SQL reports")
    func namespaces() async throws {
        try await Harness.with(server: Self.scripted([:])) { harness in
            let (cluster, _) = try await harness.signedIn()
            cluster.close()
            let (workgroup, _) = try await harness.signedIn(endpoint: harness.workgroup)
            workgroup.close()
            let plane = await harness.standIn.state.controlPlane
            let clusterARN = try #require(plane.cluster("puggledb-test")?.namespaceARN)
            let workgroupNamespace = try #require(plane.workgroup("puggledb-wg").flatMap { plane.namespace($0.namespaceName)?.id })
            let namespaces = harness.server.startups.filter { $0["user"] == "puggle" }.compactMap { $0[RedshiftStandInBackend.namespaceSetting] }
            try #require(namespaces.count == 2)
            #expect(clusterARN.hasSuffix(":" + namespaces[0]))
            #expect(namespaces[1] == workgroupNamespace && namespaces[0] != namespaces[1])
        }
    }
}
