import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redshift health ANALYZE COMPRESSION")
struct RedshiftHealthCompressionTests {
    typealias Rows = RedshiftHealthTestRows
    static let sales = RelationalObjectRef(database: "dev", schema: "public", name: "sales")

    @Test("The statement names the table, its columns and COMPROWS: catches COMPROWS written before the column list")
    func statement() {
        #expect(RedshiftHealthCompression.statement(RedshiftHealthCompressionOptions()) == "ANALYZE COMPRESSION")
        let columns = ["qtysold", "Commission %"].map(RedshiftDialect().quoteIdentifier).joined(separator: ", ")
        #expect(RedshiftHealthCompression.statement(RedshiftHealthCompressionOptions(table: Self.sales, columns: ["qtysold", "Commission %"], sampleRows: 1_000_000))
                == "ANALYZE COMPRESSION \(Rows.name("public", "sales")) (\(columns)) COMPROWS 1000000")
    }

    @Test("COMPROWS needs a table and a number in range, materialized views and read-only connections are refused: catches COMPROWS sent without a table")
    func problems() {
        #expect(RedshiftHealthCompression.problems(RedshiftHealthCompressionOptions(table: Self.sales, sampleRows: 1_000)).isEmpty)
        #expect(RedshiftHealthCompression.problems(RedshiftHealthCompressionOptions(sampleRows: 100_000)) == ["COMPROWS needs a table."])
        #expect(RedshiftHealthCompression.problems(RedshiftHealthCompressionOptions(columns: ["a"])) == ["Choose the table whose columns to analyze."])
        #expect(RedshiftHealthCompression.problems(RedshiftHealthCompressionOptions(table: Self.sales, sampleRows: 999))
                == ["COMPROWS is from 1,000 to 1,000,000,000 rows."])
        #expect(RedshiftHealthCompression.problems(RedshiftHealthCompressionOptions(table: Self.sales, isMaterializedView: true))
                == ["Redshift doesn’t run ANALYZE COMPRESSION on materialized views."])
        let readOnly = RedshiftHealthCompression.problems(RedshiftHealthCompressionOptions(table: Self.sales), isReadOnly: true)
        #expect(readOnly.count == 1 && readOnly[0].contains("locks the table against every other read and write"))
    }

    @Test("The review says the lock is exclusive and that nothing changes until the suggestions are applied: catches a review that hides the lock")
    func review() {
        let table = RedshiftHealthTable(database: "dev", schema: "public", name: "sales", tableID: 1, isAutoEncoded: true, sizeMB: 300)
        let change = RedshiftHealthCompression.change(RedshiftHealthCompressionOptions(table: Self.sales), table: table)
        #expect(change.locks.hasPrefix("ANALYZE COMPRESSION locks the table exclusively while it samples it"))
        #expect(change.duration?.contains("sales takes 300 MB") == true)
        #expect(change.notes.contains { $0.contains("it changes nothing") })
        #expect(change.notes.contains { $0.contains("ENCODE AUTO") })
        #expect(RedshiftHealthCompression.change(RedshiftHealthCompressionOptions()).locks.contains("each table in turn"))
    }

    @Test("Suggestions are read from Redshift's capitalized columns: catches Est_reduction_pct missed for its case")
    func suggestions() {
        let result = Rows.result(["Table", "Column", "Encoding", "Est_reduction_pct"], [
            ["sales", "salesid", "raw", "0.00"], ["sales", "qtysold", "az64", "40.96"], ["sales", "pricepaid", "N/A", nil], ["sales", nil, "zstd", "1"]
        ])
        let suggestions = RedshiftHealthCompression.suggestions(from: [result, RelationalResult()])
        #expect(suggestions.map(\.column) == ["salesid", "qtysold", "pricepaid"])
        #expect(suggestions[1].reductionPercent == 40.96 && suggestions[1].isEncoding && !suggestions[2].isEncoding)
    }

    @Test("Columns come from SVV_REDSHIFT_COLUMNS, written as literals; an alternating sort key sign means interleaved: catches 'none' taken for a new encoding")
    func columns() {
        let sql = RedshiftHealthCompression.columnsSQL(of: RelationalObjectRef(database: "dev", schema: #"o'k\"#, name: "sales"))
        #expect(sql.contains(#"WHERE database_name = 'dev' AND schema_name = 'o''k\\' AND table_name = 'sales'"#))
        let columns = RedshiftHealthCompression.columns(from: Rows.result(["column_name", "ordinal_position", "data_type", "encoding", "distkey", "sortkey"], [
            ["salesid", "1", "integer", "none", "f", "1"], ["qtysold", "2", "smallint", "az64", "t", "0"], ["note", "3", "character varying", nil, "f", "-2"]
        ]))
        #expect(columns.map(\.name) == ["salesid", "qtysold", "note"])
        #expect(columns[0].encodingName == "RAW" && columns[0].isInSortKey && columns[1].isDistributionKey && columns[2].encodingName == nil)
        #expect(RedshiftHealthCompression.hasInterleavedSortKey(columns) && !RedshiftHealthCompression.hasInterleavedSortKey(Array(columns.prefix(2))))
    }

    @Test("The plan leaves out suggestions without an encoding, columns gone and encodings a column has already: catches ALTER COLUMN … ENCODE to the same encoding, which Redshift refuses")
    func plan() {
        let suggestions = [
            RedshiftHealthEncodingSuggestion(table: "sales", column: "salesid", encoding: "raw"),
            RedshiftHealthEncodingSuggestion(table: "sales", column: "qtysold", encoding: "zstd", reductionPercent: 12),
            RedshiftHealthEncodingSuggestion(table: "sales", column: "pricepaid", encoding: "N/A"),
            RedshiftHealthEncodingSuggestion(table: "sales", column: "gone", encoding: "az64"),
            RedshiftHealthEncodingSuggestion(table: "sales", column: "qtysold", encoding: "zstd")
        ]
        let columns = [RedshiftHealthColumn(name: "salesid", encoding: "none", sortKeyPosition: 1), RedshiftHealthColumn(name: "qtysold", encoding: "az64"),
                       RedshiftHealthColumn(name: "pricepaid", encoding: "lzo")]
        let plan = RedshiftHealthCompression.plan(suggestions, columns: columns)
        #expect(plan.changes == [.encoding(column: "qtysold", encoding: "ZSTD")])
        #expect(plan.skipped.map(\.column) == ["salesid", "pricepaid", "gone"])
        #expect(plan.skipped[0].reason == "It’s RAW already.")
        #expect(RedshiftHealthCompression.plan(suggestions, columns: []).changes.count == 3, "With no columns to go by, every encoding is kept.")
    }

    @Test("Applying writes the encodings through the DDL area's writer, and refuses an interleaved sort key or nothing to change: catches a second copy of the ALTER builder")
    func apply() throws {
        let suggestions = [RedshiftHealthEncodingSuggestion(table: "sales", column: "qtysold", encoding: "zstd")]
        let columns = [RedshiftHealthColumn(name: "qtysold", encoding: "az64")]
        let writer = RedshiftHealthTestWriter()
        let change = try RedshiftHealthCompression.change(applying: suggestions, to: Self.sales, columns: columns, writer: writer)
        #expect(change.statements == ["ALTER TABLE \(Rows.name("public", "sales")) ALTER COLUMN qtysold ENCODE ZSTD"])
        #expect(writer.requests.map { $0.table } == [Self.sales])
        #expect(change.locks.contains("stays available to queries"))
        #expect(change.notes.contains { $0.hasPrefix("If Redshift chooses the table’s encodings") })

        let auto = RedshiftHealthTable(database: "dev", schema: "public", name: "sales", tableID: 1, isAutoEncoded: true)
        let autoChange = try RedshiftHealthCompression.change(applying: suggestions, to: Self.sales, columns: columns, tableInfo: auto, writer: writer)
        #expect(autoChange.notes.contains("Setting a column’s encoding turns the table’s ENCODE AUTO off: Redshift stops choosing its encodings."))

        let interleaved = columns + [RedshiftHealthColumn(name: "b", sortKeyPosition: -2)]
        #expect(throws: DatabaseError.self) {
            try RedshiftHealthCompression.change(applying: suggestions, to: Self.sales, columns: interleaved, writer: writer)
        }
        let same = [RedshiftHealthColumn(name: "qtysold", encoding: "zstd")]
        #expect(throws: DatabaseError.self) { try RedshiftHealthCompression.change(applying: suggestions, to: Self.sales, columns: same, writer: writer) }
        #expect(throws: DatabaseError.self) {
            try RedshiftHealthCompression.change(applying: suggestions, to: Self.sales, columns: columns, writer: RedshiftHealthTestWriter(refuses: true))
        }
    }
}
