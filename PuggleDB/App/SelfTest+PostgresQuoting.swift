#if DEBUG
import AppKit
import PuggleDBKit

extension SelfTest {
    /// The main self-test's PostgreSQL checks with no server (`-DBSelfTest YES`, or `-DBSelfTestOnly postgresql`): the SQL
    /// the explorer, the structure tab, a table tab and the console write and read for names and values whose quotes,
    /// semicolons or line breaks Swift sees as another character than the server does, or that start or end with white space.
    static func checkPostgresQuoting() {
        let mark = "\u{301}", sign = "\u{600}"
        func same(_ texts: [String], _ expected: [String]) -> Bool { texts.map { Array($0.unicodeScalars) } == expected.map { Array($0.unicodeScalars) } }

        // A mark after a quote (or a number sign before one) joins it to Swift, and not to the server.
        let name = "x\"" + mark + "; DROP TABLE t; --", quoted = "\"x\"\"" + mark + "; DROP TABLE t; --\""
        let table = PGRelationRef(database: "shop", schema: "s" + sign + "\"", name: name), column = PGColumnInfo(name: name, position: 1, type: PGType(oid: PGTypeOID.text, name: "text", category: .text))
        let relation = "\"s" + sign + "\"\"\"." + quoted
        check("PostgreSQL: the explorer’s and the structure tab’s changes quote a name whole, whatever mark joins its quotes",
              same([PostgresChangeSQL.drop(table, kind: .table, cascade: false), PostgresChangeSQL.rename(table, kind: .view, to: name), PostgresChangeSQL.dropColumn(name, from: table, cascade: true),
                    PostgresChangeSQL.commentOnColumn(name, of: table, "it'" + mark + "s"), PostgresChangeSQL.createSchema(name, owner: name), PostgresChangeSQL.dropDatabase(name, force: false),
                    PostgresChangeSQL.createIndex(name: name, on: table, keys: [.init(text: name)], columns: [name], method: "btree", isUnique: false, predicate: "", concurrently: false)],
                   ["DROP TABLE " + relation, "ALTER VIEW " + relation + " RENAME TO " + quoted, "ALTER TABLE " + relation + " DROP COLUMN " + quoted + " CASCADE",
                    "COMMENT ON COLUMN " + relation + "." + quoted + " IS 'it''" + mark + "s'", "CREATE SCHEMA " + quoted + " AUTHORIZATION " + quoted, "DROP DATABASE " + quoted,
                    "CREATE INDEX " + quoted + " ON " + relation + " (" + quoted + ")"]))
        check("PostgreSQL: Generate SQL and a schema’s console quote a name whole, whatever mark joins its quotes",
              same([PostgresSQLTemplates.template(.select, for: table, columns: [column], key: []), PostgresSQLTemplates.template(.delete, for: table, columns: [column], key: [name]),
                    PostgresSQLTemplates.searchPath(name), PostgresSQLTemplates.createView(in: name, on: nil).components(separatedBy: "\n")[1]],
                   ["SELECT\n    " + quoted + "\nFROM " + relation + "\nLIMIT 100;\n", "DELETE FROM " + relation + "\nWHERE " + quoted + " = :x____drop_table_t____;\n",
                    "SET search_path TO " + quoted + ", public;\n\n", "CREATE VIEW " + quoted + ".new_view AS"]))
        check("PostgreSQL: a column’s type is offered by a name its definition can hold",
              [("public", "mood"), ("public", "Order Status"), ("sales", "mood"), ("public", "x; DROP TABLE t")].map {
                  PostgresColumnTypes.name(of: PGUserType(schema: $0.0, name: $0.1, oid: 1, kind: .enumeration))
              } == ["mood", "\"Order Status\"", "sales.mood", "\"x; DROP TABLE t\""])

        // White space at a name's ends is part of it.
        let spaced = PGColumnInfo(name: " a", position: 1, type: PGType(oid: PGTypeOID.text, name: "text", category: .text), comment: "note ")
        let form = PostgresColumnForm(details: PGTableDetails(relation: PGRelation(ref: PGRelationRef(database: "shop", schema: "public", name: "t"), kind: .table),
                                                              columns: [spaced, PGColumnInfo(name: "a", position: 2, type: spaced.type)]), original: spaced)
        let opened = form.statements()
        form.isNotNull = true
        let changed = form.statements(), problem = form.problem
        form.name = " b "
        let renamed = form.statements()
        check("PostgreSQL: Edit Column leaves a name and a comment that weren’t edited as they are, white space and all, and trims the name typed",
              opened.isEmpty && changed == ["ALTER TABLE public.t\n    ALTER COLUMN \" a\" SET NOT NULL"] && problem == nil
                  && renamed == changed + ["ALTER TABLE public.t RENAME COLUMN \" a\" TO b"],
              (opened + changed + renamed + [problem ?? ""]).joined(separator: " | "))
        let rename = PostgresRenameForm(relation: PGRelationRef(database: "shop", schema: "public", name: " a "), kind: .table, existing: [])
        let untouched = rename.problem
        rename.name = " b "
        let typed = (problem: rename.problem, name: rename.trimmedName)
        rename.name = "a"
        let unspaced = rename.problem
        check("PostgreSQL: Rename… takes the name a table has, white space and all, for no new name, and trims a name typed",
              untouched == "Type its new name." && typed.problem == nil && typed.name == "b" && unspaced == nil,
              [untouched, typed.problem, unspaced].map { $0 ?? "nil" }.joined(separator: " | "))

        // Read back.
        check("PostgreSQL: a result’s tab is named for the table it reads, whatever mark joins its name’s quotes",
              same([PostgresConsoleText.resultTitle(for: "SELECT * FROM \"" + mark + "x\"\"" + mark + "y" + sign + "\""), PostgresConsoleText.resultTitle(for: "TABLE sales.\"Order Lines\"")],
                   [mark + "x\"" + mark + "y" + sign, "Order Lines"]))
        let copy = PostgresConsoleText.copyFromStdin("COPY \u{37E} (a) FROM stdin;\n1\n2\n\\.")
        check("PostgreSQL: a COPY’s data starts after its semicolon, not after a name that looks like one",
              copy.map { same([$0.command], ["COPY \u{37E} (a) FROM stdin;"]) && $0.data == Data("1\n2\n".utf8) } ?? false)
        check("PostgreSQL: a COPY’s data keeps every line, also its first when it starts with a mark",
              PostgresConsoleText.copyFromStdin("COPY t (a) FROM stdin;\n" + mark + "1\n" + mark + "2\n\\.\n")?.data == Data((mark + "1\n" + mark + "2\n").utf8))
        let filter = PGQueryBuilder().postgresReading(whereClause: "name = " + PGValues.literal(mark + "x'" + mark), orderBy: "").root.items.first?.condition
        check("PostgreSQL: Filter by Selection on a value that starts with a mark reads back as the value",
              filter?.valuesAreExpressions == false && same(filter?.values ?? [], [mark + "x'" + mark]))

        // Comments end where the server ends a line.
        check("PostgreSQL: a database’s line breaks stay out of the comment Drop Role shows",
              PostgresRoleDropState.note(databases: ["shop", "x\r\nDROP DATABASE shop; --", "y\rz\n" + mark]) == "-- In each database: shop, x DROP DATABASE shop; --, y z " + mark)

        // Names that differ only in how an accent is written are two to the server, and so to an import of several files.
        let (composed, decomposed) = ("\u{E9}", "e" + mark)
        let followed = ImportFollowerMapping.mapping([decomposed, composed], first: [(composed, "one"), (decomposed, "other")])
        let loosely = ImportFollowerMapping.mapping([composed, "id"], first: [(decomposed, "only"), ("id", "id")])
        check("PostgreSQL: a later file’s columns whose names differ only in how an accent is written go into the first file’s columns of those names",
              followed == ["other", "one"] && loosely == ["only", "id"], "\(followed), \(loosely)")
    }
}
#endif
