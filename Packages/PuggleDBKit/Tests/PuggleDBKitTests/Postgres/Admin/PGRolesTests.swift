import Foundation
import Testing
@testable import PuggleDBKit

/// Reading roles, and the CREATE, ALTER and DROP ROLE statements written for them.
@Suite("PostgreSQL roles")
struct PGRolesTests {
    private static let columns = ["rolname", "oid", "rolcanlogin", "rolsuper", "rolcreatedb", "rolcreaterole", "rolinherit", "rolreplication",
                                  "rolbypassrls", "rolconnlimit", "rolvaliduntil", "memberof", "description"]
    /// 2027-01-01 00:00:00 UTC.
    private static let newYear = Date(timeIntervalSince1970: 1_798_761_600)

    private static func session(_ rows: [PGRow]) -> FakePostgresSession {
        FakePostgresSession(profile: PostgresProfile(name: "Fake", database: "shop"), respond: { _, _, _ in [.rows(columns, rows)] })
    }

    // MARK: Reading

    @Test("Roles read every attribute, their memberships and comment, in name order, from the session's first database")
    func reading() async throws {
        let session = Self.session([
            ["pg_monitor", "3373", "f", "f", "f", "f", "t", "f", "f", "-1", nil,
             #"["pg_read_all_settings","pg_read_all_stats","pg_stat_scan_tables"]"#, nil],
            ["role10", "16400", "t", "f", "f", "f", "t", "f", "f", "-1", nil, "[]", nil],
            ["Bob", "16391", "t", "t", "t", "t", "t", "t", "t", "-1", "Infinity", "[]", nil],
            ["ann", "16390", "t", "f", "t", "f", "f", "f", "f", "5", "1798761600.25", #"["sales","Auditors"]"#, "Ann's sign-in"],
            ["role9", "16399", "f", "f", "f", "f", "t", "f", "f", "-1", "-Infinity", "[]", ""],
        ])
        let roles = try await PGRoles.roles(session: session)
        #expect(roles.map(\.name) == ["ann", "Bob", "pg_monitor", "role9", "role10"])
        #expect(roles[0] == PGRole(name: "ann", oid: 16_390, canLogin: true, canCreateDatabases: true, inherits: false, connectionLimit: 5,
                                   validUntil: Date(timeIntervalSince1970: 1_798_761_600.25), memberOf: ["Auditors", "sales"], comment: "Ann's sign-in"))
        #expect(roles[1] == PGRole(name: "Bob", oid: 16_391, canLogin: true, isSuperuser: true, canCreateDatabases: true, canCreateRoles: true,
                                   canReplicate: true, bypassesRowSecurity: true))
        #expect(roles[2].memberOf == ["pg_read_all_settings", "pg_read_all_stats", "pg_stat_scan_tables"])
        #expect(roles[2].isPredefined && !roles[0].isPredefined)
        #expect(roles[3].validUntil == .distantPast)
        #expect(roles[3].comment == "")
        #expect(session.executed.map(\.sql) == [PGRoleStatements.rolesQuery])
        #expect(session.executed.map(\.database) == ["shop"])
    }

    @Test("A role without a name is a reply PuggleDB can't read")
    func namelessRole() async {
        let session = Self.session([[nil, "1", "t", "f", "f", "f", "t", "f", "f", "-1", nil, "[]", nil]])
        let error = await #expect(throws: DatabaseError.self) { _ = try await PGRoles.roles(session: session) }
        #expect(error == .invalidReply(InvalidReplyError(field: "rolname")))
    }

    // MARK: Creating

    @Test("CREATE ROLE writes every attribute, then GRANTs each membership once and COMMENTs, quoting names where SQL needs it")
    func creating() {
        let role = PGRole(name: "Ann Lee", canLogin: true, canCreateDatabases: true, inherits: false, canReplicate: true, connectionLimit: 5,
                          validUntil: Self.newYear, memberOf: ["sales", "Auditors", "sales"], comment: "Ann's sign-in")
        #expect(PGRoles.createSQL(role, password: nil) == [
            "CREATE ROLE \"Ann Lee\" WITH LOGIN NOSUPERUSER CREATEDB NOCREATEROLE NOINHERIT REPLICATION NOBYPASSRLS CONNECTION LIMIT 5 VALID UNTIL '2027-01-01 00:00:00+00'",
            "GRANT sales TO \"Ann Lee\"",
            "GRANT \"Auditors\" TO \"Ann Lee\"",
            "COMMENT ON ROLE \"Ann Lee\" IS 'Ann''s sign-in'",
        ])
    }

    @Test("A group with the defaults writes each attribute's default; any negative limit is -1, and an empty password or comment is none")
    func creatingGroup() {
        #expect(PGRoles.createSQL(PGRole(name: "readers", connectionLimit: -5, comment: ""), password: "") == [
            "CREATE ROLE readers WITH NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE INHERIT NOREPLICATION NOBYPASSRLS CONNECTION LIMIT -1",
        ])
        #expect(PGRoles.createSQL(PGRole(name: "user", isSuperuser: true, canCreateRoles: true, bypassesRowSecurity: true), password: nil) == [
            "CREATE ROLE \"user\" WITH NOLOGIN SUPERUSER NOCREATEDB CREATEROLE INHERIT NOREPLICATION BYPASSRLS CONNECTION LIMIT -1",
        ])
    }

    @Test("A password goes as its SCRAM-SHA-256 secret with a new salt each time, never as itself: catches a password in the server's logs")
    func creatingWithPassword() throws {
        let password = "it's a secret"
        let first = PGRoles.createSQL(PGRole(name: "ann", canLogin: true), password: password)
        let second = PGRoles.createSQL(PGRole(name: "ann", canLogin: true), password: password)
        #expect(first.count == 1)
        #expect(!first[0].contains(password) && !first[0].contains("secret"))
        let secret = try #require(Self.secret(in: first[0]))
        #expect(first[0].hasSuffix("CONNECTION LIMIT -1 PASSWORD '\(secret)'"))
        #expect(Self.secret(in: second[0]) != secret)
        let (iterations, salt) = try #require(PGPasswordVerifierTests.saltAndIterations(of: secret))
        #expect(iterations == 4096 && salt.count == 16)
        #expect(PGPasswordVerifier.scramSHA256(password, salt: salt, iterations: iterations) == secret)
    }

    @Test("VALID UNTIL is written in UTC, with microseconds when it has them, in Gregorian dates however far back (as PostgreSQL's are), BC before year 1")
    func timestamps() {
        #expect(PGStatementWriting.timestamp(Self.newYear) == "2027-01-01 00:00:00+00")
        #expect(PGStatementWriting.timestamp(Date(timeIntervalSince1970: 1_798_761_600.25)) == "2027-01-01 00:00:00.25+00")
        #expect(PGStatementWriting.timestamp(Date(timeIntervalSince1970: 1_798_761_599.000_001)) == "2026-12-31 23:59:59.000001+00")
        #expect(PGStatementWriting.timestamp(Date(timeIntervalSince1970: -1)) == "1969-12-31 23:59:59+00")
        #expect(PGStatementWriting.timestamp(Date(timeIntervalSince1970: -0.5)) == "1969-12-31 23:59:59.5+00")
        #expect(PGStatementWriting.timestamp(Date(timeIntervalSince1970: 951_782_400)) == "2000-02-29 00:00:00+00")
        // Before 1582 Foundation's Gregorian calendar turns Julian; PostgreSQL's doesn't.
        #expect(PGStatementWriting.timestamp(Date(timeIntervalSince1970: -12_219_292_800)) == "1582-10-15 00:00:00+00")
        #expect(PGStatementWriting.timestamp(Date(timeIntervalSince1970: -12_219_379_200)) == "1582-10-14 00:00:00+00")
        #expect(PGStatementWriting.timestamp(Date(timeIntervalSince1970: -62_135_596_800)) == "0001-01-01 00:00:00+00")
        #expect(PGStatementWriting.timestamp(Date(timeIntervalSince1970: -62_135_683_200)) == "0001-12-31 00:00:00+00 BC")
        #expect(PGStatementWriting.timestamp(.distantFuture) == "4001-01-01 00:00:00+00")
        #expect(PGStatementWriting.timestamp(Date(timeIntervalSince1970: -1e12)) == "-infinity")
        #expect(PGStatementWriting.timestamp(Date(timeIntervalSince1970: 1e16)) == "infinity")
    }

    // MARK: Changing

    private static let ann = PGRole(name: "ann", oid: 16_390, canLogin: true, canCreateDatabases: true, connectionLimit: 5, validUntil: newYear,
                                    memberOf: ["sales", "auditors"], comment: "Ann")

    @Test("Nothing changed is no statements, whatever the OID or the order of memberships; -1 and -5 are both no limit, nil and empty no comment")
    func unchanged() {
        #expect(PGRoles.alterSQL(from: Self.ann, to: Self.ann, password: nil).isEmpty)
        var same = Self.ann
        same.oid = 1
        same.memberOf = ["auditors", "sales"]
        #expect(PGRoles.alterSQL(from: Self.ann, to: same, password: nil).isEmpty)
        let limitless = PGRole(name: "bo", connectionLimit: -1, comment: nil)
        #expect(PGRoles.alterSQL(from: limitless, to: PGRole(name: "bo", connectionLimit: -5, comment: ""), password: nil).isEmpty)
    }

    @Test("Groups whose names differ only in how an accent is written are two memberships: each is granted, and taking one away revokes it alone")
    func accentTwinGroups() {
        let composed = "caf" + EquivalentNames.composed, decomposed = "caf" + EquivalentNames.decomposed
        let both = PGRole(name: "bo", memberOf: [composed, decomposed])
        #expect(EquivalentNames.bytes(Array(PGRoles.createSQL(both, password: nil).dropFirst()))
            == EquivalentNames.bytes(["GRANT \"\(composed)\" TO bo", "GRANT \"\(decomposed)\" TO bo"]))
        #expect(PGRoles.alterSQL(from: both, to: both, password: nil).isEmpty)
        var one = both
        one.memberOf = [decomposed]
        #expect(EquivalentNames.bytes(PGRoles.alterSQL(from: both, to: one, password: nil)) == EquivalentNames.bytes(["REVOKE \"\(composed)\" FROM bo"]))
        #expect(EquivalentNames.bytes(PGRoles.alterSQL(from: one, to: both, password: nil)) == EquivalentNames.bytes(["GRANT \"\(composed)\" TO bo"]))
    }

    @Test("Renaming comes first and the rest names the new name; only changed attributes are written; memberships are revoked and granted; the comment cleared")
    func changing() {
        var changed = Self.ann
        changed.name = "Ann Lee"
        changed.canLogin = false
        changed.canCreateRoles = true
        changed.connectionLimit = -3
        changed.validUntil = nil
        changed.memberOf = ["auditors", "Admins"]
        changed.comment = nil
        #expect(PGRoles.alterSQL(from: Self.ann, to: changed, password: nil) == [
            "ALTER ROLE ann RENAME TO \"Ann Lee\"",
            "ALTER ROLE \"Ann Lee\" WITH NOLOGIN CREATEROLE CONNECTION LIMIT -1 VALID UNTIL 'infinity'",
            "REVOKE sales FROM \"Ann Lee\"",
            "GRANT \"Admins\" TO \"Ann Lee\"",
            "COMMENT ON ROLE \"Ann Lee\" IS NULL",
        ])
    }

    @Test("A new name that differs only in how an accent is written is a rename, written as it's typed, as PostgreSQL keeps both names; the name as it was is none")
    func renamingByAccent() {
        let composed = "caf" + EquivalentNames.composed, decomposed = "caf" + EquivalentNames.decomposed
        var renamed = Self.ann
        renamed.name = decomposed
        var original = Self.ann
        original.name = composed
        #expect(EquivalentNames.bytes(PGRoles.alterSQL(from: original, to: renamed, password: nil))
            == EquivalentNames.bytes(["ALTER ROLE \"\(composed)\" RENAME TO \"\(decomposed)\""]))
        #expect(PGRoles.alterSQL(from: renamed, to: renamed, password: nil).isEmpty)
    }

    @Test("Every attribute flips both ways, a date is set, and a new comment is written")
    func attributes() {
        let group = PGRole(name: "g")
        let everything = PGRole(name: "g", canLogin: true, isSuperuser: true, canCreateDatabases: true, canCreateRoles: true, inherits: false,
                                canReplicate: true, bypassesRowSecurity: true, connectionLimit: 0, validUntil: Self.newYear, comment: "All")
        #expect(PGRoles.alterSQL(from: group, to: everything, password: nil) == [
            "ALTER ROLE g WITH LOGIN SUPERUSER CREATEDB CREATEROLE NOINHERIT REPLICATION BYPASSRLS CONNECTION LIMIT 0 VALID UNTIL '2027-01-01 00:00:00+00'",
            "COMMENT ON ROLE g IS 'All'",
        ])
        #expect(PGRoles.alterSQL(from: everything, to: group, password: nil) == [
            "ALTER ROLE g WITH NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE INHERIT NOREPLICATION NOBYPASSRLS CONNECTION LIMIT -1 VALID UNTIL 'infinity'",
            "COMMENT ON ROLE g IS NULL",
        ])
    }

    @Test("A role moved from a group to another whose name differs from it only in how an accent is written is a changed role, kept as it's written, which leaves the one group and joins the other: catches the move taken for no change")
    func membershipsByScalars() {
        let composed = "caf" + EquivalentNames.composed, decomposed = "caf" + EquivalentNames.decomposed
        var role = PGRole(name: "bo", canLogin: true, memberOf: [composed])
        let before = role
        role.memberOf = [decomposed]
        #expect(role != before)
        #expect(EquivalentNames.bytes(role.memberOf) == EquivalentNames.bytes([decomposed]))
        #expect(EquivalentNames.bytes(PGRoles.alterSQL(from: before, to: role, password: nil))
            == EquivalentNames.bytes(["REVOKE \"\(composed)\" FROM bo", "GRANT \"\(decomposed)\" TO bo"]))
        role.memberOf = [composed]
        #expect(role == before && EquivalentNames.bytes(role.memberOf) == EquivalentNames.bytes([composed]))
        #expect(Set([before, PGRole(name: "bo", canLogin: true, memberOf: [decomposed])]).count == 2)
    }

    @Test("A nil password keeps the role's, an empty one removes it, and any other is set as its secret")
    func changingPassword() throws {
        #expect(PGRoles.alterSQL(from: Self.ann, to: Self.ann, password: "") == ["ALTER ROLE ann WITH PASSWORD NULL"])
        let statements = PGRoles.alterSQL(from: Self.ann, to: Self.ann, password: "n3w")
        #expect(statements.count == 1)
        let secret = try #require(Self.secret(in: statements[0]))
        #expect(statements[0] == "ALTER ROLE ann WITH PASSWORD '\(secret)'")
    }

    @Test("DROP ROLE quotes the name where SQL needs it")
    func dropping() {
        #expect(PGRoles.dropSQL("ann") == "DROP ROLE ann")
        #expect(PGRoles.dropSQL("Ann \"A\" Lee") == "DROP ROLE \"Ann \"\"A\"\" Lee\"")
    }

    @Test("Two roles are one only when their names are the same scalar by scalar: a name retyped only in how an accent is written is a changed role, kept as it's typed")
    func equalByScalars() {
        let composed = "caf" + EquivalentNames.composed, decomposed = "caf" + EquivalentNames.decomposed
        var role = PGRole(name: composed, canLogin: true)
        let before = role
        role.name = decomposed
        #expect(role != before)
        #expect(role.id == ScalarName(decomposed) && role.id != before.id)
        #expect(EquivalentNames.bytes([role.name]) == EquivalentNames.bytes([decomposed]))
        role.name = composed
        #expect(role == before)
        #expect(Set([PGRole(name: composed), PGRole(name: decomposed)]).count == 2)
    }

    /// The SCRAM secret a statement sets as the password.
    private static func secret(in statement: String) -> String? {
        guard let start = statement.range(of: "PASSWORD 'SCRAM-SHA-256$") else { return nil }
        let rest = statement[statement.index(start.lowerBound, offsetBy: "PASSWORD '".count)...]
        return rest.firstIndex(of: "'").map { String(rest[..<$0]) }
    }
}
