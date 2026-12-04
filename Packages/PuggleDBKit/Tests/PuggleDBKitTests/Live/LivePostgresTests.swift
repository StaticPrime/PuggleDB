import Foundation
import Testing
@testable import PuggleDBKit

/// The client against a real server (`PUGGLEDB_LIVE_PG_URI`).
@Suite("Live: PostgreSQL client", .enabled(if: PGLive.isAvailable), .inPGTurns, .timeLimit(.minutes(3)))
struct LivePostgresClientTests {
    private var uri: String { PGLive.uri ?? "" }

    @Test("Test Connection names the server's version and its databases")
    func testConnection() async throws {
        let steps = StepLog()
        let result = try await PGLiveServers.connector.test(try PGLiveServers.request(uri)) { steps.append($0) }
        #expect(result.serverVersion.major >= 12)
        #expect(result.databases.contains("postgres"))
        #expect(result.databases.contains("template1"))
        #expect(steps.entries.contains(ConnectionTestStep(kind: .serverVersion, outcome: .succeeded, detail: "PostgreSQL \(result.serverVersion.short).")))
        #expect(steps.entries.contains(ConnectionTestStep(kind: .listingDatabases, outcome: .succeeded, detail: "Found \(result.databases.count) databases.")))
    }

    @Test("The database list reads pg_database: owner, encoding, flags and sizes")
    func databases() async throws {
        let session = try await PGLive.session()
        let databases = try await session.databases()
        let template0 = try #require(databases.first { $0.name == "template0" })
        #expect(template0.isTemplate)
        #expect(!template0.allowsConnections)
        #expect(template0.owner == "postgres")
        #expect(template0.encoding == "UTF8")
        #expect((databases.first { $0.name == "postgres" }?.size ?? 0) > 1_000_000)
        #expect(databases.map(\.name) == databases.map(\.name).sorted())
        await session.disconnect()
    }

    @Test("The built-in type names PuggleDB knows from the start are format_type's own")
    func builtInTypeNames() async throws {
        let session = try await PGLive.session()
        let oids = PGTypeNames.builtIns.keys.map { String($0.oid) }.joined(separator: ",")
        let result = try await session.query("SELECT oid::int8, pg_catalog.format_type(oid, -1) FROM pg_catalog.pg_type WHERE oid = ANY('{\(oids)}'::oid[])", in: "postgres")
        var mismatches: [String] = []
        for row in result.rows {
            guard let oid = row[0].flatMap({ UInt32($0) }), let name = row[1] else { continue }
            let known = PGTypeNames.builtIns[PGTypeNames.Key(oid: oid, modifier: -1)]
            if known != name { mismatches.append("\(oid): \(known ?? "nil") ≠ \(name)") }
        }
        #expect(mismatches.isEmpty, "\(mismatches)")
        #expect(result.rows.count == PGTypeNames.builtIns.count)
        await session.disconnect()
    }

    @Test("Columns get format_type's names, modifiers and user types included")
    func columnTypeNames() async throws {
        try await PGLive.withScratchDatabase { session, database in
            _ = try await session.execute("CREATE TYPE mood AS ENUM ('sad', 'happy'); CREATE DOMAIN short_text AS varchar(20)", in: database)
            let result = try await session.query(
                "SELECT 'x'::varchar(40) AS a, 1.5::numeric(10,2) AS b, now()::timestamp(3) AS c, 'happy'::mood AS d, ARRAY['a']::text[] AS e, 'q'::short_text AS f, 1 AS g",
                in: database
            )
            #expect(result.columns.map(\.typeName) == [
                "character varying(40)", "numeric(10,2)", "timestamp(3) without time zone", "mood", "text[]", "character varying(20)", "integer",
            ])
            let streamed = LockedValue<[PGColumn]>([])
            _ = try await session.withConnection(to: database) { connection in
                try await connection.stream("SELECT 'happy'::mood AS m, 'y'::varchar(7) AS v", parameters: [], batchSize: 10, columns: { streamed.set($0) }, rows: { _ in })
            }
            #expect(streamed.value.map(\.typeName) == ["mood", "character varying(7)"])
            // In a transaction, the lookup leaves the transaction open and well.
            let connection = try await session.openConnection(to: database)
            _ = try await connection.execute("CREATE TYPE size AS ENUM ('s', 'm'); BEGIN")
            #expect(try await connection.query("SELECT 'm'::size AS z").columns.first?.typeName == "size")
            #expect(await connection.transactionStatus == .inTransaction)
            _ = try await connection.execute("ROLLBACK")
            await connection.close()
        }
    }

    @Test("A large result streams in batches without being kept, and a row limit fetches only the first rows")
    func largeResults() async throws {
        let session = try await PGLive.session()
        let count = LockedValue(0)
        let batches = LockedValue(0)
        let tag = try await session.withConnection(to: "postgres") { connection in
            try await connection.stream("SELECT g, md5(g::text) FROM generate_series(1, 300000) g", parameters: [], batchSize: 5_000, columns: { columns in
                #expect(columns.map(\.typeName) == ["integer", "text"])
            }, rows: { rows in
                count.withLock { $0 += rows.count }
                batches.withLock { $0 += 1 }
            })
        }
        #expect(tag == "SELECT 300000")
        #expect(count.value == 300_000)
        #expect(batches.value == 60)
        let clock = ContinuousClock()
        let start = clock.now
        // In the select list the server makes the series a row at a time; in FROM it makes all 50 million rows before the first.
        let first = try await session.execute("SELECT generate_series(1, 50000000) AS g", parameters: [], in: "postgres", options: PGExecuteOptions(maxRows: 100))
        #expect(first.first?.rows.count == 100)
        #expect(first.first?.commandTag == "")
        #expect(start.duration(to: clock.now) < .seconds(5))
        let parameterized = try await session.query("SELECT $1::int + $2::int AS sum, $3::text IS NULL AS missing", parameters: ["40", "2", nil], in: "postgres")
        #expect(parameterized.rows == [["42", "t"]])
        await session.disconnect()
    }

    @Test("COPY both ways: rows in, the same rows out; a bad row's error and a failed read both leave the connection usable")
    func copy() async throws {
        try await PGLive.withScratchDatabase { session, database in
            _ = try await session.execute("CREATE TABLE items (id int PRIMARY KEY, name text)", in: database)
            let connection = try await session.openConnection(to: database)
            let lines = (1...10_000).map { "\($0)\titem \($0)\n" }
            let chunks = LockedValue(stride(from: 0, to: lines.count, by: 1_000).map { Data(lines[$0..<min($0 + 1_000, lines.count)].joined().utf8) })
            let tag = try await connection.copyIn("COPY items FROM STDIN") { chunks.withLock { $0.isEmpty ? nil : $0.removeFirst() } }
            #expect(tag == "COPY 10000")
            let out = LockedValue(Data())
            let outTag = try await connection.copyOut("COPY (SELECT * FROM items ORDER BY id) TO STDOUT") { chunk in out.withLock { $0.append(chunk) } }
            #expect(outTag == "COPY 10000")
            #expect(String(decoding: out.value, as: UTF8.self) == lines.joined())

            let bad = LockedValue([Data("20001\tok\n".utf8), Data("not-a-number\toops\n".utf8)])
            let error = await #expect(throws: PGError.self) {
                _ = try await connection.copyIn("COPY items FROM STDIN") { bad.withLock { $0.isEmpty ? nil : $0.removeFirst() } }
            }
            #expect(error?.code == "22P02")
            #expect(error?.notice.context?.contains("COPY items") == true)
            struct ReadFailed: Error {}
            await #expect(throws: ReadFailed.self) {
                _ = try await connection.copyIn("COPY items FROM STDIN") { throw ReadFailed() }
            }
            #expect(try await connection.query("SELECT count(*) FROM items").rows == [["10000"]])
            await connection.close()
        }
    }

    @Test("Cancelling a pg_sleep stops it on the server at once, and the connection goes on")
    func cancel() async throws {
        let session = try await PGLive.session()
        let connection = try await session.openConnection(to: "postgres")
        let clock = ContinuousClock()
        let start = clock.now
        let task = Task { try await connection.execute("SELECT pg_sleep(60)") }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(start.duration(to: clock.now) < .seconds(5))
        let state = try await session.query("SELECT state FROM pg_stat_activity WHERE pid = $1::int", parameters: [String(connection.processID)], in: "postgres")
        #expect(state.rows == [["idle"]])
        #expect(try await connection.query("SELECT 1").rows == [["1"]])
        let running = Task { try await connection.execute("SELECT pg_sleep(60)") }
        try await Task.sleep(for: .milliseconds(300))
        await connection.cancel()
        let error = await #expect(throws: PGError.self) { _ = try await running.value }
        #expect(error?.code == "57014")
        await connection.close()
        await session.disconnect()
    }

    @Test("Notices arrive as they're raised, and NOTIFY reaches a listening connection while it's idle")
    func noticesAndNotify() async throws {
        let session = try await PGLive.session()
        let listener = try await session.openConnection(to: "postgres")
        let notices = LockedValue<[PGNotice]>([])
        await listener.setNoticeHandler { notice in notices.withLock { $0.append(notice) } }
        _ = try await listener.execute("DO $$ BEGIN RAISE NOTICE 'hello %', 42; RAISE WARNING 'careful' USING DETAIL = 'very', HINT = 'slowly'; END $$")
        #expect(notices.value.map(\.message) == ["hello 42", "careful"])
        #expect(notices.value.map(\.severity) == ["NOTICE", "WARNING"])
        #expect(notices.value.last?.detail == "very")
        #expect(notices.value.last?.hint == "slowly")
        let notifications = LockedValue<[PGNotification]>([])
        await listener.setNotificationHandler { notification in notifications.withLock { $0.append(notification) } }
        _ = try await listener.execute("LISTEN puggle_orders")
        let sender = try await session.openConnection(to: "postgres")
        _ = try await sender.execute("NOTIFY puggle_orders, 'order 42'")
        #expect(try await Live.eventually(within: .seconds(5)) { !notifications.value.isEmpty })
        #expect(notifications.value == [PGNotification(channel: "puggle_orders", payload: "order 42", processID: sender.processID)])
        await sender.close()
        await listener.close()
        await session.disconnect()
    }

    @Test("Errors carry the server's fields")
    func errors() async throws {
        try await PGLive.withScratchDatabase { session, database in
            _ = try await session.execute("CREATE TABLE t (id int CONSTRAINT t_pkey PRIMARY KEY); INSERT INTO t VALUES (1)", in: database)
            let duplicate = await #expect(throws: PGError.self) { _ = try await session.execute("INSERT INTO t VALUES (1)", in: database) }
            #expect(duplicate?.code == "23505")
            #expect(duplicate?.notice.table == "t")
            #expect(duplicate?.notice.schema == "public")
            #expect(duplicate?.notice.constraint == "t_pkey")
            #expect(duplicate?.notice.detail == "Key (id)=(1) already exists.")
            let syntax = await #expect(throws: PGError.self) { _ = try await session.execute("SELECT FROM WHERE", in: database) }
            #expect(syntax?.code == "42601")
            #expect(syntax?.notice.position == 13)
            let missing = await #expect(throws: PGError.self) { _ = try await session.execute("SELECT * FROM nope", parameters: ["1"], in: database) }
            #expect(missing?.code == "42P01" || missing?.code == "08P01")
        }
    }

    @Test("A statement timeout is the server's, for that statement only")
    func statementTimeout() async throws {
        let session = try await PGLive.session()
        let connection = try await session.openConnection(to: "postgres")
        let error = await #expect(throws: PGError.self) {
            _ = try await connection.execute("SELECT pg_sleep(5)", parameters: [], options: PGExecuteOptions(timeout: .milliseconds(300)))
        }
        #expect(error?.code == "57014")
        #expect(error?.message == "canceling statement due to statement timeout")
        #expect(try await connection.query("SHOW statement_timeout").rows == [["0"]])
        await connection.close()
        await session.disconnect()
    }

    @Test("The profile's search path, statement timeout and read-only mode apply from the start, and stay after RESET")
    func profileSettings() async throws {
        let session = try await PGLiveServers.connect(uri) { profile in
            profile.searchPath = "pg_catalog, public"
            profile.statementTimeoutSeconds = 7
            profile.isReadOnly = true
            profile.applicationName = "PuggleDB live test"
        }
        let connection = try await session.openConnection(to: "postgres")
        _ = try await connection.execute("RESET ALL")
        #expect(try await connection.query("SHOW search_path").rows == [["pg_catalog, public"]])
        #expect(try await connection.query("SHOW statement_timeout").rows == [["7s"]])
        #expect(try await connection.query("SHOW application_name").rows == [["PuggleDB live test"]])
        let refused = await #expect(throws: PGError.self) { _ = try await connection.execute("CREATE TEMP TABLE nope (a int)") }
        #expect(refused?.code == "25006")
        #expect(await connection.transactionStatus == .idle)
        await connection.close()
        await session.disconnect()
    }

    @Test("Transactions: the status follows BEGIN, a failure and ROLLBACK; a pooled connection left open is closed")
    func transactions() async throws {
        let session = try await PGLive.session()
        let connection = try await session.openConnection(to: "postgres")
        _ = try await connection.execute("BEGIN")
        #expect(await connection.transactionStatus == .inTransaction)
        await #expect(throws: PGError.self) { _ = try await connection.execute("SELECT 1/0") }
        #expect(await connection.transactionStatus == .failed)
        _ = try await connection.execute("ROLLBACK")
        #expect(await connection.transactionStatus == .idle)
        await connection.close()
        let left = try await session.withConnection(to: "postgres") { connection in
            _ = try await connection.execute("BEGIN")
            return connection.processID
        }
        let next = try await session.withConnection(to: "postgres") { $0.processID }
        #expect(next != left)
        await session.disconnect()
    }

    @Test("A connection an administrator ends says so, and the pool replaces it")
    func terminated() async throws {
        let session = try await PGLive.session()
        let connection = try await session.openConnection(to: "postgres")
        _ = try await session.execute("SELECT pg_terminate_backend($1::int)", parameters: [String(connection.processID)], in: "postgres")
        let error = await #expect(throws: DatabaseError.self) {
            try await Task.sleep(for: .milliseconds(200))
            _ = try await connection.execute("SELECT 1")
        }
        #expect(error?.errorDescription?.hasSuffix("ended the connection: terminating connection due to administrator command.") == true)
        #expect(error?.isConnectionFailure == true)
        let pooled = try await session.withConnection(to: "postgres") { $0.processID }
        let admin = try await session.openConnection(to: "postgres")
        _ = try await admin.execute("SELECT pg_terminate_backend($1::int)", parameters: [String(pooled)])
        try await Task.sleep(for: .milliseconds(200))
        #expect(try await session.query("SELECT 1", in: "postgres").rows == [["1"]])
        await admin.close()
        await connection.close()
        await session.disconnect()
    }

    @Test("A role at its connection limit is refused just the one connection more: its console keeps its transaction, its pooled connection works, and the next server of the list isn't tried")
    func connectionLimit() async throws {
        let admin = try await PGLive.session()
        let database = admin.profile.initialDatabase
        let role = "puggledb_t_few_" + UUID().uuidString.prefix(8).lowercased()
        _ = try await admin.execute("CREATE ROLE \(role) LOGIN PASSWORD 'few' CONNECTION LIMIT 2", in: database)
        do {
            // The same server twice: a session that chose again would say that none of its servers took the connection.
            let request = try PGLiveServers.request(uri, secrets: ConnectionSecrets(password: "few")) { profile in
                profile.username = role
                profile.auth = .password
                profile.hosts += profile.hosts
            }
            let session = try await PGLiveServers.connector.connect(request)
            let console = try await session.openConnection(to: database)
            _ = try await console.execute("BEGIN; CREATE TEMP TABLE puggledb_t_kept (n int) ON COMMIT DROP; INSERT INTO puggledb_t_kept VALUES (1)")
            let own = await #expect(throws: DatabaseError.self) { _ = try await session.openConnection(to: database) }
            let pooled = await #expect(throws: DatabaseError.self) { _ = try await session.query("SELECT 1", in: "template1") }
            for refused in [own, pooled] {
                #expect(refused?.errorDescription?.contains("has no room for another connection (too many connections for role \"\(role)\")") == true,
                        "\(refused?.errorDescription ?? "")")
            }
            #expect(await console.transactionStatus == .inTransaction)
            #expect(try await console.query("SELECT n::text FROM puggledb_t_kept").rows == [["1"]])
            #expect(try await session.query("SELECT 'pooled'", in: database).rows == [["pooled"]])
            _ = try await console.execute("COMMIT")
            await console.close()
            // The server notices that the console is gone a moment after.
            #expect(try await Live.eventually {
                guard let again = try? await session.openConnection(to: database) else { return false }
                await again.close()
                return true
            })
            await session.disconnect()
        } catch {
            _ = try? await admin.execute("DROP ROLE \(role)", in: database)
            await admin.disconnect()
            throw error
        }
        _ = try await admin.execute("DROP ROLE \(role)", in: database)
        await admin.disconnect()
    }

    @Test("A connection closed with a wait for the server is gone from it when the close returns, though its process first drops 400 temporary tables: catches a console's Reconnect refused at its role's connection limit")
    func closeAndWaitForServer() async throws {
        let admin = try await PGLive.session()
        let database = admin.profile.initialDatabase
        let role = "puggledb_t_wait_" + UUID().uuidString.prefix(8).lowercased()
        _ = try await admin.execute("CREATE ROLE \(role) LOGIN PASSWORD 'wait'", in: database)
        do {
            let request = try PGLiveServers.request(uri, secrets: ConnectionSecrets(password: "wait")) { profile in
                profile.username = role
                profile.auth = .password
            }
            let session = try await PGLiveServers.connector.connect(request)
            var console = try await session.openConnection(to: database)
            for _ in 0..<3 {
                _ = try await console.execute("DO $$ BEGIN FOR i IN 1..400 LOOP EXECUTE format('CREATE TEMPORARY TABLE t%s (a integer PRIMARY KEY, b text)', i); END LOOP; END $$")
                // The role at its limit: the console's own connection and the session's pooled one.
                let count = try await admin.query("SELECT count(*)::text FROM pg_catalog.pg_stat_activity WHERE usename = $1", parameters: [role], in: database)
                _ = try await admin.execute("ALTER ROLE \(role) CONNECTION LIMIT \(count.rows.first?.first.flatMap { $0 } ?? "1")", in: database)
                await console.closeAndWaitForServer()
                #expect(try await admin.query("SELECT count(*)::text FROM pg_catalog.pg_stat_activity WHERE pid = $1", parameters: [String(console.processID)],
                                              in: database).rows == [["0"]])
                console = try await session.openConnection(to: database)
                _ = try await admin.execute("ALTER ROLE \(role) CONNECTION LIMIT -1", in: database)
            }
            await console.close()
            await session.disconnect()
        } catch {
            _ = try? await admin.execute("DROP ROLE \(role)", in: database)
            await admin.disconnect()
            throw error
        }
        _ = try await admin.execute("DROP ROLE \(role)", in: database)
        await admin.disconnect()
    }

    @Test("Statements on pooled connections to two databases whose names differ only in how an accent is written each run in their own database: catches a statement for one run in the other, as pools kept under a String take the two for one")
    func accentTwinDatabases() async throws {
        let admin = try await PGLive.session()
        let home = admin.profile.initialDatabase
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let names = ["puggledb_t_caf\u{E9}_" + suffix, "puggledb_t_cafe\u{301}_" + suffix]
        let force = admin.serverVersion.major >= 13 ? " WITH (FORCE)" : ""
        func dropBoth() async {
            for name in names { _ = try? await admin.execute("DROP DATABASE IF EXISTS " + PostgresSQL.quoteIdentifier(name) + force, in: home) }
            await admin.disconnect()
        }
        do {
            for (index, name) in names.enumerated() {
                _ = try await admin.execute("CREATE DATABASE " + PostgresSQL.quoteIdentifier(name), in: home)
                // Made on a connection of its own to each, as the pools are what's checked.
                let connection = try await admin.openConnection(to: name)
                _ = try await connection.execute("CREATE TABLE marker (n integer); INSERT INTO marker VALUES (\(index))")
                await connection.close()
            }
            let session = try await PGLive.session()
            for index in [0, 1, 0, 1] {
                let row = try await session.query("SELECT n::text, pg_catalog.current_database()::text FROM marker", in: names[index]).rows.first ?? []
                #expect(row.count == 2 && row[0] == String(index), "\(index): \(row)")
                #expect(EquivalentNames.bytes([row.last.flatMap { $0 } ?? ""]) == EquivalentNames.bytes([names[index]]))
            }
            await session.disconnect()
        } catch {
            await dropBoth()
            throw error
        }
        await dropBoth()
    }

    @Test("A wrong database or password reads as a sentence")
    func refusals() async throws {
        await #expect(throws: DatabaseError.configuration(message: "There’s no database no_such_db on 127.0.0.1:\(try port(uri)). Check the database name.")) {
            _ = try await PGLiveServers.connect(uri) { $0.database = "no_such_db" }
        }
        var request = try PGLiveServers.request(uri)
        request.secrets.password = "not-the-password"
        await #expect(throws: DatabaseError.configuration(
            message: "The server refused the password for \(request.profile.username): it’s wrong, or \(request.profile.username) can’t sign in with a password."
        )) {
            _ = try await PGLiveServers.connector.connect(request)
        }
    }

    private func port(_ uri: String) throws -> Int {
        try PostgresConnectionString.parse(uri).profile.hosts.first?.port ?? 5432
    }
}

/// Users that sign in each way the server can ask (`PUGGLEDB_LIVE_PG_SCRAM_URI`, `_MD5_URI`, `_TRUST_URI`).
@Suite("Live: PostgreSQL sign-in", .enabled(if: PGLiveServers.scramURI != nil), .inPGTurns, .timeLimit(.minutes(2)))
struct LivePostgresSignInTests {
    private func signedIn(_ uri: String?) async throws -> String? {
        guard let uri else { return nil }
        let steps = StepLog()
        _ = try await PGLiveServers.connector.test(try PGLiveServers.request(uri)) { steps.append($0) }
        return steps.entries.first { $0.kind == .authenticating && $0.outcome == .succeeded }?.detail
    }

    @Test("SCRAM, MD5 and trust each sign in, and Test Connection says how")
    func methods() async throws {
        let scramUser = try PostgresConnectionString.parse(PGLiveServers.scramURI ?? "").profile.username
        #expect(try await signedIn(PGLiveServers.scramURI) == "Signed in as \(scramUser) with SCRAM-SHA-256.")
        if let md5URI = PGLiveServers.md5URI {
            let user = try PostgresConnectionString.parse(md5URI).profile.username
            #expect(try await signedIn(md5URI) == "Signed in as \(user) with MD5.")
        }
        if let trustURI = PGLiveServers.trustURI {
            let user = try PostgresConnectionString.parse(trustURI).profile.username
            #expect(try await signedIn(trustURI) == "Signed in as \(user): the server asked for no password.")
        }
    }

    @Test("A wrong SCRAM or MD5 password is refused with a sentence")
    func wrongPasswords() async throws {
        for uri in [PGLiveServers.scramURI, PGLiveServers.md5URI].compactMap({ $0 }) {
            var request = try PGLiveServers.request(uri)
            request.secrets.password = "wrong"
            let error = await #expect(throws: DatabaseError.self) { _ = try await PGLiveServers.connector.connect(request) }
            #expect(error?.errorDescription?.hasPrefix("The server refused the password for \(request.profile.username)") == true)
        }
    }
}

/// TLS against a server with `ssl = on` (`PUGGLEDB_LIVE_PG_TLS_URI` and `PUGGLEDB_LIVE_PG_TLS_CA`).
@Suite("Live: PostgreSQL TLS", .enabled(if: PGLiveServers.hasTLS), .inPGTurns, .timeLimit(.minutes(2)))
struct LivePostgresTLSTests {
    private var uri: String { PGLiveServers.tlsURI ?? "" }

    private func test(_ configure: (inout PostgresProfile) -> Void, secrets: ConnectionSecrets? = nil) async throws -> (PostgresTestResult, StepLog) {
        let steps = StepLog()
        let result = try await PGLiveServers.connector.test(try PGLiveServers.request(uri, secrets: secrets, configure)) { steps.append($0) }
        return (result, steps)
    }

    @Test("require encrypts with TLS 1.3 and binds SCRAM to the server's certificate")
    func require() async throws {
        let (result, steps) = try await test { $0.sslMode = .require }
        #expect(result.tlsVersion == "TLS 1.3")
        let user = try PostgresConnectionString.parse(uri).profile.username
        #expect(steps.entries.contains { $0.detail == "Signed in as \(user) with SCRAM-SHA-256 and channel binding." })
        let (bound, _) = try await test { profile in
            profile.sslMode = .require
            profile.extraParameters["channel_binding"] = "require"
        }
        #expect(bound.tlsVersion == "TLS 1.3")
    }

    @Test("verify-ca and verify-full trust the profile's CA; verify-full also checks the name, verify-ca doesn't")
    func verification() async throws {
        let ca = try PGLiveServers.ca(PGLiveServers.tlsCAPath)
        for mode in [PostgresSSLMode.verifyCA, .verifyFull] {
            let (result, _) = try await test { profile in
                profile.sslMode = mode
                profile.tls.caCertificate = ca
            }
            #expect(result.tlsVersion != nil)
        }
        let byAddress = uri.replacingOccurrences(of: "localhost", with: "127.0.0.1")
        let mismatch = await #expect(throws: DatabaseError.self) {
            _ = try await PGLiveServers.connector.connect(try PGLiveServers.request(byAddress) { profile in
                profile.sslMode = .verifyFull
                profile.tls.caCertificate = ca
            })
        }
        #expect(mismatch?.errorDescription == "The server’s certificate isn’t valid for 127.0.0.1. Connect with a host name the certificate lists, or use the SSL mode verify-ca, which doesn’t check the name.")
        let session = try await PGLiveServers.connector.connect(try PGLiveServers.request(byAddress) { profile in
            profile.sslMode = .verifyCA
            profile.tls.caCertificate = ca
        })
        await session.disconnect()
    }

    @Test("Another CA's certificate, or the Mac's trust alone, refuses the server")
    func untrusted() async throws {
        if let wrongPath = PGLiveServers.tlsWrongCAPath {
            let wrong = try PGLiveServers.ca(wrongPath)
            let error = await #expect(throws: DatabaseError.self) {
                _ = try await test { profile in
                    profile.sslMode = .verifyCA
                    profile.tls.caCertificate = wrong
                }
            }
            #expect(error == .configuration(message: "The server’s certificate isn’t trusted: it isn’t signed by the CA certificate in the TLS settings."))
        }
        let error = await #expect(throws: DatabaseError.self) { _ = try await test { $0.sslMode = .verifyFull } }
        #expect(error?.errorDescription?.hasPrefix("The server’s certificate isn’t trusted") == true)
    }

    @Test("disable is refused by hostnossl reject; allow then tries TLS; prefer uses it")
    func modes() async throws {
        let refused = await #expect(throws: DatabaseError.self) { _ = try await test { $0.sslMode = .disable } }
        #expect(refused?.errorDescription?.contains("pg_hba.conf") == true)
        let (allowed, _) = try await test { $0.sslMode = .allow }
        #expect(allowed.tlsVersion == "TLS 1.3")
        let (preferred, _) = try await test { $0.sslMode = .prefer }
        #expect(preferred.tlsVersion == "TLS 1.3")
    }

    @Test("Direct TLS (PostgreSQL 17's sslnegotiation=direct) connects without an SSLRequest")
    func directTLS() async throws {
        let (result, _) = try await test { profile in
            profile.sslMode = .require
            profile.extraParameters["sslnegotiation"] = "direct"
        }
        #expect(result.tlsVersion == "TLS 1.3")
    }

    @Test("A client certificate signs in through hostssl … cert, and its password is checked first",
          .enabled(if: PGLiveServers.tlsClientP12Path != nil && PGLiveServers.tlsClientUser != nil))
    func clientCertificate() async throws {
        let p12 = try Data(contentsOf: URL(fileURLWithPath: PGLiveServers.tlsClientP12Path ?? ""))
        let user = PGLiveServers.tlsClientUser ?? ""
        let ca = try PGLiveServers.ca(PGLiveServers.tlsCAPath)
        let secrets = ConnectionSecrets(clientCertificate: p12, clientCertificatePassword: PGLiveServers.tlsClientP12Password)
        let (_, steps) = try await test({ profile in
            profile.username = user
            profile.auth = .clientCertificate
            profile.sslMode = .verifyFull
            profile.tls.caCertificate = ca
        }, secrets: secrets)
        #expect(steps.entries.contains { $0.detail == "Signed in as \(user) with the client certificate." })
        var wrong = secrets
        wrong.clientCertificatePassword = "wrong"
        await #expect(throws: DatabaseError.configuration(message: "The client certificate couldn’t be opened: its password is wrong.")) {
            _ = try await test({ profile in
                profile.username = user
                profile.auth = .clientCertificate
                profile.sslMode = .require
            }, secrets: wrong)
        }
    }

    @Test("Cancel requests go over TLS too")
    func cancelOverTLS() async throws {
        let session = try await PGLiveServers.connect(uri) { $0.sslMode = .require }
        let connection = try await session.openConnection(to: "postgres")
        let task = Task { try await connection.execute("SELECT pg_sleep(60)") }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(try await connection.query("SELECT 1").rows == [["1"]])
        await connection.close()
        await session.disconnect()
    }
}

/// target_session_attrs with two servers, one read-only (`PUGGLEDB_LIVE_PG_URI` and `PUGGLEDB_LIVE_PG_READONLY_URI`).
@Suite("Live: PostgreSQL target sessions", .enabled(if: PGLive.isAvailable && PGLiveServers.readOnlyURI != nil), .inPGTurns, .timeLimit(.minutes(2)))
struct LivePostgresTargetTests {
    private func chosen(_ target: PostgresTargetSession, readOnlyFirst: Bool = true) async throws -> Int? {
        let (writable, _) = try PostgresConnectionString.parse(PGLive.uri ?? "")
        let (readOnly, _) = try PostgresConnectionString.parse(PGLiveServers.readOnlyURI ?? "")
        let session = try await PGLiveServers.connect(PGLive.uri ?? "") { profile in
            profile.hosts = readOnlyFirst ? readOnly.hosts + writable.hosts : writable.hosts + readOnly.hosts
            profile.targetSession = target
        }
        let port = (session as? PGClientSession)?.host.port
        await session.disconnect()
        return port
    }

    @Test("read-write passes over the read-only server, read-only picks it, and the others follow recovery")
    func targets() async throws {
        let writable = try PostgresConnectionString.parse(PGLive.uri ?? "").profile.hosts.first?.port
        let readOnly = try PostgresConnectionString.parse(PGLiveServers.readOnlyURI ?? "").profile.hosts.first?.port
        #expect(try await chosen(.readWrite) == writable)
        #expect(try await chosen(.readOnly, readOnlyFirst: false) == readOnly)
        #expect(try await chosen(.any) == readOnly)
        #expect(try await chosen(.primary) == readOnly)
        #expect(try await chosen(.preferStandby) == readOnly)
        let error = await #expect(throws: DatabaseError.self) { _ = try await chosen(.standby) }
        #expect(error?.errorDescription?.hasPrefix("No server is a standby. ") == true)
    }
}
