import Foundation
import Testing
@testable import PuggleDBKit

/// Security: logins and their statements, server roles, credentials, login mappings, users, roles, application roles,
/// schemas, permissions explicit and effective, and audits.
@Suite("SQL Server security", .timeLimit(.minutes(1)))
struct SQLServerSecurityTests {
    // MARK: Logins

    private static let loginColumns = ["principal_id", "name", "type", "sid", "is_disabled", "create_date", "modify_date", "default_database_name",
                                       "default_language_name", "is_policy_checked", "is_expiration_checked", "is_locked", "is_expired", "is_must_change",
                                       "days_until_expiration", "password_last_set", "bad_password_count", "credential_name", "certificate_name",
                                       "asymmetric_key_name", "connect_state", "server_roles"]

    @Test("Logins read their policy, lockout, roles and CONNECT SQL, and SQL Server’s own logins are told apart: catches a locked-out login shown as fine")
    func readingLogins() async throws {
        let session = ServerAdminSession(replies: [("FROM sys.server_principals AS sp", ServerAdminTest.rows(Self.loginColumns, [
            ["268", "app", "S", "0x1F2E", "0", "2026-01-02T03:04:05.000", "2026-02-02T03:04:05.000", "shop", "us_english", "1", "1", "1", "0", "0", "12",
             "2026-01-02T03:04:05.000", "4", nil, nil, nil, "G", #"[{"n":"bulkadmin"},{"n":"setupadmin"}]"#],
            ["2", "##MS_PolicyEventProcessingLogin##", "C", "0x01", "1", nil, nil, "master", nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, "cert", nil, nil, nil],
            ["300", "CORP\\Ops", "G", "0x0105", "0", nil, nil, "master", nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, nil, "D", nil],
        ]))])
        let logins = try await SQLServerSecurity.logins(session: session)
        let app = logins[0]
        #expect(app.kind == .sqlLogin && app.isLocked && app.checksPolicy && app.checksExpiration && app.daysUntilExpiration == 12 && app.badPasswordCount == 4)
        #expect(app.serverRoles == ["bulkadmin", "setupadmin"] && app.connectPermission == .grant && app.sid == "0x1F2E" && app.defaultDatabase == "shop")
        #expect(logins[1].isSystem && logins[1].kind == .certificate && !logins[1].kind.canConnect && logins[1].certificate == "cert")
        #expect(logins[2].kind == .windowsGroup && logins[2].connectPermission == .deny && !logins[2].isSystem)
        #expect(session.sentSQL[0].contains("LOGINPROPERTY(sp.name, 'IsLocked')"))
    }

    @Test("On Azure SQL Database logins are read in master without lockout details: catches a login list that fails on LOGINPROPERTY")
    func azureLogins() async throws {
        let session = ServerAdminSession(server: ServerAdminTest.azure, defaultDatabase: "shop", replies: [("FROM sys.server_principals AS sp", ServerAdminTest.rows(
            ["principal_id", "name", "type", "sid", "is_disabled", "create_date", "modify_date", "default_database_name", "default_language_name",
             "is_policy_checked", "is_expiration_checked", "server_roles"],
            [["1", "admin", "S", "0x01", "0", nil, nil, "master", nil, "1", "0", nil], ["7", "pug@example.com", "E", "0x02", "0", nil, nil, nil, nil, nil, nil, nil]]))])
        let logins = try await SQLServerSecurity.logins(session: session)
        #expect(logins.map(\.kind) == [.sqlLogin, .entraUser] && session.calls[0].database == "master")
        #expect(!session.sentSQL[0].contains("LOGINPROPERTY") && session.sentSQL[0].contains("sp.type IN ('S', 'E', 'X')"))
    }

    @Test("A new SQL login writes every option in SQL Server’s order, its roles after, and hides its password on screen: catches a password shown in the preview")
    func creatingLogins() {
        let draft = SQLServerLoginDraft(name: "app", password: "Pug'Pass-1", mustChangePassword: true, checksPolicy: true, checksExpiration: true,
                                        defaultDatabase: "shop", defaultLanguage: "us_english", credential: "backup", sid: "0x1f2e",
                                        serverRoles: ["dbcreator", "public"], isEnabled: false, connectPermission: .deny)
        let change = SQLServerSecurity.createLogin(draft, server: ServerAdminTest.sql2022)
        #expect(change.database == "master")
        #expect(change.batches == [
            "CREATE LOGIN [app] WITH PASSWORD = N'Pug''Pass-1' MUST_CHANGE, DEFAULT_DATABASE = [shop], DEFAULT_LANGUAGE = [us_english], CHECK_EXPIRATION = ON, CHECK_POLICY = ON, CREDENTIAL = [backup], SID = 0x1F2E",
            "ALTER SERVER ROLE [dbcreator] ADD MEMBER [app]", "ALTER LOGIN [app] DISABLE", "DENY CONNECT SQL TO [app]",
        ])
        #expect(!change.redactedScript.contains("Pug") && change.redactedScript.contains("PASSWORD = N'••••••••' MUST_CHANGE"))
        #expect(change.script.contains("Pug''Pass-1"))

        let azure = SQLServerSecurity.createLogin(SQLServerLoginDraft(name: "app", password: "x", mustChangePassword: true, checksPolicy: true,
                                                                      checksExpiration: true, defaultDatabase: "shop", sid: "0x01"), server: ServerAdminTest.azure)
        #expect(azure.batches == ["CREATE LOGIN [app] WITH PASSWORD = N'x', SID = 0x01"])
        let entra = SQLServerSecurity.createLogin(SQLServerLoginDraft(name: "pug@example.com", source: .entra(objectID: "6f9619ff-8b86-d011-b42d-00c04fc964ff")),
                                                  server: ServerAdminTest.azure)
        #expect(entra.batches == ["CREATE LOGIN [pug@example.com] FROM EXTERNAL PROVIDER WITH OBJECT_ID = '6f9619ff-8b86-d011-b42d-00c04fc964ff'"])
        let windows = SQLServerSecurity.createLogin(SQLServerLoginDraft(name: "CORP\\Ops", source: .windows), server: ServerAdminTest.sql2019)
        #expect(windows.batches == ["CREATE LOGIN [CORP\\Ops] FROM WINDOWS WITH DEFAULT_DATABASE = [master]"])
        let signer = SQLServerSecurity.createLogin(SQLServerLoginDraft(name: "signer", source: .certificate("cert")), server: ServerAdminTest.sql2022)
        #expect(signer.batches == ["CREATE LOGIN [signer] FROM CERTIFICATE [cert]"] && signer.notes.count == 1)
    }

    @Test("Login problems catch the choices SQL Server refuses and the kinds a platform lacks: catches CREATE LOGIN failing with a raw error")
    func loginProblems() {
        let box = ServerAdminTest.sql2022
        #expect(SQLServerSecurity.loginProblems(SQLServerLoginDraft(name: " ", password: ""), server: box)
            == ["Enter the login’s name.", "Enter a password for the login."])
        #expect(SQLServerSecurity.loginProblems(SQLServerLoginDraft(name: "a", password: "x", checksPolicy: false, checksExpiration: true), server: box)
            == ["Password expiration needs the password policy checked too."])
        #expect(SQLServerSecurity.loginProblems(SQLServerLoginDraft(name: "a", password: "x", mustChangePassword: true), server: box)
            == ["Asking for a new password at the next sign-in needs the password policy and expiration both checked."])
        #expect(SQLServerSecurity.loginProblems(SQLServerLoginDraft(name: "a", password: "x", sid: "1234"), server: box) == ["Write the SID as 0x followed by hex digits."])
        #expect(SQLServerSecurity.loginProblems(SQLServerLoginDraft(name: "Ops", source: .windows), server: box) == ["Write a Windows login as DOMAIN\\name."])
        #expect(SQLServerSecurity.loginProblems(SQLServerLoginDraft(name: "CORP\\Ops", source: .windows), server: ServerAdminTest.azure).count == 1)
        #expect(SQLServerSecurity.loginProblems(SQLServerLoginDraft(name: "e", source: .entra(objectID: nil)), server: ServerAdminTest.sql2019)
            == ["Microsoft Entra logins need SQL Server 2022 or later, connected to Azure Arc."])
        #expect(SQLServerSecurity.loginProblems(SQLServerLoginDraft(name: "e", source: .entra(objectID: "6f9619ff-8b86-d011-b42d-00c04fc964ff")), server: box)
            == ["Naming a login’s object ID needs SQL Server 2025 or later."])
        #expect(SQLServerSecurity.loginProblems(SQLServerLoginDraft(name: "e", source: .entra(objectID: "6f9619ff-8b86-d011-b42d-00c04fc964ff")),
                                                server: ServerAdminTest.sql2025).isEmpty)
        let existing = SQLServerLogin(name: "a", checksPolicy: true, checksExpiration: true)
        #expect(SQLServerSecurity.loginProblems(SQLServerLoginDraft(name: "a", mustChangePassword: true, checksPolicy: true, checksExpiration: true),
                                                existing: existing, server: box)
            == ["To ask for a new password at the next sign-in, give the login a new password now."])
    }

    @Test("Changing a login renames first, turns checks on before a password that must change, and changes only what changed: catches MUST_CHANGE refused for a policy still off")
    func alteringLogins() {
        let login = SQLServerLogin(name: "app", defaultDatabase: "master", checksPolicy: false, checksExpiration: false, credential: "old",
                                   connectPermission: .grant, serverRoles: ["bulkadmin", "dbcreator"])
        var draft = SQLServerLoginDraft(login)
        draft.name = "app2"
        draft.password = "New-Pass-1"
        draft.mustChangePassword = true
        draft.checksPolicy = true
        draft.checksExpiration = true
        draft.defaultDatabase = "shop"
        draft.credential = nil
        draft.isEnabled = false
        draft.connectPermission = .deny
        draft.serverRoles = ["dbcreator", "sysadmin"]
        let change = SQLServerSecurity.alterLogin(login, to: draft, server: ServerAdminTest.sql2022)
        #expect(change.batches == [
            "ALTER LOGIN [app] WITH NAME = [app2]",
            "ALTER LOGIN [app2] WITH CHECK_POLICY = ON, CHECK_EXPIRATION = ON",
            "ALTER LOGIN [app2] WITH PASSWORD = N'New-Pass-1' MUST_CHANGE",
            "ALTER LOGIN [app2] WITH DEFAULT_DATABASE = [shop]",
            "ALTER LOGIN [app2] WITH NO CREDENTIAL",
            "ALTER LOGIN [app2] DISABLE",
            "DENY CONNECT SQL TO [app2]",
            "ALTER SERVER ROLE [bulkadmin] DROP MEMBER [app2]",
            "ALTER SERVER ROLE [sysadmin] ADD MEMBER [app2]",
        ])
        #expect(change.secrets == ["N'New-Pass-1'"])
        #expect(SQLServerSecurity.alterLogin(login, to: SQLServerLoginDraft(login), server: ServerAdminTest.sql2022).isEmpty)

        let strict = SQLServerLogin(name: "app", checksPolicy: true, checksExpiration: true, isLocked: true)
        var relaxed = SQLServerLoginDraft(strict)
        relaxed.checksPolicy = false
        relaxed.checksExpiration = false
        #expect(SQLServerSecurity.alterLogin(strict, to: relaxed, server: ServerAdminTest.sql2022).batches
            == ["ALTER LOGIN [app] WITH CHECK_EXPIRATION = OFF, CHECK_POLICY = OFF"])
        var unlock = SQLServerLoginDraft(strict)
        unlock.unlocks = true
        #expect(SQLServerSecurity.alterLogin(strict, to: unlock, server: ServerAdminTest.sql2022).batches
            == ["ALTER LOGIN [app] WITH CHECK_POLICY = OFF", "ALTER LOGIN [app] WITH CHECK_POLICY = ON, CHECK_EXPIRATION = ON"])
        unlock.password = "p"
        unlock.oldPassword = "o"
        #expect(SQLServerSecurity.alterLogin(strict, to: unlock, server: ServerAdminTest.sql2022).batches
            == ["ALTER LOGIN [app] WITH PASSWORD = N'p' OLD_PASSWORD = N'o' UNLOCK"])
        #expect(SQLServerSecurity.dropLogin(strict).batches == ["DROP LOGIN [app]"] && SQLServerSecurity.dropLogin(strict).notes.count == 1)
    }

    @Test("A login’s default database changed to the one whose name differs only in how an accent is written is written, as chosen: catches a binary collation’s other database taken for the login’s own, and the change never sent")
    func defaultDatabaseWrittenTheOtherWay() {
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        let login = SQLServerLogin(name: "app", defaultDatabase: composed)
        var draft = SQLServerLoginDraft(login)
        #expect(SQLServerSecurity.alterLogin(login, to: draft, server: ServerAdminTest.sql2022).isEmpty)
        draft.defaultDatabase = decomposed
        let batches = SQLServerSecurity.alterLogin(login, to: draft, server: ServerAdminTest.sql2022).batches
        #expect(batches.map { Array($0.utf8) } == [Array(("ALTER LOGIN [app] WITH DEFAULT_DATABASE = [" + decomposed + "]").utf8)], "\(batches)")
    }

    // MARK: Server roles and credentials

    @Test("Server roles read with members, public counts as fixed, and dropping one takes its members out first: catches DROP SERVER ROLE refused for its members")
    func serverRoles() async throws {
        let session = ServerAdminSession(replies: [("r.type = 'R'", ServerAdminTest.rows(["principal_id", "name", "is_fixed_role", "owner_name", "members"], [
            ["2", "public", "0", "sa", nil], ["3", "sysadmin", "1", "sa", #"[{"n":"sa"}]"#], ["400", "auditors", "0", "sa", #"[{"n":"amy"},{"n":"bo"}]"#],
        ]))])
        let roles = try await SQLServerSecurity.serverRoles(session: session)
        #expect(roles.map(\.isFixed) == [true, true, false] && roles[2].members == ["amy", "bo"])
        #expect(SQLServerSecurity.createServerRole(named: "ops", owner: "sa", members: ["amy"]).batches
            == ["CREATE SERVER ROLE [ops] AUTHORIZATION [sa]", "ALTER SERVER ROLE [ops] ADD MEMBER [amy]"])
        #expect(SQLServerSecurity.alterServerRole(roles[2], name: "audit", owner: "amy", members: ["bo", "cy"]).batches == [
            "ALTER SERVER ROLE [auditors] WITH NAME = [audit]", "ALTER AUTHORIZATION ON SERVER ROLE::[audit] TO [amy]",
            "ALTER SERVER ROLE [audit] DROP MEMBER [amy]", "ALTER SERVER ROLE [audit] ADD MEMBER [cy]",
        ])
        #expect(SQLServerSecurity.dropServerRole(roles[2]).batches
            == ["ALTER SERVER ROLE [auditors] DROP MEMBER [amy]", "ALTER SERVER ROLE [auditors] DROP MEMBER [bo]", "DROP SERVER ROLE [auditors]"])
        #expect(SQLServerSecurity.serverRoleUnavailableReason(server: ServerAdminTest.azure) != nil)
        #expect(SQLServerSecurity.serverRoleUnavailableReason(server: ServerAdminTest.sql2022) == nil)
    }

    @Test("Credentials hide their secret on screen, and changing one without a secret says it’s cleared: catches a secret wiped by surprise")
    func credentials() async throws {
        let create = SQLServerSecurity.createCredential(named: "https://acct.blob.core.windows.net/backups", identity: "SHARED ACCESS SIGNATURE", secret: "sv=2026")
        #expect(create.batches == ["CREATE CREDENTIAL [https://acct.blob.core.windows.net/backups] WITH IDENTITY = N'SHARED ACCESS SIGNATURE', SECRET = N'sv=2026'"])
        #expect(!create.redactedScript.contains("sv=2026") && create.database == "master")
        let scoped = SQLServerSecurity.createCredential(named: "blob", identity: "Managed Identity", secret: nil, database: "shop")
        #expect(scoped.batches == ["CREATE DATABASE SCOPED CREDENTIAL [blob] WITH IDENTITY = N'Managed Identity'"] && scoped.database == "shop" && scoped.notes.count == 1)
        #expect(SQLServerSecurity.alterCredential(named: "c", identity: "DOMAIN\\svc", secret: nil).notes == ["Changing a credential without its secret clears the secret."])
        #expect(SQLServerSecurity.dropCredential(named: "blob", database: "shop").batches == ["DROP DATABASE SCOPED CREDENTIAL [blob]"])

        let session = ServerAdminSession(replies: [("FROM sys.credentials", ServerAdminTest.rows(
            ["credential_id", "name", "credential_identity", "create_date", "modify_date", "provider_name"], [["65536", "proxy", "CORP\\svc", nil, nil, nil]]))])
        let list = try await SQLServerSecurity.credentials(session: session)
        #expect(list.count == 1 && list[0].identity == "CORP\\svc" && !list[0].isDatabaseScoped)
        let azure = ServerAdminSession(server: ServerAdminTest.azure, replies: [])
        await #expect(throws: DatabaseError.self) { try await SQLServerSecurity.credentials(session: azure) }
    }

    // MARK: Login mappings

    @Test("A login’s user is found by SID in each database, read on demand, and mapping it writes CREATE USER … FOR LOGIN with its roles: catches a renamed user missed by its name")
    func loginMappings() async throws {
        let login = SQLServerLogin(name: "app", sid: "0x1F2E")
        let session = ServerAdminSession(replies: [("FROM (SELECT 1 AS one) AS o", ServerAdminTest.rows(["user_name", "default_schema_name", "roles", "guest_enabled"],
                                                                                                         [["app_user", "sales", #"[{"n":"db_datareader"},{"n":"public"}]"#, "0"]]))])
        let mapping = try await SQLServerSecurity.loginMapping(for: login, in: "shop", session: session)
        #expect(mapping == SQLServerLoginMapping(database: "shop", user: "app_user", defaultSchema: "sales", roles: ["db_datareader"], guestEnabled: false))
        #expect(session.sentSQL[0].contains("dp.sid = 0x1F2E") && session.calls[0].database == "shop")

        let none = SQLServerLoginMapping(database: "shop")
        let mapped = SQLServerLoginMapping(database: "shop", user: "app", defaultSchema: "dbo", roles: ["db_datawriter"])
        #expect(SQLServerSecurity.remapLogin("app", from: none, to: mapped).batches
            == ["CREATE USER [app] FOR LOGIN [app] WITH DEFAULT_SCHEMA = [dbo]", "ALTER ROLE [db_datawriter] ADD MEMBER [app]"])
        #expect(SQLServerSecurity.remapLogin("app", from: mapped, to: none).batches == ["DROP USER [app]"])
        let edited = SQLServerLoginMapping(database: "shop", user: "app", defaultSchema: "sales", roles: ["db_datareader"])
        #expect(SQLServerSecurity.remapLogin("app", from: mapped, to: edited).batches
            == ["ALTER USER [app] WITH DEFAULT_SCHEMA = [sales]", "ALTER ROLE [db_datawriter] DROP MEMBER [app]", "ALTER ROLE [db_datareader] ADD MEMBER [app]"])
    }

    // MARK: Users, roles and schemas

    @Test("Users read their kind, login, orphaned state, roles and schemas; Azure SQL Database reads no logins: catches every Azure user shown as orphaned")
    func readingUsers() async throws {
        let columns = ["principal_id", "name", "type", "authentication_type", "default_schema_name", "default_language_name", "create_date", "modify_date",
                       "sid", "login_name", "is_orphaned", "connect_state", "owned_schemas", "roles"]
        let session = ServerAdminSession(replies: [("FROM sys.database_principals AS dp", ServerAdminTest.rows(columns, [
            ["1", "dbo", "S", "1", "dbo", nil, nil, nil, "0x01", "sa", "0", "G", #"[{"n":"dbo"}]"#, #"[{"n":"db_owner"}]"#],
            ["5", "orphan", "S", "1", "dbo", nil, nil, nil, "0xAB", nil, "1", "G", nil, nil],
            ["6", "reporter", "S", "2", "sales", "us_english", nil, nil, "0xCD", nil, "0", "G", nil, #"[{"n":"db_datareader"},{"n":"public"}]"#],
            ["7", "signer", "C", "0", nil, nil, nil, nil, "0xEF", nil, "0", nil, nil, nil],
        ]))])
        let users = try await SQLServerSecurity.users(in: "shop", session: session)
        #expect(users[0].isSystem && users[0].login == "sa" && users[0].roles == ["db_owner"] && users[0].ownedSchemas == ["dbo"])
        #expect(users[1].isOrphaned && users[1].displayKind == "SQL user with login")
        #expect(users[2].displayKind == "SQL user with password" && users[2].roles == ["db_datareader"] && users[2].defaultLanguage == "us_english")
        #expect(users[3].displayKind == "User mapped to a certificate" && users[3].connectPermission == nil)
        #expect(session.sentSQL[0].contains("LEFT JOIN sys.server_principals"))
        let azure = SQLServerPrincipalStatements.usersQuery(server: ServerAdminTest.azure)
        #expect(!azure.contains("sys.server_principals") && azure.contains("0 AS is_orphaned"))
    }

    @Test("Each kind of user has its own CREATE USER, then roles and owned schemas: catches a contained user made with FOR LOGIN")
    func creatingUsers() {
        let box = ServerAdminTest.sql2022
        func sql(_ draft: SQLServerUserDraft, _ server: SQLServerServerInfo = ServerAdminTest.sql2022) -> [String] {
            SQLServerSecurity.createUser(draft, in: "shop", server: server).batches
        }
        #expect(sql(SQLServerUserDraft(name: "app", source: .login("app"), defaultSchema: "sales", roles: ["db_datareader"], ownedSchemas: ["sales"])) == [
            "CREATE USER [app] FOR LOGIN [app] WITH DEFAULT_SCHEMA = [sales]", "ALTER ROLE [db_datareader] ADD MEMBER [app]",
            "ALTER AUTHORIZATION ON SCHEMA::[sales] TO [app]",
        ])
        let contained = SQLServerSecurity.createUser(SQLServerUserDraft(name: "rep", source: .password("P'w"), defaultLanguage: "Deutsch"), in: "shop", server: box)
        #expect(contained.batches == ["CREATE USER [rep] WITH PASSWORD = N'P''w', DEFAULT_LANGUAGE = [Deutsch]"] && contained.notes.count == 1)
        #expect(contained.secrets == ["N'P''w'"])
        #expect(sql(SQLServerUserDraft(name: "rep", source: .password("x"), defaultLanguage: "Deutsch"), ServerAdminTest.azure) == ["CREATE USER [rep] WITH PASSWORD = N'x'"])
        #expect(sql(SQLServerUserDraft(name: "runner", source: .withoutLogin)) == ["CREATE USER [runner] WITHOUT LOGIN"])
        #expect(sql(SQLServerUserDraft(name: "signer", source: .certificate("cert"))) == ["CREATE USER [signer] FOR CERTIFICATE [cert]"])
        #expect(sql(SQLServerUserDraft(name: "keyed", source: .asymmetricKey("key"))) == ["CREATE USER [keyed] FROM ASYMMETRIC KEY [key]"])
        #expect(sql(SQLServerUserDraft(name: "CORP\\Ops", source: .windows(login: "CORP\\Ops"))) == ["CREATE USER [CORP\\Ops] FOR LOGIN [CORP\\Ops]"])
        #expect(sql(SQLServerUserDraft(name: "pug@example.com", source: .entra(objectID: nil), defaultSchema: "dbo"))
            == ["CREATE USER [pug@example.com] FROM EXTERNAL PROVIDER WITH DEFAULT_SCHEMA = [dbo]"])
        #expect(SQLServerSecurity.userProblems(SQLServerUserDraft(name: "s", source: .certificate("c"), defaultSchema: "dbo"), server: box)
            == ["A user mapped to a certificate or key can’t have a default schema."])
        #expect(SQLServerSecurity.userProblems(SQLServerUserDraft(name: "w", source: .windows(login: nil)), server: ServerAdminTest.azure).count == 1)
    }

    @Test("Changing a user maps an orphan to its login again, gives up schemas to dbo, and drops schemas before the user: catches DROP USER refused for an owned schema")
    func alteringUsers() {
        let orphan = SQLServerDatabaseUser(name: "app", login: nil, isOrphaned: true, ownedSchemas: ["sales", "hr"], roles: ["db_datareader"])
        var draft = SQLServerUserDraft(orphan)
        draft.source = .login("app")
        draft.name = "app2"
        draft.defaultSchema = "sales"
        draft.roles = ["db_datawriter"]
        draft.ownedSchemas = ["hr", "ops"]
        #expect(SQLServerSecurity.alterUser(orphan, to: draft, in: "shop", server: ServerAdminTest.sql2022).batches == [
            "ALTER USER [app] WITH NAME = [app2], DEFAULT_SCHEMA = [sales], LOGIN = [app]",
            "ALTER ROLE [db_datareader] DROP MEMBER [app2]", "ALTER ROLE [db_datawriter] ADD MEMBER [app2]",
            "ALTER AUTHORIZATION ON SCHEMA::[sales] TO [dbo]", "ALTER AUTHORIZATION ON SCHEMA::[ops] TO [app2]",
        ])
        let contained = SQLServerDatabaseUser(name: "rep", authentication: .database)
        let password = SQLServerSecurity.alterUser(contained, to: SQLServerUserDraft(contained), newPassword: "n", oldPassword: "o", in: "shop",
                                                   server: ServerAdminTest.sql2022)
        #expect(password.batches == ["ALTER USER [rep] WITH PASSWORD = N'n' OLD_PASSWORD = N'o'"] && password.secrets == ["N'n'", "N'o'"])
        #expect(SQLServerSecurity.dropUser(orphan, in: "shop").batches
            == ["ALTER AUTHORIZATION ON SCHEMA::[sales] TO [dbo]", "ALTER AUTHORIZATION ON SCHEMA::[hr] TO [dbo]", "DROP USER [app]"])
    }

    @Test("Roles and application roles read and change with their members and schemas, and dropping a role empties it first: catches DROP ROLE refused for its members")
    func rolesAndApplicationRoles() async throws {
        let session = ServerAdminSession(replies: [
            ("r.type = 'R'", ServerAdminTest.rows(["principal_id", "name", "is_fixed_role", "owner_name", "create_date", "modify_date", "members", "owned_schemas"],
                                                  [["0", "public", "0", "dbo", nil, nil, nil, nil], ["16384", "db_owner", "1", "dbo", nil, nil, #"[{"n":"dbo"}]"#, nil],
                                                   ["9", "readers", "0", "dbo", nil, nil, #"[{"n":"amy"}]"#, #"[{"n":"reports"}]"#]])),
            ("a.type = 'A'", ServerAdminTest.rows(["principal_id", "name", "default_schema_name", "create_date", "modify_date", "owned_schemas"],
                                                  [["10", "billing", "dbo", nil, nil, nil]])),
        ])
        let roles = try await SQLServerSecurity.roles(in: "shop", session: session)
        #expect(roles.map(\.isFixed) == [true, true, false] && roles[2].ownedSchemas == ["reports"])
        #expect(SQLServerSecurity.dropRole(roles[2], in: "shop").batches
            == ["ALTER ROLE [readers] DROP MEMBER [amy]", "ALTER AUTHORIZATION ON SCHEMA::[reports] TO [dbo]", "DROP ROLE [readers]"])
        #expect(SQLServerSecurity.alterRole(roles[2], name: "viewers", owner: "amy", members: ["bo"], ownedSchemas: ["reports"], in: "shop").batches == [
            "ALTER ROLE [readers] WITH NAME = [viewers]", "ALTER AUTHORIZATION ON ROLE::[viewers] TO [amy]", "ALTER ROLE [viewers] DROP MEMBER [amy]",
            "ALTER ROLE [viewers] ADD MEMBER [bo]",
        ])
        #expect(SQLServerSecurity.createRole(named: "ops", owner: "dbo", members: ["amy"], in: "shop").batches
            == ["CREATE ROLE [ops] AUTHORIZATION [dbo]", "ALTER ROLE [ops] ADD MEMBER [amy]"])

        let apps = try await SQLServerSecurity.applicationRoles(in: "shop", session: session)
        #expect(apps.count == 1 && apps[0].defaultSchema == "dbo")
        let create = SQLServerSecurity.createApplicationRole(named: "billing", password: "s3cret", defaultSchema: "sales", in: "shop")
        #expect(create.batches == ["CREATE APPLICATION ROLE [billing] WITH PASSWORD = N's3cret', DEFAULT_SCHEMA = [sales]"] && create.secrets == ["N's3cret'"])
        #expect(SQLServerSecurity.alterApplicationRole(apps[0], name: "billing", password: nil, defaultSchema: "sales", ownedSchemas: [], in: "shop").batches
            == ["ALTER APPLICATION ROLE [billing] WITH DEFAULT_SCHEMA = [sales]"])
        #expect(SQLServerSecurity.dropApplicationRole(apps[0], in: "shop").batches == ["DROP APPLICATION ROLE [billing]"])
    }

    @Test("Schemas read their owners and object counts, and a type moves with TYPE:: while its permissions stay behind: catches ALTER SCHEMA TRANSFER failing on a type")
    func schemas() async throws {
        let session = ServerAdminSession(replies: [("FROM sys.schemas AS s", ServerAdminTest.rows(["schema_id", "name", "owner_name", "object_count"],
                                                                                                  [["1", "dbo", "dbo", "12"], ["16384", "db_owner", "db_owner", "0"],
                                                                                                   ["5", "sales", "amy", "3"]]))])
        let schemas = try await SQLServerSecurity.schemas(in: "shop", session: session)
        #expect(schemas.map(\.isBuiltIn) == [true, true, false] && schemas[2].objectCount == 3 && schemas[2].owner == "amy")
        #expect(SQLServerSecurity.createSchema(named: "ops", owner: "amy", in: "shop").batches == ["CREATE SCHEMA [ops] AUTHORIZATION [amy]"])
        let move = SQLServerSecurity.transfer(RelationalObjectRef(database: "shop", schema: "dbo", name: "Money"), kind: .type, to: "sales")
        #expect(move.batches == ["ALTER SCHEMA [sales] TRANSFER TYPE::[dbo].[Money]"] && move.database == "shop" && move.notes.count == 1)
        #expect(SQLServerSecurity.alterSchemaOwner(named: "sales", to: "bo", in: "shop").batches == ["ALTER AUTHORIZATION ON SCHEMA::[sales] TO [bo]"])
        #expect(SQLServerSecurity.dropSchema(named: "sales", in: "shop").batches == ["DROP SCHEMA [sales]"])
    }

    // MARK: Permissions

    @Test("Every change of a permission cell has its statement: With Grant taken back with CASCADE, only the grant option revoked, columns named: catches error 4611 on a grantable permission")
    func permissionChanges() {
        let orders = SQLServerSecurable.object(RelationalObjectRef(database: "shop", schema: "dbo", name: "orders"))
        func permission(_ grantee: String, _ name: String, _ state: SQLServerPermissionState, column: String? = nil) -> SQLServerPermission {
            SQLServerPermission(securable: orders, column: column, grantee: grantee, permission: name, state: state)
        }
        let old = [permission("amy", "SELECT", .grantWithGrantOption), permission("bo", "UPDATE", .grantWithGrantOption), permission("cy", "DELETE", .deny),
                   permission("dee", "INSERT", .grant), permission("eve", "SELECT", .grantWithGrantOption)]
        let new = [permission("amy", "SELECT", .grant), permission("cy", "DELETE", .grant), permission("dee", "INSERT", .deny),
                   permission("fay", "SELECT", .grant, column: "total"), permission("gus", "EXECUTE", .grantWithGrantOption), permission("eve", "SELECT", .deny)]
        let change = SQLServerSecurity.permissionChange(on: orders, from: old, to: new)
        #expect(change.batches == [
            "REVOKE GRANT OPTION FOR SELECT ON OBJECT::[dbo].[orders] FROM [amy] CASCADE",
            "REVOKE UPDATE ON OBJECT::[dbo].[orders] FROM [bo] CASCADE",
            "DENY INSERT ON OBJECT::[dbo].[orders] TO [dee]",
            "DENY SELECT ON OBJECT::[dbo].[orders] TO [eve] CASCADE",
            "GRANT DELETE ON OBJECT::[dbo].[orders] TO [cy]",
            "GRANT SELECT ([total]) ON OBJECT::[dbo].[orders] TO [fay]",
            "GRANT EXECUTE ON OBJECT::[dbo].[orders] TO [gus] WITH GRANT OPTION",
        ])
        #expect(change.database == "shop" && change.notes.count == 1)
        let database = SQLServerSecurity.permissionChange(on: .database("shop"), from: [], to: [SQLServerPermission(securable: .database("shop"), grantee: "amy",
                                                                                                                    permission: "CREATE TABLE")])
        #expect(database.batches == ["GRANT CREATE TABLE TO [amy]"] && database.database == "shop")
        let server = SQLServerSecurity.permissionChange(on: .server, from: [], to: [SQLServerPermission(securable: .server, grantee: "ops",
                                                                                                        permission: "VIEW SERVER STATE")])
        #expect(server.batches == ["GRANT VIEW SERVER STATE TO [ops]"] && server.database == "master")
        let role = SQLServerSecurity.permissionChange(on: .serverRole("auditors"), from: [], to: [SQLServerPermission(securable: .serverRole("auditors"),
                                                                                                                      grantee: "amy", permission: "ALTER")])
        #expect(role.batches == ["GRANT ALTER ON SERVER ROLE::[auditors] TO [amy]"])
    }

    @Test("A principal’s permissions name each securable by its class, roles and application roles included: catches a role’s grant shown as a user’s")
    func readingPermissions() async throws {
        let columns = ["class", "major_id", "minor_id", "permission_name", "state", "grantee", "grantee_type", "grantor", "database_name", "securable_schema",
                       "securable_name", "principal_type", "column_name"]
        let session = ServerAdminSession(replies: [("FROM sys.database_permissions AS p", ServerAdminTest.rows(columns, [
            ["0", "0", "0", "CONNECT", "G", "amy", "SQL_USER", "dbo", "shop", nil, "shop", nil, nil],
            ["1", "901578250", "3", "SELECT", "W", "amy", "SQL_USER", "dbo", "shop", "dbo", "orders", nil, "total"],
            ["3", "5", "0", "EXECUTE", "D", "amy", "SQL_USER", "dbo", "shop", nil, "sales", nil, nil],
            ["4", "9", "0", "IMPERSONATE", "G", "amy", "SQL_USER", "dbo", "shop", nil, "readers", "R", nil],
            ["6", "257", "0", "REFERENCES", "G", "amy", "SQL_USER", "dbo", "shop", "dbo", "Money", nil, nil],
            ["99", "1", "0", "MYSTERY", "G", "amy", "SQL_USER", "dbo", "shop", nil, "x", nil, nil],
        ]))])
        let permissions = try await SQLServerSecurity.permissions(of: "amy", in: "shop", session: session)
        #expect(permissions.map(\.securable) == [
            .database("shop"), .object(RelationalObjectRef(database: "shop", schema: "dbo", name: "orders")), .schema(database: "shop", name: "sales"),
            .role(database: "shop", name: "readers"), .type(RelationalObjectRef(database: "shop", schema: "dbo", name: "Money")),
        ])
        #expect(permissions[1].state == .grantWithGrantOption && permissions[1].column == "total" && permissions[2].state == .deny)
        #expect(session.sentSQL[0].contains("p.grantee_principal_id = DATABASE_PRINCIPAL_ID(N'amy')"))
        // Service Broker’s names are binary-collated, so the name is put in one collation before ORDER BY sorts it.
        #expect(session.sentSQL[0].contains("END) COLLATE DATABASE_DEFAULT AS securable_name"))

        let orders = SQLServerSecurable.object(RelationalObjectRef(database: "shop", schema: "dbo", name: "orders"))
        _ = try await SQLServerSecurity.permissions(on: orders, session: session)
        #expect(session.sentSQL[1].contains("p.class = 1 AND p.major_id = OBJECT_ID(N'[dbo].[orders]')") && session.calls[1].database == "shop")

        let azure = ServerAdminSession(server: ServerAdminTest.azure, replies: [])
        await #expect(throws: DatabaseError.self) { try await SQLServerSecurity.permissions(on: .server, session: azure) }
        await #expect(throws: DatabaseError.self) { try await SQLServerSecurity.permissions(of: "amy", in: nil, session: azure) }
        #expect(azure.calls.isEmpty)
    }

    @Test("Server permissions read logins and server roles apart, in master: catches a server role’s permission shown on a login")
    func serverPermissions() async throws {
        let session = ServerAdminSession(server: ServerAdminTest.sql2022, defaultDatabase: "shop", replies: [("FROM sys.server_permissions AS p", ServerAdminTest.rows(
            ["class", "major_id", "permission_name", "state", "grantee", "grantee_type", "grantor", "securable_name", "principal_type"],
            [["100", "0", "VIEW SERVER STATE", "G", "ops", "SQL_LOGIN", "sa", nil, nil], ["101", "300", "ALTER", "G", "ops", "SQL_LOGIN", "sa", "auditors", "R"],
             ["101", "301", "IMPERSONATE", "G", "ops", "SQL_LOGIN", "sa", "app", "S"]]))])
        let permissions = try await SQLServerSecurity.permissions(of: "ops", in: nil, session: session)
        #expect(permissions.map(\.securable) == [.server, .serverRole("auditors"), .login("app")] && session.calls[0].database == "shop")
    }

    @Test("Built-in permissions come from the server for the securable’s class: catches a grid offering permissions the version doesn’t have")
    func builtinPermissions() async throws {
        let session = ServerAdminSession(replies: [("sys.fn_builtin_permissions(N'OBJECT')", ServerAdminTest.rows(
            ["permission_name", "covering_permission_name", "parent_class_desc", "parent_covering_permission_name"],
            [["ALTER", "CONTROL", "SCHEMA", "ALTER"], ["CONTROL", nil, "SCHEMA", "CONTROL"]]))])
        let list = try await SQLServerSecurity.builtinPermissions(for: .object(RelationalObjectRef(database: "shop", schema: "dbo", name: "t")), session: session)
        #expect(list.map(\.name) == ["ALTER", "CONTROL"] && list[0].coveringPermission == "CONTROL" && list[0].parentClass == "SCHEMA" && list[1].coveringPermission == nil)
    }

    @Test("Acting as someone else to read their permissions happens on a connection of its own that’s closed after: catches a pooled connection left impersonating")
    func effectivePermissions() async throws {
        let orders = SQLServerSecurable.object(RelationalObjectRef(database: "shop", schema: "dbo", name: "orders"))
        let reply = ServerAdminTest.rows(["permission_name", "subentity_name"], [["SELECT", ""], ["SELECT", "total"]])
        let session = ServerAdminSession(replies: [("sys.fn_my_permissions(N'[dbo].[orders]', N'OBJECT')", reply)])
        let mine = try await SQLServerSecurity.effectivePermissions(on: orders, session: session)
        #expect(mine == [SQLServerEffectivePermission(permission: "SELECT"), SQLServerEffectivePermission(permission: "SELECT", column: "total")])
        #expect(session.calls[0].isDedicated == false && !session.sentSQL[0].contains("EXECUTE AS"))

        let theirs = try await SQLServerSecurity.effectivePermissions(on: orders, for: .user("amy"), session: session)
        #expect(theirs.count == 2)
        let call = try #require(session.calls.last)
        #expect(call.isDedicated && call.database == "shop" && call.sql.hasPrefix("EXECUTE AS USER = N'amy';") && call.sql.hasSuffix("REVERT;"))
        #expect(session.openedConnections.last?.isClosed == true)

        let refused = ServerAdminSession(replies: [("EXECUTE AS", ServerAdminTest.error("Cannot execute as the database principal …", number: 15517))])
        do {
            _ = try await SQLServerSecurity.effectivePermissions(on: orders, for: .user("amy"), session: refused)
            Issue.record("A refused impersonation went through.")
        } catch let error as DatabaseError {
            #expect(error.errorDescription?.contains("IMPERSONATE") == true)
        }
        let allClosed = refused.openedConnections.allSatisfy { $0.isClosed }
        #expect(allClosed)
        let azure = ServerAdminSession(server: ServerAdminTest.azure, replies: [])
        await #expect(throws: DatabaseError.self) { try await SQLServerSecurity.effectivePermissions(on: .server, for: .login("amy"), session: azure) }
        await #expect(throws: DatabaseError.self) { try await SQLServerSecurity.effectivePermissions(on: .serverRole("x"), session: azure) }
        let server = try #require(SQLServerPermissionStatements.effectivePermissionsBatch(on: .server, for: .login("ops")))
        #expect(server.contains("EXECUTE AS LOGIN = N'ops';") && server.contains("sys.fn_my_permissions(NULL, N'SERVER')"))
    }

    // MARK: Audits

    private static let auditColumns = ["audit_id", "name", "audit_guid", "type", "on_failure", "queue_delay", "is_enabled", "predicate", "log_file_path",
                                       "max_file_size", "max_rollover_files", "max_files", "reserve_disk_space", "status_desc", "status_time", "audit_file_path",
                                       "create_date", "modify_date"]

    @Test("Audits read their destination’s limits and filter, and their T-SQL comes back the same: catches unlimited rollover files written as 2147483647")
    func audits() async throws {
        let session = ServerAdminSession(replies: [("FROM sys.server_audits AS a", ServerAdminTest.rows(Self.auditColumns, [
            ["65536", "Logins", "8C5A1E7E-2D65-4F5B-9A0C-6E3F2B1D4A5C", "FL", "0", "1000", "1", "([server_principal_name]<>'svc')", "/var/opt/mssql/audit/",
             "256", "2147483647", "0", "0", "STARTED", "2026-11-29T10:00:00.000", "/var/opt/mssql/audit/Logins_8C5A.sqlaudit", nil, nil],
        ]))])
        let audit = try #require(try await SQLServerSecurity.audits(session: session).first)
        #expect(audit.destination == .file(folder: "/var/opt/mssql/audit/", maxSizeMB: 256, maxRolloverFiles: nil, maxFiles: nil, reservesDiskSpace: false))
        #expect(audit.predicate == "[server_principal_name]<>'svc'" && audit.isEnabled && audit.status == "STARTED")
        #expect(SQLServerAuditStatements.definition(audit)
            == "TO FILE (FILEPATH = N'/var/opt/mssql/audit/', MAXSIZE = 256 MB, MAX_ROLLOVER_FILES = UNLIMITED, RESERVE_DISK_SPACE = OFF) WITH (QUEUE_DELAY = 1000, ON_FAILURE = CONTINUE) WHERE [server_principal_name]<>'svc'")
        let azure = ServerAdminSession(server: ServerAdminTest.azure, replies: [])
        await #expect(throws: DatabaseError.self) { try await SQLServerSecurity.audits(session: azure) }
    }

    @Test("An audit is changed while it’s off and turned back on after, and taking its filter away is REMOVE WHERE: catches ALTER SERVER AUDIT refused on a running audit")
    func alteringAudits() {
        let audit = SQLServerAudit(name: "Logins", destination: .file(folder: "/audit/", maxSizeMB: nil, maxRolloverFiles: 10, maxFiles: nil, reservesDiskSpace: false),
                                   predicate: "server_principal_name <> N'svc'", isEnabled: true)
        var edited = audit
        edited.name = "SignIns"
        edited.predicate = nil
        edited.queueDelay = 0
        #expect(SQLServerSecurity.alterAudit(audit, to: edited).batches == [
            "ALTER SERVER AUDIT [Logins] WITH (STATE = OFF)",
            "ALTER SERVER AUDIT [Logins] TO FILE (FILEPATH = N'/audit/', MAXSIZE = UNLIMITED, MAX_ROLLOVER_FILES = 10, RESERVE_DISK_SPACE = OFF) WITH (QUEUE_DELAY = 0, ON_FAILURE = CONTINUE)",
            "ALTER SERVER AUDIT [Logins] REMOVE WHERE",
            "ALTER SERVER AUDIT [Logins] MODIFY NAME = [SignIns]",
            "ALTER SERVER AUDIT [SignIns] WITH (STATE = ON)",
        ])
        var off = audit
        off.isEnabled = false
        #expect(SQLServerSecurity.alterAudit(audit, to: off).batches == ["ALTER SERVER AUDIT [Logins] WITH (STATE = OFF)"])
        #expect(SQLServerSecurity.dropAudit(audit).batches == ["ALTER SERVER AUDIT [Logins] WITH (STATE = OFF)", "DROP SERVER AUDIT [Logins]"])
        let created = SQLServerSecurity.createAudit(audit)
        #expect(created.batches.count == 2 && created.batches[1] == "ALTER SERVER AUDIT [Logins] WITH (STATE = ON)")
        let limited = SQLServerAudit(name: "a", destination: .file(folder: "/a", maxSizeMB: 1, maxRolloverFiles: nil, maxFiles: 4, reservesDiskSpace: true), queueDelay: 500)
        #expect(SQLServerAuditStatements.definition(limited).contains("MAX_FILES = 4") && !SQLServerAuditStatements.definition(limited).contains("MAX_ROLLOVER_FILES"))
        #expect(SQLServerSecurity.auditProblems(limited, server: ServerAdminTest.sql2022)
            == ["An audit file must be allowed at least 2 MB.", "The queue delay is 0 (write each record at once) or at least 1,000 milliseconds."])
        #expect(SQLServerSecurity.auditProblems(SQLServerAudit(name: "w", destination: .applicationLog), server: ServerAdminTest.sql2022)
            == ["Only SQL Server on Windows writes audits to a Windows event log."])
        #expect(SQLServerSecurity.auditProblems(SQLServerAudit(name: "w", destination: .applicationLog), server: ServerAdminTest.sql2019).isEmpty)
        #expect(SQLServerSecurity.auditProblems(audit, server: ServerAdminTest.managedInstance).count == 1)
    }

    @Test("Specifications read their actions with what they’re on and by whom, and change while off: catches a database action written without its BY clause")
    func specifications() async throws {
        let session = ServerAdminSession(replies: [("FROM sys.database_audit_specifications AS s",
                                                    ServerAdminTest.rows(["specification_id", "name", "audit_name", "is_enabled", "create_date", "modify_date"],
                                                                         [["65536", "ShopReads", "Logins", "1", nil, nil]])
                                                    + ServerAdminTest.rows(["specification_id", "audit_action_name", "is_group", "class_desc", "principal_name",
                                                                            "schema_name", "object_name", "database_name"],
                                                                           [["65536", "SELECT", "0", "SCHEMA", "public", nil, "dbo", "shop"],
                                                                            ["65536", "UPDATE", "0", "OBJECT_OR_COLUMN", "app", "dbo", "orders", "shop"],
                                                                            ["65536", "DATABASE_OBJECT_CHANGE_GROUP", "1", "DATABASE", "public", nil, "shop", "shop"]]))])
        let specification = try #require(try await SQLServerSecurity.databaseAuditSpecifications(in: "shop", session: session).first)
        #expect(specification.actions.map(\.clause) == ["(SELECT ON SCHEMA::[dbo] BY [public])", "(UPDATE ON OBJECT::[dbo].[orders] BY [app])",
                                                         "(DATABASE_OBJECT_CHANGE_GROUP)"])
        #expect(SQLServerSecurity.createAuditSpecification(specification).batches == [
            "CREATE DATABASE AUDIT SPECIFICATION [ShopReads] FOR SERVER AUDIT [Logins] ADD (SELECT ON SCHEMA::[dbo] BY [public]), ADD (UPDATE ON OBJECT::[dbo].[orders] BY [app]), ADD (DATABASE_OBJECT_CHANGE_GROUP) WITH (STATE = ON)",
        ])
        var edited = specification
        edited.actions.removeFirst()
        edited.actions.append(SQLServerAuditAction(name: "EXECUTE", isGroup: false, securable: .database("shop"), principal: nil))
        #expect(SQLServerSecurity.alterAuditSpecification(specification, to: edited).batches == [
            "ALTER DATABASE AUDIT SPECIFICATION [ShopReads] WITH (STATE = OFF)",
            "ALTER DATABASE AUDIT SPECIFICATION [ShopReads] DROP (SELECT ON SCHEMA::[dbo] BY [public]), ADD (EXECUTE ON DATABASE::[shop] BY [public])",
            "ALTER DATABASE AUDIT SPECIFICATION [ShopReads] WITH (STATE = ON)",
        ])
        #expect(SQLServerSecurity.dropAuditSpecification(specification).batches
            == ["ALTER DATABASE AUDIT SPECIFICATION [ShopReads] WITH (STATE = OFF)", "DROP DATABASE AUDIT SPECIFICATION [ShopReads]"])
        #expect(SQLServerSecurity.createAuditSpecification(SQLServerAuditSpecification(name: "S", audit: "Logins",
                                                                                      actions: [SQLServerAuditAction(name: "FAILED_LOGIN_GROUP")])).database == "master")
    }

    @Test("Audit records come newest first from the audit’s own files, filtered on the server with LIKE wildcards escaped: catches a search for 50% matching everything")
    func auditRecords() async throws {
        let audit = SQLServerAudit(name: "Logins", guid: "8c5a1e7e-2d65-4f5b-9a0c-6e3f2b1d4a5c",
                                   destination: .file(folder: "/var/opt/mssql/audit", maxSizeMB: nil, maxRolloverFiles: nil, maxFiles: nil, reservesDiskSpace: false))
        let session = ServerAdminSession(replies: [("sys.fn_get_audit_file", ServerAdminTest.rows(
            ["event_time", "sequence_number", "action_id", "action_name", "succeeded", "session_id", "server_principal_name", "database_principal_name",
             "database_name", "schema_name", "object_name", "statement", "client_ip", "application_name", "file_name", "audit_file_offset"],
            [["2026-11-29T10:00:00.1234567", "1", "LGIF", "LOGIN FAILED", "0", "0", "app", nil, nil, nil, nil, "Login failed for user 'app'.", "10.0.0.5",
              "Orders API", "/var/opt/mssql/audit/Logins_8C5A1E7E.sqlaudit", "5632"]]))])
        let query = SQLServerAuditLogQuery(since: ServerAdminTest.utc("2026-11-29T00:00:00"), search: "50%_", failuresOnly: true, limit: 100)
        let records = try await SQLServerSecurity.auditRecords(of: audit, query: query, session: session)
        #expect(records.count == 1 && !records[0].succeeded && records[0].action == "LOGIN FAILED" && records[0].clientAddress == "10.0.0.5")
        let sql = session.sentSQL[0]
        #expect(sql.contains("sys.fn_get_audit_file(N'/var/opt/mssql/audit/Logins_*.sqlaudit', DEFAULT, DEFAULT)"))
        #expect(sql.contains("UPPER(f.file_name) LIKE N'%8C5A1E7E-2D65-4F5B-9A0C-6E3F2B1D4A5C%'") && sql.contains("f.succeeded = 0"))
        #expect(sql.contains("N'%50\\%\\_%' ESCAPE N'\\'") && sql.contains("SELECT TOP (100)") && sql.contains("f.event_time >= CONVERT(datetime2, '2026-11-29T00:00:00.000', 126)"))
        // sys.dm_audit_actions calls an action’s name `name`.
        #expect(sql.contains("SELECT TOP (1) a.name AS action_name FROM sys.dm_audit_actions"))
        let windows = SQLServerAudit(name: "W", destination: .securityLog)
        await #expect(throws: DatabaseError.self) { try await SQLServerSecurity.auditRecords(of: windows, session: session) }
    }

    @Test("The action catalog sorts groups by level and keeps the database actions apart: catches server groups offered in a database specification")
    func actionCatalog() async throws {
        let session = ServerAdminSession(replies: [("sys.dm_audit_actions", ServerAdminTest.rows(["action_name", "class_desc", "configuration_level"], [
            ["FAILED_LOGIN_GROUP", "SERVER", "Group"], ["SCHEMA_OBJECT_ACCESS_GROUP", "DATABASE", "Group"], ["SELECT", "OBJECT", "Action"],
            ["SELECT", "SCHEMA", "Action"], ["LOGIN FAILED", "LOGIN", "Action"],
        ]))])
        let catalog = try await SQLServerSecurity.auditActionCatalog(session: session)
        #expect(catalog == SQLServerAuditActionCatalog(serverGroups: ["FAILED_LOGIN_GROUP"], databaseGroups: ["SCHEMA_OBJECT_ACCESS_GROUP"], databaseActions: ["SELECT"]))
        #expect(session.sentSQL.first?.contains("SELECT DISTINCT name AS action_name") == true)
    }

    // MARK: Joined marks

    @Test("An Entra object ID is one string whatever joins its quotes, and audits’ text is read and searched scalar by scalar: catches an ID that runs as SQL, or a search that matches every record")
    func joinedMarks() async throws {
        let (accent, sign) = (SQLServerJoinedMarks.accent, SQLServerJoinedMarks.sign)
        for id in ["x'" + accent, "x" + sign + "'"] {
            let doubled = SQLServerJoinedMarks.doubling("'", in: id)
            let login = SQLServerSecurity.createLogin(SQLServerLoginDraft(name: "pug@example.com", source: .entra(objectID: id)), server: ServerAdminTest.azure)
            #expect(SQLServerJoinedMarks.scalars(login.batches.first) == SQLServerJoinedMarks.scalars("CREATE LOGIN [pug@example.com] FROM EXTERNAL PROVIDER WITH OBJECT_ID = '" + doubled + "'"))
            let user = SQLServerSecurity.createUser(SQLServerUserDraft(name: "pug@example.com", source: .entra(objectID: id)), in: "shop", server: ServerAdminTest.azure)
            #expect(SQLServerJoinedMarks.scalars(user.batches.first) == SQLServerJoinedMarks.scalars("CREATE USER [pug@example.com] FROM EXTERNAL PROVIDER WITH OBJECT_ID = '" + doubled + "'"))
        }
        for mark in ["%", "_", "[", "\\"] {
            for text in ["a" + mark + accent, "a" + sign + mark] {
                let escaped = text.unicodeScalars.map { String($0) == mark ? "\\" + mark : String($0) }.joined()
                let sql = SQLServerAuditStatements.recordsQuery(pattern: "/x", guid: nil, query: SQLServerAuditLogQuery(search: text))
                #expect(sql.utf8.contains("N'%\(escaped)%' ESCAPE N'\\'".utf8), "\(SQLServerJoinedMarks.scalars(text) ?? [])")
            }
        }
        #expect(SQLServerJoinedMarks.scalars(SQLServerAuditStatements.stripParentheses("(" + accent + "a)")) == SQLServerJoinedMarks.scalars(accent + "a"))
        #expect(SQLServerJoinedMarks.scalars(SQLServerAuditStatements.stripParentheses("([a]=" + sign + ")")) == SQLServerJoinedMarks.scalars("[a]=" + sign))
        #expect(SQLServerAuditStatements.stripParentheses("(a='x" + sign + "')') OR (b=1)") == "(a='x" + sign + "')') OR (b=1)")
        #expect(SQLServerAuditStatements.stripParentheses("((a) OR (b))") == "(a) OR (b)")
        let audit = SQLServerAudit(name: "Logins", destination: .file(folder: "a/b" + sign + "/", maxSizeMB: nil, maxRolloverFiles: nil, maxFiles: nil, reservesDiskSpace: false))
        #expect(SQLServerJoinedMarks.scalars(SQLServerAuditStatements.filePattern(of: audit)) == SQLServerJoinedMarks.scalars("a/b" + sign + "/Logins_*.sqlaudit"))
        let windows = SQLServerAudit(name: "Logins", destination: .file(folder: "C:\\" + accent + "a", maxSizeMB: nil, maxRolloverFiles: nil, maxFiles: nil, reservesDiskSpace: false))
        #expect(SQLServerJoinedMarks.scalars(SQLServerAuditStatements.filePattern(of: windows)) == SQLServerJoinedMarks.scalars("C:\\" + accent + "a\\Logins_*.sqlaudit"))
    }
}
