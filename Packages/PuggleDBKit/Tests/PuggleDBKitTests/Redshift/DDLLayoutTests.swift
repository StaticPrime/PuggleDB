import Foundation
import Testing
@testable import PuggleDBKit

/// Amazon Redshift's table layouts and the in-place ALTER TABLE statements that change them: distribution styles and
/// keys, sort keys, encodings, and what Redshift refuses in place.
@Suite("Redshift DDL layout")
struct RedshiftDDLLayoutTests {
    let sales = RelationalObjectRef(database: "dev", schema: "public", name: "sales")
    let columns = [
        RelationalColumnInfo(name: "id", position: 1, type: RelationalColumnType(name: "bigint", category: .integer), isNullable: false),
        RelationalColumnInfo(name: "region", position: 2, type: RelationalColumnType(name: "character varying(20)", category: .text)),
        RelationalColumnInfo(name: "sold_at", position: 3, type: RelationalColumnType(name: "timestamp without time zone", category: .timestamp)),
        RelationalColumnInfo(name: "doc", position: 4, type: RelationalColumnType(name: "super", category: .other)),
    ]

    @Test("Distribution styles read as SVV_TABLE_INFO shows them")
    func distributions() {
        #expect(RedshiftDistribution(shown: "EVEN") == .even)
        #expect(RedshiftDistribution(shown: "all") == .all)
        #expect(RedshiftDistribution(shown: "KEY(customer_id)") == .key("customer_id"))
        #expect(RedshiftDistribution(shown: "KEY(\"Order ID\")") == .key("Order ID"))
        #expect(RedshiftDistribution(shown: "AUTO(ALL)") == .auto)
        #expect(RedshiftDistribution(shown: "AUTO(KEY(id))") == .auto)
        #expect(RedshiftDistribution(shown: "KEY", key: "id") == .key("id"))
        #expect(RedshiftDistribution(shown: "KEY") == nil)
        #expect(RedshiftDistribution(shown: "ROUND ROBIN") == nil)
        #expect(RedshiftDistribution.key("id").style == "KEY" && RedshiftDistribution.key("id").keyColumn == "id")
        #expect(RedshiftDistribution.even.keyColumn == nil)
    }

    @Test("Sort keys read from the Sort Key property")
    func sortKeys() {
        #expect(RedshiftTableLayout.sortKey(shown: "AUTO") == .auto)
        #expect(RedshiftTableLayout.sortKey(shown: "AUTO(SORTKEY(sold_at))") == .auto)
        #expect(RedshiftTableLayout.sortKey(shown: "NONE") == RedshiftSortKey.none)
        #expect(RedshiftTableLayout.sortKey(shown: "COMPOUND(sold_at, id)") == .compound(["sold_at", "id"]))
        #expect(RedshiftTableLayout.sortKey(shown: "INTERLEAVED(region,\"Day\")") == .interleaved(["region", "Day"]))
        #expect(RedshiftTableLayout.sortKey(shown: "sold_at, id") == .compound(["sold_at", "id"]))
        #expect(RedshiftTableLayout.sortKey(shown: "") == nil)
        #expect(RedshiftSortKey.compound(["a", "b"]).removing("a") == .compound(["b"]))
        #expect(RedshiftSortKey.interleaved(["a"]).removing("a") == .auto)
        #expect(RedshiftSortKey.compound(["a", "b"]).renaming("b", to: "c") == .compound(["a", "c"]))
    }

    @Test("Encodings fit the types AWS lists for them, and new columns get Redshift's own")
    func encodings() {
        #expect(RedshiftEncoding("ZSTD") == .zstd && RedshiftEncoding.zstd.keyword == "ZSTD" && RedshiftEncoding.all.count == 13)
        #expect(RedshiftEncoding.az64.fits("integer") && RedshiftEncoding.az64.fits("timestamp without time zone"))
        #expect(!RedshiftEncoding.az64.fits("character varying(20)") && !RedshiftEncoding.az64.fits("boolean"))
        #expect(RedshiftEncoding.text255.fits("varchar(10)") && !RedshiftEncoding.text255.fits("char(10)"))
        #expect(RedshiftEncoding.mostly32.fits("bigint") && !RedshiftEncoding.mostly32.fits("integer"))
        #expect(RedshiftEncoding.raw.fits("geometry") && !RedshiftEncoding.zstd.fits("geometry") && RedshiftEncoding.zstd.fits("super"))
        #expect(RedshiftEncoding("someday").fits("integer") && !RedshiftEncoding("someday").isKnown)
        #expect(RedshiftEncoding.choices(for: "character varying(256)") == [.raw, .bytedict, .lzo, .runlength, .text255, .text32k, .zstd])
        #expect(RedshiftEncoding.choices(for: "boolean") == [.raw, .runlength, .zstd])
        #expect(RedshiftEncoding.initial(for: "integer") == .az64 && RedshiftEncoding.initial(for: "varchar(10)") == .lzo)
        #expect(RedshiftEncoding.initial(for: "double precision") == .raw && RedshiftEncoding.initial(for: "integer", isSortKey: true) == .raw)
        #expect(!RedshiftEncoding.bytedict.allowsWidening && RedshiftEncoding.lzo.allowsWidening)
    }

    @Test("Types read with Redshift's defaults: VARCHAR's 256 bytes, MAX, DECIMAL's (18,0)")
    func types() {
        #expect(RedshiftDDLType("character varying").length == 256 && RedshiftDDLType("text").length == 256)
        #expect(RedshiftDDLType("VARCHAR(MAX)").length == 65535 && RedshiftDDLType("char").length == 1)
        #expect(RedshiftDDLType("numeric") == RedshiftDDLType("decimal(18,0)") && RedshiftDDLType("numeric(10,2)").scale == 2)
        #expect(RedshiftDDLType("int4") == RedshiftDDLType("integer") && RedshiftDDLType("float") == RedshiftDDLType("double precision"))
        #expect(RedshiftDDLType("varchar(300)").widens(RedshiftDDLType("character varying(256)")))
        #expect(!RedshiftDDLType("varchar(100)").widens(RedshiftDDLType("varchar(256)")) && !RedshiftDDLType("bigint").widens(RedshiftDDLType("integer")))
        #expect(!RedshiftDDLType("super").canBeKey && RedshiftDDLType("timestamptz").canBeKey && RedshiftDDLType("bigint").canBeIdentity)
        #expect(!RedshiftDDLType("smallint").canBeIdentity)
    }

    @Test("Distribution, sort key and encoding statements, one change each, as rs-health applies them")
    func layoutStatements() {
        let alter = RedshiftTableAlter(sales)
        #expect(alter.distribution(.all) == "ALTER TABLE public.sales ALTER DISTSTYLE ALL")
        #expect(alter.distribution(.auto) == "ALTER TABLE public.sales ALTER DISTSTYLE AUTO")
        #expect(alter.distribution(.key("Region")) == "ALTER TABLE public.sales ALTER DISTSTYLE KEY DISTKEY \"Region\"")
        #expect(alter.distributionKey("id") == "ALTER TABLE public.sales ALTER DISTKEY id")
        #expect(alter.sortKey(.compound(["sold_at", "id"])) == "ALTER TABLE public.sales ALTER COMPOUND SORTKEY (sold_at, id)")
        #expect(alter.sortKey(.auto) == "ALTER TABLE public.sales ALTER SORTKEY AUTO")
        #expect(alter.sortKey(.none) == "ALTER TABLE public.sales ALTER SORTKEY NONE")
        #expect(alter.sortKey(.interleaved(["region"])) == nil && alter.sortKey(.compound([])) == nil)
        #expect(alter.sortKeyAndDistribution(.compound(["sold_at"]), .key("id"))
            == "ALTER TABLE public.sales ALTER COMPOUND SORTKEY (sold_at), ALTER DISTKEY id")
        #expect(alter.sortKeyAndDistribution(.compound(["sold_at"]), .all) == "ALTER TABLE public.sales ALTER COMPOUND SORTKEY (sold_at), ALTER DISTSTYLE ALL")
        #expect(alter.sortKeyAndDistribution(.compound(["sold_at"]), .even) == nil && alter.sortKeyAndDistribution(.auto, .all) == nil)
        #expect(alter.encodings([("region", .zstd), ("id", .az64), ("region", .bytedict)])
            == "ALTER TABLE public.sales ALTER COLUMN region ENCODE BYTEDICT, ALTER COLUMN id ENCODE AZ64")
        #expect(alter.encoding("sold_at", .raw) == "ALTER TABLE public.sales ALTER COLUMN sold_at ENCODE RAW")
        #expect(alter.encodings([]) == nil)
        #expect(alter.encodeAutomatically() == "ALTER TABLE public.sales ALTER ENCODE AUTO")

        let view = RedshiftTableAlter(RelationalObjectRef(database: "dev", schema: "reports", name: "Daily Sales"), kind: .materializedView)
        #expect(view.distribution(.even) == "ALTER MATERIALIZED VIEW reports.\"Daily Sales\" ALTER DISTSTYLE EVEN")
        #expect(view.sortKey(.none) == "ALTER MATERIALIZED VIEW reports.\"Daily Sales\" ALTER SORTKEY NONE")
        #expect(view.sortKeyAndDistribution(.compound(["day"]), .key("day")) == nil && view.encodings([("day", .raw)]) == nil)
        #expect(view.autoRefresh(true) == "ALTER MATERIALIZED VIEW reports.\"Daily Sales\" AUTO REFRESH YES")
        #expect(view.autoRefresh(true, interval: 30) == "ALTER MATERIALIZED VIEW reports.\"Daily Sales\" AUTO REFRESH YES INTERVAL 60")
        #expect(view.autoRefresh(true, interval: 600) == "ALTER MATERIALIZED VIEW reports.\"Daily Sales\" AUTO REFRESH YES INTERVAL 600")
        #expect(view.autoRefresh(false) == "ALTER MATERIALIZED VIEW reports.\"Daily Sales\" AUTO REFRESH NO")
    }

    @Test("Columns, keys, names and owners, each change its own statement, with typed names folded")
    func otherStatements() {
        let alter = RedshiftTableAlter(sales, dialect: RedshiftDialect())
        #expect(alter.addColumn(RelationalColumnDraft(name: "Note", type: "varchar(100)", isNullable: false, defaultExpression: "'none'"), encoding: .zstd)
            == "ALTER TABLE public.sales ADD COLUMN note varchar(100) DEFAULT 'none' ENCODE ZSTD NOT NULL")
        #expect(alter.addColumn(RelationalColumnDraft(name: "code", type: "char(2)", collation: "ci"))
            == "ALTER TABLE public.sales ADD COLUMN code char(2) COLLATE CASE_INSENSITIVE")
        #expect(alter.addColumn(RelationalColumnDraft(name: "n", type: "bigint", identity: .init(seed: "1", increment: "1", isAlways: true)))
            == "ALTER TABLE public.sales ADD COLUMN n bigint")
        #expect(alter.dropColumn("note") == "ALTER TABLE public.sales DROP COLUMN note")
        #expect(alter.dropColumn("note", cascade: true) == "ALTER TABLE public.sales DROP COLUMN note CASCADE")
        #expect(alter.renameColumn("note", to: "Comment") == "ALTER TABLE public.sales RENAME COLUMN note TO comment")
        #expect(alter.widen("region", to: "varchar(40)") == "ALTER TABLE public.sales ALTER COLUMN region TYPE varchar(40)")
        #expect(alter.addConstraint(RelationalConstraintDraft(name: "sales_pk", kind: .primaryKey, columns: ["id"]))
            == "ALTER TABLE public.sales ADD CONSTRAINT sales_pk PRIMARY KEY (id)")
        let customers = RelationalObjectRef(database: "dev", schema: "public", name: "customers")
        #expect(alter.addConstraint(RelationalConstraintDraft(kind: .foreignKey, columns: ["customer_id"],
                                                              foreignKey: RelationalForeignKeyTarget(table: customers, columns: ["id"]), onDelete: .cascade))
            == "ALTER TABLE public.sales ADD FOREIGN KEY (customer_id) REFERENCES public.customers (id)")
        #expect(alter.addConstraint(RelationalConstraintDraft(kind: .check, columns: ["id"], expression: "id > 0")) == nil)
        #expect(alter.dropConstraint("sales_pk", cascade: true) == "ALTER TABLE public.sales DROP CONSTRAINT sales_pk CASCADE")
        #expect(alter.rename(to: "Sales 2024") == "ALTER TABLE public.sales RENAME TO \"sales 2024\"")
        #expect(alter.owner("Jane") == "ALTER TABLE public.sales OWNER TO \"Jane\"")

        let sensitive = RedshiftTableAlter(sales, names: RedshiftDDLNames(isCaseSensitive: true))
        #expect(sensitive.renameColumn("note", to: "Comment") == "ALTER TABLE public.sales RENAME COLUMN note TO \"Comment\"")
        #expect(RedshiftDDLNames().newName("  ÜnAl ") == "Ünal" && RedshiftDDLNames().same("Sales", "sales"))
        #expect(!RedshiftDDLNames(isCaseSensitive: true).same("Sales", "sales"))
    }

    @Test("A layout's changes in place, in an order Redshift takes, or none when only a rebuild makes them")
    func layoutChanges() {
        let alter = RedshiftTableAlter(sales)
        let old = RedshiftTableLayout(distribution: .even, sortKey: .compound(["sold_at"]), encodings: ["region": .lzo], encodesAutomatically: false)
        var new = old
        new.distribution = .key("id")
        new.sortKey = .compound(["id"])
        #expect(alter.layoutChanges(from: old, to: new) == ["ALTER TABLE public.sales ALTER COMPOUND SORTKEY (id), ALTER DISTKEY id"])
        new.sortKey = .auto
        #expect(alter.layoutChanges(from: old, to: new) == ["ALTER TABLE public.sales ALTER SORTKEY AUTO",
                                                            "ALTER TABLE public.sales ALTER DISTSTYLE KEY DISTKEY id"])
        var keyed = old
        keyed.distribution = .key("region")
        #expect(alter.layoutChanges(from: keyed, to: RedshiftTableLayout(distribution: .key("id"), sortKey: .compound(["sold_at"]),
                                                                         encodings: ["region": .lzo], encodesAutomatically: false))
            == ["ALTER TABLE public.sales ALTER DISTKEY id"])
        var encoded = old
        encoded.encodings = ["region": .zstd, "id": .az64]
        #expect(alter.layoutChanges(from: old, to: encoded) == ["ALTER TABLE public.sales ALTER COLUMN id ENCODE AZ64, ALTER COLUMN region ENCODE ZSTD"])
        var automatic = old
        automatic.encodesAutomatically = true
        #expect(alter.layoutChanges(from: old, to: automatic) == ["ALTER TABLE public.sales ALTER ENCODE AUTO"])
        #expect(alter.layoutChanges(from: old, to: old) == [])

        let interleaved = RedshiftTableLayout(distribution: .even, sortKey: .interleaved(["region", "sold_at"]))
        var toAll = interleaved
        toAll.distribution = .all
        #expect(alter.layoutChanges(from: interleaved, to: toAll) == nil)
        toAll.sortKey = .compound(["region"])
        #expect(alter.layoutChanges(from: interleaved, to: toAll) == ["ALTER TABLE public.sales ALTER COMPOUND SORTKEY (region)",
                                                                       "ALTER TABLE public.sales ALTER DISTSTYLE ALL"])
        #expect(alter.layoutChanges(from: old, to: RedshiftTableLayout(distribution: .even, sortKey: .interleaved(["region"]), encodings: ["region": .lzo],
                                                                       encodesAutomatically: false)) == nil)
        var reencoded = interleaved
        reencoded.encodings = ["region": .zstd]
        reencoded.encodesAutomatically = false
        #expect(alter.layoutChanges(from: interleaved, to: reencoded) == nil)
    }

    @Test("What Redshift refuses in place, in plain sentences")
    func problems() {
        let layout = RedshiftTableLayout(distribution: .even, sortKey: .compound(["sold_at"]), encodings: ["region": .lzo])
        #expect(layout.problem(distributingBy: .key("id"), columns: columns) == nil)
        #expect(layout.problem(distributingBy: .key("doc"), columns: columns) == "“doc” is super, which can’t be a distribution key.")
        #expect(layout.problem(distributingBy: .key("missing"), columns: columns) == "The table has no column “missing”.")
        #expect(layout.problem(distributingBy: .all, columns: columns, isTemporary: true) == "A temporary table can’t change to ALL distribution.")
        let interleaved = RedshiftTableLayout(sortKey: .interleaved(["region"]))
        #expect(interleaved.problem(distributingBy: .even, columns: columns)?.hasPrefix("A table with an interleaved sort key") == true)
        #expect(layout.problem(sortingBy: .compound(["region", "id"]), columns: columns) == nil)
        #expect(layout.problem(sortingBy: .interleaved(["region"]), columns: columns) == "Only a new table can have an interleaved sort key: the table is rebuilt with it.")
        #expect(layout.problem(sortingBy: .compound(["id", "id"]), columns: columns) == "A sort key names each column once.")
        #expect(layout.problem(sortingBy: .compound(["doc"]), columns: columns) == "“doc” is super, which can’t be a sort key.")
        #expect(layout.problem(sortingBy: .auto, columns: columns, isTemporary: true) == "A temporary table’s sort key can’t change.")
        #expect(layout.problem(encoding: "region", as: .zstd, columns: columns) == nil)
        #expect(layout.problem(encoding: "region", as: .lzo, columns: columns) == "“region” is already LZO.")
        #expect(layout.problem(encoding: "id", as: .text255, columns: columns) == "A bigint column can’t be TEXT255.")
        #expect(interleaved.problem(encoding: "region", as: .zstd, columns: columns) == "A table with an interleaved sort key can’t change its columns’ encodings in place.")
    }

    @Test("Statements Redshift runs only on their own, and those that commit on their own")
    func transactions() {
        let alone = [
            "ALTER TABLE public.sales ALTER COLUMN region TYPE varchar(40)",
            "alter table \"Sales\" alter region type varchar(40);",
            "/* widen */ ALTER TABLE sales ALTER COLUMN \"Region Name\" TYPE varchar(40)",
            "ALTER TABLE sales APPEND FROM staging",
            "CREATE DATABASE shop",
            "DROP DATABASE shop",
            "ALTER DATABASE shop ISOLATION LEVEL SNAPSHOT",
            "CREATE EXTERNAL TABLE spectrum.sales (id int) STORED AS PARQUET LOCATION 's3://bucket/sales/'",
            "CREATE OR REPLACE LIBRARY f LANGUAGE plpythonu FROM 's3://bucket/f.zip'",
            "VACUUM FULL sales",
            "COPY sales FROM 's3://bucket/sales/' IAM_ROLE default JOB CREATE sales_job AUTO ON",
            "GRANT USAGE ON EXTERNAL SCHEMA spectrum TO bob",
            "-- a note\nREVOKE SELECT ON EXTERNAL TABLE spectrum.sales FROM bob",
        ]
        for sql in alone { #expect(RedshiftDDLTransactions.runsAlone(sql), "\(sql)") }
        let together = [
            "ALTER TABLE sales ALTER COLUMN region ENCODE zstd",
            "ALTER TABLE sales ALTER DISTKEY id",
            "ALTER TABLE \"type\" ADD COLUMN type varchar(10)",
            "ALTER TABLE sales RENAME COLUMN type TO kind",
            "CREATE TABLE sales (id int)",
            "DROP TABLE sales",
            "ALTER DATABASE shop RENAME TO store",
            "COMMENT ON TABLE sales IS 'ALTER TABLE x ALTER COLUMN y TYPE varchar(9)'",
            "TRUNCATE sales",
            "GRANT SELECT ON sales TO bob",
            "CREATE PROCEDURE p() AS $$ BEGIN VACUUM; END $$ LANGUAGE plpgsql",
        ]
        for sql in together { #expect(!RedshiftDDLTransactions.runsAlone(sql), "\(sql)") }
        #expect(RedshiftDDLTransactions.commitsOnItsOwn("truncate table sales") && RedshiftDDLTransactions.commitsOnItsOwn("VACUUM"))
        #expect(RedshiftDDLTransactions.commitsOnItsOwn("ALTER TABLE public.sales APPEND FROM public.staging FILLTARGET"))
        #expect(!RedshiftDDLTransactions.commitsOnItsOwn("DELETE FROM sales"))
        #expect(RedshiftDDLTransactions.runsAlone(.externalTable) && !RedshiftDDLTransactions.runsAlone(.table))
        #expect(RedshiftDDLTransactions.mustRunOneAtATime(["ALTER TABLE sales ALTER COLUMN region TYPE varchar(40)", "COMMENT ON TABLE sales IS 'x'"]))
        #expect(RedshiftDDLTransactions.mustRunOneAtATime(["DELETE FROM a", "TRUNCATE b"]))
        #expect(!RedshiftDDLTransactions.mustRunOneAtATime(["TRUNCATE b"]))
        #expect(!RedshiftDDLTransactions.mustRunOneAtATime(["ALTER TABLE sales ADD COLUMN x int", "COMMENT ON COLUMN sales.x IS 'x'"]))
    }

    @Test("Only what the docs restrict runs alone: COPY JOB's CREATE and DROP, DROP LIBRARY, ALTER USER's federation, external tables' own ALTER TABLE clauses")
    func transactionsByTheDocs() {
        let alone = [
            "COPY JOB DROP sales_job",
            "copy public.sales from 's3://bucket/sales/' iam_role 'arn:aws:iam::123456789012:role/Load' job create sales_job",
            "DROP LIBRARY f_lib",
            "ALTER USER \"alice@example.com\" FEDERATION WITH GROUPS",
            "ALTER USER bob FEDERATION WITHOUT GROUPS",
            "alter user myco_aad:bob reset federation",
            "ALTER TABLE spectrum.sales SET LOCATION 's3://bucket/sales/2024/'",
            "ALTER TABLE spectrum.sales SET FILE FORMAT PARQUET",
            "ALTER TABLE spectrum.sales SET TABLE PROPERTIES ('numRows'='170000')",
            "ALTER TABLE spectrum.sales ADD IF NOT EXISTS PARTITION (saledate='2024-01-01') LOCATION 's3://bucket/sales/2024-01-01/'",
            "ALTER TABLE \"Spectrum\".sales ADD PARTITION (saledate='2024-01-01') LOCATION 's3://bucket/x/'",
            "ALTER TABLE spectrum.sales DROP PARTITION (saledate='2024-01-01')",
            "ALTER TABLE spectrum.sales PARTITION (saledate='2024-01-01') SET LOCATION 's3://bucket/y/'",
            "CREATE TABLESPACE fast", "DROP TABLESPACE fast", "REBUILDCAT", "INDEXCAT", "REINDEX DATABASE dev", "CLUSTER",
        ]
        for sql in alone { #expect(RedshiftDDLTransactions.runsAlone(sql), "\(sql)") }
        let together = [
            "COPY JOB RUN sales_job", "COPY JOB ALTER sales_job AUTO OFF", "COPY JOB LIST", "COPY JOB SHOW sales_job",
            "COPY sales FROM 's3://bucket/sales/' IAM_ROLE default", "ALTER USER bob RENAME TO robert", "ALTER USER federation CONNECTION LIMIT 5",
            "ALTER USER bob SET search_path TO 'sales'", "CREATE EXTERNAL SCHEMA spectrum FROM DATA CATALOG DATABASE 'spectrumdb' IAM_ROLE default",
            "DROP EXTERNAL SCHEMA spectrum", "ALTER TABLE sales ADD COLUMN location varchar(40)", "ALTER TABLE sales DROP COLUMN partition_key",
            "ALTER TABLE sales RENAME COLUMN location TO place", "REINDEX TABLE sales",
        ]
        for sql in together { #expect(!RedshiftDDLTransactions.runsAlone(sql), "\(sql)") }
        #expect(RedshiftDDLTransactions.commitsOnItsOwn("drop library f_lib") && !RedshiftDDLTransactions.commitsOnItsOwn("DROP TABLE f_lib"))
        #expect(RedshiftDDLTransactions.mustRunOneAtATime(["DELETE FROM sales", "COPY JOB DROP sales_job"]))
        #expect(!RedshiftDDLTransactions.mustRunOneAtATime(["DELETE FROM sales", "COPY JOB RUN sales_job"]))
    }

    @Test("A review that runs its statements one at a time says why, in Redshift's words")
    func oneAtATimeNotes() {
        let note = RedshiftDDLTransactions.oneAtATimeNote(for:)
        #expect(note(["TRUNCATE sales.orders", "truncate table sales.lines"])
            == "Redshift commits each TRUNCATE as it runs, so each statement runs on its own: if one fails, the ones before it stay emptied.")
        #expect(note(["TRUNCATE sales.orders", "DELETE FROM sales.lines"])
            == "Redshift commits each TRUNCATE as it runs, so each statement runs on its own: if one fails, the ones before it stay done.")
        #expect(note(["ALTER TABLE sales.orders ALTER COLUMN note TYPE varchar(400)", "ALTER TABLE sales.orders ALTER COLUMN code TYPE varchar(20)"])
            == "Redshift makes a VARCHAR longer only outside a transaction, so each statement runs on its own: if one fails, the ones before it stay done.")
        #expect(note(["DROP DATABASE scratch", "DROP DATABASE scratch2", "VACUUM sales.orders", "TRUNCATE sales.lines"])
            == "Redshift commits each TRUNCATE as it runs and runs DROP DATABASE and VACUUM only outside a transaction, so each statement runs on its own: "
            + "if one fails, the ones before it stay done.")
        #expect(note(["COPY JOB DROP nightly", "ALTER TABLE spectrum.sales SET LOCATION 's3://bucket/sales/'", "ALTER TABLE a APPEND FROM b",
                      "GRANT USAGE ON EXTERNAL SCHEMA spectrum TO bob", "CREATE OR REPLACE LIBRARY f_lib LANGUAGE plpythonu FROM 's3://bucket/f.zip'"])
            == "Redshift runs COPY JOB DROP, an external table’s ALTER TABLE, ALTER TABLE … APPEND, GRANT on an external schema or table and CREATE LIBRARY "
            + "only outside a transaction, so each statement runs on its own: if one fails, the ones before it stay done.")
        #expect(note(["TRUNCATE sales.orders"]) == nil)
        #expect(note(["UPDATE sales.orders SET note = 'x' WHERE id = 1", "INSERT INTO sales.orders (id) VALUES (2)"]) == nil)
    }

    @Test("SHOW TABLE's CREATE TABLE read into columns, keys and layout")
    func definition() throws {
        let shown = """
            CREATE TABLE public.sales (
                id bigint NOT NULL ENCODE az64 distkey,
                "Region" character varying(20) DEFAULT 'it''s \\\\ fine'::character varying ENCODE lzo COLLATE case_insensitive,
                sold_at timestamp without time zone ENCODE raw,
                amount numeric(12,2) DEFAULT 0 ENCODE az64,
                customer_id integer ENCODE az64 REFERENCES public.customers(id),
                PRIMARY KEY (id),
                CONSTRAINT sales_region_key UNIQUE ("Region", sold_at)
            )
            BACKUP NO
            DISTSTYLE KEY
            SORTKEY ( sold_at, id );
            """
        let definition = try #require(RedshiftTableDefinition(shown))
        #expect(definition.schema == "public" && definition.name == "sales" && !definition.isTemporary)
        #expect(definition.columns.map(\.name) == ["id", "Region", "sold_at", "amount", "customer_id"])
        #expect(definition.columns[0].type == "bigint" && !definition.columns[0].isNullable && definition.columns[0].isDistributionKey)
        #expect(definition.columns[1].type == "character varying(20)")
        #expect(definition.columns[1].defaultExpression == "'it''s \\\\ fine'::character varying" && definition.columns[1].collation == "case_insensitive")
        #expect(definition.columns[3].defaultExpression == "0" && definition.columns[3].type == "numeric(12,2)")
        #expect(definition.constraints.map(\.kind) == [.foreignKey, .primaryKey, .unique])
        #expect(definition.constraints[0].foreignKey == RelationalForeignKeyTarget(table: RelationalObjectRef(database: "", schema: "public", name: "customers"),
                                                                                 columns: ["id"]))
        #expect(definition.constraints[2].name == "sales_region_key" && definition.constraints[2].columns == ["Region", "sold_at"])
        let layout = definition.layout
        #expect(layout.distribution == .key("id") && layout.sortKey == .compound(["sold_at", "id"]) && !layout.isBackedUp)
        #expect(layout.encoding(of: "region") == nil && layout.encoding(of: "Region") == .lzo && layout.encoding(of: "sold_at") == .raw)
        #expect(!layout.encodesAutomatically)

        let identities = try #require(RedshiftTableDefinition("""
            create temp table t (
              a integer identity(1, 1),
              b bigint generated by default as identity(100, -5) encode az64,
              c bigint default "identity"(331946, 2, '7,3'::text),
              d character(1) NOT NULL
            ) interleaved sortkey (a, c) encode auto
            """))
        #expect(identities.isTemporary && identities.name == "t" && identities.schema.isEmpty)
        #expect(identities.columns[0].identity == RelationalColumnDraft.Identity(seed: "1", increment: "1", isAlways: true))
        #expect(identities.columns[1].identity == RelationalColumnDraft.Identity(seed: "100", increment: "-5", isAlways: false))
        #expect(identities.columns[2].identity == RelationalColumnDraft.Identity(seed: "7", increment: "3", isAlways: true))
        #expect(identities.columns[2].defaultExpression == nil && identities.columns[2].draft.defaultExpression == nil)
        #expect(identities.layout.sortKey == .interleaved(["a", "c"]) && identities.layout.encodesAutomatically)
        #expect(identities.layout.distribution == .auto)

        #expect(RedshiftTableDefinition.identity(inDefault: "\"default_identity\"(108198, 0, '1,1'::text)")
            == RelationalColumnDraft.Identity(seed: "1", increment: "1", isAlways: false))
        #expect(RedshiftTableDefinition.identity(inDefault: "getdate()") == nil)
        #expect(RedshiftTableDefinition("CREATE VIEW v AS SELECT 1") == nil)
        #expect(RedshiftTableDefinition("CREATE TABLE t (LIKE s)") == nil)
        let inline = try #require(RedshiftTableDefinition("CREATE TABLE IF NOT EXISTS s.t (k int sortkey, v varchar(10) primary key) DISTSTYLE EVEN"))
        #expect(inline.layout.sortKey == .compound(["k"]) && inline.layout.distribution == .even && inline.layout.encodesAutomatically)
        #expect(inline.constraints == [RelationalConstraintDraft(kind: .primaryKey, columns: ["v"])] && !inline.columns[1].isNullable)
    }

    @Test("A table's layout from its details: the definition, with the properties over it")
    func layoutFromDetails() {
        let object = RelationalObject(ref: sales, kind: .table)
        #expect(RedshiftTableLayout(details: RelationalTableDetails(object: object, columns: columns)) == nil)
        let fromProperties = RedshiftTableLayout(details: RelationalTableDetails(object: object, columns: columns, properties: [
            RedshiftTableLayout.Property.distribution: "AUTO(KEY(id))", RedshiftTableLayout.Property.sortKey: "COMPOUND(sold_at)",
            RedshiftTableLayout.Property.encoding: "Y, AUTO(ENCODE)", RedshiftTableLayout.Property.backup: "NO",
        ]))
        #expect(fromProperties == RedshiftTableLayout(distribution: .auto, sortKey: .compound(["sold_at"]), encodesAutomatically: true, isBackedUp: false))
        let both = RedshiftTableLayout(details: RelationalTableDetails(object: object, columns: columns, properties: [
            RedshiftTableLayout.Property.distribution: "AUTO(EVEN)", RedshiftTableLayout.Property.sortKey: "COMPOUND(id)",
            RedshiftTableLayout.Property.encoding: "N",
        ], definition: "CREATE TABLE public.sales (id bigint ENCODE az64, region varchar(20) ENCODE zstd) DISTSTYLE EVEN SORTKEY (id, region)"))
        #expect(both?.distribution == .auto && both?.sortKey == .compound(["id", "region"]) && both?.encodesAutomatically == false)
        #expect(both?.encodings == ["id": .az64, "region": .zstd])
        let listed = RedshiftTableLayout(details: RelationalTableDetails(object: object, columns: columns, properties: [
            RedshiftTableLayout.Property.encoding: "By column", RedshiftTableLayout.Property.columnEncodings: #"id az64, "Sold, At" raw, region ZSTD"#,
        ]))
        #expect(listed?.encodings == ["id": .az64, "Sold, At": .raw, "region": .zstd] && listed?.encodesAutomatically == false)
        let overDefinition = RedshiftTableLayout(details: RelationalTableDetails(object: object, columns: columns, properties: [
            RedshiftTableLayout.Property.columnEncodings: "id raw, amount az64",
        ], definition: "CREATE TABLE public.sales (id bigint ENCODE az64, region varchar(20) ENCODE zstd)"))
        #expect(overDefinition?.encodings == ["id": .az64, "region": .zstd, "amount": .az64])
    }
}
