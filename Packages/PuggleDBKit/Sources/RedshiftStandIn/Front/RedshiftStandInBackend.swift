import Foundation
import os

/// The stand-in's own side of the PostgreSQL server behind the fronts, as its superuser: setting the server up, the roles
/// sessions run as, and what the fronts look up (type OIDs, column facts). It keeps idle connections per database for
/// reuse; each is used by one task at a time.
final class RedshiftStandInBackend: Sendable {
    let server: RedshiftStandInConfiguration.Backend
    private let idle = OSAllocatedUnfairLock<[String: [RedshiftStandInBackendLink]]>(initialState: [:])
    private let typeMaps = OSAllocatedUnfairLock<[String: RedshiftStandInTypeMap]>(initialState: [:])
    private let isClosed = OSAllocatedUnfairLock(initialState: false)

    /// The advisory lock stand-ins in front of one server hold while they set it up, so two never make the same role.
    static let setupLock: Int64 = 0x5245_4453_4849_4654

    /// The database every cluster and workgroup has, which clients open unless they name another.
    static let defaultDatabase = "dev"

    /// The most idle connections kept for one database.
    private static let idleLimit = 4

    init(server: RedshiftStandInConfiguration.Backend) {
        self.server = server
    }

    // MARK: Connections

    /// Opens a connection as `user` (the superuser when nil) to `database`.
    func open(database: String, user: String? = nil, password: String? = nil, parameters: [(String, String)] = []) async throws -> RedshiftStandInBackendLink {
        try await RedshiftStandInBackendLink.open(host: server.host, port: server.port, user: user ?? server.user, password: password ?? server.password,
                                                  database: database, parameters: parameters)
    }

    /// Runs `body` on one of the superuser's connections to `database`, kept for reuse afterwards unless it broke.
    func withLink<Value: Sendable>(to database: String, _ body: @Sendable (RedshiftStandInBackendLink) async throws -> Value) async throws -> Value {
        let link: RedshiftStandInBackendLink
        if let kept = idle.withLock({ $0[database]?.popLast() }) {
            link = kept
        } else {
            link = try await open(database: database)
        }
        do {
            let value = try await body(link)
            keep(link, for: database)
            return value
        } catch let refusal as RedshiftStandInBackendRefusal {
            // The server refused a statement and is ready again: the connection is still good.
            keep(link, for: database)
            throw refusal
        } catch {
            await link.close()
            throw error
        }
    }

    private func keep(_ link: RedshiftStandInBackendLink, for database: String) {
        let kept = !isClosed.withLock { $0 } && idle.withLock { idle in
            guard idle[database, default: []].count < Self.idleLimit else { return false }
            idle[database, default: []].append(link)
            return true
        }
        if !kept {
            Task { await link.close() }
        }
    }

    /// Closes every kept connection to `database`, which CREATE DATABASE needs of its template.
    func closeIdle(to database: String) async {
        let links = idle.withLock { $0.removeValue(forKey: database) ?? [] }
        for link in links {
            await link.close()
        }
    }

    /// Lets go of `database` before a client's DROP DATABASE of it: closes the connections kept to it and forgets its
    /// types. On Redshift only users' sessions keep a database from being dropped, and these aren't any.
    func letGo(of database: String) async {
        typeMaps.withLock { $0[database] = nil }
        await closeIdle(to: database)
    }

    /// Closes every kept connection; later ones are closed as they're given back.
    func close() async {
        isClosed.withLock { $0 = true }
        let links = idle.withLock { idle in
            defer { idle = [:] }
            return idle.values.flatMap { $0 }
        }
        for link in links {
            await link.close()
        }
    }

    /// Runs a simple Query's text on a connection of its own to `database` as `user`, and returns every reply up to and
    /// without ReadyForQuery. COPY data the server asks for is refused.
    func exchange(_ sql: String, database: String, user: String, password: String) async throws -> [RedshiftStandInWireMessage] {
        let link = try await open(database: database, user: user, password: password)
        do {
            let replies = try await link.exchange(sql)
            await link.close()
            return replies
        } catch {
            await link.close()
            throw error
        }
    }

    /// How long SQL a statement's effects run as the superuser waits for a lock: the session the statement ran in may
    /// hold one, and waits for that SQL before its client hears the statement ended.
    static let superuserLockTimeout = "30s"

    /// Runs `sql` as the superuser on a connection of its own to `database`, where it commits on its own, waiting at most
    /// `superuserLockTimeout` for a lock. Returns nil once it ran, or why it didn't.
    func runAsSuperuser(_ sql: String, database: String) async -> String? {
        let link: RedshiftStandInBackendLink
        do {
            link = try await open(database: database, parameters: [("lock_timeout", Self.superuserLockTimeout)])
        } catch {
            return "\(error)"
        }
        do {
            try await link.run(sql, timeout: 300)
            await link.close()
            return nil
        } catch let refusal as RedshiftStandInBackendRefusal {
            await link.close()
            return refusal.notice.message
        } catch {
            await link.close()
            return "\(error)"
        }
    }

    // MARK: Setting the server up

    /// The setting a session's namespace GUID goes in, which the stand-in's SQL reports (`current_namespace`).
    static let namespaceSetting = "pg_standin.namespace"

    /// Makes what every stand-in in front of the server needs, if it isn't there yet: a role for each seeded user (with
    /// the password `backendPassword` gives it, a superuser for CREATEUSER), then the stand-in's SQL
    /// (`RedshiftStandInSetupSQL`: Redshift's internal superuser `rdsdb`, its types, functions, system views and settings)
    /// in `template1` and every database that doesn't have this version of it yet, then the `dev` database, where everyone
    /// may create in `public` as on Redshift. Stand-ins sharing the server take turns; a database dropped while they do
    /// is left out.
    func setUp(_ configuration: RedshiftStandInConfiguration) async throws {
        let admin = try await open(database: "postgres")
        do {
            try await admin.run("SELECT pg_advisory_lock(\(Self.setupLock))")
            let users = configuration.users.map { user in
                RedshiftStandInSetupSQL.createUserSQL(name: user.name, backendPassword: RedshiftStandInState.backendPassword(for: user.name, configuration: configuration),
                                                      superuser: user.isSuperuser)
            }
            if !users.isEmpty {
                try await admin.run(users.joined(separator: ";\n"))
            }
            let databases = try await admin.run("SELECT datname FROM pg_catalog.pg_database WHERE NOT datistemplate AND datname <> 'postgres' ORDER BY datname")
                .first?.rows.compactMap { $0.first ?? nil } ?? []
            await closeIdle(to: "template1")
            // A database that has this setup already keeps it untouched: making its views and functions again while
            // another stand-in's sessions use them could fail their statements.
            var outdated: [String] = []
            for database in databases {
                await closeIdle(to: database)
                do {
                    let isCurrent = try await hasCurrentSetup(database)
                    if !isCurrent { outdated.append(database) }
                } catch {
                    guard await isDropped(database, failure: error) else { throw error }
                }
            }
            var dropped: Set<String> = []
            try await RedshiftStandInSetupSQL.install(configuration: configuration, databases: outdated) { database, sql in
                guard !dropped.contains(database) else { return }
                do {
                    // A connection of its own each time: none is left open to template1, which CREATE DATABASE copies.
                    let link = try await self.open(database: database)
                    do {
                        _ = try await link.run(sql, timeout: 300)
                        await link.close()
                    } catch {
                        await link.close()
                        throw error
                    }
                } catch where outdated.contains(database) {
                    // A database dropped since the list was read has nothing left to set up; one still there fails the setup.
                    guard await self.isDropped(database, failure: error) else { throw error }
                    dropped.insert(database)
                }
            }
            let template = try await open(database: "template1")
            do {
                try await template.run("GRANT CREATE ON SCHEMA public TO PUBLIC")
                await template.close()
            } catch {
                await template.close()
                throw error
            }
            if try await admin.value("SELECT 1 FROM pg_database WHERE datname = '\(Self.defaultDatabase)'") == nil {
                try await admin.run("CREATE DATABASE \(Self.defaultDatabase)")
            }
            try await withLink(to: Self.defaultDatabase) { link in
                _ = try await link.run("GRANT CREATE ON SCHEMA public TO PUBLIC")
            }
            try await admin.run("SELECT pg_advisory_unlock(\(Self.setupLock))")
            await admin.close()
        } catch {
            await admin.close()
            throw error
        }
    }

    /// Whether `database` has this version of the stand-in's SQL: its fingerprint is the comment on the schema
    /// pg_standin, which the setup writes last.
    private func hasCurrentSetup(_ database: String) async throws -> Bool {
        let link = try await open(database: database)
        do {
            let fingerprint = try await link.value("SELECT pg_catalog.obj_description(pg_catalog.to_regnamespace('pg_standin'), 'pg_namespace')")
            await link.close()
            return fingerprint == RedshiftStandInSetupSQL.fingerprint
        } catch {
            await link.close()
            throw error
        }
    }

    /// Whether `database`, whose setup just failed with `failure`, has been dropped: the server said so (3D000), then or
    /// to a new connection. A drop that ends the connections to its database (DROP DATABASE … WITH (FORCE)) does so
    /// before it's done, while the database is still listed; a new connection waits for the drop to finish first.
    private func isDropped(_ database: String, failure: any Error) async -> Bool {
        func saysMissing(_ error: any Error) -> Bool { (error as? RedshiftStandInBackendRefusal)?.notice.sqlState == "3D000" }
        if saysMissing(failure) { return true }
        do {
            let link = try await open(database: database)
            await link.close()
            return false
        } catch {
            return saysMissing(error)
        }
    }

    /// Makes sure the role `name` exists and signs in with `password` (none: it can't sign in), with `isSuperuser` when
    /// that's given.
    func ensureRole(_ name: String, password: String?, isSuperuser: Bool? = nil) async throws {
        try await withLink(to: "postgres") { link in
            _ = try await link.run(Self.ensureRoleSQL(name, password: password, isSuperuser: isSuperuser))
        }
    }

    /// What a role the front makes for a sign-in's groups stands for on Redshift, as the stand-in's SQL marks it in the
    /// role setting `pg_standin.principal`: a group (temporary credentials' DbGroups) or a role (an identity provider's
    /// groups). A role that signs in, without a mark, is a user.
    enum Principal: String, Sendable {
        case group, role
    }

    /// Grants each of `roles` to `user`, making the ones the server lacks first, without sign-in and marked as `principal`.
    func grant(_ roles: [String], to user: String, as principal: Principal) async throws {
        guard !roles.isEmpty else { return }
        let statements = roles.map { role in
            Self.ensurePrincipalSQL(role, as: principal) + ";\nGRANT \(Self.identifier(role)) TO \(Self.identifier(user))"
        }
        let sql = statements.joined(separator: ";\n")
        try await withLink(to: "postgres") { link in
            _ = try await link.run(sql)
        }
    }

    /// A DO block that makes the role `name` without sign-in, marked as `principal`, unless the server has it: one SQL
    /// made keeps its own mark.
    static func ensurePrincipalSQL(_ name: String, as principal: Principal) -> String {
        """
            DO $standin$ BEGIN
              IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = \(literal(name))) THEN
                CREATE ROLE \(identifier(name)) NOLOGIN;
                ALTER ROLE \(identifier(name)) SET pg_standin.principal = \(literal(principal.rawValue));
              END IF;
            END $standin$
            """
    }

    /// A DO block that makes the role or brings an existing one in line.
    static func ensureRoleSQL(_ name: String, password: String?, isSuperuser: Bool?) -> String {
        var options = password.map { "LOGIN PASSWORD \(literal($0))" } ?? "NOLOGIN"
        if let isSuperuser { options += isSuperuser ? " SUPERUSER" : " NOSUPERUSER" }
        let create = "CREATE ROLE \(identifier(name)) \(options)"
        let alter = password == nil && isSuperuser == nil ? "NULL" : "ALTER ROLE \(identifier(name)) \(options)"
        return """
            DO $standin$ BEGIN
              IF NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = \(literal(name))) THEN
                \(create);
              ELSE
                \(alter);
              END IF;
            END $standin$
            """
    }

    /// `name` as a quoted identifier.
    static func identifier(_ name: String) -> String {
        "\"" + name.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// `text` as a string literal for a server whose `standard_conforming_strings` is off, as the stand-in's is: quotes and
    /// backslashes doubled.
    static func literal(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "''") + "'"
    }

    // MARK: Lookups

    /// The OIDs of `database`'s types that play Redshift's, read once. A database the stand-in's types aren't in yet
    /// gets an empty map, read again next time.
    func typeMap(for database: String) async -> RedshiftStandInTypeMap {
        if let known = typeMaps.withLock({ $0[database] }) { return known }
        let names = RedshiftStandInTypeOID.byTypeName.keys.sorted().map(Self.literal).joined(separator: ", ")
        // The stand-in's types are base types (a domain would be reported as its base type); pg_catalog wins over other
        // schemas for a name in several.
        let sql = """
            SELECT t.typname, t.oid::int8
            FROM pg_catalog.pg_type t JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
            WHERE t.typname IN (\(names)) AND t.typtype = 'b' AND n.nspname IN ('pg_catalog', 'pg_standin', 'public')
            ORDER BY CASE n.nspname WHEN 'pg_catalog' THEN 0 WHEN 'pg_standin' THEN 1 ELSE 2 END DESC
            """
        guard let rows = try? await withLink(to: database, { try await $0.run(sql) }).last?.rows else { return RedshiftStandInTypeMap() }
        var oids: [String: UInt32] = [:]
        for row in rows {
            guard row.count == 2, let name = row[0], let oid = row[1].flatMap({ UInt32($0) }) else { continue }
            oids[name] = oid
        }
        let map = RedshiftStandInTypeMap(backendOIDs: oids)
        if !oids.isEmpty {
            typeMaps.withLock { $0[database] = map }
        }
        return map
    }

    /// Forgets the type OIDs read so far, after the stand-in's types were installed.
    func forgetTypeMaps() {
        typeMaps.withLock { $0 = [:] }
    }

    /// What the server's catalogs in `database` say about the columns `keys`; columns it doesn't know are left out.
    func columnFacts(_ keys: [RedshiftStandInColumnKey], in database: String) async -> [RedshiftStandInColumnKey: RedshiftStandInColumnFacts] {
        guard !keys.isEmpty else { return [:] }
        let pairs = keys.map { "(\($0.table)::oid, \($0.column)::int2)" }.joined(separator: ", ")
        let sql = """
            SELECT a.attrelid::int8, a.attnum, n.nspname, c.relname, a.attname, a.attnotnull,
              a.attidentity <> '' OR coalesce(pg_catalog.pg_get_expr(d.adbin, d.adrelid) LIKE 'nextval(%', false),
              a.attcollation <> 0 AND coalesce(co.collisdeterministic, true)
            FROM pg_catalog.pg_attribute a
            JOIN pg_catalog.pg_class c ON c.oid = a.attrelid
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            LEFT JOIN pg_catalog.pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
            LEFT JOIN pg_catalog.pg_collation co ON co.oid = a.attcollation
            WHERE (a.attrelid, a.attnum) IN (VALUES \(pairs))
            """
        guard let rows = try? await withLink(to: database, { try await $0.run(sql) }).last?.rows else { return [:] }
        var facts: [RedshiftStandInColumnKey: RedshiftStandInColumnFacts] = [:]
        for row in rows {
            guard row.count == 8, let table = row[0].flatMap({ UInt32($0) }), let column = row[1].flatMap({ Int16($0) }) else { continue }
            facts[RedshiftStandInColumnKey(table: table, column: column)] = RedshiftStandInColumnFacts(
                schema: row[2] ?? "", table: row[3] ?? "", column: row[4] ?? "", isNotNull: row[5] == "t", isAutoIncrement: row[6] == "t",
                isCaseSensitive: row[7] == "t")
        }
        return facts
    }

    /// The SESSION TIMEOUT of the user whose role is `role`, in seconds, as the stand-in's setup SQL in `database` keeps
    /// it; nil when the user has none or the setup SQL isn't there.
    func sessionTimeout(of role: String, in database: String) async -> Double? {
        let value = try? await withLink(to: database) { link in
            try await link.value("SELECT session_timeout FROM pg_standin.user_settings(\(Self.literal(role)))")
        }
        return value.flatMap { $0 }.flatMap { Double($0) }.flatMap { $0 > 0 ? $0 : nil }
    }

    /// The role setting the stand-in's SQL keeps a user's password form in (`RedshiftStandInPasswordVerifier.storedForm`)
    /// when SQL made the user or changed its password.
    static let storedPasswordSetting = "pg_standin.password"

    /// The password form the stand-in's SQL keeps on the server for the user `name`, read as the server's superuser; nil
    /// when it keeps none: a seeded user whose password SQL never changed, or a user the server doesn't have.
    func storedPassword(of name: String) async -> String? {
        let prefix = Self.storedPasswordSetting + "="
        let value = try? await withLink(to: "postgres") { link in
            try await link.value("""
                SELECT substr(entry, \(prefix.count + 1)) FROM pg_catalog.pg_db_role_setting s
                  JOIN pg_catalog.pg_roles r ON r.oid = s.setrole, unnest(s.setconfig) AS entry
                 WHERE r.rolname = \(Self.literal(name)) AND s.setdatabase = 0 AND starts_with(entry, \(Self.literal(prefix)))
                 LIMIT 1
                """)
        }
        return value.flatMap { $0 }
    }

    /// Gives the role `name`, when the server has it, `password` to sign in with. A user SQL made has the password the
    /// stand-in's SQL chose; the fronts sign in as it with the one they work out (`RedshiftStandInState.backendPassword`).
    func setRolePassword(_ name: String, to password: String) async throws {
        try await withLink(to: "postgres") { link in
            _ = try await link.run("""
                DO $standin$ BEGIN
                  IF EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = \(Self.literal(name))) THEN
                    ALTER ROLE \(Self.identifier(name)) PASSWORD \(Self.literal(password));
                  END IF;
                END $standin$
                """)
        }
    }

    /// Whether the role `name` exists.
    func roleExists(_ name: String) async -> Bool {
        let value = try? await withLink(to: "postgres") { link in
            try await link.value("SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = \(Self.literal(name))")
        }
        return value != nil
    }
}
