import Foundation
import Testing
@testable import PuggleDBKit

/// Table Health's changes written by the DDL area's in-place builders.
@Suite("Redshift DDL health changes")
struct RedshiftDDLHealthAlterTests {
    let orders = RelationalObjectRef(database: "dev", schema: "sales", name: "Orders")

    @Test("Each of Table Health's changes is one ALTER TABLE, in the order given, with names quoted as they need")
    func eachChange() {
        let writer: any RedshiftHealthAlterWriting = RedshiftDialect()
        #expect(writer.statements(altering: orders, with: [.distributionKey("customer_id"), .sortKey(["order_date", "Region"], interleaved: false)]) == [
            "ALTER TABLE sales.\"Orders\" ALTER DISTSTYLE KEY DISTKEY customer_id",
            "ALTER TABLE sales.\"Orders\" ALTER COMPOUND SORTKEY (order_date, \"Region\")",
        ])
        #expect(writer.statements(altering: orders, with: [.distributionStyle(.even), .distributionStyle(.all), .distributionStyle(nil)]) == [
            "ALTER TABLE sales.\"Orders\" ALTER DISTSTYLE EVEN",
            "ALTER TABLE sales.\"Orders\" ALTER DISTSTYLE ALL",
            "ALTER TABLE sales.\"Orders\" ALTER DISTSTYLE AUTO",
        ])
        #expect(writer.statements(altering: orders, with: [.sortKeyAuto, .sortKeyNone, .encodeAuto]) == [
            "ALTER TABLE sales.\"Orders\" ALTER SORTKEY AUTO",
            "ALTER TABLE sales.\"Orders\" ALTER SORTKEY NONE",
            "ALTER TABLE sales.\"Orders\" ALTER ENCODE AUTO",
        ])
        #expect(writer.statements(altering: orders, with: [.encoding(column: "qtysold", encoding: "AZ64"), .encoding(column: "note", encoding: "zstd")]) == [
            "ALTER TABLE sales.\"Orders\" ALTER COLUMN qtysold ENCODE AZ64",
            "ALTER TABLE sales.\"Orders\" ALTER COLUMN note ENCODE ZSTD",
        ])
    }

    @Test("Changes that can't be made in place make nothing, so Table Health can say so")
    func refusals() {
        let writer = RedshiftDialect()
        #expect(writer.statements(altering: orders, with: [.encodeAuto, .sortKey(["region"], interleaved: true)]).isEmpty)
        #expect(writer.statements(altering: orders, with: [.distributionStyle(.key)]).isEmpty)
        #expect(writer.statements(altering: orders, with: [.sortKey([], interleaved: false)]).isEmpty)
        #expect(writer.statements(altering: orders, with: [.encoding(column: "note", encoding: "ZSTD; DROP TABLE x")]).isEmpty)
        #expect(writer.statements(altering: orders, with: []).isEmpty)
    }
}
