import Foundation
import Testing
@testable import PuggleDBKit

/// MySQL’s administration against every live server the run started, as `admin` (Aurora’s master-user privileges on the
/// Aurora-like servers, a full administrator on the community ones) and as the ordinary account: accounts and grants
/// made, read back and dropped, server status, processes and kills, settings changed and put back where `admin` may
/// (the 1227 path elsewhere), a real deadlock and its locks, top queries, the logs, table maintenance, schema health and
/// the binary log. Every account is named `puggledb_t_adm…` and dropped; tables live in scratch databases.
@Suite("Live: MySQL administration", .enabled(if: MySQLLive.isAvailable), .inTurns, .serialized, .timeLimit(.minutes(5)))
struct LiveMySQLServerAdminTests {
    static let servers = MySQLLive.Server.allCases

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
                let facts = try await MySQLLive.facts(of: server)
                let settings = try await MySQLAccounts.settings(session: session)
                #expect(settings.defaultPlugin == MySQLAuthenticationPlugin(pluginName: facts.defaultPlugin) && !settings.partialRevokes)
                // Only the plug-ins the server has are offered: mysql_native_password where it’s active (8.0, the Aurora-like 8.4).
                #expect(settings.activePlugins == facts.activePlugins)
                #expect(MySQLAccounts.authenticationChoices(server: session.server, settings: settings).contains(.native) == facts.nativePasswordIsActive)
                #expect(MySQLAccounts.hasNativePassword(server: session.server, settings: settings) == facts.nativePasswordIsActive)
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

    @Test("An account, a role, a database, a table, a column, an index and a procedure whose names have a mark after their quotes, backticks, backslashes and wildcards are made, granted, shown, changed, maintained and dropped as named: catches a quote a mark hides, or a wildcard that covers another database", arguments: servers)
    func awkwardNames(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("admin_names", on: server) { session, scratch in
            func scalars(_ text: String) -> [UInt32] { text.unicodeScalars.map(\.value) }
            let mark = "\u{301}", suffix = String(Self.suffix().prefix(6)), info = session.server
            let quotes = "'" + mark + "`" + mark + "\\" + mark + "\"" + mark
            let user = MySQLAccountName(user: "puggledb_t_adm" + quotes + suffix, host: "%")
            let renamed = MySQLAccountName(user: "puggledb_t_adm`" + mark + "'" + mark + suffix, host: "%")
            let role = MySQLAccountName(user: "puggledb_t_admr`" + mark + suffix)
            let password = "Pug" + quotes + suffix
            // Left unescaped, the first one’s `%` covers the second too. (The scratch database’s own name isn’t followed by a
            // backtick: for an account with a role on, SHOW DATABASES also lists a database whose quoted name the granted one’s starts with.)
            let database = scratch + "n`" + mark + "%" + mark, sibling = scratch + "n`" + mark + "other" + mark
            let table = RelationalObjectRef(database: database, schema: "", name: "t" + quotes)
            let column = "c" + quotes, index = "i" + quotes, routine = "p" + quotes
            func quote(_ name: String) -> String { MySQLServerAdmin.quote(name) }
            func cleanUp() async {
                await Self.dropAccounts([user, renamed, role], session: session)
                for name in [database, sibling] { _ = try? await session.execute("DROP DATABASE IF EXISTS \(quote(name))", in: "") }
            }
            do {
                for name in [database, sibling] { _ = try await session.execute("CREATE DATABASE \(quote(name))", in: "") }
                _ = try await session.execute("CREATE TABLE \(MySQLServerAdmin.quote(table)) (id INT PRIMARY KEY, \(quote(column)) INT, KEY \(quote(index)) (\(quote(column))))", in: "")
                _ = try await session.execute("CREATE PROCEDURE \(MySQLServerAdmin.quote(database: database, name: routine))() SELECT 1", in: "")

                // The account and its role, made and read back.
                let settings = try await MySQLAccounts.settings(session: session)
                try await MySQLAccounts.create(MySQLAccountDraft(kind: .role, name: role, authentication: .none, comment: quotes), server: info).apply(session: session)
                let draft = MySQLAccountDraft(name: user, password: password, comment: quotes, roles: [MySQLRoleGrant(role: role)], defaultRoles: [role])
                #expect(MySQLAccounts.problems(draft, server: info).isEmpty)
                let create = MySQLAccounts.create(draft, server: info)
                #expect(!create.redactedScript.contains("Pug") && create.script.contains("Pug"))
                try await create.apply(session: session)
                let created = try #require(try await MySQLAccounts.accounts(session: session).first { scalars($0.name.user) == scalars(user.user) })
                #expect(created.comment.map(scalars) == scalars(quotes) && created.roles.map { scalars($0.role.user) } == [scalars(role.user)])

                // Privileges at each level, read back, shown and parsed as granted.
                let wanted = [
                    MySQLGrant(grantee: user, level: .database(exactly: database, partialRevokes: settings.partialRevokes), privileges: ["SELECT"]),
                    MySQLGrant(grantee: user, level: .table(database: database, table: table.name), privileges: ["INSERT"]),
                    MySQLGrant(grantee: user, level: .column(database: database, table: table.name, column: column), privileges: ["UPDATE"]),
                    MySQLGrant(grantee: user, level: .procedure(database: database, name: routine), privileges: ["EXECUTE"]),
                ]
                func targets(_ grants: [MySQLGrant]) -> Set<[UInt32]> {
                    Set(grants.map { scalars($0.grantee.sqlName + " " + $0.level.onTarget + " " + $0.level.displayName + " " + $0.privileges.joined(separator: ",")) })
                }
                try await MySQLAccounts.grantChanges(for: user, from: [], to: wanted, server: info).apply(session: session)
                let read = try await MySQLAccounts.grants(for: user, session: session)
                #expect(targets(read) == targets(wanted))
                let parsed = MySQLAccounts.parseGrants(try await MySQLAccounts.showGrants(for: user, session: session))
                #expect(parsed.unread.isEmpty && targets(parsed.grants) == targets(wanted), "Unread: \(parsed.unread)")
                #expect(parsed.roles.map { scalars($0.grant.role.user) } == [scalars(role.user)])
                #expect(try await MySQLAccounts.grants(on: wanted[0].level, session: session).map { scalars($0.grantee.user) } == [scalars(user.user)])

                // Signed in with its password, it sees that database and no other.
                let signedIn = try await MySQLConnector(appVersion: "test").connect(MySQLLive.profile(for: server, database: "", user: user.user),
                                                                                    secrets: ConnectionSecrets(password: password))
                let seen = try await signedIn.query("SHOW DATABASES LIKE 'puggledb%'", in: "").rows.compactMap { $0.first ?? nil }.map(scalars)
                #expect(seen == [scalars(database)])
                let me = try await signedIn.query("SELECT CURRENT_USER() AS me", in: "").rows.first?.first ?? nil
                #expect(me.map(scalars) == scalars(user.user + "@%"))
                await signedIn.disconnect()

                // The table’s maintenance, and its index.
                for operation in [MySQLMaintenanceOperation.analyze, .check(.standard), .checksum(extended: true), .updateHistogram(columns: [column], buckets: 8),
                                  .dropHistogram(columns: [column])] {
                    let messages = try await MySQLTableMaintenance.run(operation, tables: [table], session: session)
                    #expect(!messages.isEmpty && !messages.contains(where: \.isError), "\(operation.displayName): \(messages)")
                }
                #expect(try await MySQLSchemaHealth.tableSizes(in: database, session: session).map { scalars($0.table) } == [scalars(table.name)])
                try await MySQLSchemaHealth.dropIndex(index, table: table.name, database: database, server: info).apply(session: session)
                let indexes = try await session.query("SHOW INDEX FROM \(MySQLServerAdmin.quote(table))", in: "").rows.compactMap { $0.count > 2 ? $0[2] : nil }
                #expect(indexes == ["PRIMARY"])

                // Changed, renamed and locked, with another password; then everything taken away and dropped. The procedure’s
                // privilege goes first: MySQL doesn’t rename an account in mysql.procs_priv, where it’s written otherwise.
                try await MySQLAccounts.grantChanges(for: user, from: wanted, to: Array(wanted.dropLast()), server: info).apply(session: session)
                #expect(try await targets(MySQLAccounts.grants(for: user, session: session)) == targets(Array(wanted.dropLast())))
                var edit = MySQLAccountDraft(created)
                edit.name = renamed
                edit.password = "Next" + quotes
                edit.isLocked = true
                edit.comment = nil
                edit.roles = []
                edit.defaultRoles = []
                try await MySQLAccounts.alter(created, to: edit, server: info).apply(session: session)
                let altered = try #require(try await MySQLAccounts.accounts(session: session).first { scalars($0.name.user) == scalars(renamed.user) })
                #expect(altered.isLocked && altered.comment == nil && altered.roles.isEmpty && altered.defaultRoles.isEmpty)
                try await MySQLAccounts.unlock(renamed, server: info).apply(session: session)
                let again = try await MySQLConnector(appVersion: "test").connect(MySQLLive.profile(for: server, database: "", user: renamed.user),
                                                                                 secrets: ConnectionSecrets(password: "Next" + quotes))
                await again.disconnect()
                let kept = try await MySQLAccounts.grants(for: renamed, session: session)
                #expect(kept.count == wanted.count - 1)
                try await MySQLAccounts.grantChanges(for: renamed, from: kept, to: [], server: info).apply(session: session)
                #expect(try await MySQLAccounts.grants(for: renamed, session: session).isEmpty)
                try await MySQLAccounts.expirePassword(renamed, server: info).apply(session: session)
                try await MySQLAccounts.drop(altered).apply(session: session)
                let madeRole = try #require(try await MySQLAccounts.accounts(session: session).first { scalars($0.name.user) == scalars(role.user) })
                #expect(madeRole.isRole && madeRole.comment.map(scalars) == scalars(quotes))
                try await MySQLAccounts.drop(madeRole).apply(session: session)
                let left = try await session.query("SELECT User FROM mysql.user WHERE User LIKE 'puggledb\\_t\\_adm%\(suffix)'", in: "").rows
                #expect(left.isEmpty, "\(left)")
            } catch {
                await cleanUp()
                throw error
            }
            await cleanUp()
        }
    }

    @Test("A user renamed and a user and a role dropped, their names outside ASCII, leave nothing in mysql.procs_priv, and the renamed user keeps its privilege on a procedure after FLUSH PRIVILEGES: catches rows RENAME USER, DROP USER and DROP ROLE leave under the spelling MySQL writes there, and the privilege lost once privileges are flushed", arguments: servers)
    func routinePrivilegesOutsideASCII(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("admin_routines", on: server) { session, database in
            let suffix = Self.suffix(), info = session.server
            let user = MySQLAccountName(user: "puggledb_t_adm_ü\(suffix)"), renamed = MySQLAccountName(user: "puggledb_t_adm_ue\(suffix)")
            let dropped = MySQLAccountName(user: "puggledb_t_adm_é\(suffix)"), role = MySQLAccountName(user: "puggledb_t_admr_ö\(suffix)")
            let procedure = MySQLPrivilegeLevel.procedure(database: database, name: "p")
            func rows() async throws -> [String] {
                try await session.query("SELECT User FROM mysql.procs_priv WHERE Db = '\(database)' ORDER BY User", in: "").rows.compactMap { $0.first ?? nil }
            }
            func cleanUp() async {
                // Both spellings, in case a step failed between the two.
                for name in [user, renamed, dropped, role] {
                    for spelling in [name, MySQLAccountStatements.routineTableSpelling(of: name)].compactMap({ $0 }) {
                        _ = try? await session.execute("DROP USER IF EXISTS \(spelling.sqlName)", in: "")
                    }
                }
            }
            do {
                _ = try await session.execute("CREATE PROCEDURE p() SELECT 1", in: database)
                for name in [user, dropped] {
                    try await MySQLAccounts.create(MySQLAccountDraft(name: name, password: "Pug!\(suffix)"), server: info).apply(session: session)
                }
                try await MySQLAccounts.create(MySQLAccountDraft(kind: .role, name: role, authentication: .none), server: info).apply(session: session)
                for name in [user, dropped, role] {
                    let grant = MySQLGrant(grantee: name, level: procedure, privileges: ["EXECUTE"])
                    try await MySQLAccounts.grantChanges(for: name, from: [], to: [grant], server: info).apply(session: session)
                }
                #expect(try await rows().count == 3)

                // Renamed with its grants as read, and the others dropped, as the Accounts tool does.
                let accounts = try await MySQLAccounts.accounts(session: session)
                let made = try #require(accounts.first { $0.name == user })
                var draft = MySQLAccountDraft(made)
                draft.name = renamed
                #expect(MySQLAccounts.leavesRoutinePrivilegesBehind(user) && !MySQLAccounts.leavesRoutinePrivilegesBehind(renamed))
                let grants = try await MySQLAccounts.grants(for: user, session: session)
                #expect(grants.contains { $0.level == procedure })
                let rename = MySQLAccounts.alter(made, to: draft, server: info, routineGrants: grants, accounts: accounts.map(\.name))
                #expect(rename.statements.count == 3, "\(rename.statements)")
                try await rename.apply(session: session)
                for name in [dropped, role] {
                    let account = try #require(accounts.first { $0.name == name })
                    let drop = MySQLAccounts.drop(account, server: info, accounts: accounts.map(\.name))
                    #expect(drop.statements.count == 2, "\(drop.statements)")
                    try await drop.apply(session: session)
                }
                #expect(try await rows() == [renamed.user])

                // Read again from the tables, the renamed user still may run the procedure.
                _ = try await session.execute("FLUSH PRIVILEGES", in: "")
                #expect(try await MySQLAccounts.grants(for: renamed, session: session).contains { $0.level == procedure && $0.privileges == ["EXECUTE"] })
                let shown = try await MySQLAccounts.showGrants(for: renamed, session: session)
                #expect(shown.contains { $0.contains("EXECUTE ON PROCEDURE") }, "\(shown)")
                #expect(try await rows() == [renamed.user])
            } catch {
                await cleanUp()
                throw error
            }
            await cleanUp()
        }
    }

    // MARK: Status and processes

    @Test("Two status readings make rates, and the process list shows the suite’s own connection with its thread, marked as the session’s, and another session’s not: catches rates that are always nil, a list without details, or a mark that moves with the pooled connection that read the list", arguments: servers)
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
            #expect(mine.user == MySQLLive.user && mine.isOwnConnection && !mine.isSystem)
            #expect(mine.threadID != nil && mine.connectionType == "SSL/TLS")
            let ids = await session.openConnectionIDs
            #expect(Set(processes.filter(\.isOwnConnection).map(\.id)) == Set(ids.map(UInt64.init)))
            #expect(processes.filter(\.isOwnConnection).count >= 2 && MySQLServerActivity.killRefusal(for: mine) != nil)
            let other = try await MySQLLive.session(for: server)
            let theirs = try await other.openConnection(database: "")
            let listed = try await MySQLServerActivity.processes(session: session).first { $0.id == UInt64(theirs.connectionID) }
            #expect(listed.map { !$0.isOwnConnection && MySQLServerActivity.killRefusal(for: $0) == nil } == true)
            await other.disconnect()
            let details = try await MySQLServerActivity.details(of: mine.id, session: session)
            #expect(details.threadID == mine.threadID && !details.connectAttributes.isEmpty)
            await connection.close()
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }

    @Test("An ordinary account reads its own connections, without what it may not read and with a sentence naming it, and its own connection’s details: catches “SELECT command denied” shown raw in Processes", arguments: servers)
    func processesForAnOrdinaryAccount(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server), let limited = try await MySQLLive.limitedSession(for: server) else { return }
        do {
            let connection = try await limited.openConnection(database: "")
            let (processes, limitation) = try await MySQLServerActivity.processList(session: limited)
            #expect(processes.contains { $0.id == UInt64(connection.connectionID) } && processes.allSatisfy { $0.user == MySQLLive.limitedUser }, "\(processes)")
            #expect(limitation?.contains("PROCESS") == true, "\(limitation ?? "")")
            let details = try await MySQLServerActivity.details(of: UInt64(connection.connectionID), session: limited)
            #expect(details.limitations.contains { $0.contains("PROCESS") }, "\(details.limitations)")
            // Settings read too, from SHOW VARIABLES when the Performance Schema’s tables are closed to the account.
            let variables = try await MySQLVariables.variables(session: limited)
            #expect(variables.count > 300 && variables.contains { $0.name == "max_connections" && $0.globalValue != nil })
            // Every other tool reads what the account may, or says in a sentence what it needs: never a raw refusal.
            func sentenceOrData(_ tool: String, _ read: () async throws -> Void) async {
                do {
                    try await read()
                } catch let error as DatabaseError {
                    if case .configuration = error { return }
                    Issue.record("\(tool): \(error)")
                } catch {
                    Issue.record("\(tool) gave a raw error: \(error)")
                }
            }
            await sentenceOrData("Server Status") { _ = try await MySQLServerActivity.sample(session: limited) }
            await sentenceOrData("InnoDB status") { _ = try await MySQLInnoDB.status(session: limited) }
            await sentenceOrData("locks") { _ = try await MySQLInnoDB.locks(session: limited) }
            await sentenceOrData("lock waits") { _ = try await MySQLInnoDB.lockWaits(session: limited) }
            await sentenceOrData("metadata locks") { _ = try await MySQLInnoDB.metadataLocks(session: limited) }
            await sentenceOrData("transactions") { _ = try await MySQLInnoDB.transactions(session: limited) }
            await sentenceOrData("top queries") { _ = try await MySQLTopQueries.digests(orderBy: .count, limit: 5, database: nil, session: limited) }
            await sentenceOrData("log settings") { _ = try await MySQLLogs.settings(session: limited) }
            await sentenceOrData("slow log") { _ = try await MySQLLogs.slowLog(limit: 5, session: limited) }
            await sentenceOrData("general log") { _ = try await MySQLLogs.generalLog(limit: 5, session: limited) }
            await sentenceOrData("error log") { _ = try await MySQLLogs.errorLog(limit: 5, session: limited) }
            await sentenceOrData("binary log status") { _ = try await MySQLReplication.binaryLogStatus(session: limited) }
            await sentenceOrData("binary logs") { _ = try await MySQLReplication.binaryLogs(session: limited) }
            await sentenceOrData("replica channels") { _ = try await MySQLReplication.replicaChannels(session: limited) }
            await sentenceOrData("accounts") { _ = try await MySQLAccounts.accounts(session: limited) }
            await sentenceOrData("account settings") { _ = try await MySQLAccounts.settings(session: limited) }
            await sentenceOrData("table sizes") { _ = try await MySQLSchemaHealth.tableSizes(session: limited) }
            await sentenceOrData("unused indexes") { _ = try await MySQLSchemaHealth.unusedIndexes(in: nil, session: limited) }
            await connection.close()
        } catch {
            await limited.disconnect()
            throw error
        }
        await limited.disconnect()
    }

    @Test("Stopping a statement ends it and keeps the connection, and stopping the connection ends it: catches KILL QUERY that kills the connection, or kills that do nothing", arguments: servers)
    func killsOwnConnections(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        let session = try await MySQLLive.session(for: server)
        // Another session’s: a session’s own connections aren’t stopped from its process list.
        let other = try await MySQLLive.session(for: server)
        do {
            let connection = try await other.openConnection(database: "")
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
            await other.disconnect()
            await session.disconnect()
            throw error
        }
        await other.disconnect()
        await session.disconnect()
    }

    // MARK: Variables

    @Test("Settings read with their sources (on MySQL 9 and later with their scope, type and description), and a SET GLOBAL or SET PERSIST the account may not make comes back as 1227 naming the privilege, never Aurora’s parameter groups on MySQL: catches a raw access-denied error", arguments: servers)
    func variablesAndTheRefusal(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        let facts = try await MySQLLive.facts(of: server)
        let session = try await MySQLLive.session(for: server)
        do {
            let variables = try await MySQLVariables.variables(session: session)
            let maxConnections = try #require(variables.first { $0.name == "max_connections" })
            #expect(maxConnections.globalValue != nil && maxConnections.source != nil)
            let logOutput = try #require(variables.first { $0.name == "log_output" })
            #expect(logOutput.globalValue == facts.logOutput)
            // The Aurora-like servers set log_output in an option file; a fresh install keeps MySQL’s default.
            if server.isAuroraLike {
                #expect(logOutput.path != nil && logOutput.source != .compiled)
            } else {
                #expect(logOutput.source == .compiled)
            }
            if facts.version >= MySQLVersion(major: 9) {
                #expect(maxConnections.scope == "GLOBAL" && maxConnections.dataType != nil && maxConnections.documentation != nil, "\(maxConnections)")
                #expect(variables.first { $0.name == "autocommit" }?.sessionValue != nil)
            } else {
                #expect(maxConnections.scope == nil && maxConnections.dataType == nil && maxConnections.documentation == nil)
            }
            #expect(variables.count > 300)
            #expect(MySQLVariables.editRefusal(for: "max_connections", server: session.server) == nil)
            let connection = try await session.openConnection(database: "")
            let own = try await MySQLVariables.sessionVariables(on: connection)
            #expect(own.contains { $0.name == "autocommit" && $0.sessionValue != nil })
            await connection.close()
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()

        // An account without SYSTEM_VARIABLES_ADMIN: admin on the Aurora-like servers, the ordinary account elsewhere.
        let refused: any MySQLSession
        if facts.adminChangesGlobals {
            guard let limited = try await MySQLLive.limitedSession(for: server) else { return }
            refused = limited
        } else {
            refused = try await MySQLLive.session(for: server)
        }
        do {
            for change in [MySQLVariables.setGlobal("max_connections", to: "151", server: refused.server),
                           MySQLVariables.setPersist("max_connections", to: "151", server: refused.server)] {
                do {
                    try await change.apply(session: refused)
                    Issue.record("\(refused.server.currentUser) shouldn’t be able to change global settings on \(server).")
                } catch let error as MySQLServerAdminChangeError {
                    #expect(error.serverMessage.number == 1227 && error.isPrivilegeError)
                    #expect(error.errorDescription?.contains("SYSTEM_VARIABLES_ADMIN") == true, "\(error.errorDescription ?? "")")
                    #expect(error.errorDescription?.contains("parameter group") == false, "\(error.errorDescription ?? "")")
                }
            }
        } catch {
            await refused.disconnect()
            throw error
        }
        await refused.disconnect()
    }

    /// A server-wide setting no test or server feature reads: it throttles a slow log option that’s off everywhere.
    static let unreadSetting = "log_throttle_queries_not_using_indexes"
    /// A MyISAM setting whose values are ON, OFF and ALL, only ever saved for the next start here (and forgotten again).
    static let unreadChoice = "delay_key_write"

    /// A setting’s global value and the value SET PERSIST saved for it (nil when none is).
    static func globalAndPersisted(_ name: String, session: any MySQLSession) async throws -> (global: String?, persisted: String?) {
        let global = try await session.query("SELECT VARIABLE_VALUE FROM performance_schema.global_variables WHERE VARIABLE_NAME = '\(name)'", in: "")
        let persisted = try await session.query("SELECT VARIABLE_VALUE FROM performance_schema.persisted_variables WHERE VARIABLE_NAME = '\(name)'", in: "")
        return (global.rows.first?.first ?? nil, persisted.rows.first?.first ?? nil)
    }

    @Test("With a full administrator SET GLOBAL, SET PERSIST, SET PERSIST_ONLY and RESET PERSIST apply as written, ON and quoted words included, and the server is left as it was: catches statements a plain MySQL server refuses or reads differently", arguments: servers)
    func changesSettings(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server), try await MySQLLive.facts(of: server).adminChangesGlobals else { return }
        let session = try await MySQLLive.session(for: server)
        let name = Self.unreadSetting
        let choice = Self.unreadChoice
        try await MySQLLive.changingServerSettings {
            let before = try await Self.globalAndPersisted(name, session: session)
            let choiceBefore = try await Self.globalAndPersisted(choice, session: session)
            #expect(before.persisted == nil && choiceBefore.persisted == nil, "Another run left \(name) or \(choice) saved.")
            let original = before.global ?? "0"
            func restore() async {
                _ = try? await session.execute("RESET PERSIST IF EXISTS \(name)", in: "")
                _ = try? await session.execute("RESET PERSIST IF EXISTS \(choice)", in: "")
                _ = try? await session.execute("SET GLOBAL \(name) = \(original)", in: "")
            }
            do {
                let info = session.server
                #expect(MySQLVariables.editRefusal(for: name, server: info) == nil)
                try await MySQLVariables.setGlobal(name, to: "7", server: info).apply(session: session)
                #expect(try await Self.globalAndPersisted(name, session: session) == ("7", nil))
                try await MySQLVariables.setPersist(name, to: "8", server: info).apply(session: session)
                #expect(try await Self.globalAndPersisted(name, session: session) == ("8", "8"))
                let read = try #require(try await MySQLVariables.variables(session: session).first { $0.name == name })
                #expect(read.globalValue == "8" && read.persistedValue == "8" && read.source == .dynamic && read.setUser == MySQLLive.user, "\(read)")
                try await MySQLVariables.setPersistOnly(name, to: "9", server: info).apply(session: session)
                #expect(try await Self.globalAndPersisted(name, session: session) == ("8", "9"), "PERSIST_ONLY leaves the running value")
                try await MySQLVariables.resetPersist(name, server: info).apply(session: session)
                #expect(try await Self.globalAndPersisted(name, session: session) == ("8", nil), "RESET PERSIST forgets only the saved value")
                // ON goes bare and other words quoted, as the server reads them; saved for the next start only, then forgotten.
                let bare = MySQLVariables.setPersistOnly(choice, to: "ON", server: info)
                #expect(bare.statements == ["SET PERSIST_ONLY \(choice) = ON"])
                try await bare.apply(session: session)
                #expect(try await Self.globalAndPersisted(choice, session: session).persisted == "ON")
                let quoted = MySQLVariables.setPersistOnly(choice, to: "ALL", server: info)
                #expect(quoted.statements == ["SET PERSIST_ONLY \(choice) = 'ALL'"])
                try await quoted.apply(session: session)
                #expect(try await Self.globalAndPersisted(choice, session: session).persisted == "ALL")
                try await MySQLVariables.resetPersist(choice, server: info).apply(session: session)
                #expect(try await Self.globalAndPersisted(choice, session: session) == choiceBefore)
            } catch {
                await restore()
                throw error
            }
            await restore()
            #expect(try await Self.globalAndPersisted(name, session: session) == (original, nil))
            #expect(try await Self.globalAndPersisted(choice, session: session) == choiceBefore)
        }
        await session.disconnect()
    }

    @Test("A full administrator stops another account’s statement and then its connection with KILL QUERY and KILL, and that account may not stop admin’s, in a sentence naming CONNECTION_ADMIN: catches a kill that needs Aurora’s procedures on MySQL", arguments: servers)
    func killsAnotherAccountsConnection(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server), try await MySQLLive.facts(of: server).adminChangesGlobals, let limited = try await MySQLLive.limitedSession(for: server)
        else { return }
        let admin = try await MySQLLive.session(for: server)
        do {
            let theirs = try await limited.openConnection(database: "")
            let id = UInt64(theirs.connectionID)
            let sleeper = Task { try await theirs.query("SELECT SLEEP(20) AS slept") }
            var running: MySQLProcess?
            for _ in 0..<50 {
                running = try await MySQLServerActivity.processes(session: admin).first { $0.id == id && ($0.statement ?? "").contains("SLEEP") }
                if running != nil { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            let process = try #require(running)
            #expect(process.user == MySQLLive.limitedUser)
            #expect(MySQLServerActivity.killQuery(id, server: admin.server).statements == ["KILL QUERY \(id)"])
            try await MySQLServerActivity.stopQuery(process, session: admin)
            #expect(try await sleeper.value.rows.first?.first == "1", "SLEEP returns 1 when interrupted.")
            #expect(try await theirs.query("SELECT 2").rows.first?.first == "2")
            #expect(MySQLServerActivity.kill(id, server: admin.server).statements == ["KILL \(id)"])
            try await MySQLServerActivity.stop(process, session: admin)
            await #expect(throws: (any Error).self) { _ = try await theirs.query("SELECT 3") }
            await theirs.close()

            // The ordinary account can’t see admin’s connections, nor stop one.
            let mine = try await admin.openConnection(database: "")
            let adminProcess = MySQLProcess(id: UInt64(mine.connectionID), user: MySQLLive.user)
            await #expect(throws: DatabaseError.configuration(message: MySQLServerActivity.killAdvice(limited.server))) {
                try await MySQLServerActivity.stop(adminProcess, session: limited)
            }
            #expect(MySQLServerActivity.killAdvice(limited.server).contains("CONNECTION_ADMIN"))
            #expect(try await mine.query("SELECT 'alive'").rows.first?.first == "alive")
            await mine.close()
        } catch {
            await admin.disconnect()
            await limited.disconnect()
            throw error
        }
        await admin.disconnect()
        await limited.disconnect()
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

    @Test("Top queries count a statement run in a scratch database; where the slow log goes to a table it catches a slow one with its time, and elsewhere the reason says how to send it there: catches digests or slow log rows read wrongly, or a log that’s off shown as empty", arguments: servers)
    func topQueriesAndSlowLog(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        let facts = try await MySQLLive.facts(of: server)
        try await MySQLLive.withScratchDatabase("admin_queries", on: server) { session, database in
            _ = try await session.execute("CREATE TABLE t (id INT PRIMARY KEY, v INT)", in: database)
            for _ in 0..<3 { _ = try await session.execute("SELECT COUNT(*) FROM t WHERE v > 1", in: database) }
            let digests = try await MySQLTopQueries.digests(orderBy: .count, limit: 50, database: database, session: session)
            let digest = try #require(digests.first { ($0.text ?? "").contains("`t`") && ($0.text ?? "").contains("COUNT") })
            #expect(digest.count >= 3 && digest.totalLatency > 0 && digest.database == database && digest.lastSeen != nil)
            #expect(digest.rowsExamined >= 0 && digest.sampleText?.contains("COUNT") == true)

            let settings = try await MySQLLogs.settings(session: session)
            #expect(settings.slowLogIsOn == facts.slowLog && settings.generalLogIsOn == facts.generalLog)
            #expect(settings.writesToTables == facts.logOutput.uppercased().contains("TABLE"))
            let general = try #require(MySQLLogs.generalLogUnavailableReason(settings: settings, server: session.server))
            #expect(general.hasPrefix("The general query log is off") && general.contains("SET PERSIST general_log = ON") && !general.contains("parameter group"),
                    "\(general)")
            if facts.slowLogInTable {
                #expect(settings.longQueryTime == 1)
                #expect(MySQLLogs.slowLogUnavailableReason(settings: settings, server: session.server) == nil)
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
            } else {
                // A fresh install: off and to a file. The reason says how to have it in a table, in MySQL’s own words.
                let reason = try #require(MySQLLogs.slowLogUnavailableReason(settings: settings, server: session.server))
                #expect(reason.contains("SET PERSIST slow_query_log = ON") && reason.contains("SET PERSIST log_output = 'TABLE'"), "\(reason)")
                #expect(!reason.contains("parameter group") && !reason.contains("Amazon"), "\(reason)")
                let change = MySQLLogs.tableLogging(slowLog: true, settings: settings, server: session.server)
                #expect(change.statements == ["SET PERSIST log_output = 'TABLE'", "SET PERSIST slow_query_log = ON"], "\(change.statements)")
                #expect(change.refusal == nil)
                // The log’s table still reads (empty, or with rows from when the log last went there).
                _ = try await MySQLLogs.slowLog(limit: 5, session: session)
            }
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
