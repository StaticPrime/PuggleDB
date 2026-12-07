import Foundation
import Testing
@testable import PuggleDBKit

/// The names typed into the COPY and UNLOAD sheets, read as Redshift reads them.
@Suite("Redshift COPY and UNLOAD names")
struct RedshiftS3NamesTests {
    private static func ref(_ database: String, _ schema: String, _ name: String) -> RelationalObjectRef {
        RelationalObjectRef(database: database, schema: schema, name: name)
    }

    @Test("A table typed bare, with its schema or with its database is read as Redshift reads it, quoted parts keeping dots and, when the session says so, their case: catches a COPY into the wrong table")
    func tables() {
        #expect(RedshiftS3Names.table("orders", database: "dev", schema: "public") == Self.ref("dev", "public", "orders"))
        #expect(RedshiftS3Names.table(" Sales.Orders ", database: "dev", schema: "public") == Self.ref("dev", "sales", "orders"))
        #expect(RedshiftS3Names.table(#"DEV."Sales"."Order Lines""#, database: "dev", schema: "public") == Self.ref("dev", "sales", "order lines"))
        #expect(RedshiftS3Names.table(#""Sales"."Order Lines""#, database: "dev", schema: "public", caseSensitive: true) == Self.ref("dev", "Sales", "Order Lines"))
        #expect(RedshiftS3Names.table(#""a.b".c"#, database: "dev", schema: "public") == Self.ref("dev", "a.b", "c"))
        #expect(RedshiftS3Names.table(#""say ""hi""""#, database: "dev", schema: "public") == Self.ref("dev", "public", #"say "hi""#))
        #expect(RedshiftS3Names.table("_staging$1", database: "dev", schema: "public") == Self.ref("dev", "public", "_staging$1"))
    }

    @Test("Text that isn't a table's name, or names another database, is refused: catches a sheet that writes a statement Redshift can't read")
    func refusedTables() {
        for text in ["", "  ", "order lines", "1orders", "$orders", #""open"#, #""""#, #"a."b"c"#, "a..b", "a.b.c.d", ".orders", "orders."] {
            #expect(RedshiftS3Names.table(text, database: "dev", schema: "public") == nil, "\(text)")
        }
        #expect(RedshiftS3Names.table("analytics.public.visits", database: "dev", schema: "public") == nil)
    }

    @Test("Columns typed with commas are read as Redshift reads them, none typed being every column; one that isn't a name is refused: catches a COPY whose fields go into the wrong columns")
    func columns() {
        #expect(RedshiftS3Names.columns("") == [])
        #expect(RedshiftS3Names.columns(" \n ") == [])
        #expect(RedshiftS3Names.columns("ID, Total ,\"Due, Late\"") == ["id", "total", "due, late"])
        #expect(RedshiftS3Names.columns("\"Due Date\"", caseSensitive: true) == ["Due Date"])
        #expect(RedshiftS3Names.columns("id,,total") == nil)
        #expect(RedshiftS3Names.columns("id total") == nil)
        #expect(RedshiftS3Names.columns("id,") == nil)
        #expect(RedshiftS3Names.columns("\"open") == nil)
    }
}
