import Foundation
import Testing
@testable import PuggleDBKit

/// The catalog reader and the explorer tree against the local Redshift stand-in, through the real connector: SHOW
/// first, the SVV views and `pg_catalog` when SHOW can't list something, a table's layout facts and definitions, a
/// routine's parameters, Find in Explorer, and the cluster's and the workgroup's rows. Each test makes a schema of its
/// own and drops it after. Runs only through rs-run.sh (`RedshiftLive`).
@Suite("Live: Redshift catalog", .serialized, .enabled(if: RedshiftLive.isAvailable), .timeLimit(.minutes(3)))
struct RedshiftCatalogLiveTests {
    /// A session signed in to the stand-in's cluster (or workgroup) as `user`, over TLS checked against the run's CA.
    static func session(user: String = "puggle", serverless: Bool = false) async throws -> any RedshiftSession {
        let parts = try #require(RedshiftLive.parts(of: serverless ? RedshiftLive.serverlessURL : RedshiftLive.url))
        let ca = try #require(RedshiftLive.caPEM)
        let profile = RedshiftProfile(name: "Live catalog", deployment: serverless ? .serverless : .provisioned, host: parts.host, port: parts.port,
                                      database: parts.database, user: user, authentication: .password,
                                      tls: TLSSettings(caCertificate: CACertificate(fileName: "standin-ca.pem", pem: ca)))
        let password = user == parts.user ? parts.password : try #require(RedshiftLive.password(of: user))
        return try await RedshiftConnector(appVersion: "test").open(profile, secrets: ConnectionSecrets(password: password))
    }

    /// What `withSchema` made beyond its tables and plain view: each optional object's name, and the server's words for
    /// those it refused.
    struct Made {
        var refused: [String: String] = [:]

        /// Whether the object was made; an issue with the server's words when it wasn't.
        func has(_ name: String) -> Bool {
            guard let message = refused[name] else { return true }
            Issue.record("The stand-in refused \(name): \(message)")
            return false
        }
    }

    /// Runs `body` with a session as `user` and a schema of the test's own holding a table with a key distribution, a
    /// sort key, an identity column, encodings and keys; a second table with a foreign key to it, left out of snapshots;
    /// a view; and, when the server takes them, a late-binding view, a materialized view, a function and a procedure.
    ///
    /// Redshift lets only a superuser, or a user granted CREATE on the database, make a schema, so the stand-in's
    /// superuser makes it and grants `user` USAGE and CREATE on it; `user` makes and owns what's in it, as a regular
    /// user's own tables would be. The superuser drops the schema after.
    static func withSchema(user: String = "puggle", _ body: (any RedshiftSession, String, Made) async throws -> Void) async throws {
        try await RedshiftLive.withOverrides {
            let admin = try await Self.session(user: "puggle_admin")
            let session = user == "puggle_admin" ? admin : try await Self.session(user: user)
            let schema = "cat_live_\(UInt32.random(in: 1...UInt32.max))"
            func finish() async {
                try? await run(admin, "DROP SCHEMA \(schema) CASCADE")
                if user != "puggle_admin" { await session.disconnect() }
                await admin.disconnect()
            }
            do {
                try await run(admin, "CREATE SCHEMA \(schema)")
                if user != "puggle_admin" { try await run(admin, "GRANT USAGE, CREATE ON SCHEMA \(schema) TO \(user)") }
                try await run(session, """
                    CREATE TABLE \(schema).sales (id integer IDENTITY(1, 1) NOT NULL, listid integer NOT NULL DISTKEY, dateid smallint NOT NULL,
                        note varchar(40) ENCODE lzo, PRIMARY KEY (id), UNIQUE (note)) SORTKEY (dateid);
                    CREATE TABLE \(schema).lines (sale_id integer REFERENCES \(schema).sales (id), qty integer) BACKUP NO DISTSTYLE EVEN;
                    INSERT INTO \(schema).sales (listid, dateid, note) VALUES (1, 1, 'a'), (2, 2, 'b');
                    CREATE VIEW \(schema).sales_v AS SELECT id, note FROM \(schema).sales
                    """)
                var made = Made()
                let optional = [
                    ("sales_lbv", "CREATE VIEW \(schema).sales_lbv AS SELECT id FROM \(schema).sales WITH NO SCHEMA BINDING"),
                    ("sales_mv", "CREATE MATERIALIZED VIEW \(schema).sales_mv AS SELECT dateid, count(*) AS n FROM \(schema).sales GROUP BY dateid"),
                    ("f_add", "CREATE FUNCTION \(schema).f_add(integer, integer) RETURNS integer IMMUTABLE AS $$ SELECT $1 + $2 $$ LANGUAGE sql"),
                    ("p_touch", "CREATE PROCEDURE \(schema).p_touch(n integer) AS $$ BEGIN RAISE INFO 'n %', n; END; $$ LANGUAGE plpgsql"),
                ]
                for (name, statement) in optional {
                    do {
                        try await run(session, statement)
                    } catch {
                        made.refused[name] = (error as? any LocalizedError)?.errorDescription ?? "\(error)"
                    }
                }
                try await body(session, schema, made)
            } catch {
                await finish()
                throw error
            }
            await finish()
        }
    }

    /// Runs statements one at a time, failing with the server's words.
    static func run(_ session: any RelationalSession, _ script: String) async throws {
        for statement in splitStatements(script) {
            _ = try await session.execute(statement, parameters: [], in: session.defaultDatabase, options: RelationalExecuteOptions())
        }
    }

    /// A script's statements, split at the semicolons outside `$$` bodies.
    static func splitStatements(_ script: String) -> [String] {
        var statements: [String] = []
        var current = ""
        var inBody = false
        var rest = Substring(script)
        while let first = rest.first {
            if rest.hasPrefix("$$") {
                inBody.toggle()
                current += "$$"
                rest = rest.dropFirst(2)
                continue
            }
            if first == ";", !inBody {
                statements.append(current)
                current = ""
            } else {
                current.append(first)
            }
            rest = rest.dropFirst()
        }
        statements.append(current)
        return statements.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    @Test("SHOW lists the databases, the test's schema among dev's, and its tables and views, each view's kind told apart")
    func listings() async throws {
        try await Self.withSchema { session, schema, made in
            let databases = try await RedshiftCatalogReader.databases(session: session)
            #expect(databases.items.contains { $0.name == "dev" && $0.origin == .local }, "\(databases)")
            let schemas = try await RedshiftCatalogReader.schemaInfos(in: "dev", session: session)
            #expect(schemas.items.contains { $0.name == schema && $0.origin == .local && !$0.isSystem }, "\(schemas.items.map(\.name)) \(schemas.notes)")
            #expect(schemas.items.contains { $0.name == "pg_catalog" && $0.isSystem })
            let objects = try await RedshiftCatalogReader.catalogObjects(in: schema, database: "dev", session: session)
            let kinds = Dictionary(objects.items.map { ($0.ref.name, $0.kind) }, uniquingKeysWith: { first, _ in first })
            #expect(kinds["lines"] == .table && kinds["sales"] == .table && kinds["sales_v"] == .view, "\(kinds) \(objects.notes)")
            if made.has("sales_lbv") { #expect(kinds["sales_lbv"] == .lateBindingView, "\(kinds)") }
            if made.has("sales_mv") { #expect(kinds["sales_mv"] == .materializedView, "\(kinds)") }
            #expect(objects.items.map(\.ref.name) == objects.items.map(\.ref.name).sorted())
            let routines = try await RedshiftCatalogReader.routineList(in: schema, database: "dev", session: session)
            if made.has("f_add") {
                #expect(routines.items.first { $0.name == "f_add" }?.kind == .function, "\(routines)")
            }
            if made.has("p_touch") {
                #expect(routines.items.first { $0.name == "p_touch" }?.kind == .procedure, "\(routines)")
            }
        }
    }

    @Test("A table's columns say their types, identity, distribution key, sort key and encodings, and its keys are its informational ones")
    func columnsAndKeys() async throws {
        try await Self.withSchema { session, schema, _ in
            let sales = RelationalObjectRef(database: "dev", schema: schema, name: "sales")
            let columns = try await RedshiftCatalogReader.columnFacts(of: sales, session: session)
            #expect(columns.map(\.name) == ["id", "listid", "dateid", "note"])
            #expect(columns.first?.column.identity != RelationalColumnInfo.Identity.none, "\(String(describing: columns.first?.column))")
            #expect(columns.first { $0.name == "listid" }?.isDistributionKey == true && columns.first { $0.name == "dateid" }?.sortKeyPosition == 1,
                    "\(columns.map { "\($0.name) \($0.isDistributionKey) \(String(describing: $0.sortKeyPosition))" })")
            #expect(columns.first { $0.name == "note" }?.encoding == "lzo" && columns.first { $0.name == "note" }?.column.type.name == "character varying(40)",
                    "\(String(describing: columns.last))")
            let keys = try await RedshiftCatalogReader.keys(of: sales, session: session)
            #expect(Set(keys.items.map(\.kind)) == [.primaryKey, .unique] && keys.items.allSatisfy { !$0.isTrusted }, "\(keys)")
            let lineKeys = try await RedshiftCatalogReader.keys(of: RelationalObjectRef(database: "dev", schema: schema, name: "lines"), session: session)
            #expect(lineKeys.items.contains { $0.kind == .foreignKey && $0.foreignKey?.table.name == "sales" }, "\(lineKeys)")
        }
    }

    @Test("A table's details carry SHOW TABLE's statement and its layout as a rebuild reads it, and Count Rows counts it exactly")
    func details() async throws {
        try await Self.withSchema { session, schema, _ in
            let reader = RedshiftCatalogReader()
            let sales = RelationalObjectRef(database: "dev", schema: schema, name: "sales")
            let details = try await reader.details(of: sales, session: session)
            #expect(details.definition?.uppercased().hasPrefix("CREATE TABLE") == true, "\(details.definition ?? "nil")")
            #expect(details.properties[RedshiftTableProperties.distributionStyle] == "KEY(listid)", "\(details.properties)")
            #expect(details.properties[RedshiftTableProperties.sortKey] == "COMPOUND(dateid)", "\(details.properties)")
            #expect(details.properties[RedshiftTableProperties.backup] == "Yes", "\(details.properties)")
            #expect(details.constraints.contains { $0.kind == .primaryKey && $0.columns == ["id"] })
            let layout = try #require(RedshiftTableLayout(details: details))
            #expect(layout.distribution == .key("listid") && layout.sortKey == .compound(["dateid"]) && layout.isBackedUp, "\(layout)")
            let lines = try await reader.details(of: RelationalObjectRef(database: "dev", schema: schema, name: "lines"), session: session)
            #expect(lines.properties[RedshiftTableProperties.distributionStyle] == "EVEN" && lines.properties[RedshiftTableProperties.backup] == "No",
                    "\(lines.properties)")
            #expect(try await reader.exactRowCount(of: sales, session: session, timeout: .seconds(30)) == 2)
        }
    }

    @Test("A superuser's details read SVV_TABLE_INFO: the table's rows, and whether its sort key and encodings are AUTO")
    func tableInfo() async throws {
        try await Self.withSchema(user: "puggle_admin") { session, schema, _ in
            let facts = try await RedshiftCatalogReader.tableFacts(of: RelationalObjectRef(database: "dev", schema: schema, name: "sales"),
                                                                   includingTableInfo: true, session: session)
            #expect(facts.rowCount == 2 && facts.encodesAutomatically == false, "\(String(describing: facts.rowCount)) \(facts.notes)")
            #expect(facts.distribution?.description == "KEY(listid)" && facts.sortKey?.description == "COMPOUND(dateid)", "\(facts)")
        }
    }

    @Test("Views' statements: a view's CREATE OR REPLACE VIEW, a late-binding view's WITH NO SCHEMA BINDING, a materialized view's own; and a routine's")
    func definitions() async throws {
        try await Self.withSchema { session, schema, made in
            let reader = RedshiftCatalogReader()
            func ref(_ name: String) -> RelationalObjectRef { RelationalObjectRef(database: "dev", schema: schema, name: name) }
            let view = try await reader.definition(of: .object(ref("sales_v"), .view), session: session)
            #expect(view.uppercased().hasPrefix("CREATE OR REPLACE VIEW") || view.uppercased().hasPrefix("CREATE VIEW"), "\(view)")
            if made.has("sales_lbv") {
                let lateBinding = try await reader.definition(of: .object(ref("sales_lbv"), .view), session: session)
                #expect(lateBinding.uppercased().hasSuffix("WITH NO SCHEMA BINDING;\n"), "\(lateBinding)")
            }
            if made.has("sales_mv") {
                let materialized = try await reader.definition(of: .object(ref("sales_mv"), .view), session: session)
                #expect(materialized.uppercased().contains("MATERIALIZED VIEW"), "\(materialized)")
                #expect(try await reader.details(of: ref("sales_mv"), session: session).object.kind == .materializedView)
            }
            let routines = try await RedshiftCatalogReader.routineList(in: schema, database: "dev", session: session).items
            if made.has("p_touch") {
                let procedure = try #require(routines.first { $0.name == "p_touch" }, "\(routines)")
                let text = try await reader.definition(of: .routine(procedure), session: session)
                #expect(text.uppercased().contains("PROCEDURE") && text.contains("RAISE INFO"), "\(text)")
            }
            if made.has("f_add") {
                let function = try #require(routines.first { $0.name == "f_add" }, "\(routines)")
                let text = try await reader.definition(of: .routine(function), session: session)
                #expect(text.uppercased().contains("FUNCTION") && text.contains("$1 + $2"), "\(text)")
            }
        }
    }

    @Test("The explorer walks from Databases to the test's table's columns and keys, and Find in Explorer finds the table as the tree's node")
    func explorer() async throws {
        try await Self.withSchema { session, schema, made in
            let tree = RedshiftExplorerTree()
            let roots = try await tree.roots(session: session)
            #expect(roots.map(\.kind) == ["databases", "datashares", "cluster"] && roots.last?.detail == "puggledb-test", "\(roots)")
            let databases = try await tree.children(of: roots[0], session: session)
            let dev = try #require(databases.first { $0.title == "dev" }, "\(databases.map(\.title))")
            #expect(dev.badges.map(\.text).contains("Current"))
            let schemas = try await tree.children(of: dev, session: session)
            let own = try #require(schemas.first { $0.title == schema }, "\(schemas.map(\.title))")
            let folders = try await tree.children(of: own, session: session)
            #expect(folders.map(\.kind) == ["tables", "views", "functions", "procedures"])
            let tables = try await tree.children(of: folders[0], session: session)
            #expect(tables.map(\.title) == ["lines", "sales"], "\(tables.map(\.title))")
            let views = try await tree.children(of: folders[1], session: session)
            #expect(views.contains { $0.title == "sales_v" && $0.badges.isEmpty }, "\(views.map { "\($0.title) \($0.badges.map(\.text))" })")
            if made.has("sales_lbv") { #expect(views.first { $0.title == "sales_lbv" }?.badges.map(\.text) == ["Late-Binding"]) }
            if made.has("sales_mv") { #expect(views.first { $0.title == "sales_mv" }?.badges.map(\.text).first == "Materialized") }
            let sales = try #require(tables.last)
            let parts = try await tree.children(of: sales, session: session)
            let columns = try await tree.children(of: parts[0], session: session)
            #expect(columns.map(\.title) == ["id", "listid", "dateid", "note"]
                        && columns[1].badges.map(\.text).contains("Dist Key") && columns[2].badges.map(\.text).contains("Sort Key 1"),
                    "\(columns.map { "\($0.title) \($0.badges.map(\.text))" })")
            let keys = try await tree.children(of: parts[1], session: session)
            #expect(Set(keys.map(\.kind)) == ["primaryKey", "uniqueKey"], "\(keys.map { "\($0.kind) \($0.title)" })")

            let found = try await tree.search("sales_v", session: session, limit: 10)
            #expect(found.map(\.id) == views.filter { $0.title == "sales_v" }.map(\.id), "\(found.map(\.id))")
            let named = try await tree.search(schema, session: session, limit: 10)
            #expect(named.first?.id == own.id, "\(named.map(\.id))")
        }
    }

    @Test("SHOW PARAMETERS names a procedure's IN, INOUT and OUT parameters in order, SHOW PROCEDURES lists its IN and INOUT types, and PG_PROC_INFO names an IN-only one's")
    func parameters() async throws {
        try await Self.withSchema { session, schema, made in
            try await Self.run(session, """
                CREATE PROCEDURE \(schema).p_mix(n integer, INOUT flag boolean, total OUT bigint) AS $$ BEGIN total := n; END; $$ LANGUAGE plpgsql
                """)
            let mix = RelationalRoutine(database: "dev", schema: schema, name: "p_mix", kind: .procedure, arguments: "integer, boolean")
            let shown = try await RedshiftCatalogReader.parameters(of: mix, session: session)
            #expect(Self.described(shown.items) == ["1 IN n integer", "2 INOUT flag boolean", "3 OUT total bigint"], "\(shown)")
            let routines = try await RedshiftCatalogReader.routineList(in: schema, database: "dev", session: session).items
            #expect(routines.first { $0.name == "p_mix" }?.arguments == "integer, boolean", "\(routines)")
            if made.has("p_touch") {
                let rows = try await Self.procInfoRows(schema: schema, name: "p_touch", session: session)
                #expect(Self.described(RedshiftCatalogReader.catalogParameters(rows, inputTypes: "integer")) == ["1 IN n integer"], "\(rows)")
            }
        }
    }

    /// Parameters as `position mode name type`, "-" for a name or type the catalog doesn't give.
    static func described(_ parameters: [RedshiftCatalogParameter]) -> [String] {
        parameters.map { "\($0.position) \($0.mode.rawValue) \($0.name ?? "-") \($0.type?.name ?? "-")" }
    }

    /// PG_PROC_INFO's rows for a procedure, as the reader's fallback reads them.
    static func procInfoRows(schema: String, name: String, session: any RedshiftSession) async throws -> [RedshiftCatalogRow] {
        let statement = RedshiftCatalogStatements.routineParameters(schema: schema, name: name, procedure: true, sql: RedshiftCatalogSQL(session: session))
        return try await session.withConnection(to: "dev") { connection in try await RedshiftCatalogQueries.rows(statement, on: connection) }
    }

    @Test("PG_PROC_INFO's input types for a procedure with an OUT parameter are its IN and INOUT ones, so the fallback names all three")
    func parametersWithOutputFromCatalog() async throws {
        try await Self.withSchema { session, schema, _ in
            try await Self.run(session, """
                CREATE PROCEDURE \(schema).p_mix(n integer, INOUT flag boolean, total OUT bigint) AS $$ BEGIN total := n; END; $$ LANGUAGE plpgsql
                """)
            let rows = try await Self.procInfoRows(schema: schema, name: "p_mix", session: session)
            #expect(Self.described(RedshiftCatalogReader.catalogParameters(rows, inputTypes: "integer, boolean"))
                        == ["1 IN n integer", "2 INOUT flag boolean", "3 OUT total -"], "\(rows)")
        }
    }

    @Test("A Serverless workgroup's root is its workgroup, and its sessions read the same catalog")
    func workgroup() async throws {
        try await RedshiftLive.withOverrides {
            let session = try await Self.session(serverless: true)
            #expect(session.isServerless)
            let roots = try await RedshiftExplorerTree().roots(session: session)
            #expect(roots.last?.kind == "workgroup" && roots.last?.detail == "puggledb-wg", "\(roots)")
            let schemas = try? await RedshiftCatalogReader.schemaInfos(in: session.defaultDatabase, session: session)
            #expect(schemas?.items.contains { $0.name == "public" } == true, "\(String(describing: schemas))")
            await session.disconnect()
        }
    }
}
