import Foundation
import Testing
@testable import PuggleDBKit

/// Users, groups and roles: passwords hashed on the Mac and hidden in reviews, CREATE USER and ALTER USER with each
/// option, the checks a user sheet makes, groups' members, roles granted to users and roles without loops, and system
/// privileges, which go only to roles.
@Suite("Redshift users, groups and roles")
struct RedshiftPrincipalTests {
    @Test("Passwords are sent hashed: MD5 with the user's name, SHA-256 with a salt, as AWS's examples hash them")
    func hashes() {
        #expect(RedshiftPasswords.md5("ez", user: "user1") == "md5153c434b4b77c89e6b94f12c5393af5b")
        let salt = "c721bff5d9042cf541ff7b9d48fa8a6e545c19a763e3710151f9513038b0f6c6"
        let saltBytes = stride(from: 0, to: salt.count, by: 2).map { offset -> UInt8 in
            let start = salt.index(salt.startIndex, offsetBy: offset)
            return UInt8(salt[start..<salt.index(start, offsetBy: 2)], radix: 16) ?? 0
        }
        #expect(RedshiftPasswords.sha256("Mypassword1", salt: saltBytes)
            == "sha256|821708135fcc42eb3afda85286dee0ed15c2c461d000291609f77eb113073ec2|" + salt)
        let first = RedshiftPasswords.sha256("Mypassword1")
        let second = RedshiftPasswords.sha256("Mypassword1")
        #expect(first != second && first.hasPrefix("sha256|") && first.utf8.count == 7 + 64 + 1 + 64)
        #expect(!first.contains("Mypassword1"))
        #expect(RedshiftPasswords.hashed("ez", user: "user1", as: .md5) == "md5153c434b4b77c89e6b94f12c5393af5b")
    }

    @Test("A password follows Redshift's rules: 8 to 64 printable ASCII characters, mixed case and a digit, no ' \" \\ / or @")
    func passwordRules() {
        #expect(RedshiftPasswords.problem("") == "Type a password.")
        #expect(RedshiftPasswords.problem("Short1a") == "A password is 8 to 64 characters long.")
        #expect(RedshiftPasswords.problem("Aa1" + String(repeating: "x", count: 62)) == "A password is 8 to 64 characters long.")
        #expect(RedshiftPasswords.problem("alllowercase1") == "A password needs an upper-case letter, a lower-case letter and a digit.")
        #expect(RedshiftPasswords.problem("NoDigitsHere") != nil)
        #expect(RedshiftPasswords.problem("With Space1") == "A password can have only ASCII letters, digits and symbols, without spaces.")
        #expect(RedshiftPasswords.problem("Ünicode123a") != nil)
        for symbol in ["'", "\"", "\\", "/", "@"] {
            #expect(RedshiftPasswords.problem("Good" + symbol + "Pass1") == "A password can’t have ' \" \\ / or @ in it.")
        }
        #expect(RedshiftPasswords.problem("Good-Pass1") == nil)
        #expect(RedshiftPasswords.problem("Aa1" + String(repeating: "x", count: 61)) == nil)
    }

    @Test("A password never shows in a draft's or a change's description, its dump or its review")
    func redaction() {
        var draft = RedshiftUserDraft()
        draft.name = "jane"
        draft.password = .set("Secret123A")
        draft.passwordHash = .md5
        let hash = RedshiftPasswords.md5("Secret123A", user: "jane")
        var dumped = ""
        dump(draft, to: &dumped)
        for text in [String(describing: draft), String(reflecting: draft), "\(draft.password)", dumped] {
            #expect(!text.contains("Secret123A"))
        }
        let change = RedshiftUserSQL.create(draft)
        #expect(change.statements == ["CREATE USER jane\n  PASSWORD '\(hash)'"])
        #expect(change.redactedStatements == ["CREATE USER jane\n  PASSWORD '••••••••'"])
        var changeDump = ""
        dump(change, to: &changeDump)
        for text in [String(describing: change), String(reflecting: change), changeDump] {
            #expect(!text.contains(hash) && text.contains("••••••••"))
        }
        let reset = RedshiftUserSQL.setPassword("IAM:Jane", "Secret123A", as: .sha256)
        #expect(reset.redactedStatements == ["ALTER USER \"IAM:Jane\" PASSWORD '••••••••'"])
        #expect(reset.statements[0].hasPrefix("ALTER USER \"IAM:Jane\" PASSWORD 'sha256|"))
        let unlock = RedshiftUserSQL.unlock("jane", password: "Secret123A", as: .md5)
        #expect(unlock.statements == ["ALTER USER jane LOGIN PASSWORD '\(hash)'"] && unlock.redactedStatements == ["ALTER USER jane LOGIN PASSWORD '••••••••'"])
        #expect(RedshiftUserSQL.lock("jane") == "ALTER USER jane NOLOGIN")
    }

    @Test("CREATE USER with each option on a line, the name folded, roles granted after; FEDERATION runs on its own")
    func createUser() {
        var draft = RedshiftUserDraft()
        draft.name = " Jane "
        draft.password = .disable
        draft.canCreateDatabases = true
        draft.syslogAccess = .unrestricted
        draft.groups = ["analysts", "Report Readers"]
        draft.validUntil = "2027-06-30"
        draft.connectionLimit = 5
        draft.sessionTimeout = 3_600
        draft.externalID = "ABC\"123"
        draft.roles = [RedshiftRoleMembership(role: "reader"), RedshiftRoleMembership(role: "sys:dba", adminOption: true)]
        let change = RedshiftUserSQL.create(draft)
        #expect(change.statements == [
            "CREATE USER jane\n  PASSWORD DISABLE\n  CREATEDB\n  SYSLOG ACCESS UNRESTRICTED\n  IN GROUP analysts, \"Report Readers\"\n  VALID UNTIL '2027-06-30'\n  CONNECTION LIMIT 5\n  SESSION TIMEOUT 3600\n  EXTERNALID \"ABC\"\"123\"",
            "GRANT ROLE reader TO jane",
            "GRANT ROLE \"sys:dba\" TO jane WITH ADMIN OPTION",
        ])
        #expect(change.secrets.isEmpty && change.runsInOneTransaction)

        var superuser = RedshiftUserDraft()
        superuser.name = "Boss"
        superuser.password = .set("Secret123A")
        superuser.isSuperuser = true
        let made = RedshiftUserSQL.create(superuser)
        #expect(made.redactedStatements == ["CREATE USER boss\n  PASSWORD '••••••••'\n  CREATEUSER"])
        #expect(made.statements[0].contains("'sha256|"))

        var federated = RedshiftUserDraft()
        federated.name = " Jane@example.com "
        federated.password = .disable
        federated.federation = .withGroups
        federated.roles = [RedshiftRoleMembership(role: "reader")]
        #expect(federated.keptName == "Jane@example.com" && federated.problems().isEmpty)
        let tied = RedshiftUserSQL.create(federated)
        #expect(tied.statements == ["CREATE USER \"Jane@example.com\"\n  PASSWORD DISABLE\n  FEDERATION WITH GROUPS", "GRANT ROLE reader TO \"Jane@example.com\""])
        #expect(tied.standalone == [0] && !tied.runsInOneTransaction && tied.standaloneReason?.contains("FEDERATION") == true)
        #expect(change.standaloneReason == nil)
    }

    @Test("ALTER USER: the rename first, the new MD5 password made with the new name, then options, groups and roles")
    func alterUser() {
        let jane = RedshiftUser(name: "jane", isSuperuser: true, groups: ["analysts"])
        var draft = RedshiftUserDraft(user: jane, roles: [RedshiftRoleMembership(role: "writer"), RedshiftRoleMembership(role: "auditor", adminOption: true)])
        draft.name = "Joan"
        draft.password = .set("NewPass123")
        draft.passwordHash = .md5
        draft.isSuperuser = false
        draft.canCreateDatabases = true
        draft.connectionLimit = 10
        draft.sessionTimeout = 600
        draft.validUntil = "2027-01-01"
        draft.groups = ["readers"]
        draft.roles = [RedshiftRoleMembership(role: "reader", adminOption: true), RedshiftRoleMembership(role: "auditor")]
        let hash = RedshiftPasswords.md5("NewPass123", user: "joan")
        let change = RedshiftUserSQL.alter(jane, to: draft, originalRoles: [RedshiftRoleMembership(role: "writer"),
                                                                            RedshiftRoleMembership(role: "auditor", adminOption: true)])
        #expect(change.statements == [
            "ALTER USER jane RENAME TO joan",
            "ALTER USER joan NOCREATEUSER",
            "ALTER USER joan PASSWORD '\(hash)' VALID UNTIL '2027-01-01'",
            "ALTER USER joan CREATEDB",
            "ALTER USER joan CONNECTION LIMIT 10",
            "ALTER USER joan SESSION TIMEOUT 600",
            "ALTER GROUP readers ADD USER joan",
            "ALTER GROUP analysts DROP USER joan",
            "GRANT ROLE reader TO joan WITH ADMIN OPTION",
            "REVOKE ROLE writer FROM joan",
            "REVOKE ADMIN OPTION FOR ROLE auditor FROM joan",
        ])
        #expect(change.secrets == ["'\(hash)'"] && change.redactedStatements[2] == "ALTER USER joan PASSWORD '••••••••' VALID UNTIL '2027-01-01'")
        // A federated user's ALTER USER runs only outside a transaction block, and nothing says which users are federated.
        #expect(change.standalone == Set(0...5) && !change.runsInOneTransaction && change.standaloneReason?.contains("federated") == true)

        let bob = RedshiftUser(name: "bob", connectionLimit: 3, sessionTimeout: 900, validUntil: "2026-12-31")
        var cleared = RedshiftUserDraft(user: bob)
        cleared.connectionLimit = nil
        cleared.sessionTimeout = nil
        cleared.validUntil = ""
        cleared.isSuperuser = true
        cleared.syslogAccess = .unrestricted
        #expect(RedshiftUserSQL.alter(bob, to: cleared).statements == [
            "ALTER USER bob VALID UNTIL 'infinity'",
            "ALTER USER bob CREATEUSER",
            "ALTER USER bob SYSLOG ACCESS UNRESTRICTED",
            "ALTER USER bob CONNECTION LIMIT UNLIMITED",
            "ALTER USER bob RESET SESSION TIMEOUT",
        ])
        var disabled = RedshiftUserDraft(user: bob)
        disabled.password = .disable
        disabled.externalID = "S-1-5-21"
        #expect(RedshiftUserSQL.alter(bob, to: disabled).statements == ["ALTER USER bob PASSWORD DISABLE", "ALTER USER bob EXTERNALID \"S-1-5-21\""])
        #expect(RedshiftUserSQL.alter(bob, to: RedshiftUserDraft(user: bob)).isEmpty)
        var moved = RedshiftUserDraft(user: bob)
        moved.groups = ["readers"]
        let joined = RedshiftUserSQL.alter(bob, to: moved)
        #expect(joined.statements == ["ALTER GROUP readers ADD USER bob"] && joined.runsInOneTransaction && joined.standaloneReason == nil)
        #expect(RedshiftUserSQL.drop("IAM:Jane") == "DROP USER \"IAM:Jane\"")
    }

    @Test("A user sheet's checks: a name, a password or none, no renaming without a new one, superusers keep theirs")
    func userProblems() {
        #expect(RedshiftUserDraft().problems() == ["Type the user’s name.", "Type a password, or choose No password."])
        var draft = RedshiftUserDraft()
        draft.name = "Public"
        draft.password = .disable
        draft.isSuperuser = true
        draft.sessionTimeout = 30
        draft.connectionLimit = -1
        #expect(draft.problems() == [
            "A user can’t be named PUBLIC.",
            "A superuser must have a password: Redshift doesn’t let one be turned off.",
            "An idle session timeout is from 60 seconds to 1,728,000 seconds (20 days).",
            "A connection limit is a whole number of connections.",
        ])
        var external = RedshiftUserDraft()
        external.name = "jane"
        external.password = .set("weak")
        external.externalID = "ABC123"
        external.federation = .withoutGroups
        #expect(external.problems() == [
            "A password is 8 to 64 characters long.",
            "A user with an identity provider ID signs in through the provider: choose No password.",
            "A user can’t have both an identity provider ID and federation.",
        ])
        let jane = RedshiftUser(name: "jane")
        var renamed = RedshiftUserDraft(user: jane)
        renamed.name = "joan"
        #expect(renamed.problems(updating: jane, signedInAs: "Jane") == [
            "You can’t rename the user you’re signed in as.",
            "Renaming a user clears its password: type a new one, or choose No password.",
        ])
        renamed.password = .set("Secret123A")
        #expect(renamed.problems(updating: jane, signedInAs: "admin").isEmpty)
        var federated = RedshiftUserDraft(user: jane)
        federated.federation = .withGroups
        #expect(federated.problems(updating: jane).contains("Federation is set when a user is made."))
        var subject = RedshiftUserDraft()
        subject.name = "AWSIDC:" + String(repeating: "j", count: 115) + "\u{7}"
        subject.password = .disable
        subject.federation = .withoutGroups
        #expect(subject.problems() == [
            "A federated user’s name is its identity, which can’t have a colon.",
            "A federated user’s name is at most 120 bytes long.",
            "A federated user’s name can’t have control characters.",
        ])
        #expect(RedshiftUserDraft(user: RedshiftUser(name: "rdsdb")).problems(updating: RedshiftUser(name: "rdsdb"))
            == ["rdsdb is Redshift’s own user, and can’t be changed."])
        let provided = RedshiftUser(name: "idp_user", externalID: "ABC123")
        #expect(RedshiftUserDraft(user: provided).problems(updating: provided).isEmpty)
    }

    @Test("Users, roles, role grants and system privileges from their views' rows")
    func rows() {
        let user = RedshiftUser(RedshiftAccessRow([
            "user_name": "jane", "user_id": "101", "createdb": "t", "superuser": "false", "catalog_update": "f", "connection_limit": "UNLIMITED",
            "syslog_access": "unrestricted", "session_timeout": "0", "external_user_id": "", "last_ddl_timestamp": "2026-12-01 10:00:00",
        ]))
        #expect(user?.name == "jane" && user?.userID == 101 && user?.canCreateDatabases == true && user?.isSuperuser == false)
        #expect(user?.connectionLimit == nil && user?.sessionTimeout == nil && user?.syslogAccess == .unrestricted && user?.externalID == "")
        let limited = RedshiftUser(RedshiftAccessRow(["user_name": "IAM:bob", "connection_limit": "4", "session_timeout": "900"]))
        #expect(limited?.connectionLimit == 4 && limited?.sessionTimeout == 900 && limited?.namespace == "IAM")
        #expect(RedshiftUser(RedshiftAccessRow(["user_id": "5"])) == nil)
        let role = RedshiftRole(RedshiftAccessRow(["role_id": "200", "role_name": "sys:dba", "role_owner": "", "external_id": ""]))
        #expect(role?.isSystem == true && role?.systemDescription?.contains("sys:operator") == true && role?.roleID == 200)
        #expect(RedshiftRole(name: "reader", owner: "admin").systemDescription == nil)
        let held = RedshiftRoleGrant(userRow: RedshiftAccessRow(["user_name": "jane", "role_name": "reader", "admin_option": "t"]))
        #expect(held == RedshiftRoleGrant(role: "reader", grantee: .user("jane"), adminOption: true))
        let nested = RedshiftRoleGrant(roleRow: RedshiftAccessRow(["role_name": "analyst", "granted_role_name": "reader"]))
        #expect(nested == RedshiftRoleGrant(role: "reader", grantee: .role("analyst")))
        let privilege = RedshiftSystemPrivilegeGrant(RedshiftAccessRow([
            "system_privilege": "create user", "identity_id": "200", "identity_name": "admins", "identity_type": "role",
        ]))
        #expect(privilege == RedshiftSystemPrivilegeGrant(privilege: "CREATE USER", grantee: .role("admins")))
    }

    @Test("Groups: members added and dropped by ALTER GROUP, and PG_GROUP's member lists")
    func groups() {
        #expect(RedshiftGroupSQL.create("analysts", users: ["jane", "IAM:Bob"]) == "CREATE GROUP analysts WITH USER jane, \"IAM:Bob\"")
        #expect(RedshiftGroupSQL.create("readers") == "CREATE GROUP readers")
        #expect(RedshiftGroupSQL.membershipChanges(of: "analysts", from: ["jane", "bob"], to: ["bob", "amy", "lee"])
            == ["ALTER GROUP analysts ADD USER amy, lee", "ALTER GROUP analysts DROP USER jane"])
        #expect(RedshiftGroupSQL.membershipChanges(of: "analysts", from: ["jane"], to: ["jane"]).isEmpty)
        #expect(RedshiftGroupSQL.rename("analysts", to: "Report Readers") == "ALTER GROUP analysts RENAME TO \"Report Readers\"")
        #expect(RedshiftGroupSQL.drop("analysts") == "DROP GROUP analysts")
        #expect(RedshiftGroup.memberIDs("{100,101}") == [100, 101] && RedshiftGroup.memberIDs("{}").isEmpty && RedshiftGroup.memberIDs(nil).isEmpty)
    }

    @Test("Roles: CREATE ROLE with an external ID, granted to users and roles, the admin option only to users, no loops")
    func roles() {
        #expect(RedshiftRoleSQL.create("reader") == "CREATE ROLE reader")
        #expect(RedshiftRoleSQL.create("myidc:Audit Team", externalID: "8a5b-41") == "CREATE ROLE \"myidc:Audit Team\" EXTERNALID \"8a5b-41\"")
        #expect(RedshiftRoleSQL.rename("reader", to: "viewer") == "ALTER ROLE reader RENAME TO viewer")
        #expect(RedshiftRoleSQL.setOwner("reader", to: "jane") == "ALTER ROLE reader OWNER TO jane")
        #expect(RedshiftRoleSQL.setExternalID("reader", "XYZ") == "ALTER ROLE reader EXTERNALID TO \"XYZ\"")
        #expect(RedshiftRoleSQL.drop("reader") == "DROP ROLE reader" && RedshiftRoleSQL.drop("reader", force: true) == "DROP ROLE reader FORCE")
        #expect(RedshiftRoleSQL.grant(["reader", "sys:monitor"], to: .user("jane"), withAdminOption: true)
            == "GRANT ROLE reader, ROLE \"sys:monitor\" TO jane WITH ADMIN OPTION")
        #expect(RedshiftRoleSQL.grant(["reader"], to: .role("analyst"), withAdminOption: true) == "GRANT ROLE reader TO ROLE analyst")
        #expect(RedshiftRoleSQL.revoke(["reader"], from: .role("analyst")) == "REVOKE ROLE reader FROM ROLE analyst")
        #expect(RedshiftRoleSQL.revoke(["reader"], from: .user("jane"), adminOptionOnly: true) == "REVOKE ADMIN OPTION FOR ROLE reader FROM jane")

        let toRole = RedshiftRoleSQL.membershipChanges(of: .role("analyst"), from: [RedshiftRoleMembership(role: "writer")],
                                                       to: [RedshiftRoleMembership(role: "reader", adminOption: true)])
        #expect(toRole.statements == ["GRANT ROLE reader TO ROLE analyst", "REVOKE ROLE writer FROM ROLE analyst"])
        let toUser = RedshiftRoleSQL.membershipChanges(of: .user("jane"), from: [RedshiftRoleMembership(role: "a"), RedshiftRoleMembership(role: "b")],
                                                       to: [RedshiftRoleMembership(role: "a", adminOption: true), RedshiftRoleMembership(role: "c"),
                                                            RedshiftRoleMembership(role: "d", adminOption: true), RedshiftRoleMembership(role: "e")])
        #expect(toUser.statements == ["GRANT ROLE c, ROLE e TO jane", "GRANT ROLE d TO jane WITH ADMIN OPTION", "REVOKE ROLE b FROM jane",
                                      "GRANT ROLE a TO jane WITH ADMIN OPTION"])

        let grants = [RedshiftRoleGrant(role: "reader", grantee: .role("analyst")), RedshiftRoleGrant(role: "analyst", grantee: .role("lead")),
                      RedshiftRoleGrant(role: "lead", grantee: .user("jane"))]
        #expect(RedshiftRoleSQL.heldRoles(of: .user("jane"), grants: grants) == ["lead", "analyst", "reader"])
        #expect(RedshiftRoleSQL.grantRefusal("lead", to: .role("reader"), grants: grants)
            == "lead already has reader, so granting lead to reader would make a loop.")
        #expect(RedshiftRoleSQL.grantRefusal("reader", to: .role("reader"), grants: grants) == "A role can’t be granted to itself.")
        #expect(RedshiftRoleSQL.grantRefusal("reader", to: .group("analysts"), grants: grants) == "A role can be granted only to users and to roles.")
        #expect(RedshiftRoleSQL.grantRefusal("reader", to: .everyone, grants: grants) != nil)
        #expect(RedshiftRoleSQL.grantRefusal("reader", to: .role("lead"), grants: grants) == nil)
        #expect(RedshiftRoleSQL.grantRefusal("lead", to: .user("bob"), grants: grants) == nil)
    }

    @Test("System privileges go to roles one statement each, in GRANT's order")
    func systemPrivileges() {
        #expect(RedshiftSystemPrivilege.all.count == 34 && Set(RedshiftSystemPrivilege.all).count == 34)
        #expect(RedshiftRoleSQL.grantSystem(["CREATE USER", "ALTER USER"], to: "admins") == "GRANT CREATE USER, ALTER USER TO ROLE admins")
        #expect(RedshiftRoleSQL.revokeSystem(["IGNORE RLS"], from: "Auditors") == "REVOKE IGNORE RLS FROM ROLE \"Auditors\"")
        #expect(RedshiftRoleSQL.systemPrivilegeChanges(of: "admins", from: ["VACUUM", "CREATE USER"], to: ["CREATE USER", "ANALYZE", "ACCESS SYSTEM TABLE"])
            == ["GRANT ACCESS SYSTEM TABLE TO ROLE admins", "GRANT ANALYZE TO ROLE admins", "REVOKE VACUUM FROM ROLE admins"])
        #expect(RedshiftSystemRole.allCases.map(\.rawValue) == ["sys:monitor", "sys:operator", "sys:dba", "sys:superuser", "sys:secadmin"])
    }
}
