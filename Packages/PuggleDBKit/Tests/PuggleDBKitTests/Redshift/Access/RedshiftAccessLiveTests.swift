import Foundation
import Testing
@testable import PuggleDBKit

/// The Access area against the local Redshift stand-in that `rs-run.sh` starts:
/// - users, groups and roles made with PuggleDB's own SQL, read back from the catalog, changed and dropped;
/// - GRANT and REVOKE from the Privileges grid's changes on a table and its columns, read back with SHOW GRANTS and
///   SHOW COLUMN GRANTS, and in what the user holds;
/// - default privileges, read back from SVV_DEFAULT_PRIVILEGES.
///
/// Each test makes objects of its own with a random suffix, and drops them when it ends. Each signs in as the stand-in's
/// superuser, puggle_admin, as the Access area's changes need.
@Suite("Live: Redshift access", .enabled(if: RedshiftLive.isAvailable), .timeLimit(.minutes(3)))
struct RedshiftAccessLiveTests {
    /// The database every cluster and workgroup of the stand-in has.
    static let database = "dev"

    /// A session signed in to the stand-in's cluster as `user`, over TLS checked against the run's CA.
    static func session(as user: String = "puggle_admin", password: String? = nil) async throws -> any RedshiftSession {
        let parts = try #require(RedshiftLive.parts())
        var profile = RedshiftProfile(host: parts.host, port: parts.port, database: database, user: user, sslMode: .verifyFull)
        profile.tls.caCertificate = CACertificate(fileName: "stand-in-ca.pem", pem: try #require(RedshiftLive.caPEM))
        var connector = RedshiftConnector(appVersion: "test")
        connector.environment = { [:] }
        let secret = try #require(password ?? RedshiftLive.password(of: user), "The run has no password for \(user).")
        return try await connector.open(profile, secrets: ConnectionSecrets(password: secret))
    }

    /// Runs `body` with the run's host map, on a session as puggle_admin, then runs `cleanup` (each statement on its own,
    /// its errors ignored: what failed may never have been made) and signs out.
    static func withSession(cleanup: [String], _ body: (any RedshiftSession) async throws -> Void) async throws {
        try await RedshiftLive.withOverrides {
            let session = try await session()
            var failure: (any Error)?
            do {
                try await body(session)
            } catch {
                failure = error
            }
            for statement in cleanup {
                _ = try? await session.execute(statement + ";", in: database)
            }
            await session.disconnect()
            if let failure { throw failure }
        }
    }

    /// Runs each statement on its own, as the review does for a change whose statements can't share a transaction.
    static func run(_ statements: [String], on session: any RedshiftSession) async throws {
        for statement in statements {
            _ = try await session.execute(statement + ";", in: database)
        }
    }

    /// Runs the statements in one transaction, as the review does for a change that can share one.
    static func runTogether(_ statements: [String], on session: any RedshiftSession) async throws {
        try await session.withConnection(to: database) { connection in
            _ = try await connection.execute("BEGIN;")
            do {
                for statement in statements {
                    _ = try await connection.execute(statement + ";")
                }
                _ = try await connection.execute("COMMIT;")
            } catch {
                _ = try? await connection.execute("ROLLBACK;")
                throw error
            }
        }
    }

    /// A suffix no other run's objects have.
    static func suffix() -> String { String(UInt32.random(in: 1...UInt32.max), radix: 36) }

    @Test("A user, a group and a role made with PuggleDB's SQL read back with the user's limits, groups and roles; the user signs in with its password, sent only as its SHA-256 hash; a change to it runs a statement at a time; drops take them away")
    func usersGroupsAndRoles() async throws {
        let tag = Self.suffix()
        let user = "puggledb_t_user_" + tag, group = "puggledb_t_group_" + tag, role = "puggledb_t_role_" + tag
        let cleanup = [RedshiftUserSQL.drop(user), RedshiftGroupSQL.drop(group), RedshiftRoleSQL.drop(role, force: true)]
        try await Self.withSession(cleanup: cleanup) { session in
            try await Self.run([RedshiftGroupSQL.create(group), RedshiftRoleSQL.create(role)], on: session)
            var draft = RedshiftUserDraft()
            draft.name = user
            draft.password = .set("Puggle-Live-1")
            draft.connectionLimit = 5
            draft.sessionTimeout = 600
            draft.groups = [group]
            draft.roles = [RedshiftRoleMembership(role: role)]
            let create = RedshiftUserSQL.create(draft)
            #expect(create.statements.first?.contains("PASSWORD 'sha256|") == true)
            try await Self.runTogether(create.statements, on: session)

            var principals = try await RedshiftAccessCatalog.principals(session: session)
            #expect(principals.unread.isEmpty, "\(principals.unread.map { "\($0.list): \($0.message)" })")
            let made = try #require(principals.user(named: user))
            #expect(made.connectionLimit == 5 && made.sessionTimeout == 600 && made.groups == [group] && !made.isSuperuser)
            #expect(principals.groups.first { $0.name == group }?.members == [user])
            #expect(principals.roles.contains { $0.name == role && !$0.isSystem })
            let roles = principals.memberships(of: .user(user))
            #expect(roles.map(\.role) == [role])

            let signedIn = try await Self.session(as: user, password: "Puggle-Live-1")
            await signedIn.disconnect()

            var changed = RedshiftUserDraft(user: made, roles: roles)
            changed.connectionLimit = 7
            changed.groups = []
            changed.roles = []
            let alter = RedshiftUserSQL.alter(made, to: changed, originalRoles: roles)
            #expect(!alter.runsInOneTransaction && alter.statements.count == 3, "\(alter.statements)")
            try await Self.run(alter.statements, on: session)
            principals = try await RedshiftAccessCatalog.principals(session: session)
            #expect(principals.user(named: user)?.connectionLimit == 7)
            #expect(principals.groups.first { $0.name == group }?.members.isEmpty == true)
            #expect(principals.memberships(of: .user(user)).isEmpty)

            try await Self.run(cleanup.reversed(), on: session)
            principals = try await RedshiftAccessCatalog.principals(session: session)
            #expect(principals.user(named: user) == nil)
            #expect(!principals.groups.contains { $0.name == group } && !principals.roles.contains { $0.name == role })
        }
    }

    @Test("GRANT and REVOKE from the Privileges grid's changes on a table and one of its columns read back with SHOW GRANTS and SHOW COLUMN GRANTS, and in what the user holds")
    func grantsOnATable() async throws {
        let tag = Self.suffix()
        let schema = "puggledb_t_" + tag, user = "puggledb_t_user_" + tag, group = "puggledb_t_group_" + tag
        let object = RedshiftGrantObject.table(RelationalObjectRef(database: Self.database, schema: schema, name: "items"))
        let ours: [RedshiftGrantee] = [.user(user), .group(group)]
        let cleanup = ["DROP TABLE \(schema).items", "DROP SCHEMA \(schema)", RedshiftUserSQL.drop(user), RedshiftGroupSQL.drop(group)]
        try await Self.withSession(cleanup: cleanup) { session in
            var draft = RedshiftUserDraft()
            draft.name = user
            draft.password = .disable
            try await Self.run(["CREATE SCHEMA \(schema)", "CREATE TABLE \(schema).items (id INTEGER, note VARCHAR(20))", RedshiftGroupSQL.create(group)]
                + RedshiftUserSQL.create(draft).statements + [RedshiftGrantSQL.grant(["USAGE"], on: .schema(database: Self.database, name: schema), to: .user(user))],
                on: session)

            let before = try await RedshiftGrantCatalog.grants(on: object, session: session)
            #expect(!before.contains { ours.contains($0.grantee) })
            let edited = before + [
                RedshiftGrant(privilege: "SELECT", object: object, grantee: .user(user), grantOption: true),
                RedshiftGrant(privilege: "INSERT", object: object, grantee: .group(group)),
                RedshiftGrant(privilege: "UPDATE", object: object, column: "note", grantee: .user(user)),
            ]
            let grants = RedshiftGrantSQL.changes(from: before, to: edited, on: object)
            #expect(grants.count == 3, "\(grants)")
            try await Self.runTogether(grants, on: session)

            let after = try await RedshiftGrantCatalog.grants(on: object, session: session)
            #expect(after.contains { $0.grantee == .user(user) && $0.privilege == "SELECT" && $0.column == nil && $0.grantOption },
                    "\(after.map { "\($0.grantee.name) \($0.privilege) \($0.column ?? "")" })")
            #expect(after.contains { $0.grantee == .group(group) && $0.privilege == "INSERT" && $0.column == nil })
            #expect(after.contains { $0.grantee == .user(user) && $0.privilege == "UPDATE" && $0.column == "note" })
            let held = try await RedshiftGrantCatalog.grants(heldBy: .user(user), in: Self.database, session: session)
            #expect(held.own.contains { $0.object == object && $0.privilege == "SELECT" && $0.column == nil },
                    "\(held.grants.map { "\($0.object.displayName) \($0.privilege) \($0.grantee.name)" })")
            #expect(held.own.contains { $0.object == .schema(database: Self.database, name: schema) && $0.privilege == "USAGE" })

            let revokes = RedshiftGrantSQL.changes(from: after, to: before, on: object)
            #expect(revokes.allSatisfy { $0.hasPrefix("REVOKE ") && !$0.contains("CASCADE") }, "\(revokes)")
            try await Self.runTogether(revokes, on: session)
            let back = try await RedshiftGrantCatalog.grants(on: object, session: session)
            #expect(!back.contains { ours.contains($0.grantee) },
                    "\(back.map { "\($0.grantee.name) \($0.privilege) \($0.column ?? "")" })")
        }
    }

    @Test("Default privileges set with ALTER DEFAULT PRIVILEGES read back from SVV_DEFAULT_PRIVILEGES for their owner, schema, kind and grantee, and go when revoked")
    func defaultPrivileges() async throws {
        let tag = Self.suffix()
        let schema = "puggledb_t_" + tag, group = "puggledb_t_group_" + tag
        let revoke = RedshiftDefaultPrivilegeSQL.revoke(["SELECT"], on: .tables, from: .group(group), owner: "puggle_admin", schema: schema)
        let cleanup = [revoke, "DROP SCHEMA \(schema)", RedshiftGroupSQL.drop(group)]
        try await Self.withSession(cleanup: cleanup) { session in
            try await Self.run(["CREATE SCHEMA \(schema)", RedshiftGroupSQL.create(group),
                                RedshiftDefaultPrivilegeSQL.grant(["SELECT"], on: .tables, to: .group(group), owner: "puggle_admin", schema: schema)], on: session)
            let set = try await RedshiftGrantCatalog.defaultPrivileges(in: Self.database, session: session)
            #expect(set.contains(RedshiftDefaultPrivilege(owner: "puggle_admin", schema: schema, kind: .tables, privilege: "SELECT", grantee: .group(group))),
                    "\(set.map { "\($0.owner) \($0.schema) \($0.kind.rawValue) \($0.privilege) \($0.grantee.name)" })")

            try await Self.run([revoke], on: session)
            let cleared = try await RedshiftGrantCatalog.defaultPrivileges(in: Self.database, session: session)
            #expect(!cleared.contains { $0.grantee == .group(group) })
        }
    }
}
