import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// What the fronts keep of each session's statements, and how sessions end without their client, in front of a scripted
/// PostgreSQL server: the query log and statement events, Redshift's sentences for cancelled statements, the idle
/// limits, and a cluster that's read-only while a classic resize runs.
@Suite("Redshift stand-in front: query log, cancels and idle sessions", .timeLimit(.minutes(2)))
struct RedshiftStandInFrontQueryLogTests {
    typealias Harness = RedshiftStandInFrontHarness
    typealias Client = RedshiftStandInTestClient

    /// The statements the scripted server answers for these tests, and the stand-in's type lookup.
    static func respond(_ sql: String) -> ScriptedPostgresServer.Reply {
        if let types = RedshiftStandInScriptedTypes.reply(sql) { return types }
        if sql.hasPrefix("SELECT pg_sleep(") { return .delay(.seconds(30), then: .text(["pg_sleep"], [[""]])) }
        if sql.hasPrefix("DO ") { return .command("DO") }
        switch sql {
        case "SELECT n FROM t":
            return .text(["n"], [["1"], ["2"]])
        case "INSERT INTO t SELECT n FROM t":
            return .command("INSERT 0 2")
        case "SELECT boom":
            return .error(PGNotice(severity: "ERROR", code: "42703", message: "column \"boom\" does not exist"))
        case "SELECT timed_out":
            return .error(PGNotice(severity: "ERROR", code: "57014", message: "canceling statement due to statement timeout"))
        case "SELECT slow_but_done":
            return .delay(.milliseconds(2500), then: .text(["n"], [["1"]]))
        default:
            return .command("SELECT 0")
        }
    }

    static func scripted(_ settings: inout ScriptedPostgresServer.Settings) {
        settings.respond = { sql, _ in respond(sql) }
    }

    /// The statement events a session's process ID recorded, by text.
    static func statements(of processID: Int32, in harness: Harness) async -> [String] {
        await statementEvents(of: processID, in: harness).map(\.text)
    }

    /// The statement events a session's process ID recorded: each one's user, database, query ID and text.
    static func statementEvents(of processID: Int32, in harness: Harness) async -> [(user: String, database: String, query: Int64?, text: String)] {
        await harness.standIn.state.recordedEvents.compactMap { event in
            guard case .statement(let session, let user, let database, let query, let text, _, _) = event, session == processID else { return nil }
            return (user, database, query, text)
        }
    }

    // MARK: The query log

    @Test("Each statement is logged as it starts with its session, user, database and deployment, then with how it ended and its rows; passwords are masked; each logged statement is a statement event with the same session, user, database, query ID and text")
    func queryLog() async throws {
        try await Harness.with(server: Self.scripted) { harness in
            let (client, greeting) = try await harness.signedIn()
            defer { client.close() }
            _ = try await client.query("SELECT n FROM t")
            _ = try await client.query("INSERT INTO t SELECT n FROM t")
            _ = try await client.query("SELECT boom")
            _ = try await client.query("ALTER USER puggle PASSWORD 'Secret-Pass-1'")
            try await client.send(RedshiftStandInWire.parse(name: "s1", sql: "SELECT n FROM t", parameterTypes: []),
                                  RedshiftStandInWire.bind(portal: "", statement: "s1"), RedshiftStandInWire.execute(portal: ""), RedshiftStandInWire.sync)
            try #require(try await client.readUntilReady().map(\.kind) == ["1", "2", "D", "D", "C", "Z"])
            _ = try await client.query(" ; ")

            let log = await harness.standIn.state.queryLog
            try #require(log.count == 5)
            #expect(log.map(\.text) == ["SELECT n FROM t", "INSERT INTO t SELECT n FROM t", "SELECT boom", "ALTER USER puggle PASSWORD '***'", "SELECT n FROM t"])
            #expect(log.map(\.status) == [.success, .success, .failed, .success, .success])
            #expect(log.map(\.rows) == [2, 2, nil, nil, 2])
            #expect(log.map(\.error) == [nil, nil, "column \"boom\" does not exist", nil, nil])
            #expect(log.allSatisfy { $0.session == greeting.processID && $0.user == "puggle" && $0.database == "dev" && $0.deployment == .provisioned })
            #expect(log.allSatisfy { record in record.endedAt.map { $0 >= record.startedAt } == true })
            #expect(Set(log.map(\.id)).count == 5)
            let events = await Self.statementEvents(of: greeting.processID, in: harness)
            #expect(events.map(\.text) == log.map(\.text))
            #expect(events.map(\.query) == log.map(\.id))
            #expect(events.allSatisfy { $0.user == "puggle" && $0.database == "dev" })
            let line = RedshiftStandInEvent.statement(session: 7, user: "puggle", database: "dev", query: 1001, text: "SELECT 1", rules: ["r1"], action: "forward").jsonLine
            #expect(line == #"{"action":"forward","database":"dev","event":"statement","query":1001,"rules":["r1"],"session":7,"text":"SELECT 1","user":"puggle"}"#)
            let unlogged = RedshiftStandInEvent.statement(session: 7, user: "puggle", database: "dev", query: nil, text: "SELECT 1", rules: [], action: "refuse").jsonLine
            #expect(!unlogged.contains("query"))
        }
    }

    @Test("The log keeps up to 16,000 characters of a statement's text as it came, for SYS_QUERY_TEXT's pieces, and its query type when it's known")
    func queryTextAndType() async {
        let state = RedshiftStandInState(configuration: RedshiftStandInConfiguration(backend: .init(host: "127.0.0.1", port: 1, user: "postgres", password: "x"),
                                                                                     identity: nil))
        let long = "SELECT '" + String(repeating: "a\nb\\", count: 5_000) + "'"
        let first = await state.beginQuery(session: 7, user: "puggle", database: "dev", text: long, deployment: .provisioned, queryType: "SELECT")
        let second = await state.beginQuery(session: 7, user: "puggle", database: "dev", text: "VACUUM", deployment: .provisioned)
        let log = await state.queryLog
        #expect(log.map(\.id) == [first, second])
        #expect(log.first?.text == String(long.prefix(RedshiftStandInState.queryTextLimit)) && RedshiftStandInState.queryTextLimit == 16_000)
        #expect(log.map(\.queryType) == ["SELECT", nil])
    }

    @Test("A workgroup's statements are logged as Serverless's; a statement still running when its session ends is logged as failed; statements the server skips after an error are logged with it")
    func queryLogEdges() async throws {
        try await Harness.with(server: Self.scripted) { harness in
            let (client, _) = try await harness.signedIn(endpoint: harness.workgroup)
            _ = try await client.query("SELECT n FROM t")
            try await client.send(RedshiftStandInWire.query("SELECT pg_sleep(30)"))
            #expect(await harness.waitForServer { $0 == .query("SELECT pg_sleep(30)") })
            client.close()
            #expect(await harness.waitFor { if case .sessionEnded = $0 { true } else { false } })

            // The second Execute comes after the first one's error, so the server skips it.
            let (other, _) = try await harness.signedIn()
            defer { other.close() }
            try await other.send(RedshiftStandInWire.parse(name: "", sql: "SELECT boom", parameterTypes: []), RedshiftStandInWire.bind(portal: "", statement: ""),
                                 RedshiftStandInWire.execute(portal: ""), RedshiftStandInWire.execute(portal: ""), RedshiftStandInWire.sync)
            try #require(try await other.readUntilReady().map(\.kind) == ["1", "2", "E", "Z"])

            let log = await harness.standIn.state.queryLog
            try #require(log.count == 4)
            #expect(log[0].deployment == .serverless && log[0].status == .success)
            #expect(log[1].text == "SELECT pg_sleep(30)" && log[1].status == .failed && log[1].error == RedshiftStandInRelay.sessionEndedSentence)
            #expect(log[2...].allSatisfy { $0.deployment == .provisioned && $0.status == .failed && $0.error == "column \"boom\" does not exist" })
        }
    }

    @Test("A session's start is an event with its process ID, database, sign-in method, protocol level and the client's startup parameters, as Redshift's connection log keeps them")
    func sessionStarted() async throws {
        try await Harness.with(server: Self.scripted) { harness in
            let credentials = Client.Credentials(user: "puggle", password: "Puggle-Test-1", parameters: [
                ("application_name", "PuggleDB"), ("driver_version", "PuggleDB 1.0 (100)"), ("os_version", "macOS 26.2"), ("plugin_name", "")])
            let (client, greeting) = try await harness.signedIn(credentials, protocolLevel: 2)
            defer { client.close() }
            let expected: [String: String] = ["user": "puggle", "database": "dev", "client_protocol_version": "2", "application_name": "PuggleDB",
                                              "driver_version": "PuggleDB 1.0 (100)", "os_version": "macOS 26.2", "plugin_name": ""]
            let processID = greeting.processID
            #expect(await harness.waitFor {
                $0 == .sessionStarted(endpoint: harness.cluster, user: "puggle", session: processID, database: "dev", method: "md5", protocolLevel: 2,
                                      parameters: expected)
            })
            let line = RedshiftStandInEvent.sessionStarted(endpoint: "e", user: "u", session: 7, database: "dev", method: "sha256", protocolLevel: 1,
                                                           parameters: ["driver_version": "PuggleDB 1.0"]).jsonLine
            #expect(line == #"{"database":"dev","endpoint":"e","event":"sessionStarted","method":"sha256","parameters":{"driver_version":"PuggleDB 1.0"},"protocolLevel":1,"session":7,"user":"u"}"#)
        }
    }

    // MARK: Cancels

    @Test("A statement cancelled on request gets Redshift's sentence with its query ID, or the message a CANCEL left for it; a statement timeout gets the documentation's other spelling; the log says canceled")
    func cancelSentences() async throws {
        try await Harness.with(server: Self.scripted) { harness in
            let (client, greeting) = try await harness.signedIn()
            defer { client.close() }
            /// Runs `sql` (or the extended protocol's Parse, Bind, Execute and Sync) and cancels it with a cancel request.
            func cancelled(_ sql: String, extended: Bool = false) async throws -> RedshiftStandInWireNotice? {
                let executions = harness.server.events.filter { if case .execute = $0 { true } else { false } }.count
                if extended {
                    try await client.send(RedshiftStandInWire.parse(name: "", sql: sql, parameterTypes: []), RedshiftStandInWire.bind(portal: "", statement: ""),
                                          RedshiftStandInWire.execute(portal: ""), RedshiftStandInWire.sync)
                    #expect(await harness.waitForServer { _ in harness.server.events.filter { if case .execute = $0 { true } else { false } }.count > executions })
                } else {
                    try await client.send(RedshiftStandInWire.query(sql))
                    #expect(await harness.waitForServer { $0 == .query(sql) })
                }
                let canceller = try await harness.client()
                try await canceller.send(RedshiftStandInWire.cancelRequest(processID: greeting.processID, key: greeting.key))
                canceller.close()
                return try await client.readUntilReady().first { $0.kind == "E" }?.notice
            }

            let plain = try #require(try await cancelled("SELECT pg_sleep(30)"))
            var log = await harness.standIn.state.queryLog
            let first = try #require(log.last)
            #expect(plain.value("C") == "57014" && plain.value("M") == "Query (\(first.id)) cancelled on user's request")
            #expect(first.status == .canceled && first.error == plain.value("M"))

            harness.standIn.fronts.setCancelMessage("Long-running query", for: greeting.processID)
            let left = try #require(try await cancelled("SELECT pg_sleep(31)"))
            #expect(left.value("C") == "57014" && left.value("M") == "Long-running query")
            #expect(await harness.standIn.state.queryLog.last?.error == "Long-running query")

            let extended = try #require(try await cancelled("SELECT pg_sleep(32)", extended: true))
            log = await harness.standIn.state.queryLog
            let third = try #require(log.last)
            #expect(third.text == "SELECT pg_sleep(32)" && third.status == .canceled)
            #expect(extended.value("M") == "Query (\(third.id)) cancelled on user's request")

            let timedOut = try #require(try await client.query("SELECT timed_out").first?.notice)
            let fourth = try #require(await harness.standIn.state.queryLog.last)
            #expect(timedOut.value("M") == "Query (\(fourth.id)) canceled on user's request" && fourth.status == .canceled)
        }
    }

    @Test("A CANCEL's message is taken once, and only by its session")
    func cancelMessages() async throws {
        try await Harness.with(server: Self.scripted) { harness in
            let fronts = harness.standIn.fronts
            fronts.setCancelMessage("Stopped by the operator", for: 5001)
            #expect(fronts.takeCancelMessage(for: 5002) == nil)
            #expect(fronts.takeCancelMessage(for: 5001) == "Stopped by the operator")
            #expect(fronts.takeCancelMessage(for: 5001) == nil)
        }
    }

    @Test("Cancel sentences, row counts from command tags, and masked passwords")
    func sentencesAndCounts() throws {
        let request = RedshiftStandInWireNotice(severity: "ERROR", code: "57014", message: RedshiftStandInRelay.cancelledByRequest)
        let timeout = RedshiftStandInWireNotice(severity: "ERROR", code: "57014", message: RedshiftStandInRelay.cancelledByTimeout)
        let other = RedshiftStandInWireNotice(severity: "ERROR", code: "57014", message: "COPY from stdin failed: no")
        #expect(RedshiftStandInRelay.cancelSentence(request, queryID: 1042, message: nil) == "Query (1042) cancelled on user's request")
        #expect(RedshiftStandInRelay.cancelSentence(request, queryID: 1042, message: "Long-running query") == "Long-running query")
        #expect(RedshiftStandInRelay.cancelSentence(timeout, queryID: 1042, message: nil) == "Query (1042) canceled on user's request")
        #expect(RedshiftStandInRelay.cancelSentence(other, queryID: 1042, message: nil) == nil)
        #expect(RedshiftStandInRelay.cancelSentence(request, queryID: nil, message: nil) == nil)

        #expect(RedshiftStandInRelay.rowCount(RedshiftStandInWire.commandComplete("INSERT 0 3")) == 3)
        #expect(RedshiftStandInRelay.rowCount(RedshiftStandInWire.commandComplete("SELECT 12")) == 12)
        #expect(RedshiftStandInRelay.rowCount(RedshiftStandInWire.commandComplete("CREATE TABLE")) == nil)
        #expect(RedshiftStandInRelay.rowCount(RedshiftStandInWire.commandComplete("BEGIN")) == nil)

        #expect(RedshiftStandInSession.masked("CREATE USER ann PASSWORD 'it''s-Secret-1' VALID UNTIL '2030-01-01'")
            == "CREATE USER ann PASSWORD '***' VALID UNTIL '2030-01-01'")
        #expect(RedshiftStandInSession.masked("alter user ann password 'md5abc'; ALTER USER bob PASSWORD 'sha256|x|y'")
            == "alter user ann password '***'; ALTER USER bob PASSWORD '***'")
        #expect(RedshiftStandInSession.masked("ALTER USER ann PASSWORD DISABLE") == "ALTER USER ann PASSWORD DISABLE")
        #expect(RedshiftStandInSession.masked("SELECT 'password' AS word") == "SELECT 'password' AS word")
    }

    // MARK: Idle sessions

    @Test("A session idle past its limit ends with FATAL 57P05 and one idle in an open transaction with FATAL 25P03, each with its sentence; a statement running past the limit isn't idle")
    func idleSessions() async throws {
        try await Harness.with(server: Self.scripted, { configuration in
            configuration.idleSessionSeconds = 1.5
            configuration.idleTransactionSeconds = 1.5
            configuration.idleTransactionMessage = "Idle in a transaction for too long."
        }) { harness in
            let (client, _) = try await harness.signedIn()
            defer { client.close() }
            #expect(try await client.query("SELECT slow_but_done").map(\.kind) == ["T", "D", "C", "Z"])
            let ended = try await client.read(timeout: 10)
            #expect(ended.notice?.value("S") == "FATAL" && ended.notice?.value("C") == "57P05")
            #expect(ended.notice?.value("M") == RedshiftStandInSession.idleSessionMessage)
            await #expect(throws: (any Error).self) { _ = try await client.read(timeout: 5) }
            #expect(await harness.waitFor { $0 == .sessionEnded(endpoint: harness.cluster, user: "puggle", reason: RedshiftStandInSession.idleSessionMessage) })

            let (other, _) = try await harness.signedIn()
            defer { other.close() }
            #expect(try await other.query("BEGIN").last?.body == [UInt8(ascii: "T")])
            let idle = try await other.read(timeout: 10)
            #expect(idle.notice?.value("C") == "25P03" && idle.notice?.value("M") == "Idle in a transaction for too long.")
        }
    }

    @Test("A user's SESSION TIMEOUT, which the front reads from the server at sign-in, wins over the configured limit")
    func userSessionTimeout() async throws {
        try await Harness.with(server: { settings in
            settings.respond = { sql, _ in
                sql == "SELECT session_timeout FROM pg_standin.user_settings('puggle')" ? .text(["session_timeout"], [["1"]]) : Self.respond(sql)
            }
        }, { $0.idleSessionSeconds = 600 }) { harness in
            let (client, _) = try await harness.signedIn()
            defer { client.close() }
            let (other, _) = try await harness.signedIn(.init(user: "puggle_sha", password: "Puggle-Sha-1"))
            defer { other.close() }
            let ended = try await client.read(timeout: 10)
            #expect(ended.notice?.value("C") == "57P05")
            #expect(try await other.query("SELECT 1").last?.kind == "Z")
        }
    }

    // MARK: Read-only clusters

    @Test("While a classic resize runs, the cluster takes connections, and their sessions are read-only on the server")
    func readOnlyDuringClassicResize() async throws {
        try await Harness.with(server: Self.scripted, { $0.stateDelaySeconds = 120 }) { harness in
            let resizing = await harness.standIn.state.withControlPlane { plane in
                (try? plane.resizeCluster("puggledb-test", nodeType: nil, clusterType: "multi-node", numberOfNodes: 2, classic: true, at: Date())) != nil
            }
            try #require(resizing)
            let endpoint = try #require(harness.configuration.endpoints.first { $0.target == "puggledb-test" })
            #expect(await harness.standIn.state.admission(to: endpoint) == .readOnly(status: "resizing"))
            let (client, _) = try await harness.signedIn()
            defer { client.close() }
            #expect(harness.server.startups.contains { $0["user"] == "puggle" && $0["default_transaction_read_only"] == "on" })

            // The workgroup isn't resizing.
            let (serverless, _) = try await harness.signedIn(endpoint: harness.workgroup)
            defer { serverless.close() }
            #expect(harness.server.startups.filter { $0["user"] == "puggle" }.map { $0["default_transaction_read_only"] } == ["on", nil])
        }
    }
}
