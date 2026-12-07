import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// The Redshift client against the run's local Redshift stand-in (`rs-run.sh`): MD5 and SHA-256 digest sign-ins over TLS
/// checked against the endpoint's name, on the cluster and the Serverless workgroup, and Redshift's release from
/// version(); refusals in Redshift's words; Redshift's types, parameters, counts and errors, with the line and column an
/// error points at; cancelling, time limits, and the profile's statement timeout and query group; read-only sessions;
/// reconnecting after the server ends a session; endpoints looked up in the fake AWS endpoint, a paused cluster said in
/// AWS's words; and IAM's temporary credentials from it.
///
/// Run with `../../../rs-run.sh -- ../../../slot.sh swift test -j 4 --skip-build --scratch-path ../../../.build-<worktree> --filter RedshiftClientLiveTests`.
@Suite("Live: Amazon Redshift client", .enabled(if: RedshiftLive.isAvailable), .serialized, .timeLimit(.minutes(3)))
struct RedshiftClientLiveTests {
    typealias Steps = RedshiftClientTests.Steps

    /// The cluster's endpoint name, the workgroup's, and the paused cluster's.
    static var cluster: String { RedshiftLive.parts()?.host ?? "" }
    static var workgroup: String { RedshiftLive.parts(of: RedshiftLive.serverlessURL)?.host ?? "" }
    static var paused: String { RedshiftLive.standIn?.endpoints.first { $0.status == "paused" }?.host ?? "" }
    static var region: String { RedshiftLive.standIn?.region ?? "us-east-1" }

    /// A connector that reads no AWS keys from the environment: the only keys are the fake endpoint's, from the run.
    static var connector: RedshiftConnector {
        var connector = RedshiftConnector(appVersion: "test")
        connector.environment = { [:] }
        return connector
    }

    /// A profile for one of the run's endpoints by its name (the cluster's unless told otherwise), signing in as `user`
    /// over TLS that checks the name against the run's certificate authority.
    static func profile(_ host: String = cluster, user: String = "puggle", _ configure: (inout RedshiftProfile) -> Void = { _ in }) throws
        -> RedshiftProfile {
        let ca = try #require(RedshiftLive.caPEM, "The run has no certificate authority.")
        var profile = RedshiftProfile(name: "Live", deployment: host == workgroup ? .serverless : .provisioned, host: host,
                                      database: RedshiftLive.standIn?.database ?? "dev", user: user, sslMode: .verifyFull,
                                      tls: TLSSettings(caCertificate: CACertificate(fileName: "redshift-standin-ca.pem", pem: ca)))
        configure(&profile)
        return profile
    }

    /// The seeded user's password.
    static func secrets(_ user: String = "puggle") -> ConnectionSecrets {
        ConnectionSecrets(password: RedshiftLive.password(of: user) ?? "")
    }

    /// A profile without a host whose endpoint comes from the fake AWS endpoint, signed with the run's test keys.
    static func lookedUp(_ configure: (inout RedshiftProfile) -> Void) throws -> (profile: RedshiftProfile, secrets: ConnectionSecrets) {
        let keys = try #require(RedshiftLive.credentials, "The run has no test keys.")
        let profile = try Self.profile("") { profile in
            profile.region = Self.region
            profile.aws = RedshiftAWSSettings(credentials: .accessKey(accessKeyID: keys.accessKeyID))
            configure(&profile)
        }
        return (profile, ConnectionSecrets(password: RedshiftLive.password(of: "puggle"), awsSecretAccessKey: keys.secretAccessKey))
    }

    /// A session for `body`, signed out afterwards whatever happens.
    static func withSession<T: Sendable>(_ profile: RedshiftProfile, secrets: ConnectionSecrets = secrets(), _ body: (RedshiftClientSession) async throws -> T)
        async throws -> T {
        let opened = try await connector.open(profile, secrets: secrets)
        guard let session = opened as? RedshiftClientSession else {
            await opened.disconnect()
            throw DatabaseError.configuration(message: "The connector didn’t open a client session.")
        }
        do {
            let value = try await body(session)
            await session.disconnect()
            return value
        } catch {
            await session.disconnect()
            throw error
        }
    }

    /// The sentence opening a session fails with.
    static func failure(_ profile: RedshiftProfile, secrets: ConnectionSecrets = secrets()) async -> String {
        do {
            let session = try await connector.open(profile, secrets: secrets)
            await session.disconnect()
            return "connected"
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
    }

    /// The first value `sql` gives on the PostgreSQL server under the stand-in, run there by the stand-in's own
    /// superuser: what a test checks beside the endpoints, such as whether a session's statement is running yet.
    static func serverValue(_ sql: String) async throws -> String? {
        let url = try #require(RedshiftLive.backendURL)
        let backend = RedshiftStandInBackend(server: try #require(RedshiftStandInConfiguration.Backend(url: url)))
        do {
            let value = try await backend.withLink(to: "dev") { link in try await link.value(sql) }
            await backend.close()
            return value
        } catch {
            await backend.close()
            throw error
        }
    }

    /// Waits until `condition` holds, for at most `limit`; records an issue when it never does.
    static func until(_ what: String, within limit: Duration = .seconds(15), _ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + limit
        while try await !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting until \(what).")
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// A statement that runs for minutes in Redshift's own SQL, for a cancel or a time limit to stop. Redshift has no
    /// PG_SLEEP, so it counts the catalog's columns joined with themselves three times. `label` names the count, so a
    /// test can find the statement in the stand-in's query log.
    static func slowSQL(_ label: String) -> String {
        "SELECT count(*) AS \(label) FROM pg_catalog.pg_attribute a CROSS JOIN pg_catalog.pg_attribute b CROSS JOIN pg_catalog.pg_attribute c"
    }

    /// The query ID that the stand-in's query log gave the last statement whose text holds `label`: the ID Redshift's
    /// cancel sentences name it by.
    static func queryID(of label: String) async throws -> String {
        let logged: ([String: String]) -> Bool = { $0["text"]?.contains(label) == true && $0["query"] != nil }
        #expect(await RedshiftLive.waitForEvent(named: "statement", where: logged), "The stand-in logged no statement with \(label).")
        return try #require(RedshiftLive.events(named: "statement").last(where: logged)?["query"])
    }

    /// Waits until the server runs `processID`'s statement.
    static func untilRunning(_ processID: Int32) async throws {
        try await until("the statement runs") {
            try await serverValue("SELECT count(*) FROM pg_catalog.pg_stat_activity WHERE pid = \(processID) AND state = 'active'") == "1"
        }
    }

    /// The error `task` ends with, waited for at most `limit`: nil when it ends without one, and an issue as well when
    /// it's still going by then (signing the session out ends it).
    static func endingError<T: Sendable>(of task: Task<T, any Error>, within limit: Duration = .seconds(20)) async throws -> (any Error)? {
        let ended = LockedValue<Result<T, any Error>?>(nil)
        let watcher = Task {
            let result = await task.result
            ended.withLock { $0 = result }
        }
        try await until("the statement ends", within: limit) { ended.value != nil }
        watcher.cancel()
        guard case .failure(let error) = ended.value else { return nil }
        return error
    }

    /// The process of a pooled connection the session lends for `database`.
    static func pooledProcess(of session: RedshiftClientSession, in database: String = "dev") async throws -> Int32 {
        try await session.withConnection(to: database) { ($0 as? any RedshiftConnection)?.processID ?? 0 }
    }

    // MARK: Signing in

    @Test("puggle signs in to the cluster with an MD5-hashed password and puggle_sha with a SHA-256 password digest, over TLS checked against the endpoint's name; Test Connection reports each step, Redshift's release from version() and dev")
    func signIns() async throws {
        let build = try #require(RedshiftLive.standIn?.build, "The run names no release.")
        try await RedshiftLive.withOverrides {
            let steps = Steps()
            let result = try await Self.connector.test(try Self.profile(), secrets: Self.secrets()) { steps.record($0) }
            #expect(result.tlsVersion != nil && result.databases.contains("dev"))
            #expect(result.serverDescription == "Amazon Redshift \(build)")
            #expect(steps[.serverVersion]?.detail == "Amazon Redshift \(build).")
            #expect(steps[.connecting]?.detail.hasPrefix("Connected to \(Self.cluster):5439 with TLS") == true)
            #expect(steps[.authenticating]?.detail == "Signed in as puggle with an MD5-hashed password.")
            #expect(await RedshiftLive.waitForEvent(named: "signIn") { $0["user"] == "puggle" && $0["method"] == "md5" && $0["outcome"] == "ok" })

            let digest = Steps()
            _ = try await Self.connector.test(try Self.profile(user: "puggle_sha"), secrets: Self.secrets("puggle_sha")) { digest.record($0) }
            #expect(digest[.authenticating]?.detail == "Signed in as puggle_sha with a SHA-256 password digest.")
            #expect(await RedshiftLive.waitForEvent(named: "signIn") { $0["user"] == "puggle_sha" && $0["method"] == "sha256" && $0["outcome"] == "ok" })
        }
    }

    @Test("puggle signs in to the Serverless workgroup by its endpoint's name, and the session is puggle's in dev on Redshift's release from version(), where a query that names no database runs too")
    func workgroup() async throws {
        let build = try #require(RedshiftLive.standIn?.build, "The run names no release.")
        try await RedshiftLive.withOverrides {
            try await Self.withSession(try Self.profile(Self.workgroup)) { session in
                #expect(session.serverVersion == build)
                #expect(session.serverDescription == "Amazon Redshift Serverless \(build)")
                #expect(session.tlsVersion != nil)
                let rows = try await session.query("SELECT current_user, current_database()", in: "dev").rows
                #expect(rows == [["puggle", "dev"]])
                let unnamed = try await session.query("SELECT current_database()", in: "").rows
                #expect(unnamed == [["dev"]])
                #expect(Array(session.pools.keys) == [ScalarName("dev")])
            }
        }
    }

    @Test("A wrong password, a missing database and a paused cluster's endpoint are refused in Redshift's words")
    func refusals() async throws {
        try await RedshiftLive.withOverrides {
            #expect(await Self.failure(try Self.profile(), secrets: ConnectionSecrets(password: "Not-The-Password-1"))
                == "Amazon Redshift refused the password for puggle: it’s wrong, or puggle can’t sign in with a password.")
            #expect(await RedshiftLive.waitForEvent(named: "signIn") { $0["user"] == "puggle" && $0["outcome"] == "wrong password" })
            #expect(await Self.failure(try Self.profile { $0.database = "puggledb_none" })
                == "There’s no database puggledb_none on \(Self.cluster):5439. Check the database name.")
            try #require(!Self.paused.isEmpty, "The run has no paused cluster.")
            let paused = await Self.failure(try Self.profile(Self.paused))
            #expect(paused.hasSuffix(" A paused cluster takes no connections until it’s resumed, and one that takes connections only from its VPC needs an SSH tunnel or a VPN."), "\(paused)")
        }
    }

    // MARK: Running

    @Test("Redshift's common types come back named as Redshift names them and show as it writes them: lengths and precision, both kinds of interval, TIMETZ, and floating point with the fewest digits")
    func values() async throws {
        try await RedshiftLive.withOverrides {
            try await Self.withSession(try Self.profile()) { session in
                let result = try await session.query("""
                    SELECT 1::smallint AS s, 9007199254740993::bigint AS b, 1.5::numeric(10,2) AS n, 0.1::real AS r, 0.1::double precision AS d, \
                    'abc'::varchar(10) AS v, 'x'::char(3) AS c, true AS t, '2026-12-07'::date AS day, '01:02:03+05'::timetz AS tz, \
                    INTERVAL '1 year 2 months' YEAR TO MONTH AS ym, INTERVAL '3 days 04:05:06' DAY TO SECOND AS ds
                    """, in: "dev")
                #expect(result.columns.map(\.type.name) == [
                    "smallint", "bigint", "numeric(10,2)", "real", "double precision", "character varying(10)", "character(3)", "boolean", "date",
                    "time with time zone", "interval year to month", "interval day to second",
                ])
                let values = RedshiftValueSemantics()
                let row = try #require(result.rows.first)
                let shown = zip(row, result.columns).map { value, column in value.map { values.display($0, type: column.type, limit: 100) } }
                #expect(Array(shown[0...4]) == ["1", "9007199254740993", "1.50", "0.1", "0.1"])
                #expect(shown[5] == "abc" && shown[7] == "true" && shown[8] == "2026-12-07" && shown[9] == "01:02:03+05")
                #expect(shown[10] == "1 year 2 mons" && shown[11] == "3 days 04:05:06")
            }
        }
    }

    @Test("Parameters go through the extended protocol, NULL included; a script's statements report their counts and tags in order; an error comes in Redshift's words with where it points, and the session goes on")
    func statements() async throws {
        try await RedshiftLive.withOverrides {
            try await Self.withSession(try Self.profile()) { session in
                let bound = try await session.query("SELECT $1::integer + 1 AS n, $2::varchar IS NULL AS missing",
                                                    parameters: [RelationalParameter(value: "41"), RelationalParameter(value: nil)], in: "dev")
                #expect(bound.rows == [["42", "t"]])
                let connection = try await session.openRedshiftConnection(to: "dev")
                var events: [RelationalEvent] = []
                let table = "puggledb_t_live_\(UInt32.random(in: 1...UInt32.max))"
                for try await event in connection.run("""
                    CREATE TEMP TABLE \(table) (a integer); INSERT INTO \(table) VALUES (1), (2); SELECT a FROM \(table) ORDER BY a; DROP TABLE \(table)
                    """) {
                    events.append(event)
                }
                #expect(events.first == .rowsAffected(0, summary: "CREATE TABLE"))
                #expect(events.contains(.rowsAffected(2, summary: "2 rows inserted")))
                #expect(events.flatMap { event -> [RelationalRow] in if case .rows(let batch) = event { batch.rows } else { [] } } == [["1"], ["2"]])
                #expect(events.contains(.resultEnded(rowCount: 2, summary: "2 rows")))
                #expect(events.last == .rowsAffected(0, summary: "DROP TABLE"))
                do {
                    _ = try await connection.execute("SELECT boom")
                    Issue.record("SELECT boom ran.")
                } catch let error as RelationalStatementError {
                    #expect(error.serverMessage.code == "42703" && error.serverMessage.message == "column \"boom\" does not exist")
                    #expect(error.serverMessage.position == 8)
                }
                #expect(try await connection.query("SELECT 1").rows == [["1"]])
                await connection.close()
            }
        }
    }

    @Test("An error in a request of several lines and statements points at the line and column of the name it's about, counting characters as the text shows them")
    func errorPlace() async throws {
        // The error is on line 3, after a statement that ran: "🐶" is two UTF-16 units and "é" two bytes, one character each.
        let sql = "SELECT 1 AS one;\nSELECT '🐶' AS pet,\n       'café' AS place, boom AS three,\n       4 AS four"
        let position = sql.components(separatedBy: "boom")[0].unicodeScalars.count + 1
        try await RedshiftLive.withOverrides {
            try await Self.withSession(try Self.profile()) { session in
                let connection = try await session.openRedshiftConnection(to: "dev")
                var rows: [RelationalRow] = []
                var errors: [RelationalMessage] = []
                for try await event in connection.run(sql) {
                    switch event {
                    case .rows(let batch): rows += batch.rows
                    case .message(let message) where message.isError: errors.append(message)
                    default: break
                    }
                }
                #expect(rows == [["1"]])
                let error = try #require(errors.first, "The request didn't fail.")
                #expect(errors.count == 1 && error.code == "42703", "\(errors)")
                #expect(error.position == position)
                #expect(error.line == 3 && error.column == 25, "line \(error.line ?? 0), column \(error.column ?? 0)")
                do {
                    _ = try await connection.execute(sql)
                    Issue.record("The request ran.")
                } catch let failure as RelationalStatementError {
                    #expect(failure.serverMessage == error)
                }
                await connection.close()
            }
        }
    }

    @Test("cancel() stops a statement the server is running and the connection goes on; a run's time limit stops one and says so, with Redshift's sentence as its detail",
          .enabled(if: RedshiftLive.hasBackend))
    func cancelAndTimeLimit() async throws {
        try await RedshiftLive.withOverrides {
            try await Self.withSession(try Self.profile()) { session in
                let connection = try await session.openRedshiftConnection(to: "dev")
                let started = ContinuousClock.now
                let run = Task { try await connection.execute(Self.slowSQL("cancelled")) }
                try await Self.untilRunning(connection.processID)
                await connection.cancel()
                let ending = try await Self.endingError(of: run)
                #expect(ending is CancellationError, "\(String(describing: ending))")
                #expect(started.duration(to: .now) < .seconds(20))
                #expect(try await connection.query("SELECT 1").rows == [["1"]])

                do {
                    for try await _ in connection.run(Self.slowSQL("time_limited"), parameters: [], options: RelationalExecuteOptions(timeout: .seconds(1))) {}
                    Issue.record("The statement ran to its end.")
                } catch let error as RelationalStatementError {
                    #expect(error.isTimeout)
                    #expect(error.serverMessage.message == "The statement ran longer than its time limit of 1 second, so it was stopped.")
                    let id = try await Self.queryID(of: "time_limited")
                    #expect(error.serverMessage.detail == "Query (\(id)) cancelled on user's request")
                }
                #expect(try await connection.query("SELECT 2").rows == [["2"]])
                await connection.close()
            }
        }
    }

    @Test("Each connection sets the profile's statement timeout once it signs in, so the server stops a statement that runs longer, in Redshift's words")
    func statementTimeout() async throws {
        try await RedshiftLive.withOverrides {
            try await Self.withSession(try Self.profile { $0.statementTimeoutSeconds = 1 }) { session in
                do {
                    _ = try await session.execute(Self.slowSQL("timed_out"), in: "dev")
                    Issue.record("The statement ran to its end.")
                } catch let error as RelationalStatementError {
                    #expect(error.serverMessage.code == "57014" && !error.isTimeout)
                    let id = try await Self.queryID(of: "timed_out")
                    #expect(error.serverMessage.message == "Query (\(id)) canceled on user's request")
                }
                #expect(try await session.query("SELECT 1", in: "dev").rows == [["1"]])
            }
        }
    }

    @Test("Each connection sets the profile's query group once it signs in, quote and all: a pooled one, one of its own and the one the pool opens after the server ended a session; SHOW query_group reads it back",
          .enabled(if: RedshiftLive.hasBackend))
    func queryGroup() async throws {
        let group = "puggledb's live group"
        try await RedshiftLive.withOverrides {
            try await Self.withSession(try Self.profile { $0.queryGroup = group }) { session in
                #expect(try await session.query("SHOW query_group", in: "dev").rows == [[group]])
                let own = try await session.openRedshiftConnection(to: "dev")
                #expect(try await own.query("SHOW query_group").rows == [[group]])

                let pooled = try await Self.pooledProcess(of: session)
                _ = try await own.execute("SELECT pg_terminate_backend(\(pooled))")
                try await Self.until("the pooled session ends") {
                    try await Self.serverValue("SELECT count(*) FROM pg_catalog.pg_stat_activity WHERE pid = \(pooled)") == "0"
                }
                // The pool lends the ended connection until it hears the close; then it opens a new one.
                try await Self.until("the pool opens a new connection") {
                    let process = try? await Self.pooledProcess(of: session)
                    return process != nil && process != pooled
                }
                let again = try await session.withConnection(to: "dev") { connection in
                    ((connection as? any RedshiftConnection)?.processID ?? 0, try await connection.query("SHOW query_group").rows)
                }
                #expect(again.0 != pooled && again.1 == [[group]], "\(again)")
                await own.close()
            }
        }
    }

    @Test("A read-only session refuses a write before it's sent, and reads go on")
    func readOnly() async throws {
        try await RedshiftLive.withOverrides {
            let table = "puggledb_t_ro_\(UInt32.random(in: 1...UInt32.max))"
            try await Self.withSession(try Self.profile { $0.isReadOnly = true }) { session in
                #expect(session.isReadOnly)
                await #expect(throws: DatabaseError.self) { _ = try await session.execute("CREATE TABLE public.\(table) (a integer)", in: "dev") }
                let rows = try await session.query("SELECT count(*) FROM pg_catalog.pg_class WHERE relname = '\(table)'", in: "dev").rows
                #expect(rows == [["0"]])
            }
        }
    }

    @Test("A connection whose session the server ends fails with the server's reason, and the pool replaces a pooled one that ended: the session reconnects by itself",
          .enabled(if: RedshiftLive.hasBackend))
    func reconnects() async throws {
        try await RedshiftLive.withOverrides {
            try await Self.withSession(try Self.profile()) { session in
                let connection = try await session.openRedshiftConnection(to: "dev")
                let ending = try await session.openRedshiftConnection(to: "dev")
                _ = try await ending.execute("SELECT pg_terminate_backend(\(connection.processID))")
                try await Self.until("the session ends") {
                    try await Self.serverValue("SELECT count(*) FROM pg_catalog.pg_stat_activity WHERE pid = \(connection.processID)") == "0"
                }
                await #expect(throws: DatabaseError.self) { _ = try await connection.execute("SELECT 1") }
                await connection.close()

                let pooled = try await Self.pooledProcess(of: session)
                _ = try await ending.execute("SELECT pg_terminate_backend(\(pooled))")
                try await Self.until("the pooled session ends") {
                    try await Self.serverValue("SELECT count(*) FROM pg_catalog.pg_stat_activity WHERE pid = \(pooled)") == "0"
                }
                try await Task.sleep(for: .milliseconds(300))
                let fresh = try await session.query("SELECT pg_backend_pid()", in: "dev")
                #expect(fresh.rows.count == 1 && fresh.rows.first?.first != String(pooled))
                await ending.close()
            }
        }
    }

    // MARK: AWS

    @Test("Without a host, the endpoint comes from the fake AWS endpoint, the cluster's by its identifier and the workgroup's by its name, each reached over TLS for the name AWS gave; a paused cluster is said in AWS's words before anything is sent to it",
          .enabled(if: RedshiftLive.awsURL != nil && RedshiftLive.credentials != nil))
    func endpointLookup() async throws {
        try await RedshiftLive.withOverrides {
            let (cluster, secrets) = try Self.lookedUp { $0.clusterIdentifier = "puggledb-test" }
            let steps = Steps()
            let result = try await Self.connector.test(cluster, secrets: secrets) { steps.record($0) }
            #expect(steps[.resolving]?.detail == "AWS gave the endpoint \(Self.cluster):5439.")
            #expect(result.tlsVersion != nil)
            #expect(await RedshiftLive.waitForEvent(named: "awsRequest") { $0["action"] == "DescribeClusters" && $0["status"] == "200" })

            let (workgroup, _) = try Self.lookedUp { profile in
                profile.deployment = .serverless
                profile.workgroupName = "puggledb-wg"
            }
            let serverless = Steps()
            _ = try await Self.connector.test(workgroup, secrets: secrets) { serverless.record($0) }
            #expect(serverless[.resolving]?.detail == "AWS gave the endpoint \(Self.workgroup):5439.")

            let refusedBefore = RedshiftLive.events(named: "refused").count
            let (paused, _) = try Self.lookedUp { $0.clusterIdentifier = "puggledb-paused" }
            let sentence = await Self.failure(paused, secrets: secrets)
            #expect(sentence.contains("“puggledb-paused” is paused"), "\(sentence)")
            #expect(RedshiftLive.events(named: "refused").count == refusedBefore)
        }
    }

    @Test("IAM's temporary credentials from the fake AWS endpoint sign in: a database user's from GetClusterCredentials on the cluster, the IAM identity's from GetCredentials on the workgroup",
          .enabled(if: RedshiftLive.awsURL != nil && RedshiftLive.credentials != nil))
    func iamCredentials() async throws {
        let keys = try #require(RedshiftLive.credentials)
        try await RedshiftLive.withOverrides {
            let secrets = ConnectionSecrets(awsSecretAccessKey: keys.secretAccessKey)
            let cluster = try Self.profile(user: "puggle_iam") { profile in
                profile.authentication = .iam(RedshiftIAMSettings())
                profile.aws = RedshiftAWSSettings(credentials: .accessKey(accessKeyID: keys.accessKeyID))
            }
            let steps = Steps()
            _ = try await Self.connector.test(cluster, secrets: secrets) { steps.record($0) }
            #expect(steps[.iamToken]?.detail.hasPrefix("Got temporary credentials for IAM:puggle_iam") == true)
            #expect(steps[.authenticating]?.detail == "Signed in as IAM:puggle_iam with an MD5-hashed password.")
            try await Self.withSession(cluster, secrets: secrets) { session in
                let rows = try await session.query("SELECT current_user", in: "dev").rows
                #expect(rows == [["puggle_iam"]])
            }
            #expect(await RedshiftLive.waitForEvent(named: "awsRequest") { $0["action"] == "GetClusterCredentials" && $0["status"] == "200" })

            let workgroup = try Self.profile(Self.workgroup, user: "") { profile in
                profile.authentication = .iam(RedshiftIAMSettings(usesIAMIdentity: true))
                profile.aws = RedshiftAWSSettings(credentials: .accessKey(accessKeyID: keys.accessKeyID))
            }
            try await Self.withSession(workgroup, secrets: secrets) { session in
                let user = try await session.query("SELECT current_user", in: "dev").rows.first?.first ?? nil
                #expect(user?.isEmpty == false)
            }
            #expect(await RedshiftLive.waitForEvent(named: "awsRequest") { $0["action"] == "GetCredentials" && $0["status"] == "200" })
        }
    }
}
