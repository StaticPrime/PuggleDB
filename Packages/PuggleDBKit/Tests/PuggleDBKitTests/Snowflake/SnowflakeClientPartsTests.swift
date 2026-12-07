import Compression
import Foundation
import Testing
@testable import PuggleDBKit

private func rowType(_ type: String, precision: Int? = nil, scale: Int? = nil, length: Int? = nil, fields: [SnowflakeRowType]? = nil) -> SnowflakeRowType {
    SnowflakeRowType(name: "C", type: type, precision: precision, scale: scale, length: length, fields: fields)
}

@Suite("Snowflake values")
struct SnowflakeWireValueTests {
    @Test("JSON results' values read as canonical text")
    func canonical() {
        let utc = TimeZone(identifier: "UTC")!
        func text(_ value: String, _ type: SnowflakeRowType, zone: TimeZone = utc) -> String {
            SnowflakeWireValues.canonical(value, type: type, timeZone: zone)
        }
        #expect(text("12.5", rowType("fixed", precision: 10, scale: 2)) == "12.50")
        #expect(text("3", rowType("fixed", precision: 10, scale: 2)) == "3.00")
        #expect(text("-1.25", rowType("fixed", precision: 10, scale: 2)) == "-1.25")
        #expect(text("42", rowType("fixed", precision: 38, scale: 0)) == "42")
        #expect(text("1.000000000000000e+100", rowType("real")) == "1e+100")
        #expect(text("0.25", rowType("real")) == "0.25")
        #expect(text("inf", rowType("real")) == "inf")
        #expect(text("-inf", rowType("real")) == "-inf")
        #expect(text("NaN", rowType("real")) == "NaN")
        #expect(text("cafe", rowType("binary")) == "CAFE")
        #expect(text("1", rowType("boolean")) == "true")
        #expect(text("false", rowType("boolean")) == "false")
        #expect(text("19782", rowType("date")) == "2024-02-29")
        #expect(text("-1", rowType("date")) == "1969-12-31")
        #expect(text("36672.123000000", rowType("time", scale: 9)) == "10:11:12.123")
        #expect(text("0.000000000", rowType("time", scale: 9)) == "00:00:00")
        #expect(text("1704164645.000000000", rowType("timestamp_ntz", scale: 9)) == "2024-01-02 03:04:05")
        #expect(text("1704164645.123456789", rowType("timestamp_ntz", scale: 9)) == "2024-01-02 03:04:05.123456789")
        #expect(text("-1.500000000", rowType("timestamp_ntz", scale: 9)) == "1969-12-31 23:59:58.5")
        #expect(text("1704164645.000000000 1500", rowType("timestamp_tz", scale: 9)) == "2024-01-02 04:04:05 +01:00")
        #expect(text("1704164645.000000000 1140", rowType("timestamp_tz", scale: 9)) == "2024-01-01 22:04:05 -05:00")
        #expect(text("1704164645.123000000", rowType("timestamp_ltz", scale: 9)) == "2024-01-02 03:04:05.123 +00:00")
        let tokyo = TimeZone(identifier: "Asia/Tokyo")!
        #expect(text("1704164645.000000000", rowType("timestamp_ltz", scale: 9), zone: tokyo) == "2024-01-02 12:04:05 +09:00")
        #expect(text("[\n  1,\n  2\n]", rowType("array")) == "[\n  1,\n  2\n]")
        #expect(text("not a date", rowType("date")) == "not a date")
    }

    @Test("Column types read as SQL writes them")
    func typeNames() {
        #expect(SnowflakeWireValues.typeName(rowType("fixed", precision: 10, scale: 2)) == "NUMBER(10,2)")
        #expect(SnowflakeWireValues.typeName(rowType("text", length: 16_777_216)) == "VARCHAR(16777216)")
        #expect(SnowflakeWireValues.typeName(rowType("timestamp_tz", scale: 3)) == "TIMESTAMP_TZ(3)")
        #expect(SnowflakeWireValues.typeName(rowType("array", fields: [rowType("fixed", precision: 38, scale: 0)])) == "ARRAY(NUMBER(38,0))")
        #expect(SnowflakeWireValues.category(rowType("fixed", precision: 10, scale: 2)) == .decimal)
        #expect(SnowflakeWireValues.category(rowType("fixed", precision: 38, scale: 0)) == .integer)
        #expect(SnowflakeWireValues.category(rowType("timestamp_ltz")) == .timestampWithTimeZone)
        #expect(SnowflakeWireValues.category(rowType("variant")) == .json)
    }

    @Test("Bindings carry values in Snowflake's encodings, and as text when they aren't values of their type")
    func bindings() {
        func bound(_ text: String, _ type: String) -> String? { SnowflakeWireValues.bindValue(text, as: type) }
        #expect(bound("2024-02-29", "DATE") == "1709164800000")
        #expect(bound("1969-12-31", "DATE") == "-86400000")
        #expect(bound("10:11:12.123", "TIME") == "36672123000000")
        #expect(bound("2024-01-02 03:04:05.123456", "TIMESTAMP_NTZ") == "1704164645123456000")
        #expect(bound("1969-12-31 23:59:58.5", "TIMESTAMP_NTZ") == "-1500000000")
        #expect(bound("2024-01-02 04:04:05 +01:00", "TIMESTAMP_TZ") == "1704164645000000000 1500")
        #expect(bound("2024-01-02 03:04:05Z", "TIMESTAMP_LTZ") == "1704164645000000000")
        #expect(bound("2024-01-02 03:04:05", "TIMESTAMP_LTZ") == nil)
        #expect(bound("2024-02-30", "DATE") == nil)
        #expect(bound("yes", "BOOLEAN") == "true")
        #expect(bound("0xcafe", "BINARY") == "CAFE")
        #expect(bound("caf", "BINARY") == nil)
        #expect(bound("-12.50", "FIXED") == "-12.50")
        #expect(bound("1e3", "FIXED") == "1e3")
        #expect(bound("twelve", "FIXED") == nil)
        #expect(bound("1e+100", "REAL") == "1e+100")
        #expect(bound("x", "REAL") == nil)

        let parameters = SnowflakeClientConnection.bindings([
            RelationalParameter(value: "12", type: RelationalColumnType(name: "NUMBER(38,0)", category: .integer)),
            RelationalParameter(value: "soon", type: RelationalColumnType(name: "DATE", category: .date)),
            RelationalParameter(value: nil, type: RelationalColumnType(name: "BOOLEAN", category: .boolean)),
            RelationalParameter(value: "{\"a\": 1}", type: RelationalColumnType(name: "VARIANT", category: .json)),
        ])
        #expect(parameters["1"] == SnowflakeBinding(type: "FIXED", value: .single("12")))
        #expect(parameters["2"] == SnowflakeBinding(type: "TEXT", value: .single("soon")))
        #expect(parameters["3"] == SnowflakeBinding(type: "BOOLEAN", value: .single(nil)))
        #expect(parameters["4"] == SnowflakeBinding(type: "TEXT", value: .single("{\"a\": 1}")))

        let rows: [RelationalRow] = [["1", "2024-01-01"], ["2", "later"], [nil, nil]]
        let arrays = SnowflakeClientConnection.arrayBindings(types: [RelationalColumnType(name: "NUMBER", category: .integer),
                                                                     RelationalColumnType(name: "DATE", category: .date)], rows: rows[...])
        #expect(arrays["1"] == SnowflakeBinding(type: "FIXED", value: .array(["1", "2", nil])))
        #expect(arrays["2"] == SnowflakeBinding(type: "TEXT", value: .array(["2024-01-01", "later", nil])))
    }
}

@Suite("Snowflake statements")
struct SnowflakeStatementTests {
    @Test("A statement's first words are read past comments")
    func leadingWords() {
        #expect(SnowflakeStatementWords.leading("  -- note\n/* block */ begin transaction;", count: 2) == ["BEGIN", "TRANSACTION"])
        #expect(SnowflakeStatementWords.leading("// note\nCOMMIT", count: 2) == ["COMMIT"])
        #expect(SnowflakeStatementWords.leading("BEGIN\n  SELECT 1;\nEND;", count: 2) == ["BEGIN", "SELECT"])
        #expect(SnowflakeStatementWords.leading("(SELECT 1)", count: 2) == [])
        #expect(SnowflakeStatementWords.leading("/* never closed", count: 1) == [])
    }

    @Test("Transactions begin with BEGIN and START TRANSACTION, and end with COMMIT, ROLLBACK and DDL")
    func transactions() {
        func after(_ sql: String, type: Int? = nil, before: RelationalTransactionStatus = .idle) -> RelationalTransactionStatus? {
            SnowflakeClientConnection.transactionStatus(after: SnowflakeStatementWords.leading(sql, count: 2), type: type, before: before)
        }
        #expect(after("BEGIN") == .inTransaction)
        #expect(after("begin work") == .inTransaction)
        #expect(after("START TRANSACTION") == .inTransaction)
        #expect(after("BEGIN\n  LET x := 1;\nEND") == nil)
        #expect(after("COMMIT", before: .inTransaction) == .idle)
        #expect(after("ROLLBACK", before: .inTransaction) == .idle)
        #expect(after("CREATE TABLE T (A INT)", type: 0x6100, before: .inTransaction) == .idle)
        #expect(after("INSERT INTO T VALUES (1)", type: 0x3100, before: .inTransaction) == nil)
    }

    @Test("DML replies are counts in words, DDL replies a status line")
    func counts() {
        let inserted = [SnowflakeRowType(name: "number of rows inserted", type: "fixed"), SnowflakeRowType(name: "number of rows updated", type: "fixed")]
        #expect(SnowflakeResultReader.counts(columns: inserted, row: ["2", "1"])! == (3, "2 rows inserted, 1 row updated"))
        let joined = [SnowflakeRowType(name: "number of rows updated", type: "fixed"), SnowflakeRowType(name: "number of multi-joined rows updated", type: "fixed")]
        #expect(SnowflakeResultReader.counts(columns: joined, row: ["1", "4"])! == (1, "1 row updated"))
        #expect(SnowflakeResultReader.counts(columns: [SnowflakeRowType(name: "file", type: "text")], row: ["a.csv"]) == nil)
    }

    @Test("Long values are cut by characters, or by bytes for binary, and numbers never")
    func cutting() {
        #expect(SnowflakeResultReader.cut("héllo wörld", category: .text, limit: 5) == ("héllo", true))
        #expect(SnowflakeResultReader.cut("hi", category: .text, limit: 5) == ("hi", false))
        #expect(SnowflakeResultReader.cut("CAFEBABE", category: .binary, limit: 2) == ("CAFE", true))
        #expect(SnowflakeResultReader.cut("123456789", category: .integer, limit: 2) == ("123456789", false))
    }

    @Test("Chunks are unzipped when they're gzip and read as rows without the outer brackets")
    func chunks() throws {
        let gzip: [UInt8] = [0x1F, 0x8B, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x03]
        let body = Data(#"["1","a"],["2",null]"#.utf8)
        let deflated = try #require(SnowflakeStatementTests.deflate(body))
        var member = Data(gzip)
        member.append(deflated)
        var crc = CRC32()
        crc.update(Array(body))
        withUnsafeBytes(of: crc.value.littleEndian) { member.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(body.count).littleEndian) { member.append(contentsOf: $0) }
        let unzipped = try SnowflakeResultReader.unzipped(member, expected: body.count, number: 1)
        #expect(unzipped == body)
        #expect(try SnowflakeResultReader.unzipped(body, expected: body.count, number: 1) == body)
        let columns = [SnowflakeRowType(name: "N", type: "fixed", precision: 10, scale: 1), SnowflakeRowType(name: "S", type: "text")]
        let rows = try SnowflakeJSONResultDecoder().chunkRows(unzipped, columns: columns, timeZone: .gmt)
        #expect(rows == [["1.0", "a"], ["2.0", nil]])
    }

    static func deflate(_ data: Data) -> Data? {
        let capacity = data.count + 64
        var output = [UInt8](repeating: 0, count: capacity)
        let written = data.withUnsafeBytes { input in
            compression_encode_buffer(&output, capacity, input.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, COMPRESSION_ZLIB)
        }
        return written == 0 ? nil : Data(output.prefix(written))
    }
}

@Suite("Snowflake key-pair sign-in")
struct SnowflakeKeyPairTests {
    static let encryptedKey = """
        -----BEGIN ENCRYPTED PRIVATE KEY-----
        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
        -----END ENCRYPTED PRIVATE KEY-----
        """

    @Test("The token names the account, the user and the key's fingerprint, and is signed with RS256")
    func token() throws {
        let keyPair = try SnowflakeKeyPair(keyFile: Data(Self.encryptedKey.utf8), passphrase: "puggle")
        #expect(keyPair.fingerprint == "SHA256:dGRuY41VEO8637JdVLIywPuJVSU38K54UqIv7G7qvJA=")
        let token = try keyPair.token(account: "puggle", user: "alice", now: Date(timeIntervalSince1970: 1_700_000_000))
        let parts = token.split(separator: ".").map(String.init)
        #expect(parts.count == 3)
        func json(_ part: String) throws -> [String: Any] {
            var base64 = part.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
            let data = try #require(Data(base64Encoded: base64))
            let object = try JSONSerialization.jsonObject(with: data)
            return try #require(object as? [String: Any])
        }
        let header = try json(parts[0])
        #expect(header["alg"] as? String == "RS256")
        let claims = try json(parts[1])
        #expect(claims["iss"] as? String == "PUGGLE.ALICE.SHA256:dGRuY41VEO8637JdVLIywPuJVSU38K54UqIv7G7qvJA=")
        #expect(claims["sub"] as? String == "PUGGLE.ALICE")
        #expect(claims["iat"] as? Int == 1_700_000_000)
        #expect(claims["exp"] as? Int == 1_700_000_060)
        #expect(parts[2] == "nxmWmUMI0PVsa2E7QgHxrX0bpILBGq7EEYNWDdFUAEq345RcncrNRI21rETxdx364-3FfphTyWg5nk3hzMCMQoVtWhaJtiITBpPzBrcEozSLnd_Ad-w4EBQQ9VJ-KQ8wqgzRVKHsHT5JSvoWPrsNxMbRFuLTVR5Ed3fzFqrx0nLZfN8OyLL11aYMgWaFjwe-e1XCJpAkJLF4NY1xqiSlQ7N3-eqaKs_qCvJZj1JKY2vAZdksAHU2oNH1HdUpUKeLeIXswFe-jeqZwQmoJ3Boc0O7JX8XCjJDYxNhOeARb7wEPCJ_94B1kLw7lJNt7BIEvGIsShUQo3U3xaekE-4NaA")
    }

    @Test("Keys that can't sign in say why")
    func refusals() {
        #expect(throws: SnowflakeError.self) { try SnowflakeKeyPair(keyFile: Data(Self.encryptedKey.utf8), passphrase: "wrong") }
        #expect(throws: SnowflakeError.self) { try SnowflakeKeyPair(keyFile: Data(Self.encryptedKey.utf8), passphrase: nil) }
        #expect(throws: SnowflakeError.self) { try SnowflakeKeyPair(keyFile: Data("not a key".utf8), passphrase: nil) }
    }
}
