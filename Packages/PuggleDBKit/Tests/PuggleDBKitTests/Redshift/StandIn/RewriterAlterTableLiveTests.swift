import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// ALTER TABLE at the run's fronts, over its PostgreSQL server: the layout forms and ALTER COLUMN … ENCODE as PG_TABLE_DEF
/// and SHOW TABLES show them, RENAME, OWNER TO, DROP CONSTRAINT and ADD table_constraint, RENAME TO a # name, ADD COLUMN,
/// ALTER COLUMN … TYPE behind its checks, and DROP COLUMN behind Redshift's checks. Each test makes tables of its own in
/// dev's public schema under one prefix, and drops every one of them on the server afterwards, whatever happened. The
/// tests run one at a time, so a run of every live suite at once has fewer of their sessions to start.
@Suite("Live: Redshift stand-in ALTER TABLE", .enabled(if: RedshiftLive.isAvailable), .serialized, .timeLimit(.minutes(3)))
struct RedshiftStandInRewriterAlterTableLiveTests {
    typealias Front = RedshiftStandInFrontLiveTests
    typealias Rewriter = RedshiftStandInRewriterLiveTests
    typealias Client = RedshiftStandInTestClient

    /// Runs `body` with a prefix for the test's own tables; every table and view in dev's public schema whose name starts
    /// with it is dropped on the server afterwards. The body closes its clients first.
    static func withAlterTables(_ body: (String) async throws -> Void) async throws {
        let prefix = "alter_live_" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(10) + "_"
        do {
            try await body(prefix)
        } catch {
            await dropAlterTables(prefix)
            throw error
        }
        await dropAlterTables(prefix)
    }

    static func dropAlterTables(_ prefix: String) async {
        try? await Front.onServer("""
            DO $d$DECLARE r record; BEGIN
            FOR r IN SELECT c.oid::regclass AS name FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                      WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p') AND starts_with(c.relname, '\(prefix)') LOOP
                EXECUTE format('DROP TABLE IF EXISTS %s CASCADE', r.name);
            END LOOP;
            FOR r IN SELECT c.oid::regclass AS name FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                      WHERE n.nspname = 'public' AND c.relkind = 'v' AND starts_with(c.relname, '\(prefix)') LOOP
                EXECUTE format('DROP VIEW IF EXISTS %s CASCADE', r.name);
            END LOOP;
            END $d$
            """)
    }

    /// A table's columns as PG_TABLE_DEF gives them to its owner, in order: name, distkey and sortkey.
    static func tableDef(_ client: Client, _ table: String) async throws -> [[String?]] {
        try await Front.rows(client, "SELECT \"column\", distkey, sortkey FROM pg_table_def WHERE tablename = '\(table)' ORDER BY \"column\"")
    }

    /// A table's distribution style as SHOW TABLES gives it to the table's owner: EVEN, ALL, KEY (column) or AUTO (ALL).
    static func distStyle(_ client: Client, _ table: String) async throws -> String? {
        let row = try await Front.row(client, "SHOW TABLES FROM SCHEMA dev.public LIKE '\(table)'")
        return row.count > 9 ? row[9] : nil
    }

    /// Whether a text ran as one statement tagged ALTER TABLE, with no rows and no error.
    static func altered(_ messages: [RedshiftStandInWireMessage]) -> Bool {
        messages.map(\.kind) == ["C", "Z"] && messages.first?.tag == "ALTER TABLE"
    }

    @Test("ALTER DISTKEY, DISTSTYLE, SORTKEY and ENCODE AUTO change the table's layout as PG_TABLE_DEF and SHOW TABLES show it, tagged ALTER TABLE with no rows, by simple query and through the extended protocol, alone and in the page's combinations; a ROLLBACK undoes them; a column that isn't there, another user's table and a view are refused")
    func alterTableLayout() async throws {
        try await Self.withAlterTables { prefix in
            let table = prefix + "layout"
            let (owner, _) = try await Front.signedIn()
            let (limited, _) = try await Front.signedIn(user: "puggle_limited")
            defer { for client in [owner, limited] { client.close() } }
            let made = try await owner.query("CREATE TABLE \(table) (a integer, b integer, c varchar(10)); INSERT INTO \(table) VALUES (1, 2, 'x')")
            #expect(Rewriter.error(made) == nil)

            let key = try await owner.query("ALTER TABLE \(table) ALTER DISTSTYLE KEY DISTKEY b")
            #expect(Self.altered(key), "\(key.map(\.kind)) \(Rewriter.error(key)?.message ?? "")")
            #expect(try await Self.distStyle(owner, table) == "KEY (b)")
            #expect(try await Self.tableDef(owner, table) == [["a", "f", "0"], ["b", "t", "0"], ["c", "f", "0"]])
            #expect(Self.altered(try await owner.query("alter table \(table) alter distkey a")))
            #expect(try await Self.distStyle(owner, table) == "KEY (a)")

            #expect(Self.altered(try await owner.query("ALTER TABLE \(table) ALTER SORTKEY (c, a)")))
            #expect(try await Self.tableDef(owner, table) == [["a", "t", "2"], ["b", "f", "0"], ["c", "f", "1"]])
            #expect(Self.altered(try await owner.query("ALTER TABLE \(table) ALTER SORTKEY NONE")))
            #expect(try await Self.tableDef(owner, table) == [["a", "t", "0"], ["b", "f", "0"], ["c", "f", "0"]])

            // The page's combinations, in either order.
            #expect(Self.altered(try await owner.query("ALTER TABLE \(table) ALTER SORTKEY (b), ALTER DISTSTYLE ALL")))
            #expect(try await Self.distStyle(owner, table) == "ALL")
            #expect(try await Self.tableDef(owner, table) == [["a", "f", "0"], ["b", "f", "1"], ["c", "f", "0"]])
            #expect(Self.altered(try await owner.query("ALTER TABLE \(table) ALTER DISTKEY c, ALTER COMPOUND SORTKEY (a)")))
            #expect(try await Self.distStyle(owner, table) == "KEY (c)")
            #expect(try await Self.tableDef(owner, table) == [["a", "f", "1"], ["b", "f", "0"], ["c", "t", "0"]])

            #expect(Self.altered(try await owner.query("ALTER TABLE \(table) ALTER DISTSTYLE EVEN")))
            #expect(try await Self.distStyle(owner, table) == "EVEN")
            #expect(Self.altered(try await owner.query("ALTER TABLE \(table) ALTER DISTSTYLE AUTO")))
            #expect(try await Self.distStyle(owner, table) == "AUTO (ALL)")
            #expect(Self.altered(try await owner.query("ALTER TABLE \(table) ALTER SORTKEY AUTO")))
            #expect(Self.altered(try await owner.query("ALTER TABLE \(table) ALTER ENCODE AUTO")))

            // Through the extended protocol: the tag alone, Describe saying there are no rows.
            let extended = try await RedshiftStandInFrontRewriteLiveTests.extended(owner, "ALTER TABLE \(table) ALTER DISTKEY b")
            #expect(extended.map(\.kind) == ["1", "2", "n", "C", "Z"] && extended.compactMap(\.tag) == ["ALTER TABLE"], "\(extended.map(\.kind))")
            #expect(try await Self.distStyle(owner, table) == "KEY (b)")

            // In the transaction it runs in: a ROLLBACK undoes it.
            _ = try await owner.query("BEGIN")
            let inBlock = try await owner.query("ALTER TABLE \(table) ALTER DISTKEY a")
            #expect(Self.altered(inBlock) && Rewriter.status(inBlock) == "T")
            _ = try await owner.query("ROLLBACK")
            #expect(try await Self.distStyle(owner, table) == "KEY (b)")

            // A column that isn't there, another user's table, a view.
            let missing = try await owner.query("ALTER TABLE \(table) ALTER DISTKEY nosuch")
            #expect(Rewriter.error(missing)?.value("C") == "42703" && Rewriter.error(missing)?.message == "column \"nosuch\" does not exist")
            #expect(Rewriter.error(missing)?.value("W") == nil && Rewriter.status(missing) == "I")
            let others = try await limited.query("ALTER TABLE \(table) ALTER DISTKEY a")
            #expect(Rewriter.error(others)?.value("C") == "42501" && Rewriter.error(others)?.message == "must be owner of relation \(table)")
            #expect(Rewriter.error(try await owner.query("CREATE VIEW \(table)_v AS SELECT a FROM \(table)")) == nil)
            // The stand-in's function names the view as its search path shows it, schema and all.
            let view = try await owner.query("ALTER TABLE \(table)_v ALTER SORTKEY (a)")
            #expect(Rewriter.error(view)?.value("C") == "42809" && Rewriter.error(view)?.message.hasSuffix("\(table)_v\" is not a table") == true,
                    "\(Rewriter.error(view)?.message ?? "")")
            #expect(try await Self.distStyle(owner, table) == "KEY (b)")
        }
    }

    @Test("RENAME COLUMN, RENAME TO, OWNER TO and DROP CONSTRAINT go as written, the layout following a renamed column; RENAME TO a # name renames a temporary table and refuses a permanent one; a second action is a syntax error before anything runs")
    func alterTableAsWritten() async throws {
        try await Self.withAlterTables { prefix in
            let table = prefix + "named"
            let (owner, _) = try await Front.signedIn()
            let (admin, _) = try await Front.signedIn(user: "puggle_admin")
            defer { for client in [owner, admin] { client.close() } }
            #expect(Rewriter.error(try await owner.query("CREATE TABLE \(table) (a integer, b integer)")) == nil)
            #expect(Self.altered(try await owner.query("ALTER TABLE \(table) ALTER DISTKEY b")))

            #expect(Self.altered(try await owner.query("alter table \(table) rename column b to \"Bee\"")))
            #expect(try await Self.tableDef(owner, table) == [["a", "f", "0"], ["bee", "t", "0"]])
            #expect(Self.altered(try await owner.query("ALTER TABLE \(table) RENAME TO \(table)_2")))
            #expect(try await Rewriter.count(owner, "\(table)_2") == "0")
            #expect(Rewriter.error(try await owner.query("SELECT count(*) FROM \(table)"))?.value("C") == "42P01")

            // A permanent table can't take a # name.
            let permanent = try await owner.query("ALTER TABLE \(table)_2 RENAME TO #\(prefix)temp")
            #expect(Rewriter.error(permanent)?.value("C") == "0A000" && Rewriter.status(permanent) == "I")
            #expect(Rewriter.error(permanent)?.message == "a permanent table can't be renamed to a name that begins with '#'")
            #expect(try await Rewriter.count(owner, "\(table)_2") == "0")
            // A temporary one takes it, named with # or not.
            #expect(Rewriter.error(try await owner.query("CREATE TABLE #\(prefix)tmp (a integer); CREATE TEMP TABLE \(prefix)tmp3 (a integer)")) == nil)
            #expect(Self.altered(try await owner.query("ALTER TABLE #\(prefix)tmp RENAME TO #\(prefix)tmp2")))
            #expect(try await Rewriter.count(owner, "#\(prefix)tmp2") == "0")
            #expect(Self.altered(try await owner.query("ALTER TABLE \(prefix)tmp3 RENAME TO #\(prefix)tmp4")))
            #expect(try await Rewriter.count(owner, "#\(prefix)tmp4") == "0")

            // OWNER TO: a superuser gives the table away and back; its owner, not being the other user, may not.
            let given = try await owner.query("ALTER TABLE \(table)_2 OWNER TO puggle_limited")
            #expect(Rewriter.error(given)?.value("C") == "42501", "\(Rewriter.error(given)?.message ?? "")")
            #expect(Self.altered(try await admin.query("ALTER TABLE \(table)_2 OWNER TO puggle_limited")))
            #expect(try await Front.row(owner, "SELECT tableowner FROM pg_tables WHERE tablename = '\(table)_2'") == ["puggle_limited"])
            #expect(Self.altered(try await admin.query("ALTER TABLE \(table)_2 OWNER TO puggle")))

            // DROP CONSTRAINT, with RESTRICT or CASCADE.
            let keys = prefix + "keys"
            #expect(Rewriter.error(try await owner.query("CREATE TABLE \(keys) (id integer NOT NULL, code varchar(4), PRIMARY KEY (id), UNIQUE (code))")) == nil)
            let constraints = "SELECT count(*) FROM pg_constraint WHERE conrelid = '\(keys)'::regclass"
            #expect(try await Front.row(owner, constraints) == ["2"])
            #expect(Self.altered(try await owner.query("ALTER TABLE \(keys) DROP CONSTRAINT \(keys)_code_key RESTRICT")))
            #expect(Self.altered(try await owner.query("ALTER TABLE \(keys) DROP CONSTRAINT \(keys)_pkey CASCADE")))
            #expect(try await Front.row(owner, constraints) == ["0"])

            // A second action refuses the whole text before anything in it runs.
            let two = try await owner.query("ALTER TABLE \(table)_2 RENAME TO \(table)_3, OWNER TO puggle")
            #expect(Rewriter.error(two)?.value("C") == "42601" && Rewriter.error(two)?.message == "syntax error at or near \",\"" && Rewriter.status(two) == "I")
            #expect(try await Rewriter.count(owner, "\(table)_2") == "0")
        }
    }

    @Test("DROP COLUMN refuses the distribution key, a sort key's column, the last column and, without CASCADE, a column in one of the table's keys, in Redshift's words; a view that uses the column stops it until CASCADE; other columns drop, tagged ALTER TABLE, by simple query and through the extended protocol, and a ROLLBACK brings them back")
    func alterTableDropColumn() async throws {
        try await Self.withAlterTables { prefix in
            let table = prefix + "drops"
            let (owner, _) = try await Front.signedIn()
            defer { owner.close() }
            #expect(Rewriter.error(try await owner.query("CREATE TABLE \(table) (a integer, b integer, c integer, d integer)")) == nil)
            #expect(Self.altered(try await owner.query("ALTER TABLE \(table) ALTER SORTKEY (b), ALTER DISTKEY a")))

            let distKey = try await owner.query("ALTER TABLE \(table) DROP COLUMN a")
            #expect(Rewriter.error(distKey)?.value("C") == "0A000" && Rewriter.error(distKey)?.message == "cannot drop distkey column \"a\"")
            #expect(Rewriter.error(distKey)?.value("W") == nil && Rewriter.status(distKey) == "I")
            let sortKey = try await owner.query("ALTER TABLE \(table) DROP b")
            #expect(Rewriter.error(sortKey)?.value("C") == "0A000" && Rewriter.error(sortKey)?.message == "cannot drop sortkey column \"b\"")

            // A view that uses the column stops it, in the backend's words, until CASCADE drops the view too.
            #expect(Rewriter.error(try await owner.query("CREATE VIEW \(table)_v AS SELECT d FROM \(table)")) == nil)
            #expect(Rewriter.error(try await owner.query("ALTER TABLE \(table) DROP COLUMN d"))?.value("C") == "2BP01")
            let cascade = try await owner.query("ALTER TABLE \(table) DROP COLUMN d CASCADE")
            #expect(cascade.map(\.kind) == ["N", "C", "Z"] && cascade.first?.notice?.message == "drop cascades to view \(table)_v",
                    "\(cascade.map(\.kind))")
            #expect(cascade.compactMap(\.tag) == ["ALTER TABLE"])
            #expect(Rewriter.error(try await owner.query("SELECT * FROM \(table)_v"))?.value("C") == "42P01")

            // Other columns drop; one that isn't there is the backend's error; a ROLLBACK brings a column back.
            _ = try await owner.query("BEGIN")
            #expect(Self.altered(try await owner.query("ALTER TABLE \(table) DROP COLUMN c")))
            _ = try await owner.query("ROLLBACK")
            #expect(try await Self.tableDef(owner, table).map { $0.first ?? nil } == ["a", "b", "c"])
            let extended = try await RedshiftStandInFrontRewriteLiveTests.extended(owner, "ALTER TABLE \(table) DROP COLUMN c")
            #expect(extended.map(\.kind) == ["1", "2", "n", "C", "Z"] && extended.compactMap(\.tag) == ["ALTER TABLE"], "\(extended.map(\.kind))")
            #expect(try await Self.tableDef(owner, table) == [["a", "t", "0"], ["b", "f", "1"]])
            #expect(Rewriter.error(try await owner.query("ALTER TABLE \(table) DROP COLUMN nosuch"))?.value("C") == "42703")

            // Once the keys move away, the columns drop, but never the last one.
            #expect(Self.altered(try await owner.query("ALTER TABLE \(table) ALTER SORTKEY NONE")))
            #expect(Self.altered(try await owner.query("ALTER TABLE \(table) DROP COLUMN b")))
            #expect(Self.altered(try await owner.query("ALTER TABLE \(table) ALTER DISTSTYLE EVEN")))
            let last = try await owner.query("ALTER TABLE \(table) DROP COLUMN a")
            #expect(Rewriter.error(last)?.value("C") == "0A000" && Rewriter.error(last)?.message == "cannot drop the last column of table \"\(table)\"")

            // A column in a key of the table's, without CASCADE; with it, the key goes too.
            let keyed = prefix + "keyed"
            #expect(Rewriter.error(try await owner.query("CREATE TABLE \(keyed) (x integer NOT NULL, y integer NOT NULL, z integer, PRIMARY KEY (x, y))")) == nil)
            let restrict = try #require(Rewriter.error(try await owner.query("ALTER TABLE \(keyed) DROP COLUMN x")))
            #expect(restrict.value("C") == "2BP01" && restrict.message == "cannot drop column x of table \(keyed) because other objects depend on it")
            #expect(restrict.value("D") == "constraint \(keyed)_pkey on table \(keyed) depends on column x of table \(keyed)")
            #expect(restrict.value("H") == "Use DROP ... CASCADE to drop the dependent objects too.")
            #expect(Self.altered(try await owner.query("ALTER TABLE \(keyed) DROP COLUMN x CASCADE")))
            #expect(try await Front.row(owner, "SELECT count(*) FROM pg_constraint WHERE conrelid = '\(keyed)'::regclass") == ["0"])
        }
    }

    /// Whether the stand-in keeps a table's ENCODE AUTO on, read on the server.
    static func encodesAutomatically(_ table: String) async throws -> String? {
        let sql = "SELECT encode_auto FROM pg_standin.table_attributes WHERE reloid = 'public.\(table)'::regclass"
        return try await RedshiftStandInFrontRewriteLiveTests.rowsOnServer(sql).first?.first ?? nil
    }

    /// A table's columns as PG_TABLE_DEF gives them to its owner, in order: name, type and encoding (a CHAR(32), so its
    /// padding trimmed).
    static func columnTypes(_ client: Client, _ table: String) async throws -> [[String?]] {
        try await Front.rows(client, "SELECT \"column\", type, trim(encoding) FROM pg_table_def WHERE tablename = '\(table)' ORDER BY \"column\"")
    }

    @Test("ADD COLUMN adds one column as CREATE TABLE writes it, an ENCODE kept for it without turning the table's ENCODE AUTO off, COLLATE CI comparing without case; what the page rules out for a new column is refused in Redshift's words; ADD table_constraint adds informational primary and foreign keys")
    func alterTableAddColumn() async throws {
        try await Self.withAlterTables { prefix in
            let table = prefix + "adds"
            let (owner, _) = try await Front.signedIn()
            defer { owner.close() }
            #expect(Rewriter.error(try await owner.query("CREATE TABLE \(table) (a integer NOT NULL); INSERT INTO \(table) VALUES (1)")) == nil)

            // The page's example, then Redshift's types, an ENCODE and COLLATE CI.
            #expect(Self.altered(try await owner.query("alter table \(table) add column feedback_score int default NULL")))
            #expect(try await Front.rows(owner, "select feedback_score from \(table) limit 5") == [[nil]])
            #expect(Self.altered(try await owner.query("ALTER TABLE \(table) ADD COLUMN note varchar(max) ENCODE zstd")))
            #expect(Self.altered(try await owner.query("ALTER TABLE \(table) ADD label text COLLATE CI")))
            let columns = try await Self.columnTypes(owner, table)
            #expect(columns == [
                ["a", "integer", "az64"], ["feedback_score", "integer", "az64"], ["label", "character varying(256)", "lzo"],
                ["note", "character varying(65535)", "zstd"],
            ], "\(columns)")
            #expect(try await Self.encodesAutomatically(table) == "t")
            _ = try await owner.query("INSERT INTO \(table) (a, label) VALUES (2, 'Mixed')")
            #expect(try await Front.row(owner, "SELECT count(*) FROM \(table) WHERE label = 'MIXED'") == ["1"])

            // What the page rules out, when the statement runs; a second column, before anything runs.
            for (text, message) in [
                ("ADD COLUMN id int IDENTITY(1, 1)", "ALTER TABLE ADD COLUMN does not support columns with type IDENTITY"),
                ("ADD COLUMN k int DISTKEY", "ALTER TABLE ADD COLUMN does not support DISTKEY"),
                ("ADD COLUMN u int UNIQUE", "ALTER TABLE ADD COLUMN does not support UNIQUE"),
            ] {
                let refused = try await owner.query("ALTER TABLE \(table) \(text)")
                #expect(Rewriter.error(refused)?.value("C") == "0A000" && Rewriter.error(refused)?.message == message && Rewriter.status(refused) == "I",
                        "\(text): \(Rewriter.error(refused)?.message ?? "")")
            }
            let encoding = try await owner.query("ALTER TABLE \(table) ADD COLUMN z int ENCODE text255")
            #expect(Rewriter.error(encoding)?.value("C") == "22023")
            #expect(Rewriter.error(encoding)?.message == "invalid encoding type \"text255\" for column \"z\" of type integer")
            let two = try await owner.query("ALTER TABLE \(table) ADD COLUMN x int, ADD COLUMN y int")
            #expect(Rewriter.error(two)?.value("C") == "42601" && Rewriter.error(two)?.message == "syntax error at or near \",\"")
            #expect(try await Self.columnTypes(owner, table).count == 4)

            // ADD table_constraint: informational keys. A foreign key takes rows its table's key doesn't have, before and
            // after, and the primary key takes a duplicate.
            let child = prefix + "child"
            #expect(Self.altered(try await owner.query("ALTER TABLE \(table) ADD CONSTRAINT \(table)_pk PRIMARY KEY (a)")))
            #expect(Rewriter.error(try await owner.query("CREATE TABLE \(child) (ref integer); INSERT INTO \(child) VALUES (42)")) == nil)
            #expect(Self.altered(try await owner.query("ALTER TABLE \(child) ADD FOREIGN KEY (ref) REFERENCES \(table) (a)")))
            #expect(Rewriter.error(try await owner.query("INSERT INTO \(child) VALUES (43)")) == nil)
            #expect(Rewriter.error(try await owner.query("INSERT INTO \(table) (a) VALUES (1)")) == nil)
            #expect(try await Front.row(owner, "SELECT count(*) FROM pg_constraint WHERE conrelid = '\(table)'::regclass AND contype = 'p'") == ["1"])
            #expect(try await Front.row(owner, "SELECT count(*) FROM pg_constraint WHERE conrelid = '\(child)'::regclass AND contype = 'f'") == ["1"])
        }
    }

    @Test("ALTER COLUMN … TYPE lengthens and shortens a VARCHAR, and changes a VARBYTE's size, alone in its text; inside a transaction block, with USING, to another type, and for a column that isn't VARCHAR, has a default, is in a key or is encoded BYTEDICT, it's refused, as is the size the column has; a value too long for the new size stops it")
    func alterTableColumnType() async throws {
        try await Self.withAlterTables { prefix in
            let table = prefix + "types"
            let (owner, _) = try await Front.signedIn()
            defer { owner.close() }
            let made = try await owner.query("""
                CREATE TABLE \(table) (name varchar(10), code varchar(4) DEFAULT 'x', tag varchar(8) ENCODE bytedict, id int, k varchar(5) NOT NULL,
                bytes varbyte(10), PRIMARY KEY (k)); INSERT INTO \(table) (name, k) VALUES ('abcdef', 'k1')
                """)
            try #require(Rewriter.error(made) == nil, "\(Rewriter.error(made)?.message ?? "")")
            func type(of column: String) async throws -> String? {
                try await Front.row(owner, "SELECT type FROM pg_table_def WHERE tablename = '\(table)' AND \"column\" = '\(column)'").first ?? nil
            }

            #expect(Self.altered(try await owner.query("alter table \(table) alter column name type varchar(300)")))
            #expect(try await type(of: "name") == "character varying(300)")
            #expect(Self.altered(try await owner.query("ALTER TABLE \(table) ALTER COLUMN name TYPE varchar(6)")))
            let tooShort = try await owner.query("ALTER TABLE \(table) ALTER COLUMN name TYPE varchar(5)")
            #expect(Rewriter.error(tooShort)?.value("C") == "22001", "\(Rewriter.error(tooShort)?.message ?? "")")
            let same = try await owner.query("ALTER TABLE \(table) ALTER COLUMN name TYPE varchar(6)")
            #expect(Rewriter.error(same)?.value("C") == "0A000" && Rewriter.error(same)?.value("W") == nil)
            #expect(Rewriter.error(same)?.message == "cannot alter column \"name\" of relation \"\(table)\", target column size should be different")
            #expect(Self.altered(try await owner.query("ALTER TABLE \(table) ALTER name TYPE varchar(max)")))
            #expect(try await type(of: "name") == "character varying(65535)")
            let extended = try await RedshiftStandInFrontRewriteLiveTests.extended(owner, "ALTER TABLE \(table) ALTER COLUMN name TYPE varchar(400)")
            #expect(extended.map(\.kind) == ["1", "2", "n", "C", "Z"] && extended.compactMap(\.tag) == ["ALTER TABLE"], "\(extended.map(\.kind))")
            #expect(Self.altered(try await owner.query("ALTER TABLE \(table) ALTER COLUMN bytes TYPE varbyte(300)")))

            // Inside a transaction block, and a text of several statements.
            _ = try await owner.query("BEGIN")
            let block = try await owner.query("ALTER TABLE \(table) ALTER COLUMN name TYPE varchar(500)")
            #expect(Rewriter.error(block)?.value("C") == "25001" && Rewriter.error(block)?.message == "ALTER TABLE ALTER COLUMN cannot run inside a transaction block")
            #expect(Rewriter.status(block) == "E")
            _ = try await owner.query("ROLLBACK")
            let several = try await owner.query("SELECT 1; ALTER TABLE \(table) ALTER COLUMN name TYPE varchar(500)")
            #expect(Rewriter.error(several)?.value("C") == "25001")

            // What the page rules out.
            for (text, message) in [
                ("ALTER COLUMN name TYPE varchar(500) USING (name::varchar(500))", "ALTER TABLE ALTER COLUMN does not support USING expression"),
                ("ALTER COLUMN id TYPE bigint", "cannot alter column \"id\" of relation \"\(table)\""),
                ("ALTER COLUMN id TYPE varchar(10)", "cannot alter column \"id\" of relation \"\(table)\""),
                ("ALTER COLUMN name TYPE varbyte(20)", "cannot alter column \"name\" of relation \"\(table)\""),
                ("ALTER COLUMN bytes TYPE varbyte(300)", "cannot alter column \"bytes\" of relation \"\(table)\", target column size should be different"),
                ("ALTER COLUMN code TYPE varchar(10)", "can't alter column \"code\", which has a default value"),
                ("ALTER COLUMN tag TYPE varchar(20)", "can't alter column \"tag\", which is encoded BYTEDICT"),
                ("ALTER COLUMN k TYPE varchar(10)", "can't alter column \"k\", which is in a UNIQUE, PRIMARY KEY or FOREIGN KEY constraint"),
            ] {
                let refused = try await owner.query("ALTER TABLE \(table) \(text)")
                #expect(Rewriter.error(refused)?.value("C") == "0A000" && Rewriter.error(refused)?.message == message, "\(text): \(Rewriter.error(refused)?.message ?? "")")
                #expect(Rewriter.error(refused)?.value("W") == nil && Rewriter.status(refused) == "I", "\(text)")
            }
            #expect(try await type(of: "id") == "integer")
        }
    }

    @Test("ALTER COLUMN … ENCODE changes columns' encodings, one or several at once, turning the table's ENCODE AUTO off, and ALTER ENCODE AUTO turns it on keeping them; the encoding a column has, a column named twice and an encoding Redshift doesn't have are refused; a temporary table's distribution style and sort key, and an interleaved table's distribution and encodings, don't change until the sort key is compound")
    func alterTableEncodings() async throws {
        try await Self.withAlterTables { prefix in
            let table = prefix + "enc"
            let (owner, _) = try await Front.signedIn()
            defer { owner.close() }
            let made = try await owner.query(
                "create table \(table)(c0 int encode lzo, c1 bigint encode zstd, c2 varchar(16) encode lzo, c3 varchar(32) encode zstd)")
            try #require(Rewriter.error(made) == nil, "\(Rewriter.error(made)?.message ?? "")")
            func encodings() async throws -> [String?] {
                try await Self.columnTypes(owner, table).map { $0.last ?? nil }
            }

            #expect(Self.altered(try await owner.query("alter table \(table) alter column c0 encode az64")))
            #expect(try await encodings() == ["az64", "zstd", "lzo", "zstd"])
            let several = "alter table \(table) alter column c1 encode az64, alter column c2 encode bytedict, alter column c3 encode runlength"
            #expect(Self.altered(try await owner.query(several)))
            #expect(try await encodings() == ["az64", "az64", "bytedict", "runlength"])
            #expect(try await Self.encodesAutomatically(table) == "f")
            #expect(Self.altered(try await owner.query("alter table \(table) alter encode auto")))
            #expect(try await Self.encodesAutomatically(table) == "t")
            #expect(try await encodings() == ["az64", "az64", "bytedict", "runlength"])

            let same = try await owner.query("ALTER TABLE \(table) ALTER COLUMN c0 ENCODE az64")
            #expect(Rewriter.error(same)?.value("C") == "22023" && Rewriter.error(same)?.value("W") == nil)
            #expect(Rewriter.error(same)?.message == "column \"c0\" is already encoded as AZ64")
            let twice = try await owner.query("ALTER TABLE \(table) ALTER COLUMN c0 ENCODE zstd, ALTER COLUMN c0 ENCODE lzo")
            #expect(Rewriter.error(twice)?.value("C") == "42701" && Rewriter.error(twice)?.message == "column \"c0\" specified more than once")
            let unknown = try await owner.query("ALTER TABLE \(table) ALTER COLUMN c0 ENCODE lzop")
            #expect(Rewriter.error(unknown)?.value("C") == "22023" && Rewriter.error(unknown)?.message == "invalid encoding type \"lzop\"")

            // A temporary table: its distribution key changes, its distribution style and sort key don't.
            #expect(Rewriter.error(try await owner.query("CREATE TABLE #\(prefix)tmp (a int, b int)")) == nil)
            #expect(Self.altered(try await owner.query("ALTER TABLE #\(prefix)tmp ALTER DISTKEY a")))
            let all = try await owner.query("ALTER TABLE #\(prefix)tmp ALTER DISTSTYLE ALL")
            #expect(Rewriter.error(all)?.value("C") == "0A000" && Rewriter.error(all)?.message == "ALTER DISTSTYLE ALL is not supported for temporary tables")
            let sorted = try await owner.query("ALTER TABLE #\(prefix)tmp ALTER SORTKEY (b)")
            #expect(Rewriter.error(sorted)?.message == "ALTER SORTKEY is not supported for temporary tables")

            // An interleaved sort key: no distribution or encoding change until it's compound, in the same statement too.
            let interleaved = prefix + "il"
            #expect(Rewriter.error(try await owner.query("create table \(interleaved) (c0 int, c1 int) interleaved sortkey(c0, c1)")) == nil)
            for (text, message) in [
                ("ALTER DISTKEY c0", "ALTER DISTKEY is not supported for tables with interleaved sort keys"),
                ("ALTER DISTSTYLE EVEN", "ALTER DISTSTYLE EVEN is not supported for tables with interleaved sort keys"),
                ("ALTER COLUMN c0 ENCODE zstd", "ALTER COLUMN ENCODE is not supported for tables with interleaved sort keys"),
            ] {
                let refused = try await owner.query("ALTER TABLE \(interleaved) \(text)")
                #expect(Rewriter.error(refused)?.value("C") == "0A000" && Rewriter.error(refused)?.message == message, "\(text): \(Rewriter.error(refused)?.message ?? "")")
            }
            #expect(Self.altered(try await owner.query("ALTER TABLE \(interleaved) ALTER SORTKEY (c0), ALTER DISTKEY c1")))
            #expect(try await Self.tableDef(owner, interleaved) == [["c0", "f", "1"], ["c1", "t", "0"]])
            #expect(Self.altered(try await owner.query("alter table \(interleaved) alter sortkey none")))
        }
    }
}
