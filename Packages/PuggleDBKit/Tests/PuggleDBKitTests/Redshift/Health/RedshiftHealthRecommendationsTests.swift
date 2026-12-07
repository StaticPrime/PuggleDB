import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redshift health recommendations")
struct RedshiftHealthRecommendationsTests {
    typealias Rows = RedshiftHealthTestRows

    static func recommendation(_ type: String = "diststyle", group: Int = 1, ddl: String, auto: Bool = false) -> RedshiftHealthRecommendation {
        RedshiftHealthRecommendation(type: type, database: "dev", tableID: 108_313, groupID: group, ddl: ddl, isAutoEligible: auto)
    }

    @Test("A recommendation's kind comes from any word Redshift uses for it: catches the sample's 'diststyle' read as something else")
    func kinds() {
        #expect(RedshiftHealthRecommendation.Kind(type: "distkey") == .distribution)
        #expect(RedshiftHealthRecommendation.Kind(type: "DISTSTYLE") == .distribution)
        #expect(RedshiftHealthRecommendation.Kind(type: "sortkey") == .sortKey)
        #expect(RedshiftHealthRecommendation.Kind(type: "encode") == .encoding)
        #expect(RedshiftHealthRecommendation.Kind(type: "vacuum") == .other("vacuum"))
        #expect(RedshiftHealthRecommendation.Kind.other("vacuum").title == "Vacuum" && RedshiftHealthRecommendation.Kind.sortKey.title == "Sort Key")
    }

    @Test("The view's rows are read with their CHAR padding trimmed and auto_eligible as a flag: catches 't' read as not eligible")
    func readsRows() {
        let result = Rows.result(["type", "database", "table_id", "group_id", "ddl", "auto_eligible"], [
            ["diststyle                     ", "dev   ", "108313", "1", #"ALTER TABLE "public"."sales" ALTER DISTSTYLE KEY DISTKEY "listid""#, "t"],
            ["sortkey", "dev", "108313", "-1", #"ALTER TABLE "public"."sales" ALTER COMPOUND SORTKEY ("dateid")"#, "f"],
            ["sortkey", "dev", nil, "-1", "ALTER TABLE x ALTER SORTKEY (a)", "f"]
        ])
        let recommendations = RedshiftHealthRecommendations.recommendations(from: result)
        #expect(recommendations.count == 2)
        #expect(recommendations[0].kind == .distribution && recommendations[0].database == "dev" && recommendations[0].isAutoEligible)
        #expect(recommendations[0].table == RelationalObjectRef(database: "dev", schema: "public", name: "sales"))
        #expect(recommendations[0].changeSentence == "Distribute the rows by listid (KEY)")
        #expect(recommendations[1].groupID == -1 && !recommendations[1].isAutoEligible && recommendations[1].changeSentence == "Sort by dateid")
        #expect(RedshiftHealthRecommendations.listSQL.contains("FROM svv_alter_table_recommendations"))
    }

    @Test("Group mates are the others of a distribution group; a sort key's stands alone: catches every sort key recommendation grouped by -1")
    func groups() {
        let a = Self.recommendation(group: 2, ddl: "ALTER TABLE a ALTER DISTKEY x")
        let b = Self.recommendation(group: 2, ddl: "ALTER TABLE b ALTER DISTKEY x")
        let c = Self.recommendation(group: 3, ddl: "ALTER TABLE c ALTER DISTKEY x")
        let s1 = Self.recommendation("sortkey", group: -1, ddl: "ALTER TABLE a ALTER SORTKEY (x)")
        let s2 = Self.recommendation("sortkey", group: -1, ddl: "ALTER TABLE b ALTER SORTKEY (x)")
        let all = [a, b, c, s1, s2]
        #expect(RedshiftHealthRecommendations.groupMates(of: a, in: all) == [b])
        #expect(RedshiftHealthRecommendations.groupMates(of: s1, in: all).isEmpty)
    }

    @Test("Redshift's own statement runs as written when it's one ALTER TABLE statement, without its semicolon: catches a rewritten statement drifting from Redshift's")
    func appliesOwnStatement() throws {
        let recommendation = Self.recommendation(ddl: "  ALTER TABLE \"public\".\"sales\" ALTER DISTSTYLE KEY DISTKEY \"listid\";\n", auto: true)
        let writer = RedshiftHealthTestWriter()
        let change = try RedshiftHealthRecommendations.change(applying: recommendation, groupSize: 2, writer: writer)
        #expect(change.statements == [#"ALTER TABLE "public"."sales" ALTER DISTSTYLE KEY DISTKEY "listid""#])
        #expect(writer.requests.isEmpty)
        #expect(change.notes.contains(recommendation.reason) && change.notes.contains(recommendation.automaticSentence))
        #expect(change.notes.contains { $0.contains("one of 2 recommendations in group 1") })
        #expect(change.locks.contains("VACUUM can’t run on it"))
        #expect(change.notes.contains { $0.contains("leaves automatic table optimization") }, "An eligible table is AUTO, and a set key takes it out.")
    }

    @Test("Text with more than one statement, or none, is refused, writer or not: catches a second statement run with the recommendation")
    func refuses() throws {
        let writer = RedshiftHealthTestWriter()
        let dropping = Self.recommendation(ddl: "ALTER TABLE public.sales ALTER DISTKEY listid; DROP TABLE public.sales")
        #expect(throws: DatabaseError.self) { try RedshiftHealthRecommendations.change(applying: dropping) }
        #expect(throws: DatabaseError.self) { try RedshiftHealthRecommendations.change(applying: dropping, writer: writer) }

        let two = Self.recommendation(ddl: "ALTER TABLE public.sales ALTER DISTKEY listid;\nALTER TABLE public.sales ALTER SORTKEY (dateid)")
        #expect(throws: DatabaseError.self) { try RedshiftHealthRecommendations.change(applying: two, writer: writer) }

        let unclosed = Self.recommendation(ddl: "ALTER TABLE \"public\".\"sales ALTER DISTKEY listid")
        #expect(throws: DatabaseError.self) { try RedshiftHealthRecommendations.change(applying: unclosed, writer: writer) }

        let empty = Self.recommendation(ddl: "")
        #expect(throws: DatabaseError.invalidWrite(message: "Redshift gave no statement for this recommendation, so there’s nothing to apply.")) {
            try RedshiftHealthRecommendations.change(applying: empty, writer: writer)
        }
        #expect(writer.requests.isEmpty)
    }

    @Test("A statement without the table's schema is written with it when the table's ID matches: catches the search path sending a change to another schema's table")
    func qualifiesBareNames() throws {
        let recommendation = Self.recommendation(ddl: "ALTER TABLE sales ALTER DISTKEY listid")
        let sales = RedshiftHealthTable(database: "dev", schema: "public", name: "sales", tableID: 108_313)
        let writer = RedshiftHealthTestWriter()
        let written = try RedshiftHealthRecommendations.change(applying: recommendation, table: sales, writer: writer)
        #expect(written.statements == ["ALTER TABLE \(Rows.name("public", "sales")) ALTER DISTSTYLE KEY DISTKEY listid"])
        #expect(writer.requests.map { $0.table } == [RelationalObjectRef(database: "dev", schema: "public", name: "sales")])
        #expect(writer.requests.map { $0.changes } == [[.distributionKey("listid")]])
        #expect(written.notes.contains { $0.contains("with its schema, public") })

        let other = RedshiftHealthTable(database: "dev", schema: "staging", name: "sales", tableID: 9)
        let verbatim = try RedshiftHealthRecommendations.change(applying: recommendation, table: other, writer: writer)
        #expect(verbatim.statements == ["ALTER TABLE sales ALTER DISTKEY listid"])
        #expect(verbatim.notes.contains { $0.contains("finds it on the search path") })
        #expect(try RedshiftHealthRecommendations.change(applying: recommendation).statements == ["ALTER TABLE sales ALTER DISTKEY listid"])
    }

    @Test("One ALTER TABLE statement with a clause PuggleDB doesn't read still runs as Redshift wrote it: catches a new kind of recommendation refused")
    func unknownClause() throws {
        let recommendation = Self.recommendation("other", group: 0, ddl: "ALTER TABLE public.sales ALTER SOMETHING NEW")
        let change = try RedshiftHealthRecommendations.change(applying: recommendation, writer: RedshiftHealthTestWriter())
        #expect(change.statements == ["ALTER TABLE public.sales ALTER SOMETHING NEW"])
        #expect(change.notes.contains("PuggleDB runs this statement as Redshift wrote it."))
        #expect(recommendation.changeSentence.isEmpty)
    }

    @Test("A statement with a trailing comment is still one statement, run as Redshift wrote it: catches the writer used where the text was fine")
    func commentedStatement() throws {
        let recommendation = Self.recommendation("sortkey", group: -1, ddl: "ALTER TABLE public.sales ALTER SORTKEY (dateid) -- from the Advisor")
        let table = RedshiftHealthTable(database: "dev", schema: "public", name: "sales", tableID: 108_313,
                                        sortKey: RedshiftHealthSortKey("AUTO(SORTKEY)"), sizeMB: 512)
        let change = try RedshiftHealthRecommendations.change(applying: recommendation, table: table, writer: RedshiftHealthTestWriter())
        #expect(change.statements == ["ALTER TABLE public.sales ALTER SORTKEY (dateid) -- from the Advisor"])
        #expect(change.notes.contains { $0.contains("uncompressed (RAW)") })
        #expect(change.notes.contains { $0.contains("leaves automatic table optimization") })
        #expect(change.duration?.contains("sales takes 512 MB") == true)
    }

    @Test("Encoding recommendations keep the table queryable and say ENCODE AUTO goes off: catches an encoding change described as moving rows")
    func encodingRecommendation() throws {
        let recommendation = Self.recommendation("encode", group: 0, ddl: "ALTER TABLE public.sales ALTER COLUMN qtysold ENCODE az64")
        let table = RedshiftHealthTable(database: "dev", schema: "public", name: "sales", tableID: 108_313, isAutoEncoded: true)
        let change = try RedshiftHealthRecommendations.change(applying: recommendation, table: table)
        #expect(change.locks.contains("stays available to query"))
        #expect(change.notes.contains { $0.contains("ENCODE AUTO off") })
        #expect(!change.notes.contains { $0.contains("leaves automatic table optimization") })
    }
}
