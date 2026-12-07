import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// The stand-in's fronts over a real PostgreSQL server, driven by the tests' own client: TLS from the run's CA,
/// Redshift's sign-ins and greeting, the extended RowDescription from the server's catalogs, the extended protocol,
/// cancel requests and paused clusters. The run's stand-in (`redshift-standin`, started by `rs-run.sh`) serves most of
/// them; the last ones start a stand-in of their own over the same server to issue credentials and tokens.
@Suite("Live: Redshift stand-in front", .enabled(if: RedshiftLive.isAvailable), .timeLimit(.minutes(3)))
struct RedshiftStandInFrontLiveTests {
    typealias Client = RedshiftStandInTestClient

    static var cluster: String { RedshiftLive.parts()?.host ?? "" }
    static var workgroup: String { RedshiftLive.parts(of: RedshiftLive.serverlessURL)?.host ?? "" }
    static var paused: String { cluster.replacingOccurrences(of: "puggledb-test.", with: "puggledb-paused.") }

    /// A connection to an endpoint's front, its TLS checked against the run's CA for `serverName` (the endpoint's own
    /// name unless another is given).
    static func client(_ endpoint: String = cluster, serverName: String? = nil, tls: Bool = true) async throws -> Client {
        let address = try #require(RedshiftLive.address(of: endpoint), "The run has no front for \(endpoint).")
        guard tls else { return try await Client.connect(port: address.port) }
        let anchors = RedshiftStandInTestCertificates(pem: try #require(RedshiftLive.caPEM))
        return try await Client.connect(port: address.port, tls: .init(anchors: anchors, serverName: serverName ?? endpoint))
    }

    /// A client signed in to an endpoint over TLS (as puggle unless told otherwise), to dev or `database`.
    static func signedIn(_ endpoint: String = cluster, user: String = "puggle", password: String? = nil, protocolLevel: Int? = nil,
                         database: String = "dev") async throws -> (client: Client, greeting: Client.Greeting) {
        let client = try await Self.client(endpoint)
        let outcome = try await client.signIn(.init(user: user, password: password ?? RedshiftLive.password(of: user), database: database),
                                              protocolLevel: protocolLevel)
        guard let greeting = outcome.greeting else {
            client.close()
            Issue.record("\(user) was refused: \(outcome.refusal?.value("M") ?? "")")
            throw RedshiftStandInWireError("refused")
        }
        return (client, greeting)
    }

    /// The first row's values of a simple query.
    static func row(_ client: Client, _ sql: String) async throws -> [String?] {
        let messages = try await client.query(sql)
        if let error = messages.first(where: { $0.kind == "E" })?.notice { Issue.record("\(sql): \(error.value("M") ?? "")") }
        return messages.first { $0.kind == "D" }?.values ?? []
    }

    /// Every row's values of a simple query.
    static func rows(_ client: Client, _ sql: String) async throws -> [[String?]] {
        let messages = try await client.query(sql)
        if let error = messages.first(where: { $0.kind == "E" })?.notice { Issue.record("\(sql): \(error.value("M") ?? "")") }
        return messages.compactMap(\.values)
    }

    /// Runs `body` with a database of the test's own on the run's server, `puggledb_t_<stem>_<random>`, made from template1
    /// as dev was: with the stand-in's SQL, owned by the server's superuser, and everyone may create in its public schema.
    /// A test whose counts move with what other sessions in its database can still see (the rows a VACUUM reclaims) or
    /// that reaches every table of its user (a whole database's VACUUM) has it to itself there, while other suites work in
    /// dev. The database is dropped afterwards, however `body` ends, with the sessions still on it.
    static func withDatabase<Value>(_ stem: String, _ body: (String) async throws -> Value) async throws -> Value {
        let database = "puggledb_t_\(stem)_" + String(UInt32.random(in: 0 ... .max), radix: 36)
        try await RedshiftStandInFrontRewriteLiveTests.betweenSetUps("CREATE DATABASE \(database)")
        do {
            let value = try await body(database)
            try await RedshiftStandInFrontRewriteLiveTests.betweenSetUps("DROP DATABASE IF EXISTS \(database) WITH (FORCE)")
            return value
        } catch {
            try? await RedshiftStandInFrontRewriteLiveTests.betweenSetUps("DROP DATABASE IF EXISTS \(database) WITH (FORCE)")
            throw error
        }
    }

    /// Runs SQL on the server under the stand-in as its superuser, outside the fronts.
    static func onServer(_ sql: String, database: String = "dev") async throws {
        let url = try #require(RedshiftLive.backendURL)
        let backend = RedshiftStandInBackend(server: try #require(RedshiftStandInConfiguration.Backend(url: url)))
        do {
            try await backend.withLink(to: database) { link in
                _ = try await link.run(sql)
            }
        } catch {
            await backend.close()
            throw error
        }
        await backend.close()
    }

    @Test("puggle signs in to the cluster over TLS for its name with MD5 and gets Redshift's greeting; the session is puggle's on the server, its process ID is the server session's own, and its statements are events with that session, the user and the database")
    func md5OverTLS() async throws {
        let (client, greeting) = try await Self.signedIn()
        defer { client.close() }
        #expect(client.usesTLS)
        #expect(greeting.requests == [5, 0])
        #expect(greeting.parameter("server_version") == "8.0.2" && greeting.parameter("client_encoding") == "UNICODE")
        #expect(greeting.parameter("is_superuser") == "off" && greeting.parameter("session_authorization") == "puggle")
        #expect(try await Self.row(client, "SELECT current_user, current_database(), pg_backend_pid()") == ["puggle", "dev", String(greeting.processID)])
        #expect(await RedshiftLive.waitForEvent(named: "signIn") { $0["user"] == "puggle" && $0["method"] == "md5" && $0["outcome"] == "ok" })
        #expect(await RedshiftLive.waitForEvent(named: "statement") { event in
            event["text"] == "SELECT current_user, current_database(), pg_backend_pid()" && event["session"] == String(greeting.processID)
                && event["user"] == "puggle" && event["database"] == "dev" && event["query"] != nil && event["action"] == "forward"
        })
    }

    @Test("puggle_sha signs in with code 13, puggle_admin as a superuser, and puggle on the workgroup too; a wrong password is refused")
    func otherSignIns() async throws {
        let (sha, shaGreeting) = try await Self.signedIn(user: "puggle_sha")
        sha.close()
        #expect(shaGreeting.requests == [13, 0])
        let (admin, adminGreeting) = try await Self.signedIn(user: "puggle_admin")
        admin.close()
        #expect(adminGreeting.parameter("is_superuser") == "on")
        let (workgroup, workgroupGreeting) = try await Self.signedIn(Self.workgroup)
        #expect(try await Self.row(workgroup, "SELECT current_user") == ["puggle"])
        workgroup.close()
        #expect(workgroupGreeting.requests == [5, 0])

        let wrong = try await Self.client()
        defer { wrong.close() }
        let refused = try await wrong.signIn(.init(user: "puggle", password: "Not-The-Password-1"))
        #expect(refused.refusal?.value("C") == "28000" && refused.refusal?.value("M") == "password authentication failed for user \"puggle\"")
    }

    @Test("The summary carries the run's CA, the fronts' certificate doesn't pass for another name, and a cluster that requires TLS refuses a plain connection's sign-in")
    func tlsChecks() async throws {
        // The app's launch option carries the CA in the summary: it's the certificate in the run's CA file.
        let summary = try #require(RedshiftLive.standIn)
        let file = try #require(RedshiftLive.caPEM)
        #expect(!summary.caPEM.isEmpty)
        #expect(summary.caPEM.filter { !$0.isWhitespace } == file.filter { !$0.isWhitespace })

        await #expect(throws: (any Error).self) {
            let client = try await Self.client(serverName: "puggledb-test.elsewhere.example.com")
            client.close()
        }
        let plain = try await Self.client(tls: false)
        defer { plain.close() }
        let refused = try await plain.signIn(.init(user: "puggle", password: RedshiftLive.password(of: "puggle")))
        #expect(refused.refusal?.value("C") == "28000")
        #expect(refused.refusal?.value("M")?.hasSuffix("SSL off") == true)
    }

    @Test("At protocol level 3 a table's columns carry their schema, table, column and database names, and NOT NULL, IDENTITY and case-sensitive flags from the server's catalogs; intervals get Redshift's OIDs")
    func extendedRowDescription() async throws {
        let table = "puggledb_t_front_\(UInt32.random(in: 1...UInt32.max))"
        try await Self.onServer("""
            CREATE TABLE public.\(table) (id integer GENERATED BY DEFAULT AS IDENTITY, name varchar(20) NOT NULL, note text);
            INSERT INTO public.\(table) (name, note) VALUES ('a', NULL);
            GRANT SELECT ON public.\(table) TO puggle
            """)
        do {
            let (client, greeting) = try await Self.signedIn(protocolLevel: 3)
            defer { client.close() }
            #expect(greeting.parameter("server_protocol_version") == "3")
            let messages = try await client.query("SELECT id, name, note, 1 AS one FROM public.\(table)")
            let columns = try RedshiftStandInTestColumn.read(try #require(messages.first { $0.kind == "T" }), level: 3)
            #expect(columns.map(\.schemaName) == ["public", "public", "public", ""])
            #expect(columns.map(\.tableName) == [table, table, table, ""])
            #expect(columns.map(\.columnName) == ["id", "name", "note", ""])
            #expect(columns.map(\.catalogName) == ["dev", "dev", "dev", ""])
            #expect(columns.map(\.flags) == [0x1011, 0x1003, 0x1002, 0x1000])
            #expect(messages.first { $0.kind == "C" }?.tag == "SELECT")

            let intervals = try await client.query("SELECT '1 year 2 months'::interval YEAR TO MONTH AS ym, '3 days'::interval DAY TO SECOND AS ds, '1 hour'::interval AS plain")
            let types = try RedshiftStandInTestColumn.read(try #require(intervals.first { $0.kind == "T" }), level: 3)
            #expect(types.map(\.typeOID) == [1188, 1190, 1186])
        } catch {
            try? await Self.onServer("DROP TABLE public.\(table)")
            throw error
        }
        try await Self.onServer("DROP TABLE public.\(table)")
    }

    @Test("The extended protocol runs on the server through the front: parameters bound, rows reshaped, an error skipping to Sync, and each Execute a statement event with its statement's text")
    func extendedProtocol() async throws {
        let (client, greeting) = try await Self.signedIn(protocolLevel: 1)
        defer { client.close() }
        var bind = RedshiftStandInWireWriter()
        bind.string("")
        bind.string("s1")
        bind.int16(0)
        bind.int16(1)
        bind.int32(4)
        bind.raw(Array("41.5".utf8))
        bind.int16(0)
        try await client.send(RedshiftStandInWire.parse(name: "s1", sql: "SELECT $1::numeric * 2 AS doubled, count(*) AS n FROM generate_series(1, 3)", parameterTypes: [0]),
                              bind.message("B"), RedshiftStandInWire.describe("P", name: ""), RedshiftStandInWire.execute(portal: ""), RedshiftStandInWire.sync)
        let messages = try await client.readUntilReady()
        try #require(messages.map(\.kind) == ["1", "2", "T", "D", "C", "Z"])
        #expect(messages[3].values == ["83.0", "3"])
        #expect(messages[4].tag == "SELECT")

        // The division fails as the first row is made, after Bind and Describe.
        try await client.send(RedshiftStandInWire.parse(name: "", sql: "SELECT 1 / (x - 1) AS ratio FROM generate_series(1, 2) AS x", parameterTypes: []),
                              RedshiftStandInWire.bind(portal: "", statement: ""),
                              RedshiftStandInWire.describe("P", name: ""), RedshiftStandInWire.execute(portal: ""), RedshiftStandInWire.sync)
        let failed = try await client.readUntilReady()
        try #require(failed.map(\.kind) == ["1", "2", "T", "E", "Z"])
        #expect(failed[3].notice?.value("C") == "22012")
        #expect(try await Self.row(client, "SELECT 'still in step'") == ["still in step"])
        let session = String(greeting.processID)
        #expect(await RedshiftLive.waitForEvent(named: "statement") { $0["session"] == session && $0["text"] == "SELECT 'still in step'" })
        let texts = RedshiftLive.events(named: "statement").filter { $0["session"] == session }.compactMap { $0["text"] }
        #expect(texts == ["SELECT $1::numeric * 2 AS doubled, count(*) AS n FROM generate_series(1, 3)",
                          "SELECT 1 / (x - 1) AS ratio FROM generate_series(1, 2) AS x", "SELECT 'still in step'"])
    }

    @Test("A cancel request through the front stops the session's running statement on the server, which the client hears of in Redshift's sentence")
    func cancel() async throws {
        let (client, greeting) = try await Self.signedIn()
        defer { client.close() }
        let started = Date()
        try await client.send(RedshiftStandInWire.query("SELECT pg_sleep(30)"))
        try await Task.sleep(for: .milliseconds(500))
        let canceller = try await Self.client()
        try await canceller.send(RedshiftStandInWire.cancelRequest(processID: greeting.processID, key: greeting.key))
        canceller.close()
        // The server describes the row before the sleep starts, so the error comes after a RowDescription.
        let messages = try await client.readUntilReady(timeout: 20)
        let notice = try #require(messages.first { $0.kind == "E" }?.notice)
        #expect(notice.value("C") == "57014")
        // Redshift's sentence, with the statement's query ID.
        let sentence = notice.value("M") ?? ""
        #expect(sentence.wholeMatch(of: #/Query \(\d+\) cancelled on user's request/#) != nil, "\(sentence)")
        #expect(Date().timeIntervalSince(started) < 15)
        #expect(try await Self.row(client, "SELECT 1") == ["1"])
        #expect(await RedshiftLive.waitForEvent(named: "statement") { event in
            event["text"] == "SELECT pg_sleep(30)" && event["session"] == String(greeting.processID) && event["user"] == "puggle" && event["database"] == "dev"
        })
    }

    @Test("A paused cluster's endpoint turns connections away before TLS")
    func pausedCluster() async throws {
        try #require(RedshiftLive.address(of: Self.paused) != nil)
        await #expect(throws: (any Error).self) {
            let client = try await Self.client(Self.paused)
            defer { client.close() }
            _ = try await client.signIn(.init(user: "puggle", password: RedshiftLive.password(of: "puggle")))
        }
    }

    @Test("Temporary credentials from the fake AWS endpoint sign in at the front: a database user's on the cluster, and the IAM identity's on the workgroup",
          .enabled(if: RedshiftLive.awsURL != nil && RedshiftLive.credentials != nil))
    func awsCredentials() async throws {
        // The client sends to the run's fake AWS endpoint itself: the process-wide override is another suite's while an AWS
        // stand-in of its own runs, and credentials it issued wouldn't sign in here.
        var aws = RedshiftAWSClient(region: RedshiftLive.aws?.region ?? "us-east-1", credentials: try #require(RedshiftLive.credentials))
        let awsURL = try #require(RedshiftLive.awsURL, "The run has no fake AWS endpoint.")
        let endpoint = try #require(URL(string: awsURL))
        aws.http.endpoint = endpoint
        let forCluster = try await aws.databaseCredentials(for: .cluster("puggledb-test"), as: .databaseUser("puggle_iam"), database: "dev")
        #expect(forCluster.user == "IAM:puggle_iam")
        let cluster = try await Self.client()
        defer { cluster.close() }
        let signIn = try await cluster.signIn(.init(user: forCluster.user, password: forCluster.password))
        #expect(signIn.requests == [5, 0], "\(signIn.refusal?.value("M") ?? "")")
        #expect(try await Self.row(cluster, "SELECT current_user") == ["puggle_iam"])

        let forWorkgroup = try await aws.databaseCredentials(for: .workgroup("puggledb-wg"), as: .iamIdentity, database: "dev")
        let workgroup = try await Self.client(Self.workgroup)
        defer { workgroup.close() }
        let iamSignIn = try await workgroup.signIn(.init(user: forWorkgroup.user, password: forWorkgroup.password))
        #expect(iamSignIn.greeting != nil, "\(iamSignIn.refusal?.value("M") ?? "")")
        let user = try await Self.row(workgroup, "SELECT current_user").first ?? nil
        #expect(user?.isEmpty == false)
        #expect(await RedshiftLive.waitForEvent(named: "awsRequest") { $0["action"] == "GetClusterCredentials" && $0["status"] == "200" })
    }

    // MARK: The stand-in's SQL

    @Test("The stand-in's SQL is installed in the run's database: as puggle, a session on the cluster and one on the workgroup each report their own namespace, a lower-case GUID that every session on the endpoint shares")
    func namespaces() async throws {
        let (cluster, _) = try await Self.signedIn()
        defer { cluster.close() }
        let (again, _) = try await Self.signedIn()
        defer { again.close() }
        let (workgroup, _) = try await Self.signedIn(Self.workgroup)
        defer { workgroup.close() }
        let sql = "SELECT pg_standin.current_namespace()"
        let clusterNamespace = try #require(try await Self.row(cluster, sql).first ?? nil)
        let workgroupNamespace = try #require(try await Self.row(workgroup, sql).first ?? nil)
        let guid = #/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/#
        #expect(clusterNamespace.wholeMatch(of: guid) != nil, "\(clusterNamespace)")
        #expect(workgroupNamespace.wholeMatch(of: guid) != nil, "\(workgroupNamespace)")
        #expect(clusterNamespace != workgroupNamespace)
        #expect(try await Self.row(again, sql) == [clusterNamespace])
    }

    @Test("A user's SESSION TIMEOUT, set on the server through the stand-in's SQL, ends the user's idle session at that limit with FATAL 57P05")
    func sessionTimeout() async throws {
        let name = "puggledb_t_timeout_" + String(UInt32.random(in: 0 ... .max), radix: 36)
        let form = RedshiftStandInPasswordVerifier.sha256(password: "Timeout-Test-1").storedForm
        try await Self.onServer("""
            CREATE ROLE \(name) LOGIN PASSWORD 'Chosen-By-The-Sql-1';
            SELECT pg_standin.set_role_setting('\(name)', 'password', '\(form)');
            SELECT pg_standin.set_role_setting('\(name)', 'session_timeout', '2')
            """)
        do {
            let (client, _) = try await Self.signedIn(user: name, password: "Timeout-Test-1")
            defer { client.close() }
            let started = Date()
            let ended = try await client.read(timeout: 15)
            let waited = Date().timeIntervalSince(started)
            #expect(ended.notice?.value("S") == "FATAL" && ended.notice?.value("C") == "57P05", "\(ended.notice?.value("M") ?? ended.kind.description)")
            #expect(waited > 1 && waited < 10, "\(waited)")
        } catch {
            try? await Self.onServer("DROP ROLE IF EXISTS \(name)")
            throw error
        }
        try await Self.onServer("DROP ROLE \(name)")
    }

    @Test("A statement reading STL_QUERY sees the statements its session finished before it, with the session's process ID; one reading SYS_QUERY_HISTORY sees those and itself, running")
    func queryLogViews() async throws {
        let (client, greeting) = try await Self.signedIn()
        defer { client.close() }
        let marker = "puggledb_t_marker_" + String(UInt32.random(in: 0 ... .max), radix: 36)
        let first = "SELECT '\(marker)' AS marker"
        #expect(try await Self.row(client, first) == [marker])
        let session = String(greeting.processID)
        let stl = "SELECT trim(querytxt), pid, aborted FROM stl_query WHERE querytxt LIKE '%\(marker)%' ORDER BY query"
        #expect(try await Self.rows(client, stl) == [[first, session, "0"]])
        let history = "SELECT trim(query_text), session_id, trim(status) FROM sys_query_history WHERE query_text LIKE '%\(marker)%' ORDER BY query_id"
        #expect(try await Self.rows(client, history) == [[first, session, "success"], [stl, session, "success"], [history, session, "running"]])
    }

    // MARK: A stand-in of the suite's own

    @Test("Over the real server, temporary credentials make their user and sign in, an identity provider's token signs in as its user with its groups as roles, and the minimal profile greets with three parameters",
          .enabled(if: RedshiftLive.hasBackend && RedshiftLive.identityPath != nil))
    func ownStandIn() async throws {
        var configuration = try #require(RedshiftLive.standInConfiguration())
        configuration.parameterStatus = .minimal
        let standIn = try await RedshiftStandIn.start(configuration: configuration)
        do {
            let host = configuration.host(ofCluster: "puggledb-test")
            let port = try #require(standIn.port(of: host))
            let verification = Client.Verification(anchors: RedshiftStandInTestCertificates(pem: standIn.caPEM), serverName: host)
            let user = "puggledb_t_iam_\(UInt16.random(in: 1...UInt16.max))"
            await standIn.state.issue(RedshiftStandInDatabaseCredential(
                source: .clusterCredentials, signInUser: "IAMA:" + user, password: "Temp-Pw-1", expiration: Date().addingTimeInterval(900), target: "puggledb-test",
                deployment: .provisioned, database: "dev", sessionUser: user, createsUser: true, groups: ["puggle_readers"],
                requestedBy: "arn:aws:iam::123456789012:user/puggledb-tests"))
            let iam = try await Client.connect(port: port, tls: verification)
            let signIn = try await iam.signIn(.init(user: "IAMA:" + user, password: "Temp-Pw-1"))
            let greeting = try #require(signIn.greeting)
            #expect(greeting.parameters.map(\.description) == ["server_version=8.0.2", "client_encoding=UNICODE", "DateStyle=ISO, MDY"])
            let member = try await iam.query("SELECT current_user, pg_has_role(current_user, 'puggle_readers', 'MEMBER')")
            #expect(member.first { $0.kind == "D" }?.values == [user, "t"])
            iam.close()

            let token = standIn.identityProviders.entraAccessToken(for: .alice)
            let federated = try await Client.connect(port: port, tls: verification)
            var credentials = Client.Credentials(user: nil, token: token, parameters: [("idp_type", "AzureAD"), ("provider_name", "puggle_entra")])
            credentials.tokenEndsWithNUL = true
            let tokenSignIn = try await federated.signIn(credentials)
            #expect(tokenSignIn.requests == [14, 0])
            let roles = try await federated.query("SELECT current_user, pg_has_role(current_user, 'aad:puggledb-analysts', 'MEMBER')")
            #expect(roles.first { $0.kind == "D" }?.values == ["aad:alice@puggledb.test", "t"])
            federated.close()
        } catch {
            await standIn.stop()
            throw error
        }
        await standIn.stop()
    }

    @Test("Over the real server, a session idle past its limit ends with FATAL 57P05, and while a classic resize runs a session reads but can't write",
          .enabled(if: RedshiftLive.hasBackend && RedshiftLive.identityPath != nil))
    func idleAndReadOnly() async throws {
        var configuration = try #require(RedshiftLive.standInConfiguration())
        configuration.idleSessionSeconds = 2
        configuration.stateDelaySeconds = 120
        let standIn = try await RedshiftStandIn.start(configuration: configuration)
        do {
            let host = configuration.host(ofCluster: "puggledb-test")
            let port = try #require(standIn.port(of: host))
            let verification = Client.Verification(anchors: RedshiftStandInTestCertificates(pem: standIn.caPEM), serverName: host)
            let idle = try await Client.connect(port: port, tls: verification)
            defer { idle.close() }
            #expect(try await idle.signIn(.init(user: "puggle", password: "Puggle-Test-1")).greeting != nil)
            let ended = try await idle.read(timeout: 15)
            #expect(ended.notice?.value("C") == "57P05" && ended.notice?.value("M") == RedshiftStandInSession.idleSessionMessage)

            let resizing = await standIn.state.withControlPlane { plane in
                (try? plane.resizeCluster("puggledb-test", nodeType: nil, clusterType: "multi-node", numberOfNodes: 2, classic: true, at: Date())) != nil
            }
            try #require(resizing)
            let reader = try await Client.connect(port: port, tls: verification)
            defer { reader.close() }
            #expect(try await reader.signIn(.init(user: "puggle", password: "Puggle-Test-1")).greeting != nil)
            #expect(try await Self.row(reader, "SELECT count(*) FROM pg_catalog.pg_class WHERE relname = 'pg_class'") == ["1"])
            let refused = try await reader.query("CREATE TABLE puggledb_t_resizing (n int)")
            #expect(refused.first?.notice?.value("C") == "25006")
        } catch {
            await standIn.stop()
            throw error
        }
        await standIn.stop()
    }

    @Test("A user made on the server, with its password form where the stand-in's SQL keeps it, signs in at the front with that password; with the form disabled, the role unable to sign in on the server, or the user dropped, it's refused in Redshift's words",
          .enabled(if: RedshiftLive.hasBackend))
    func userMadeBySQL() async throws {
        let name = "puggledb_t_user_" + String(UInt32.random(in: 0 ... .max), radix: 36)
        let refusal = "password authentication failed for user \"\(name)\""
        /// A sign-in as the new user with `password`: the refusal's text, and the requests the front sent before it.
        func refused(_ password: String) async throws -> (message: String?, requests: [Int32]) {
            let client = try await Self.client()
            defer { client.close() }
            let outcome = try await client.signIn(.init(user: name, password: password))
            return (outcome.refusal?.value("M"), outcome.requests)
        }
        // What the stand-in's SQL does for CREATE USER … PASSWORD 'sha256|…': a role with a password of its own choosing,
        // and the password's form in the role setting the fronts read.
        let form = RedshiftStandInPasswordVerifier.sha256(password: "Made-By-Sql-1").storedForm
        try await Self.onServer("CREATE ROLE \(name) LOGIN PASSWORD 'Chosen-By-The-Sql-1'; ALTER ROLE \(name) SET pg_standin.password = '\(form)'")
        do {
            let (client, greeting) = try await Self.signedIn(user: name, password: "Made-By-Sql-1")
            #expect(greeting.requests == [13, 0])
            #expect(try await Self.row(client, "SELECT current_user") == [name])
            client.close()
            let wrong = try await refused("Not-The-Password-1")
            #expect(wrong.message == refusal && wrong.requests == [13])

            // The server won't sign the role in: refused as a wrong password is.
            try await Self.onServer("ALTER ROLE \(name) NOLOGIN")
            #expect(try await refused("Made-By-Sql-1").message == refusal)

            try await Self.onServer("ALTER ROLE \(name) LOGIN; ALTER ROLE \(name) SET pg_standin.password = 'disabled'")
            let disabled = try await refused("Made-By-Sql-1")
            #expect(disabled.message == refusal && disabled.requests == [5])
        } catch {
            try? await Self.onServer("DROP ROLE IF EXISTS \(name)")
            throw error
        }
        try await Self.onServer("DROP ROLE \(name)")
        let dropped = try await refused("Made-By-Sql-1")
        #expect(dropped.message == refusal && dropped.requests == [5])
        #expect(await RedshiftLive.waitForEvent(named: "signIn") { $0["user"] == name && $0["method"] == "sha256" && $0["outcome"] == "ok" })
    }
}
