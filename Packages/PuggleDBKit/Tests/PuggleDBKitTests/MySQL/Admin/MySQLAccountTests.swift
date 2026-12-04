import Foundation
import Testing
@testable import PuggleDBKit

/// Accounts: reading users and roles with their options, roles and reservations; the server’s account settings; the
/// statements that create, change and drop accounts; and what’s wrong with a draft.
@Suite("MySQL accounts", .timeLimit(.minutes(1)))
struct MySQLAccountTests {
    static let accountColumns = ["user", "host", "plugin", "has_password", "locked", "expired", "password_changed", "lifetime", "history", "reuse_days",
                                 "require_current", "max_questions", "max_updates", "max_connections", "max_user_connections", "ssl_type", "ssl_cipher",
                                 "x509_issuer", "x509_subject", "failed_attempts", "lock_days", "has_secondary", "comment", "attributes", "restrictions"]

    static func accountRow(_ user: String, host: String = "%", plugin: String = "caching_sha2_password", hasPassword: String = "1", locked: String = "N",
                           expired: String = "N", lifetime: String? = nil, history: String? = nil, reuse: String? = nil, requireCurrent: String? = nil,
                           limits: [String] = ["0", "0", "0", "0"], ssl: [String?] = ["", "", "", ""], failed: String? = nil, lockDays: String? = nil,
                           secondary: String? = "0", comment: String? = nil, attributes: String? = nil, restrictions: String? = nil) -> RelationalRow {
        [user, host, plugin, hasPassword, locked, expired, "1764590400", lifetime, history, reuse, requireCurrent] + limits.map { Optional($0) } + ssl
            + [failed, lockDays, secondary, comment, attributes, restrictions]
    }

    static func session(server: MySQLServerInfo = MySQLServerAdminTest.mysql80, accounts: [RelationalRow], edges: [RelationalRow] = [],
                        defaults: [RelationalRow] = []) -> MySQLServerAdminTestSession {
        MySQLServerAdminTestSession(server: server, replies: replies(accounts: accounts, edges: edges, defaults: defaults))
    }

    /// What a server with these accounts and roles answers.
    static func replies(accounts: [RelationalRow], edges: [RelationalRow] = [], defaults: [RelationalRow] = []) -> [(String, [RelationalEvent])] {
        [("FROM mysql.user u", MySQLServerAdminTest.rows(accountColumns, accounts)),
         ("mysql.role_edges", MySQLServerAdminTest.rows(["FROM_USER", "FROM_HOST", "TO_USER", "TO_HOST", "WITH_ADMIN_OPTION"], edges)),
         ("mysql.default_roles", MySQLServerAdminTest.rows(["USER", "HOST", "DEFAULT_ROLE_USER", "DEFAULT_ROLE_HOST"], defaults))]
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

    @Test("An account’s partial revokes are read with it, by database and as MySQL names databases, and attributes that hold anything else leave the account readable: catches one odd attribute emptying the account list")
    func partialRevokes() async throws {
        // As MySQL 8.4 keeps them, for a database named Odd "name" `x, one named with a backslash, and PROCESS among them.
        let kept = #"[{"Database": "pugshop", "Privileges": ["SELECT", "PROCESS"]}, {"Database": "Odd \"name\" `x", "Privileges": ["DELETE"]}, "#
            + #"{"Database": "my\\_dc", "Privileges": ["DELETE"]}, {"Database": "mysql", "Privileges": ["UPDATE", "INSERT"]}]"#
        let app = MySQLAccountName(user: "app")
        let session = Self.session(accounts: [Self.accountRow("app", restrictions: kept), Self.accountRow("plain"),
                                              Self.accountRow("reader", hasPassword: "0", locked: "Y", expired: "Y",
                                                              restrictions: #"[{"Database": "pugshop", "Privileges": ["SELECT"]}]"#)])
        let accounts = try await MySQLAccounts.accounts(session: session)
        let expected = [MySQLPartialRevoke(account: app, database: "my\\_dc", privileges: ["DELETE"]),
                        MySQLPartialRevoke(account: app, database: "mysql", privileges: ["INSERT", "UPDATE"]),
                        MySQLPartialRevoke(account: app, database: "Odd \"name\" `x", privileges: ["DELETE"]),
                        MySQLPartialRevoke(account: app, database: "pugshop", privileges: ["SELECT", "PROCESS"])]
        #expect(accounts.first { $0.name == app }?.partialRevokes == expected)
        #expect(accounts.first { $0.name.user == "plain" }?.partialRevokes == [])
        #expect(accounts.first { $0.name.user == "reader" }.map { $0.isRole && $0.partialRevokes.map(\.database) == ["pugshop"] } == true)
        for text in [nil, "", "null", "{}", "[]", "not JSON", #"[1, {"Database": 3, "Privileges": ["SELECT"]}, {"Database": "x"}, {"Database": "y", "Privileges": []}]"#] {
            #expect(MySQLAccountStatements.partialRevokes(of: app, restrictions: text).isEmpty, "\(text ?? "NULL")")
        }
        // One account’s alone, as the Privileges sheet reads them.
        let one = MySQLServerAdminTestSession(replies: [("FROM mysql.user u", MySQLServerAdminTest.rows(["restrictions"], [[kept]]))])
        #expect(try await MySQLAccounts.partialRevokes(for: app, session: one) == expected)
        #expect(one.sentSQL.count == 1 && one.sentSQL[0].contains("$.Restrictions") && one.sentSQL[0].contains("u.User = 'app' AND u.Host = '%'"))
        let refused = MySQLServerAdminTestSession(replies: [("FROM mysql.user u", MySQLServerAdminTest.refused("SELECT command denied to user", number: 1142, sqlState: "42000"))])
        await #expect(throws: DatabaseError.self) { _ = try await MySQLAccounts.partialRevokes(for: app, session: refused) }
        // Before MySQL 8.0.16 there are none, and nothing is asked.
        let older = MySQLServerAdminTestSession(server: MySQLServerInfo(versionString: "8.0.15"), replies: [])
        #expect(try await MySQLAccounts.partialRevokes(for: app, session: older).isEmpty && older.sentSQL.isEmpty)
    }

    @Test("Columns a version lacks are read as NULL: catches the accounts query failing on MySQL 8.0.13 for User_attributes")
    func olderVersionsQuery() {
        let old = MySQLAccountStatements.accountsQuery(server: MySQLServerInfo(versionString: "8.0.12"))
        #expect(!old.contains("User_attributes") && !old.contains("Password_require_current"))
        let withoutPartialRevokes = MySQLAccountStatements.accountsQuery(server: MySQLServerInfo(versionString: "8.0.15"))
        #expect(withoutPartialRevokes.contains("u.User_attributes") && !withoutPartialRevokes.contains("Restrictions"))
        let current = MySQLAccountStatements.accountsQuery(server: MySQLServerAdminTest.mysql80)
        #expect(current.contains("u.User_attributes") && current.contains("u.Password_require_current") && current.contains("Restrictions"))
    }

    @Test("Account settings read 8.4’s authentication_policy for the default plug-in, and the password validator’s length: catches 8.4 failing on default_authentication_plugin")
    func settings() async throws {
        let session = MySQLServerAdminTestSession(server: MySQLServerAdminTest.mysql84, replies: [
            ("@@default_password_lifetime", MySQLServerAdminTest.rows(["lifetime", "history", "reuse", "require_current", "mandatory_roles", "all_roles", "partial_revokes",
                                                                "default_plugin"], [["0", "3", "30", "1", "`analyst`@`%`", "0", "1", "*,,"]])),
            ("validate", MySQLServerAdminTest.rows(["Variable_name", "Value"], [["validate_password.length", "12"], ["validate_password.policy", "LOW"]])),
        ])
        let settings = try await MySQLAccounts.settings(session: session)
        #expect(session.sentSQL[0].contains("@@authentication_policy") && !session.sentSQL[0].contains("default_authentication_plugin"))
        #expect(settings == MySQLAccountSettings(passwordHistory: 3, passwordReuseInterval: 30, passwordRequireCurrent: true, mandatoryRoles: "`analyst`@`%`",
                                                 defaultPlugin: .cachingSHA2, partialRevokes: true, validatesPasswords: true, minimumPasswordLength: 12,
                                                 passwordPolicy: MySQLPasswordPolicy(level: .low, length: 12, mixedCaseCount: 0, digitCount: 0, symbolCount: 0,
                                                                                     refusesUserName: false)))
        let native = MySQLAccountStatements.settings(from: MySQLServerAdmin.Rows(Scripted.result(["default_plugin"], [["*:mysql_native_password,,"]])).first,
                                                     validation: [])
        #expect(native.defaultPlugin == .native && !native.validatesPasswords && native.passwordPolicy == nil)
        #expect(MySQLAccounts.authenticationChoices(server: MySQLServerAdminTest.aurora3) == [.native, .cachingSHA2, .awsIAM])
        #expect(MySQLAccounts.authenticationChoices(server: MySQLServerAdminTest.aurora84) == [.cachingSHA2, .native, .awsIAM])
        #expect(MySQLAccounts.authenticationChoices(server: MySQLServerAdminTest.mysql80) == [.cachingSHA2, .native])
    }

    @Test("Only the plug-ins the server has are offered: mysql_native_password on MySQL 8.4 only where it’s turned on, never from 9.0, always on Aurora; and a new account on it is refused where it’s missing: catches a choice the server refuses with 1524")
    func pluginChoices() async throws {
        let mysql97 = MySQLServerInfo(versionString: "9.7.4")
        let mysql2610 = MySQLServerInfo(versionString: "26.10.0")
        let mysql84 = MySQLServerAdminTest.mysql84
        let loaded = MySQLAccountSettings(activePlugins: ["caching_sha2_password", "mysql_native_password", "sha256_password"])
        let off = MySQLAccountSettings(activePlugins: ["caching_sha2_password", "sha256_password"])
        #expect(MySQLAccounts.authenticationChoices(server: mysql84) == [.cachingSHA2])
        #expect(MySQLAccounts.authenticationChoices(server: mysql84, settings: loaded) == [.cachingSHA2, .native])
        #expect(MySQLAccounts.authenticationChoices(server: mysql84, settings: off) == [.cachingSHA2])
        #expect(MySQLAccounts.authenticationChoices(server: mysql97) == [.cachingSHA2] && MySQLAccounts.authenticationChoices(server: mysql2610) == [.cachingSHA2])
        #expect(MySQLAccounts.authenticationChoices(server: MySQLServerAdminTest.aurora84, settings: off) == [.cachingSHA2, .native, .awsIAM])
        let draft = MySQLAccountDraft(name: MySQLAccountName(user: "old_app"), authentication: .password(.native), password: "Pass-1-word")
        let missing = "This server doesn’t have mysql_native_password (MySQL 8.4 turns it off by default, and MySQL 9.0 removed it). Choose caching_sha2_password."
        #expect(MySQLAccounts.problems(draft, server: mysql97) == [missing])
        #expect(MySQLAccounts.problems(draft, server: mysql84, settings: off) == [missing])
        #expect(MySQLAccounts.problems(draft, server: mysql84, settings: loaded).isEmpty)
        #expect(MySQLAccounts.problems(draft, server: MySQLServerAdminTest.mysql80).isEmpty)
        // An account already on it that keeps its plug-in and password can still be changed.
        let existing = MySQLAccount(name: MySQLAccountName(user: "old_app"), plugin: .native)
        var edit = MySQLAccountDraft(existing)
        edit.comment = "legacy"
        #expect(MySQLAccounts.problems(edit, existing: existing, server: mysql97).isEmpty)
        // The plug-ins are read with the other settings.
        let session = MySQLServerAdminTestSession(server: mysql97, replies: [
            ("@@authentication_policy", MySQLServerAdminTest.rows(["default_plugin"], [["*"]])),
            ("information_schema.PLUGINS", MySQLServerAdminTest.rows(["name"], [["caching_sha2_password"], ["sha256_password"]])),
        ])
        let settings = try await MySQLAccounts.settings(session: session)
        #expect(settings.activePlugins == ["caching_sha2_password", "sha256_password"] && settings.defaultPlugin == .cachingSHA2)
        #expect(MySQLAccounts.create(MySQLAccountDraft(name: MySQLAccountName(user: "none"), authentication: .none), server: mysql97).refusal
            == "Choose how the new account signs in, and enter its password.")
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

    @Test("Accounts whose names differ only in how a letter is written (é, or e and a combining accent) are two accounts, as MySQL keeps them: in sets, by ID, in order and in the list read: catches the two shown as one")
    func namesTellCharactersApart() async throws {
        let composed = MySQLAccountName(user: "caf\u{E9}"), decomposed = MySQLAccountName(user: "cafe\u{301}")
        #expect(composed != decomposed && Set([composed, decomposed]).count == 2 && composed.id != decomposed.id)
        #expect((composed < decomposed) != (decomposed < composed))
        #expect(MySQLAccountName(user: "caf\u{E9}") == composed && Set([composed, MySQLAccountName(user: "caf\u{E9}")]).count == 1)
        #expect(MySQLAccountName(user: "app", host: "10.0.%").id == "`app`@`10.0.%`")
        let grants = [MySQLGrant(grantee: composed, level: .database("shop"), privileges: ["SELECT"]),
                      MySQLGrant(grantee: decomposed, level: .database("shop"), privileges: ["SELECT"])]
        #expect(Set(grants.map(\.id)).count == 2)
        let session = Self.session(accounts: [Self.accountRow("caf\u{E9}"), Self.accountRow("cafe\u{301}", locked: "Y")])
        let accounts = try await MySQLAccounts.accounts(session: session)
        #expect(accounts.count == 2 && Set(accounts.map(\.id)).count == 2, "\(accounts.map(\.name))")
        #expect(accounts.first { $0.name == decomposed }?.isLocked == true && accounts.first { $0.name == composed }?.isLocked == false)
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

    @Test("A draft follows what it didn’t change when the account is read again, so that only what’s left of its own change is written: catches a lock or a role another administrator gave meanwhile taken back")
    func draftFollows() {
        let (reader, writer, ops) = (MySQLAccountName(user: "reader"), MySQLAccountName(user: "writer"), MySQLAccountName(user: "ops"))
        let old = MySQLAccount(name: MySQLAccountName(user: "app"), passwordOptions: MySQLPasswordOptions(history: 5), limits: MySQLResourceLimits(queriesPerHour: 10),
                               comment: "Old", roles: [MySQLRoleGrant(role: reader), MySQLRoleGrant(role: ops)], defaultRoles: [reader])
        var draft = MySQLAccountDraft(old)
        draft.name.user = "billing"
        draft.limits.queriesPerHour = 500
        draft.comment = "New"
        draft.roles = [MySQLRoleGrant(role: reader), MySQLRoleGrant(role: writer)]
        // Renamed, as the draft says, and refused the rest; meanwhile locked, given a rule, and reader and ops changed by others.
        let now = MySQLAccount(name: MySQLAccountName(user: "billing"), isLocked: true, passwordOptions: MySQLPasswordOptions(history: 5, reuseIntervalDays: 30),
                               limits: MySQLResourceLimits(queriesPerHour: 10, userConnections: 2), tls: .ssl, comment: "Old",
                               roles: [MySQLRoleGrant(role: reader, withAdminOption: true), MySQLRoleGrant(role: ops, withAdminOption: true),
                                       MySQLRoleGrant(role: MySQLAccountName(user: "backup"))], defaultRoles: [reader, ops])
        draft.follow(now, from: old)
        #expect(MySQLAccounts.alter(now, to: draft, server: MySQLServerAdminTest.mysql80).statements == [
            "ALTER USER `billing`@`%` WITH MAX_QUERIES_PER_HOUR 500 COMMENT 'New'",
            "REVOKE `ops`@`%` FROM `billing`@`%`",
            "GRANT `writer`@`%` TO `billing`@`%`",
            "SET DEFAULT ROLE `reader`@`%` TO `billing`@`%`",
        ])
        #expect(MySQLAccounts.problems(draft, existing: now, server: MySQLServerAdminTest.mysql80).isEmpty)
        // Nothing left once the rest is applied too.
        var applied = now
        applied.limits.queriesPerHour = 500
        applied.comment = "New"
        applied.roles = [MySQLRoleGrant(role: reader, withAdminOption: true), MySQLRoleGrant(role: MySQLAccountName(user: "backup")), MySQLRoleGrant(role: writer)]
        applied.defaultRoles = [reader]
        draft.follow(applied, from: now)
        #expect(MySQLAccounts.alter(applied, to: draft, server: MySQLServerAdminTest.mysql80).isEmpty)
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
        draft.passwordOptions.history = 65_536
        draft.passwordOptions.reuseIntervalDays = 4_294_967_296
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
        #expect(problems.contains("Password history is a number of passwords from 0 to 65,535."))
        #expect(problems.contains("A password reuse interval is a number of days from 0 to 65,535."))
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

    @Test("Renaming or dropping an account whose user name isn’t ASCII also removes what MySQL leaves of it in mysql.procs_priv (under its name’s UTF-8 read as latin1, cut at 32), and a rename grants its privileges on routines again to the new name; never when an account has that other spelling, or the accounts aren’t known: catches rows left behind, and privileges on routines lost once privileges are flushed")
    func routinePrivilegesLeftBehind() {
        let server = MySQLServerAdminTest.mysql84
        let name = MySQLAccountName(user: "jürgen"), misspelled = MySQLAccountName(user: "jÃ¼rgen")
        let account = MySQLAccount(name: name)
        let grants = [MySQLGrant(grantee: name, level: .procedure(database: "shop", name: "p"), privileges: ["EXECUTE"]),
                      MySQLGrant(grantee: name, level: .function(database: "shop", name: "f"), privileges: ["ALTER ROUTINE", "EXECUTE"], withGrantOption: true),
                      MySQLGrant(grantee: name, level: .database("shop"), privileges: ["SELECT"])]
        let accounts = [name, MySQLAccountName(user: "app")]
        var draft = MySQLAccountDraft(account)
        draft.name = MySQLAccountName(user: "juergen")
        let regranted = MySQLAccounts.grantChanges(for: draft.name, from: [], to: grants.prefix(2).map { grant in
            var grant = grant
            grant.grantee = MySQLAccountName(user: "juergen")
            return grant
        }, server: server).statements
        #expect(regranted.count == 2, "\(regranted)")
        let renamed = MySQLAccounts.alter(account, to: draft, server: server, routineGrants: grants, accounts: accounts)
        #expect(renamed.statements == ["RENAME USER `jürgen`@`%` TO `juergen`@`%`"] + regranted + ["DROP USER IF EXISTS `jÃ¼rgen`@`%`"], "\(renamed.statements)")
        #expect(renamed.notes.contains { $0.contains("jÃ¼rgen@%") && $0.contains("juergen@%") }, "\(renamed.notes)")
        #expect(!renamed.warnings.contains { $0.contains("outside ASCII") }, "\(renamed.warnings)")
        // Renamed to another name outside ASCII, MySQL writes them wrongly again, as the warning says.
        draft.name = MySQLAccountName(user: "jürgen2")
        #expect(MySQLAccounts.alter(account, to: draft, server: server, routineGrants: grants, accounts: accounts).warnings.contains { $0.contains("outside ASCII") })
        // Only the host changes: what’s left under the old host is removed just the same.
        draft.name = MySQLAccountName(user: "jürgen", host: "10.0.%")
        #expect(MySQLAccounts.alter(account, to: draft, server: server, routineGrants: grants, accounts: accounts).statements.last == "DROP USER IF EXISTS `jÃ¼rgen`@`%`")
        // An account by that other spelling isn’t dropped, nor is anything when the accounts aren’t known.
        draft.name = MySQLAccountName(user: "juergen")
        let rename = ["RENAME USER `jürgen`@`%` TO `juergen`@`%`"] + regranted
        #expect(MySQLAccounts.alter(account, to: draft, server: server, routineGrants: grants, accounts: accounts + [misspelled]).statements == rename)
        #expect(MySQLAccounts.alter(account, to: draft, server: server, routineGrants: grants).statements == rename)
        // ASCII names, and changes that keep the name, are as before.
        let app = MySQLAccount(name: MySQLAccountName(user: "app"))
        var appDraft = MySQLAccountDraft(app)
        appDraft.name = MySQLAccountName(user: "billing")
        #expect(MySQLAccounts.alter(app, to: appDraft, server: server, routineGrants: [], accounts: accounts).statements == ["RENAME USER `app`@`%` TO `billing`@`%`"])
        var locked = MySQLAccountDraft(account)
        locked.isLocked = true
        #expect(MySQLAccounts.alter(account, to: locked, server: server, routineGrants: grants, accounts: accounts).statements == ["ALTER USER `jürgen`@`%` ACCOUNT LOCK"])

        // Dropped: DROP USER, or DROP ROLE for a role, then the other spelling, cut at 32 characters.
        let dropped = MySQLAccounts.drop(account, server: server, accounts: accounts)
        #expect(dropped.statements == ["DROP USER `jürgen`@`%`", "DROP USER IF EXISTS `jÃ¼rgen`@`%`"] && dropped.notes.contains { $0.contains("jÃ¼rgen@%") }, "\(dropped)")
        let role = MySQLAccount(name: MySQLAccountName(user: "rö"), isRole: true)
        #expect(MySQLAccounts.drop(role, server: server, accounts: [role.name]).statements == ["DROP ROLE `rö`@`%`", "DROP ROLE IF EXISTS `rÃ¶`@`%`"])
        let long = MySQLAccount(name: MySQLAccountName(user: "puggledb_" + String(repeating: "é", count: 20)))
        #expect(MySQLAccounts.drop(long, server: server, accounts: [long.name]).statements.last
            == "DROP USER IF EXISTS `puggledb_\(String(repeating: "Ã©", count: 11))Ã`@`%`")
        #expect(MySQLAccounts.drop(account, server: server, accounts: accounts + [misspelled]).statements == ["DROP USER `jürgen`@`%`"])
        #expect(MySQLAccounts.drop(account, server: server).statements == ["DROP USER `jürgen`@`%`"])
        #expect(MySQLAccounts.drop(app, server: server, accounts: accounts).statements == ["DROP USER `app`@`%`"])
    }

    @Test("A DROP USER or DROP ROLE made elsewhere (the explorer’s Drop…) of an account whose user name isn’t ASCII is followed by what removes the rows MySQL leaves of it in mysql.procs_priv, with a note saying why; never for an ASCII name, nor when an account has that other spelling: catches the explorer leaving those rows behind")
    func routinePrivilegesCleanupAfterDrop() {
        let name = MySQLAccountName(user: "jürgen"), misspelled = MySQLAccountName(user: "jÃ¼rgen")
        let cleanup = MySQLAccounts.routinePrivilegesCleanup(afterDropping: name, isRole: false, accounts: [name, MySQLAccountName(user: "app")])
        #expect(cleanup?.statement == "DROP USER IF EXISTS `jÃ¼rgen`@`%`")
        #expect(cleanup?.note.contains("jürgen@%") == true && cleanup?.note.contains("jÃ¼rgen@%") == true, "\(cleanup?.note ?? "no note")")
        // The same statement Accounts and Roles adds to its Drop….
        #expect(MySQLAccounts.drop(MySQLAccount(name: name), server: MySQLServerAdminTest.mysql84, accounts: [name]).statements.last == cleanup?.statement)
        #expect(MySQLAccounts.routinePrivilegesCleanup(afterDropping: MySQLAccountName(user: "rö", host: "10.0.%"), isRole: true, accounts: [])?.statement
            == "DROP ROLE IF EXISTS `rÃ¶`@`10.0.%`")
        #expect(MySQLAccounts.routinePrivilegesCleanup(afterDropping: name, isRole: false, accounts: [name, misspelled])?.statement == nil)
        #expect(MySQLAccounts.routinePrivilegesCleanup(afterDropping: MySQLAccountName(user: "app"), isRole: false, accounts: [])?.statement == nil)
    }

    @Test("Refusals MySQL words with nothing to go by are told: 1396 as an account that’s there already or isn’t any more, and 1819 with what the server’s policy asks of a password: catches “Operation CREATE USER failed for …” left to guess at")
    func refusals() async {
        let server = MySQLServerAdminTest.mysql80
        /// What a change says when the server refuses its first statement.
        func told(_ change: MySQLServerAdminChange, _ number: Int, _ message: String = "Operation … failed for 'app'@'%'") async -> String? {
            let session = MySQLServerAdminTestSession { _, _ in MySQLServerAdminTest.refused(message, number: number) }
            do {
                try await change.apply(session: session)
                return nil
            } catch {
                return (error as? LocalizedError)?.errorDescription
            }
        }
        let name = MySQLAccountName(user: "app")
        let account = MySQLAccount(name: name)
        let draft = MySQLAccountDraft(name: name, password: "weak")
        let there = "The server already has a user or role named app@%. Give the new one another name or host, or change that one in Accounts and Roles."
        #expect(await told(MySQLAccounts.create(draft, server: server), 1396) == there)
        #expect(await told(MySQLAccounts.create(MySQLAccountDraft(kind: .role, name: name, authentication: .none), server: server), 1396) == there)
        let gone = "The server has no user or role named app@% any more: it was dropped or renamed since the list was read. Refresh the list."
        var edit = MySQLAccountDraft(account)
        edit.password = "weak"
        #expect(await told(MySQLAccounts.alter(account, to: edit, server: server), 1396) == gone)
        for change in [MySQLAccounts.lock(name, server: server), MySQLAccounts.unlock(name, server: server), MySQLAccounts.expirePassword(name, server: server),
                       MySQLAccounts.drop(account), MySQLAccounts.drop(MySQLAccount(name: name, isRole: true))] {
            #expect(await told(change, 1396) == gone)
        }
        var renamed = MySQLAccountDraft(account)
        renamed.name = MySQLAccountName(user: "billing")
        #expect(await told(MySQLAccounts.alter(account, to: renamed, server: server), 1396)
            == "The server couldn’t rename app@%: it isn’t there any more (dropped or renamed since the list was read), or there’s already a user or role named billing@%.")
        let message = "Your password does not satisfy the current policy requirements"
        let policy = MySQLAccountSettings(passwordPolicy: MySQLPasswordPolicy())
        let asked = "The server refused the password: it doesn’t meet the server’s password policy. " + MySQLPasswordPolicy().summary
        #expect(await told(MySQLAccounts.create(draft, server: server, settings: policy), 1819, message) == asked)
        #expect(await told(MySQLAccounts.alter(account, to: edit, server: server, settings: policy), 1819, message) == asked)
        #expect(await told(MySQLAccounts.alter(account, to: edit, server: server), 1819, message)
            == "The server refused the password: it doesn’t meet the server’s password policy. Choose a longer or more varied one.")
    }

    @Test("A change of the account PuggleDB is signed in as warns of what it does to the connection, and the same change of any other account doesn’t: catches a person locking themselves out")
    func signedInWarnings() {
        let server = MySQLServerAdminTest.mysql80
        let own = MySQLAccount(name: MySQLAccountName(user: "admin")), other = MySQLAccount(name: MySQLAccountName(user: "admin", host: "localhost"))
        #expect(MySQLAccounts.isSignedIn(as: own.name, server: server) && !MySQLAccounts.isSignedIn(as: other.name, server: server))
        /// The warnings of a change of the account signed in as, which another account’s doesn’t have.
        func warnings(_ change: (MySQLAccount) -> MySQLServerAdminChange) -> [String] {
            #expect(change(other).warnings.isEmpty && !change(other).isEmpty)
            return change(own).warnings
        }
        func edited(_ edit: @escaping (inout MySQLAccountDraft) -> Void) -> (MySQLAccount) -> MySQLServerAdminChange {
            { account in
                var draft = MySQLAccountDraft(account)
                edit(&draft)
                return MySQLAccounts.alter(account, to: draft, server: server)
            }
        }
        let locked = "You’re signed in as admin@%: once it’s locked, new consoles and connecting again are refused until another account unlocks it."
        let expired = "You’re signed in as admin@%: once its password has expired, new consoles are refused until you disconnect, connect again and choose a new one."
        #expect(warnings { MySQLAccounts.lock($0.name, server: server) } == [locked])
        #expect(MySQLAccounts.unlock(own.name, server: server).warnings.isEmpty)
        #expect(warnings { MySQLAccounts.expirePassword($0.name, server: server) } == [expired])
        #expect(warnings { MySQLAccounts.drop($0, server: server) } == ["You’re signed in as admin@%: once it’s dropped, new consoles and connecting again are refused."])
        #expect(warnings(edited {
            $0.isLocked = true
            $0.expiresPasswordNow = true
        }) == [locked, expired])
        #expect(warnings(edited { $0.name.user = "boss" })
            == ["You’re signed in as admin@%: once it’s renamed, new consoles and connecting again are refused until the connection’s settings have the user name boss."])
        #expect(warnings(edited { $0.name.host = "10.0.%" })
            == ["You’re signed in as admin@%: once it’s renamed, new consoles and connecting again are refused unless admin@10.0.% may connect from this Mac."])
        #expect(warnings(edited { $0.tls = .x509 }) == ["You’re signed in as admin@%: the change applies to this connection too."])
        #expect(MySQLAccounts.alter(own, to: MySQLAccountDraft(own), server: server).warnings.isEmpty)
        let grants = [MySQLGrant(grantee: own.name, level: .global, privileges: ["SELECT", "RELOAD"])]
        let fewer = [MySQLGrant(grantee: own.name, level: .global, privileges: ["SELECT"])]
        #expect(MySQLAccounts.grantChanges(for: own.name, from: grants, to: fewer, server: server).warnings
            == ["You’re signed in as admin@%: what’s taken away here you can’t do any more, nor give back yourself."])
        #expect(MySQLAccounts.grantChanges(for: own.name, from: fewer, to: grants, server: server).warnings.isEmpty)
        #expect(MySQLAccounts.grantChanges(for: other.name, from: [MySQLGrant(grantee: other.name, level: .global, privileges: ["RELOAD"])], to: [],
                                           server: server).warnings.isEmpty)
    }

    @Test("A password longer than a sign-in takes is refused before it’s sent: catches 1396, which would be told as an account that’s there already")
    func passwordLength() {
        let longest = String(repeating: "é", count: 128)
        func problems(_ password: String, _ plugin: MySQLAuthenticationPlugin) -> [String] {
            MySQLAccounts.problems(MySQLAccountDraft(name: MySQLAccountName(user: "app"), authentication: .password(plugin), password: password),
                                   server: MySQLServerAdminTest.mysql80)
        }
        #expect(problems(longest, .cachingSHA2).isEmpty)
        #expect(problems(longest + "1", .cachingSHA2) == ["caching_sha2_password takes passwords of at most 256 bytes. Choose a shorter one."])
        #expect(problems(longest + "1", .sha256) == ["sha256_password takes passwords of at most 256 bytes. Choose a shorter one."])
        #expect(problems(longest + "1", .native).isEmpty)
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
