import Foundation
import Testing
@testable import PuggleDBKit

/// MySQL’s administration against the live servers, as `admin` (Aurora’s master-user privileges): accounts and grants
/// made, read back and dropped, server status, processes and kills of the suite’s own connections, the 1227 path for
/// SET GLOBAL, a real deadlock and its locks, top queries, the slow log, table maintenance, schema health and the binary
/// log. Every account is named `puggledb_t_adm…` and dropped; tables live in scratch databases.
@Suite("Live: MySQL administration", .enabled(if: MySQLLive.isAvailable || MySQLLive.is84Available), .serialized, .timeLimit(.minutes(5)))
struct LiveMySQLServerAdminTests {
    static let servers: [MySQLLive.Server] = [.mysql80, .mysql84]

    /// A random suffix for account names.
    static func suffix() -> String {
        String(format: "%08x", UInt32.random(in: 0...UInt32.max))
    }

    /// Drops accounts this suite made, ignoring those already gone.
    static func dropAccounts(_ names: [MySQLAccountName], session: any MySQLSession) async {
        for name in names where name.user.hasPrefix("puggledb_t_adm") {
            _ = try? await session.execute("DROP USER IF EXISTS \(name.sqlName)", in: "")
        }
    }

    // MARK: Accounts

    @Test("Accounts and their grants at every level go in, read back as written, match SHOW GRANTS, change and drop: catches statements the server reads differently from the model", arguments: servers)
    func accountsRoundTrip(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("admin_accounts", on: server) { session, database in
            let suffix = Self.suffix()
            let user = MySQLAccountName(user: "puggledb_t_adm_\(suffix)")
            let renamed = MySQLAccountName(user: "puggledb_t_adn_\(suffix)", host: "localhost")
            let role = MySQLAccountName(user: "puggledb_t_admr_\(suffix)")
            let password = "Pug'Test\\\(suffix)!"
            do {
                _ = try await session.execute("CREATE TABLE t (id INT PRIMARY KEY, v INT)", in: database)
                _ = try await session.execute("CREATE PROCEDURE p() SELECT 1", in: database)
                let info = session.server
                let settings = try await MySQLAccounts.settings(session: session)
                #expect(settings.defaultPlugin == (server == .mysql84 ? .cachingSHA2 : .native) && !settings.partialRevokes)
                let dynamicPrivileges = try await MySQLAccounts.dynamicPrivileges(session: session)
                #expect(dynamicPrivileges.contains { $0.name == "CONNECTION_ADMIN" })
                #expect(!dynamicPrivileges.contains { MySQLPrivileges.staticPrivileges.contains($0.name) || !$0.name.contains("_") })

                try await MySQLAccounts.create(MySQLAccountDraft(kind: .role, name: role, authentication: .none), server: info).apply(session: session)
                let draft = MySQLAccountDraft(name: user, authentication: .password(.cachingSHA2), password: password,
                                              passwordOptions: MySQLPasswordOptions(lifetime: .days(90), history: 3, reuseIntervalDays: 10, requiresCurrent: .optional,
                                                                                    failedLoginAttempts: 4, lockTime: .days(1)),
                                              limits: MySQLResourceLimits(queriesPerHour: 500, userConnections: 3), tls: .ssl, comment: "PuggleDB test",
                                              roles: [MySQLRoleGrant(role: role)], defaultRoles: [role])
                #expect(MySQLAccounts.problems(draft, server: info).isEmpty)
                try await MySQLAccounts.create(draft, server: info).apply(session: session)

                var accounts = try await MySQLAccounts.accounts(session: session)
                let created = try #require(accounts.first { $0.name == user })
                #expect(!created.isRole && created.plugin == .cachingSHA2 && created.hasPassword && !created.isLocked)
                #expect(created.passwordOptions == draft.passwordOptions)
                #expect(created.limits == draft.limits && created.tls == .ssl && created.comment == "PuggleDB test")
                #expect(created.roles == [MySQLRoleGrant(role: role)] && created.defaultRoles == [role])
                let madeRole = try #require(accounts.first { $0.name == role })
                #expect(madeRole.isRole && madeRole.members == [user])

                // The password, with a quote and a backslash, signs in as typed.
                let profile = MySQLLive.profile(for: server, database: "", user: user.user)
                let signedIn = try await MySQLConnector(appVersion: "test").connect(profile, secrets: ConnectionSecrets(password: password))
                #expect(try await signedIn.query("SELECT CURRENT_USER() AS me", in: "").rows.first?.first == "\(user.user)@%")
                await signedIn.disconnect()

                // Grants at every level.
                let dynamic = "CONNECTION_ADMIN"
                let databaseLevel = MySQLPrivilegeLevel.database(exactly: database, partialRevokes: settings.partialRevokes)
                let wanted = [
                    MySQLGrant(grantee: user, level: .global, privileges: ["PROCESS"]),
                    MySQLGrant(grantee: user, level: .global, privileges: [dynamic]),
                    MySQLGrant(grantee: user, level: databaseLevel, privileges: ["SELECT", "INSERT"], withGrantOption: true),
                    MySQLGrant(grantee: user, level: .table(database: database, table: "t"), privileges: ["UPDATE"]),
                    MySQLGrant(grantee: user, level: .column(database: database, table: "t", column: "v"), privileges: ["SELECT"]),
                    MySQLGrant(grantee: user, level: .procedure(database: database, name: "p"), privileges: ["EXECUTE"]),
                ]
                #expect(MySQLAccounts.grantProblems(for: user, from: [], to: wanted, server: info).isEmpty)
                try await MySQLAccounts.grantChanges(for: user, from: [], to: wanted, server: info).apply(session: session)
                func stripped(_ grants: [MySQLGrant]) -> Set<MySQLGrant> {
                    Set(MySQLAccountStatements.normalized(grants).map { grant in
                        var grant = grant
                        grant.grantor = nil
                        return grant
                    })
                }
                let read = try await MySQLAccounts.grants(for: user, session: session)
                #expect(stripped(read) == stripped(wanted))
                let shown = try await MySQLAccounts.showGrants(for: user, session: session)
                let parsed = MySQLAccounts.parseGrants(shown)
                #expect(parsed.unread.isEmpty, "Unread: \(parsed.unread)")
                #expect(stripped(parsed.grants) == stripped(wanted))
                #expect(parsed.roles.map(\.grant) == [MySQLRoleGrant(role: role)])
                #expect(try await MySQLAccounts.grants(on: databaseLevel, session: session).map(\.grantee) == [user])
                let effective = try await MySQLAccounts.effectiveGrants(for: created, session: session)
                #expect(effective.unread.isEmpty)

                // Taking INSERT and the grant option away, adding DELETE on the table, and the dynamic privilege’s option.
                let changed = [
                    MySQLGrant(grantee: user, level: .global, privileges: ["PROCESS"]),
                    MySQLGrant(grantee: user, level: .global, privileges: [dynamic], withGrantOption: true),
                    MySQLGrant(grantee: user, level: databaseLevel, privileges: ["SELECT"]),
                    MySQLGrant(grantee: user, level: .table(database: database, table: "t"), privileges: ["UPDATE", "DELETE"]),
                    MySQLGrant(grantee: user, level: .column(database: database, table: "t", column: "v"), privileges: ["SELECT"]),
                ]
                try await MySQLAccounts.grantChanges(for: user, from: read, to: changed, server: info).apply(session: session)
                #expect(stripped(try await MySQLAccounts.grants(for: user, session: session)) == stripped(changed))

                // Locking, a new password, limits and a rename in one go; then unlocking.
                var edit = MySQLAccountDraft(created)
                edit.name = renamed
                edit.isLocked = true
                edit.password = "Next-\(suffix)"
                edit.limits = MySQLResourceLimits()
                edit.comment = nil
                #expect(MySQLAccounts.problems(edit, existing: created, server: info).isEmpty)
                try await MySQLAccounts.alter(created, to: edit, server: info).apply(session: session)
                accounts = try await MySQLAccounts.accounts(session: session)
                let altered = try #require(accounts.first { $0.name == renamed })
                #expect(altered.isLocked && altered.limits.isUnlimited && altered.comment == nil && altered.roles == [MySQLRoleGrant(role: role)])
                #expect(!accounts.contains { $0.name == user })
                try await MySQLAccounts.unlock(renamed, server: info).apply(session: session)
                try await MySQLAccounts.expirePassword(renamed, server: info).apply(session: session)
                accounts = try await MySQLAccounts.accounts(session: session)
                let unlocked = try #require(accounts.first { $0.name == renamed })
                #expect(!unlocked.isLocked && unlocked.isPasswordExpired)

                try await MySQLAccounts.drop(unlocked).apply(session: session)
                try await MySQLAccounts.drop(madeRole).apply(session: session)
                accounts = try await MySQLAccounts.accounts(session: session)
                #expect(!accounts.contains { $0.name == renamed || $0.name == role })
            } catch {
                await Self.dropAccounts([user, renamed, role], session: session)
                throw error
            }
            await Self.dropAccounts([user, renamed, role], session: session)
        }
    }

    // MARK: Status and processes

    @Test("Two status readings make rates, and the process list shows the suite’s own connection with its thread: catches rates that are always nil or a list without details", arguments: servers)
    func statusAndProcesses(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        let session = try await MySQLLive.session(for: server)
        do {
            let first = try await MySQLServerActivity.sample(session: session)
            try await Task.sleep(for: .milliseconds(1_100))
            let second = try await MySQLServerActivity.sample(session: session)
            let rates = try #require(MySQLServerActivity.rates(from: first, to: second))
            #expect(rates.queriesPerSecond > 0 && rates.threadsConnected >= 1 && rates.interval > 1)
            #expect((first.uptime ?? 0) > 0 && (first.maxConnections ?? 0) > 0 && (first.bufferPoolBytes ?? 0) > 0)
            #expect(rates.connectionsUsedPercent != nil)
            #expect(first.auroraValues.isEmpty)

            let connection = try await session.openConnection(database: "")
            let processes = try await MySQLServerActivity.processes(session: session)
            let mine = try #require(processes.first { $0.id == UInt64(connection.connectionID) })
            #expect(mine.user == MySQLLive.user && !mine.isOwnConnection && !mine.isSystem)
            #expect(mine.threadID != nil && mine.connectionType == "SSL/TLS")
            let own = try #require(processes.first { $0.isOwnConnection })
            #expect(MySQLServerActivity.killRefusal(for: own) != nil)
            let details = try await MySQLServerActivity.details(of: mine.id, session: session)
            #expect(details.threadID == mine.threadID && !details.connectAttributes.isEmpty)
            await connection.close()
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }

    @Test("Stopping a statement ends it and keeps the connection, and stopping the connection ends it: catches KILL QUERY that kills the connection, or kills that do nothing", arguments: servers)
    func killsOwnConnections(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        let session = try await MySQLLive.session(for: server)
        do {
            let connection = try await session.openConnection(database: "")
            let id = UInt64(connection.connectionID)
            let sleeper = Task { try await connection.query("SELECT SLEEP(20) AS slept") }
            var running: MySQLProcess?
            for _ in 0..<50 {
                running = try await MySQLServerActivity.processes(session: session).first { $0.id == id && ($0.statement ?? "").contains("SLEEP") }
                if running != nil { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            let process = try #require(running)
            let started = Date()
            try await MySQLServerActivity.stopQuery(process, session: session)
            let slept = try await sleeper.value
            #expect(slept.rows.first?.first == "1", "SLEEP returns 1 when interrupted.")
            #expect(Date().timeIntervalSince(started) < 10)
            #expect(try await connection.query("SELECT 2 AS still").rows.first?.first == "2")

            try await MySQLServerActivity.stop(process, session: session)
            await #expect(throws: (any Error).self) {
                _ = try await connection.query("SELECT 3")
            }
            await connection.close()
            var gone = false
            for _ in 0..<30 {
                gone = try await !MySQLServerActivity.processes(session: session).contains { $0.id == id }
                if gone { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(gone)
            await #expect(throws: DatabaseError.configuration(message: "Connection \(id) has already ended.")) {
                try await MySQLServerActivity.stop(process, session: session)
            }
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }

    // MARK: Variables

    @Test("Settings read with their sources, and SET GLOBAL comes back as 1227 with the parameter-group sentence: catches Aurora’s master user shown a raw access-denied error", arguments: servers)
    func variablesAndTheRefusal(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        let session = try await MySQLLive.session(for: server)
        do {
            let variables = try await MySQLVariables.variables(session: session)
            let maxConnections = try #require(variables.first { $0.name == "max_connections" })
            #expect(maxConnections.globalValue != nil && maxConnections.source != nil)
            let logOutput = try #require(variables.first { $0.name == "log_output" })
            #expect(logOutput.globalValue == "TABLE" && logOutput.path != nil, "The test servers set log_output in an option file.")
            if maxConnections.scope != nil { #expect(maxConnections.scope == "GLOBAL" && maxConnections.documentation != nil) }
            #expect(variables.count > 300)
            #expect(MySQLVariables.editRefusal(for: "max_connections", server: session.server) == nil)

            for change in [MySQLVariables.setGlobal("max_connections", to: "151", server: session.server),
                           MySQLVariables.setPersist("max_connections", to: "151", server: session.server)] {
                do {
                    try await change.apply(session: session)
                    Issue.record("admin shouldn’t be able to change global settings.")
                } catch let error as MySQLServerAdminChangeError {
                    #expect(error.serverMessage.number == 1227 && error.isPrivilegeError)
                    #expect(error.errorDescription?.contains("SYSTEM_VARIABLES_ADMIN") == true)
                    #expect(error.errorDescription?.contains("DB parameter group") == true)
                }
            }
            let connection = try await session.openConnection(database: "")
            let own = try await MySQLVariables.sessionVariables(on: connection)
            #expect(own.contains { $0.name == "autocommit" && $0.sessionValue != nil })
            await connection.close()
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }

    // MARK: InnoDB

    @Test("A deadlock caused in a scratch database shows as a lock wait first, then in InnoDB’s status with both transactions: catches a status parser that misses the deadlock", arguments: servers)
    func deadlock(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("admin_innodb", on: server) { session, database in
            _ = try await session.execute("CREATE TABLE t (id INT PRIMARY KEY, v INT) ENGINE=InnoDB", in: database)
            _ = try await session.execute("INSERT INTO t VALUES (1, 0), (2, 0)", in: database)
            let a = try await session.openConnection(database: database)
            let b = try await session.openConnection(database: database)
            do {
                _ = try await a.execute("START TRANSACTION")
                _ = try await a.execute("UPDATE t SET v = 1 WHERE id = 1")
                _ = try await b.execute("START TRANSACTION")
                _ = try await b.execute("UPDATE t SET v = 2 WHERE id = 2")
                let blocked = Task { try await a.execute("UPDATE t SET v = 1 WHERE id = 2") }
                var waits: [MySQLLockWait] = []
                for _ in 0..<100 {
                    waits = try await MySQLInnoDB.lockWaits(session: session).filter { $0.database == database }
                    if !waits.isEmpty { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                let wait = try #require(waits.first)
                #expect(wait.waitingProcessID == UInt64(a.connectionID) && wait.blockingProcessID == UInt64(b.connectionID))
                #expect(wait.table == "t" && wait.index == "PRIMARY" && wait.lockType == "RECORD")
                #expect(wait.waitingQuery?.contains("UPDATE t SET v = 1") == true)
                let locks = try await MySQLInnoDB.locks(session: session).filter { $0.database == database }
                #expect(locks.contains { !$0.isGranted && $0.processID == UInt64(a.connectionID) })
                #expect(locks.contains { $0.isGranted && $0.processID == UInt64(b.connectionID) && $0.lockType == "RECORD" })
                // INNODB_TRX is a copy InnoDB refreshes only after a tenth of a second without readers.
                var transactions: [MySQLTransactionInfo] = []
                for _ in 0..<40 {
                    try await Task.sleep(for: .milliseconds(150))
                    transactions = try await MySQLInnoDB.transactions(session: session)
                    if transactions.contains(where: { $0.processID == UInt64(a.connectionID) && $0.state == "LOCK WAIT" }) { break }
                }
                #expect(transactions.contains { $0.processID == UInt64(a.connectionID) && $0.state == "LOCK WAIT" }, "\(transactions)")
                let metadata = try await MySQLInnoDB.metadataLocks(session: session).filter { $0.database == database && $0.name == "t" }
                #expect(metadata.contains { $0.processID == UInt64(b.connectionID) && $0.isGranted })
                try await Task.sleep(for: .milliseconds(150))
                let details = try await MySQLServerActivity.details(of: UInt64(a.connectionID), session: session)
                #expect(details.transaction?.state == "LOCK WAIT" && details.locks.contains { !$0.isGranted }, "\(details)")

                var deadlocks = 0
                do {
                    _ = try await b.execute("UPDATE t SET v = 2 WHERE id = 1")
                } catch where MySQLServerAdmin.number(of: error) == 1213 {
                    deadlocks += 1
                }
                do {
                    _ = try await blocked.value
                } catch where MySQLServerAdmin.number(of: error) == 1213 {
                    deadlocks += 1
                }
                #expect(deadlocks == 1)
                _ = try? await a.execute("ROLLBACK")
                _ = try? await b.execute("ROLLBACK")
            } catch {
                await a.close()
                await b.close()
                throw error
            }
            await a.close()
            await b.close()

            let status = try await MySQLInnoDB.status(session: session)
            #expect(status.section("TRANSACTIONS") != nil && status.section("BUFFER POOL AND MEMORY") != nil)
            #expect(status.historyListLength != nil && (status.bufferPoolPages ?? 0) > 0 && status.logSequenceNumber != nil)
            let deadlock = try #require(status.latestDeadlock)
            #expect(deadlock.transactions.count == 2 && deadlock.rolledBackTransaction != nil && deadlock.victim != nil)
            let tables = deadlock.transactions.flatMap { $0.holds + $0.waitsFor }.compactMap(\.table)
            #expect(tables.contains("\(database).t"), "Tables: \(tables)")
            #expect(Set(deadlock.transactions.compactMap(\.processID)) == [UInt64(a.connectionID), UInt64(b.connectionID)])
            #expect(deadlock.transactions.allSatisfy { $0.query?.contains("UPDATE t SET") == true })
        }
    }

    // MARK: Statements and logs

    @Test("Top queries count a statement run in a scratch database, and the slow log catches a slow one with its time: catches digests or slow log rows read wrongly", arguments: servers)
    func topQueriesAndSlowLog(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("admin_queries", on: server) { session, database in
            _ = try await session.execute("CREATE TABLE t (id INT PRIMARY KEY, v INT)", in: database)
            for _ in 0..<3 { _ = try await session.execute("SELECT COUNT(*) FROM t WHERE v > 1", in: database) }
            let digests = try await MySQLTopQueries.digests(orderBy: .count, limit: 50, database: database, session: session)
            let digest = try #require(digests.first { ($0.text ?? "").contains("`t`") && ($0.text ?? "").contains("COUNT") })
            #expect(digest.count >= 3 && digest.totalLatency > 0 && digest.database == database && digest.lastSeen != nil)
            #expect(digest.rowsExamined >= 0 && digest.sampleText?.contains("COUNT") == true)

            let settings = try await MySQLLogs.settings(session: session)
            #expect(settings.writesToTables && settings.slowLogIsOn && !settings.generalLogIsOn && settings.longQueryTime == 1)
            #expect(MySQLLogs.slowLogUnavailableReason(settings: settings, server: session.server) == nil)
            #expect(MySQLLogs.generalLogUnavailableReason(settings: settings, server: session.server)?.hasPrefix("The general query log is off.") == true)
            let started = Date().addingTimeInterval(-2)
            _ = try await session.execute("SELECT SLEEP(1.2) AS slow", in: database)
            var entry: MySQLSlowLogEntry?
            for _ in 0..<20 {
                entry = try await MySQLLogs.slowLog(limit: 50, since: started, session: session).first { $0.sql.contains("SLEEP(1.2)") }
                if entry != nil { break }
                try await Task.sleep(for: .milliseconds(200))
            }
            let slow = try #require(entry)
            #expect(slow.queryTime >= 1.1 && slow.queryTime < 30 && slow.database == database && slow.processID != nil)
            #expect(slow.userHost.contains(MySQLLive.user) && (slow.start.map { $0 >= started } ?? false))
            let errors = try await MySQLLogs.errorLog(limit: 20, session: session)
            #expect(!errors.isEmpty && errors.allSatisfy { $0.time != nil })
            await #expect(throws: DatabaseError.self) {
                _ = try await MySQLReplication.auroraConfiguration(session: session)
            }
        }
    }

    // MARK: Maintenance and health

    @Test("Maintenance statements run on scratch tables and report per table, and health finds the keyless table, the redundant index and AUTO_INCREMENT use: catches messages or findings read wrongly", arguments: servers)
    func maintenanceAndHealth(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("admin_health", on: server) { session, database in
            _ = try await session.execute("CREATE TABLE keyless (a INT, b INT, KEY ab (a, b), KEY a_only (a))", in: database)
            _ = try await session.execute("INSERT INTO keyless VALUES (1, 1), (2, 2), (3, 3)", in: database)
            _ = try await session.execute("CREATE TABLE counter (id TINYINT UNSIGNED AUTO_INCREMENT PRIMARY KEY, v INT)", in: database)
            _ = try await session.execute("INSERT INTO counter (v) VALUES (1), (2), (3)", in: database)
            let tables = [RelationalObjectRef(database: database, schema: "", name: "keyless"), RelationalObjectRef(database: database, schema: "", name: "counter")]

            let analyzed = try await MySQLTableMaintenance.run(.analyze, tables: tables, session: session)
            #expect(analyzed.count == 2 && analyzed.allSatisfy { !$0.isError && $0.operation == "analyze" })
            let optimized = try await MySQLTableMaintenance.run(.optimize, tables: [tables[1]], session: session)
            #expect(optimized.contains { $0.text.contains("recreate + analyze") } && !optimized.contains { $0.isError })
            let checked = try await MySQLTableMaintenance.run(.check(.extended), tables: tables, session: session)
            #expect(checked.filter { $0.type == "status" }.allSatisfy { $0.text == "OK" } && !checked.contains { $0.isError })
            let checksums = try await MySQLTableMaintenance.run(.checksum(extended: true), tables: tables, session: session)
            #expect(checksums.count == 2 && checksums.allSatisfy { $0.checksum != nil })
            let histogram = try await MySQLTableMaintenance.run(.updateHistogram(columns: ["v"], buckets: 16), tables: [tables[1]], session: session)
            #expect(histogram.contains { $0.text.contains("Histogram statistics created") })
            let dropped = try await MySQLTableMaintenance.run(.dropHistogram(columns: ["v"]), tables: [tables[1]], session: session)
            #expect(dropped.contains { $0.text.contains("Histogram statistics removed") })
            let missing = try await MySQLTableMaintenance.run(.check(.standard), tables: [RelationalObjectRef(database: database, schema: "", name: "nope")],
                                                              session: session)
            #expect(missing.contains { $0.isError })

            let keyless = try await MySQLSchemaHealth.tablesWithoutPrimaryKey(in: database, session: session)
            #expect(keyless.map(\.table) == ["keyless"] && keyless.first?.hasUniqueNotNullKey == false)
            let redundant = try await MySQLSchemaHealth.redundantIndexes(in: database, session: session)
            #expect(redundant.contains { $0.table == "keyless" && $0.index == "a_only" && $0.dominantIndex == "ab" })
            _ = try await MySQLSchemaHealth.unusedIndexes(in: database, session: session)
            let sizes = try await MySQLSchemaHealth.tableSizes(in: database, fresh: true, session: session)
            #expect(Set(sizes.map(\.table)) == ["keyless", "counter"] && sizes.allSatisfy { $0.dataBytes > 0 && $0.engine == "InnoDB" })
            let usage = try await MySQLSchemaHealth.autoIncrementUsage(in: database, fresh: true, session: session)
            let counter = try #require(usage.first { $0.table == "counter" })
            #expect(counter.maximum == 255 && counter.nextValue == 4 && counter.isUnsigned && counter.dataType == "tinyint")
            let everything = try await MySQLSchemaHealth.tableSizes(session: session)
            #expect(!everything.contains { MySQLServerAdmin.systemDatabases.contains($0.database) })
        }
    }

    // MARK: Replication

    @Test("The binary log reads as the server has it: on with its file, position and files, or off with none (Aurora’s default), and no replica channels: catches 8.4 refusing SHOW MASTER STATUS", arguments: servers)
    func binaryLog(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        let session = try await MySQLLive.session(for: server)
        do {
            let logBin = try await session.query("SELECT @@log_bin", in: "").rows.first?.first ?? nil
            let status = try await MySQLReplication.binaryLogStatus(session: session)
            let files = try await MySQLReplication.binaryLogs(session: session)
            if logBin == "1" {
                #expect(status.isOn && status.currentFile != nil && status.currentPosition != nil && status.serverUUID != nil)
                #expect(!files.isEmpty && files.contains { $0.name == status.currentFile })
            } else {
                #expect(!status.isOn && status.currentFile == nil)
                #expect(files.isEmpty)
            }
            #expect(try await MySQLReplication.replicaChannels(session: session).isEmpty)
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }
}
