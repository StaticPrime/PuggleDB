import Foundation
import Testing
@testable import PuggleDBKit

/// SQLite's values in the grids: how they show, sort, are checked and edited, JSONB read back as JSON, and literals
/// written by column type, the last two against a real database.
@Suite("SQLite values")
struct SQLiteValueTests {
    let values = SQLiteValueSemantics()
    let integer = SQLiteValueModel.columnType(declared: "INTEGER")
    let text = SQLiteValueModel.columnType(declared: "TEXT")
    let blob = SQLiteValueModel.columnType(declared: "BLOB")
    let none = SQLiteValueModel.columnType(declared: "")
    let boolean = SQLiteValueModel.columnType(declared: "BOOLEAN")
    let json = SQLiteValueModel.columnType(declared: "JSON")
    let jsonb = SQLiteValueModel.columnType(declared: "JSONB")

    @Test("Cells show text cut with line breaks marked, blobs as hex, JSON on one line")
    func display() {
        #expect(values.display("one\ntwo", type: text, limit: 0) == "one⏎two")
        #expect(values.display("abcdef", type: text, limit: 3) == "abc…")
        #expect(values.display("0x00FF", type: blob, limit: 0) == "0x00FF")
        #expect(values.display("{\n  \"a\": 1\n}", type: json, limit: 0) == "{\"a\": 1}")
        #expect(values.editingText("{\"a\":[1,2]}", type: json) == "{\n  \"a\": [\n    1,\n    2\n  ]\n}")
        #expect(values.editingText(nil, type: text).isEmpty)
        #expect(values.bytes(of: "0x00ff", type: blob) == Data([0, 255]) && values.bytes(of: "00ff", type: blob) == nil)
        #expect(values.text(ofBytes: Data([0xAB, 0x01]), type: blob) == "0xAB01")
    }

    @Test("Values sort as SQLite sorts them: numbers, then text by code point, then blobs; NULLs last")
    func order() {
        let mixed: [String?] = [nil, "0x01", "b", "10", "9", "B", "2.5", "-inf"]
        #expect(mixed.sorted { values.compare($0, $1, type: none) == .orderedAscending } == ["-inf", "2.5", "9", "10", "B", "b", "0x01", nil])
        #expect(values.compare("10", "9", type: text) == .orderedAscending && values.compare("10", "9", type: integer) == .orderedDescending)
        #expect(values.compare("1", "1.0", type: integer) == .orderedSame && values.compare("a", nil, type: text) == .orderedAscending)
        #expect(values.compare("0x0102", "0x01", type: blob) == .orderedDescending)
    }

    @Test("Only what SQLite would surely store wrong is refused before it's sent")
    func problems() {
        #expect(values.problem(with: "abc", for: integer) == nil && values.problem(with: "anything", for: blob) == nil)
        #expect(values.problem(with: "0xABC", for: blob) != nil && values.problem(with: "0xAB", for: blob) == nil)
        #expect(values.problem(with: "maybe", for: boolean) != nil && values.problem(with: "TRUE", for: boolean) == nil)
        #expect(values.problem(with: "2", for: boolean) == nil)
    }

    @Test("Literals by type: numbers bare, booleans 1 and 0, blobs X'…', JSONB through jsonb(), text quoted")
    func literals() {
        let dialect = SQLiteDialect()
        #expect(dialect.typedLiteral(nil, type: integer) == "NULL")
        #expect(dialect.typedLiteral("42", type: integer) == "42" && dialect.typedLiteral("4 2", type: integer) == "'4 2'")
        #expect(dialect.typedLiteral("inf", type: SQLiteValueModel.columnType(declared: "REAL")) == "9e999")
        #expect(dialect.typedLiteral(".5", type: SQLiteValueModel.columnType(declared: "REAL")) == "0.5")
        #expect(dialect.typedLiteral("true", type: boolean) == "1" && dialect.typedLiteral("0", type: boolean) == "0")
        #expect(dialect.typedLiteral("0x00ff", type: blob) == "X'00FF'" && dialect.typedLiteral("plain", type: blob) == "'plain'")
        #expect(dialect.typedLiteral("{\"a\":1}", type: jsonb) == "jsonb('{\"a\":1}')")
        #expect(dialect.typedLiteral("it's", type: text) == "'it''s'" && dialect.typedLiteral("a\u{0}b", type: text) == "('a' || char(0) || 'b')")
        #expect(dialect.quoteIdentifier("order") == "\"order\"" && dialect.quoteIdentifier("orders") == "orders")
        #expect(dialect.qualifiedName(RelationalObjectRef(database: "main", schema: "", name: "Order Lines")) == "main.\"Order Lines\"")
    }

    @Test("JSONB reads back as the JSON SQLite writes for it, JSON5 included")
    func jsonbFromSQLite() async throws {
        let folder = try SQLiteTestFolder()
        defer { folder.remove() }
        let session = try await SQLiteConnector().open(try await SQLiteConnector().createDatabase(at: folder.file("json.sqlite")))
        let documents = [#"{"a":[1,2.5,"x\ny",true,false,null],"b":{},"c":"é\u0001"}"#, #"{k:0x1F,'q':'it\'s',f:.5,g:5.,n:-Infinity,s:"\x41"}"#,
                         "[]", "\"just text\"", "12345678901234567890", "[[[[1]]]]"]
        for document in documents {
            let result = try await session.query("SELECT jsonb(?1), json(jsonb(?1))", parameters: [RelationalParameter(value: document)], in: "main")
            let row = try #require(result.rows.first)
            let bytes = try #require(row[0].flatMap(SQLiteValueModel.bytes(ofHex:)))
            #expect(SQLiteJSONB.text(bytes) == row[1], "\(document)")
            #expect(values.display(try #require(row[0]), type: jsonb, limit: 0) == row[1])
        }
        #expect(SQLiteJSONB.text([0x0B, 0x00]) == nil && SQLiteJSONB.text([]) == nil)

        // Each literal stores what its column's type expects.
        _ = try await session.execute("CREATE TABLE typed (i INTEGER, b BOOLEAN, x BLOB, j JSONB, t TEXT)", in: "main")
        let dialect = SQLiteDialect()
        let literals = [dialect.typedLiteral("7", type: integer), dialect.typedLiteral("true", type: boolean), dialect.typedLiteral("0x0102", type: blob),
                        dialect.typedLiteral("{\"a\":1}", type: jsonb), dialect.typedLiteral("0x41", type: text)]
        _ = try await session.execute("INSERT INTO typed VALUES (" + literals.joined(separator: ", ") + ")", in: "main")
        let stored = try await session.query("SELECT typeof(i), b, typeof(x), json(j), t FROM typed", in: "main")
        #expect(stored.rows == [["integer", "1", "blob", "{\"a\":1}", "0x41"]])
        await session.disconnect()
    }
}
