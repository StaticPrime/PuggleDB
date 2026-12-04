import Foundation
import Testing
@testable import PuggleDBKit

/// MariaDB’s server tools against the live servers, as `admin`: settings and status, top queries, logs, replication,
/// table maintenance, locks and plans, and Amazon RDS’s kill procedures through stand-ins. What a test needs that admin
/// shouldn’t make (the stand-ins and their account, a replica connection, a plug-in) is made as root and removed after;
/// scratch databases are named `puggledb_t_srv…` and dropped; a setting a test changes is put back.
@Suite("Live: MariaDB server tools", .enabled(if: MariaDBClientLive.hasServers), .serialized, .timeLimit(.minutes(5)))
struct LiveMariaDBServerToolTests {
    static func suffix() -> String { String(format: "%06x", UInt32.random(in: 0...0xFFFFFF)) }

    static func root(_ server: MariaDBClientLive.Server) async throws -> any MySQLSession {
        try await MariaDBClientLive.connector.connect(MariaDBClientLive.profile(server, user: "root"),
                                                      secrets: ConnectionSecrets(password: MariaDBClientLive.rootPassword))
    }

    static func value(_ sql: String, session: any MySQLSession, in database: String = "") async throws -> String? {
        try await session.query(sql, in: database).rows.first?.first ?? nil
    }

    static func quote(_ name: String) -> String { MySQLServerAdmin.quote(name) }

    @Test("Settings read from SYSTEM_VARIABLES with whether they can change; SET GLOBAL changes one, a fixed one is refused in a sentence, SET PERSIST before sending; the status sample reads: catches MySQL’s variables_info and SET PERSIST on MariaDB")
    func settings() async throws {
        for server in MariaDBClientLive.servers {
            let session = try await MariaDBClientLive.session(server)
            do {
                let info = session.server
                let variables = try await MySQLVariables.variables(session: session)
                let connections = try #require(variables.first { $0.name == "max_connections" })
                #expect(variables.count > 300 && connections.scope == "GLOBAL" && connections.isReadOnly == false && connections.documentation != nil, "\(server)")
                #expect(variables.first { $0.name == "datadir" }?.isReadOnly == true && variables.first { $0.name == "sql_mode" }?.sessionValue != nil, "\(server)")
                let current = try #require(connections.globalValue.flatMap { Int($0) })
                try await MySQLVariables.setGlobal("max_connections", to: String(current + 1), server: info).apply(session: session)
                #expect(try await Self.value("SELECT @@GLOBAL.max_connections", session: session) == String(current + 1), "\(server)")
                try await MySQLVariables.setGlobal("max_connections", to: String(current), server: info).apply(session: session)
                do {
                    try await MySQLVariables.setGlobal("datadir", to: "/tmp", server: info).apply(session: session)
                    Issue.record("\(server): datadir changed")
                } catch let error as MySQLServerAdminChangeError {
                    #expect(error.serverMessage.number == 1238 && error.advice?.contains("option file") == true, "\(server) \(error)")
                }
                await #expect(throws: DatabaseError.self) { try await MySQLVariables.setPersist("max_connections", to: "200", server: info).apply(session: session) }
                let sample = try await MySQLServerActivity.sample(session: session)
                #expect(sample.values["Uptime"] != nil && sample.maxConnections == current && sample.bufferPoolBytes != nil, "\(server)")
                let status = try await MySQLInnoDB.status(session: session)
                #expect(!status.sections.isEmpty && status.historyListLength != nil && status.bufferPoolPages != nil && status.logSequenceNumber != nil,
                        "\(server) \(status.sections.map(\.title))")
                #expect(try await MySQLInnoDB.transactions(session: session).allSatisfy { !$0.id.isEmpty }, "\(server)")
            } catch {
                Issue.record("\(server): \(error)")
            }
            await session.disconnect()
        }
    }

    @Test("Top queries come from the digest table while the Performance Schema is on, and are a sentence while it’s off: catches the columns MariaDB’s digest table lacks")
    func topQueries() async throws {
        for server in MariaDBClientLive.servers {
            let session = try await MariaDBClientLive.session(server)
            do {
                if session.server.performanceSchema {
                    try await MySQLTopQueries.reset(server: session.server).apply(session: session)
                    _ = try await session.query("SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = 'pugshop'", in: "")
                    let digests = try await MySQLTopQueries.digests(includesAdministration: true, session: session)
                    #expect(digests.contains { $0.text?.contains("information_schema") == true } && digests.allSatisfy { $0.sampleText == nil }, "\(server)")
                } else {
                    #expect(MySQLTopQueries.unavailableReason(server: session.server)?.contains("performance_schema=ON") == true, "\(server)")
                    await #expect(throws: (any Error).self) { try await MySQLTopQueries.digests(session: session) }
                }
            } catch {
                Issue.record("\(server): \(error)")
            }
            await session.disconnect()
        }
    }

    @Test("The slow and general query logs go to tables with SET GLOBAL, read back, empty and stop; the error log is a sentence: catches SET PERSIST, log_error_verbosity and performance_schema.error_log on MariaDB")
    func logs() async throws {
        for server in MariaDBClientLive.servers {
            let session = try await MariaDBClientLive.session(server)
            let info = session.server
            var before: MySQLLogSettings?
            do {
                let settings = try await MySQLLogs.settings(session: session)
                before = settings
                #expect(settings.errorLogVerbosity == nil && settings.longQueryTime > 0, "\(server)")
                #expect(MySQLLogs.errorLogUnavailableReason(server: info)?.contains("only to a file") == true)
                await #expect(throws: DatabaseError.self) { try await MySQLLogs.errorLog(session: session) }
                try await MySQLLogs.tableLogging(slowLog: true, generalLog: true, settings: settings, server: info).apply(session: session)
                let on = try await MySQLLogs.settings(session: session)
                #expect(on.writesToTables && on.slowLogIsOn && on.generalLogIsOn && MySQLLogs.slowLogUnavailableReason(settings: on, server: info) == nil, "\(server)")
                let marker = "puggledb_log_\(Self.suffix())"
                let connection = try await session.openConnection(database: nil)
                _ = try await connection.execute("SET SESSION long_query_time = 0")
                _ = try await connection.query("SELECT '\(marker)' AS marker")
                await connection.close()
                let slow = try await MySQLLogs.slowLog(limit: 100, session: session)
                #expect(slow.contains { $0.sql.contains(marker) && $0.processID != nil && $0.rowsSent == 1 }, "\(server)")
                let general = try await MySQLLogs.generalLog(limit: 500, session: session)
                #expect(general.contains { $0.argument.contains(marker) && $0.command == "Query" }, "\(server)")
                try await MySQLLogs.rotateSlowLog(server: info).apply(session: session)
                try await MySQLLogs.rotateGeneralLog(server: info).apply(session: session)
                #expect(!(try await MySQLLogs.slowLog(limit: 100, session: session)).contains { $0.sql.contains(marker) }, "\(server)")
                try await MySQLLogs.loggingOff(slowLog: true, generalLog: true, settings: on, server: info).apply(session: session)
                let off = try await MySQLLogs.settings(session: session)
                #expect(!off.slowLogIsOn && !off.generalLogIsOn, "\(server)")
            } catch {
                Issue.record("\(server): \(error)")
            }
            if let before {
                _ = try? await session.execute("SET GLOBAL slow_query_log = \(before.slowLogIsOn ? "ON" : "OFF"), GLOBAL general_log = "
                    + "\(before.generalLogIsOn ? "ON" : "OFF"), GLOBAL log_output = '\(before.output.joined(separator: ","))'", in: "")
                _ = try? await session.execute("TRUNCATE TABLE mysql.general_log", in: "")
            }
            await session.disconnect()
        }
    }

    @Test("The binary log’s status and files with it on and off, and a replica connection read from SHOW ALL REPLICAS STATUS: catches gtid_mode, server_uuid and SHOW BINARY LOG STATUS on MariaDB")
    func replication() async throws {
        for server in MariaDBClientLive.servers {
            let session = try await MariaDBClientLive.session(server)
            let root = try await Self.root(server)
            let name = "puggledb_t_ch_\(Self.suffix())"
            do {
                let status = try await MySQLReplication.binaryLogStatus(session: session)
                let files = try await MySQLReplication.binaryLogs(session: session)
                if status.isOn {
                    #expect(status.currentFile != nil && status.currentPosition != nil && status.executedGTIDSet != nil && status.expireSeconds != nil,
                            "\(server) \(status)")
                    #expect(files.contains { $0.name == status.currentFile && $0.sizeBytes > 0 }, "\(server)")
                } else {
                    #expect(files.isEmpty && status.currentFile == nil, "\(server)")
                }
                #expect(status.serverID != nil && status.serverUUID == nil && status.gtidMode == nil, "\(server)")
                #expect(try await MySQLReplication.replicaChannels(session: session).isEmpty, "\(server)")
                _ = try await root.execute("CHANGE MASTER '\(name)' TO MASTER_HOST = '127.0.0.1', MASTER_PORT = 3306, MASTER_USER = 'puggledb_t_nobody', "
                    + "MASTER_PASSWORD = 'x', MASTER_USE_GTID = slave_pos", in: "")
                let channel = try #require(try await MySQLReplication.replicaChannels(session: session).first { $0.channel == name })
                #expect(channel.sourceHost == "127.0.0.1" && channel.sourcePort == 3306 && channel.sourceUser == "puggledb_t_nobody", "\(server) \(channel)")
                #expect(!channel.isRunning && !channel.hasError && channel.usesAutoPosition, "\(server) \(channel)")
            } catch {
                Issue.record("\(server): \(error)")
            }
            _ = try? await root.execute("RESET REPLICA '\(name)' ALL", in: "")
            await root.disconnect()
            await session.disconnect()
        }
    }

    @Test("Analyze, histograms, optimize, check and checksum run on MariaDB, histograms through its own statistics; sizes and AUTO_INCREMENT include system-versioned tables: catches UPDATE HISTOGRAM and information_schema_stats_expiry on MariaDB")
    func maintenance() async throws {
        for server in MariaDBClientLive.servers {
            let session = try await MariaDBClientLive.session(server)
            let database = "puggledb_t_srv_\(Self.suffix())"
            do {
                _ = try await session.execute("CREATE DATABASE \(Self.quote(database))", in: "")
                _ = try await session.execute("CREATE TABLE h (id INT PRIMARY KEY AUTO_INCREMENT, a INT, b VARCHAR(10), KEY ka (a), KEY kab (a, b))", in: database)
                _ = try await session.execute("INSERT INTO h (a, b) SELECT seq % 10, CONCAT('x', seq % 3) FROM seq_1_to_500", in: database)
                _ = try await session.execute("CREATE TABLE v (id TINYINT PRIMARY KEY AUTO_INCREMENT, a INT) WITH SYSTEM VERSIONING", in: database)
                _ = try await session.execute("INSERT INTO v (a) SELECT seq FROM seq_1_to_50", in: database)
                _ = try await session.execute("CREATE TABLE n (a INT)", in: database)
                let h = RelationalObjectRef(database: database, schema: "", name: "h")
                let v = RelationalObjectRef(database: database, schema: "", name: "v")
                func histogram(_ column: String) async throws -> String? {
                    try await Self.value("SELECT hist_size FROM mysql.column_stats WHERE db_name = '\(database)' AND table_name = 'h' AND column_name = '\(column)'",
                                         session: session)
                }
                for operation in [MySQLMaintenanceOperation.analyze, .optimize, .check(.medium), .checksum(extended: true)] {
                    let messages = try await MySQLTableMaintenance.run(operation, tables: operation == .optimize ? [h] : [h, v], session: session)
                    #expect(!messages.isEmpty && !messages.contains { $0.type.lowercased() == "error" }, "\(server) \(operation) \(messages)")
                }
                // MariaDB doesn’t rebuild a system-versioned table, and says so in the table’s messages.
                let versioned = try await MySQLTableMaintenance.run(.optimize, tables: [v], session: session)
                #expect(versioned.contains { $0.type.lowercased() == "error" && $0.text.contains("system-versioned") }, "\(server) \(versioned)")
                let made = try await MySQLTableMaintenance.run(.updateHistogram(columns: ["a", "b"], buckets: 20), tables: [h], local: true, session: session)
                #expect(!made.contains { $0.type.lowercased() == "error" }, "\(server) \(made)")
                let sized = try await histogram("a").flatMap { Int($0) } ?? 0
                #expect(sized > 0, "\(server)")
                _ = try await MySQLTableMaintenance.run(.dropHistogram(columns: ["a"]), tables: [h], session: session)
                let dropped = try await histogram("a").flatMap { Int($0) } ?? 0, kept = try await histogram("b").flatMap { Int($0) } ?? 0
                #expect(dropped == 0 && kept > 0, "\(server)")
                let sizes = try await MySQLSchemaHealth.tableSizes(in: database, fresh: true, session: session)
                #expect(Set(sizes.map(\.table)) == ["h", "v", "n"], "\(server) \(sizes.map(\.table))")
                let usage = try await MySQLSchemaHealth.autoIncrementUsage(in: database, fresh: true, session: session)
                #expect(usage.first?.table == "v" && (usage.first?.nextValue ?? 0) > 50 && usage.count == 2, "\(server) \(usage)")
                let keyless = try await MySQLSchemaHealth.tablesWithoutPrimaryKey(in: database, session: session)
                #expect(keyless.map(\.table) == ["n"], "\(server)")
                let redundant = try await MySQLSchemaHealth.redundantIndexes(in: database, session: session)
                #expect(redundant.contains { $0.index == "ka" && $0.dominantIndex == "kab" }, "\(server) \(redundant)")
                if session.server.performanceSchema {
                    _ = try await MySQLSchemaHealth.unusedIndexes(in: database, session: session)
                } else {
                    await #expect(throws: (any Error).self) { try await MySQLSchemaHealth.unusedIndexes(in: database, session: session) }
                }
            } catch {
                Issue.record("\(server): \(error)")
            }
            _ = try? await session.execute("DROP DATABASE IF EXISTS \(Self.quote(database))", in: "")
            await session.disconnect()
        }
    }

    static func connectionID(_ connection: any RelationalConnection) async throws -> UInt64 {
        try #require(try await connection.query("SELECT CONNECTION_ID()").rows.first?.first.flatMap { $0 }.flatMap { UInt64($0) })
    }

    @Test("Processes list with the server that listed them; Kill Query and Kill stop a listed connection there; a lock wait names who holds it; the latest deadlock names both connections: catches @@server_uuid and MySQL’s deadlock lines on MariaDB")
    func processes() async throws {
        for server in MariaDBClientLive.servers {
            let session = try await MariaDBClientLive.session(server)
            let others = try await MariaDBClientLive.session(server)
            let database = "puggledb_t_srv_\(Self.suffix())"
            do {
                _ = try await session.execute("CREATE DATABASE \(Self.quote(database))", in: "")
                _ = try await session.execute("CREATE TABLE t (id INT PRIMARY KEY, v INT)", in: database)
                _ = try await session.execute("INSERT INTO t VALUES (1, 1), (2, 2)", in: database)

                // A statement, then its connection, stopped as Processes lists them, on the server that listed them.
                let victim = try await others.openConnection(database: nil)
                let id = try await Self.connectionID(victim)
                let sleeping = Task { try await victim.query("SELECT SLEEP(20)") }
                var listed: MySQLProcess?
                for _ in 0..<50 where listed?.statement?.contains("SLEEP") != true {
                    try await Task.sleep(for: .milliseconds(100))
                    listed = try await MySQLServerActivity.processes(session: session).first { $0.id == id }
                }
                let process = try #require(listed, "\(server)")
                #expect(process.server?.isEmpty == false && process.serverStarted != nil && process.mariaDB != nil && !process.isOwnConnection, "\(server) \(process)")
                let details = try await MySQLServerActivity.details(of: process, session: session)
                #expect(details.processID == id, "\(server)")
                let started = Date()
                try await MySQLServerActivity.stopQuery(process, session: session)
                _ = try? await sleeping.value
                #expect(Date().timeIntervalSince(started) < 10, "\(server)")
                try await MySQLServerActivity.stop(process, session: session)
                try await Task.sleep(for: .milliseconds(300))
                let gone = try await Self.value("SELECT COUNT(*) FROM information_schema.PROCESSLIST WHERE ID = \(id)", session: session)
                #expect(gone == "0", "\(server)")
                await victim.close()

                // A lock wait names the connection holding the lock; then each waits for the other, and InnoDB says both.
                let holder = try await others.openConnection(database: database)
                let waiter = try await others.openConnection(database: database)
                let holderID = try await Self.connectionID(holder), waiterID = try await Self.connectionID(waiter)
                _ = try await holder.execute("START TRANSACTION")
                _ = try await holder.execute("UPDATE t SET v = 10 WHERE id = 1")
                _ = try await waiter.execute("START TRANSACTION")
                _ = try await waiter.execute("UPDATE t SET v = 20 WHERE id = 2")
                let blocked = Task { try await waiter.execute("UPDATE t SET v = 20 WHERE id = 1") }
                var waits: [MySQLLockWait] = []
                for _ in 0..<50 where waits.isEmpty {
                    try await Task.sleep(for: .milliseconds(100))
                    waits = try await MySQLInnoDB.lockWaits(session: session).filter { $0.database == database }
                }
                let wait = try #require(waits.first, "\(server)")
                #expect(wait.waitingProcessID == waiterID && wait.blockingProcessID == holderID && wait.server?.isEmpty == false, "\(server) \(wait)")
                let blocking = try await MySQLServerActivity.blockingProcess(of: wait, session: session)
                #expect(blocking?.id == holderID, "\(server)")
                let deadlocked = Task { try await holder.execute("UPDATE t SET v = 10 WHERE id = 2") }
                _ = try? await deadlocked.value
                _ = try? await blocked.value
                let deadlock = try #require(try await MySQLInnoDB.status(session: session).latestDeadlock, "\(server)")
                let transactions = deadlock.transactions
                #expect(Set(transactions.compactMap(\.processID)) == [holderID, waiterID] && deadlock.victim != nil, "\(server) \(transactions)")
                #expect(transactions.allSatisfy { $0.query?.hasPrefix("UPDATE t SET") == true && $0.waitsFor.count == 1 && $0.holds.count == 1 }, "\(server) \(transactions)")
                _ = try? await holder.execute("ROLLBACK")
                _ = try? await waiter.execute("ROLLBACK")
                await holder.close()
                await waiter.close()
            } catch {
                Issue.record("\(server): \(error)")
            }
            _ = try? await session.execute("DROP DATABASE IF EXISTS \(Self.quote(database))", in: "")
            await others.disconnect()
            await session.disconnect()
        }
    }

    @Test("A lock wait’s locks read from INNODB_LOCKS, and metadata locks from METADATA_LOCK_INFO once the plug-in is in (a sentence before): catches performance_schema.data_locks and metadata_locks on MariaDB")
    func locks() async throws {
        for server in MariaDBClientLive.servers {
            let session = try await MariaDBClientLive.session(server)
            let root = try await Self.root(server)
            let database = "puggledb_t_srv_\(Self.suffix())"
            var installed = false
            do {
                _ = try await session.execute("CREATE DATABASE \(Self.quote(database))", in: "")
                _ = try await session.execute("CREATE TABLE t (id INT PRIMARY KEY, v INT)", in: database)
                _ = try await session.execute("INSERT INTO t VALUES (1, 1), (2, 2)", in: database)
                let holder = try await session.openConnection(database: database)
                let waiter = try await session.openConnection(database: database)
                _ = try await holder.execute("START TRANSACTION")
                _ = try await holder.execute("UPDATE t SET v = 10 WHERE id = 1")
                _ = try await waiter.execute("SET SESSION innodb_lock_wait_timeout = 20")
                let blocked = Task { try await waiter.execute("UPDATE t SET v = 20 WHERE id = 1") }
                var locks: [MySQLDataLock] = []
                for _ in 0..<50 where !locks.contains(where: { !$0.isGranted }) {
                    try await Task.sleep(for: .milliseconds(100))
                    locks = try await MySQLInnoDB.locks(session: session)
                }
                let waiting = try #require(locks.first { !$0.isGranted }, "\(server) \(locks)")
                #expect(waiting.database == database && waiting.table == "t" && waiting.index == "PRIMARY" && waiting.lockMode == "X", "\(server) \(waiting)")
                #expect(locks.contains { $0.isGranted && $0.table == "t" && $0.transactionID != waiting.transactionID }, "\(server) \(locks)")
                let transactions = try await MySQLInnoDB.transactions(session: session)
                #expect(transactions.contains { $0.state == "LOCK WAIT" } && transactions.contains { $0.rowsModified == 1 }, "\(server)")

                // Metadata locks: a sentence without the plug-in, the holder’s table lock with it.
                let plugin = try await Self.value("SELECT PLUGIN_STATUS FROM information_schema.PLUGINS WHERE PLUGIN_NAME = 'METADATA_LOCK_INFO'", session: session)
                if plugin == nil {
                    await #expect(throws: DatabaseError.self) { try await MySQLInnoDB.metadataLocks(session: session) }
                    _ = try await root.execute("INSTALL SONAME 'metadata_lock_info'", in: "")
                    installed = true
                }
                let metadata = try await MySQLInnoDB.metadataLocks(session: session)
                #expect(metadata.contains { $0.objectType == "TABLE" && $0.database == database && $0.name == "t" && $0.lockType.hasPrefix("SHARED") },
                        "\(server) \(metadata)")
                _ = try await holder.execute("ROLLBACK")
                _ = try await blocked.value
                await holder.close()
                await waiter.close()
            } catch {
                Issue.record("\(server): \(error)")
            }
            if installed { _ = try? await root.execute("UNINSTALL SONAME 'metadata_lock_info'", in: "") }
            _ = try? await session.execute("DROP DATABASE IF EXISTS \(Self.quote(database))", in: "")
            await root.disconnect()
            await session.disconnect()
        }
    }

    @Test("Explain and Explain Analyze on MariaDB: a join’s plan, a measured one, an UPDATE measured and rolled back, inside an open transaction with a savepoint: catches EXPLAIN ANALYZE, which MariaDB doesn’t have, and changes left behind")
    func plans() async throws {
        for server in MariaDBClientLive.servers {
            let session = try await MariaDBClientLive.session(server)
            let database = "puggledb_t_srv_\(Self.suffix())"
            do {
                _ = try await session.execute("CREATE DATABASE \(Self.quote(database))", in: "")
                _ = try await session.execute("CREATE TABLE c (id INT PRIMARY KEY, region INT, KEY (region))", in: database)
                _ = try await session.execute("CREATE TABLE o (id INT PRIMARY KEY, c_id INT, total INT, KEY (c_id))", in: database)
                _ = try await session.execute("INSERT INTO c SELECT seq, seq % 7 FROM seq_1_to_200", in: database)
                _ = try await session.execute("INSERT INTO o SELECT seq, seq % 200 + 1, seq FROM seq_1_to_2000", in: database)
                _ = try await session.execute("ANALYZE TABLE c, o", in: database)
                let dialect = MySQLDialect(server: session.server)
                let connection = try await session.openConnection(database: database)
                let join = "SELECT c.region, SUM(o.total) FROM c JOIN o ON o.c_id = c.id WHERE c.region = 3 GROUP BY c.region ORDER BY 2 DESC"
                let estimated = try await MySQLExplain.explain(join, analyze: false, dialect: dialect, on: connection)
                #expect(!estimated.plan.isActual && estimated.plan.nodes.contains { $0.object == "o" && $0.estimatedRows != nil }, "\(server)")
                let actual = try await MySQLExplain.explain(join, analyze: true, dialect: dialect, on: connection)
                #expect(actual.plan.isActual && actual.wasRolledBack && actual.plan.statements.first?.executionTime != nil, "\(server)")
                #expect(actual.plan.nodes.contains { $0.object == "o" && $0.actualExecutions != nil && $0.actualRowsRead != nil }, "\(server)")
                let union = try await MySQLExplain.explain("SELECT id FROM c WHERE id < 3 UNION ALL SELECT id FROM o WHERE id < 3", analyze: false, dialect: dialect,
                                                           on: connection)
                #expect(union.plan.nodes.contains { $0.symbol == "union" }, "\(server) \(union.plan.nodes.map(\.operation))")
                let update = try await MySQLExplain.explain("UPDATE o SET total = 0 WHERE c_id = 5", analyze: true, dialect: dialect, on: connection)
                #expect(update.plan.nodes.contains { $0.operation == "Update" } && update.wasRolledBack, "\(server) \(update.plan.nodes.map(\.operation))")
                #expect(try await Self.value("SELECT COUNT(*) FROM o WHERE total = 0", session: session, in: database) == "0", "\(server)")
                let insert = try await MySQLExplain.explain("INSERT INTO c VALUES (1000, 1)", analyze: false, dialect: dialect, on: connection)
                #expect(insert.plan.root != nil, "\(server)")
                // Inside an open transaction, a savepoint keeps what came before it.
                _ = try await connection.execute("START TRANSACTION")
                _ = try await connection.execute("UPDATE c SET region = 99 WHERE id = 1")
                let inside = try await MySQLExplain.explain("ANALYZE FORMAT=JSON DELETE FROM o WHERE c_id = 2", analyze: false, dialect: dialect, on: connection)
                #expect(inside.plan.isActual && inside.wasRolledBack && inside.plan.nodes.contains { $0.operation == "Delete" }, "\(server)")
                #expect(try await connection.query("SELECT region FROM c WHERE id = 1").rows.first?.first == "99", "\(server)")
                _ = try await connection.execute("ROLLBACK")
                #expect(try await Self.value("SELECT COUNT(*) FROM o WHERE c_id = 2", session: session, in: database) == "10", "\(server)")
                await connection.close()
            } catch {
                Issue.record("\(server): \(error)")
            }
            _ = try? await session.execute("DROP DATABASE IF EXISTS \(Self.quote(database))", in: "")
            await session.disconnect()
        }
    }

    @Test("Amazon RDS’s mysql.rds_kill_query and mysql.rds_kill, as stand-ins made as root, stop another account’s statement and connection for an account without SUPER, which KILL refuses: catches a KILL the master user can’t send")
    func amazonRDSKills() async throws {
        for server in MariaDBClientLive.servers {
            let root = try await Self.root(server)
            let master = "puggledb_t_rds_\(Self.suffix())"
            func cleanUp() async {
                _ = try? await root.execute("DROP PROCEDURE IF EXISTS mysql.rds_kill", in: "")
                _ = try? await root.execute("DROP PROCEDURE IF EXISTS mysql.rds_kill_query", in: "")
                _ = try? await root.execute("DROP USER IF EXISTS '\(master)'@'%'", in: "")
            }
            do {
                _ = try await root.execute("CREATE PROCEDURE mysql.rds_kill(IN thread BIGINT) SQL SECURITY DEFINER KILL CONNECTION thread", in: "")
                _ = try await root.execute("CREATE PROCEDURE mysql.rds_kill_query(IN thread BIGINT) SQL SECURITY DEFINER KILL QUERY thread", in: "")
                _ = try await root.execute("CREATE USER '\(master)'@'%' IDENTIFIED BY " + MySQLServerAdmin.literal(MariaDBClientLive.password, server: root.server), in: "")
                _ = try await root.execute("GRANT SELECT, PROCESS ON *.* TO '\(master)'@'%'", in: "")
                _ = try await root.execute("GRANT EXECUTE ON PROCEDURE mysql.rds_kill TO '\(master)'@'%'", in: "")
                _ = try await root.execute("GRANT EXECUTE ON PROCEDURE mysql.rds_kill_query TO '\(master)'@'%'", in: "")
                let session = try await MariaDBClientLive.session(server, user: master)
                let victim = try await MariaDBClientLive.session(server)
                let connection = try await victim.openConnection(database: nil)
                let id = try #require(try await connection.query("SELECT CONNECTION_ID()").rows.first?.first.flatMap { $0 }.flatMap { UInt64($0) })
                var rds = session.server
                rds.isAmazonRDS = true

                do {
                    let sleeping = Task { try await connection.query("SELECT SLEEP(20)") }
                    try await Task.sleep(for: .milliseconds(500))
                    try await MySQLServerActivity.killQuery(id, server: rds).apply(session: session)
                    let started = Date()
                    _ = try? await sleeping.value
                    #expect(Date().timeIntervalSince(started) < 10, "\(server)")
                }
                // Without the procedures, KILL is refused, in a sentence that names the privilege it needs.
                do {
                    try await MySQLServerActivity.stop(MySQLProcess(id: id, user: MariaDBClientLive.user), session: session)
                    Issue.record("\(server): KILL worked without SUPER")
                } catch let error as DatabaseError {
                    #expect(error.errorDescription?.contains("CONNECTION ADMIN (or SUPER)") == true, "\(server) \(error)")
                }
                try await MySQLServerActivity.kill(id, server: rds).apply(session: session)
                try await Task.sleep(for: .milliseconds(300))
                let gone = try await Self.value("SELECT COUNT(*) FROM information_schema.PROCESSLIST WHERE ID = \(id)", session: victim)
                #expect(gone == "0", "\(server)")
                await connection.close()
                await victim.disconnect()
                await session.disconnect()
            } catch {
                Issue.record("\(server): \(error)")
            }
            await cleanUp()
            await root.disconnect()
        }
    }
}
