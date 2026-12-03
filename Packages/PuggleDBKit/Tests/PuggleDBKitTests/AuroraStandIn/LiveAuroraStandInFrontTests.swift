import AuroraStandIn
import Foundation
import Testing
@testable import AuroraStandIn
@testable import PuggleDBKit

/// The stand-in in front of the live MySQL servers, driven by its own small client (independent of the Kit’s): its
/// schema in the server, sign-in as Aurora does it, Aurora’s variables and topology, readers, `rds_kill`, failovers,
/// and the 8.4 line. They need the MySQL 8.0 server set up like Aurora (`PUGGLEDB_LIVE_MYSQL80`, see `MySQLLive`), and the
/// 8.4 one for its line.
@Suite("Live: MySQL Aurora stand-in front", .enabled(if: MySQLLive.isStandInAvailable), .inTurns, .timeLimit(.minutes(5)))
struct LiveAuroraStandInFrontTests {
    static let test = AuroraStandInConfiguration.Cluster.puggleDBTest
    static let test84 = AuroraStandInConfiguration.Cluster.puggleDBTest84

    /// The stand-in for `clusters` in front of the live servers.
    static func withStandIn(clusters: [AuroraStandInConfiguration.Cluster] = [test], _ configure: (inout AuroraStandInConfiguration) -> Void = { _ in },
                            _ body: (StandInHarness) async throws -> Void) async throws {
        var configuration = try #require(MySQLLive.standInConfiguration(clusters: clusters))
        configuration.failoverRefusalSeconds = 1
        configure(&configuration)
        try await StandInHarness.run(configuration: configuration, body)
    }

    /// The stand-in’s own client signed in to a live server directly, as the master user.
    static func direct(_ server: MySQLLive.Server = .mysql80) async throws -> StandInMySQLClient {
        let (host, port) = MySQLLive.hostAndPort(try #require(MySQLLive.address(of: server)))
        let client = try await StandInMySQLClient.open(host: host, port: port, tls: StandInFraming.Verification.none)
        try await client.signInOrThrow(.init(user: MySQLLive.user, password: try #require(MySQLLive.password)))
        return client
    }

    @Test("The stand-in makes its schema with the topology table and procedures in the server, and drops it when it stops: catches leftovers on the shared servers")
    func schemaLifecycle() async throws {
        var schema = ""
        try await Self.withStandIn { harness in
            schema = try #require(harness.standIn.backendSchema(of: "puggledb-test"))
            let admin = try await Self.direct()
            let rows = try await admin.query("SELECT SERVER_ID, SESSION_ID FROM `\(schema)`.`aurora_topology` ORDER BY SERVER_ID").first?.rows
            #expect(rows == [["puggledb-test-instance-1", "MASTER_SESSION_ID"], ["puggledb-test-instance-2", StandInBackendKeeper.sessionID(of: "puggledb-test-instance-2", in: Self.test)]])
            let routines = try await admin.query("SELECT ROUTINE_NAME FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = '\(schema)' ORDER BY ROUTINE_NAME").first?.rows
            #expect(routines?.compactMap { $0.first ?? nil } == ["rds_kill", "rds_kill_query", "rds_set_configuration", "rds_show_configuration"])
            await admin.quit()
        }
        let admin = try await Self.direct()
        #expect(try await admin.query("SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '\(schema)'").first?.scalar == "0")
        await admin.quit()
    }

    @Test("The master user signs in to the writer over TLS, Aurora’s variables, SHOW VARIABLES and topology answer as Aurora’s: catches a front the live server sees through")
    func masterUserAndTopology() async throws {
        try await Self.withStandIn { harness in
            let writer = harness.configuration.writerEndpoint(of: Self.test)
            let client = try await harness.signedIn(writer, password: MySQLLive.password)
            #expect(client.usesTLS && client.greeting.serverVersion.hasPrefix("8.0"))
            let facts = try await client.query("SELECT @@aurora_version, @@aurora_server_id, @@innodb_read_only, CONNECTION_ID()").first
            #expect(facts?.columns == ["@@aurora_version", "@@aurora_server_id", "@@innodb_read_only", "CONNECTION_ID()"])
            #expect(facts?.rows == [["3.10.2", "puggledb-test-instance-1", "0", String(client.greeting.connectionID)]])
            let variables = try await client.query("SHOW VARIABLES LIKE 'aurora%'").first?.rows
            #expect(variables == [["aurora_server_id", "puggledb-test-instance-1"], ["aurora_version", "3.10.2"]])
            let topology = try await client.query("""
                SELECT SERVER_ID, SESSION_ID, CPU, REPLICA_LAG_IN_MILLISECONDS, LAST_UPDATE_TIMESTAMP FROM information_schema.replica_host_status
                """).first?.rows ?? []
            #expect(topology.map { $0[0] } == ["puggledb-test-instance-1", "puggledb-test-instance-2"] && topology.first?[1] == "MASTER_SESSION_ID")
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "UTC")
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSS"
            let written = try #require(topology.first?[4] ?? nil)
            let stamp = try #require(formatter.date(from: written))
            #expect(abs(stamp.timeIntervalSinceNow) < 120)
            #expect(try await client.query("SELECT CURRENT_USER()").first?.scalar == "\(MySQLLive.user)@%")
            await client.quit()
        }
    }

    @Test("An IAM token signs in as the backend’s IAM account, and a token for the mapped local port is refused: catches IAM sign-in that only works in unit tests")
    func iamSignIn() async throws {
        try await Self.withStandIn { harness in
            let writer = harness.configuration.writerEndpoint(of: Self.test)
            let client = try await harness.client(writer)
            try await client.signInOrThrow(.init(user: "jane_iam", password: harness.token(for: writer)))
            #expect(try await client.query("SELECT CURRENT_USER()").first?.scalar == "\(MySQLLive.iamUser ?? "")@%")
            await client.quit()
            let port = try #require(harness.endpoints.hostMap[writer])
            let local = try await harness.client(writer)
            #expect(try await local.signIn(.init(user: "jane_iam", password: harness.token(for: "127.0.0.1", port: port))).error?.code == 1045)
            local.close()
        }
    }

    @Test("Readers refuse writes and DDL with Aurora’s 1290, stay read-only after a reset, and see what the writer wrote: catches a reader that writes to the shared server")
    func readers() async throws {
        try await MySQLLive.withScratchDatabase("standin_readers") { session, database in
            _ = try await session.execute("CREATE TABLE pugs (id INT PRIMARY KEY, name VARCHAR(20))", in: database)
            try await Self.withStandIn { harness in
                let reader = try await harness.signedIn(harness.configuration.readerEndpoint(of: Self.test), password: MySQLLive.password, database: database)
                #expect(try await reader.query("SELECT @@innodb_read_only, @@transaction_read_only").first?.rows == [["1", "1"]])
                await #expect { try await reader.query("INSERT INTO pugs VALUES (1, 'Biscuit')") } throws: { ($0 as? StandInServerError)?.code == 1290 }
                await #expect { try await reader.query("CREATE TABLE more_pugs (id INT)") } throws: { ($0 as? StandInServerError)?.code == 1290 }
                try await reader.resetConnection()
                await #expect { try await reader.query("UPDATE pugs SET name = 'x'") } throws: { ($0 as? StandInServerError)?.code == 1290 }
                _ = try await reader.query("SET SESSION transaction_read_only = 0")
                await #expect { try await reader.query("DELETE FROM pugs") } throws: { ($0 as? StandInServerError)?.code == 1290 }
                let writer = try await harness.signedIn(harness.configuration.writerEndpoint(of: Self.test), password: MySQLLive.password, database: database)
                _ = try await writer.query("INSERT INTO pugs VALUES (1, 'Biscuit')")
                #expect(try await reader.query("SELECT name FROM pugs").first?.scalar == "Biscuit")
                await writer.quit()
                await reader.quit()
            }
        }
    }

    @Test("mysql.rds_kill ends another connection, rds_kill_query interrupts a query, and the configuration procedures work: catches Aurora’s procedures failing as unknown")
    func rdsProcedures() async throws {
        try await Self.withStandIn { harness in
            let writer = harness.configuration.writerEndpoint(of: Self.test)
            let killer = try await harness.signedIn(writer, password: MySQLLive.password)
            let victim = try await harness.signedIn(writer, password: MySQLLive.password)
            _ = try await killer.query("CALL mysql.rds_kill(\(victim.greeting.connectionID))")
            await #expect(throws: (any Error).self) { try await victim.query("SELECT 1") }
            victim.close()
            await #expect { try await killer.query("CALL mysql.rds_kill(4000000000)") } throws: { ($0 as? StandInServerError)?.code == 1094 }
            let sleeper = try await harness.signedIn(writer, password: MySQLLive.password)
            let started = Date()
            async let slept = sleeper.query("SELECT SLEEP(20)")
            try await Task.sleep(for: .milliseconds(500))
            _ = try await killer.query("CALL mysql.rds_kill_query(\(sleeper.greeting.connectionID))")
            let interrupted = try await slept
            #expect(interrupted.first?.scalar == "1" && Date().timeIntervalSince(started) < 15)
            await sleeper.quit()
            #expect(try await killer.query("CALL mysql.rds_show_configuration").first?.rows.first?.prefix(2) == ["binlog retention hours", nil])
            _ = try await killer.query("CALL mysql.rds_set_configuration('binlog retention hours', 24)")
            #expect(try await killer.query("CALL mysql.rds_show_configuration").first?.rows.first?[1] == "24")
            await #expect(throws: StandInServerError.self) { try await killer.query("CALL mysql.rds_set_configuration('binlog retention hours', 9999)") }
            await killer.quit()
        }
    }

    @Test("A failover updates the topology table, sends the writer endpoint to the old writer for a while, then to the new one: catches a failover the server doesn’t show")
    func failover() async throws {
        try await Self.withStandIn({ $0.staleWriterSeconds = 2 }) { harness in
            let writer = harness.configuration.writerEndpoint(of: Self.test)
            let failedOver = Date()
            await harness.standIn.failover(cluster: "puggledb-test", to: nil)
            try await Task.sleep(for: .seconds(1.2))
            let stale = try await harness.signedIn(writer, password: MySQLLive.password)
            #expect(try await stale.query("SELECT @@aurora_server_id, @@innodb_read_only").first?.rows == [["puggledb-test-instance-1", "1"]])
            await stale.quit()
            try await Task.sleep(for: .seconds(max(0, 3.1 - Date().timeIntervalSince(failedOver))))
            let fresh = try await harness.signedIn(writer, password: MySQLLive.password)
            #expect(try await fresh.query("SELECT @@aurora_server_id, @@innodb_read_only").first?.rows == [["puggledb-test-instance-2", "0"]])
            let topology = try await fresh.query("SELECT SERVER_ID FROM information_schema.replica_host_status WHERE SESSION_ID = 'MASTER_SESSION_ID'")
            #expect(topology.first?.rows == [["puggledb-test-instance-2"]])
            await fresh.quit()
        }
    }

    @Test("The 8.4 cluster requires TLS, signs the master user in with caching_sha2_password (full, then fast) and IAM users too: catches the 8.4 line’s sign-in broken")
    func cluster84() async throws {
        try await Self.withStandIn(clusters: [Self.test84]) { harness in
            let writer = harness.configuration.writerEndpoint(of: Self.test84)
            let plain = try await harness.client(writer, tls: false)
            let password = try #require(MySQLLive.password)
            #expect(try await plain.signIn(.init(user: "admin", password: password)).error?.code == 3159)
            plain.close()
            let first = try await harness.signedIn(writer, password: MySQLLive.password, plugin: StandInAuthPlugin.cachingSHA2)
            #expect(first.signInTrace == [[0x01, 0x04]])
            #expect(try await first.query("SELECT @@aurora_version, @@innodb_read_only").first?.rows == [["8.4.12", "0"]])
            if MySQLLive.isAvailable(.mysql84) {
                #expect(first.greeting.serverVersion.hasPrefix("8.4") && first.greeting.authPlugin == StandInAuthPlugin.cachingSHA2)
            }
            await first.quit()
            let second = try await harness.signedIn(writer, password: MySQLLive.password, plugin: StandInAuthPlugin.cachingSHA2)
            #expect(second.signInTrace == [[0x01, 0x03]])
            await second.quit()
            let iam = try await harness.client(writer)
            try await iam.signInOrThrow(.init(user: "jane_iam", password: harness.token(for: writer)))
            #expect(try await iam.query("SELECT CURRENT_USER()").first?.scalar == "\(MySQLLive.iamUser ?? "")@%")
            await iam.quit()
        }
    }

    @Test("The sample database loads into a scratch database with every kind of object and row it promises: catches a sample a server can’t load")
    func sampleDatabase() async throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../../Tools/mysql-sample.sql").standardized
        let sample = try String(contentsOf: url, encoding: .utf8)
        #expect(sample.utf8.allSatisfy { $0 < 0x80 })
        for server in MySQLLive.Server.allCases where MySQLLive.isAvailable(server) {
            try await MySQLLive.withScratchDatabase("standin_sample", on: server) { _, database in
                let admin = try await Self.direct(server)
                var refused: [String] = []
                for statement in Self.statements(in: sample.replacingOccurrences(of: "pugshop", with: database)) {
                    do {
                        _ = try await admin.query(statement, timeout: 120)
                    } catch let error as StandInServerError where error.code == 1419 {
                        // The test servers log binary changes (Aurora doesn’t by default), so the master user may create
                        // functions and triggers only with log_bin_trust_function_creators; root loads the sample database itself.
                        refused.append(statement)
                    }
                }
                #expect(refused.allSatisfy { $0.hasPrefix("CREATE FUNCTION") || $0.hasPrefix("CREATE TRIGGER") }, "\(refused)")
                let counts = try await admin.query("""
                    SELECT (SELECT COUNT(*) FROM categories), (SELECT COUNT(*) FROM customers), (SELECT COUNT(*) FROM products),
                           (SELECT COUNT(*) FROM orders), (SELECT COUNT(*) FROM order_items), (SELECT COUNT(*) FROM reviews)
                    """).first?.rows
                #expect(counts == [["10", "40", "25", "120", "300", "40"]], "\(server)")
                let facts = try await admin.query("""
                    SELECT MAX(tracking_number), (SELECT ST_SRID(home) FROM customers WHERE id = 1),
                           (SELECT JSON_EXTRACT(preferences, '$.newsletter') FROM customers WHERE id = 1),
                           (SELECT COUNT(*) FROM products WHERE MATCH (name, description) AGAINST ('pug')),
                           (SELECT COUNT(*) FROM big_spenders) > 0, (SELECT SUM(units_sold) FROM product_sales) > 0,
                           (SELECT COUNT(*) FROM customers WHERE email_domain = 'pugmail.example'), (SELECT HEX(flags) FROM products WHERE id = 5)
                    FROM orders
                    """).first?.rows.first
                #expect(facts?[0] == "18446744073709551615" && facts?[1] == "4326" && facts?[2] == "true", "\(server): \(String(describing: facts))")
                #expect(Int(facts?[3] ?? "0") ?? 0 > 0 && facts?[4] == "1" && facts?[5] == "1" && facts?[6] == "40" && facts?[7] == "4", "\(server)")
                #expect(try await admin.query("CALL top_products(3)").first?.rows.count == 3)
                let objects = try await admin.query("""
                    SELECT (SELECT COUNT(*) FROM information_schema.EVENTS WHERE EVENT_SCHEMA = DATABASE() AND STATUS = 'DISABLED'),
                           (SELECT COUNT(*) FROM information_schema.CHECK_CONSTRAINTS WHERE CONSTRAINT_SCHEMA = DATABASE()),
                           (SELECT COUNT(*) FROM information_schema.VIEWS WHERE TABLE_SCHEMA = DATABASE()),
                           (SELECT COUNT(*) FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = DATABASE() AND ROUTINE_TYPE = 'PROCEDURE')
                    """).first?.rows
                #expect(objects == [["1", "4", "2", "1"]], "\(server)")
                if refused.isEmpty {
                    #expect(try await admin.query("SELECT loyalty_tier(850), order_total(1) > 0").first?.rows == [["gold", "1"]])
                }
                await admin.quit()
            }
        }
    }

    /// A script’s statements, each ending with a semicolon at the end of a line; comment lines between them left out.
    static func statements(in script: String) -> [String] {
        var statements: [String] = []
        var lines: [Substring] = []
        for line in script.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if lines.isEmpty, trimmed.isEmpty || trimmed.hasPrefix("--") { continue }
            lines.append(line)
            if trimmed.hasSuffix(";") {
                statements.append(lines.joined(separator: "\n"))
                lines = []
            }
        }
        return statements
    }
}
