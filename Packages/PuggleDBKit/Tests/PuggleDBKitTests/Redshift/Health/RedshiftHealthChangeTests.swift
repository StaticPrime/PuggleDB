import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redshift health ALTER TABLE reading")
struct RedshiftHealthChangeTests {
    @Test("A recommendation's statement is read into its table and changes: catches quoted names losing their case, and bare ones keeping theirs")
    func readsStatements() throws {
        let distkey = try #require(RedshiftHealthDDLReader.read(#"ALTER TABLE "public"."Orders" ALTER DISTSTYLE KEY DISTKEY "customer_id""#, database: "dev"))
        #expect(distkey.table == RelationalObjectRef(database: "dev", schema: "public", name: "Orders"))
        #expect(distkey.changes == [.distributionKey("customer_id")] && distkey.isSingleStatement)

        let sortkey = try #require(RedshiftHealthDDLReader.read("alter table Sales alter sortkey (dateid, \"EventID\");", database: "dev"))
        #expect(sortkey.table == RelationalObjectRef(database: "dev", schema: "", name: "sales"))
        #expect(sortkey.changes == [.sortKey(["dateid", "EventID"], interleaved: false)] && sortkey.isSingleStatement)

        let threePart = try #require(RedshiftHealthDDLReader.read("ALTER TABLE other.s.t ALTER DISTSTYLE EVEN;;", database: "dev"))
        #expect(threePart.table == RelationalObjectRef(database: "other", schema: "s", name: "t") && threePart.changes == [.distributionStyle(.even)])
        #expect(threePart.isSingleStatement)
    }

    @Test("Every clause Redshift recommends is read, several ENCODE clauses together too: catches the second clause dropped")
    func clauses() {
        func changes(_ clause: String) -> [RedshiftHealthAlteration]? {
            RedshiftHealthDDLReader.read("ALTER TABLE t " + clause, database: "dev")?.changes
        }
        #expect(changes("ALTER DISTSTYLE ALL") == [.distributionStyle(.all)])
        #expect(changes("ALTER DISTSTYLE AUTO") == [.distributionStyle(nil)])
        #expect(changes("ALTER DISTKEY c") == [.distributionKey("c")])
        #expect(changes("ALTER SORTKEY AUTO") == [.sortKeyAuto])
        #expect(changes("ALTER SORTKEY NONE") == [.sortKeyNone])
        #expect(changes("ALTER COMPOUND SORTKEY (a)") == [.sortKey(["a"], interleaved: false)])
        #expect(changes("ALTER INTERLEAVED SORTKEY (a, b)") == [.sortKey(["a", "b"], interleaved: true)])
        #expect(changes("ALTER ENCODE AUTO") == [.encodeAuto])
        #expect(changes("ALTER COLUMN a ENCODE zstd, ALTER COLUMN \"B\" ENCODE az64") == [.encoding(column: "a", encoding: "zstd"),
                                                                                          .encoding(column: "B", encoding: "az64")])
        #expect(changes("ALTER SORTKEY (a), ALTER DISTKEY b") == [.sortKey(["a"], interleaved: false), .distributionKey("b")])
        #expect(changes("RENAME TO u") == [])
        #expect(changes("ALTER DISTSTYLE KEY") == [])
        #expect(changes("ALTER SORTKEY (a") == [])
        #expect(changes("ALTER DISTKEY c extra") == [])
    }

    @Test("Text with a second statement isn't one statement, but a semicolon in a comment or a string is: catches DDL that would run more than the recommendation")
    func singleStatement() throws {
        let two = try #require(RedshiftHealthDDLReader.read("ALTER TABLE t ALTER DISTKEY c; DROP TABLE t", database: "dev"))
        #expect(!two.isSingleStatement && two.changes.isEmpty)
        let commented = try #require(RedshiftHealthDDLReader.read("ALTER TABLE t ALTER DISTKEY c -- it's; fine\n/* and; /* nested; */ this */", database: "dev"))
        #expect(commented.isSingleStatement && commented.changes == [.distributionKey("c")])
        let tokens = try #require(RedshiftHealthDDLReader.tokens(in: #"x 'a\'; b' "we""ird""#))
        #expect(tokens == [.word("X", original: "x"), .string, .name(#"we"ird"#)])
    }

    @Test("Text that isn't an ALTER TABLE statement, or doesn't close a quote or a comment, isn't read: catches an unclosed quote hiding a statement")
    func refuses() {
        #expect(RedshiftHealthDDLReader.read("SELECT 1", database: "dev") == nil)
        #expect(RedshiftHealthDDLReader.read("ALTER VIEW v RENAME TO w", database: "dev") == nil)
        #expect(RedshiftHealthDDLReader.read("ALTER TABLE \"t ALTER DISTKEY c", database: "dev") == nil)
        #expect(RedshiftHealthDDLReader.read("ALTER TABLE t ALTER DISTKEY c /* open", database: "dev") == nil)
        #expect(RedshiftHealthDDLReader.read("ALTER TABLE a.b.c.d ALTER DISTKEY c", database: "dev") == nil)
        #expect(RedshiftHealthDDLReader.read("", database: "dev") == nil)
    }

    @Test("Changes say what they do in words: catches AUTO distribution described as a key")
    func sentences() {
        #expect(RedshiftHealthAlteration.distributionKey("customer_id").sentence == "Distribute the rows by customer_id (KEY)")
        #expect(RedshiftHealthAlteration.distributionStyle(nil).sentence == "Let Redshift choose the distribution (AUTO)")
        #expect(RedshiftHealthAlteration.distributionStyle(.even).sentence == "Spread the rows evenly across the slices (EVEN)")
        #expect(RedshiftHealthAlteration.sortKey(["a", "b"], interleaved: false).sentence == "Sort by a, b")
        #expect(RedshiftHealthAlteration.encoding(column: "qtysold", encoding: "az64").sentence == "Encode qtysold as AZ64")
        #expect(RedshiftHealthAlteration.sortKeyNone.sentence == "Remove the sort key")
        #expect(RedshiftHealthAlteration.distributionKey("c").movesRows && !RedshiftHealthAlteration.encodeAuto.movesRows)
    }

    @Test("A change lists its locks, then its time, then its notes: catches the lock sentence left out of a review")
    func allNotes() {
        let change = RedshiftHealthChange(statements: ["VACUUM FULL t"], locks: "Locks.", duration: "Long.", notes: ["Note."])
        #expect(change.allNotes == ["Locks.", "Long.", "Note."])
        #expect(RedshiftHealthChange(statements: [], locks: "Locks.").allNotes == ["Locks."])
    }
}
