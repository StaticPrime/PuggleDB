import Foundation

/// Scripts for principals and databases: users of every kind, database and application roles, logins, server roles,
/// and `CREATE DATABASE` with the options that matter. Passwords are never readable, so scripts that need one carry a
/// template parameter (`<password, sysname,>`) for Specify Values, with a comment that says so.
enum SQLServerPrincipalScripts {
    typealias Statements = SQLServerScriptStatements

    static let passwordParameter = "N'" + SQLServerScriptLiterals.templateParameter("password", type: "sysname") + "'"
    static let passwordNote = SQLServerScriptText.comment("SQL Server never shows passwords: fill in the password (Specify Values) before running this.")

    // MARK: Users and roles

    /// A database principal: a user of any kind, a database role or an application role.
    static func databasePrincipal(_ name: String, database: String, context: SQLServerScriptContext, session: any RelationalSession) async throws
        -> SQLServerObjectScript {
        let literal = SQLServerScriptText.literal(name)
        let sets = try await SQLServerScriptCatalog.named([
            ("principal", """
                SELECT dp.principal_id, dp.type, dp.authentication_type, dp.default_schema_name, dp.default_language_name, dp.is_fixed_role,
                    SUSER_SNAME(dp.sid) AS login_name, c.name AS certificate_name, ak.name AS asymmetric_key_name, USER_NAME(dp.owning_principal_id) AS owner
                FROM sys.database_principals AS dp
                LEFT JOIN sys.certificates AS c ON c.sid = dp.sid
                LEFT JOIN sys.asymmetric_keys AS ak ON ak.sid = dp.sid
                WHERE dp.name = \(literal);
                """),
            ("memberships", """
                SELECT r.name FROM sys.database_role_members AS rm JOIN sys.database_principals AS r ON r.principal_id = rm.role_principal_id
                WHERE rm.member_principal_id = DATABASE_PRINCIPAL_ID(\(literal)) ORDER BY r.name;
                """),
            ("members", """
                SELECT m.name FROM sys.database_role_members AS rm JOIN sys.database_principals AS m ON m.principal_id = rm.member_principal_id
                WHERE rm.role_principal_id = DATABASE_PRINCIPAL_ID(\(literal)) ORDER BY m.name;
                """),
            ("permissions", """
                SELECT perm.state, perm.permission_name FROM sys.database_permissions AS perm
                WHERE perm.class = 0 AND perm.grantee_principal_id = DATABASE_PRINCIPAL_ID(\(literal)) AND perm.state IN ('G', 'W', 'D')
                ORDER BY perm.permission_name;
                """),
            ("properties", SQLServerObjectScripts.propertiesSQL(classCode: 4, idExpression: "DATABASE_PRINCIPAL_ID(\(literal))")),
        ], prologue: "", in: database, session: session)
        guard let row = sets["principal"]?.first else { throw SQLServerScriptingError.notFound("The user or role “\(name)”", database: database) }
        let principalID = row.int("principal_id") ?? 0
        if principalID < 5 || row.bool("is_fixed_role") {
            throw SQLServerScriptingError(.notScriptable, "“\(name)” is built into SQL Server, so it isn’t scripted.")
        }
        let type = row.text("type").trimmingCharacters(in: .whitespaces)
        let quoted = SQLServerScriptText.quote(name)
        var create: String
        var notes: [String] = []
        switch type {
        case "R":
            create = "CREATE ROLE \(quoted)" + authorization(row.optional("owner"), context: context) + ";"
        case "A":
            var options = ["PASSWORD = \(passwordParameter)"]
            if let schema = row.optional("default_schema_name") { options.append("DEFAULT_SCHEMA = " + SQLServerScriptText.quote(schema)) }
            create = "CREATE APPLICATION ROLE \(quoted) WITH " + options.joined(separator: ", ") + ";"
            notes.append(passwordNote)
        default:
            (create, notes) = createUser(name, type: type, row: row, context: context)
        }
        if context.options.checkExistence {
            create = Statements.guarded("DATABASE_PRINCIPAL_ID(\(literal)) IS NULL", create)
        }
        var script = SQLServerObjectScript(create: [SQLServerScriptBatch((notes + [create]).joined(separator: "\n"))])
        let memberships = (sets["memberships"] ?? []).map { "ALTER ROLE \(SQLServerScriptText.quote($0.text("name"))) ADD MEMBER \(quoted);" }
        let members = type == "R" ? (sets["members"] ?? []).map { "ALTER ROLE \(quoted) ADD MEMBER \(SQLServerScriptText.quote($0.text("name")));" } : []
        script.memberships = memberships + members
        if context.options.includePermissions {
            let rows = sets["permissions"] ?? []
            script.permissions = rows.filter { !($0.text("permission_name") == "CONNECT" && $0.text("state") == "G") }
                .map { Statements.permission(state: $0.text("state"), permission: $0.text("permission_name"), on: nil, grantee: name) }
            let isUser = !["R", "A"].contains(type)
            if isUser, !rows.contains(where: { $0.text("permission_name") == "CONNECT" }) {
                script.permissions.append("REVOKE CONNECT FROM \(quoted);")
            }
        }
        if context.options.includeExtendedProperties {
            script.properties = (sets["properties"] ?? []).map {
                Statements.addProperty($0.text("name"), value: $0.optional("value"), levels: .init([("USER", name)]),
                                       checkExistence: context.options.checkExistence)
            }
        }
        return script
    }

    /// CREATE USER for each kind of user, and notes the script needs.
    private static func createUser(_ name: String, type: String, row: SQLServerScriptRow, context: SQLServerScriptContext) -> (String, [String]) {
        let quoted = SQLServerScriptText.quote(name)
        let authentication = row.int("authentication_type") ?? 1
        var notes: [String] = []
        var options: [String] = []
        let schema = row.optional("default_schema_name").map { "DEFAULT_SCHEMA = " + SQLServerScriptText.quote($0) }
        var create: String
        switch type {
        case "C":
            return ("CREATE USER \(quoted) FOR CERTIFICATE \(SQLServerScriptText.quote(row.text("certificate_name")));", [])
        case "K":
            return ("CREATE USER \(quoted) FOR ASYMMETRIC KEY \(SQLServerScriptText.quote(row.text("asymmetric_key_name")));", [])
        case "E", "X":
            create = authentication == 1 ? "CREATE USER \(quoted) FROM LOGIN \(SQLServerScriptText.quote(row.optional("login_name") ?? name))"
                : "CREATE USER \(quoted) FROM EXTERNAL PROVIDER"
        case "U", "G":
            create = authentication == 3 ? "CREATE USER \(quoted)" : "CREATE USER \(quoted) FOR LOGIN \(SQLServerScriptText.quote(row.optional("login_name") ?? name))"
        default:
            switch authentication {
            case 0:
                create = "CREATE USER \(quoted) WITHOUT LOGIN"
            case 2:
                create = "CREATE USER \(quoted)"
                options.append("PASSWORD = \(passwordParameter)")
                if let language = row.optional("default_language_name") { options.append("DEFAULT_LANGUAGE = " + SQLServerScriptText.quote(language)) }
                notes.append(passwordNote)
            default:
                let login = row.optional("login_name")
                if login == nil { notes.append(SQLServerScriptText.comment("The login this user maps to isn’t on this server.")) }
                create = "CREATE USER \(quoted) FOR LOGIN \(SQLServerScriptText.quote(login ?? name))"
            }
        }
        if let schema { options.append(schema) }
        if !options.isEmpty { create += " WITH " + options.joined(separator: ", ") }
        return (create + ";", notes)
    }

    private static func authorization(_ owner: String?, context: SQLServerScriptContext) -> String {
        guard let owner, owner != "dbo" || context.options.includeOwner else { return "" }
        return " AUTHORIZATION " + SQLServerScriptText.quote(owner)
    }

    /// DROP USER, DROP ROLE or DROP APPLICATION ROLE.
    static func dropDatabasePrincipal(_ name: String, keyword: String, context: SQLServerScriptContext) -> String {
        let exists = "DATABASE_PRINCIPAL_ID(\(SQLServerScriptText.literal(name))) IS NOT NULL"
        if keyword == "APPLICATION ROLE" {
            let drop = "DROP APPLICATION ROLE \(SQLServerScriptText.quote(name));"
            return context.options.checkExistence ? Statements.guarded(exists, drop) : drop
        }
        return Statements.drop(keyword, SQLServerScriptText.quote(name), checkExistence: context.options.checkExistence, target: context.target, exists: exists)
    }

    /// Whether a database principal is a role, an application role or a user: the DROP keyword.
    static func dropKeyword(_ name: String, database: String, session: any RelationalSession) async throws -> String {
        let sql = "SELECT dp.type FROM sys.database_principals AS dp WHERE dp.name = \(SQLServerScriptText.literal(name));"
        guard let type = try await SQLServerScriptCatalog.rows(sql, in: database, session: session).first?.text("type").trimmingCharacters(in: .whitespaces) else {
            throw SQLServerScriptingError.notFound("The user or role “\(name)”", database: database)
        }
        return type == "R" ? "ROLE" : type == "A" ? "APPLICATION ROLE" : "USER"
    }

    // MARK: Logins and server roles

    /// A login of any kind, or a server role, read in master.
    static func serverPrincipal(_ name: String, context: SQLServerScriptContext, session: any RelationalSession) async throws -> SQLServerObjectScript {
        let literal = SQLServerScriptText.literal(name)
        let sets = try await SQLServerScriptCatalog.named([
            ("principal", """
                SELECT sp.principal_id, sp.type, sp.is_disabled, sp.default_database_name, sp.default_language_name, sp.is_fixed_role,
                    sl.is_policy_checked, sl.is_expiration_checked, CONVERT(varchar(100), sp.sid, 1) AS sid, c.name AS certificate_name,
                    ak.name AS asymmetric_key_name, SUSER_NAME(sp.owning_principal_id) AS owner
                FROM sys.server_principals AS sp
                LEFT JOIN sys.sql_logins AS sl ON sl.principal_id = sp.principal_id
                LEFT JOIN sys.certificates AS c ON c.sid = sp.sid
                LEFT JOIN sys.asymmetric_keys AS ak ON ak.sid = sp.sid
                WHERE sp.name = \(literal);
                """),
            ("memberships", """
                SELECT r.name FROM sys.server_role_members AS rm JOIN sys.server_principals AS r ON r.principal_id = rm.role_principal_id
                WHERE rm.member_principal_id = SUSER_ID(\(literal)) ORDER BY r.name;
                """),
            ("members", """
                SELECT m.name FROM sys.server_role_members AS rm JOIN sys.server_principals AS m ON m.principal_id = rm.member_principal_id
                WHERE rm.role_principal_id = SUSER_ID(\(literal)) ORDER BY m.name;
                """),
            ("permissions", """
                SELECT perm.state, perm.permission_name FROM sys.server_permissions AS perm
                WHERE perm.class = 100 AND perm.grantee_principal_id = SUSER_ID(\(literal)) AND perm.state IN ('G', 'W', 'D')
                ORDER BY perm.permission_name;
                """),
        ], prologue: "", in: SQLServerScriptCatalog.serverDatabase, session: session)
        guard let row = sets["principal"]?.first else { throw SQLServerScriptingError.notFound("The login “\(name)”", database: nil) }
        if row.bool("is_fixed_role") || name.hasPrefix("##") {
            throw SQLServerScriptingError(.notScriptable, "“\(name)” is built into SQL Server, so it isn’t scripted.")
        }
        let type = row.text("type").trimmingCharacters(in: .whitespaces)
        let quoted = SQLServerScriptText.quote(name)
        let azure = context.target.isAzureSQLDatabase
        var notes: [String] = []
        var create: String
        switch type {
        case "R":
            create = "CREATE SERVER ROLE \(quoted)" + (row.optional("owner").flatMap { $0 == "sa" && !context.options.includeOwner ? nil : $0 }
                .map { " AUTHORIZATION " + SQLServerScriptText.quote($0) } ?? "") + ";"
        case "U", "G":
            create = "CREATE LOGIN \(quoted) FROM WINDOWS" + loginDefaults(row, azure: azure, prefix: " WITH ") + ";"
        case "E", "X":
            create = "CREATE LOGIN \(quoted) FROM EXTERNAL PROVIDER;"
        case "C":
            create = "CREATE LOGIN \(quoted) FROM CERTIFICATE \(SQLServerScriptText.quote(row.text("certificate_name")));"
        case "K":
            create = "CREATE LOGIN \(quoted) FROM ASYMMETRIC KEY \(SQLServerScriptText.quote(row.text("asymmetric_key_name")));"
        default:
            var options = ["PASSWORD = \(passwordParameter)"]
            if let sid = row.optional("sid") { options.append("SID = " + sid) }
            create = "CREATE LOGIN \(quoted) WITH " + options.joined(separator: ", ") + loginDefaults(row, azure: azure, prefix: ", ")
            if !azure {
                create += ", CHECK_EXPIRATION = \(row.bool("is_expiration_checked") ? "ON" : "OFF"), CHECK_POLICY = \(row.bool("is_policy_checked") ? "ON" : "OFF")"
            }
            create += ";"
            notes.append(passwordNote)
        }
        if context.options.checkExistence {
            create = Statements.guarded("NOT EXISTS (SELECT 1 FROM sys.server_principals WHERE name = \(literal))", create)
        }
        var batches = [(notes + [create]).joined(separator: "\n")]
        if row.bool("is_disabled"), type != "R" { batches.append("ALTER LOGIN \(quoted) DISABLE;") }
        var script = SQLServerObjectScript(create: batches.map { SQLServerScriptBatch($0) })
        let memberships = (sets["memberships"] ?? []).map { "ALTER SERVER ROLE \(SQLServerScriptText.quote($0.text("name"))) ADD MEMBER \(quoted);" }
        let members = type == "R" ? (sets["members"] ?? []).map { "ALTER SERVER ROLE \(quoted) ADD MEMBER \(SQLServerScriptText.quote($0.text("name")));" } : []
        script.memberships = memberships + members
        if context.options.includePermissions {
            script.permissions = (sets["permissions"] ?? []).filter { !($0.text("permission_name") == "CONNECT SQL" && $0.text("state") == "G") }
                .map { Statements.permission(state: $0.text("state"), permission: $0.text("permission_name"), on: nil, grantee: name) }
        }
        return script
    }

    /// `DEFAULT_DATABASE = […], DEFAULT_LANGUAGE = […]`, which Azure SQL Database’s logins don’t take.
    private static func loginDefaults(_ row: SQLServerScriptRow, azure: Bool, prefix: String) -> String {
        guard !azure else { return "" }
        var options: [String] = []
        if let database = row.optional("default_database_name") { options.append("DEFAULT_DATABASE = " + SQLServerScriptText.quote(database)) }
        if let language = row.optional("default_language_name") { options.append("DEFAULT_LANGUAGE = " + SQLServerScriptText.quote(language)) }
        return options.isEmpty ? "" : prefix + options.joined(separator: ", ")
    }

    /// DROP LOGIN or DROP SERVER ROLE.
    static func dropServerPrincipal(_ name: String, isRole: Bool, context: SQLServerScriptContext) -> String {
        let drop = (isRole ? "DROP SERVER ROLE " : "DROP LOGIN ") + SQLServerScriptText.quote(name) + ";"
        guard context.options.checkExistence else { return drop }
        return Statements.guarded("EXISTS (SELECT 1 FROM sys.server_principals WHERE name = \(SQLServerScriptText.literal(name)))", drop)
    }

    // MARK: Databases

    /// CREATE DATABASE with its containment and collation, then the options that matter, each an ALTER DATABASE. Files
    /// are left to the server, whose folders differ from one server to the next.
    static func database(_ name: String, context: SQLServerScriptContext, session: any RelationalSession) async throws -> SQLServerObjectScript {
        let sql = """
            SELECT d.collation_name, d.compatibility_level, d.containment_desc, d.recovery_model_desc, d.is_read_committed_snapshot_on,
                d.snapshot_isolation_state_desc, d.is_auto_close_on, d.is_auto_shrink_on, d.is_auto_create_stats_on, d.is_auto_update_stats_on,
                d.is_auto_update_stats_async_on, d.page_verify_option_desc, d.is_parameterization_forced, d.is_trustworthy_on, d.is_db_chaining_on,
                d.delayed_durability_desc, d.target_recovery_time_in_seconds, d.is_read_only, SUSER_SNAME(d.owner_sid) AS owner
            FROM sys.databases AS d
            WHERE d.name = \(SQLServerScriptText.literal(name));
            """
        guard let row = try await SQLServerScriptCatalog.rows(sql, in: SQLServerScriptCatalog.serverDatabase, session: session).first else {
            throw SQLServerScriptingError.notFound("The database “\(name)”", database: nil)
        }
        let quoted = SQLServerScriptText.quote(name)
        let azure = context.target.isAzureSQLDatabase
        var create = "CREATE DATABASE \(quoted)"
        if !azure, row.text("containment_desc").uppercased() == "PARTIAL" { create += "\n    CONTAINMENT = PARTIAL" }
        if let collation = row.optional("collation_name") { create += "\n    COLLATE " + collation }
        create += ";"
        if context.options.checkExistence {
            create = Statements.guarded("DB_ID(\(SQLServerScriptText.literal(name))) IS NULL", create)
        }
        func onOff(_ value: Bool) -> String { value ? "ON" : "OFF" }
        var options: [String] = []
        if let level = row.int("compatibility_level") { options.append("COMPATIBILITY_LEVEL = \(level)") }
        if !azure, let recovery = row.optional("recovery_model_desc") { options.append("RECOVERY " + recovery.uppercased()) }
        options.append("READ_COMMITTED_SNAPSHOT " + onOff(row.bool("is_read_committed_snapshot_on")))
        options.append("ALLOW_SNAPSHOT_ISOLATION " + onOff(row.text("snapshot_isolation_state_desc").uppercased() == "ON"))
        options.append("AUTO_CREATE_STATISTICS " + onOff(row.bool("is_auto_create_stats_on")))
        options.append("AUTO_UPDATE_STATISTICS " + onOff(row.bool("is_auto_update_stats_on")))
        if row.bool("is_auto_update_stats_async_on") { options.append("AUTO_UPDATE_STATISTICS_ASYNC ON") }
        if row.bool("is_parameterization_forced") { options.append("PARAMETERIZATION FORCED") }
        if !azure {
            if row.bool("is_auto_close_on") { options.append("AUTO_CLOSE ON") }
            if row.bool("is_auto_shrink_on") { options.append("AUTO_SHRINK ON") }
            if let verify = row.optional("page_verify_option_desc"), verify.uppercased() != "CHECKSUM" { options.append("PAGE_VERIFY " + verify.uppercased()) }
            if row.bool("is_trustworthy_on") { options.append("TRUSTWORTHY ON") }
            if row.bool("is_db_chaining_on") { options.append("DB_CHAINING ON") }
            if let seconds = row.int("target_recovery_time_in_seconds"), seconds != 60 { options.append("TARGET_RECOVERY_TIME = \(seconds) SECONDS") }
        }
        if let durability = row.optional("delayed_durability_desc")?.uppercased(), durability != "DISABLED" { options.append("DELAYED_DURABILITY = " + durability) }
        if row.bool("is_read_only") { options.append("READ_ONLY") }
        var script = SQLServerObjectScript(create: [SQLServerScriptBatch(create)])
        script.create.append(SQLServerScriptBatch(options.map { "ALTER DATABASE \(quoted) SET \($0);" }.joined(separator: "\n")))
        if context.options.includeOwner, let owner = row.optional("owner"), !azure {
            script.properties.append(Statements.owner("DATABASE::" + quoted, owner: owner))
        }
        return script
    }

    static func dropDatabase(_ name: String, context: SQLServerScriptContext) -> String {
        Statements.drop("DATABASE", SQLServerScriptText.quote(name), checkExistence: context.options.checkExistence, target: context.target,
                        exists: "DB_ID(\(SQLServerScriptText.literal(name))) IS NOT NULL")
    }
}
