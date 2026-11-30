import Foundation
import Testing
@testable import PuggleDBKit

/// SQL Server’s value semantics from canonical text: how cells show, sort, get checked before an edit, and open in an
/// editor.
@Suite("SQL Server value semantics", .timeLimit(.minutes(1)))
struct SQLServerValueSemanticsTests {
    private let values = SQLServerDialect(server: SQLServerServerInfo(majorVersion: 16)).values
    private static let latin = SQLServerValueVectors.collation("0904D00034")

    private func type(_ info: TDSTypeInfo) -> RelationalColumnType { info.columnType }

    private func sorted(_ texts: [String?], _ info: TDSTypeInfo) -> [String?] {
        texts.sorted { values.compare($0, $1, type: type(info)) == .orderedAscending }
    }

    // MARK: Display

    @Test("Cells cut long text with “…” and show line breaks as ⏎, binary cut as hex, JSON on one line, and 0 shows everything: catches a 2 MB value laid into a cell")
    func display() {
        #expect(values.display("one\ntwo", type: type(.nvarchar(50)), limit: 0) == "one⏎two")
        #expect(values.display("abcdef", type: type(.nvarchar(50)), limit: 3) == "abc…")
        #expect(values.display("0x0102030405", type: type(.varbinary(10)), limit: 6) == "0x0102…")
        #expect(values.display("{\n  \"a\": [1,\n 2]\n}", type: type(.json), limit: 0) == "{\"a\": [1, 2]}")
        #expect(values.display("12.3400", type: type(.money), limit: 0) == "12.3400")
        #expect(values.display("POINT (1 2)", type: type(.geography), limit: 0) == "POINT (1 2)")
    }

    // MARK: Order

    @Test("Numbers sort by value with every digit, whatever their scale or exponent, NULLs last: catches 10 sorted before 9")
    func numbers() {
        #expect(sorted(["10", nil, "9", "-1"], .int) == ["-1", "9", "10", nil])
        #expect(values.compare("1.50", "1.5", type: type(.decimal(5, 2))) == .orderedSame)
        #expect(sorted(["99999999999999999999999999999999999999", "1.5", "-0.05"], .decimal(38, 2)) == ["-0.05", "1.5", "99999999999999999999999999999999999999"])
        #expect(sorted(["1E+20", "100", "-2.5", "1E-07"], .float) == ["-2.5", "1E-07", "100", "1E+20"])
        #expect(sorted(["12.3400", "-922337203685477.5808", "0.0001"], .money) == ["-922337203685477.5808", "0.0001", "12.3400"])
        #expect(sorted(["1", "0"], .bit) == ["0", "1"])
    }

    @Test("Dates and times sort by instant, datetimeoffset in UTC whatever its offset: catches +02:00 noon sorted after 11:00 UTC")
    func temporal() {
        #expect(sorted(["2024-12-01", "2024-05-08", "0001-01-01"], .date) == ["0001-01-01", "2024-05-08", "2024-12-01"])
        #expect(sorted(["12:00:00.5", "09:30:00.0000001", "23:59:59"], .time(7)) == ["09:30:00.0000001", "12:00:00.5", "23:59:59"])
        #expect(sorted(["2024-05-08 12:00:00.000", "2024-05-08 09:00:00.997"], .datetime) == ["2024-05-08 09:00:00.997", "2024-05-08 12:00:00.000"])
        #expect(values.compare("2024-05-08 12:00:00 +02:00", "2024-05-08 11:00:00 +00:00", type: type(.datetimeOffset(0))) == .orderedAscending)
        #expect(values.compare("2024-05-09 01:00:00 +14:00", "2024-05-08 12:00:00 -00:00", type: type(.datetimeOffset(0))) == .orderedAscending)
        #expect(values.compare("2024-05-08 10:00:00 +00:00", "2024-05-08 12:00:00 +02:00", type: type(.datetimeOffset(0))) == .orderedSame)
    }

    @Test("GUIDs sort in SQL Server’s byte order, their last group first: catches GUIDs sorted as text")
    func guids() {
        let first = "01000000-0000-0000-0000-000000000000"
        let last = "00000000-0000-0000-0000-000000000001"
        #expect(values.compare(first, last, type: type(.uniqueidentifier)) == .orderedAscending)
        #expect(values.compare("00000000-0000-0000-0100-000000000000", "00000000-0000-0000-0000-010000000000", type: type(.uniqueidentifier)) == .orderedAscending)
        #expect(values.compare("00000000-0001-0000-0000-000000000000", "00000000-0000-0001-0000-000000000000", type: type(.uniqueidentifier)) == .orderedAscending)
        #expect(values.compare("00000001-0000-0000-0000-000000000000", "00000000-0001-0000-0000-000000000000", type: type(.uniqueidentifier)) == .orderedAscending)
        #expect(values.compare("6f9619ff-8b86-d011-b42d-00c04fc964ff", "6F9619FF-8B86-D011-B42D-00C04FC964FF", type: type(.uniqueidentifier)) == .orderedSame)
    }

    @Test("Binary sorts byte by byte, paths depth first, and text by its collation’s flags: catches “B” sorted before “a” in a case-insensitive column")
    func textAndBytes() {
        #expect(sorted(["0x02", "0x0100", "0x01"], .varbinary(10)) == ["0x01", "0x0100", "0x02"])
        #expect(sorted(["/2/", "/1/1/", "/1/", "/1.1/"], .hierarchyid) == ["/1/", "/1/1/", "/1.1/", "/2/"])
        #expect(sorted(["Banana", "apple", "Cherry"], .nvarchar(10, collation: Self.latin)) == ["apple", "Banana", "Cherry"])
        let binary = SQLServerValueVectors.collation("0904000200")
        #expect(sorted(["a", "B", "b"], .nvarchar(10, collation: binary)) == ["B", "a", "b"])
        let caseSensitive = SQLServerValueVectors.collation("0904C00000")
        #expect(values.compare("a", "A", type: type(.nvarchar(10, collation: caseSensitive))) != .orderedSame)
        #expect(values.compare("abc", "ABC", type: RelationalColumnType(name: "nvarchar(10)", category: .text)) != .orderedSame)
        #expect(sorted(["apple", "Banana"], .varchar(10)) == ["apple", "Banana"])
        #expect(sorted(["10", "9", "abc"], .sqlVariant) == ["9", "10", "abc"])
    }

    // MARK: Problems

    @Test("Edits are checked before they’re sent, with the column’s own range, precision and length: catches 300 sent to a tinyint",
          arguments: [("300", TDSTypeInfo.tinyint, "“300” is out of range for tinyint, which holds 0 to 255."), ("12a", .int, "“12a” isn’t a whole number."),
                      ("1234.5", .decimal(5, 2), "“1234.5” is too big for decimal(5,2), which holds up to 3 digits before the decimal point."),
                      ("abc", .float, "“abc” isn’t a number."), ("1e39", .real, "“1e39” is out of range for real."),
                      ("lots", .money, "“lots” isn’t an amount of money."), ("yes", .bit, "“yes” isn’t a bit: write 1 or 0, or true or false."),
                      ("6F9619FF", .uniqueidentifier, "“6F9619FF” isn’t a uniqueidentifier: write 32 hex digits as 8-4-4-4-12, like 6F9619FF-8B86-D011-B42D-00C04FC964FF."),
                      ("0x0A1", .varbinary(10), "That isn’t binary in hex: write 0x and then two hex digits a byte, like 0x0A1B."),
                      ("0x010203", .binary(2), "That’s 3 bytes, but binary(2) holds 2."), ("0x01", .rowversion, "A rowversion is set by the server; it can’t be edited."),
                      ("abcdef", .nvarchar(5), "That’s 6 characters, but nvarchar(5) holds 5."),
                      ("2024-02-30", .date, "“2024-02-30” isn’t a date: February 2024 has 29 days."),
                      ("1700-01-01", .datetime, "“1700-01-01” is out of range for datetime, which holds 1753-01-01 to 9999-12-31 23:59:59.997."),
                      ("2080-01-01", .smalldatetime, "“2080-01-01” is out of range for smalldatetime, which holds 1900-01-01 to 2079-06-06 23:59."),
                      ("{\"a\":", .json, "That isn’t valid JSON: it ends before its brackets close (at character 6)."),
                      ("42", .json, "SQL Server’s json type holds an object or an array: start with { or [."),
                      ("1/2/", .hierarchyid, "“1/2/” isn’t a hierarchyid path: write it like / for the root, /1/ or /1/3.5/-2/."),
                      ("[1, 2]", .vector(3), "That vector has 2 numbers, but the column holds 3.")])
    func problems(_ text: String, _ info: TDSTypeInfo, _ message: String) {
        #expect(values.problem(with: text, for: type(info)) == message)
    }

    @Test("What SQL Server would take passes, even written loosely: catches “ 1 ” refused for an int or $1,234.56 for money",
          arguments: [(" 1 ", TDSTypeInfo.int), ("1.235", .decimal(5, 2)), ("$1,234.56", .money), ("TRUE", .bit), ("1E+20", .float),
                      ("{6F9619FF-8B86-D011-B42D-00C04FC964FF}", .uniqueidentifier), ("0x", .varbinary(10)), ("abcde", .nvarchar(5)), ("2024-05-08T12:35:29", .datetime2(3)),
                      ("12:35", .time(0)), ("2024-05-08 12:00 +05:30", .datetimeOffset(7)), ("[1]", .json), ("POINT (1 2)", .geometry), ("/1/2.5/", .hierarchyid),
                      ("[0.1, 2, -3]", .vector(3)), ("anything", .sqlVariant), ("<a/>", .xml)])
    func passing(_ text: String, _ info: TDSTypeInfo) {
        #expect(values.problem(with: text, for: type(info)) == nil)
    }

    @Test("A varchar column’s code page and byte length are checked when its collation is known: catches 日 written as ? into a Latin column")
    func codePageProblems() {
        let latin = type(.varchar(5, collation: Self.latin))
        #expect(values.problem(with: "日", for: latin) == "“日” can’t be written in code page 1252, the column’s collation; use nvarchar, or a collation that has it.")
        #expect(values.problem(with: "crème", for: latin) == nil)
        let utf8 = type(.varchar(5, collation: SQLServerValueVectors.collation("0904D02400")))
        #expect(values.problem(with: "日本", for: utf8) == "That’s 6 bytes, but varchar(5) holds 5.")
        #expect(values.problem(with: "abcdef", for: RelationalColumnType(name: "varchar(5)", category: .text)) == "That’s 6 characters, but varchar(5) holds 5.")
    }

    @Test("Types the catalog names without a native ID are checked by their name: catches a decimal(5,2) column checked as any decimal")
    func namesOnly() {
        #expect(values.problem(with: "1234.5", for: RelationalColumnType(name: "decimal(5,2)", category: .decimal)) != nil)
        #expect(values.problem(with: "1234.5", for: RelationalColumnType(name: "decimal", category: .decimal)) == nil)
        #expect(values.problem(with: "70000", for: RelationalColumnType(name: "smallint", category: .integer)) != nil)
        #expect(values.problem(with: "POINT (1 100)", for: RelationalColumnType(name: "geography", category: .spatial)) != nil)
    }

    // MARK: Editing

    @Test("The editor starts from JSON indented, XML an element a line, NULL as nothing and the rest as it is: catches minified JSON in the value editor")
    func editingText() {
        #expect(values.editingText(nil, type: type(.nvarchar(5))) == "")
        #expect(values.editingText("{\"a\":[1,2]}", type: type(.json)) == "{\n  \"a\": [\n    1,\n    2\n  ]\n}")
        #expect(values.editingText("<a><b>1</b></a>", type: type(.xml)) == "<a>\n  <b>1</b>\n</a>")
        #expect(values.editingText("{\"a\":1}", type: type(.nvarchar(nil))) == "{\"a\":1}")
    }

    @Test("XML lays out an element a line, keeps an element that holds text exactly as it was, and leaves text it can’t read alone: catches mixed content reflowed",
          arguments: [("<a><b x=\"1>2\">t</b><c/><!--n--></a>", "<a>\n  <b x=\"1>2\">t</b>\n  <c/>\n  <!--n-->\n</a>"),
                      ("<p>Hello <b>world</b></p>", "<p>Hello <b>world</b></p>"), ("<a/><b/>", "<a/>\n<b/>"), ("x<a/>", "x<a/>"),
                      ("<a>\n  <b>1</b>\n</a>", "<a>\n  <b>1</b>\n</a>"), ("<?xml version=\"1.0\"?><a><b/></a>", "<?xml version=\"1.0\"?>\n<a>\n  <b/>\n</a>"),
                      ("<a><![CDATA[x<y]]></a>", "<a><![CDATA[x<y]]></a>"), ("<a><b></a>", "<a><b></a>"), ("<a xml:space=\"preserve\"> <b/> </a>", "<a xml:space=\"preserve\"> <b/> </a>"),
                      ("<r><x:a xmlns:x=\"u\"><x:b/></x:a></r>", "<r>\n  <x:a xmlns:x=\"u\">\n    <x:b/>\n  </x:a>\n</r>"), ("", "")])
    func xmlLayout(_ text: String, _ expected: String) {
        #expect(SQLServerXMLText.laidOut(text) == expected)
    }

    @Test("Binary text turns into bytes and back as 0x and upper-case hex: catches lower-case hex written into a cell")
    func binaryText() {
        #expect(values.bytes(of: "0x0a1B", type: type(.varbinary(10))) == Data([0x0A, 0x1B]))
        #expect(values.bytes(of: "0A1B", type: type(.varbinary(10))) == nil && values.bytes(of: "0x0A1", type: type(.varbinary(10))) == nil)
        #expect(values.text(ofBytes: Data([0x0A, 0x1B, 0xFF]), type: type(.varbinary(10))) == "0x0A1BFF")
        #expect(values.text(ofBytes: Data(), type: type(.varbinary(10))) == "0x")
        #expect(SQLServerDialect(server: nil).values is SQLServerValueSemantics)
    }
}
