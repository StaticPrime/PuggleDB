import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// The setup SQL as its builders write it, checked without a server: the parts and their order, each part's
/// statements, what `install` sends where, and the cluster, seed, user and query-log SQL.
@Suite("Redshift stand-in setup SQL")
struct RedshiftStandInSetupSQLTests {
    typealias Setup = RedshiftStandInSetupSQL

    /// The statements of a text as the backend splits them, each without its semicolon.
    static func statements(_ sql: String) -> [String] {
        let tokens = RedshiftStandInTokens(sql)
        return tokens.statementRanges().compactMap { range in
            let significant = tokens.tokens[range].filter { $0.isSignificant && tokens.text($0) != ";" }
            guard let first = significant.first, let last = significant.last else { return nil }
            return tokens.text(first.range.lowerBound..<last.range.upperBound)
        }
    }

    /// The object a top-level statement makes, as "function pg_standin.now_utc" or "view pg_catalog.stl_query"; nil
    /// for statements that make none.
    static func madeObject(_ statement: String) -> String? {
        let pattern = #/^CREATE\s+(?:OR\s+REPLACE\s+)?(TABLE|VIEW|FUNCTION|PROCEDURE|AGGREGATE|SCHEMA|EVENT\s+TRIGGER|COLLATION|EXTENSION)\s+(?:IF\s+NOT\s+EXISTS\s+)?([A-Za-z0-9_."]+)/#
            .ignoresCase()
        guard let match = statement.firstMatch(of: pattern) else { return nil }
        let kind = match.output.1.lowercased().replacingOccurrences(of: "\n", with: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return kind + " " + match.output.2.lowercased()
    }

    /// The `pg_standin` functions and relations a statement names: `pg_standin.now_utc`, `pg_standin.table_attributes`…
    static func references(_ statement: String) -> Set<String> {
        Set(statement.matches(of: #/pg_standin\.([a-z_][a-z0-9_]*)/#).map { "pg_standin." + $0.output.1 })
    }

    // MARK: Parts

    @Test("The parts install in dependency order")
    func partsInOrder() {
        #expect(Setup.parts.map(\.name) == ["core", "types", "functions", "spatial", "procedures", "catalogViews", "showFunctions", "systemViews",
                                            "sharing"])
        #expect(Set(Setup.parts.map(\.name)).count == Setup.parts.count)
    }

    @Test("Every part is a list of complete statements the setup may run", arguments: RedshiftStandInSetupSQL.parts.map(\.name))
    func partStatements(name: String) throws {
        let part = try #require(Setup.parts.first { $0.name == name })
        let statements = Self.statements(part.sql)
        #expect(!statements.isEmpty)
        let allowed: Set<String> = ["CREATE", "GRANT", "REVOKE", "DO", "COMMENT", "ALTER", "SELECT", "DROP", "SET", "INSERT", "UPDATE", "DELETE"]
        for statement in statements {
            let first = String(statement.prefix { $0.isLetter }).uppercased()
            #expect(allowed.contains(first), "\(name): \(statement.prefix(80))")
        }
        // Every string, quoted name, comment and dollar-quoted body is closed: the last token of the part ends a
        // statement rather than running on to the end of the text.
        let tokens = RedshiftStandInTokens(part.sql)
        let last = try #require(tokens.tokens.last { $0.isSignificant })
        #expect(tokens.text(last) == ";", "\(name) ends inside a literal or without a semicolon")
    }

    /// The plain `'…'` literals of `sql` that hold a backslash, those in dollar-quoted bodies too.
    static func plainLiteralsWithBackslash(_ sql: String) -> [String] {
        let tokens = RedshiftStandInTokens(sql)
        return tokens.tokens.flatMap { token -> [String] in
            let text = String(tokens.text(token))
            switch token.kind {
            case .string:
                return text.contains("\\") ? [text] : []
            case .dollarString:
                guard let tagEnd = text.dropFirst().firstIndex(of: "$") else { return [] }
                let tagLength = text.distance(from: text.startIndex, to: tagEnd) + 1
                guard text.count >= 2 * tagLength else { return [] }
                return plainLiteralsWithBackslash(String(text.dropFirst(tagLength).dropLast(tagLength)))
            default:
                return []
            }
        }
    }

    @Test("Each part keeps PostgreSQL's string rules: a backslash only in an E'…' string, doubled")
    func backslashes() {
        // The server reads a plain '…' literal's backslash as an escape (standard_conforming_strings is off), in a
        // function body too, so literals with backslashes must be E'…' with them doubled.
        for part in Setup.parts {
            for literal in Self.plainLiteralsWithBackslash(part.sql) {
                Issue.record("\(part.name): a plain literal holds a backslash: \(literal.prefix(60))")
            }
        }
        #expect(Self.plainLiteralsWithBackslash(#"SELECT E'a\\b', 'c', $f$ SELECT 'd\e' $f$"#) == [#"'d\e'"#])
    }

    @Test("A function, view or table the setup makes is made before a SQL function or view uses it")
    func madeBeforeUse() {
        var everyMade = Set<String>()
        for part in Setup.parts {
            for statement in Self.statements(part.sql) {
                if let made = Self.madeObject(statement) { everyMade.insert(String(made.split(separator: " ").last ?? "")) }
            }
        }
        var made = Set<String>()
        for part in Setup.parts {
            for statement in Self.statements(part.sql) {
                let object = Self.madeObject(statement)
                let name = object.map { String($0.split(separator: " ").last ?? "") }
                // PL/pgSQL bodies are read when they run, and DO blocks check what they use themselves.
                let isChecked = object != nil && !statement.localizedCaseInsensitiveContains("LANGUAGE plpgsql")
                if isChecked {
                    for reference in Self.references(statement) where everyMade.contains(reference) && reference != name {
                        #expect(made.contains(reference), "\(part.name): \(name ?? "") uses \(reference) before it's made")
                    }
                }
                if let name { made.insert(name) }
            }
        }
    }

    @Test("Every view in pg_catalog is granted to PUBLIC in its part")
    func viewsGranted() {
        for part in Setup.parts {
            let statements = Self.statements(part.sql)
            let views = statements.compactMap(Self.madeObject).filter { $0.hasPrefix("view pg_catalog.") }.map { String($0.dropFirst("view ".count)) }
            let grants = statements.filter { $0.uppercased().hasPrefix("GRANT SELECT ON") }.joined(separator: "\n").lowercased()
            for view in views {
                #expect(grants.contains(view), "\(part.name): \(view) isn't granted to PUBLIC")
            }
        }
    }

    // MARK: Install

    /// The calls `install` makes, in order.
    actor Calls {
        var calls: [(database: String, sql: String)] = []

        func add(_ database: String, _ sql: String) {
            calls.append((database, sql))
        }
    }

    static let configuration = RedshiftStandInConfiguration(backend: .init(password: "secret"), identity: nil)

    @Test("install sends the cluster, every part, the fingerprint and the seeds to template1, then the parts to each database")
    func installOrder() async throws {
        let calls = Calls()
        try await Setup.install(configuration: Self.configuration, databases: ["dev", "other"]) { database, sql in
            await calls.add(database, sql)
        }
        let made = await calls.calls
        let perDatabase = Setup.parts.count + 2
        #expect(made.map(\.database) == Array(repeating: "template1", count: perDatabase + 2)
                + Array(repeating: "dev", count: perDatabase) + Array(repeating: "other", count: perDatabase))
        guard made.count == 3 * perDatabase + 2 else { return }
        #expect(made[0].sql == Setup.clusterSQL(build: "1.0.12103"))
        for start in [1, perDatabase + 2, 2 * perDatabase + 2] {
            #expect(made[start].sql == Setup.preamble + Setup.refreshSQL)
            for (index, part) in Setup.parts.enumerated() {
                #expect(made[start + 1 + index].sql == Setup.preamble + Setup.unlessInstalled(part.sql))
            }
            #expect(made[start + 1 + Setup.parts.count].sql
                    == Setup.preamble + Setup.unlessInstalled("COMMENT ON SCHEMA pg_standin IS '" + Setup.fingerprint + "';"))
        }
        #expect(made[perDatabase + 1].sql == Setup.preamble + Setup.seedSQL(Self.configuration))
    }

    @Test("install stops at the first statement the server refuses")
    func installStops() async {
        struct Refused: Error {}
        let calls = Calls()
        await #expect(throws: Refused.self) {
            try await Setup.install(configuration: Self.configuration) { database, sql in
                await calls.add(database, sql)
                if sql.contains(Setup.parts[1].sql) { throw Refused() }
            }
        }
        #expect(await calls.calls.count == 4)
    }

    @Test("Each part runs as one DO block that does nothing where this setup is installed already", arguments: RedshiftStandInSetupSQL.parts.map(\.name))
    func partUnlessInstalled(name: String) throws {
        let part = try #require(Setup.parts.first { $0.name == name })
        let wrapped = Setup.unlessInstalled(part.sql)
        // One statement, so the part's own statements and dollar-quoted bodies sit inside the literal it executes.
        let statements = Self.statements(wrapped)
        #expect(statements.count == 1)
        #expect(statements.first?.hasPrefix("DO $s") == true)
        #expect(wrapped.contains("obj_description(to_regnamespace('pg_standin'), 'pg_namespace'), '') = '" + Setup.fingerprint + "' THEN"))
        #expect(wrapped.contains("EXECUTE " + RedshiftStandInSQLText.dollarQuoted(part.sql) + ";"))
    }

    @Test("The fingerprint names this setup, and the refresh keeps an install of the same one")
    func fingerprint() {
        #expect(Setup.fingerprint.wholeMatch(of: #/[0-9a-f]{24}/#) != nil)
        #expect(Setup.refreshSQL.contains("= '" + Setup.fingerprint + "' THEN"))
        #expect(Setup.refreshSQL.contains("DROP VIEW "))
        #expect(Setup.refreshSQL.contains("d.deptype IN ('i', 'e')"))
    }

    // MARK: Cluster, seeds and users

    @Test("The cluster part makes rdsdb, the system roles and the session settings Redshift's strings and dates need")
    func clusterSQL() {
        let sql = Setup.clusterSQL(build: "1.0.99999")
        #expect(sql.contains("CREATE ROLE rdsdb NOLOGIN SUPERUSER"))
        #expect(sql.contains("ALTER ROLE rdsdb SET pg_standin.build = %L', $s$1.0.99999$s$"))
        for role in ["sys:superuser", "sys:secadmin", "sys:dba", "sys:operator", "sys:monitor"] {
            #expect(sql.contains("('" + role + "', '"))
        }
        for setting in ["standard_conforming_strings = off", "escape_string_warning = off", "datestyle = 'ISO, MDY'", "timezone = 'UTC'",
                        "extra_float_digits = 0"] {
            #expect(sql.contains("ALTER ROLE ALL SET " + setting + ";"))
        }
    }

    @Test("The seeds keep the account's ID and make each group with its members, each role, and each identity provider")
    func seedSQL() {
        let account = "SELECT pg_standin.set_role_setting('rdsdb', 'account_id', $s$" + Self.configuration.account + "$s$)"
        #expect(Self.statements(Setup.seedSQL(Self.configuration)) == [
            account,
            "SELECT pg_standin.seed_principal($s$puggle_readers$s$, 'group', ARRAY[$s$puggle$s$]::text[])",
            "SELECT pg_standin.seed_principal($s$puggle_analyst$s$, 'role', ARRAY[]::text[])",
            #"SELECT pg_standin.seed_identity_provider($s${"enabled":true,"name":"puggle_entra","namespace":"aad","params":null,"type":"azure"}$s$)"#,
            #"SELECT pg_standin.seed_identity_provider($s${"enabled":true,"name":"puggle_idc","namespace":"awsidc","params":null,"type":"awsidc"}$s$)"#,
        ])
        var bare = Self.configuration
        bare.groups = []
        bare.roles = []
        bare.identityProviders = []
        #expect(Self.statements(Setup.seedSQL(bare)) == [account])
    }

    @Test("A user's backend role signs in with the backend password, a superuser exactly for CREATEUSER")
    func createUserSQL() {
        let superuser = Setup.createUserSQL(name: "puggle_admin", backendPassword: "rs-123", superuser: true)
        // The values inside take the first tag, so the block's own quote moves on to the next.
        #expect(superuser.hasPrefix("DO $s1$"))
        #expect(superuser.hasSuffix("$s1$"))
        #expect(superuser.contains("IF EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = $s$puggle_admin$s$) THEN"))
        #expect(superuser.contains("EXECUTE format('ALTER ROLE %I WITH LOGIN SUPERUSER PASSWORD %L', $s$puggle_admin$s$, $s$rs-123$s$);"))
        #expect(superuser.contains("EXECUTE format('CREATE ROLE %I WITH LOGIN SUPERUSER PASSWORD %L', $s$puggle_admin$s$, $s$rs-123$s$);"))
        let regular = Setup.createUserSQL(name: "o'neil", backendPassword: "p", superuser: false)
        #expect(regular.contains("WITH LOGIN NOSUPERUSER PASSWORD"))
        #expect(!regular.contains("WITH LOGIN SUPERUSER"))
        #expect(regular.contains("$s$o'neil$s$"))
        #expect(Self.statements(regular).count == 1)
    }

    // MARK: The query log

    static func record(_ id: Int64, text: String = "select 1", label: String? = nil, status: RedshiftStandInQueryRecord.Status = .running,
                       ended: Date? = nil, rows: Int64? = nil, error: String? = nil) -> RedshiftStandInQueryRecord {
        RedshiftStandInQueryRecord(id: id, session: 4242, user: "puggle", database: "dev", text: text, deployment: .provisioned, label: label,
                                   startedAt: Date(timeIntervalSince1970: 1_765_090_000.5), endedAt: ended, status: status, rows: rows, error: error)
    }

    @Test("The query log goes over as one JSON array, its times in seconds with microseconds, with each query's group and kind")
    func queryLogSQL() {
        let running = Self.record(1001)
        #expect(Setup.queryLogSQL([running], replace: true) == #"""
            SELECT pg_standin.put_queries($s$[{"id":1001,"session":4242,"user":"puggle","database":"dev","text":"select 1","deployment":"provisioned","started":1765090000.500000,"ended":null,"status":"running","rows":null,"error":null,"label":null,"type":null}]$s$, true)
            """#)
        var done = Self.record(1002, text: "select 'a\\b'\n$s$", label: "nightly", status: .failed, ended: Date(timeIntervalSince1970: 1_765_090_001.25),
                               rows: 3, error: "boom \"x\"")
        done.queryType = "UTILITY"
        #expect(Setup.queryLogSQL([running, done], replace: false) == #"""
            SELECT pg_standin.put_queries($s1$[{"id":1001,"session":4242,"user":"puggle","database":"dev","text":"select 1","deployment":"provisioned","started":1765090000.500000,"ended":null,"status":"running","rows":null,"error":null,"label":null,"type":null},{"id":1002,"session":4242,"user":"puggle","database":"dev","text":"select 'a\\b'\n$s$","deployment":"provisioned","started":1765090000.500000,"ended":1765090001.250000,"status":"failed","rows":3,"error":"boom \"x\"","label":"nightly","type":"UTILITY"}]$s1$, false)
            """#)
        #expect(Setup.queryLogSQL([], replace: true) == "SELECT pg_standin.put_queries($s$[]$s$, true)")
    }
}
