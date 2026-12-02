import Foundation
import Testing
@testable import PuggleDBKit

/// Accounts: reading users and roles with their options, roles and reservations; the server’s account settings; the
/// statements that create, change and drop accounts; and what’s wrong with a draft.
@Suite("MySQL accounts", .timeLimit(.minutes(1)))
struct MySQLAccountTests {
    static let accountColumns = ["user", "host", "plugin", "has_password", "locked", "expired", "password_changed", "lifetime", "history", "reuse_days",
                                 "require_current", "max_questions", "max_updates", "max_connections", "max_user_connections", "ssl_type", "ssl_cipher",
                                 "x509_issuer", "x509_subject", "failed_attempts", "lock_days", "has_secondary", "comment", "attributes"]

    static func accountRow(_ user: String, host: String = "%", plugin: String = "caching_sha2_password", hasPassword: String = "1", locked: String = "N",
                           expired: String = "N", lifetime: String? = nil, history: String? = nil, reuse: String? = nil, requireCurrent: String? = nil,
                           limits: [String] = ["0", "0", "0", "0"], ssl: [String?] = ["", "", "", ""], failed: String? = nil, lockDays: String? = nil,
                           secondary: String? = "0", comment: String? = nil, attributes: String? = nil) -> RelationalRow {
        [user, host, plugin, hasPassword, locked, expired, "1764590400", lifetime, history, reuse, requireCurrent] + limits.map { Optional($0) } + ssl
            + [failed, lockDays, secondary, comment, attributes]
    }

    static func session(server: MySQLServerInfo = MySQLServerAdminTest.mysql80, accounts: [RelationalRow], edges: [RelationalRow] = [],
                        defaults: [RelationalRow] = []) -> MySQLServerAdminTestSession {
        MySQLServerAdminTestSession(server: server, replies: [
            ("FROM mysql.user u", MySQLServerAdminTest.rows(accountColumns, accounts)),
            ("mysql.role_edges", MySQLServerAdminTest.rows(["FROM_USER", "FROM_HOST", "TO_USER", "TO_HOST", "WITH_ADMIN_OPTION"], edges)),
            ("mysql.default_roles", MySQLServerAdminTest.rows(["USER", "HOST", "DEFAULT_ROLE_USER", "DEFAULT_ROLE_HOST"], defaults)),
        ])
    }

    // MARK: Reading

    @Test("Accounts read every option, never a password hash, and roles from CREATE ROLE or a grant: catches roles listed as locked users")
    func readingAccounts() async throws {
        let session = Self.session(accounts: [
            Self.accountRow("app", lifetime: "90", history: "5", reuse: "365", requireCurrent: "Y", limits: ["100", "10", "5", "2"], ssl: ["ANY", "", "", ""],
                            failed: "3", lockDays: "-1", secondary: "1", comment: "Billing", attributes: "{\"team\": \"ops\"}"),
            Self.accountRow("reporting", hasPassword: "0", locked: "Y", expired: "Y"),
            Self.accountRow("legacy", plugin: "mysql_native_password", lifetime: "0", ssl: ["SPECIFIED", "AES256-SHA", "/CN=CA", "/CN=client"]),
            Self.accountRow("grouped", hasPassword: "1", locked: "Y"),
        ], edges: [["reporting", "%", "app", "%", "Y"], ["grouped", "%", "legacy", "%", "N"]], defaults: [["app", "%", "reporting", "%"]])
        let accounts = try await MySQLAccounts.accounts(session: session)
        #expect(accounts.map(\.name.user) == ["app", "grouped", "legacy", "reporting"])
        #expect(!session.sentSQL[0].contains("SELECT u.authentication_string"))
        let app = try #require(accounts.first { $0.name.user == "app" })
        #expect(!app.isRole && app.plugin == .cachingSHA2 && app.hasPassword && app.hasSecondaryPassword)
        #expect(app.passwordOptions == MySQLPasswordOptions(lifetime: .days(90), history: 5, reuseIntervalDays: 365, requiresCurrent: .required,
                                                            failedLoginAttempts: 3, lockTime: .unbounded))
        #expect(app.limits == MySQLResourceLimits(queriesPerHour: 100, updatesPerHour: 10, connectionsPerHour: 5, userConnections: 2))
        #expect(app.tls == .ssl && app.comment == "Billing" && app.attributes == "{\"team\": \"ops\"}")
        #expect(app.roles == [MySQLRoleGrant(role: MySQLAccountName(user: "reporting"), withAdminOption: true)])
        #expect(app.defaultRoles == [MySQLAccountName(user: "reporting")])
        #expect(app.passwordLastChanged == Date(timeIntervalSince1970: 1_764_590_400))
        let reporting = try #require(accounts.first { $0.name.user == "reporting" })
        #expect(reporting.isRole && reporting.members == [MySQLAccountName(user: "app")])
        let grouped = try #require(accounts.first { $0.name.user == "grouped" })
        #expect(grouped.isRole, "An account granted as a role is a role even with a password.")
        let legacy = try #require(accounts.first { $0.name.user == "legacy" })
        #expect(legacy.passwordOptions.lifetime == .never && legacy.plugin == .native)
        #expect(legacy.tls == .specified(issuer: "/CN=CA", subject: "/CN=client", cipher: "AES256-SHA"))
    }

    @Test("Aurora’s own accounts and MySQL’s are flagged, IAM users have no password, and Aurora’s names mean nothing elsewhere: catches rdsadmin offered for editing")
    func reservations() async throws {
        let rows = [Self.accountRow("rdsadmin", host: "localhost"), Self.accountRow("rds_superuser_role", hasPassword: "0", locked: "Y", expired: "Y"),
                    Self.accountRow("mysql.sys", host: "localhost", locked: "Y"), Self.accountRow("jane_iam", plugin: "AWSAuthenticationPlugin"),
                    Self.accountRow("AWS_LOAD_S3_ACCESS", hasPassword: "0", locked: "Y", expired: "Y")]
        let aurora = try await MySQLAccounts.accounts(session: Self.session(server: MySQLServerAdminTest.aurora3, accounts: rows))
        func account(_ user: String, in list: [MySQLAccount]) -> MySQLAccount? { list.first { $0.name.user == user } }
        #expect(account("rdsadmin", in: aurora)?.reservation == .aurora)
        #expect(account("rds_superuser_role", in: aurora)?.reservation == .aurora)
        #expect(account("AWS_LOAD_S3_ACCESS", in: aurora)?.reservation == .aurora)
        #expect(account("mysql.sys", in: aurora)?.reservation == .mysql)
        let iam = try #require(account("jane_iam", in: aurora))
        #expect(iam.usesIAM && !iam.hasPassword && iam.reservation == nil)
        let plain = try await MySQLAccounts.accounts(session: Self.session(server: MySQLServerAdminTest.mysql80, accounts: rows))
        #expect(account("rdsadmin", in: plain)?.reservation == nil)
        #expect(account("mysql.sys", in: plain)?.reservation == .mysql)
        let problems = MySQLAccounts.problems(MySQLAccountDraft(try #require(account("rdsadmin", in: aurora))), existing: account("rdsadmin", in: aurora),
                                              server: MySQLServerAdminTest.aurora3)
        #expect(problems == ["rdsadmin belongs to Amazon Aurora, which doesn’t let anyone change it."])
    }

    @Test("Columns a version lacks are read as NULL: catches the accounts query failing on MySQL 8.0.13 for User_attributes")
    func olderVersionsQuery() {
        let old = MySQLAccountStatements.accountsQuery(server: MySQLServerInfo(versionString: "8.0.12"))
        #expect(!old.contains("User_attributes") && !old.contains("Password_require_current"))
        let current = MySQLAccountStatements.accountsQuery(server: MySQLServerAdminTest.mysql80)
        #expect(current.contains("u.User_attributes") && current.contains("u.Password_require_current"))
    }

    @Test("Account settings read 8.4’s authentication_policy for the default plug-in, and the password validator’s length: catches 8.4 failing on default_authentication_plugin")
    func settings() async throws {
        let session = MySQLServerAdminTestSession(server: MySQLServerAdminTest.mysql84, replies: [
            ("@@default_password_lifetime", MySQLServerAdminTest.rows(["lifetime", "history", "reuse", "require_current", "mandatory_roles", "all_roles", "partial_revokes",
                                                                "default_plugin"], [["0", "3", "30", "1", "`analyst`@`%`", "0", "1", "*,,"]])),
            ("validate", MySQLServerAdminTest.rows(["Variable_name", "Value"], [["validate_password.length", "12"], ["validate_password.policy", "MEDIUM"]])),
        ])
        let settings = try await MySQLAccounts.settings(session: session)
        #expect(session.sentSQL[0].contains("@@authentication_policy") && !session.sentSQL[0].contains("default_authentication_plugin"))
        #expect(settings == MySQLAccountSettings(passwordHistory: 3, passwordReuseInterval: 30, passwordRequireCurrent: true, mandatoryRoles: "`analyst`@`%`",
                                                 defaultPlugin: .cachingSHA2, partialRevokes: true, validatesPasswords: true, minimumPasswordLength: 12))
        let native = MySQLAccountStatements.settings(from: MySQLServerAdmin.Rows(Scripted.result(["default_plugin"], [["*:mysql_native_password,,"]])).first,
                                                     validation: [])
        #expect(native.defaultPlugin == .native && !native.validatesPasswords)
        #expect(MySQLAccounts.authenticationChoices(server: MySQLServerAdminTest.aurora3) == [.native, .cachingSHA2, .awsIAM])
        #expect(MySQLAccounts.authenticationChoices(server: MySQLServerAdminTest.mysql84) == [.cachingSHA2, .native])
    }

    @Test("Account names parse every quoting MySQL accepts, and default to any host: catches 'jane'@'localhost' read as a user named with quotes")
    func accountNames() {
        #expect(MySQLAccountName(parsing: "`jane`@`%`") == MySQLAccountName(user: "jane"))
        #expect(MySQLAccountName(parsing: "'jane'@'localhost'") == MySQLAccountName(user: "jane", host: "localhost"))
        #expect(MySQLAccountName(parsing: "\"a b\"@\"10.0.%\"") == MySQLAccountName(user: "a b", host: "10.0.%"))
        #expect(MySQLAccountName(parsing: "jane@10.0.0.0/255.255.255.0") == MySQLAccountName(user: "jane", host: "10.0.0.0/255.255.255.0"))
        #expect(MySQLAccountName(parsing: "jane") == MySQLAccountName(user: "jane", host: "%"))
        #expect(MySQLAccountName(parsing: "`we``ird`@`%`")?.user == "we`ird")
        #expect(MySQLAccountName(parsing: "") == nil)
        #expect(MySQLAccountName(parsing: "'open") == nil)
        #expect(MySQLAccountName(user: "a`b", host: "%").sqlName == "`a``b`@`%`")
        #expect([MySQLAccountName(user: "b"), MySQLAccountName(user: "a", host: "z"), MySQLAccountName(user: "a", host: "b")].sorted().map(\.description)
            == ["a@b", "a@z", "b@%"])
    }

    // MARK: Writing

    @Test("CREATE USER writes every option set, in the order MySQL takes, then roles, default roles and PASSWORD EXPIRE: catches DEFAULT ROLE set before the role is granted")
    func createUser() {
        let draft = MySQLAccountDraft(name: MySQLAccountName(user: "app", host: "10.0.%"), authentication: .password(.cachingSHA2), password: "Pa'ss\\1",
                                      expiresPasswordNow: true,
                                      passwordOptions: MySQLPasswordOptions(lifetime: .days(90), history: 5, reuseIntervalDays: 30, requiresCurrent: .optional,
                                                                            failedLoginAttempts: 3, lockTime: .days(2)),
                                      limits: MySQLResourceLimits(queriesPerHour: 1000, userConnections: 10), tls: .x509, isLocked: true, comment: "Billing",
                                      roles: [MySQLRoleGrant(role: MySQLAccountName(user: "reader")), MySQLRoleGrant(role: MySQLAccountName(user: "ops"), withAdminOption: true)],
                                      defaultRoles: [MySQLAccountName(user: "reader")])
        let change = MySQLAccounts.create(draft, server: MySQLServerAdminTest.mysql80)
        #expect(change.statements == [
            "CREATE USER `app`@`10.0.%` IDENTIFIED WITH caching_sha2_password BY 'Pa''ss\\\\1' REQUIRE X509 WITH MAX_QUERIES_PER_HOUR 1000 MAX_USER_CONNECTIONS 10 PASSWORD EXPIRE INTERVAL 90 DAY PASSWORD HISTORY 5 PASSWORD REUSE INTERVAL 30 DAY PASSWORD REQUIRE CURRENT OPTIONAL FAILED_LOGIN_ATTEMPTS 3 PASSWORD_LOCK_TIME 2 ACCOUNT LOCK COMMENT 'Billing'",
            "GRANT `reader`@`%` TO `app`@`10.0.%`",
            "GRANT `ops`@`%` TO `app`@`10.0.%` WITH ADMIN OPTION",
            "SET DEFAULT ROLE `reader`@`%` TO `app`@`10.0.%`",
            "ALTER USER `app`@`10.0.%` PASSWORD EXPIRE",
        ])
        #expect(change.secrets == ["'Pa''ss\\\\1'"])
        #expect(!change.redactedScript.contains("Pa''ss"))
        #expect(MySQLAccounts.problems(draft, server: MySQLServerAdminTest.mysql80).isEmpty)
    }

    @Test("An IAM user on Aurora is made with AWSAuthenticationPlugin AS 'RDS' and a note, and refused on MySQL: catches IAM users made with a password")
    func createIAMUser() {
        let draft = MySQLAccountDraft(name: MySQLAccountName(user: "jane_iam"), authentication: .awsIAM, tls: .ssl)
        let change = MySQLAccounts.create(draft, server: MySQLServerAdminTest.aurora3)
        #expect(change.statements == ["CREATE USER `jane_iam`@`%` IDENTIFIED WITH AWSAuthenticationPlugin AS 'RDS' REQUIRE SSL"])
        #expect(change.notes.contains { $0.contains("rds-db:connect") })
        #expect(MySQLAccounts.problems(draft, server: MySQLServerAdminTest.aurora3).isEmpty)
        #expect(MySQLAccounts.problems(draft, server: MySQLServerAdminTest.mysql80)
            == ["IAM database authentication is Amazon Aurora’s; this MySQL server doesn’t have AWSAuthenticationPlugin."])
    }

    @Test("A role is made with CREATE ROLE, then its comment and roles: catches CREATE ROLE given a password clause MySQL refuses")
    func createRole() {
        let draft = MySQLAccountDraft(kind: .role, name: MySQLAccountName(user: "analyst"), authentication: .none, comment: "Read-only analysts",
                                      roles: [MySQLRoleGrant(role: MySQLAccountName(user: "reader"))], defaultRoles: [])
        let change = MySQLAccounts.create(draft, server: MySQLServerAdminTest.mysql84)
        #expect(change.statements == ["CREATE ROLE `analyst`@`%`", "ALTER USER `analyst`@`%` COMMENT 'Read-only analysts'", "GRANT `reader`@`%` TO `analyst`@`%`"])
        #expect(MySQLAccounts.problems(draft, server: MySQLServerAdminTest.mysql84).isEmpty)
    }

    @Test("ALTER USER renames first and writes only what changed, in one statement: catches unchanged options rewritten, which can need privileges the change doesn’t")
    func alterUser() {
        let account = MySQLAccount(name: MySQLAccountName(user: "app"), plugin: .cachingSHA2, hasSecondaryPassword: true, isLocked: true,
                                   passwordOptions: MySQLPasswordOptions(lifetime: .days(90), history: 5),
                                   limits: MySQLResourceLimits(queriesPerHour: 1000), tls: .ssl, comment: "Old",
                                   roles: [MySQLRoleGrant(role: MySQLAccountName(user: "reader")), MySQLRoleGrant(role: MySQLAccountName(user: "ops"), withAdminOption: true)],
                                   defaultRoles: [MySQLAccountName(user: "reader")])
        var draft = MySQLAccountDraft(account)
        draft.name = MySQLAccountName(user: "billing")
        draft.password = "New-Pass-2"
        draft.retainsCurrentPassword = true
        draft.passwordOptions.lifetime = .serverDefault
        draft.limits.queriesPerHour = 0
        draft.isLocked = false
        draft.comment = nil
        draft.roles = [MySQLRoleGrant(role: MySQLAccountName(user: "ops")), MySQLRoleGrant(role: MySQLAccountName(user: "writer"), withAdminOption: true)]
        draft.defaultRoles = []
        let change = MySQLAccounts.alter(account, to: draft, server: MySQLServerAdminTest.mysql80)
        #expect(change.statements == [
            "RENAME USER `app`@`%` TO `billing`@`%`",
            "ALTER USER `billing`@`%` IDENTIFIED BY 'New-Pass-2' RETAIN CURRENT PASSWORD WITH MAX_QUERIES_PER_HOUR 0 PASSWORD EXPIRE DEFAULT ACCOUNT UNLOCK COMMENT ''",
            "REVOKE `ops`@`%`, `reader`@`%` FROM `billing`@`%`",
            "GRANT `ops`@`%` TO `billing`@`%`",
            "GRANT `writer`@`%` TO `billing`@`%` WITH ADMIN OPTION",
            "SET DEFAULT ROLE NONE TO `billing`@`%`",
        ])
        #expect(change.secrets == ["'New-Pass-2'"])
        #expect(change.notes.contains { $0.contains("DEFINER") })
        #expect(MySQLAccounts.alter(account, to: MySQLAccountDraft(account), server: MySQLServerAdminTest.mysql80).isEmpty)
    }

    @Test("Changing the plug-in needs a new password and writes IDENTIFIED WITH, and REPLACE gives the current password: catches a plug-in change that empties the password")
    func alterPlugin() {
        let account = MySQLAccount(name: MySQLAccountName(user: "old"), plugin: .native)
        var draft = MySQLAccountDraft(account)
        draft.authentication = .password(.cachingSHA2)
        #expect(MySQLAccounts.problems(draft, existing: account, server: MySQLServerAdminTest.mysql84) == ["Changing how the account signs in needs a new password."])
        #expect(MySQLAccounts.alter(account, to: draft, server: MySQLServerAdminTest.mysql84).refusal == "Changing how the account signs in needs a new password.")
        draft.password = "Fresh-1"
        #expect(MySQLAccounts.alter(account, to: draft, server: MySQLServerAdminTest.mysql84).statements
            == ["ALTER USER `old`@`%` IDENTIFIED WITH caching_sha2_password BY 'Fresh-1'"])
        var own = MySQLAccountDraft(account)
        own.password = "Next-2"
        own.currentPassword = "Now-1"
        own.discardsOldPassword = false
        own.expiresPasswordNow = true
        let change = MySQLAccounts.alter(account, to: own, server: MySQLServerAdminTest.mysql84)
        #expect(change.statements == ["ALTER USER `old`@`%` IDENTIFIED BY 'Next-2' REPLACE 'Now-1'", "ALTER USER `old`@`%` PASSWORD EXPIRE"])
        #expect(change.redactedScript == "ALTER USER `old`@`%` IDENTIFIED BY '••••••••' REPLACE '••••••••';\nALTER USER `old`@`%` PASSWORD EXPIRE;")
        var toIAM = MySQLAccountDraft(account)
        toIAM.authentication = .awsIAM
        #expect(MySQLAccounts.alter(account, to: toIAM, server: MySQLServerAdminTest.aurora3).statements
            == ["ALTER USER `old`@`%` IDENTIFIED WITH AWSAuthenticationPlugin AS 'RDS'"])
    }

    @Test("A draft’s problems name what MySQL would refuse: catches a missing password, out-of-range values, options older servers lack and ungranted default roles")
    func draftProblems() {
        var draft = MySQLAccountDraft(name: MySQLAccountName(user: "", host: ""), authentication: .password(.cachingSHA2))
        draft.passwordOptions.lifetime = .days(0)
        draft.passwordOptions.failedLoginAttempts = 40_000
        draft.limits.updatesPerHour = -1
        draft.defaultRoles = [MySQLAccountName(user: "ghost")]
        draft.retainsCurrentPassword = true
        let problems = MySQLAccounts.problems(draft, server: MySQLServerAdminTest.mysql80)
        #expect(MySQLAccounts.create(draft, server: MySQLServerAdminTest.mysql80).refusal == "Enter a password for the new account.")
        #expect(problems.contains("Enter the account’s user name."))
        #expect(problems.contains("Enter the host the account connects from, or % for anywhere."))
        #expect(problems.contains("Enter a password for the new account."))
        #expect(problems.contains("A password lifetime is a number of days from 1 to 65,535."))
        #expect(problems.contains("Failed sign-ins before locking is a number from 0 to 32,767."))
        #expect(problems.contains("Resource limits can’t be negative."))
        #expect(problems.contains("Default roles must be granted to the account first: ghost@% isn’t."))
        #expect(problems.contains("Keeping the current password as a second one needs a new password."))
        var old = MySQLAccountDraft(name: MySQLAccountName(user: "x"), password: "p")
        old.passwordOptions.failedLoginAttempts = 3
        old.comment = "c"
        let oldProblems = MySQLAccounts.problems(old, server: MySQLServerAdminTest.mysql8019)
        #expect(oldProblems.contains("Account comments need MySQL 8.0.21 or later."))
        #expect(!oldProblems.contains("Locking an account after failed sign-ins needs MySQL 8.0.19 or later."))
        #expect(MySQLAccounts.problems(old, server: MySQLServerInfo(versionString: "8.0.18")).contains("Locking an account after failed sign-ins needs MySQL 8.0.19 or later."))
    }

    @Test("Dropping writes DROP USER or DROP ROLE with a note about what follows: catches roles dropped with DROP USER and no word about their members")
    func dropAccounts() {
        let user = MySQLAccounts.drop(MySQLAccount(name: MySQLAccountName(user: "app")))
        #expect(user.statements == ["DROP USER `app`@`%`"] && user.notes.contains { $0.contains("DEFINER") })
        let role = MySQLAccounts.drop(MySQLAccount(name: MySQLAccountName(user: "reader"), isRole: true, members: [MySQLAccountName(user: "a"), MySQLAccountName(user: "b")]))
        #expect(role.statements == ["DROP ROLE `reader`@`%`"] && role.notes == ["The role is taken from the 2 accounts it’s granted to."])
        #expect(MySQLAccounts.lock(MySQLAccountName(user: "a"), server: MySQLServerAdminTest.mysql80).statements == ["ALTER USER `a`@`%` ACCOUNT LOCK"])
        #expect(MySQLAccounts.unlock(MySQLAccountName(user: "a"), server: MySQLServerAdminTest.mysql80).statements == ["ALTER USER `a`@`%` ACCOUNT UNLOCK"])
        #expect(MySQLAccounts.expirePassword(MySQLAccountName(user: "a"), server: MySQLServerAdminTest.mysql80).statements == ["ALTER USER `a`@`%` PASSWORD EXPIRE"])
    }

    @Test("Generated passwords are long, varied and need no quoting: catches a weak or quote-breaking generated password")
    func generatedPasswords() {
        let first = MySQLAccounts.generatePassword()
        let second = MySQLAccounts.generatePassword()
        #expect(first.count == 24 && first != second)
        #expect(MySQLAccounts.generatePassword(length: 4).count == 12)
        #expect(!first.contains("'") && !first.contains("\\") && !first.contains("`") && !first.contains("\""))
    }
}
