import Foundation
import Testing
@testable import PuggleDBKit

/// MariaDB’s accounts against the live servers, as `admin`: a role and a user made, granted, read back, changed and
/// dropped with the statements PuggleDB writes; privileges read from `mysql.global_priv`’s bits checked against the
/// server’s own list. Accounts are named `puggledb_t_adm…`; the scratch database `puggledb_t_acc…` is dropped after.
@Suite("Live: MariaDB accounts", .enabled(if: MariaDBClientLive.hasServers), .serialized, .timeLimit(.minutes(5)))
struct LiveMariaDBAccountTests {
    static func suffix() -> String { String(format: "%06x", UInt32.random(in: 0...0xFFFFFF)) }

    @Test("A role and a user go in with MariaDB’s statements, read back as written, grant at every level, match SHOW GRANTS and the server’s privilege list, change and drop: catches statements MariaDB reads differently from the model")
    func accountsRoundTrip() async throws {
        for server in MariaDBClientLive.servers {
            let session = try await MariaDBClientLive.session(server)
            let suffix = Self.suffix()
            let database = "puggledb_t_acc_\(suffix)"
            let role = MySQLAccountName(user: "puggledb_t_admr_\(suffix)", host: "")
            let user = MySQLAccountName(user: "puggledb_t_adm_\(suffix)", host: "%")
            func cleanUp() async {
                _ = try? await session.execute("DROP USER IF EXISTS \(user.sqlName)", in: "")
                _ = try? await session.execute("DROP ROLE IF EXISTS \(MySQLServerAdmin.quote(role.user))", in: "")
                _ = try? await session.execute("DROP DATABASE IF EXISTS \(MySQLServerAdmin.quote(database))", in: "")
            }
            do {
                let info = session.server
                _ = try await session.execute("CREATE DATABASE \(MySQLServerAdmin.quote(database))", in: "")
                _ = try await session.execute("CREATE TABLE t (id INT PRIMARY KEY, v INT) WITH SYSTEM VERSIONING", in: database)
                _ = try await session.execute("CREATE PROCEDURE p() SELECT 1", in: database)
                let settings = try await MySQLAccounts.settings(session: session)
                #expect(settings.defaultPlugin == .native && settings.maxPasswordErrors == nil && settings.activePlugins?.contains("ed25519") == true, "\(server)")
                #expect(try await MySQLAccounts.dynamicPrivileges(session: session).isEmpty)

                try await MySQLAccounts.create(MySQLAccountDraft(kind: .role, name: role, authentication: .none), server: info).apply(session: session)
                var draft = MySQLAccountDraft(name: user, authentication: .password(.ed25519), password: "Pug'Test\\\(suffix)!",
                                              passwordOptions: MySQLPasswordOptions(lifetime: .days(90)),
                                              limits: MySQLResourceLimits(queriesPerHour: 500, statementSeconds: 2.5), tls: .ssl, isLocked: true,
                                              roles: [MySQLRoleGrant(role: role, withAdminOption: true)], defaultRoles: [role])
                #expect(MySQLAccounts.problems(draft, server: info, settings: settings).isEmpty, "\(server)")
                try await MySQLAccounts.create(draft, server: info).apply(session: session)

                var accounts = try await MySQLAccounts.accounts(session: session)
                let made = try #require(accounts.first { $0.name == user })
                #expect(made.plugin == .ed25519 && made.hasPassword && made.isLocked && !made.isPasswordExpired && made.tls == .ssl, "\(server)")
                #expect(made.passwordOptions.lifetime == .days(90) && made.limits == draft.limits, "\(server) \(made.limits)")
                #expect(made.roles == [MySQLRoleGrant(role: role, withAdminOption: true)] && made.defaultRoles == [role], "\(server)")
                let madeRole = try #require(accounts.first { $0.name == role })
                #expect(madeRole.isRole && madeRole.members.contains(user), "\(server)")
                #expect(accounts.first { $0.name.user == "mariadb.sys" }?.reservation == .mariaDB, "\(server)")

                // Grants at every level, written for the role and read back from the privilege tables and SHOW GRANTS.
                let wanted = [
                    MySQLGrant(grantee: role, level: .global, privileges: ["PROCESS", "BINLOG MONITOR", "CONNECTION ADMIN", "SLAVE MONITOR"]),
                    MySQLGrant(grantee: role, level: .database(database), privileges: ["SELECT", "DELETE HISTORY"], withGrantOption: true),
                    MySQLGrant(grantee: role, level: .table(database: database, table: "t"), privileges: ["INSERT", "DELETE HISTORY"]),
                    MySQLGrant(grantee: role, level: .column(database: database, table: "t", column: "v"), privileges: ["UPDATE"]),
                    MySQLGrant(grantee: role, level: .procedure(database: database, name: "p"), privileges: ["EXECUTE"]),
                ]
                #expect(MySQLAccounts.grantProblems(for: role, from: [], to: wanted, server: info).isEmpty)
                try await MySQLAccounts.grantChanges(for: role, from: [], to: wanted, server: info).apply(session: session)
                let read = try await MySQLAccounts.grants(for: role, session: session)
                #expect(Set(read.map { MySQLGrant(grantee: $0.grantee, level: $0.level, privileges: $0.privileges, withGrantOption: $0.withGrantOption) }) == Set(wanted),
                        "\(server) \(read)")
                let shown = try await MySQLAccounts.showGrants(for: role, session: session)
                let parsed = MySQLAccounts.parseGrants(shown, server: info)
                #expect(parsed.unread.isEmpty && Set(parsed.grants) == Set(wanted), "\(server) \(shown)")
                #expect(Set(try await MySQLAccounts.grants(on: .database(database), session: session)) == [wanted[1]], "\(server)")

                // The bits read as the server lists the user’s privileges itself.
                _ = try await session.execute("GRANT RELOAD, SET USER, READ_ONLY ADMIN, REPLICATION MASTER ADMIN, BINLOG REPLAY, DELETE HISTORY ON *.* TO \(user.sqlName)", in: "")
                let own = try await MySQLAccounts.grants(for: user, session: session).first { $0.level == .global }?.privileges ?? []
                let listed = try await session.query("SELECT PRIVILEGE_TYPE FROM information_schema.USER_PRIVILEGES WHERE GRANTEE = "
                    + MySQLServerAdmin.literal("'\(user.user)'@'%'", server: info), in: "").rows.compactMap { $0.first ?? nil }
                #expect(Set(own) == Set(listed) && own.count == 6, "\(server) \(own) \(listed)")

                // SHOW GRANTS without hashes, and the role’s privileges folded in.
                let userLines = try await MySQLAccounts.showGrants(for: user, using: [role], session: session)
                #expect(!userLines.contains { $0.contains("IDENTIFIED") } && userLines.contains { $0.hasPrefix("SET DEFAULT ROLE") }, "\(server) \(userLines)")
                let effective = try await MySQLAccounts.effectiveGrants(for: made, session: session)
                #expect(effective.grants.contains { $0.grantee == user && $0.level == .database(database) && $0.privileges == ["SELECT", "DELETE HISTORY"] }, "\(server)")
                #expect(effective.roles.map(\.grant.role) == [role], "\(server)")

                // Changed: the admin option and default role go, the limit and lock change.
                accounts = try await MySQLAccounts.accounts(session: session)
                let current = try #require(accounts.first { $0.name == user })
                draft = MySQLAccountDraft(current)
                draft.roles = [MySQLRoleGrant(role: role)]
                draft.defaultRoles = []
                draft.limits.statementSeconds = 0
                draft.isLocked = false
                draft.passwordOptions.lifetime = .never
                try await MySQLAccounts.alter(current, to: draft, server: info).apply(session: session)
                let changed = try #require(try await MySQLAccounts.accounts(session: session).first { $0.name == user })
                #expect(changed.roles == [MySQLRoleGrant(role: role)] && changed.defaultRoles.isEmpty && !changed.isLocked, "\(server)")
                #expect(changed.limits == MySQLResourceLimits(queriesPerHour: 500) && changed.passwordOptions.lifetime == .never, "\(server)")
                try await MySQLAccounts.expirePassword(user, server: info).apply(session: session)
                #expect(try await MySQLAccounts.accounts(session: session).first { $0.name == user }?.isPasswordExpired == true, "\(server)")

                // Dropped with the statements PuggleDB writes.
                let all = try await MySQLAccounts.accounts(session: session)
                try await MySQLAccounts.drop(changed, server: info, accounts: all.map(\.name)).apply(session: session)
                try await MySQLAccounts.drop(try #require(all.first { $0.name == role }), server: info, accounts: all.map(\.name)).apply(session: session)
                let after = try await MySQLAccounts.accounts(session: session)
                #expect(!after.contains { $0.name == user || $0.name == role }, "\(server)")
            } catch {
                Issue.record("\(server): \(error)")
            }
            await cleanUp()
            await session.disconnect()
        }
    }

    @Test("A user whose name isn’t ASCII keeps routine privileges under a misspelling that DROP USER leaves, and the drop PuggleDB writes removes it: catches rows left in mysql.procs_priv")
    func routinePrivilegesOutsideASCII() async throws {
        for server in MariaDBClientLive.servers {
            let session = try await MariaDBClientLive.session(server)
            let suffix = Self.suffix()
            let database = "puggledb_t_acc_\(suffix)"
            let user = MySQLAccountName(user: "puggledb_t_adé_\(suffix)", host: "%")
            func rows() async throws -> Int {
                let result = try await session.query("SELECT COUNT(*) FROM mysql.procs_priv WHERE Db = " + MySQLServerAdmin.literal(database, server: session.server), in: "")
                return Int(result.rows.first?.first.flatMap { $0 } ?? "") ?? -1
            }
            do {
                _ = try await session.execute("CREATE DATABASE \(MySQLServerAdmin.quote(database))", in: "")
                _ = try await session.execute("CREATE PROCEDURE p() SELECT 1", in: database)
                _ = try await session.execute("CREATE USER \(user.sqlName) IDENTIFIED BY 'Pw-123456'", in: "")
                let grant = MySQLAccounts.grantChanges(for: user, from: [], to: [MySQLGrant(grantee: user, level: .procedure(database: database, name: "p"),
                                                                                            privileges: ["EXECUTE"])], server: session.server)
                #expect(grant.warnings.contains { $0.contains("outside ASCII") }, "\(server)")
                try await grant.apply(session: session)
                #expect(try await rows() == 1, "\(server)")
                let accounts = try await MySQLAccounts.accounts(session: session)
                let account = try #require(accounts.first { $0.name == user })
                let drop = MySQLAccounts.drop(account, server: session.server, accounts: accounts.map(\.name))
                #expect(drop.statements.count == 2, "\(server) \(drop.statements)")
                try await drop.apply(session: session)
                #expect(try await rows() == 0, "\(server)")
            } catch {
                Issue.record("\(server): \(error)")
            }
            _ = try? await session.execute("DROP USER IF EXISTS \(user.sqlName)", in: "")
            _ = try? await session.execute("DROP DATABASE IF EXISTS \(MySQLServerAdmin.quote(database))", in: "")
            await session.disconnect()
        }
    }
}
