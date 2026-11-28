import Foundation
import Testing
@testable import PuggleDBKit

/// Rows copied as CSV, TSV, JSON, SQL, Markdown and HTML.
@Suite("PostgreSQL rows as text")
struct PGRowsTextTests {
    static let columns = [
        PGColumn(name: "id", typeOID: PGTypeOID.int4), PGColumn(name: "name", typeOID: PGTypeOID.text),
        PGColumn(name: "price", typeOID: PGTypeOID.numeric), PGColumn(name: "paid", typeOID: PGTypeOID.bool),
        PGColumn(name: "data", typeOID: PGTypeOID.jsonb), PGColumn(name: "ratio", typeOID: PGTypeOID.float8),
    ]
    static let rows: [PGRow] = [
        ["1", "Ann, \"A\" | B", "9.50", "t", #"{"a": [1, {"b": null}], "c": "x"}"#, "NaN"],
        ["2", "", nil, "f", nil, "1e+20"],
        ["3", "line\nbreak <b>&</b>", "-0.5", nil, "[]", "-Infinity"],
    ]

    private static func text(_ format: PGRowsText.Format, header: Bool = true) -> String {
        PGRowsText.text(columns: columns, rows: rows, format: format, table: PGRelationRef(database: "d", schema: "public", name: "Items"), includesHeader: header)
    }

    @Test("CSV as RFC 4180 has it: CRLF, quotes where a cell needs them, NULL empty and an empty string quoted")
    func csv() {
        #expect(Self.text(.csv) == [
            "id,name,price,paid,data,ratio",
            #"1,"Ann, ""A"" | B",9.50,t,"{""a"": [1, {""b"": null}], ""c"": ""x""}",NaN"#,
            #"2,"",,f,,1e+20"#,
            "3,\"line\nbreak <b>&</b>\",-0.5,,[],-Infinity",
        ].joined(separator: "\r\n"))
        #expect(!Self.text(.csv, header: false).hasPrefix("id,"))
    }

    @Test("TSV: tabs and LF, quoting cells that hold a tab, a quote or a line break")
    func tsv() {
        let rows: [PGRow] = [["1", "a\tb", "\"q\"", nil, "plain", "x"]]
        #expect(PGRowsText.text(columns: Self.columns, rows: rows, format: .tsv) == "id\tname\tprice\tpaid\tdata\tratio\n1\t\"a\tb\"\t\"\"\"q\"\"\"\t\tplain\tx")
    }

    @Test("JSON: numbers and booleans as such, json embedded and indented, NULL as null, the rest strings")
    func json() throws {
        let text = Self.text(.json)
        #expect(text.hasPrefix("[\n  {\n    \"id\": 1,\n    \"name\": \"Ann, \\\"A\\\" | B\",\n    \"price\": 9.50,\n    \"paid\": true,\n    \"data\": {\n      \"a\": [\n        1,\n"))
        let parsed = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]])
        #expect(parsed.count == 3)
        #expect(parsed[0]["id"] as? Int == 1)
        #expect(parsed[0]["ratio"] as? String == "NaN")
        #expect((parsed[0]["data"] as? [String: Any])?["c"] as? String == "x")
        #expect(parsed[1]["name"] as? String == "")
        #expect(parsed[1]["price"] is NSNull && parsed[1]["data"] is NSNull)
        #expect(parsed[1]["paid"] as? Bool == false)
        #expect(parsed[1]["ratio"] as? Double == 1e20)
        #expect(parsed[2]["name"] as? String == "line\nbreak <b>&</b>")
        #expect((parsed[2]["data"] as? [Any])?.isEmpty == true)
        #expect(PGRowsText.text(columns: Self.columns, rows: [], format: .json) == "[]")
        // Columns of the same name get keys of their own.
        let twice = PGRowsText.text(columns: [PGColumn(name: "id", typeOID: PGTypeOID.int4), PGColumn(name: "id", typeOID: PGTypeOID.int8)],
                                    rows: [["1", "2"]], format: .json)
        #expect(twice == "[\n  {\n    \"id\": 1,\n    \"id_2\": 2\n  }\n]")
    }

    @Test("Types known only by name still write as numbers, booleans and JSON")
    func typesByName() {
        let columns = [PGColumn(name: "a", typeOID: 99_999, typeName: "numeric(10,2)"), PGColumn(name: "b", typeOID: 99_998, typeName: "boolean"),
                       PGColumn(name: "c", typeOID: 99_997, typeName: "json"), PGColumn(name: "d", typeOID: 99_996, typeName: "public.mood")]
        #expect(PGRowsText.text(columns: columns, rows: [["1.5", "t", "{}", "ok"]], format: .json)
                    == "[\n  {\n    \"a\": 1.5,\n    \"b\": true,\n    \"c\": {},\n    \"d\": \"ok\"\n  }\n]")
    }

    @Test("SQL: an INSERT per row, numbers and booleans bare, the rest string literals")
    func sql() {
        #expect(Self.text(.sqlInsert).components(separatedBy: "\n").first ==
                    #"INSERT INTO public."Items" (id, name, price, paid, data, ratio) VALUES (1, 'Ann, "A" | B', 9.50, true, '{"a": [1, {"b": null}], "c": "x"}', 'NaN');"#)
        #expect(Self.text(.sqlInsert).contains("VALUES (2, '', NULL, false, NULL, 1e+20);"))
        #expect(PGRowsText.text(columns: [PGColumn(name: "x", typeOID: PGTypeOID.text)], rows: [["it's"]], format: .sqlInsert)
                    == "INSERT INTO my_table (x) VALUES ('it''s');")
    }

    @Test("Markdown: pipes escaped, line breaks as <br>, numbers aligned right, NULL as NULL")
    func markdown() {
        #expect(Self.text(.markdown).components(separatedBy: "\n").prefix(3) == [
            "| id | name | price | paid | data | ratio |",
            "| ---: | --- | ---: | --- | --- | ---: |",
            #"| 1 | Ann, "A" \| B | 9.50 | t | {"a": [1, {"b": null}], "c": "x"} | NaN |"#,
        ])
        #expect(Self.text(.markdown).contains("| 3 | line<br>break <b>&</b> | -0.5 | NULL | [] | -Infinity |"))
    }

    @Test("HTML: a table with its text escaped")
    func html() {
        let text = Self.text(.html)
        #expect(text.hasPrefix("<table>\n  <thead>\n    <tr><th>id</th><th>name</th>"))
        #expect(text.contains("<td>Ann, &quot;A&quot; | B</td>"))
        #expect(text.contains("<td>line<br>break &lt;b&gt;&amp;&lt;/b&gt;</td><td>-0.5</td><td>NULL</td>"))
        #expect(!Self.text(.html, header: false).contains("<thead>"))
        #expect(text.hasSuffix("  </tbody>\n</table>"))
    }

    @Test("JSON text is indented without touching its strings and numbers, and text that isn't JSON is left alone")
    func indenting() {
        #expect(JSONIndenter.indented(#"{"a":[1.50,"x, y",{}],"b":{"c":null}}"#, level: 0) == """
        {
          "a": [
            1.50,
            "x, y",
            {}
          ],
          "b": {
            "c": null
          }
        }
        """)
        #expect(JSONIndenter.indented(#""just a string""#, level: 3) == #""just a string""#)
        #expect(JSONIndenter.indented("{\"a\": 1", level: 0) == nil)
        #expect(JSONIndenter.indented("[1,]", level: 0) == nil)
    }
}
