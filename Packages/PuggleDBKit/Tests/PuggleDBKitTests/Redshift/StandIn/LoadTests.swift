import Foundation
import os
import Testing
@testable import PuggleDBKit
@testable import RedshiftStandIn

// The local Redshift stand-in's COPY and UNLOAD without a server: their options, how COPY reads load files and converts
// their values, how UNLOAD writes files, and the whole of both against a scripted server. Each test names the page of
// Redshift's Database Developer Guide (docs.aws.amazon.com/redshift/latest/dg/…) it follows.

/// Shared pieces of the loader's tests.
enum RedshiftStandInLoadTestSupport {
    static let copyRole = "arn:aws:iam::123456789012:role/puggledb-copy"
    static let samlRole = "arn:aws:iam::123456789012:role/puggledb-saml"
    static let otherRole = "arn:aws:iam::123456789012:role/puggledb-other"
    static let location = "s3://puggledb-test-data/puggledb/"

    static func option(_ name: String, _ value: String? = nil) -> RedshiftStandInLoadOption {
        RedshiftStandInLoadOption(name, value)
    }

    static func copyOptions(_ options: RedshiftStandInLoadOption...) throws -> RedshiftStandInCopyOptions {
        try RedshiftStandInCopyOptions.read(options)
    }

    static func unloadOptions(_ options: RedshiftStandInLoadOption...) throws -> RedshiftStandInUnloadOptions {
        try RedshiftStandInUnloadOptions.read(options)
    }

    /// The problem `body` throws; nil when it throws none or something else.
    static func problem(_ body: () throws -> some Any) -> RedshiftStandInLoadProblem? {
        do {
            _ = try body()
            return nil
        } catch {
            return error as? RedshiftStandInLoadProblem
        }
    }

    /// The refusal `body` throws; nil when it throws none or something else.
    static func refusal(_ body: () async throws -> some Any) async -> RedshiftStandInRefusal? {
        do {
            _ = try await body()
            return nil
        } catch {
            return error as? RedshiftStandInRefusal
        }
    }

    static func bytes(_ text: String) -> [UInt8] {
        Array(text.utf8)
    }

    /// A column as the server's catalog describes it.
    static func column(_ name: String, _ typeName: String, _ formatted: String? = nil, modifier: Int = -1, notNull: Bool = false,
                       hasDefault: Bool = false, identity: RedshiftStandInCopyColumn.Identity? = nil) -> RedshiftStandInCopyColumn {
        RedshiftStandInCopyColumn(name: name, typeName: typeName, formattedType: formatted ?? typeName, typeModifier: modifier, notNull: notNull,
                                  hasDefault: hasDefault, identity: identity)
    }

    /// VARCHAR(n)'s column.
    static func varchar(_ name: String, _ length: Int, notNull: Bool = false) -> RedshiftStandInCopyColumn {
        column(name, "varchar", "character varying(\(length))", modifier: length + 4, notNull: notNull)
    }

    /// DECIMAL(p, s)'s column.
    static func decimal(_ name: String, _ precision: Int, _ scale: Int) -> RedshiftStandInCopyColumn {
        column(name, "numeric", "numeric(\(precision),\(scale))", modifier: (precision << 16 | scale) + 4)
    }

    /// A text field read as written.
    static func field(_ text: String) -> RedshiftStandInCopyField {
        RedshiftStandInCopyField(bytes(text))
    }
}

// MARK: - Options

@Suite("Redshift stand-in loader: COPY and UNLOAD options")
struct RedshiftStandInLoadOptionTests {
    typealias Support = RedshiftStandInLoadTestSupport

    @Test("COPY's defaults: pipe-delimited text, NULL AS '\\N', and a load that fails at its first bad row (dg/copy-parameters-data-format.html, dg/copy-parameters-data-load.html)")
    func copyDefaults() throws {
        let options = try Support.copyOptions()
        #expect(options.format == .text)
        #expect(options.delimiter == Support.bytes("|"))
        #expect(options.nullAs == Support.bytes("\\N") && !options.nullAsGiven)
        #expect(options.failingErrorCount == 1)
        #expect(options.dateFormat == .standard && options.timeFormat == .standard)
        #expect(!options.gzip && !options.manifest && !options.noLoad && options.region == nil)
    }

    @Test("CSV: ',' unless DELIMITER says, '\"' unless QUOTE says; QUOTE needs CSV, and CSV takes neither REMOVEQUOTES nor ESCAPE (dg/copy-parameters-data-format.html)")
    func csv() throws {
        let plain = try Support.copyOptions(Support.option("CSV"))
        #expect(plain.format == .csv && plain.delimiter == Support.bytes(",") && plain.quote == UInt8(ascii: "\""))
        let quoted = try Support.copyOptions(Support.option("CSV", "%"), Support.option("DELIMITER", ";"))
        #expect(quoted.quote == UInt8(ascii: "%") && quoted.delimiter == Support.bytes(";"))
        let separate = try Support.copyOptions(Support.option("CSV"), Support.option("QUOTE", "'"))
        #expect(separate.quote == UInt8(ascii: "'"))
        #expect(Support.problem { try Support.copyOptions(Support.option("QUOTE", "'")) }?.message == "QUOTE can be used only with CSV")
        #expect(Support.problem { try Support.copyOptions(Support.option("CSV"), Support.option("REMOVEQUOTES")) }?.message == "CSV can't be used with REMOVEQUOTES")
        #expect(Support.problem { try Support.copyOptions(Support.option("CSV"), Support.option("ESCAPE")) }?.message == "CSV can't be used with ESCAPE")
        #expect(Support.problem { try Support.copyOptions(Support.option("CSV"), Support.option("DELIMITER", "\"")) }?.code == "42601")
    }

    @Test("DELIMITER takes several characters, a tab, or an octal '\\ddd' (dg/copy-parameters-data-format.html)")
    func delimiters() throws {
        #expect(try Support.copyOptions(Support.option("DELIMITER", "|~|")).delimiter == Support.bytes("|~|"))
        #expect(try Support.copyOptions(Support.option("DELIMITER", "\t")).delimiter == [9])
        #expect(try Support.copyOptions(Support.option("DELIMITER", "\\011")).delimiter == [9])
        #expect(Support.problem { try Support.copyOptions(Support.option("DELIMITER", "")) }?.code == "42601")
    }

    @Test("One format at a time; FIXEDWIDTH takes no DELIMITER and JSON no DELIMITER, ESCAPE or NULL AS; an option given twice is PostgreSQL's conflicting or redundant options")
    func formats() throws {
        #expect(try Support.copyOptions(Support.option("FIXEDWIDTH", "id:3, note:5")).format == .fixedWidth([3, 5]))
        #expect(try Support.copyOptions(Support.option("JSON", "auto")).format == .json(ignoresCase: false))
        #expect(try Support.copyOptions(Support.option("JSON", "auto ignorecase")).format == .json(ignoresCase: true))
        #expect(Support.problem { try Support.copyOptions(Support.option("CSV"), Support.option("JSON", "auto")) }?.message == "CSV can't be used with JSON")
        #expect(Support.problem { try Support.copyOptions(Support.option("FIXEDWIDTH", "a:1"), Support.option("DELIMITER", ",")) }?.message
            == "FIXEDWIDTH can't be used with DELIMITER")
        #expect(Support.problem { try Support.copyOptions(Support.option("JSON", "auto"), Support.option("NULL AS", "x")) }?.message
            == "JSON can't be used with NULL AS")
        #expect(Support.problem { try Support.copyOptions(Support.option("FIXEDWIDTH", "a3")) }?.code == "42601")
        #expect(Support.problem { try Support.copyOptions(Support.option("JSON", "sometimes")) }?.code == "42601")
        let twice = Support.problem { try Support.copyOptions(Support.option("GZIP"), Support.option("GZIP")) }
        #expect(twice == RedshiftStandInLoadProblem(code: "42601", message: "conflicting or redundant options"))
    }

    @Test("What the stand-in doesn't play is its own sentence, SQLSTATE 0A000: Parquet, JSONPaths files, BZIP2, UTF-16 (dg/copy-parameters-data-format.html, dg/copy-parameters-file-compression.html)")
    func copyGaps() throws {
        for options in [[Support.option("PARQUET")], [Support.option("JSON", "s3://puggledb-test-data/paths.json")], [Support.option("BZIP2")],
                        [Support.option("ENCODING", "UTF16")], [Support.option("SHAPEFILE")]] {
            let problem = Support.problem { try RedshiftStandInCopyOptions.read(options) }
            #expect(problem?.isGap == true && problem?.code == "0A000", "\(options)")
            #expect(problem?.message.hasPrefix("The local Redshift stand-in doesn't support ") == true)
        }
    }

    @Test("MAXERROR: 0 and 1 fail at the first error, a larger value is cut to 100,000, and IGNOREALLERRORS never fails but doesn't go with MAXERROR (dg/copy-parameters-data-load.html)")
    func maxError() throws {
        #expect(try Support.copyOptions(Support.option("MAXERROR", "0")).failingErrorCount == 1)
        #expect(try Support.copyOptions(Support.option("MAXERROR", "1")).failingErrorCount == 1)
        #expect(try Support.copyOptions(Support.option("MAXERROR", "5")).failingErrorCount == 5)
        #expect(try Support.copyOptions(Support.option("MAXERROR", "250000")).failingErrorCount == 100_000)
        #expect(try Support.copyOptions(Support.option("IGNOREALLERRORS")).failingErrorCount == Int.max)
        #expect(Support.problem { try Support.copyOptions(Support.option("MAXERROR", "-1")) }?.code == "42601")
        #expect(Support.problem { try Support.copyOptions(Support.option("IGNOREALLERRORS"), Support.option("MAXERROR", "3")) }?.message
            == "IGNOREALLERRORS can't be used with MAXERROR")
    }

    @Test("Data conversion options: NULL AS, EMPTYASNULL, BLANKSASNULL, DATEFORMAT, TIMEFORMAT, ACCEPTINVCHARS, TRUNCATECOLUMNS, ENCODING (dg/copy-parameters-data-conversion.html)")
    func conversion() throws {
        let options = try Support.copyOptions(Support.option("NULL AS", "NA"), Support.option("EMPTYASNULL"), Support.option("BLANKSASNULL"),
                                              Support.option("DATEFORMAT", "MM/DD/YYYY"), Support.option("TIMEFORMAT", "epochsecs"),
                                              Support.option("ACCEPTINVCHARS", "^"), Support.option("TRUNCATECOLUMNS"), Support.option("ENCODING", "ISO88591"),
                                              Support.option("IGNOREHEADER", "2"), Support.option("ROUNDEC"), Support.option("ACCEPTANYDATE"))
        #expect(options.nullAs == Support.bytes("NA") && options.nullAsGiven)
        #expect(options.emptyAsNull && options.blanksAsNull && options.truncateColumns && options.latin1 && options.roundsDecimals && options.acceptAnyDate)
        #expect(options.dateFormat == .pattern(try #require(RedshiftStandInDateTimePattern("MM/DD/YYYY"))))
        #expect(options.timeFormat == .epochSeconds)
        #expect(options.invalidCharacterReplacement == UInt8(ascii: "^"))
        #expect(options.ignoreHeader == 2)
        #expect(try Support.copyOptions(Support.option("ACCEPTINVCHARS")).invalidCharacterReplacement == UInt8(ascii: "?"))
        #expect(try Support.copyOptions(Support.option("NULL AS", "\\0")).nullAs == [0])
        #expect(try Support.copyOptions(Support.option("NULL AS", "\0")).nullAs == [0])
        #expect(try Support.copyOptions(Support.option("DATEFORMAT", "auto")).dateFormat == .auto)
        #expect(Support.problem { try Support.copyOptions(Support.option("DATEFORMAT", "epochsecs")) }?.code == "42601")
        #expect(Support.problem { try Support.copyOptions(Support.option("ACCEPTINVCHARS", "ab")) }?.code == "42601")
        #expect(Support.problem { try Support.copyOptions(Support.option("IGNOREHEADER", "x")) }?.code == "42601")
    }

    @Test("Load options the stand-in takes and needs nothing for: COMPUPDATE, STATUPDATE, COMPROWS, NOLOAD, MANIFEST, REGION (dg/copy-parameters-data-load.html, dg/copy-parameters-data-source-s3.html)")
    func loadOptions() throws {
        let options = try Support.copyOptions(Support.option("COMPUPDATE", "OFF"), Support.option("STATUPDATE", "ON"), Support.option("COMPROWS", "100000"),
                                              Support.option("NOLOAD"), Support.option("MANIFEST"), Support.option("REGION", "us-east-1"))
        #expect(options.noLoad && options.manifest && options.region == "us-east-1")
        #expect(try Support.copyOptions(Support.option("COMPUPDATE")).noLoad == false)
        #expect(Support.problem { try Support.copyOptions(Support.option("COMPUPDATE", "SOMETIMES")) }?.code == "42601")
        #expect(Support.problem { try Support.copyOptions(Support.option("COMPROWS", "10")) }?.code == "42601")
    }

    @Test("UNLOAD's defaults: pipe-delimited text, parallel, files up to 6.2 GB; CSV's delimiter is ','; MAXFILESIZE from 5 MB to 6.2 GB in MB unless it says GB (dg/r_UNLOAD.html)")
    func unloadDefaults() throws {
        let options = try Support.unloadOptions()
        #expect(options.format == .text && options.delimiter == UInt8(ascii: "|") && options.parallel && !options.header && options.nullAs == nil)
        #expect(options.maxFileSize == Int(6.2 * 1024 * 1024 * 1024))
        let csv = try Support.unloadOptions(Support.option("CSV"), Support.option("HEADER"), Support.option("PARALLEL", "OFF"), Support.option("GZIP"),
                                            Support.option("MANIFEST"), Support.option("ALLOWOVERWRITE"), Support.option("MAXFILESIZE", "100 MB"))
        #expect(csv.format == .csv && csv.delimiter == UInt8(ascii: ",") && csv.header && !csv.parallel && csv.gzip && csv.manifest && csv.allowOverwrite)
        #expect(csv.maxFileSize == 100 * 1024 * 1024)
        #expect(try RedshiftStandInUnloadOptions.fileSize("5") == 5 * 1024 * 1024)
        #expect(try RedshiftStandInUnloadOptions.fileSize("1 gb") == 1024 * 1024 * 1024)
        #expect(Support.problem { try RedshiftStandInUnloadOptions.fileSize("4 MB") }?.code == "42601")
        #expect(Support.problem { try RedshiftStandInUnloadOptions.fileSize("7 GB") }?.code == "42601")
        #expect(try Support.unloadOptions(Support.option("PARALLEL", "FALSE")).parallel == false)
        #expect(try Support.unloadOptions(Support.option("EXTENSION", ".csv")).fileExtension == "csv")
        #expect(try Support.unloadOptions(Support.option("ENCRYPTED"), Support.option("KMS_KEY_ID", "1234abcd")).format == .text)
    }

    @Test("UNLOAD's options that don't go together, and those the stand-in doesn't play: JSON, PARQUET, PARTITION BY, MANIFEST VERBOSE, client-side encryption (dg/r_UNLOAD.html)")
    func unloadRefusals() throws {
        #expect(Support.problem { try Support.unloadOptions(Support.option("CSV"), Support.option("ESCAPE")) }?.message == "CSV can't be used with ESCAPE")
        #expect(Support.problem { try Support.unloadOptions(Support.option("CSV"), Support.option("ADDQUOTES")) }?.message == "CSV can't be used with ADDQUOTES")
        #expect(Support.problem { try Support.unloadOptions(Support.option("FIXEDWIDTH", "a:1"), Support.option("HEADER")) }?.message
            == "FIXEDWIDTH can't be used with HEADER")
        #expect(Support.problem { try Support.unloadOptions(Support.option("CLEANPATH"), Support.option("ALLOWOVERWRITE")) }?.message
            == "CLEANPATH can't be used with ALLOWOVERWRITE")
        #expect(Support.problem { try Support.unloadOptions(Support.option("KMS_KEY_ID", "1234abcd")) }?.message == "KMS_KEY_ID can be used only with ENCRYPTED")
        #expect(Support.problem { try Support.unloadOptions(Support.option("DELIMITER", "||")) }?.code == "42601")
        for option in [Support.option("JSON"), Support.option("PARQUET"), Support.option("PARTITION BY", "(year)"), Support.option("MANIFEST", "VERBOSE"),
                       Support.option("MASTER_SYMMETRIC_KEY", "a2V5"), Support.option("ZSTD")] {
            let problem = Support.problem { try RedshiftStandInUnloadOptions.read([option]) }
            #expect(problem?.isGap == true && problem?.code == "0A000", "\(option)")
        }
    }
}

// MARK: - Reading load files

@Suite("Redshift stand-in loader: reading load files")
struct RedshiftStandInCopyReaderTests {
    typealias Support = RedshiftStandInLoadTestSupport

    static func records(_ text: String, _ options: RedshiftStandInLoadOption...) throws -> [RedshiftStandInCopyRecord] {
        RedshiftStandInCopyReader(options: try RedshiftStandInCopyOptions.read(options)).records(in: Support.bytes(text))
    }

    static func values(_ record: RedshiftStandInCopyRecord) -> [String] {
        record.fields.map { String(decoding: $0.value, as: UTF8.self) }
    }

    @Test("Text: fields between delimiters, one row a line, the last line without its line feed; lines count from 1 after IGNOREHEADER's (dg/copy-parameters-data-format.html, dg/copy-parameters-data-conversion.html)")
    func text() throws {
        let rows = try Self.records("1|one\n2|\n3|three")
        #expect(rows.map(\.line) == [1, 2, 3])
        #expect(rows.map(Self.values) == [["1", "one"], ["2", ""], ["3", "three"]])
        #expect(rows[0].raw == Support.bytes("1|one"))
        let skipped = try Self.records("id|note\n1|one\n", Support.option("IGNOREHEADER", "1"))
        #expect(skipped.map(\.line) == [2] && skipped.map(Self.values) == [["1", "one"]])
        let wide = try Self.records("1|~|one|~|x", Support.option("DELIMITER", "|~|"))
        #expect(wide.map(Self.values) == [["1", "one", "x"]])
    }

    @Test("IGNOREBLANKLINES skips lines holding only a line feed; without it a blank line is a row of one empty field (dg/copy-parameters-data-conversion.html)")
    func blankLines() throws {
        #expect(try Self.records("1|a\n\n2|b\n").map(Self.values) == [["1", "a"], [""], ["2", "b"]])
        let skipped = try Self.records("1|a\n\n2|b\n", Support.option("IGNOREBLANKLINES"))
        #expect(skipped.map(Self.values) == [["1", "a"], ["2", "b"]] && skipped.map(\.line) == [1, 3])
    }

    @Test("ESCAPE: a backslash makes the next character ordinary, a delimiter, a backslash or a line feed, and NULL AS's '\\N' still reads as written (dg/copy-parameters-data-conversion.html)")
    func escape() throws {
        let rows = try Self.records("a\\|b|c\\\\d\nx\\\ny|z\n", Support.option("ESCAPE"))
        #expect(rows.map(Self.values) == [["a|b", "c\\d"], ["x\ny", "z"]])
        #expect(rows.map(\.line) == [1, 2])
        #expect(rows[1].fields[0].raw == Support.bytes("x\\\ny"))
    }

    @Test("REMOVEQUOTES: a field in single or double quotes keeps the delimiters inside and loses its quotes; one whose quote never closes can't be read (dg/copy-parameters-data-conversion.html)")
    func removeQuotes() throws {
        let rows = try Self.records("\"a|b\"|'c'|d\n\"open|e\n", Support.option("REMOVEQUOTES"))
        #expect(Self.values(rows[0]) == ["a|b", "c", "d"])
        #expect(rows[1].problem?.code == 1216 && rows[1].problem?.reason == RedshiftStandInLoadSentences.unclosedQuote)
    }

    @Test("CSV: quoted fields hold delimiters, doubled quotes and line breaks; white space around the quotes is ignored; CR LF ends a row; a row's line is its first (dg/copy-parameters-data-format.html, dg/r_STL_LOAD_ERRORS.html)")
    func csv() throws {
        let rows = try Self.records("1,\"a,b\"\n2,\"say \"\"hi\"\"\"\n3,\"line\nbreak\"\n4, \"x\" ,y\r\n5,z", Support.option("CSV"))
        #expect(rows.map(Self.values) == [["1", "a,b"], ["2", "say \"hi\""], ["3", "line\nbreak"], ["4", "x", "y"], ["5", "z"]])
        #expect(rows.map(\.line) == [1, 2, 3, 5, 6])
        #expect(rows[0].fields[1].raw == Support.bytes("\"a,b\""))
        #expect(rows[3].raw == Support.bytes("4, \"x\" ,y"))
        let unclosed = try Self.records("1,\"never\n", Support.option("CSV"))
        #expect(unclosed.first?.problem?.code == 1216 && unclosed.first?.problem?.reason == RedshiftStandInLoadSentences.invalidCSVQuote)
        let stray = try Self.records("1,\"a\"b,2\n3,c\n", Support.option("CSV"))
        #expect(stray.count == 2 && stray[0].problem?.code == 1216 && Self.values(stray[1]) == ["3", "c"])
        let custom = try Self.records("1;%a;b%\n", Support.option("CSV", "%"), Support.option("DELIMITER", ";"))
        #expect(custom.map(Self.values) == [["1", "a;b"]])
    }

    @Test("FIXEDWIDTH: each field its width in characters, a multibyte character one of them; a short line has fewer fields (dg/copy-parameters-data-format.html)")
    func fixedWidth() throws {
        let rows = try Self.records("abcdefg\néb1234 \nxy\n", Support.option("FIXEDWIDTH", "a:3,b:4"))
        #expect(rows.map(Self.values) == [["abc", "defg"], ["éb1", "234 "], ["xy"]])
        #expect(rows.map(\.line) == [1, 2, 3])
    }

    @Test("JSON 'auto': one object a row, its members by name, nested values as compact JSON; a row that isn't an object can't be read, and its line is the object's last (dg/copy-usage_notes-copy-from-json.html)")
    func json() throws {
        let text = "{\"id\": 1, \"note\": \"one\"}\n{\"id\": 2,\n \"note\": null}\n[1, 2]\n{\"id\": 3, \"extra\": {\"a\": [1, 2.5e3, \"x y\"]}, \"t\": true}\n"
        let rows = try Self.records(text, Support.option("JSON", "auto"))
        #expect(rows.map(\.line) == [1, 3, 4, 5])
        #expect(rows[0].members.map(\.name) == ["id", "note"])
        #expect(rows[0].members[1].field == RedshiftStandInCopyField(raw: Support.bytes("\"one\""), value: Support.bytes("one"), kind: .jsonString))
        #expect(rows[1].members[1].field.kind == .jsonNull)
        #expect(rows[2].problem?.code == 1216 && rows[2].raw == Support.bytes("[1, 2]"))
        #expect(rows[3].members[1].field == RedshiftStandInCopyField(raw: Support.bytes("{\"a\":[1,2.5e3,\"x y\"]}"),
                                                                     value: Support.bytes("{\"a\":[1,2.5e3,\"x y\"]}"), kind: .jsonNested))
        #expect(rows[3].members[2].field.kind == .jsonBoolean)
        let escaped = try Self.records("{\"s\": \"a\\\"b\\u00e9\\ud83d\\ude00\"}", Support.option("JSON", "auto"))
        #expect(escaped.first?.members.first?.field.value == Support.bytes("a\"bé😀"))
    }

    @Test("A SUPER field from a text or CSV file is JSON, compacted; anything else isn't (dg/copy_json.html)")
    func compactJSON() {
        #expect(RedshiftStandInJSONScanner.compact(Support.bytes(" { \"a\" : [1, 2.5e3, true, null, \"x y\"] } ")) == Support.bytes("{\"a\":[1,2.5e3,true,null,\"x y\"]}"))
        #expect(RedshiftStandInJSONScanner.compact(Support.bytes("\"text\"")) == Support.bytes("\"text\""))
        #expect(RedshiftStandInJSONScanner.compact(Support.bytes("{a: 1}")) == nil)
        #expect(RedshiftStandInJSONScanner.compact(Support.bytes("1 2")) == nil)
        #expect(RedshiftStandInJSONScanner.compact(Support.bytes("01")) == nil)
    }
}

// MARK: - Converting values

@Suite("Redshift stand-in loader: converting values")
struct RedshiftStandInCopyConverterTests {
    typealias Support = RedshiftStandInLoadTestSupport
    typealias Converter = RedshiftStandInCopyConverter

    static func converter(_ options: RedshiftStandInLoadOption...) throws -> Converter {
        Converter(options: try RedshiftStandInCopyOptions.read(options))
    }

    static func cell(_ text: String?, _ column: RedshiftStandInCopyColumn, _ options: RedshiftStandInLoadOption...) throws
        -> Result<Converter.Cell, RedshiftStandInCopyProblem> {
        Converter(options: try RedshiftStandInCopyOptions.read(options)).cell(text.map(Support.field), for: column)
    }

    static func failure(_ code: Int, _ reason: String, position: Int = 0) -> Result<Converter.Cell, RedshiftStandInCopyProblem> {
        .failure(RedshiftStandInCopyProblem(code: code, reason: reason, position: position))
    }

    static let bigint = Support.column("id", "int8", "bigint")

    @Test("Integers: a sign and digits with white space around them; 'Invalid digit' (1207) at the first other character, and an overflow (1222) past the type's range (dg/r_Load_Error_Reference.html)")
    func integers() {
        let long = Int64.min...Int64.max
        #expect(Converter.integer(Support.bytes(" 42 "), range: long, word: "Long") == .success("42"))
        #expect(Converter.integer(Support.bytes("+7"), range: long, word: "Long") == .success("7"))
        #expect(Converter.integer(Support.bytes("-0"), range: long, word: "Long") == .success("0"))
        #expect(Converter.integer(Support.bytes("-9223372036854775808"), range: long, word: "Long") == .success("-9223372036854775808"))
        #expect(Converter.integer(Support.bytes("9223372036854775808"), range: long, word: "Long")
            == .failure(RedshiftStandInCopyProblem(code: 1222, reason: "Overflow (Long valid range -9223372036854775808 to 9223372036854775807)")))
        #expect(Converter.integer(Support.bytes("abc"), range: long, word: "Long")
            == .failure(RedshiftStandInCopyProblem(code: 1207, reason: "Invalid digit, Value 'a', Pos 0, Type: Long")))
        #expect(Converter.integer(Support.bytes("12x"), range: long, word: "Long")
            == .failure(RedshiftStandInCopyProblem(code: 1207, reason: "Invalid digit, Value 'x', Pos 2, Type: Long", position: 2)))
        #expect(Converter.integer(Support.bytes("40000"), range: -32_768...32_767, word: "Short")
            == .failure(RedshiftStandInCopyProblem(code: 1222, reason: "Overflow (Short valid range -32768 to 32767)")))
    }

    @Test("Decimals: digits past the scale are cut off, or rounded half up with ROUNDEC; more whole digits than the precision leaves overflow; NUMERIC alone is DECIMAL(18,0) (dg/copy-parameters-data-conversion.html, dg/r_Numeric_types201.html)")
    func decimals() {
        #expect(Converter.decimal(Support.bytes("12.5"), precision: 18, scale: 2, rounds: false) == .success("12.50"))
        #expect(Converter.decimal(Support.bytes("12.345"), precision: 18, scale: 2, rounds: false) == .success("12.34"))
        #expect(Converter.decimal(Support.bytes("12.345"), precision: 18, scale: 2, rounds: true) == .success("12.35"))
        #expect(Converter.decimal(Support.bytes("-0.004"), precision: 18, scale: 2, rounds: false) == .success("0.00"))
        #expect(Converter.decimal(Support.bytes("-0.005"), precision: 18, scale: 2, rounds: true) == .success("-0.01"))
        #expect(Converter.decimal(Support.bytes("99.999"), precision: 4, scale: 2, rounds: false) == .success("99.99"))
        #expect(Converter.decimal(Support.bytes("99.999"), precision: 4, scale: 2, rounds: true)
            == .failure(RedshiftStandInCopyProblem(code: 1204, reason: RedshiftStandInLoadSentences.numericOverflow)))
        #expect(Converter.decimal(Support.bytes(" 007.10 "), precision: 18, scale: 1, rounds: false) == .success("7.1"))
        #expect(Converter.decimal(Support.bytes("1.2.3"), precision: 18, scale: 2, rounds: false)
            == .failure(RedshiftStandInCopyProblem(code: 1207, reason: "Invalid digit, Value '.', Pos 3, Type: Decimal", position: 3)))
        #expect(Support.column("n", "numeric", modifier: -1).kind == .decimal(precision: 18, scale: 0))
        #expect(Support.decimal("amount", 18, 2).kind == .decimal(precision: 18, scale: 2) && Support.decimal("amount", 18, 2).lengthText == "18,2")
    }

    @Test("REAL and DOUBLE PRECISION: numbers with exponents, NaN and Infinity; other characters are 1208, values past the range overflow (dg/r_Numeric_types201.html)")
    func floats() {
        #expect(Converter.float(Support.bytes("1e5"), isReal: false) == .success("1e5"))
        #expect(Converter.float(Support.bytes(" -2.5 "), isReal: true) == .success("-2.5"))
        #expect(Converter.float(Support.bytes("NaN"), isReal: false) == .success("NaN"))
        #expect(Converter.float(Support.bytes("-inf"), isReal: false) == .success("-Infinity"))
        #expect(Converter.float(Support.bytes("1e400"), isReal: false) == .failure(RedshiftStandInCopyProblem(code: 1204, reason: "Overflow for Double")))
        #expect(Converter.float(Support.bytes("1e39"), isReal: true) == .failure(RedshiftStandInCopyProblem(code: 1204, reason: "Overflow for Float")))
        #expect(Converter.float(Support.bytes("abc"), isReal: false)
            == .failure(RedshiftStandInCopyProblem(code: 1208, reason: "Invalid digit, Value 'a', Pos 0, Type: Double")))
        #expect(Converter.float(Support.bytes("1.5x"), isReal: false)
            == .failure(RedshiftStandInCopyProblem(code: 1208, reason: "Invalid digit, Value 'x', Pos 3, Type: Double", position: 3)))
    }

    @Test("BOOLEAN takes t, true, y, yes, 1 and f, false, n, no, 0 in any case; anything else is 1210 (dg/r_Boolean_type.html)")
    func booleans() {
        for text in ["t", "TRUE", " yes ", "Y", "1"] { #expect(Converter.boolean(Support.bytes(text)) == .success("true"), "\(text)") }
        for text in ["f", "False", "no", "N", "0"] { #expect(Converter.boolean(Support.bytes(text)) == .success("false"), "\(text)") }
        #expect(Converter.boolean(Support.bytes("maybe")) == .failure(RedshiftStandInCopyProblem(code: 1210, reason: RedshiftStandInLoadSentences.invalidBoolean)))
    }

    @Test("VARBYTE loads hexadecimal digits, two to a byte, within its length (dg/copy-usage-varbyte.html)")
    func varbyte() {
        #expect(Converter.varbyte(Support.bytes("0aFF"), length: nil) == .success("0aff"))
        #expect(Converter.varbyte(Support.bytes("0g"), length: nil)
            == .failure(RedshiftStandInCopyProblem(code: 1207, reason: "Invalid digit, Value 'g', Pos 1, Type: Varbyte", position: 1)))
        #expect(Converter.varbyte(Support.bytes("abc"), length: nil) == .failure(RedshiftStandInCopyProblem(code: 1207, reason: RedshiftStandInLoadSentences.oddHex)))
        #expect(Converter.varbyte(Support.bytes("aabb"), length: 1)
            == .failure(RedshiftStandInCopyProblem(code: 1204, reason: RedshiftStandInLoadSentences.varbyteTooLong)))
    }

    @Test("NULL AS ('\\N' unless given) is NULL in any column; an empty field is NULL for every type but CHAR and VARCHAR, where EMPTYASNULL and BLANKSASNULL make it so; a quoted empty CSV field stays empty (dg/copy-parameters-data-conversion.html)")
    func nulls() throws {
        let note = Support.varchar("note", 10)
        #expect(try Self.cell("\\N", note) == .success(.null))
        #expect(try Self.cell("\\N", Self.bigint) == .success(.null))
        #expect(try Self.cell("", note) == .success(.value("")))
        #expect(try Self.cell("", Self.bigint) == .success(.null))
        #expect(try Self.cell("  ", Self.bigint) == .success(.null))
        #expect(try Self.cell("", note, Support.option("EMPTYASNULL")) == .success(.null))
        #expect(try Self.cell("  ", note) == .success(.value("  ")))
        #expect(try Self.cell("  ", note, Support.option("BLANKSASNULL")) == .success(.null))
        #expect(try Self.cell("NA", note, Support.option("NULL AS", "NA")) == .success(.null))
        #expect(try Self.cell("\\N", note, Support.option("NULL AS", "NA")) == .success(.value("\\N")))
        let converter = try Self.converter(Support.option("CSV"), Support.option("EMPTYASNULL"))
        let quoted = RedshiftStandInCopyField(raw: Support.bytes("\"\""), value: [])
        #expect(converter.cell(quoted, for: note) == .success(.value("")))
        let escaped = try Self.converter(Support.option("ESCAPE"))
        #expect(escaped.cell(RedshiftStandInCopyField(raw: Support.bytes("\\\\N"), value: Support.bytes("\\N")), for: note) == .success(.null))
        let fixed = try Self.converter(Support.option("FIXEDWIDTH", "a:4"), Support.option("NULL AS", "NULL"))
        #expect(fixed.cell(Support.field("NULL"), for: note) == .success(.null) && fixed.isNullString(Support.field("NULL  ")))
        let nul = try Self.converter(Support.option("NULL AS", "\\0"))
        #expect(nul.cell(Support.field("\0"), for: note) == .success(.null))
    }

    @Test("NOT NULL: NULL is 'Missing data for not-null field' (1213), but a GENERATED BY DEFAULT identity generates a value; FILLRECORD fills VARCHAR with '' and others with NULL (dg/copy-parameters-data-conversion.html)")
    func notNull() throws {
        let required = Support.varchar("note", 10, notNull: true)
        #expect(try Self.cell("\\N", required) == Self.failure(1213, "Missing data for not-null field"))
        let generated = Support.column("id", "int8", "bigint", notNull: true, hasDefault: true, identity: .byDefault)
        #expect(try Self.cell("\\N", generated) == .success(.default))
        #expect(try Self.cell(nil, Support.varchar("note", 10), Support.option("FILLRECORD")) == .success(.value("")))
        #expect(try Self.cell(nil, Support.varchar("note", 10), Support.option("FILLRECORD"), Support.option("EMPTYASNULL")) == .success(.null))
        #expect(try Self.cell(nil, Self.bigint, Support.option("FILLRECORD")) == .success(.null))
        let converter = try Self.converter(Support.option("JSON", "auto"))
        #expect(converter.missing(for: Support.column("made", "date", hasDefault: true)) == .success(.default))
        #expect(converter.missing(for: Self.bigint) == .success(.null))
    }

    @Test("VARCHAR's length counts bytes and CHAR takes single-byte characters only; TRUNCATECOLUMNS cuts a value at a character's edge, TRIMBLANKS trims trailing blanks (dg/copy-parameters-data-conversion.html, dg/r_Character_types.html)")
    func characters() throws {
        let short = Support.varchar("note", 5)
        #expect(try Self.cell("hello", short) == .success(.value("hello")))
        #expect(try Self.cell("héllo", short) == Self.failure(1204, "String length exceeds DDL length"))
        #expect(try Self.cell("héllo", short, Support.option("TRUNCATECOLUMNS")) == .success(.value("héll")))
        #expect(try Self.cell("hé", Support.varchar("note", 2), Support.option("TRUNCATECOLUMNS")) == .success(.value("h")))
        #expect(try Self.cell("abc   ", Support.varchar("note", 3), Support.option("TRIMBLANKS")) == .success(.value("abc")))
        let code = Support.column("code", "bpchar", "character(3)", modifier: 7)
        #expect(try Self.cell("abc  ", code) == .success(.value("abc  ")))
        #expect(try Self.cell("abcd", code) == Self.failure(1204, "Char length exceeds DDL length"))
        #expect(try Self.cell("é", code)
            == Self.failure(1215, "Multibyte character not supported for CHAR (Hint: try using VARCHAR). Invalid char: c3 a9"))
        #expect(code.lengthText == "3" && short.lengthText == "5")
    }

    @Test("Invalid UTF-8 is 1220 with its bytes in hex; ACCEPTINVCHARS replaces each of its bytes in VARCHAR (dg/copy-parameters-data-conversion.html)")
    func invalidUTF8() throws {
        let note = Support.varchar("note", 10)
        let field = RedshiftStandInCopyField([0x61, 0xFF, 0x62])
        let plain = try Self.converter()
        #expect(plain.cell(field, for: note)
            == .failure(RedshiftStandInCopyProblem(code: 1220, reason: "String contains invalid or unsupported UTF8 codepoints. Bad UTF8 hex sequence: ff",
                                                   position: 1)))
        #expect(try Self.converter(Support.option("ACCEPTINVCHARS")).cell(field, for: note) == .success(.value("a?b")))
        #expect(try Self.converter(Support.option("ACCEPTINVCHARS", "^")).cell(RedshiftStandInCopyField([0xE2, 0x82, 0x41]), for: note)
            == .success(.value("^^A")))
        #expect(Converter.invalidUTF8([0x41, 0xC3, 0xA9, 0xED, 0xA0, 0x80]) == 3..<6)
        #expect(Converter.invalidUTF8(Support.bytes("plain é")) == nil)
    }

    @Test("Dates: YYYY-MM-DD with any time ignored, DATEFORMAT's pattern, ACCEPTANYDATE's NULL, and 'auto' left for the server to check; a bad one is 1205 in strftime's terms (dg/copy-parameters-data-conversion.html, dg/r_DATEFORMAT_and_TIMEFORMAT_strings.html)")
    func dates() throws {
        let date = Support.column("born", "date")
        #expect(try Self.cell("2024-03-01", date) == .success(.value("2024-03-01")))
        #expect(try Self.cell("2024-03-01 12:34:56", date) == .success(.value("2024-03-01")))
        #expect(try Self.cell("2024-02-30", date) == Self.failure(1205, "Error in Date value or format [%Y-%m-%d]"))
        #expect(try Self.cell("03/01/2024", date, Support.option("DATEFORMAT", "MM/DD/YYYY")) == .success(.value("2024-03-01")))
        #expect(try Self.cell("01-Mar-24", date, Support.option("DATEFORMAT", "DD-MON-YY")) == .success(.value("2024-03-01")))
        #expect(try Self.cell("someday", date, Support.option("ACCEPTANYDATE")) == .success(.null))
        #expect(try Self.cell(" March 1, 2024 ", date, Support.option("DATEFORMAT", "auto")) == .success(.check("March 1, 2024", type: "date")))
    }

    @Test("Timestamps: YYYY-MM-DD HH:MI:SS with fractions, a T, or no time; epochsecs and epochmillisecs; TIMESTAMPTZ's offset moved to UTC; a bad one is 1206 (dg/copy-parameters-data-conversion.html)")
    func timestamps() throws {
        let stamp = Support.column("at", "timestamp", "timestamp without time zone")
        #expect(try Self.cell("2024-03-01 12:34:56.789", stamp) == .success(.value("2024-03-01 12:34:56.789")))
        #expect(try Self.cell("2024-03-01T12:34:56", stamp) == .success(.value("2024-03-01 12:34:56")))
        #expect(try Self.cell("2024-03-01", stamp) == .success(.value("2024-03-01 00:00:00")))
        #expect(try Self.cell("noon", stamp) == Self.failure(1206, "Error in Timestamp value or format [%Y-%m-%d %H:%M:%S]"))
        #expect(try Self.cell("86400", stamp, Support.option("TIMEFORMAT", "epochsecs")) == .success(.value("1970-01-02 00:00:00")))
        #expect(try Self.cell("1500", stamp, Support.option("TIMEFORMAT", "epochmillisecs")) == .success(.value("1970-01-01 00:00:01.5")))
        #expect(try Self.cell("03/01/2024 01:02:03 PM", stamp, Support.option("TIMEFORMAT", "MM/DD/YYYY HH12:MI:SS AM"))
            == .success(.value("2024-03-01 13:02:03")))
        let zoned = Support.column("at", "timestamptz", "timestamp with time zone")
        #expect(try Self.cell("2024-03-01 12:00:00+05:30", zoned) == .success(.value("2024-03-01 06:30:00+00")))
        #expect(try Self.cell("2024-03-01 12:00:00", zoned) == .success(.value("2024-03-01 12:00:00+00")))
        #expect(try Self.cell("12:34:56", Support.column("t", "time", "time without time zone")) == .success(.check("12:34:56", type: "time without time zone")))
    }

    @Test("SUPER from a text or CSV file must be JSON, loaded compact (1224 otherwise); JSON rows give it their member's JSON (dg/copy_json.html)")
    func superValues() throws {
        let document = Support.column("doc", "super")
        #expect(try Self.cell("{\"a\": [1, 2]}", document) == .success(.value("{\"a\":[1,2]}")))
        #expect(try Self.cell("not json", document) == Self.failure(1224, RedshiftStandInLoadSentences.invalidSuper))
        let converter = try Self.converter(Support.option("JSON", "auto"))
        #expect(converter.cell(RedshiftStandInCopyField(raw: Support.bytes("\"x\""), value: Support.bytes("x"), kind: .jsonString), for: document)
            == .success(.value("\"x\"")))
    }

    @Test("Types the stand-in reads only through the server are checked there; GEOMETRY is a gap, and so is a NUL in a VARCHAR")
    func otherTypes() throws {
        let uuid = Support.column("u", "uuid")
        #expect(try Self.cell("6f1e…", uuid) == .success(.check("6f1e…", type: "uuid")))
        guard case .failure(let geometry) = try Self.cell("POINT(1 2)", Support.column("g", "geometry")) else {
            Issue.record("GEOMETRY loaded")
            return
        }
        #expect(geometry.gap == "COPY into GEOMETRY columns")
        guard case .failure(let nul) = try Self.cell("a\0b", Support.varchar("note", 10)) else {
            Issue.record("NUL loaded")
            return
        }
        #expect(nul.gap != nil)
    }
}

// MARK: - Rows and load errors

@Suite("Redshift stand-in loader: rows and load errors")
struct RedshiftStandInCopyRunTests {
    typealias Support = RedshiftStandInLoadTestSupport

    static let columns = [Support.column("id", "int8", "bigint"), Support.varchar("note", 256)]

    static func run(_ text: String, columns: [RedshiftStandInCopyColumn] = columns, _ options: RedshiftStandInLoadOption...) throws -> RedshiftStandInCopyRun {
        var run = RedshiftStandInCopyRun(columns: columns, options: try RedshiftStandInCopyOptions.read(options))
        try run.read(Support.bytes(text), file: 0)
        return run
    }

    @Test("A row with more fields than columns is 'Extra column(s) found' (1202), one with fewer 'Delimiter not found' (1214) unless FILLRECORD; good rows around them load (dg/r_Load_Error_Reference.html)")
    func fieldCounts() throws {
        let run = try Self.run("1|a|b\n2\n3|c\n")
        #expect(run.rows.map(\.cells) == [[.value("3"), .value("c")]])
        #expect(run.rows.map(\.line) == [3])
        #expect(run.errors == [
            RedshiftStandInLoadError(file: 0, line: 1, column: 1, position: 4, rawLine: Support.bytes("1|a|b"), rawField: Support.bytes("b"), code: 1202,
                                     reason: "Extra column(s) found"),
            RedshiftStandInLoadError(file: 0, line: 2, column: 1, position: 1, rawLine: Support.bytes("2"), rawField: [], code: 1214,
                                     reason: "Delimiter not found"),
        ])
        #expect(run.linesScanned == [0: 3])
        let filled = try Self.run("2\n", Support.option("FILLRECORD"))
        #expect(filled.errors.isEmpty && filled.rows.map(\.cells) == [[.value("2"), .value("")]])
    }

    @Test("A value that can't load fails its row with the column, the field as written and the position in it (dg/r_STL_LOAD_ERRORS.html)")
    func valueErrors() throws {
        let run = try Self.run("1,one\nabc,two\n3,three\n", Support.option("CSV"))
        #expect(run.rows.map(\.cells) == [[.value("1"), .value("one")], [.value("3"), .value("three")]])
        #expect(run.errors == [RedshiftStandInLoadError(file: 0, line: 2, column: 0, position: 0, rawLine: Support.bytes("abc,two"),
                                                        rawField: Support.bytes("abc"), code: 1207, reason: "Invalid digit, Value 'a', Pos 0, Type: Long")])
    }

    @Test("JSON rows load their members by the columns' names, in any case with 'auto ignorecase'; a missing member is the column's default or NULL (dg/copy-usage_notes-copy-from-json.html)")
    func jsonRows() throws {
        let columns = Self.columns + [Support.column("made", "date", hasDefault: true)]
        let exact = try Self.run("{\"ID\": 1, \"note\": \"a\"}\n", columns: columns, Support.option("JSON", "auto"))
        #expect(exact.rows.map(\.cells) == [[.null, .value("a"), .default]])
        let anyCase = try Self.run("{\"ID\": 1, \"Note\": \"a\", \"made\": \"2024-03-01\"}\n", columns: columns, Support.option("JSON", "auto ignorecase"))
        #expect(anyCase.rows.map(\.cells) == [[.value("1"), .value("a"), .value("2024-03-01")]])
    }

    @Test("ACCEPTINVCHARS counts the rows it changed; a value the stand-in can't load at all refuses the COPY with its gap")
    func replacementsAndGaps() throws {
        var run = RedshiftStandInCopyRun(columns: Self.columns, options: try RedshiftStandInCopyOptions.read([Support.option("ACCEPTINVCHARS")]))
        try run.read([0x31, 0x7C, 0x61, 0xFF, 0x0A, 0x32, 0x7C, 0x62, 0x0A], file: 0)
        #expect(run.replacedRows == 1 && run.rows.count == 2)
        var gap = RedshiftStandInCopyRun(columns: [Support.column("g", "geometry")], options: RedshiftStandInCopyOptions())
        #expect(throws: RedshiftStandInLoadProblem.gap("COPY into GEOMETRY columns")) { try gap.read(Support.bytes("POINT(1 2)\n"), file: 0) }
    }

    @Test("STL_LOAD_ERRORS shows at most 1,024 characters, raw_line with each multibyte character a period and raw_field_value with them kept (dg/r_STL_LOAD_ERRORS.html)")
    func stlText() {
        #expect(RedshiftStandInLoadSQL.stlText(Support.bytes("back\\slash é"), multibyte: true) == "back\\slash .")
        #expect(RedshiftStandInLoadSQL.stlText(Support.bytes("back\\slash é"), multibyte: false) == "back\\slash é")
        #expect(RedshiftStandInLoadSQL.stlText([0x61, 0x00, 0xFF, 0x62], multibyte: false) == "a..b")
        #expect(RedshiftStandInLoadSQL.stlText(Array(repeating: 0x78, count: 2000), multibyte: true).count == 1024)
    }
}

// MARK: - Writing UNLOAD's files

@Suite("Redshift stand-in loader: UNLOAD's files")
struct RedshiftStandInUnloadWriterTests {
    typealias Support = RedshiftStandInLoadTestSupport

    static func writer(_ options: RedshiftStandInUnloadOptions, names: [String] = ["id", "note"], characters: [Bool] = [false, true])
        -> RedshiftStandInUnloadWriter {
        RedshiftStandInUnloadWriter(options: options, names: names, characterColumns: characters)
    }

    static func text(_ bytes: [UInt8]) -> String {
        String(decoding: bytes, as: UTF8.self)
    }

    @Test("Text: fields between DELIMITER ('|'), NULL empty unless NULL AS says; ESCAPE puts a backslash before line breaks, delimiters and backslashes in character columns; ADDQUOTES quotes every field (dg/r_UNLOAD.html)")
    func text() throws {
        let plain = Self.writer(try Support.unloadOptions())
        #expect(Self.text(try plain.line(["1", "a|b"])) == "1|a|b\n")
        #expect(Self.text(try plain.line([nil, "x"])) == "|x\n")
        let nulls = Self.writer(try Support.unloadOptions(Support.option("NULL AS", "\\N")))
        #expect(Self.text(try nulls.line([nil, nil])) == "\\N|\\N\n")
        let escaped = Self.writer(try Support.unloadOptions(Support.option("ESCAPE")))
        #expect(Self.text(try escaped.line(["1|2", "a|b\\c\nd\re"])) == "1|2|a\\|b\\\\c\\\nd\\\re\n")
        let quoted = Self.writer(try Support.unloadOptions(Support.option("ADDQUOTES"), Support.option("ESCAPE"), Support.option("DELIMITER", ",")))
        #expect(Self.text(try quoted.line(["1", "say \"hi\", it's"])) == "\"1\",\"say \\\"hi\\\"\\, it\\'s\"\n")
    }

    @Test("CSV: a field in double quotes when it holds the delimiter, a double quote, CR or LF, its quotes doubled; HEADER names the columns (dg/r_UNLOAD.html)")
    func csv() throws {
        let writer = Self.writer(try Support.unloadOptions(Support.option("CSV"), Support.option("HEADER")), names: ["id", "note", "born"],
                                 characters: [false, true, false])
        #expect(Self.text(try writer.header()) == "id,note,born\n")
        #expect(Self.text(try writer.line(["1", "it's", "2024-03-01"])) == "1,it's,2024-03-01\n")
        #expect(Self.text(try writer.line(["2", "back\\slash é", nil])) == "2,back\\slash é,\n")
        #expect(Self.text(try writer.line(["3", "a,b \"c\"\nd", "x"])) == "3,\"a,b \"\"c\"\"\nd\",x\n")
    }

    @Test("FIXEDWIDTH pads each field to its width and refuses a wider value; a NULL AS wider than a column is an empty field for other types and an error for character columns (dg/r_UNLOAD.html)")
    func fixedWidth() throws {
        let writer = Self.writer(try Support.unloadOptions(Support.option("FIXEDWIDTH", "id:3,note:4")))
        #expect(Self.text(try writer.line(["1", "é"])) == "1  é   \n")
        #expect(Self.text(try writer.line([nil, nil])) == "       \n")
        #expect(throws: RedshiftStandInLoadSentences.tooWide("note", width: 4)) { try writer.line(["1", "abcde"]) }
        let nulls = Self.writer(try Support.unloadOptions(Support.option("FIXEDWIDTH", "id:2,note:2"), Support.option("NULL AS", "NULL")))
        #expect(Self.text(try nulls.line([nil, "ab"])) == "  ab\n")
        #expect(throws: RedshiftStandInLoadSentences.tooWide("note", width: 2)) { try nulls.line(["1", nil]) }
    }

    @Test("Files are named <prefix>0000_part_00 and on, <prefix>000 and on with PARALLEL OFF, a new one past MAXFILESIZE each with the header, .gz with GZIP unless EXTENSION names one; no rows still write one file (dg/r_UNLOAD.html)")
    func files() throws {
        let loader = RedshiftStandInLoader(configuration: RedshiftStandInAWSTestSupport.configuration(), host: RedshiftStandInAWSMemoryHost())
        let rows: [[String?]] = [["1", "one"], ["2", "two"], ["3", "three"]]
        var options = try Support.unloadOptions(Support.option("HEADER"))
        options.maxFileSize = 20
        let split = try loader.unloadFiles(rows, key: "puggledb/t/rows_", options: options, writer: Self.writer(options))
        #expect(split.map(\.key) == ["puggledb/t/rows_0000_part_00", "puggledb/t/rows_0000_part_01"])
        #expect(split.map { String(decoding: $0.data, as: UTF8.self) } == ["id|note\n1|one\n2|two\n", "id|note\n3|three\n"])
        #expect(split.map(\.rows) == [2, 1])
        let serial = try Support.unloadOptions(Support.option("PARALLEL", "OFF"), Support.option("GZIP"))
        let zipped = try loader.unloadFiles(rows, key: "p/", options: serial, writer: Self.writer(serial))
        #expect(zipped.map(\.key) == ["p/000.gz"])
        #expect(RedshiftStandInGzip.gunzip(try #require(zipped.first).data) == Data("1|one\n2|two\n3|three\n".utf8))
        let named = try Support.unloadOptions(Support.option("GZIP"), Support.option("EXTENSION", "txt"))
        #expect(try loader.unloadFiles([], key: "p/", options: named, writer: Self.writer(named)).map(\.key) == ["p/0000_part_00.txt"])
    }

    @Test("The manifest lists each file's URL and length, as Redshift writes it (dg/r_UNLOAD_command_examples.html)")
    func manifest() {
        let data = RedshiftStandInLoadSQL.unloadManifest([("s3://b/p/0000_part_00", 12), ("s3://b/p/0000_part_01", 7)])
        #expect(String(decoding: data, as: UTF8.self) == """
            {
              "entries": [
                {"url":"s3://b/p/0000_part_00", "meta": { "content_length": 12 }},
                {"url":"s3://b/p/0000_part_01", "meta": { "content_length": 7 }}
              ]
            }

            """)
        let entries = RedshiftStandInLoadSQL.manifestEntries(data)
        #expect(entries?.map(\.url) == ["s3://b/p/0000_part_00", "s3://b/p/0000_part_01"])
    }

    @Test("GZIP files round-trip, empty ones too, and what isn't GZIP reads as nothing (dg/copy-parameters-file-compression.html)")
    func gzip() {
        let text = Data(String(repeating: "1|one\n", count: 5000).utf8)
        #expect(RedshiftStandInGzip.gunzip(RedshiftStandInGzip.gzip(text)) == text)
        #expect(RedshiftStandInGzip.gunzip(RedshiftStandInGzip.gzip(Data())) == Data())
        #expect(RedshiftStandInGzip.gunzip(Data("not gzip".utf8)) == nil)
        #expect(RedshiftStandInGzip.gunzip(RedshiftStandInGzip.gzip(text), limit: 100) == nil)
    }
}

// MARK: - COPY and UNLOAD against a scripted server

/// A server the loader talks to in these tests: it answers the catalog query with a table's columns, refuses the values
/// it's told to when the loader checks them, answers the rest with `selectRows`, and keeps everything sent.
final class RedshiftStandInLoadTestServer: Sendable {
    struct Script: Sendable {
        /// The catalog's rows for the table: schema, name, kind, INSERT privilege, user, then each column.
        var table: [[String?]] = []
        /// The ordinals (from 1) of the values `pg_input_is_valid` refuses.
        var refused: [Int] = []
        /// What every other query returns: an UNLOAD's.
        var selectRows = RedshiftStandInRows()
        /// The probe's types.
        var types: [String?] = []
        /// SQL whose statement the server refuses, by a part of its text.
        var failing: [String: RedshiftStandInWireNotice] = [:]
    }

    let script: Script
    private let log = OSAllocatedUnfairLock<(sent: [String], history: [String])>(initialState: ([], []))

    init(_ script: Script) {
        self.script = script
    }

    var sent: [String] { log.withLock { $0.sent } }
    var history: [String] { log.withLock { $0.history } }

    /// A table's catalog rows: `columns` as (name, typname, format_type, atttypmod, NOT NULL, default, identity).
    static func table(_ name: String, schema: String = "public", user: String = "puggle", insert: Bool = true,
                      columns: [(String, String, String, Int, Bool, Bool, String)]) -> [[String?]] {
        columns.map { column in
            ["16384", schema, name, "r", insert ? "t" : "f", user, column.0, column.1, column.2, String(column.3), column.4 ? "t" : "f", column.5 ? "t" : "f",
             column.6]
        }
    }

    func answer(_ sql: String) throws -> [RedshiftStandInRows] {
        log.withLock { $0.sent.append(sql) }
        for (part, notice) in script.failing where sql.contains(part) { throw RedshiftStandInBackendRefusal(notice: notice) }
        if sql.contains("pg_catalog.to_regclass") {
            return [RedshiftStandInRows(columns: [], rows: script.table, tag: "SELECT \(script.table.count)")]
        }
        if sql.contains("pg_input_is_valid") {
            return [RedshiftStandInRows(columns: ["n"], rows: script.refused.map { [String($0)] }, tag: "SELECT")]
        }
        if sql.contains("pg_typeof") { return [RedshiftStandInRows(columns: [], rows: [script.types], tag: "SELECT 1")] }
        if sql.hasPrefix("INSERT") { return [RedshiftStandInRows(tag: "INSERT 0 1")] }
        if ["BEGIN", "COMMIT", "ROLLBACK"].contains(sql) { return [RedshiftStandInRows(tag: sql)] }
        return [script.selectRows]
    }

    func context(_ session: RedshiftStandInSQLSession, target: String = "puggledb-test", queryID: Int64 = 1234) -> RedshiftStandInLoader.Context {
        RedshiftStandInLoader.Context(session: session, target: target, queryID: queryID, connection: { [self] sql in try answer(sql) },
                                      superuser: { [self] sql in
                                          log.withLock { $0.history.append(sql) }
                                          return []
                                      })
    }
}

@Suite("Redshift stand-in loader: COPY and UNLOAD against a scripted server")
struct RedshiftStandInLoaderTests {
    typealias Support = RedshiftStandInLoadTestSupport
    typealias Server = RedshiftStandInLoadTestServer

    static let configuration = RedshiftStandInAWSTestSupport.configuration()
    static let session = RedshiftStandInSQLSession(user: "puggle", database: "dev", processID: 4242)
    static let now = Date(timeIntervalSince1970: 1_733_000_000)

    static func loader() -> (RedshiftStandInLoader, RedshiftStandInAWSMemoryHost) {
        let host = RedshiftStandInAWSMemoryHost(controlPlane: RedshiftStandInControlPlane(configuration: configuration))
        return (RedshiftStandInLoader(configuration: configuration, host: host, now: { now }), host)
    }

    static let salesTable = Server.table("sales", columns: [
        ("id", "int8", "bigint", -1, false, false, ""), ("note", "varchar", "character varying(256)", 260, false, false, ""),
        ("amount", "numeric", "numeric(18,2)", (18 << 16 | 2) + 4, false, false, ""), ("flag", "bool", "boolean", -1, false, false, ""),
        ("born", "date", "date", -1, false, false, ""),
    ])

    static func copy(_ table: String = "sales", columns: [String]? = nil, from location: String, role: String = RedshiftStandInLoadTestSupport.copyRole,
                     _ options: RedshiftStandInLoadOption...) -> RedshiftStandInLoadStatement {
        RedshiftStandInLoadStatement(kind: .copy, table: table, columns: columns, location: location, authorization: [Support.option("IAM_ROLE", role)],
                                     options: options, logText: "COPY \(table) FROM '\(location)'")
    }

    static let copyRole = RedshiftStandInLoadTestSupport.copyRole

    @Test("COPY of a CSV file with a header: every value converted as Redshift converts it, inserted on the session's connection as one INSERT; INFO says how many loaded, the tag is COPY, and the history goes on the superuser's (dg/r_COPY.html, dg/copy-parameters-data-format.html)")
    func copyCSV() async throws {
        let (loader, host) = Self.loader()
        let file = "id,note,amount,flag,born\n1,it's,12.50,t,2024-03-01\n2,back\\slash é,-0.25,f,1999-12-31\n3,,,,\n"
        host.objectStore.put(Data(file.utf8), bucket: "puggledb-test-data", key: "puggledb/sales/rows_000")
        let server = Server(.init(table: Self.salesTable))
        let statement = Self.copy(from: "s3://puggledb-test-data/puggledb/sales/", Support.option("CSV"), Support.option("IGNOREHEADER", "1"),
                                  Support.option("EMPTYASNULL"))
        let result = try await loader.run(statement, in: server.context(Self.session))
        #expect(result.commandTag == "COPY" && result.rowCount == 3)
        #expect(result.notices == [RedshiftStandInNotice(message: "Load into table 'sales' completed, 3 record(s) loaded successfully.")])
        let inserts = server.sent.filter { $0.hasPrefix("INSERT") }
        #expect(inserts == ["INSERT INTO \"public\".\"sales\" (\"id\", \"note\", \"amount\", \"flag\", \"born\") VALUES "
            + "(E'1', E'it''s', E'12.50', E'true', E'2024-03-01'), (E'2', E'back\\\\slash é', E'-0.25', E'false', E'1999-12-31'), (E'3', NULL, NULL, NULL, NULL)"])
        let history = server.history.joined(separator: "\n")
        #expect(history.contains("INSERT INTO pg_standin.load_history"))
        #expect(history.contains("E'completed', 3, "))
        #expect(history.contains("pg_standin.load_files") && history.contains("E's3://puggledb-test-data/puggledb/sales/rows_000', 3, "))
        #expect(!history.contains("pg_standin.load_errors"))
    }

    @Test("COPY with NOLOAD checks the files and loads nothing; with MANIFEST it reads the files the manifest lists, a missing mandatory one refused (dg/copy-parameters-data-load.html, dg/loading-data-files-using-manifest.html)")
    func noLoadAndManifest() async throws {
        let (loader, host) = Self.loader()
        host.objectStore.put(Data("1|a\n".utf8), bucket: "puggledb-test-data", key: "puggledb/m/a")
        host.objectStore.put(Data("2|b\n3|c\n".utf8), bucket: "puggledb-test-data", key: "puggledb/m/b")
        let manifest = "{\"entries\": [{\"url\": \"s3://puggledb-test-data/puggledb/m/a\", \"mandatory\": true}, {\"url\": \"s3://puggledb-test-data/puggledb/m/b\"}]}"
        host.objectStore.put(Data(manifest.utf8), bucket: "puggledb-test-data", key: "puggledb/m.manifest")
        let table = Server.table("pairs", columns: [("id", "int8", "bigint", -1, false, false, ""), ("note", "text", "text", -1, false, false, "")])
        let checked = Server(.init(table: table))
        let noLoad = try await loader.run(Self.copy("pairs", from: "s3://puggledb-test-data/puggledb/m/", Support.option("NOLOAD")),
                                          in: checked.context(Self.session))
        #expect(noLoad.rowCount == 0 && !checked.sent.contains { $0.hasPrefix("INSERT") })
        let listed = Server(.init(table: table))
        let loaded = try await loader.run(Self.copy("pairs", from: "s3://puggledb-test-data/puggledb/m.manifest", Support.option("MANIFEST")),
                                          in: listed.context(Self.session))
        #expect(loaded.rowCount == 3)
        let missing = "{\"entries\": [{\"url\": \"s3://puggledb-test-data/puggledb/m/gone\", \"mandatory\": true}]}"
        host.objectStore.put(Data(missing.utf8), bucket: "puggledb-test-data", key: "puggledb/gone.manifest")
        let refusal = await Support.refusal {
            try await loader.run(Self.copy("pairs", from: "s3://puggledb-test-data/puggledb/gone.manifest", Support.option("MANIFEST")),
                                 in: Server(.init(table: table)).context(Self.session))
        }
        #expect(refusal?.code == "XX000" && refusal?.detail?.contains("code:      1212") == true)
        let prefix = await Support.refusal {
            try await loader.run(Self.copy("pairs", from: "s3://puggledb-test-data/puggledb/nothing-here/"), in: Server(.init(table: table)).context(Self.session))
        }
        #expect(prefix?.message == "The specified S3 prefix 'puggledb/nothing-here/' does not exist")
    }

    @Test("COPY of GZIP files, and of files that aren't GZIP (dg/copy-parameters-file-compression.html)")
    func gzip() async throws {
        let (loader, host) = Self.loader()
        host.objectStore.put(RedshiftStandInGzip.gzip(Data("1|a\n2|b\n".utf8)), bucket: "puggledb-test-data", key: "puggledb/z/rows.gz")
        let table = Server.table("pairs", columns: [("id", "int8", "bigint", -1, false, false, ""), ("note", "text", "text", -1, false, false, "")])
        let result = try await loader.run(Self.copy("pairs", from: "s3://puggledb-test-data/puggledb/z/", Support.option("GZIP")),
                                          in: Server(.init(table: table)).context(Self.session))
        #expect(result.rowCount == 2)
        host.objectStore.put(Data("plain".utf8), bucket: "puggledb-test-data", key: "puggledb/y/rows")
        let refusal = await Support.refusal {
            try await loader.run(Self.copy("pairs", from: "s3://puggledb-test-data/puggledb/y/", Support.option("GZIP")),
                                 in: Server(.init(table: table)).context(Self.session))
        }
        #expect(refusal?.code == "XX000" && refusal?.detail?.contains("code:      1216") == true)
    }

    @Test("COPY that reaches MAXERROR fails in Redshift's words, loads nothing and records the rows it couldn't load; below MAXERROR it loads the rest and says how many it left out (dg/copy-parameters-data-load.html, dg/r_STL_LOAD_ERRORS.html)")
    func maxError() async throws {
        let (loader, host) = Self.loader()
        host.objectStore.put(Data("1,one\nabc,two\n3,three\n".utf8), bucket: "puggledb-test-data", key: "puggledb/n/rows_000")
        let table = Server.table("n", columns: [("id", "int8", "bigint", -1, false, false, ""), ("note", "varchar", "character varying(256)", 260, false, false, "")])
        let failing = Server(.init(table: table))
        let refusal = await Support.refusal {
            try await loader.run(Self.copy("n", from: "s3://puggledb-test-data/puggledb/n/", Support.option("CSV")), in: failing.context(Self.session))
        }
        #expect(refusal == RedshiftStandInRefusal(code: "XX000", message: "Load into table 'n' failed.  Check 'stl_load_errors' system table for details.",
                                                  rule: "load.copy", logText: "COPY n FROM 's3://puggledb-test-data/puggledb/n/'"))
        #expect(!failing.sent.contains { $0.hasPrefix("INSERT") })
        let history = failing.history.joined(separator: "\n")
        #expect(history.contains("E'aborted', 0, "))
        #expect(history.contains("INSERT INTO pg_standin.load_errors"))
        #expect(history.contains("E's3://puggledb-test-data/puggledb/n/rows_000', 2, E'id', E'int8', E'', 0, E'abc,two', E'abc', 1207, "
                                 + "E'Invalid digit, Value ''a'', Pos 0, Type: Long'"))
        let tolerant = Server(.init(table: table))
        let result = try await loader.run(Self.copy("n", from: "s3://puggledb-test-data/puggledb/n/", Support.option("CSV"), Support.option("MAXERROR", "5")),
                                          in: tolerant.context(Self.session))
        #expect(result.rowCount == 2)
        #expect(result.notices.map(\.message) == ["Load into table 'n' completed, 2 record(s) loaded successfully.",
                                                  "Load into table 'n' completed, 1 record(s) could not be loaded.  Check 'stl_load_errors' system table for details."])
        #expect(tolerant.sent.filter { $0.hasPrefix("INSERT") } == ["INSERT INTO \"public\".\"n\" (\"id\", \"note\") VALUES (E'1', E'one'), (E'3', E'three')"])
        let serverless = RedshiftStandInSQLSession(user: "puggle", database: "dev", deployment: .serverless, processID: 4243)
        let onWorkgroup = await Support.refusal {
            try await loader.run(Self.copy("n", from: "s3://puggledb-test-data/puggledb/n/", Support.option("CSV")),
                                 in: Server(.init(table: table)).context(serverless, target: "puggledb-wg"))
        }
        #expect(onWorkgroup?.message == "Load into table 'n' failed.  Check 'sys_load_error_detail' system table for details.")
    }

    @Test("Values only the server reads are checked there in one statement: a refused date is a 1205 row, NULL with ACCEPTANYDATE (dg/copy-parameters-data-conversion.html)")
    func serverChecks() async throws {
        let (loader, host) = Self.loader()
        host.objectStore.put(Data("1|March 1, 2024\n2|someday\n".utf8), bucket: "puggledb-test-data", key: "puggledb/d/rows")
        let table = Server.table("days", columns: [("id", "int8", "bigint", -1, false, false, ""), ("born", "date", "date", -1, false, false, "")])
        let server = Server(.init(table: table, refused: [2]))
        let result = try await loader.run(Self.copy("days", from: "s3://puggledb-test-data/puggledb/d/", Support.option("DATEFORMAT", "auto"),
                                                    Support.option("MAXERROR", "10")), in: server.context(Self.session))
        #expect(result.rowCount == 1)
        #expect(server.sent.filter { $0.contains("pg_input_is_valid") }.count == 1)
        #expect(server.sent.filter { $0.hasPrefix("INSERT") } == ["INSERT INTO \"public\".\"days\" (\"id\", \"born\") VALUES (E'1', E'March 1, 2024')"])
        #expect(server.history.joined().contains("1205, E'Error in Date value or format [auto]'"))
        let accepting = Server(.init(table: table, refused: [2]))
        let anyDate = try await loader.run(Self.copy("days", from: "s3://puggledb-test-data/puggledb/d/", Support.option("DATEFORMAT", "auto"),
                                                     Support.option("ACCEPTANYDATE")), in: accepting.context(Self.session))
        #expect(anyDate.rowCount == 2)
        #expect(accepting.sent.filter { $0.hasPrefix("INSERT") } == ["INSERT INTO \"public\".\"days\" (\"id\", \"born\") VALUES (E'1', E'March 1, 2024'), (E'2', NULL)"])
    }

    @Test("COPY's table: one that isn't there, one the user may not insert into, a column list naming a column twice or one the table lacks, and an IDENTITY column without EXPLICIT_IDS (dg/r_COPY.html, dg/copy-parameters-column-mapping.html)")
    func tables() async throws {
        let (loader, host) = Self.loader()
        host.objectStore.put(Data("1|a\n".utf8), bucket: "puggledb-test-data", key: "puggledb/t/rows")
        let location = "s3://puggledb-test-data/puggledb/t/"
        let missing = await Support.refusal { try await loader.run(Self.copy("nowhere", from: location), in: Server(.init()).context(Self.session)) }
        #expect(missing?.code == "42P01" && missing?.message == "Cannot COPY into nonexistent table nowhere")
        let readOnly = Server.table("pairs", insert: false, columns: [("id", "int8", "bigint", -1, false, false, "")])
        let denied = await Support.refusal { try await loader.run(Self.copy("pairs", from: location), in: Server(.init(table: readOnly)).context(Self.session)) }
        #expect(denied?.code == "42501" && denied?.message == "permission denied for relation pairs")
        let identity = Server.table("ids", columns: [("id", "int8", "bigint", -1, true, false, "a"), ("note", "text", "text", -1, false, false, "")])
        let twice = await Support.refusal {
            try await loader.run(Self.copy("ids", columns: ["note", "note"], from: location), in: Server(.init(table: identity)).context(Self.session))
        }
        #expect(twice?.code == "42701")
        let lacking = await Support.refusal {
            try await loader.run(Self.copy("ids", columns: ["other"], from: location), in: Server(.init(table: identity)).context(Self.session))
        }
        #expect(lacking?.code == "42703" && lacking?.message == "column \"other\" of relation \"ids\" does not exist")
        let generated = await Support.refusal {
            try await loader.run(Self.copy("ids", columns: ["id", "note"], from: location), in: Server(.init(table: identity)).context(Self.session))
        }
        #expect(generated?.code == "0A000" && generated?.isGap == false)
        host.objectStore.put(Data("a\n".utf8), bucket: "puggledb-test-data", key: "puggledb/i1/rows")
        let generating = Server(.init(table: identity))
        _ = try await loader.run(Self.copy("ids", from: "s3://puggledb-test-data/puggledb/i1/"), in: generating.context(Self.session))
        #expect(generating.sent.filter { $0.hasPrefix("INSERT") } == ["INSERT INTO \"public\".\"ids\" (\"note\") VALUES (E'a')"])
        host.objectStore.put(Data("7|a\n".utf8), bucket: "puggledb-test-data", key: "puggledb/i2/rows")
        let explicit = Server(.init(table: identity))
        _ = try await loader.run(Self.copy("ids", from: "s3://puggledb-test-data/puggledb/i2/", Support.option("EXPLICIT_IDS")), in: explicit.context(Self.session))
        #expect(explicit.sent.filter { $0.hasPrefix("INSERT") }
            == ["INSERT INTO \"public\".\"ids\" (\"id\", \"note\") OVERRIDING SYSTEM VALUE VALUES (E'7', E'a')"])
    }

    @Test("IAM roles: the role must be attached to the cluster or namespace; IAM_ROLE default is the first attached; a chained role's session reaches what that role reaches; the test keys are the test user (dg/copy-parameters-authorization.html)")
    func roles() async throws {
        let (loader, _) = Self.loader()
        let context = Server(.init()).context(Self.session)
        func access(_ authorization: RedshiftStandInLoadOption...) async throws -> RedshiftStandInLoader.Access {
            try await loader.access(for: RedshiftStandInLoadStatement(kind: .copy, table: "t", location: Support.location, authorization: authorization), in: context)
        }
        #expect(try await access(Support.option("IAM_ROLE", Self.copyRole)) == .init(principal: .role("puggledb-copy"), roleARN: Self.copyRole))
        #expect(try await access(Support.option("IAM_ROLE", "default")) == .init(principal: .role("puggledb-copy"), roleARN: Self.copyRole))
        #expect(try await access(Support.option("CREDENTIALS", "aws_iam_role=\(Self.copyRole)")).roleARN == Self.copyRole)
        let chained = try await access(Support.option("IAM_ROLE", "\(Self.copyRole),\(Support.samlRole)"))
        #expect(chained == .init(principal: .role("puggledb-saml"), roleARN: Support.samlRole))
        #expect(throws: RedshiftStandInLoadProblem.self) { try loader.check(bucket: "puggledb-test-data", access: chained, region: nil, doing: "x", in: context) }
        let keys = try await access(Support.option("ACCESS_KEY_ID", Self.configuration.accessKeyID), Support.option("SECRET_ACCESS_KEY", Self.configuration.secretAccessKey))
        #expect(keys == .init(principal: .testUser, roleARN: nil))
        do {
            _ = try await access(Support.option("IAM_ROLE", Support.otherRole))
            Issue.record("puggledb-other was taken on")
        } catch let problem as RedshiftStandInLoadProblem {
            #expect(problem.message == "User arn:aws:redshift:us-east-1:123456789012:dbuser:puggledb-test/puggle is not authorized to assume IAM Role "
                + Support.otherRole)
            #expect(problem.detail?.contains("code:      8001") == true && problem.detail?.contains("context:   IAM Role=\(Support.otherRole)") == true)
            #expect(problem.detail?.contains("query:     1234") == true)
        }
        do {
            _ = try await access(Support.option("ACCESS_KEY_ID", "AKIAWRONGWRONGWRONG1"), Support.option("SECRET_ACCESS_KEY", "x"))
            Issue.record("a wrong key was taken")
        } catch let problem as RedshiftStandInLoadProblem {
            #expect(problem.message.hasPrefix("S3ServiceException:The AWS Access Key Id you provided does not exist in our records.,Status 403,Error InvalidAccessKeyId,"))
        }
        do {
            _ = try await access(Support.option("CREDENTIALS", "nonsense"))
            Issue.record("nonsense credentials were taken")
        } catch let problem as RedshiftStandInLoadProblem {
            #expect(problem == RedshiftStandInLoadSentences.invalidCredentials)
        }
    }

    @Test("Amazon S3's errors as Redshift reports them: the private bucket is Access Denied, a bucket that isn't there NoSuchBucket, and another REGION a redirect (dg/copy-parameters-data-source-s3.html)")
    func buckets() async throws {
        let (loader, _) = Self.loader()
        let context = Server(.init()).context(Self.session)
        let access = RedshiftStandInLoader.Access(principal: .role("puggledb-copy"), roleARN: Self.copyRole)
        func message(_ bucket: String, region: String? = nil) -> String? {
            do {
                try loader.check(bucket: bucket, access: access, region: region, doing: "s3://\(bucket)/x", in: context)
                return nil
            } catch {
                return (error as? RedshiftStandInLoadProblem)?.message
            }
        }
        #expect(message("puggledb-test-data") == nil)
        #expect(message("puggledb-private")?.hasPrefix("S3ServiceException:Access Denied,Status 403,Error AccessDenied,Rid ") == true)
        #expect(message("no-such-bucket")?.hasPrefix("S3ServiceException:The specified bucket does not exist,Status 404,Error NoSuchBucket,") == true)
        #expect(message("puggledb-test-data", region: "us-west-2")?.contains("Status 301,Error PermanentRedirect") == true)
        #expect(message("puggledb-test-data", region: "US-EAST-1") == nil)
    }

    @Test("A refusal inside a transaction block fails the block on the server too; a block already failed refuses in the server's words (dg/r_COPY.html)")
    func transactionBlocks() async throws {
        let (loader, _) = Self.loader()
        var inBlock = Self.session
        inBlock.transactionStatus = UInt8(ascii: "T")
        let server = Server(.init())
        let refusal = await Support.refusal { try await loader.run(Self.copy("nowhere", from: Support.location), in: server.context(inBlock)) }
        #expect(refusal?.code == "42P01")
        #expect(server.sent.last?.hasPrefix("SELECT pg_standin.refuse(") == true)
        var failed = Self.session
        failed.transactionStatus = UInt8(ascii: "E")
        let aborted = "current transaction is aborted, commands ignored until end of transaction block"
        let blocked = Server(.init(failing: ["SELECT 1": RedshiftStandInWireNotice(severity: "ERROR", code: "25P02", message: aborted)]))
        let refused = await Support.refusal { try await loader.run(Self.copy("sales", from: Support.location), in: blocked.context(failed)) }
        #expect(refused?.code == "25P02" && refused?.message == aborted && blocked.sent == ["SELECT 1"])
    }

    @Test("UNLOAD writes <prefix>0000_part_00 with the query's rows, refuses a destination that isn't empty unless ALLOWOVERWRITE, writes a manifest when asked, and records each unload (dg/r_UNLOAD.html)")
    func unload() async throws {
        let (loader, host) = Self.loader()
        let rows = RedshiftStandInRows(columns: ["id", "note"], rows: [["1", "one"], ["abc", "two"], ["3", nil]], tag: "SELECT 3")
        let server = Server(.init(selectRows: rows))
        func statement(_ options: RedshiftStandInLoadOption...) -> RedshiftStandInLoadStatement {
            RedshiftStandInLoadStatement(kind: .unload, query: "SELECT id, note FROM pairs ORDER BY id", location: "s3://puggledb-test-data/puggledb/u/rows_",
                                         authorization: [Support.option("IAM_ROLE", "default")], options: options, logText: "UNLOAD")
        }
        let first = try await loader.run(statement(Support.option("CSV"), Support.option("HEADER"), Support.option("MANIFEST")), in: server.context(Self.session))
        #expect(first == RedshiftStandInLoadResult(commandTag: "UNLOAD", notices: [RedshiftStandInNotice(message: "UNLOAD completed, 3 record(s) unloaded successfully.")],
                                                   rowCount: 3))
        let store = host.objectStore
        #expect(store.keys(bucket: "puggledb-test-data", prefix: "puggledb/u/") == ["puggledb/u/rows_0000_part_00", "puggledb/u/rows_manifest"])
        #expect(store.object(bucket: "puggledb-test-data", key: "puggledb/u/rows_0000_part_00")?.data == Data("id,note\n1,one\nabc,two\n3,\n".utf8))
        let manifest = try #require(store.object(bucket: "puggledb-test-data", key: "puggledb/u/rows_manifest")?.data)
        #expect(RedshiftStandInLoadSQL.manifestEntries(manifest)?.map(\.url) == ["s3://puggledb-test-data/puggledb/u/rows_0000_part_00"])
        let history = server.history.joined(separator: "\n")
        #expect(history.contains("pg_standin.unload_history") && history.contains("pg_standin.unload_files"))
        let again = await Support.refusal { try await loader.run(statement(Support.option("CSV")), in: server.context(Self.session)) }
        #expect(again?.code == "XX000")
        #expect(again?.message == "Specified unload destination on S3 is not empty. Consider using a different bucket / prefix, manifest file, cleaning existing files, "
            + "or using the ALLOWOVERWRITE option.")
        let overwritten = try await loader.run(statement(Support.option("ALLOWOVERWRITE"), Support.option("PARALLEL", "OFF")), in: server.context(Self.session))
        #expect(overwritten.rowCount == 3)
        #expect(store.object(bucket: "puggledb-test-data", key: "puggledb/u/rows_000")?.data == Data("1|one\nabc|two\n3|\n".utf8))
        _ = try await loader.run(statement(Support.option("CLEANPATH")), in: server.context(Self.session))
        #expect(store.keys(bucket: "puggledb-test-data", prefix: "puggledb/u/") == ["puggledb/u/rows_0000_part_00"])
    }

    @Test("UNLOAD takes a SELECT without a LIMIT in its outer SELECT; ESCAPE asks the server for the columns' types so only character columns are escaped (dg/r_UNLOAD.html)")
    func unloadQueries() async throws {
        let (loader, host) = Self.loader()
        func statement(_ query: String, _ options: RedshiftStandInLoadOption...) -> RedshiftStandInLoadStatement {
            RedshiftStandInLoadStatement(kind: .unload, query: query, location: "s3://puggledb-test-data/puggledb/q/\(UUID().uuidString)/",
                                         authorization: [Support.option("IAM_ROLE", Self.copyRole)], options: options, logText: "UNLOAD")
        }
        let limited = await Support.refusal {
            try await loader.run(statement("SELECT * FROM pairs LIMIT 10"), in: Server(.init()).context(Self.session))
        }
        #expect(limited?.message == "Limit clause is not supported in the outer select of an UNLOAD query")
        let inner = try await loader.run(statement("SELECT * FROM (SELECT * FROM pairs LIMIT 10) AS p"),
                                         in: Server(.init(selectRows: RedshiftStandInRows(columns: ["a"], rows: [["1"]]))).context(Self.session))
        #expect(inner.rowCount == 1)
        let notSelect = await Support.refusal { try await loader.run(statement("DELETE FROM pairs"), in: Server(.init()).context(Self.session)) }
        #expect(notSelect?.message == "UNLOAD needs a SELECT query")
        let rows = RedshiftStandInRows(columns: ["id", "note"], rows: [["1|2", "a|b"]])
        let server = Server(.init(selectRows: rows, types: ["text", "character varying"]))
        let escaped = statement("SELECT id::text, note FROM pairs", Support.option("ESCAPE"))
        _ = try await loader.run(escaped, in: server.context(Self.session))
        #expect(server.sent.contains { $0.contains("pg_catalog.pg_typeof(q.c1)::text") })
        let key = String(escaped.location.dropFirst("s3://puggledb-test-data/".count)) + "0000_part_00"
        #expect(host.objectStore.object(bucket: "puggledb-test-data", key: key)?.data == Data("1\\|2|a\\|b\n".utf8))
    }
}
