import Foundation
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

/// Late-binding views at the run's fronts, over the stand-in's PostgreSQL server: made WITH NO SCHEMA BINDING, shown as
/// late-binding by SHOW VIEW, SHOW TABLES and PG_GET_LATE_BINDING_VIEW_COLS, queried, made standard again by CREATE OR
/// REPLACE VIEW, and the refusals in their words.
extension RedshiftStandInRewriterLiveTests {
    @Test("CREATE VIEW … WITH NO SCHEMA BINDING makes a late-binding view, tagged CREATE VIEW, which SHOW VIEW, SHOW TABLES and PG_GET_LATE_BINDING_VIEW_COLS show as one and which reads its table; CREATE OR REPLACE VIEW without the clause makes it standard again; unqualified names, missing schemas, missing tables and recursive queries are refused in their words")
    func lateBindingViews() async throws {
        let client = try await Self.signedIn()
        defer { client.close() }
        let table = Self.freshTable()
        let view = table + "_lbv"
        _ = try await client.query("CREATE TABLE public.\(table) (id int, note varchar(5))")
        _ = try await client.query("INSERT INTO public.\(table) VALUES (1, 'a'), (2, 'b')")

        let made = try await client.query("CREATE VIEW public.\(view) AS SELECT id FROM public.\(table) WITH NO SCHEMA BINDING")
        #expect(made.map(\.kind) == ["C", "Z"] && made.compactMap(\.tag) == ["CREATE VIEW"], "\(Self.error(made)?.message ?? "")")
        #expect(try await Front.rows(client, "SELECT id FROM public.\(view) ORDER BY id") == [["1"], ["2"]])
        let shown = try await Front.row(client, "SHOW VIEW public.\(view)").first ?? nil
        #expect(shown?.uppercased().hasSuffix("WITH NO SCHEMA BINDING") == true, "\(shown ?? "")")
        let listed = try await client.query("SHOW TABLES FROM SCHEMA dev.public LIKE '\(view)'")
        let subtype = try Self.columns(listed).firstIndex { $0.name == "table_subtype" }
        #expect(subtype.flatMap { listed.compactMap(\.values).first?[$0] } == "LATE BINDING VIEW", "\(listed.compactMap(\.values))")
        let columns = "SELECT col_name, col_type, col_num FROM pg_get_late_binding_view_cols() "
            + "cols(view_schema name, view_name name, col_name name, col_type varchar, col_num int) WHERE view_name = '\(view)'"
        #expect(try await Front.rows(client, columns) == [["id", "integer", "1"]])

        let replaced = try await client.query("CREATE OR REPLACE VIEW public.\(view) AS SELECT id FROM public.\(table)")
        #expect(Self.error(replaced) == nil && replaced.compactMap(\.tag) == ["CREATE VIEW"], "\(Self.error(replaced)?.message ?? "")")
        #expect(try await Front.rows(client, columns).isEmpty)

        let refusals = [
            ("CREATE VIEW public.rw_lbv_unqualified AS SELECT id FROM \(table) WITH NO SCHEMA BINDING", "XX000",
             "All the relation names inside should be qualified"),
            ("CREATE VIEW public.rw_lbv_schema AS SELECT id FROM rw_no_such_schema.t WITH NO SCHEMA BINDING", "3F000",
             "schema \"rw_no_such_schema\" does not exist"),
            ("CREATE VIEW public.rw_lbv_missing AS SELECT id FROM public.rw_no_such_table WITH NO SCHEMA BINDING", "0A000",
             "The local Redshift stand-in doesn't support a late-binding view that reads objects that don't exist yet."),
            ("CREATE VIEW public.rw_lbv_column AS SELECT no_such_column FROM public.\(table) WITH NO SCHEMA BINDING", "0A000",
             "The local Redshift stand-in doesn't support a late-binding view that reads objects that don't exist yet."),
            ("CREATE VIEW public.rw_lbv_recursive AS WITH RECURSIVE r (n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM r WHERE n < 3) "
                + "SELECT n FROM r WITH NO SCHEMA BINDING", "0A000", "recursive common table expressions aren't supported in a late-binding view"),
        ]
        for (sql, code, message) in refusals {
            let refused = try await client.query(sql)
            #expect(Self.error(refused)?.value("C") == code && Self.error(refused)?.message == message, "\(sql): \(Self.error(refused)?.message ?? "")")
            #expect(Self.error(refused)?.value("W") == nil, "\(sql)")
        }
        _ = try await client.query("DROP VIEW public.\(view)")
        try await Self.drop(client, [table])
    }

    @Test("An error of a statement the stand-in adds carries no context naming the stand-in's routines: another user's CREATE OR REPLACE VIEW of a late-binding view fails in the statement that unmarks it, by simple query and through the extended protocol")
    func hiddenStatementErrors() async throws {
        let admin = try await Front.signedIn(user: "puggle_admin").client
        defer { admin.close() }
        let client = try await Self.signedIn()
        defer { client.close() }
        let table = Self.freshTable()
        let view = table + "_lbv"
        _ = try await admin.query("CREATE TABLE public.\(table) (id int)")
        let made = try await admin.query("CREATE VIEW public.\(view) AS SELECT id FROM public.\(table) WITH NO SCHEMA BINDING")
        #expect(Self.error(made) == nil, "\(Self.error(made)?.message ?? "")")
        let replace = "CREATE OR REPLACE VIEW public.\(view) AS SELECT 1 AS id"
        let simple = try await client.query(replace)
        #expect(Self.error(simple)?.value("C") == "42501" && Self.error(simple)?.message == "must be owner of relation \(view)",
                "\(Self.error(simple)?.message ?? "")")
        #expect(Self.error(simple)?.value("W") == nil)
        try await client.send(RedshiftStandInWire.parse(name: "", sql: replace, parameterTypes: []), RedshiftStandInWire.bind(portal: "", statement: ""),
                              RedshiftStandInWire.execute(portal: ""), RedshiftStandInWire.sync)
        let extended = try await client.readUntilReady()
        #expect(Self.error(extended)?.value("C") == "42501" && Self.error(extended)?.value("W") == nil, "\(extended.map(\.kind))")
        _ = try await admin.query("DROP VIEW public.\(view)")
        _ = try await admin.query("DROP TABLE public.\(table)")
    }
}
