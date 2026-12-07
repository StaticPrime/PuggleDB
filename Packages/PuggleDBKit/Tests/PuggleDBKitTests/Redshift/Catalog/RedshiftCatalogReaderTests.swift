import Foundation
import Testing
@testable import PuggleDBKit

/// The catalog reader against canned replies: SHOW first, the SVV views when Redshift refuses it, a table's facts
/// from SHOW COLUMNS, SHOW CONSTRAINTS and SHOW TABLE, definitions, and the views that depend on a table.
@Suite("Redshift catalog reader")
struct RedshiftCatalogReaderTests {
    typealias Canned = RedshiftCatalogCanned

    static let showTable = """
        CREATE TABLE public.sales (
            salesid integer NOT NULL ENCODE az64,
            listid integer ENCODE az64 distkey,
            id bigint NOT NULL IDENTITY(1,1) ENCODE az64,
            dateid smallint ENCODE raw,
            note character varying(256) DEFAULT 'none'::character varying COLLATE case_insensitive ENCODE lzo,
            PRIMARY KEY (salesid),
            UNIQUE (note),
            FOREIGN KEY (listid) REFERENCES listing(listid)
        )
        BACKUP NO
        DISTSTYLE KEY
        SORTKEY ( dateid );
        """

    @Test("A table's facts: SHOW reads across from the session's database, SHOW TABLE and UNIQUE names in the table's own")
    func tableFacts() async throws {
        let sql = RedshiftCatalogSQL()
        let ref = RelationalObjectRef(database: "shop", schema: "public", name: "sales")
        let session = Canned.session(byDatabase: [
            "dev": [
                "SHOW TABLES FROM SCHEMA shop.public LIKE 'sales'": Canned.show(Canned.tableColumns, [
                    Canned.table("sales_old"), Canned.table("sales", ["database_name": "shop", "dist_style": "KEY", "remarks": "Sales"]),
                ]),
                "SHOW COLUMNS FROM TABLE shop.public.sales": Canned.show(Canned.columnColumns, [
                    Canned.column("salesid", 1, "integer", ["is_nullable": "NO"]),
                    Canned.column("listid", 2, "integer", ["dist_key": "1"]),
                    Canned.column("id", 3, "bigint", ["column_default": "\"identity\"(1234, 2, '1,1'::text)", "is_nullable": "NO"]),
                    Canned.column("dateid", 4, "smallint", ["sort_key": "1", "sort_key_type": "COMPOUND", "encoding": "raw"]),
                    Canned.column("note", 5, "character varying", ["character_maximum_length": "256", "column_default": "'none'::character varying",
                                                                   "collation": "case_insensitive", "remarks": "A note", "encoding": "lzo"]),
                ]),
                "SHOW CONSTRAINTS PRIMARY KEYS FROM TABLE shop.public.sales": Canned.show(Canned.primaryKeyColumns, [
                    ["database_name": "shop", "schema_name": "public", "table_name": "sales", "pk_name": "sales_pkey", "column_name": "salesid",
                     "key_seq": "1"],
                ]),
                "SHOW CONSTRAINTS FOREIGN KEYS FROM TABLE shop.public.sales": Canned.show(Canned.foreignKeyColumns, [
                    ["pk_database_name": "shop", "pk_schema_name": "public", "pk_table_name": "listing", "pk_column_name": "listid",
                     "fk_database_name": "shop", "fk_schema_name": "public", "fk_table_name": "sales", "fk_column_name": "listid", "key_seq": "1",
                     "fk_name": "sales_listid_fkey", "pk_name": "listing_pkey"],
                ]),
                "SHOW CONSTRAINTS FOREIGN KEYS EXPORTED FROM TABLE shop.public.sales": Canned.show(Canned.foreignKeyColumns, [
                    ["pk_database_name": "shop", "pk_schema_name": "public", "pk_table_name": "sales", "pk_column_name": "salesid",
                     "fk_database_name": "shop", "fk_schema_name": "public", "fk_table_name": "refunds", "fk_column_name": "salesid", "key_seq": "1",
                     "fk_name": "refunds_salesid_fkey", "pk_name": "sales_pkey"],
                ]),
            ],
            "shop": [
                "SHOW TABLE public.sales": Canned.text("Show Table DDL statement", Self.showTable),
                RedshiftCatalogStatements.catalogConstraints(schema: "public", table: "sales", sql: sql): Canned.show(
                    ["constraint_name", "constraint_type", "definition"], [
                        ["constraint_name": "sales_note_key", "constraint_type": "u", "definition": "UNIQUE (note)"],
                        ["constraint_name": "sales_pkey", "constraint_type": "p", "definition": "PRIMARY KEY (salesid)"],
                    ]),
            ],
        ])
        let facts = try await RedshiftCatalogReader.tableFacts(of: ref, session: session)
        #expect(facts.kind == .table && facts.owner == "awsuser" && facts.comment == "Sales" && facts.ref == ref)
        #expect(facts.columns.map(\.name) == ["salesid", "listid", "id", "dateid", "note"])
        let id = try #require(facts.column(named: "id"))
        #expect(id.column.identity == .always && id.column.identitySeed == "1" && id.column.identityIncrement == "1")
        #expect(id.column.defaultExpression == nil && !id.column.isWritable)
        let note = try #require(facts.column(named: "note"))
        #expect(note.column.type.name == "character varying(256)" && note.column.defaultExpression == "'none'::character varying")
        #expect(note.column.collation == "case_insensitive" && note.column.comment == "A note" && note.encoding == "lzo")
        #expect(facts.distribution == RedshiftCatalogDistribution(style: .key, key: "listid") && facts.column(named: "listid")?.isDistributionKey == true)
        #expect(facts.sortKey == RedshiftCatalogSortKey(style: .compound, columns: ["dateid"]) && facts.column(named: "dateid")?.sortKeyPosition == 1)
        #expect(facts.isBackedUp == false && facts.encodesAutomatically == nil)
        #expect(facts.constraints.map(\.name) == ["sales_pkey", "sales_note_key", "sales_listid_fkey"])
        #expect(facts.constraints.allSatisfy { !$0.isTrusted })
        #expect(facts.constraints.last?.foreignKey == RelationalForeignKeyTarget(table: RelationalObjectRef(database: "shop", schema: "public", name: "listing"),
                                                                                 columns: ["listid"]))
        #expect(facts.column(named: "salesid")?.column.isPrimaryKey == true && facts.column(named: "listid")?.column.references?.table.name == "listing")
        #expect(facts.referencedBy == [RelationalConstraintReference(table: RelationalObjectRef(database: "shop", schema: "public", name: "refunds"),
                                                                     constraint: "refunds_salesid_fkey", columns: ["salesid"], referencedColumns: ["salesid"])])
        #expect(facts.definition?.hasPrefix("CREATE TABLE public.sales (") == true && facts.definition?.hasSuffix("SORTKEY ( dateid );\n") == true)
        #expect(facts.notes.isEmpty)
        // SHOW reads across from the session's own database; only SHOW TABLE and pg_constraint need the table's.
        #expect(session.calls.filter { $0.database == "shop" }.map(\.sql) == ["SHOW TABLE public.sales",
                                                                              RedshiftCatalogStatements.catalogConstraints(schema: "public", table: "sales",
                                                                                                                           sql: sql)])
        #expect(!session.sentSQL.contains { $0.contains("svv_table_info") })

        let details = try await RedshiftCatalogReader().details(of: ref, session: session)
        #expect(details.rowIdentity == ["salesid"] && details.definition == facts.definition)
        #expect(RedshiftTableFacts(details: details).sortKey == facts.sortKey)
        // DDL's table layout reads the same facts from them.
        let layout = try #require(RedshiftTableLayout(details: details))
        #expect(layout.distribution == .key("listid") && layout.sortKey == .compound(["dateid"]) && !layout.isBackedUp)
    }

    @Test("A table's details carry SVV_TABLE_INFO's layout in the words DDL reads: AUTO distribution, sort key and encodings")
    func layoutProperties() async throws {
        let sql = RedshiftCatalogSQL()
        let ref = RelationalObjectRef(database: "dev", schema: "public", name: "events")
        let showTable = "CREATE TABLE public.events (\n    id bigint ENCODE az64,\n    at timestamp without time zone ENCODE az64\n)\nDISTSTYLE AUTO;"
        let session = Canned.session([
            "SHOW TABLES FROM SCHEMA dev.public LIKE 'events'": Canned.show(Canned.tableColumns, [Canned.table("events", ["dist_style": "AUTO"])]),
            "SHOW COLUMNS FROM TABLE dev.public.events": Canned.show(Canned.columnColumns, [
                Canned.column("id", 1, "bigint", ["table_name": "events"]),
                Canned.column("at", 2, "timestamp without time zone", ["table_name": "events"]),
            ]),
            "SHOW TABLE public.events": Canned.text("Show Table DDL statement", showTable),
            RedshiftCatalogStatements.tableInfo(ref, sql: sql): Canned.show(["diststyle", "sortkey1", "sortkey_num", "encoded", "tbl_rows", "size"], [
                ["diststyle": "AUTO(KEY(id))", "sortkey1": "AUTO(SORTKEY)", "sortkey_num": "0", "encoded": "Y, AUTO(ENCODE)", "tbl_rows": "1200",
                 "size": "5"],
            ]),
        ])
        let details = try await RedshiftCatalogReader().details(of: ref, session: session)
        #expect(details.properties["Distribution Style"] == "AUTO(KEY(id))" && details.properties["Sort Key"] == "AUTO")
        #expect(details.properties["Encoding"] == "AUTO" && details.properties["Backup"] == "Yes")
        #expect(details.definition == showTable + "\n" && details.object.estimatedRows == 1200 && details.tableSize == 5 * 1_048_576)
        let facts = RedshiftTableFacts(details: details)
        #expect(facts.sortKey == RedshiftCatalogSortKey(style: .auto) && facts.encodesAutomatically == true)
        // DDL's table layout keeps SORTKEY AUTO and ENCODE AUTO, which SHOW TABLE leaves out.
        let layout = try #require(RedshiftTableLayout(details: details))
        #expect(layout.distribution == .auto && layout.sortKey == .auto && layout.encodesAutomatically && layout.isBackedUp)
        #expect(facts.distribution == RedshiftCatalogDistribution(style: .auto, effectiveStyle: .key, key: "id") && facts.column(named: "id")?.isDistributionKey == true)

        // Without SVV_TABLE_INFO, a table without sort key columns doesn't say whether its key is AUTO or NONE.
        let unread = try await RedshiftCatalogReader.tableFacts(of: ref, session: session)
        #expect(unread.sortKey == nil && unread.details.properties["Sort Key"] == nil)
        #expect(unread.encodesAutomatically == nil && unread.details.properties["Encoding"] == nil)
        #expect(unread.details.properties["Distribution Style"] == "AUTO")

        func row(_ values: [String: String]) -> RedshiftCatalogRow { RedshiftCatalogRow(values) }
        #expect(RedshiftCatalogReader.sortKey(shown: RedshiftCatalogSortKey.none, stated: nil, info: row(["sortkey_num": "0"])) == RedshiftCatalogSortKey.none)
        #expect(RedshiftCatalogReader.sortKey(shown: RedshiftCatalogSortKey.none, stated: nil, info: row(["sortkey1": "AUTO(SORTKEY(at))", "sortkey_num": "1"]))
            == RedshiftCatalogSortKey(style: .auto))
        let keyed = RedshiftCatalogSortKey(style: .compound, columns: ["at"])
        #expect(RedshiftCatalogReader.sortKey(shown: keyed, stated: nil, info: row(["sortkey1": "AUTO(SORTKEY(at))", "sortkey_num": "1"]))
            == RedshiftCatalogSortKey(style: .auto, columns: ["at"]))
        #expect(RedshiftCatalogReader.sortKey(shown: keyed, stated: nil, info: nil) == keyed)
        #expect(RedshiftCatalogReader.sortKey(shown: RedshiftCatalogSortKey.none, stated: nil, info: nil) == nil)
    }

    @Test("A materialized view a read without SHOW TABLES' subtype finds has its kind from SVV_MV_INFO")
    func materializedViewWithoutSubtype() async throws {
        let sql = RedshiftCatalogSQL()
        let ref = RelationalObjectRef(database: "dev", schema: "public", name: "mv")
        let session = Canned.session([
            "SELECT * FROM svv_all_tables WHERE database_name = 'dev' AND schema_name = 'public' AND table_name = 'mv'": Canned.show(
                ["database_name", "schema_name", "table_name", "table_type"], [
                    ["database_name": "dev", "schema_name": "public", "table_name": "mv", "table_type": "VIEW"],
                ]),
            "SHOW COLUMNS FROM TABLE dev.public.mv": Canned.show(Canned.columnColumns, [Canned.column("a", 1, "integer", ["table_name": "mv"])]),
            RedshiftCatalogStatements.viewDefinition(schema: "public", name: "mv", sql: sql): Canned.show(["definition"], [
                ["definition": "create materialized view mv as select a from t;"],
            ]),
            RedshiftCatalogStatements.materializedViews(database: "dev", schema: "public", name: "mv", sql: sql): Canned.show(Canned.materializedViewColumns, [
                ["database_name": "dev", "schema_name": "public", "user_name": "awsuser", "name": "mv", "is_stale": "t", "state": "1", "autorefresh": "f"],
            ]),
        ])
        let facts = try await RedshiftCatalogReader.tableFacts(of: ref, session: session)
        #expect(facts.kind == .materializedView && facts.materializedView?.isStale == true)
        #expect(facts.definition == "create materialized view mv as select a from t;\n")
        let details = try await RedshiftCatalogReader().details(of: ref, session: session)
        #expect(details.object.kind == .materializedView && details.properties["Stale"] == "Yes")
        #expect(!session.sentSQL.contains("SHOW VIEW public.mv"))
    }

    @Test("A schema's objects from SHOW TABLES: each kind, no materialized views' storage tables, and Redshift's warnings as notes")
    func objects() async throws {
        let session = Canned.session([
            "SHOW TABLES FROM SCHEMA dev.public": Canned.show(Canned.tableColumns, [
                Canned.table("t1", ["dist_style": "AUTO (ALL)", "remarks": "First"]),
                Canned.table("v1", type: "VIEW", subtype: "REGULAR VIEW"),
                Canned.table("lbv", type: "VIEW", subtype: "LATE BINDING VIEW"),
                Canned.table("mv", type: "VIEW", subtype: "MATERIALIZED VIEW"),
                Canned.table("mv_tbl__mv__0"),
                Canned.table("spectrum_sales", type: "EXTERNAL TABLE", subtype: ""),
            ]) + [.message(Canned.warning("Couldn't read the datashare's objects."))],
        ])
        let listing = try await RedshiftCatalogReader.catalogObjects(in: "public", database: "dev", session: session)
        #expect(listing.items.map(\.ref.name) == ["lbv", "mv", "spectrum_sales", "t1", "v1"])
        #expect(listing.items.map(\.kind) == [.lateBindingView, .materializedView, .externalTable, .table, .view])
        #expect(listing.items.map(\.object.kind) == [.view, .materializedView, .externalTable, .table, .view])
        let t1 = try #require(listing.items.first { $0.ref.name == "t1" })
        #expect(t1.distribution == RedshiftCatalogDistribution(style: .auto, effectiveStyle: .all) && t1.object.comment == "First" && t1.object.owner == "awsuser")
        #expect(listing.items.first { $0.ref.name == "spectrum_sales" }?.origin == .external)
        #expect(listing.notes == ["Couldn't read the datashare's objects."])
        #expect(session.sentSQL == ["SHOW TABLES FROM SCHEMA dev.public"])
    }

    @Test("Past 10,000 rows SHOW TABLES refuses, so SVV_ALL_TABLES lists them, SVV_MV_INFO marks materialized views, and a note says so")
    func objectsPastTheLimit() async throws {
        let sql = RedshiftCatalogSQL()
        let session = Canned.session([
            "SHOW TABLES FROM SCHEMA dev.big": [.message(Canned.error("SHOW TABLES result exceeds the 10000 row limit", code: "XX000"))],
            "SELECT * FROM svv_all_tables WHERE database_name = 'dev' AND schema_name = 'big' ORDER BY table_name": Canned.show(
                ["database_name", "schema_name", "table_name", "table_type", "table_acl", "remarks"], [
                    ["database_name": "dev", "schema_name": "big", "table_name": "a", "table_type": "TABLE"],
                    ["database_name": "dev", "schema_name": "big", "table_name": "m", "table_type": "VIEW"],
                ]),
            RedshiftCatalogStatements.materializedViews(database: "dev", schema: "big", name: nil, sql: sql): Canned.show(Canned.materializedViewColumns, [
                ["database_name": "dev     ", "schema_name": "big     ", "user_name": "awsuser ", "name": "m       ", "is_stale": "f", "state": "1"],
            ]),
        ])
        let listing = try await RedshiftCatalogReader.catalogObjects(in: "big", database: "dev", session: session)
        #expect(listing.items.map(\.ref.name) == ["a", "m"] && listing.items.map(\.kind) == [.table, .materializedView])
        #expect(listing.notes == ["SHOW TABLES lists at most 10,000 rows, so this list was read from SVV_ALL_TABLES."])
    }

    @Test("Databases, schemas and routines from SHOW; schemas from SVV_ALL_SCHEMAS when SHOW SCHEMAS is refused")
    func databasesSchemasAndRoutines() async throws {
        let session = Canned.session([
            "SHOW DATABASES": Canned.show(Canned.databaseColumns, [
                ["database_name": "sales_share", "database_owner": "100", "database_type": "shared"],
                ["database_name": "dev", "database_owner": "1", "database_type": "local", "database_isolation_level": "Snapshot Isolation"],
                ["database_name": "awsdatacatalog", "database_owner": "1", "database_type": "auto mounted catalog"],
            ]),
            "SELECT * FROM svv_all_schemas WHERE database_name = 'dev' ORDER BY schema_name": Canned.show(Canned.schemaColumns, [
                ["database_name": "dev", "schema_name": "spectrum", "schema_owner": "100", "schema_type": "EXTERNAL", "source_database": "events"],
                ["database_name": "dev", "schema_name": "public", "schema_owner": "1", "schema_type": "local"],
                ["database_name": "dev", "schema_name": "pg_catalog", "schema_owner": "1", "schema_type": "local"],
            ]),
            "SHOW FUNCTIONS FROM SCHEMA dev.public": Canned.show(Canned.functionColumns, [
                ["database_name": "dev", "schema_name": "public", "function_name": "f_add", "number_of_arguments": "2",
                 "argument_list": "integer, integer", "return_type": "integer"],
            ]),
            "SHOW PROCEDURES FROM SCHEMA dev.public": Canned.show(Canned.procedureColumns, [
                ["database_name": "dev", "schema_name": "public", "procedure_name": "load_sales", "number_of_arguments": "1",
                 "argument_list": "character varying"],
            ]),
        ])
        let databases = try await RedshiftCatalogReader.databases(session: session).items
        #expect(databases.map(\.name) == ["awsdatacatalog", "dev", "sales_share"])
        #expect(databases.map(\.origin) == [.external, .local, .datashare] && databases[1].isolationLevel == "Snapshot Isolation")
        let schemas = try await RedshiftCatalogReader.schemaInfos(in: "dev", session: session)
        #expect(schemas.items.map(\.name) == ["pg_catalog", "public", "spectrum"] && schemas.notes.isEmpty)
        #expect(schemas.items.map(\.isSystem) == [true, false, false] && schemas.items[2].origin == .external && schemas.items[2].sourceDatabase == "events")
        let routines = try await RedshiftCatalogReader().routines(in: "public", database: "dev", session: session)
        #expect(routines.map(\.name) == ["f_add", "load_sales"] && routines.map(\.kind) == [.function, .procedure])
        #expect(routines[0].arguments == "integer, integer" && routines[0].result == "integer" && routines[0].routineID == "f_add(integer, integer)")
    }

    @Test("Definitions: SHOW TABLE as it is, a view's query made into CREATE OR REPLACE VIEW, a late-binding view's statement kept, a materialized view with AUTO REFRESH, a procedure, a function")
    func definitions() async throws {
        let sql = RedshiftCatalogSQL()
        let source = "SELECT $1 + $2"
        let session = Canned.session([
            "SHOW TABLE public.sales": Canned.text("Show Table DDL statement", Self.showTable),
            "SHOW VIEW public.v": Canned.text("Show View DDL statement", "SELECT sales.salesid FROM sales;"),
            "SHOW VIEW public.lbv": Canned.text("Show View DDL statement", "create view lbv as select * from public.sales with no schema binding;"),
            "SHOW TABLES FROM SCHEMA dev.public LIKE 'lbv2'": Canned.show(Canned.tableColumns, [
                Canned.table("lbv2", type: "VIEW", subtype: "LATE BINDING VIEW"),
            ]),
            "SHOW VIEW public.lbv2": Canned.text("Show View DDL statement", "SELECT sales.salesid FROM public.sales;"),
            RedshiftCatalogStatements.viewDefinition(schema: "public", name: "mv", sql: sql): Canned.show(["definition"], [
                ["definition": "create materialized view mv as select a from t;"],
            ]),
            RedshiftCatalogStatements.materializedViews(database: "dev", schema: "public", name: "mv", sql: sql): Canned.show(Canned.materializedViewColumns, [
                ["database_name": "dev", "schema_name": "public", "user_name": "awsuser", "name": "mv", "autorefresh": "t"],
            ]),
            "SHOW PROCEDURE public.load_sales(character varying)": Canned.text("Stored Procedure Definition",
                                                                             "CREATE OR REPLACE PROCEDURE public.load_sales(f character varying)\n LANGUAGE plpgsql\nAS $$\nBEGIN\nEND;\n$$"),
            RedshiftCatalogStatements.functionSource(schema: "public", name: "f_add", sql: sql): Canned.show(
                ["function_name", "argument_type", "argument_names", "result_type", "volatility", "language", "source"], [
                    ["function_name": "f_add", "argument_type": "integer, bigint", "result_type": "bigint", "volatility": "v", "language": "sql",
                     "source": "SELECT 0"],
                    ["function_name": "f_add", "argument_type": "integer, integer", "result_type": "integer", "volatility": "i", "language": "sql",
                     "source": source],
                ]),
        ])
        let reader = RedshiftCatalogReader()
        func ref(_ name: String) -> RelationalObjectRef { RelationalObjectRef(database: "dev", schema: "public", name: name) }
        let table = try await reader.definition(of: .object(ref("sales"), .table), session: session)
        #expect(table.hasPrefix("CREATE TABLE public.sales (") && table.hasSuffix("SORTKEY ( dateid );\n"))
        #expect(try await reader.definition(of: .object(ref("v"), .view), session: session)
            == "CREATE OR REPLACE VIEW public.v AS\nSELECT sales.salesid FROM sales;\n")
        #expect(try await reader.definition(of: .object(ref("lbv"), .view), session: session)
            == "create view lbv as select * from public.sales with no schema binding;\n")
        #expect(try await reader.definition(of: .object(ref("lbv2"), .view), session: session)
            == "CREATE OR REPLACE VIEW public.lbv2 AS\nSELECT sales.salesid FROM public.sales\nWITH NO SCHEMA BINDING;\n")
        #expect(try await reader.definition(of: .object(ref("mv"), .materializedView), session: session)
            == "create materialized view mv\nAUTO REFRESH YES as select a from t;\n")
        // A materialized view the shared model calls a view: SVV_MV_INFO says what it is.
        #expect(try await reader.definition(of: .object(ref("mv"), .view), session: session)
            == "create materialized view mv\nAUTO REFRESH YES as select a from t;\n")
        let procedure = RelationalRoutine(database: "dev", schema: "public", name: "load_sales", kind: .procedure, arguments: "character varying")
        #expect(try await reader.definition(of: .routine(procedure), session: session).hasPrefix("CREATE OR REPLACE PROCEDURE public.load_sales("))
        let function = RelationalRoutine(database: "dev", schema: "public", name: "f_add", kind: .function, arguments: "integer, integer", result: "integer")
        #expect(try await reader.definition(of: .routine(function), session: session)
            == "CREATE OR REPLACE FUNCTION public.f_add(integer, integer)\nRETURNS integer\nIMMUTABLE\nAS $$\nSELECT $1 + $2\n$$ LANGUAGE sql;\n")
        await #expect(throws: RedshiftCatalogError.self) {
            try await reader.definition(of: .index(ref("sales"), "x"), session: session)
        }
    }

    @Test("The views that depend on a table, through each other and a materialized view, in the order they can be made again")
    func dependentViews() async throws {
        let edges: [[String: String]] = [
            ["schema_name": "public", "name": "v1", "owner": "awsuser", "ref_schema": "public", "ref_name": "sales"],
            ["schema_name": "public", "name": "v2", "owner": "ann", "ref_schema": "public", "ref_name": "v1"],
            ["schema_name": "public", "name": "v2", "owner": "ann", "ref_schema": "public", "ref_name": "sales"],
            ["schema_name": "public", "name": "mv", "owner": "awsuser", "ref_schema": "public", "ref_name": "mv_tbl__mv__0"],
            ["schema_name": "public", "name": "mv", "owner": "awsuser", "ref_schema": "public", "ref_name": "sales"],
            ["schema_name": "public", "name": "v3", "owner": "awsuser", "ref_schema": "public", "ref_name": "mv_tbl__mv__0"],
            ["schema_name": "public", "name": "other", "owner": "awsuser", "ref_schema": "public", "ref_name": "listing"],
        ]
        let session = ScriptedRelationalSession(kind: .redshift, dialect: RedshiftDialect(), defaultDatabase: "dev", databases: []) { sql, _, _ in
            if sql.hasPrefix("SELECT DISTINCT dn.nspname") {
                return Canned.show(["schema_name", "name", "owner", "ref_schema", "ref_name"], edges)
            }
            if sql.hasPrefix("SELECT n.nspname AS schema_name, c.relname AS name, pg_get_viewdef") {
                return Canned.show(["schema_name", "name", "definition"], [
                    ["schema_name": "public", "name": "v1", "definition": "SELECT sales.salesid FROM sales;"],
                    ["schema_name": "public", "name": "mv", "definition": "create materialized view mv as select salesid from sales;"],
                ])
            }
            return [.message(Canned.error("relation \"svv_mv_dependency\" does not exist", code: "42P01"))]
        }
        let ref = RelationalObjectRef(database: "dev", schema: "public", name: "sales")
        let dependents = try await RedshiftCatalogReader.dependentViews(of: ref, session: session)
        #expect(dependents.map(\.ref.name) == ["mv", "v1", "v2", "v3"])
        #expect(dependents.map(\.depth) == [1, 1, 2, 2])
        #expect(dependents.map(\.kind) == [.materializedView, .view, .view, .view])
        #expect(dependents.first { $0.ref.name == "v2" }?.owner == "ann")
        #expect(dependents[1].definition == "CREATE OR REPLACE VIEW public.v1 AS\nSELECT sales.salesid FROM sales;\n")
        #expect(dependents[0].definition == "create materialized view mv as select salesid from sales;\n" && dependents[2].definition.isEmpty)

        let dependencies = try await RedshiftCatalogReader.dependencies(of: .object(RelationalObjectRef(database: "dev", schema: "public", name: "v2"), .view),
                                                                        session: session)
        #expect(dependencies.uses == [.object(RelationalObjectRef(database: "dev", schema: "public", name: "v1"), .view),
                                      .object(ref, .table)])
        #expect(dependencies.usedBy.isEmpty && dependencies.note != nil)
    }
}
