import Foundation
import Testing
@testable import PuggleDBKit

/// Redshift's multi-row INSERT statements: sized by their bytes, never past 16 MB, every value in Redshift's literals.
@Suite("Redshift INSERT writer")
struct RedshiftInsertWriterTests {
    private static let table = RedshiftTransferTest.events
    private static let dialect = RedshiftTransferTest.dialect
    private static let idAndNote = [RelationalColumn(name: "id", type: RedshiftTransferTest.bigint), RelationalColumn(name: "note", type: RedshiftTransferTest.varchar)]
    private static let head = "INSERT INTO " + RedshiftTransferTest.name(table) + " (" + RedshiftTransferTest.columns("id", "note") + ") VALUES "

    @Test("Values are Redshift's literals: quotes and backslashes doubled, SUPER through JSON_PARSE, VARBYTE from hex, numbers bare, and NULL for what a row lacks: catches a backslash ending a literal early")
    func literals() throws {
        let columns = [
            RelationalColumn(name: "id", type: RedshiftTransferTest.bigint),
            RelationalColumn(name: "note", type: RedshiftTransferTest.varchar),
            RelationalColumn(name: "doc", type: RedshiftTransferTest.superType),
            RelationalColumn(name: "bytes", type: RedshiftTransferTest.type("varbyte(16)")),
            RelationalColumn(name: "price", type: RedshiftTransferTest.type("numeric(10,2)", .decimal)),
        ]
        let statements = try RedshiftInsertWriter.statements(into: Self.table, columns: columns, rows: [
            ["1", #"it's a \ path"#, #"{"a":"x\"y"}"#, "00ff", "3.50"],
            ["2", nil],
        ], dialect: Self.dialect)
        #expect(statements == ["INSERT INTO " + RedshiftTransferTest.name(Self.table) + " (" + RedshiftTransferTest.columns("id", "note", "doc", "bytes", "price")
            + ") VALUES " + #"(1, 'it''s a \\ path', JSON_PARSE('{"a":"x\\"y"}'), FROM_HEX('00ff'), 3.50), (2, NULL, NULL, NULL, NULL)"#])
    }

    @Test("A statement takes rows until the next would carry it past the budget, counted in bytes: catches a statement past its size, or sized by characters")
    func budget() throws {
        let tuple = "(1, 'ééééé')"
        let rows: [RelationalRow] = Array(repeating: ["1", "ééééé"], count: 5)
        // Room for two rows exactly.
        let two = Self.head.utf8.count + tuple.utf8.count * 2 + 2
        let statements = try RedshiftInsertWriter.statements(into: Self.table, columns: Self.idAndNote, rows: rows, dialect: Self.dialect, budget: two)
        #expect(statements == [Self.head + tuple + ", " + tuple, Self.head + tuple + ", " + tuple, Self.head + tuple])
        #expect(statements.allSatisfy { $0.utf8.count <= two })
        // A byte short of that: one row a statement, though two would fit if characters were counted.
        let one = try RedshiftInsertWriter.statements(into: Self.table, columns: Self.idAndNote, rows: rows, dialect: Self.dialect, budget: two - 1)
        #expect(one == Array(repeating: Self.head + tuple, count: 5))
    }

    @Test("A statement holds at most the rows asked for, whatever its size")
    func maxRows() throws {
        let rows: [RelationalRow] = (1...7).map { ["\($0)", "x"] }
        let statements = try RedshiftInsertWriter.statements(into: Self.table, columns: Self.idAndNote, rows: rows, dialect: Self.dialect, maxRows: 3)
        #expect(statements == [
            Self.head + "(1, 'x'), (2, 'x'), (3, 'x')",
            Self.head + "(4, 'x'), (5, 'x'), (6, 'x')",
            Self.head + "(7, 'x')",
        ])
    }

    @Test("A row too big for the budget gets a statement of its own, and one that alone makes 16 MB is refused while the writer goes on: catches a statement Redshift refuses ending the whole import")
    func bigRows() throws {
        var writer = RedshiftInsertWriter(into: Self.table, columns: Self.idAndNote, dialect: Self.dialect, budget: 100)
        #expect(try writer.add(["1", "a"]) == nil)
        let wide = String(repeating: "w", count: 200)
        #expect(try writer.add(["2", wide]) == Self.head + "(1, 'a')")
        #expect(try writer.add(["3", "c"]) == Self.head + "(2, '\(wide)')")
        let huge = String(repeating: "h", count: RedshiftInsertWriter.maxStatementBytes)
        let error = try #require(throws: TransferError.self) { _ = try writer.add(["4", huge]) }
        #expect(error.message.hasSuffix("and Amazon Redshift takes at most 16 MB in one statement."))
        #expect(!writer.isEmpty)
        #expect(writer.finish() == Self.head + "(3, 'c')")
        #expect(writer.finish() == nil && writer.isEmpty)
    }

    @Test("Rows of a megabyte each go in three to a statement, each statement within the 4 MB budget")
    func defaultBudget() throws {
        let megabyte = String(repeating: "m", count: 1 << 20)
        let rows: [RelationalRow] = (1...10).map { ["\($0)", megabyte] }
        let statements = try RedshiftInsertWriter.statements(into: Self.table, columns: Self.idAndNote, rows: rows, dialect: Self.dialect)
        #expect(statements.count == 4)
        #expect(statements.allSatisfy { $0.utf8.count <= RedshiftInsertWriter.defaultBudget })
        #expect(statements.map { $0.components(separatedBy: "'), (").count }.reduce(0, +) == 10)
    }

    @Test("A row shorter than the columns is NULL in the rest")
    func shortRow() {
        let writer = RedshiftInsertWriter(into: Self.table, columns: Self.idAndNote, dialect: Self.dialect)
        #expect(writer.tuple(["5"]) == "(5, NULL)")
        #expect(writer.tuple([]) == "(NULL, NULL)")
    }
}
