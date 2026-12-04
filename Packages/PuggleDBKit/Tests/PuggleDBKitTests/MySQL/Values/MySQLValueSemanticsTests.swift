import Foundation
import Testing
@testable import PuggleDBKit

/// How MySQL’s values show, sort, check and edit, from their canonical text.
@Suite("MySQL value semantics", .timeLimit(.minutes(1)))
struct MySQLValueSemanticsTests {
    private typealias V = MySQLValueVectors
    private let values = MySQLValueSemantics(server: nil)

    // MARK: Display

    @Test("Cells cut long text with …, show line breaks as ⏎, JSON on one line, and leave hex unreflowed: catches a cut value that looks whole")
    func display() {
        #expect(values.display("multi\nline", type: V.type("text"), limit: 0) == "multi⏎line")
        #expect(values.display("abcdef", type: V.type("varchar(10)"), limit: 3) == "abc…")
        #expect(values.display("0x00FF10", type: V.type("blob"), limit: 4) == "0x00…")
        #expect(values.display("{\n  \"a\": 1\n}", type: V.type("json"), limit: 0) == "{\"a\": 1}")
        #expect(values.display("🇯🇵🇺🇸", type: V.type("text"), limit: 1) == "🇯🇵…")
        #expect(MySQLDialect(server: nil).values.display("x", type: V.type("text"), limit: 0) == "x")
    }

    // MARK: Order

    @Test("Numbers sort by value with every digit, BIGINT UNSIGNED and DECIMAL included, NULLs last: catches 18446744073709551615 sorting below 9 as text")
    func numbers() {
        let ints = ["18446744073709551615", "9", "-9223372036854775808", "00042", "0"]
        #expect(ints.sorted { values.compare($0, $1, type: V.type("bigint unsigned")) == .orderedAscending }
            == ["-9223372036854775808", "0", "9", "00042", "18446744073709551615"])
        #expect(values.compare("1.50", "1.5", type: V.type("decimal(5,2)")) != .orderedSame)
        #expect(values.compare("-0.05", "0.05", type: V.type("decimal(5,2)")) == .orderedAscending)
        #expect(values.compare("1e20", "100000000000000", type: V.type("double")) == .orderedDescending)
        #expect(values.compare("0.1", "1e-16", type: V.type("float")) == .orderedDescending)
        #expect(values.compare(nil, "1", type: V.type("int")) == .orderedDescending)
        #expect(values.compare("1", nil, type: V.type("int")) == .orderedAscending)
        #expect(values.compare(nil, nil, type: V.type("int")) == .orderedSame)
        #expect(values.compare("abc", "5", type: V.type("int")) == .orderedDescending)
        #expect(values.compare("0101", "110", type: V.type("bit(4)")) == .orderedAscending)
        #expect(values.compare("1901", "0000", type: V.type("year")) == .orderedDescending)
    }

    @Test("Dates and times sort by when they are, zero dates first, and TIME by its signed length: catches -838:59:59 sorting after 00:00:00")
    func temporal() {
        let dates = ["2024-05-08 12:00:00", "0000-00-00 00:00:00", "2024-05-08 09:30:00.5", "1999-12-31 23:59:59"]
        #expect(dates.sorted { values.compare($0, $1, type: V.type("datetime(1)")) == .orderedAscending }
            == ["0000-00-00 00:00:00", "1999-12-31 23:59:59", "2024-05-08 09:30:00.5", "2024-05-08 12:00:00"])
        let times = ["100:00:00", "-01:00:00", "00:00:00", "-838:59:59", "-00:00:00.50", "23:59:59"]
        #expect(times.sorted { values.compare($0, $1, type: V.type("time(2)")) == .orderedAscending }
            == ["-838:59:59", "-01:00:00", "-00:00:00.50", "00:00:00", "23:59:59", "100:00:00"])
        #expect(values.compare("2024-00-00", "2023-12-31", type: V.type("date")) == .orderedDescending)
    }

    @Test("ENUM sorts by its labels’ order and SET by its members’ bits when the type names them: catches ENUM('c','a','b') sorted alphabetically")
    func labels() {
        let enumeration = V.type("enum('c','a','b')")
        #expect(["a", "b", "c", ""].sorted { values.compare($0, $1, type: enumeration) == .orderedAscending } == ["", "c", "a", "b"])
        let set = V.type("set('x','y','z')")
        #expect(["z", "x,y", "y", "x", ""].sorted { values.compare($0, $1, type: set) == .orderedAscending } == ["", "x", "y", "x,y", "z"])
        let wire = MySQLValueCodec.columnType(for: V.text(.string, length: 4, flags: [.enumeration]))
        #expect(values.compare("a", "b", type: wire) == .orderedAscending)
    }

    @Test("Text sorts by its collation as far as its name tells: binary by code point, _ci ignoring case, _ai ignoring accents, PAD SPACE ignoring trailing spaces: catches B sorting before a in utf8mb4_0900_ai_ci")
    func text() {
        let defaultCollation = V.type("varchar(10)")
        #expect(values.compare("B", "a", type: defaultCollation) == .orderedDescending)
        #expect(values.compare("é", "f", type: defaultCollation) == .orderedAscending)
        #expect(values.compare("a", "A", type: defaultCollation) != .orderedSame)
        let binary = V.type("varchar(10)", collation: "utf8mb4_bin")
        #expect(values.compare("B", "a", type: binary) == .orderedAscending)
        let wireBinary = MySQLValueCodec.columnType(for: V.text(flags: [.binary]))
        #expect(values.compare("B", "a", type: wireBinary) == .orderedAscending)
        let caseSensitive = V.type("varchar(10)", collation: "utf8mb4_0900_as_cs")
        #expect(values.compare("B", "a", type: caseSensitive) == .orderedDescending)
        #expect(values.compare("é", "e", type: caseSensitive) == .orderedDescending)
        let padded = V.type("varchar(10)", collation: "utf8mb4_general_ci")
        #expect(["a ", "a", "B"].sorted { values.compare($0, $1, type: padded) == .orderedAscending } == ["a", "a ", "B"])
        #expect(values.compare("0x0A", "0x0A00", type: V.type("blob")) == .orderedAscending)
        #expect(values.compare("0xFF", "0x0A00", type: V.type("blob")) == .orderedDescending)
    }

    // MARK: Checks

    /// Types, text they refuse, and text they take.
    static let checks: [(String, [String], [String])] = [
        ("tinyint", ["128", "-129", "1.5", "abc", ""], ["127", "-128", " 5 ", "+1"]),
        ("tinyint unsigned", ["-1", "256"], ["0", "255"]),
        ("tinyint(1)", ["true"], ["1", "0", "-5"]),
        ("smallint", ["32768"], ["-32768"]), ("mediumint unsigned", ["16777216"], ["16777215"]), ("int", ["2147483648"], ["-2147483648"]),
        ("bigint", ["9223372036854775808"], ["-9223372036854775808"]), ("bigint unsigned", ["18446744073709551616", "-1"], ["18446744073709551615"]),
        ("year", ["1900", "2156", "100", "-1", "20a4"], ["1901", "2155", "0", "0000", "99", "1"]),
        ("decimal(5,2)", ["1000", "-1000", "abc", "NaN", "1e3"], ["999.99", "-999.99", "999.994", "1.5e2", "0.001"]),
        ("decimal(5,2) unsigned", ["-1"], ["0", "-0.001"]),
        ("float", ["3.5e38", "abc", "inf"], ["3.4e38", "-1.5", "1e-45"]), ("double", ["1e400", "NaN"], ["1.7976931348623157e308", "-0"]),
        ("float(7,4)", ["1000", "-1000"], ["999.9999", "-12.5"]), ("double unsigned", ["-1"], ["0"]),
        ("bit(4)", ["10000", "012", "2", ""], ["1111", "0", "b'101'", "00001"]),
        ("date", ["2024-02-30", "2023-02-29", "2024-13-01", "May 8", "24-05-08", ""], ["2024-02-29", "0000-00-00", "2024-00-00", "2024/5/8", "2024-05-08 12:00:00"]),
        ("datetime(6)", ["2024-05-08 24:00:00", "2024-05-08 12:00:60", "2024-05-08 12:00:00+15:00"],
         ["2024-05-08 23:59:59.999999", "2024-05-08T12:00:00", "2024-05-08 12:00:00+05:30", "2024-05-08", "0000-00-00 00:00:00"]),
        ("timestamp", ["1969-12-31 23:59:59", "2038-01-20 00:00:00", "2024-00-01 00:00:00"], ["1970-01-01 00:00:01", "2038-01-19 03:14:07", "0000-00-00 00:00:00"]),
        ("time(6)", ["839:00:00", "838:59:59.000001", "-839:00:00", "12:60:00", "noon"], ["838:59:59", "-838:59:59.000000", "100:00", "34 22:59:59", "00:00:00.5"]),
        ("char(3)", ["abcd"], ["abc", "日本語", "🐶🐶🐶"]), ("varchar(2)", ["abc"], ["é🐶", ""]),
        ("tinytext", [String(repeating: "é", count: 128)], [String(repeating: "é", count: 127)]),
        ("binary(2)", ["0x010203", "abc", "0x0"], ["0x0102", "0x"]), ("varbinary(2)", ["0x010203"], ["0xFFFF"]),
        ("enum('a','b')", ["c", "a,b"], ["a", "B", "b  ", "á"]), ("set('x','y')", ["w", "x,w"], ["", "x", "y,x", "X"]),
        ("json", ["{", "{'a': 1}", "[1,]"], ["{\"a\": 1}", "1", "\"s\"", "null", "[]"]),
        ("geometry", ["POINT(1)", "nope"], ["POINT(1 2)", "SRID=4326;POINT(10 20)"]),
        ("vector(2)", ["[1,2,3]", "[\"a\"]", "1"], ["[1,2.5]", "[]"]),
    ]

    @Test("problem refuses what a column can’t hold, with a sentence, and allows what it can: catches 300 let into a TINYINT for the server to clamp",
          arguments: checks)
    func problems(_ typeName: String, _ refused: [String], _ taken: [String]) {
        let type = V.type(typeName)
        for text in refused { #expect(values.problem(with: text, for: type) != nil, "\(typeName) refuses \(text)") }
        for text in taken { #expect(values.problem(with: text, for: type) == nil, "\(typeName) takes \(text): \(values.problem(with: text, for: type) ?? "")") }
    }

    @Test("A TIME with any count of hours is checked, sorted and sent, however many digits it has: catches a cell or a CSV’s 9999999999999999:00:00 crashing the app",
          arguments: ["9999999999999999:00:00", "-9999999999999999:59:59.999999", "9223372036854775807:00:00", "34 9223372036854775807:00:00", "1 9223372036854775800:00:00",
                      "99999999999999999999999999999999:00", "2562047788015216:00:00"])
    func hugeTimes(_ text: String) throws {
        let type = V.type("time(6)")
        #expect(values.problem(with: text, for: type) == "“\(text)” is out of range for time, which holds -838:59:59 to 838:59:59.")
        let isNegative = text.hasPrefix("-")
        #expect(values.compare(text, "838:59:59", type: type) == (isNegative ? .orderedAscending : .orderedDescending))
        #expect(values.compare("-838:59:59", text, type: type) == (isNegative ? .orderedDescending : .orderedAscending))
        // Sent all the same, it’s still past the server’s range: more than 34 days.
        let sent = try #require(try MySQLValueCodec.encodeParameter(text, type: type, spatialSystems: .builtIn).data)
        #expect(sent.count >= 9 && sent[0] >= 8 && sent[1] == (isNegative ? 1 : 0))
        #expect(UInt32(sent[2]) | UInt32(sent[3]) << 8 | UInt32(sent[4]) << 16 | UInt32(sent[5]) << 24 > 34)
        #expect(MySQLTemporalText.dateTime("2024-05-08 " + text) == nil)
    }

    @Test("Character sets and their characters are checked for catalog types, and lengths count characters or bytes as MySQL does: catches 日本 let into latin1")
    func characterSetProblems() {
        let latin1 = V.type("varchar(10)", collation: "latin1_swedish_ci")
        #expect(values.problem(with: "日本", for: latin1) == "“日” isn’t in latin1, the column’s character set.")
        #expect(values.problem(with: "Crème €", for: latin1) == nil)
        #expect(values.problem(with: "🐶", for: V.type("varchar(10)", collation: "utf8mb3_general_ci")) != nil)
        #expect(values.problem(with: "🐶", for: V.type("varchar(10)")) == nil)
        #expect(values.problem(with: "ïï", for: V.type("tinytext", collation: "latin1_swedish_ci")) == nil)
        #expect(values.problem(with: String(repeating: "ï", count: 200), for: V.type("tinytext", collation: "latin1_swedish_ci")) == nil)
        #expect(values.problem(with: String(repeating: "ï", count: 200), for: V.type("tinytext")) == "That’s 400 bytes, but tinytext holds 255.")
        #expect(values.problem(with: "B", for: V.type("enum('a','b')", collation: "utf8mb4_bin")) != nil)
        #expect(values.problem(with: "á", for: V.type("enum('a','b')", collation: "utf8mb4_0900_as_ci")) != nil)
        #expect(values.problem(with: "A", for: V.type("enum('a','b')", collation: "utf8mb4_0900_as_ci")) == nil)
        #expect(values.problem(with: "A", for: V.type("enum('a','b')", collation: "utf8mb4_0900_as_cs")) != nil)
        // Result columns arrive converted to utf8mb4, so only the type’s length is known.
        let wire = MySQLValueCodec.columnType(for: V.text(length: 8))
        #expect(values.problem(with: "日本", for: wire) == nil)
        #expect(values.problem(with: "abc", for: wire) == "That’s 3 characters, but varchar(2) holds 2.")
    }

    @Test("problem’s sentences name the type and its range: catches a refusal that doesn’t say what would fit")
    func sentences() {
        #expect(values.problem(with: "300", for: V.type("tinyint")) == "“300” is out of range for tinyint, which holds -128 to 127.")
        #expect(values.problem(with: "1000", for: V.type("decimal(5,2)")) == "“1000” is out of range for decimal(5,2), which holds -999.99 to 999.99.")
        #expect(values.problem(with: "c", for: V.type("enum('a','b')")) == "“c” isn’t one of the labels: a, b.")
        #expect(values.problem(with: "2024-02-30", for: V.type("date")) == "“2024-02-30” isn’t a date: write it as YYYY-MM-DD, like 2024-05-08.")
        #expect(values.problem(with: "10000", for: V.type("bit(4)")) == "“10000” takes 5 bits, but bit(4) holds 4.")
        #expect(values.problem(with: "0x010203", for: V.type("binary(2)")) == "That’s 3 bytes, but binary(2) holds 2.")
        #expect(values.problem(with: "{", for: V.type("json"))?.hasPrefix("That isn’t valid JSON:") == true)
    }

    @Test("Another kind’s types are checked by category, and names PuggleDB doesn’t know aren’t checked: catches a boolean refusing true")
    func otherKinds() {
        let boolean = RelationalColumnType(name: "boolean", category: .boolean)
        #expect(values.problem(with: "true", for: boolean) == nil && values.problem(with: "maybe", for: boolean) != nil)
        #expect(values.problem(with: "anything", for: RelationalColumnType(name: "mystery", category: .other)) == nil)
        #expect(values.problem(with: "anything", for: RelationalColumnType(name: "null", category: .other, nativeID: "mysql:6,160,63,0,0")) == nil)
    }

    // MARK: Editing

    @Test("Editors start from JSON laid out and everything else as it is, NULL as empty: catches JSON edited on one long line")
    func editingText() {
        #expect(values.editingText(#"{"a": 1, "b": [1, 2]}"#, type: V.type("json")) == "{\n  \"a\": 1,\n  \"b\": [\n    1,\n    2\n  ]\n}")
        #expect(values.editingText("x\ny", type: V.type("text")) == "x\ny")
        #expect(values.editingText(nil, type: V.type("int")) == "")
    }

    @Test("Binary values turn into bytes and back as 0x and upper-case hex: catches a loaded file shown as lower-case or unprefixed hex")
    func bytes() {
        #expect(values.bytes(of: "0x0aFF", type: V.type("blob")) == Data([0x0A, 0xFF]))
        #expect(values.bytes(of: "0x", type: V.type("blob")) == Data())
        #expect(values.bytes(of: "0aff", type: V.type("blob")) == nil)
        #expect(values.text(ofBytes: Data([0x0A, 0xFF]), type: V.type("blob")) == "0x0AFF")
        #expect(values.text(ofBytes: Data(), type: V.type("blob")) == "0x")
    }
}
