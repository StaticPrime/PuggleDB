import Foundation
import Testing
@testable import PuggleDBKit

extension MySQLLive {
    /// Whether the run started a server and asked for the partial revokes suite, which runs alone.
    static var asksForPartialRevokes: Bool {
        isAvailable && ProcessInfo.processInfo.environment["PUGGLEDB_LIVE_MYSQL_PARTIAL_REVOKES"] == "1"
    }
}

/// Partial revokes on the live servers whose `admin` may turn `partial_revokes` on (the community ones): an account’s, read
/// from its attributes in `mysql.user`, are the ones SHOW GRANTS writes; and what a change of its grants warns of is what
/// MySQL drops with it.
///
/// **It runs only when asked, and alone:** `PUGGLEDB_LIVE_MYSQL_PARTIAL_REVOKES=1`, with `--filter LiveMySQLPartialRevoke`.
/// While `partial_revokes` is on, MySQL reads `%` and `_` in every account’s database grants as themselves, so the ordinary
/// account (granted `puggledb\_t\_%`) couldn’t reach the scratch databases of suites running beside this one. Accounts
/// are named `puggledb_t_pr_…`; they’re dropped and the setting goes back to off however a test ends (MySQL refuses to turn
/// it off while any account has a partial revoke).
@Suite("Live: MySQL partial revokes", .enabled(if: MySQLLive.asksForPartialRevokes), .inTurns, .serialized, .timeLimit(.minutes(3)))
struct LiveMySQLPartialRevokeTests {
    static let servers = MySQLLive.Server.allCases

    /// Runs `body` with `partial_revokes` on and a scratch database, then drops the suite’s accounts and turns it off.
    static func withPartialRevokes(on server: MySQLLive.Server, _ body: (any MySQLSession, String) async throws -> Void) async throws {
        try await MySQLLive.changingServerSettings {
            try await MySQLLive.withScratchDatabase("partial_revokes", on: server) { session, database in
                // What a crashed run left.
                await cleanUp(session)
                #expect(try await setting(session) == "0", "Something else turned partial_revokes on.")
                do {
                    _ = try await session.execute("SET GLOBAL partial_revokes = ON", in: "")
                    try await body(session, database)
                } catch {
                    await cleanUp(session)
                    throw error
                }
                await cleanUp(session)
                #expect(try await setting(session) == "0")
            }
        }
    }

    static func setting(_ session: any MySQLSession) async throws -> String? {
        try await session.query("SELECT @@GLOBAL.partial_revokes", in: "").rows.first?.first ?? nil
    }

    /// Drops the suite’s accounts and turns `partial_revokes` off.
    static func cleanUp(_ session: any MySQLSession) async {
        let left = try? await session.query("SELECT User, Host FROM mysql.user WHERE User LIKE 'puggledb\\\\_t\\\\_pr\\\\_%'", in: "")
        for row in left?.rows ?? [] {
            guard let user = row.first ?? nil, let host = row.last ?? nil, user.hasPrefix("puggledb_t_pr_") else { continue }
            _ = try? await session.execute("DROP USER IF EXISTS \(MySQLAccountName(user: user, host: host).sqlName)", in: "")
        }
        _ = try? await session.execute("SET GLOBAL partial_revokes = OFF", in: "")
    }

    /// Makes a user with a random password.
    static func make(_ name: MySQLAccountName, session: any MySQLSession) async throws {
        let draft = MySQLAccountDraft(name: name, password: MySQLAccounts.generatePassword())
        try await MySQLAccounts.create(draft, server: session.server).apply(session: session)
    }

    @Test("An account’s partial revokes are the ones SHOW GRANTS writes, a role’s and a renamed account’s too, whatever their databases are called: catches a restriction missed, misnamed or lost", arguments: servers)
    func readsThemAsShowGrantsDoes(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server), try await MySQLLive.facts(of: server).adminChangesGlobals else { return }
        try await Self.withPartialRevokes(on: server) { session, database in
            let suffix = String(format: "%08x", UInt32.random(in: 0...UInt32.max))
            let user = MySQLAccountName(user: "puggledb_t_pr_\(suffix)")
            let renamed = MySQLAccountName(user: "puggledb_t_pr_r\(suffix)", host: "localhost")
            let role = MySQLAccountName(user: "puggledb_t_pr_o\(suffix)")
            let everything = MySQLAccountName(user: "puggledb_t_pr_a\(suffix)")
            let info = session.server
            let settings = try await MySQLAccounts.settings(session: session)
            #expect(settings.partialRevokes)

            try await Self.make(user, session: session)
            func quoted(_ name: String) -> String { MySQLServerAdmin.quote(name) }
            _ = try await session.execute("GRANT SELECT, INSERT, UPDATE, DELETE, CREATE, EVENT ON *.* TO \(user.sqlName)", in: "")
            _ = try await session.execute("REVOKE INSERT, UPDATE ON mysql.* FROM \(user.sqlName)", in: "")
            _ = try await session.execute("REVOKE SELECT, EVENT ON \(quoted(database)).* FROM \(user.sqlName)", in: "")
            let odd = "Odd \"name\" `x"
            for name in [odd, "no_such_db", "my%", "back\\slash"] {
                _ = try await session.execute("REVOKE DELETE ON \(quoted(name)).* FROM \(user.sqlName)", in: "")
            }
            func expected(_ account: MySQLAccountName) -> Set<MySQLPartialRevoke> {
                [MySQLPartialRevoke(account: account, database: "mysql", privileges: ["INSERT", "UPDATE"]),
                 MySQLPartialRevoke(account: account, database: database, privileges: ["SELECT", "EVENT"]),
                 MySQLPartialRevoke(account: account, database: odd, privileges: ["DELETE"]),
                 MySQLPartialRevoke(account: account, database: "no_such_db", privileges: ["DELETE"]),
                 MySQLPartialRevoke(account: account, database: "my%", privileges: ["DELETE"]),
                 MySQLPartialRevoke(account: account, database: "back\\slash", privileges: ["DELETE"])]
            }
            var account = try #require(try await MySQLAccounts.accounts(session: session).first { $0.name == user })
            #expect(Set(account.partialRevokes) == expected(user))
            #expect(try await MySQLAccounts.partialRevokes(for: user, session: session) == account.partialRevokes)
            let shown = MySQLAccounts.parseGrants(try await MySQLAccounts.showGrants(for: user, session: session))
            #expect(shown.unread.isEmpty && shown.partialRevokes == account.partialRevokes, "\(shown.partialRevokes)")
            // The grants themselves say nothing of them.
            #expect(try await MySQLAccounts.grants(for: user, session: session).map(\.level) == [.global])

            // Renaming and altering the account keep them.
            var draft = MySQLAccountDraft(account)
            draft.name = renamed
            draft.comment = "PuggleDB test"
            draft.password = MySQLAccounts.generatePassword()
            draft.limits.queriesPerHour = 50
            draft.passwordOptions.failedLoginAttempts = 3
            draft.passwordOptions.lockTime = .days(1)
            try await MySQLAccounts.alter(account, to: draft, server: info).apply(session: session)
            account = try #require(try await MySQLAccounts.accounts(session: session).first { $0.name == renamed })
            #expect(Set(account.partialRevokes) == expected(renamed) && account.comment == "PuggleDB test")

            // A role’s, and what the role brings an account that has it.
            try await MySQLAccounts.create(MySQLAccountDraft(kind: .role, name: role, authentication: .none), server: info).apply(session: session)
            _ = try await session.execute("GRANT SELECT, EXECUTE ON *.* TO \(role.sqlName)", in: "")
            _ = try await session.execute("REVOKE EXECUTE ON mysql.* FROM \(role.sqlName)", in: "")
            try await Self.make(everything, session: session)
            _ = try await session.execute("GRANT \(role.sqlName) TO \(everything.sqlName)", in: "")
            let accounts = try await MySQLAccounts.accounts(session: session)
            let member = try #require(accounts.first { $0.name == everything })
            #expect(accounts.first { $0.name == role }?.partialRevokes == [MySQLPartialRevoke(account: role, database: "mysql", privileges: ["EXECUTE"])])
            #expect(member.partialRevokes.isEmpty)
            let effective = try await MySQLAccounts.effectiveGrants(for: member, session: session)
            #expect(effective.partialRevokes == [MySQLPartialRevoke(account: everything, database: "mysql", privileges: ["EXECUTE"])], "\(effective.partialRevokes)")

            // Everything, taken back in one database: however SHOW GRANTS abbreviates it, both readings agree.
            _ = try await session.execute("GRANT ALL PRIVILEGES ON *.* TO \(everything.sqlName) WITH GRANT OPTION", in: "")
            _ = try await session.execute("REVOKE ALL PRIVILEGES ON mysql.* FROM \(everything.sqlName)", in: "")
            let kept = try await MySQLAccounts.partialRevokes(for: everything, session: session)
            let all = MySQLAccounts.parseGrants(try await MySQLAccounts.showGrants(for: everything, session: session))
            #expect(kept.map(\.database) == ["mysql"] && kept[0].privileges.contains("SELECT") && kept[0].privileges.count > 10, "\(kept)")
            #expect(all.unread.isEmpty && all.partialRevokes == kept, "\(all.partialRevokes)")
        }
    }

    @Test("What a change of grants warns of is what MySQL drops with it, and changes without a warning drop nothing: catches a partial revoke lost without a word", arguments: servers)
    func warnsOfWhatIsDropped(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server), try await MySQLLive.facts(of: server).adminChangesGlobals else { return }
        try await Self.withPartialRevokes(on: server) { session, database in
            let user = MySQLAccountName(user: "puggledb_t_pr_" + String(format: "%08x", UInt32.random(in: 0...UInt32.max)))
            let info = session.server
            try await Self.make(user, session: session)
            _ = try await session.execute("CREATE TABLE t (id INT)", in: database)
            _ = try await session.execute("GRANT SELECT, INSERT, DELETE ON *.* TO \(user.sqlName)", in: "")
            _ = try await session.execute("REVOKE INSERT ON `\(database)`.* FROM \(user.sqlName)", in: "")
            _ = try await session.execute("REVOKE DELETE ON `\(database)`.* FROM \(user.sqlName)", in: "")
            _ = try await session.execute("REVOKE DELETE ON mysql.* FROM \(user.sqlName)", in: "")

            /// Applies a change of the account’s grants, and what it left of its partial revokes.
            func change(_ edit: (inout [MySQLGrant]) -> Void) async throws -> (warnings: [String], left: [String: [String]]) {
                let grants = try await MySQLAccounts.grants(for: user, session: session)
                let revokes = try await MySQLAccounts.partialRevokes(for: user, session: session)
                var wanted = grants
                edit(&wanted)
                let change = MySQLAccounts.grantChanges(for: user, from: grants, to: wanted, server: info, partialRevokes: revokes)
                #expect(!change.isEmpty)
                try await change.apply(session: session)
                let left = try await MySQLAccounts.partialRevokes(for: user, session: session)
                return (change.warnings, Dictionary(left.map { ($0.database, $0.privileges) }, uniquingKeysWith: { $0 + $1 }))
            }
            let whole = [database: ["INSERT", "DELETE"], "mysql": ["DELETE"]]

            // Nothing of theirs: another privilege with the grant option, a grant on a table, and the option taken back.
            let others = try await change { grants in
                grants[0].privileges.append("RELOAD")
                grants[0].withGrantOption = true
                grants.append(MySQLGrant(grantee: user, level: .table(database: database, table: "t"), privileges: ["INSERT", "DELETE"]))
            }
            #expect(others.warnings.isEmpty && others.left == whole, "\(others)")
            let optionBack = try await change { grants in grants[0].withGrantOption = false }
            #expect(optionBack.warnings.isEmpty && optionBack.left == whole, "\(optionBack)")

            // Granted on the database: its own partial revoke ends, and no grant on the database is kept.
            let level = MySQLPrivilegeLevel.database(exactly: database, partialRevokes: true)
            let granted = try await change { grants in grants.append(MySQLGrant(grantee: user, level: level, privileges: ["INSERT"])) }
            #expect(granted.warnings.count == 1 && granted.warnings[0].hasPrefix("Granting INSERT on \(database) ends its partial revoke there"), "\(granted)")
            #expect(granted.left == [database: ["DELETE"], "mysql": ["DELETE"]], "\(granted)")
            #expect(try await MySQLAccounts.grants(on: level, session: session).isEmpty)

            // Taken away on the whole server: its partial revokes everywhere go, and granting it again covers everything.
            let revoked = try await change { grants in grants[0].privileges.removeAll { $0 == "DELETE" } }
            #expect(revoked.warnings.count == 1 && revoked.warnings[0].hasPrefix("Taking DELETE away on the whole server also drops its partial revokes in"), "\(revoked)")
            #expect(revoked.left.isEmpty, "\(revoked)")
            let again = try await change { grants in grants[0].privileges.append("DELETE") }
            #expect(again.warnings.isEmpty && again.left.isEmpty, "\(again)")
        }
    }
}
