import Foundation

/// Reading roles, and the statements that create, change and drop them.
enum PGRoleStatements {
    /// Every role with its memberships (each group once, though PostgreSQL 16 can grant one several times) and comment.
    static let rolesQuery = """
        SELECT r.rolname, r.oid, r.rolcanlogin, r.rolsuper, r.rolcreatedb, r.rolcreaterole, r.rolinherit, r.rolreplication,
               r.rolbypassrls, r.rolconnlimit, extract(epoch FROM r.rolvaliduntil) AS rolvaliduntil,
               pg_catalog.to_json(ARRAY(SELECT DISTINCT g.rolname FROM pg_catalog.pg_auth_members m
                                        JOIN pg_catalog.pg_roles g ON g.oid = m.roleid
                                        WHERE m.member = r.oid)) AS memberof,
               pg_catalog.shobj_description(r.oid, 'pg_authid') AS description
        FROM pg_catalog.pg_roles r
        """

    static func roles(session: any PostgresSession) async throws -> [PGRole] {
        let result = try await session.query(rolesQuery, in: session.profile.initialDatabase)
        return try PGNamedRows(result).all.map(role(from:)).sorted { UserAdministration.nameOrder($0.name, $1.name) }
    }

    /// A `rolesQuery` row. A password valid until `infinity` never expires, as one without a date doesn't.
    static func role(from row: PGNamedRow) throws -> PGRole {
        let validUntil = row.date("rolvaliduntil")
        return PGRole(
            name: try row.required("rolname"),
            oid: row.uint32("oid") ?? 0,
            canLogin: row.flag("rolcanlogin"),
            isSuperuser: row.flag("rolsuper"),
            canCreateDatabases: row.flag("rolcreatedb"),
            canCreateRoles: row.flag("rolcreaterole"),
            inherits: row.flag("rolinherit", otherwise: true),
            canReplicate: row.flag("rolreplication"),
            bypassesRowSecurity: row.flag("rolbypassrls"),
            connectionLimit: row.int("rolconnlimit") ?? -1,
            validUntil: validUntil == .distantFuture ? nil : validUntil,
            memberOf: row.strings("memberof").sorted(by: UserAdministration.nameOrder),
            comment: row.text("description")
        )
    }

    // MARK: Statements

    static func createSQL(_ role: PGRole, password: String?) -> [String] {
        let name = PostgresSQL.quoteIdentifier(role.name)
        var options = [
            role.canLogin ? "LOGIN" : "NOLOGIN",
            role.isSuperuser ? "SUPERUSER" : "NOSUPERUSER",
            role.canCreateDatabases ? "CREATEDB" : "NOCREATEDB",
            role.canCreateRoles ? "CREATEROLE" : "NOCREATEROLE",
            role.inherits ? "INHERIT" : "NOINHERIT",
            role.canReplicate ? "REPLICATION" : "NOREPLICATION",
            role.bypassesRowSecurity ? "BYPASSRLS" : "NOBYPASSRLS",
            "CONNECTION LIMIT \(connectionLimit(role))",
        ]
        if let password, !password.isEmpty { options.append(passwordOption(password)) }
        if let validUntil = role.validUntil { options.append("VALID UNTIL " + PGValues.literal(PGStatementWriting.timestamp(validUntil))) }
        var statements = ["CREATE ROLE \(name) WITH " + options.joined(separator: " ")]
        for group in PGStatementWriting.unique(role.memberOf) {
            statements.append("GRANT \(PostgresSQL.quoteIdentifier(group)) TO \(name)")
        }
        if let comment = comment(role) { statements.append("COMMENT ON ROLE \(name) IS \(PGValues.literal(comment))") }
        return statements
    }

    /// The statements that turn `old` into `new`, renaming it first. Names are compared scalar by scalar, as PostgreSQL
    /// compares them: a new name that differs only in how an accent is written is another name, and is written.
    static func alterSQL(from old: PGRole, to new: PGRole, password: String?) -> [String] {
        var statements: [String] = []
        let name = PostgresSQL.quoteIdentifier(new.name)
        if !ScalarName.same(old.name, new.name) {
            statements.append("ALTER ROLE \(PostgresSQL.quoteIdentifier(old.name)) RENAME TO \(name)")
        }
        var options: [String] = []
        func attribute(_ before: Bool, _ after: Bool, _ keyword: String) {
            if before != after { options.append((after ? "" : "NO") + keyword) }
        }
        attribute(old.canLogin, new.canLogin, "LOGIN")
        attribute(old.isSuperuser, new.isSuperuser, "SUPERUSER")
        attribute(old.canCreateDatabases, new.canCreateDatabases, "CREATEDB")
        attribute(old.canCreateRoles, new.canCreateRoles, "CREATEROLE")
        attribute(old.inherits, new.inherits, "INHERIT")
        attribute(old.canReplicate, new.canReplicate, "REPLICATION")
        attribute(old.bypassesRowSecurity, new.bypassesRowSecurity, "BYPASSRLS")
        if connectionLimit(old) != connectionLimit(new) { options.append("CONNECTION LIMIT \(connectionLimit(new))") }
        if let password { options.append(password.isEmpty ? "PASSWORD NULL" : passwordOption(password)) }
        if old.validUntil != new.validUntil {
            options.append("VALID UNTIL " + PGValues.literal(new.validUntil.map(PGStatementWriting.timestamp) ?? "infinity"))
        }
        if !options.isEmpty { statements.append("ALTER ROLE \(name) WITH " + options.joined(separator: " ")) }

        // Groups by their scalars: of two whose names differ only in how an accent is written, each is a membership.
        let before = PGStatementWriting.unique(old.memberOf)
        let after = PGStatementWriting.unique(new.memberOf)
        for group in before where !after.containsByScalars(group) {
            statements.append("REVOKE \(PostgresSQL.quoteIdentifier(group)) FROM \(name)")
        }
        for group in after where !before.containsByScalars(group) {
            statements.append("GRANT \(PostgresSQL.quoteIdentifier(group)) TO \(name)")
        }
        if comment(old) != comment(new) {
            statements.append("COMMENT ON ROLE \(name) IS " + (comment(new).map(PGValues.literal) ?? "NULL"))
        }
        return statements
    }

    static func dropSQL(_ role: String) -> String {
        "DROP ROLE \(PostgresSQL.quoteIdentifier(role))"
    }

    /// The password as its SCRAM-SHA-256 secret.
    private static func passwordOption(_ password: String) -> String {
        "PASSWORD " + PGValues.literal(PGPasswordVerifier.scramSHA256(password))
    }

    /// Any negative limit is no limit, which the server writes as -1 (and refuses any other negative number for).
    private static func connectionLimit(_ role: PGRole) -> Int {
        max(role.connectionLimit, -1)
    }

    /// An empty comment is none, as COMMENT ON takes it.
    private static func comment(_ role: PGRole) -> String? {
        guard let comment = role.comment, !comment.isEmpty else { return nil }
        return comment
    }
}
