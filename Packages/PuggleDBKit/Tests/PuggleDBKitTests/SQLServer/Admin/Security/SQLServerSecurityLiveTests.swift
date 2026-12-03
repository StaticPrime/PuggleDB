import Foundation
import Testing
@testable import PuggleDBKit

/// Security against real servers: a login made, changed, mapped into a database and dropped; permissions granted,
/// read back and taken away, explicit and effective; roles, schemas, server roles, credentials and an audit. Every
/// server-level object is `puggledb_t_…` and removed, even after a failure.
@Suite("Live: SQL Server security", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct SQLServerSecurityLiveTests {
    @Test("A login goes through its life: made with its policy, read back, changed, mapped to a user with a role, granted SELECT, and dropped: catches statements the server refuses")
    func loginLifecycle() async throws {
        let login = ServerAdminLive.name("sec_login")
        try await ServerAdminLive.withScratch("security_login", cleanUp: ["IF SUSER_ID(N'\(login)') IS NOT NULL DROP LOGIN [\(login)]"]) { session, database in
            let server = session.server
            let draft = SQLServerLoginDraft(name: login, password: "Pug-Test-\(UUID().uuidString.prefix(8))-Aa1", checksPolicy: true, checksExpiration: false,
                                            defaultDatabase: database, serverRoles: ["dbcreator"])
            #expect(SQLServerSecurity.loginProblems(draft, server: server).isEmpty)
            try await SQLServerSecurity.createLogin(draft, server: server).apply(session: session)
            let made = try #require(try await SQLServerSecurity.logins(session: session).first { $0.name == login })
            #expect(made.kind == .sqlLogin && made.checksPolicy && !made.checksExpiration && made.defaultDatabase == database && made.serverRoles == ["dbcreator"])
            #expect(made.connectPermission == .grant && !made.isLocked && made.sid != nil)

            var edited = SQLServerLoginDraft(made)
            edited.isEnabled = false
            edited.serverRoles = []
            try await SQLServerSecurity.alterLogin(made, to: edited, server: server).apply(session: session)
            let changed = try #require(try await SQLServerSecurity.logins(session: session).first { $0.name == login })
            #expect(changed.isDisabled && changed.serverRoles.isEmpty)

            let none = try await SQLServerSecurity.loginMapping(for: changed, in: database, session: session)
            #expect(none.user == nil)
            let mapped = SQLServerLoginMapping(database: database, user: login, defaultSchema: "dbo", roles: ["db_datareader"])
            try await SQLServerSecurity.remapLogin(login, from: none, to: mapped).apply(session: session)
            let mapping = try await SQLServerSecurity.loginMapping(for: changed, in: database, session: session)
            #expect(mapping.user == login && mapping.roles == ["db_datareader"])
            let users = try await SQLServerSecurity.users(in: database, session: session)
            #expect(users.first { $0.name == login }?.login == login && users.first { $0.name == login }?.displayKind == "SQL user with login")

            try await ServerAdminLive.run("CREATE TABLE dbo.orders (id int PRIMARY KEY, total int)", in: database, session: session)
            let orders = SQLServerSecurable.object(RelationalObjectRef(database: database, schema: "dbo", name: "orders"))
            let grant = SQLServerPermission(securable: orders, grantee: login, permission: "SELECT", state: .grantWithGrantOption)
            try await SQLServerSecurity.permissionChange(on: orders, from: [], to: [grant]).apply(session: session)
            let granted = try await SQLServerSecurity.permissions(on: orders, session: session)
            #expect(granted.contains { $0.grantee == login && $0.permission == "SELECT" && $0.state == .grantWithGrantOption })
            let effective = try await SQLServerSecurity.effectivePermissions(on: orders, for: .user(login), session: session)
            #expect(effective.contains { $0.permission == "SELECT" && $0.column == nil })
            var denied = grant
            denied.state = .deny
            try await SQLServerSecurity.permissionChange(on: orders, from: granted, to: [denied]).apply(session: session)
            #expect(try await SQLServerSecurity.permissions(of: login, in: database, session: session).contains { $0.state == .deny && $0.permission == "SELECT" })
            let mine = try await SQLServerSecurity.effectivePermissions(on: .server, session: session)
            #expect(mine.contains { $0.permission == "CONTROL SERVER" })

            try await SQLServerSecurity.remapLogin(login, from: mapping, to: SQLServerLoginMapping(database: database)).apply(session: session)
            try await SQLServerSecurity.dropLogin(changed).apply(session: session)
            #expect(try await SQLServerSecurity.logins(session: session).allSatisfy { $0.name != login })
        }
    }

    @Test("Roles, application roles and schemas are made, changed and dropped in a database, and a server role and credential on the server: catches DROP refused for members or schemas")
    func principalsAndServerObjects() async throws {
        let role = ServerAdminLive.name("sec_role")
        let credential = ServerAdminLive.name("sec_cred")
        try await ServerAdminLive.withScratch("security_roles", cleanUp: ["IF SUSER_ID(N'\(role)') IS NOT NULL DROP SERVER ROLE [\(role)]",
                                                                         "IF EXISTS (SELECT 1 FROM sys.credentials WHERE name = N'\(credential)') DROP CREDENTIAL [\(credential)]"]) { session, database in
            let server = session.server
            try await SQLServerSecurity.createUser(SQLServerUserDraft(name: "worker", source: .withoutLogin), in: database, server: server).apply(session: session)
            try await SQLServerSecurity.createRole(named: "readers", members: ["worker"], in: database).apply(session: session)
            try await SQLServerSecurity.createSchema(named: "reports", owner: "readers", in: database).apply(session: session)
            let readers = try #require(try await SQLServerSecurity.roles(in: database, session: session).first { $0.name == "readers" })
            #expect(readers.members == ["worker"] && readers.ownedSchemas == ["reports"] && !readers.isFixed)
            try await ServerAdminLive.run("CREATE TABLE dbo.summary (id int)", in: database, session: session)
            try await SQLServerSecurity.transfer(RelationalObjectRef(database: database, schema: "dbo", name: "summary"), to: "reports").apply(session: session)
            #expect(try await SQLServerSecurity.schemas(in: database, session: session).first { $0.name == "reports" }?.objectCount == 1)
            try await SQLServerSecurity.dropRole(readers, in: database).apply(session: session)
            #expect(try await SQLServerSecurity.schemas(in: database, session: session).first { $0.name == "reports" }?.owner == "dbo")

            try await SQLServerSecurity.createApplicationRole(named: "billing", password: "App-\(UUID().uuidString.prefix(8))-Aa1", in: database).apply(session: session)
            let billing = try #require(try await SQLServerSecurity.applicationRoles(in: database, session: session).first { $0.name == "billing" })
            try await SQLServerSecurity.dropApplicationRole(billing, in: database).apply(session: session)

            try await SQLServerSecurity.createServerRole(named: role).apply(session: session)
            let serverRole = try #require(try await SQLServerSecurity.serverRoles(session: session).first { $0.name == role })
            #expect(!serverRole.isFixed)
            try await SQLServerSecurity.dropServerRole(serverRole).apply(session: session)

            try await SQLServerSecurity.createCredential(named: credential, identity: "puggledb_identity", secret: "not-a-real-secret").apply(session: session)
            #expect(try await SQLServerSecurity.credentials(session: session).contains { $0.name == credential && $0.identity == "puggledb_identity" })
            try await SQLServerSecurity.dropCredential(named: credential).apply(session: session)
        }
    }

    @Test("A file audit with a server specification is made, read with its status, changed while off, and dropped: catches ALTER refused on a running audit")
    func audits() async throws {
        let audit = ServerAdminLive.name("sec_audit")
        let specification = ServerAdminLive.name("sec_spec")
        try await ServerAdminLive.withScratch("security_audit", cleanUp: [
            "IF EXISTS (SELECT 1 FROM sys.server_audit_specifications WHERE name = N'\(specification)') BEGIN ALTER SERVER AUDIT SPECIFICATION [\(specification)] WITH (STATE = OFF); DROP SERVER AUDIT SPECIFICATION [\(specification)]; END",
            "IF EXISTS (SELECT 1 FROM sys.server_audits WHERE name = N'\(audit)') BEGIN ALTER SERVER AUDIT [\(audit)] WITH (STATE = OFF); DROP SERVER AUDIT [\(audit)]; END",
        ]) { session, _ in
            let made = SQLServerAudit(name: audit, destination: .file(folder: "/var/opt/mssql/log/", maxSizeMB: 2, maxRolloverFiles: 2, maxFiles: nil,
                                                                       reservesDiskSpace: false), isEnabled: true)
            #expect(SQLServerSecurity.auditProblems(made, server: session.server).isEmpty)
            try await SQLServerSecurity.createAudit(made).apply(session: session)
            try await SQLServerSecurity.createAuditSpecification(SQLServerAuditSpecification(name: specification, audit: audit, isEnabled: true,
                                                                                            actions: [SQLServerAuditAction(name: "FAILED_LOGIN_GROUP")])).apply(session: session)
            let read = try #require(try await SQLServerSecurity.audits(session: session).first { $0.name == audit })
            #expect(read.isEnabled && read.status == "STARTED" && read.guid != nil)
            let specs = try await SQLServerSecurity.serverAuditSpecifications(session: session)
            #expect(specs.first { $0.name == specification }?.actions.map(\.name) == ["FAILED_LOGIN_GROUP"])
            var slower = read
            slower.queueDelay = 2_000
            try await SQLServerSecurity.alterAudit(read, to: slower).apply(session: session)
            #expect(try await SQLServerSecurity.audits(session: session).first { $0.name == audit }?.queueDelay == 2_000)
            _ = try await SQLServerSecurity.auditRecords(of: read, session: session)
            let catalog = try await SQLServerSecurity.auditActionCatalog(session: session)
            #expect(catalog.serverGroups.contains("FAILED_LOGIN_GROUP") && catalog.databaseActions.contains("SELECT"))
            try await SQLServerSecurity.dropAuditSpecification(try #require(specs.first { $0.name == specification })).apply(session: session)
            try await SQLServerSecurity.dropAudit(slower).apply(session: session)
            #expect(try await SQLServerSecurity.audits(session: session).allSatisfy { $0.name != audit })
        }
    }
}
