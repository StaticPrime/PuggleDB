import Foundation
import Testing
@testable import PuggleDBKit

@Suite("DAX: CBOR")
struct DAXCBORTests {
    @Test("Numbers and lengths take the fewest bytes, negative numbers included")
    func shortestForms() {
        var writer = DAXCBORWriter()
        for value: Int64 in [0, 23, 24, 255, 256, 65_535, 65_536, 4_294_967_295, 4_294_967_296, -1, -24, -25, -256, -257, Int64.min] {
            writer.int(value)
        }
        #expect(daxHex(writer.bytes) == daxHex(daxBytes("""
            00 17 18 18 18 ff 19 01 00 19 ff ff 1a 00 01 00 00 1a ff ff ff ff 1b 00 00 00 01 00 00 00 00
            20 37 38 18 38 ff 39 01 00 3b 7f ff ff ff ff ff ff ff
            """)))
        var text = DAXCBORWriter()
        text.text(String(repeating: "a", count: 24))
        #expect(Array(text.bytes.prefix(2)) == [0x78, 24])
    }

    @Test("Items read back as written, and the bytes match")
    func roundTrip() throws {
        let items: [DAXCBORItem] = [
            .unsigned(0), .unsigned(UInt64.max), .negative(0), .negative(UInt64.max), .bytes([1, 2, 3]), .text("héllo ✓"), .array([]),
            .array([.unsigned(1), .array([.text("x")])]), .map([DAXCBORPair(key: .unsigned(7), value: .null)]), .tag(3321, .array([.text("a")])),
            .bool(true), .bool(false), .null, .undefined, .double(1.5), .double(-0.0),
        ]
        for item in items {
            var reader = DAXCBORReader(item.encoded)
            #expect(try reader.read() == item)
            #expect(reader.isAtEnd)
        }
    }

    @Test("Reading waits for an item's last byte and picks up where it left off")
    func incremental() throws {
        let bytes = DAXCBORItem.array([.text("Books"), .bytes(Array(repeating: 9, count: 40)), .map([DAXCBORPair(key: .unsigned(1), value: .double(2))])])
            .encoded + [0x80]
        var reader = DAXCBORReader([])
        var items: [DAXCBORItem] = []
        for byte in bytes {
            reader.append([byte])
            do {
                items.append(try reader.read())
                reader.discardRead()
            } catch .incomplete {
                continue
            }
        }
        #expect(items.count == 2)
        #expect(items.last == .array([]))
        #expect(reader.isAtEnd)
    }

    @Test("Indefinite arrays, maps and strings, half and single floats, and DAX's tags")
    func decoding() throws {
        var reader = DAXCBORReader(daxBytes("""
            9f 01 02 ff bf 61 61 01 ff 7f 61 61 61 62 ff 5f 41 01 41 02 ff f9 3c 00 f9 80 01 fa 3f c0 00 00 d9 0c fc 03 c2 42 01 00
            """))
        #expect(try reader.read() == .array([.unsigned(1), .unsigned(2)]))
        #expect(try reader.read() == .map([DAXCBORPair(key: .text("a"), value: .unsigned(1))]))
        #expect(try reader.read() == .text("ab"))
        #expect(try reader.read() == .bytes([1, 2]))
        #expect(try reader.read() == .double(1))
        #expect(try reader.read().double == -0x1p-24)
        #expect(try reader.read() == .double(1.5))
        #expect(try reader.read() == .tag(3324, .unsigned(3)))
        #expect(try reader.read() == .tag(2, .bytes([1, 0])))
        #expect(reader.isAtEnd)
    }

    @Test("Malformed input is refused, and nesting has a limit instead of a deep stack")
    func malformed() {
        for hex in ["ff", "1c", "62 c3 28", "5f 61 61 ff", "9f 01", "f8 20"] {
            var reader = DAXCBORReader(daxBytes(hex))
            #expect(throws: DAXCBORError.self) { _ = try reader.read() }
        }
        var incomplete = DAXCBORReader(daxBytes("82 01"))
        #expect(throws: DAXCBORError.incomplete) { _ = try incomplete.read() }
        #expect(incomplete.position == 0)
        var deep = DAXCBORReader(Array(repeating: 0x81, count: 100_000) + [0x01])
        #expect(throws: DAXCBORError.self) { _ = try deep.read() }
        var huge = DAXCBORReader(daxBytes("5b 00 00 00 ff ff ff ff ff"))
        #expect(throws: DAXCBORError.self) { _ = try huge.read() }
    }
}

@Suite("DAX: values, keys and numbers")
struct DAXValueEncodingTests {
    /// A number as an arbitrary-precision decimal would hold it: its digits as written (without leading zeros) and the
    /// power of ten above them.
    static func decimal(_ text: String) -> (negative: Bool, digits: [UInt8], exponent: Int) {
        var body = Substring(text)
        let negative = body.hasPrefix("-")
        if negative { body = body.dropFirst() }
        var power = 0
        if let marker = body.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            power = Int(body[body.index(after: marker)...])!
            body = body[..<marker]
        }
        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        let fraction = parts.count > 1 ? parts[1] : ""
        var digits = (parts[0] + fraction).compactMap { $0.wholeNumberValue.map(UInt8.init) }
        while digits.first == 0 { digits.removeFirst() }
        let scale = fraction.count - power
        return (negative, digits, digits.count - scale)
    }

    @Test("Sort keys of type N use DAX's order-preserving decimal encoding", arguments: [
        ("1", "c11c0000"), ("-1", "3ee3fff0"), ("42", "c26c0010"), ("-42", "3d93ffe0"), ("0.5", "c0800000"), ("3.14", "c1518020"),
        ("3.141", "c151870000"), ("3.14E11", "cc518020"), ("1000", "c41c00c000"),
        ("111122223333444445555.66667777", "d51ec863ad59721c98dea6ac70e004"), ("-22234353.464363E-43534545", "7e829848c8c569c775705f7fe0"),
    ])
    func lexDecimal(text: String, hex: String) throws {
        let parts = Self.decimal(text)
        #expect(daxHex(DAXLexDecimal.encode(negative: parts.negative, digits: parts.digits, exponent: parts.exponent)) == daxHex(daxBytes(hex)))
        if abs(parts.exponent) < DAXLexDecimal.largestExponent {
            #expect(try #require(DAXLexDecimal.decode(daxBytes(hex))) == DynamoDBNumber(text)!)
        } else {
            // Far beyond DynamoDB's range, where a DynamoDBNumber can't hold the power: refused rather than misread.
            #expect(DAXLexDecimal.decode(daxBytes(hex)) == nil)
        }
    }

    @Test("Numbers are encoded as DynamoDB writes them back, so one value has one key")
    func lexDecimalCanonical() {
        #expect(DAXLexDecimal.encode(DynamoDBNumber("100")!) == daxBytes("c31c0020"))
        #expect(DAXLexDecimal.encode(DynamoDBNumber("1E2")!) == DAXLexDecimal.encode(DynamoDBNumber("100.00")!))
        #expect(DAXLexDecimal.encode(DynamoDBNumber("3.14E11")!) == DAXLexDecimal.encode(DynamoDBNumber("314000000000")!))
        #expect(DAXLexDecimal.encode(DynamoDBNumber("0")!) == [0x80])
        #expect(DAXLexDecimal.encode(DynamoDBNumber("-0.000")!) == [0x80])
    }

    @Test("Encoded numbers sort as the numbers do")
    func lexDecimalOrder() {
        let texts = ["-9.9E125", "-1E62", "-123456", "-100", "-99.99", "-1", "-0.5", "-1E-130", "0", "1E-130", "1E-63", "0.001", "0.5", "1", "1.5",
                     "99", "100", "100.5", "123456789012345678901234567890", "1E61", "1E62", "9.9999999999999999999999999999999999999E125"]
        let numbers = texts.map { DynamoDBNumber($0)! }
        let encoded = numbers.map(DAXLexDecimal.encode)
        for index in 1..<numbers.count {
            #expect(numbers[index - 1] < numbers[index])
            #expect(encoded[index - 1].lexicographicallyPrecedes(encoded[index]), "\(texts[index - 1]) and \(texts[index])")
            #expect(DAXLexDecimal.decode(encoded[index]) == numbers[index])
        }
    }

    @Test("N values: integers up to 18 characters, bignums past that, decimal fractions with a point")
    func numbers() throws {
        let cases: [(String, String)] = [
            ("42", "18 2a"), ("-1", "20"), ("3.14", "c4 82 21 19 01 3a"), ("0", "00"), ("1E2", "18 64"), ("-0.001", "c4 82 22 20"),
            ("999999999999999999", "1b 0d e0 b6 b3 a7 63 ff ff"), ("-99999999999999999", "3b 01 63 45 78 5d 89 ff fe"),
            ("1000000000000000000", "c2 48 0d e0 b6 b3 a7 64 00 00"), ("-1000000000000000000", "c3 48 0d e0 b6 b3 a7 63 ff ff"),
        ]
        for (text, hex) in cases {
            let encoded = DAXAttributeValues.encoded(.number(DynamoDBNumber(text)!))
            #expect(daxHex(encoded) == daxHex(daxBytes(hex)), "\(text)")
            var reader = DAXCBORReader(encoded)
            #expect(try DAXAttributeValues.number(reader.read()) == DynamoDBNumber(text)!)
        }
        let big = "-12345678901234567890123456789012345678"
        let encoded = DAXAttributeValues.encoded(.number(DynamoDBNumber(big + "E5")!))
        var reader = DAXCBORReader(encoded)
        #expect(try DAXAttributeValues.number(reader.read()) == DynamoDBNumber(big + "00000")!)
        #expect(try DAXAttributeValues.number(.double(2.5)) == DynamoDBNumber("2.5")!)
        #expect(try DAXAttributeValues.number(.double(1e20)) == DynamoDBNumber("1E20")!)
        #expect(try DAXAttributeValues.number(.negative(UInt64.max)) == DynamoDBNumber("-18446744073709551616")!)
        #expect(try DAXAttributeValues.number(.tag(4, .array([.unsigned(3), .tag(3, .bytes([0xff]))]))) == DynamoDBNumber("-256E3")!)
    }

    @Test("Every type of value reads back as written")
    func values() throws {
        let item: DynamoDBItem = [
            "s": .string("Dune"), "n": .number(DynamoDBNumber("-1.25")!), "b": .binary(Data([0, 1, 2])), "bool": .bool(true), "null": .null,
            "ss": .stringSet(["a", "b"]), "ns": .numberSet([DynamoDBNumber("1")!, DynamoDBNumber("2.5")!]), "bs": .binarySet([Data([1]), Data([2])]),
            "l": .list([.string("x"), .list([]), .map([:])]), "m": .map(["inner": .map(["deep": .number(DynamoDBNumber("7")!)])]),
        ]
        let encoded = DAXAttributeValues.encoded(.map(item))
        var reader = DAXCBORReader(encoded)
        #expect(try DAXAttributeValues.value(reader.read()) == .map(item))
        #expect(Array(DAXAttributeValues.encoded(.stringSet(["a"])).prefix(3)) == [0xd9, 0x0c, 0xf9])
        #expect(Array(DAXAttributeValues.encoded(.numberSet([DynamoDBNumber(1)])).prefix(3)) == [0xd9, 0x0c, 0xfa])
        #expect(Array(DAXAttributeValues.encoded(.binarySet([Data([1])])).prefix(3)) == [0xd9, 0x0c, 0xfb])
    }

    @Test("Keys: the partition key alone as its raw bytes, or as CBOR followed by the sort key's raw bytes")
    func keys() throws {
        let sorted = DAXKeySchema(partition: .init(name: "pk", type: .string), sort: .init(name: "sk", type: .number))
        let key: DynamoDBItem = ["pk": .string("u1"), "sk": .number(DynamoDBNumber(42))]
        var writer = DAXCBORWriter()
        writer.byteString(try DAXKeys.encode(key, schema: sorted))
        #expect(writer.bytes == daxBytes("47 62 75 31 c2 6c 00 10"))
        #expect(try DAXKeys.decode(DAXKeys.encode(key, schema: sorted), schema: sorted) == key)

        let numbered = DAXKeySchema(partition: .init(name: "id", type: .number))
        #expect(try DAXKeys.encode(["id": .number(DynamoDBNumber(42))], schema: numbered) == daxBytes("18 2a"))
        let binary = DAXKeySchema(partition: .init(name: "b", type: .binary), sort: .init(name: "s", type: .string))
        let binaryKey: DynamoDBItem = ["b": .binary(Data([9, 8])), "s": .string("é")]
        #expect(try DAXKeys.decode(DAXKeys.encode(binaryKey, schema: binary), schema: binary) == binaryKey)
        #expect(try DAXKeys.encode(["s": .string("x"), "b": .binary(Data([1]))], schema: binary) == daxBytes("41 01") + Array("x".utf8))

        #expect(throws: DAXKeyProblem.schemaMismatch) { try DAXKeys.encode(["pk": .string("u1")], schema: sorted) }
        #expect(throws: DAXKeyProblem.schemaMismatch) { try DAXKeys.encode(["pk": .string("u1"), "sk": .string("x")], schema: sorted) }
        #expect(throws: DAXKeyProblem.schemaMismatch) { try DAXKeys.encode(["pk": .string("u1"), "sk": .number(DynamoDBNumber(1)), "x": .null], schema: sorted) }
        #expect(throws: DAXKeyProblem(message: "One or more parameter values were invalid: Missing the key sk in the item")) {
            try DAXKeys.encode(keyOf: ["pk": .string("u1"), "other": .null], schema: sorted)
        }
        #expect(throws: DAXKeyProblem(message: "One or more parameter values were invalid: Type mismatch for key sk expected: N actual: S")) {
            try DAXKeys.encode(keyOf: ["pk": .string("u1"), "sk": .string("1")], schema: sorted)
        }
        #expect(throws: DAXKeyProblem.self) { try DAXKeys.encode(["pk": .string(""), "sk": .number(DynamoDBNumber(1))], schema: sorted) }
    }

    @Test("An index's key is an indefinite map of every key attribute inside a byte string")
    func compoundKeys() throws {
        let key: DynamoDBItem = ["pk": .string("a"), "gsi": .number(DynamoDBNumber(5))]
        let bytes = DAXKeys.encodeCompound(key)
        #expect(bytes.first == 0xbf)
        #expect(bytes.last == 0xff)
        #expect(try DAXKeys.decodeCompound(bytes) == key)
    }

    @Test("Attributes besides the key: the list's number, then the values in the list's order, names sorted by code point")
    func nonKeyValues() throws {
        let schema = DAXKeySchema(partition: .init(name: "Id", type: .string))
        let item: DynamoDBItem = ["Year": .number(DynamoDBNumber(1965)), "Id": .string("b1"), "Title": .string("Dune")]
        let names = DAXKeys.nonKeyNames(of: item, schema: schema)
        #expect(names == ["Title", "Year"])
        var writer = DAXCBORWriter()
        writer.byteString(DAXKeys.encodeValues(item, names: names, listID: 2))
        #expect(writer.bytes == daxBytes("49 02 64 44 75 6e 65 19 07 ad"))
        let decoded = try DAXKeys.decodeValues(DAXKeys.encodeValues(item, names: names, listID: 2))
        #expect(decoded.listID == 2)
        #expect(decoded.values == [.string("Dune"), .number(DynamoDBNumber(1965))])
        #expect(DAXKeys.nonKeyNames(of: ["Id": .null, "b": .null, "Z": .null, "é": .null, "😀": .null, "ｱ": .null], schema: schema)
            == ["Z", "b", "é", "ｱ", "😀"])
    }
}

@Suite("DAX: requests, expressions and errors on the wire")
struct DAXWireTests {
    @Test("The preamble: magic, layering, session, user agent and client mode")
    func preamble() {
        let expected = "67 4a 37 79 6e 65 35 47 00 64 31 32 33 34 a1 69 55 73 65 72 41 67 65 6e 74 6c 50 75 67 67 6c 65 44 42 2d 31 2e 30 00"
        #expect(daxHex(DAXProtocol.preamble(session: 1234, userAgent: "PuggleDB-1.0")) == expected)
    }

    @Test("Each method's number, as CBOR after the service")
    func methods() {
        let expected: [DAXMethod: String] = [
            .authorizeConnection: "1a 58 c2 33 6b", .defineAttributeList: "1a 27 f9 bd 71", .defineAttributeListId: "3a 49 59 27 bb",
            .defineKeySchema: "3a 2c 43 e2 7e", .endpoints: "1a 1b 2b cf 02", .getItem: "1a 0f b0 cc 6a", .putItem: "3a 7d 8e 7e 56",
            .deleteItem: "1a 3c 69 62 21", .updateItem: "1a 54 f8 9c 0f", .query: "3a 37 81 c2 ae", .scan: "3a 6f c8 30 9b",
            .batchGetItem: "3a 29 98 5c db", .batchWriteItem: "1a 06 ed 58 5f", .transactGetItems: "1a 6f 3d 49 db",
            .transactWriteItems: "3a 45 24 c5 69",
        ]
        for method in DAXMethod.allCases {
            #expect(daxHex(DAXProtocol.request(method, arguments: [])) == "01 " + expected[method]!, "\(method)")
        }
    }

    @Test("GetItem with ConsistentRead on a table keyed by a string")
    func getItem() async throws {
        let lookups = DAXTestLookups(["Books": DAXKeySchema(partition: .init(name: "Id", type: .string))])
        let prepared = try await DAXRequests.getItem(DynamoDBGetItemRequest(tableName: "Books", key: ["Id": .string("b1")], consistentRead: true),
                                                     on: lookups)
        let expected = "01 1a 0f b0 cc 6a 45 " + daxText("Books") + " 42 " + daxText("b1") + " bf 02 f5 ff"
        #expect(daxHex(DAXProtocol.request(prepared.method, arguments: prepared.arguments)) == expected)
        let plain = try await DAXRequests.getItem(DynamoDBGetItemRequest(tableName: "Books", key: ["Id": .string("b1")], consistentRead: false), on: lookups)
        #expect(plain.arguments.last == 0xf6)
    }

    @Test("Expressions are compiled with names written out and values numbered in order of use")
    func expressions() throws {
        let missing = try DAXCompiledExpressions.compile(DynamoDBExpressionTexts(condition: "attribute_not_exists(Id)"), operation: "PutItem")
        #expect(daxHex(try #require(missing.condition)) == "83 01 82 0c 82 12 62 49 64 80")
        let price = try DAXCompiledExpressions.compile(DynamoDBExpressionTexts(filter: "Price > :v", values: [":v": .number(DynamoDBNumber(10))]),
                                                       operation: "Scan")
        #expect(daxHex(try #require(price.filter)) == "83 01 83 04 82 12 65 " + daxText("Price") + " 82 11 00 81 0a")

        let texts = DynamoDBExpressionTexts(
            condition: "#s IN (:a, :b) AND NOT begins_with(#n[2].x, :a) OR size(l) BETWEEN :one AND :b",
            update: "SET #n[0] = if_not_exists(c, :one) + :one, d = list_append(d, :l) REMOVE e ADD f :one DELETE g :ss",
            projection: "#s, #n[1].x",
            names: ["#s": "Status", "#n": "Name"],
            values: [":a": .string("a"), ":b": .number(DynamoDBNumber(2)), ":one": .number(DynamoDBNumber(1)), ":l": .list([.null]),
                     ":ss": .stringSet(["x"])]
        )
        let compiled = try DAXCompiledExpressions.compile(texts, operation: "UpdateItem")
        func read(_ bytes: [UInt8]?) throws -> DAXCBORItem {
            var reader = DAXCBORReader(try #require(bytes))
            return try reader.read()
        }
        func path(_ elements: DAXCBORItem...) -> DAXCBORItem { .array([.unsigned(18)] + elements) }
        func variable(_ number: UInt64) -> DAXCBORItem { .array([.unsigned(17), .unsigned(number)]) }
        let condition = try read(compiled.condition)
        #expect(condition == .array([.unsigned(1), .array([
            .unsigned(7),
            .array([.unsigned(6),
                    .array([.unsigned(10), path(.text("Status")), .array([variable(0), variable(1)])]),
                    .array([.unsigned(8), .array([.unsigned(14), path(.text("Name"), .tag(3324, .unsigned(2)), .text("x")), variable(0)])])]),
            .array([.unsigned(9), .array([.unsigned(16), path(.text("l"))]), variable(2), variable(1)]),
        ]), .array([.text("a"), .unsigned(2), .unsigned(1)])]))
        let update = try read(compiled.update)
        #expect(update == .array([.unsigned(1), .array([
            .array([.unsigned(19), path(.text("Name"), .tag(3324, .unsigned(0))),
                    .array([.unsigned(25), .array([.unsigned(23), path(.text("c")), variable(0)]), variable(0)])]),
            .array([.unsigned(19), path(.text("d")), .array([.unsigned(24), path(.text("d")), variable(1)])]),
            .array([.unsigned(22), path(.text("e"))]),
            .array([.unsigned(20), path(.text("f")), variable(0)]),
            .array([.unsigned(21), path(.text("g")), variable(2)]),
        ]), .array([.unsigned(1), .array([.null]), .tag(3321, .array([.text("x")]))])]))
        #expect(try read(compiled.projection) == .array([.unsigned(1), .array([path(.text("Status")), path(.text("Name"), .tag(3324, .unsigned(1)), .text("x"))])]))
        #expect(compiled.projectionPaths == [DynamoDBAttributePath("Status"), DynamoDBAttributePath("Name", [.index(1), .name("x")])])
    }

    @Test("A chain of 300 ANDs compiles without a deep stack")
    func longChain() throws {
        let condition = try #require(DynamoDBCondition.all((0..<301).map { .comparison(.path(DynamoDBAttributePath("a\($0)")), .equal, .value(.null)) }))
        let bytes = DAXExpressionCompiler.compile(condition)
        var reader = DAXCBORReader(bytes, maximumDepth: DAXCBORReader.maximumRequestDepth)
        let whole = try reader.read()
        #expect(whole.array?[2] == .array([.null]))
        #expect(Array(bytes.prefix(4)) == [0x83, 0x01, 0x83, 0x06])
        // A reply may not nest that deep; a server reads it back as the same tree.
        var replyReader = DAXCBORReader(bytes)
        #expect(throws: DAXCBORError.self) { try replyReader.read() }
        #expect(try DAXExpressionDecompiler.condition(bytes) == condition)
    }

    @Test("Expressions DynamoDB would refuse are refused before anything is sent, in its words")
    func refusedExpressions() {
        #expect(throws: DynamoDBError.self) {
            try DAXCompiledExpressions.compile(DynamoDBExpressionTexts(condition: "attribute_exists(#x)", names: ["#y": "a"]), operation: "PutItem")
        }
        do {
            _ = try DAXCompiledExpressions.compile(DynamoDBExpressionTexts(filter: "size = :v", values: [":v": .null]), operation: "Scan")
            Issue.record("A reserved word was accepted")
        } catch {
            #expect(error.code == "ValidationException")
            #expect(error.message.hasPrefix("Invalid FilterExpression: Attribute name is a reserved keyword"))
            #expect(error.service == .daxManagement)
        }
    }

    @Test("authorizeConnection signs DAX's string with Signature Version 4 for the service dax")
    func authorization() {
        let date = Date(timeIntervalSince1970: 1_519_755_552)
        #expect(AWSSignatureV4.amzDate(date) == "20180227T181912Z")
        let toSign = DAXAuthorization.stringToSign(region: "us-east-1", date: date)
        #expect(toSign == "AWS4-HMAC-SHA256\n20180227T181912Z\n20180227/us-east-1/dax/aws4_request\n"
            + "5b95070a2dd499471a8a74b0c961ba90c652e571154631d9d9e131811de6ce11")
        #expect(DAXAuthorization.signature(secretAccessKey: "sk", region: "us-east-1", date: date)
            == "0e31caeef863499bf09552286e49f36c5f4cbd7b9e9115ca7ca8e796ed8c3cbf")
        #expect(DAXAuthorization.stringToSign(region: "us-east-1", date: date, host: "https://dax.amazonaws.com")
            .hasSuffix("530a573219bca249117e0664bc45e96cafeabec56ea9380486e0711dcca665c0"))
        #expect(DAXAuthorization.signature(secretAccessKey: "sk", region: "us-east-1", date: date, host: "https://dax.amazonaws.com")
            == "8565f71f597572c7e0d361e5095157e43cedcdc37080055feb83fab6729c05d2")

        let request = DAXAuthorization.request(credentials: AWSCredentials(accessKeyID: "ak", secretAccessKey: "sk", sessionToken: "token"),
                                               region: "us-east-1", date: date, userAgent: "agent")
        var reader = DAXCBORReader(request)
        let items = (0..<7).compactMap { _ in try? reader.read() }
        #expect(items.count == 7)
        #expect(items[1].int == 1_489_122_155)
        #expect(items[2] == .text("ak"))
        #expect(items[3] == .text("0e31caeef863499bf09552286e49f36c5f4cbd7b9e9115ca7ca8e796ed8c3cbf"))
        #expect(items[4] == .bytes(Array(toSign.utf8)))
        #expect(items[5] == .text("token"))
        #expect(items[6] == .text("agent"))
    }

    @Test("An error: its codes, message, request ID, DynamoDB's name and status")
    func errors() throws {
        let bytes = daxBytes("85 04 18 25 18 26 18 27 18 2b 78 1e " + daxText("The conditional request failed") + " 83 65 " + daxText("req-1")
            + " 78 1f " + daxText("ConditionalCheckFailedException") + " 19 01 90")
        var reader = DAXCBORReader(bytes)
        let codes = try reader.read().array?.compactMap(\.int) ?? []
        let error = DAXServerError(codes: codes, message: try reader.read(), details: try reader.read())
        #expect(error.codes == [4, 37, 38, 39, 43])
        #expect(error.requestID == "req-1")
        #expect(error.exceptionCode == "ConditionalCheckFailedException")
        let converted = error.dynamoDBError(operation: "PutItem", region: "us-east-1")
        #expect(converted.isConditionFailure)
        #expect(converted.status == 400)
        #expect(converted.requestID == "req-1")

        let mapped: [([Int], String)] = [
            ([4, 23, 24], "ResourceNotFoundException"), ([4, 23, 35], "ResourceInUseException"), ([4, 37, 38, 39, 40], "ProvisionedThroughputExceededException"),
            ([4, 37, 38, 39, 41], "ResourceNotFoundException"), ([4, 37, 38, 39, 46], "ValidationException"), ([4, 37, 38, 39, 50], "ThrottlingException"),
            ([4, 37, 38, 39, 58], "TransactionCanceledException"), ([4, 37, 38, 39, 61], "RequestLimitExceeded"), ([4, 37, 38, 42], "AccessDeniedException"),
            ([4, 37, 38, 44], "ValidationException"), ([3, 37, 54], "InternalServerError"), ([1, 37, 38, 53], "InternalServerError"),
        ]
        for (codes, name) in mapped {
            #expect(DAXServerError(codes: codes, message: "").exceptionCode == name, "\(codes)")
        }
        #expect(DAXServerError(codes: [4, 23, 31, 33], message: "").isAuthenticationFailure)
        #expect(DAXServerError(codes: [1, 37, 38, 53], message: "").isAmbiguousWrite)
        #expect(DAXServerError(codes: [4, 37, 38, 39, 47], message: "").isAmbiguousWrite)
        #expect(DAXServerError(codes: [3, 37, 54], message: "").httpStatus == 500)
        #expect(DAXServerError(codes: [4, 37, 38, 39, 50], message: "").dynamoDBError(operation: "GetItem", region: nil).isThrottling)
        #expect(DAXServerError(codes: [4, 37, 38, 39, 46], message: "", errorCode: "com.amazonaws.dax#SomethingNew").exceptionCode == "SomethingNew")
    }

    @Test("The endpoints a cluster lists")
    func endpoints() throws {
        let bytes = daxBytes("80 81 a7 00 00 01 69 " + daxText("localhost") + " 02 44 7f 00 00 01 03 19 1f af 04 01 05 68 " + daxText("local-1a")
            + " 06 00")
        var reader = DAXCBORReader(bytes)
        #expect(try reader.read() == .array([]))
        let endpoints = try DAXEndpoint.list(reader.read())
        #expect(endpoints == [DAXEndpoint(nodeID: 0, hostname: "localhost", address: "127.0.0.1", port: 8111, role: .leader, availabilityZone: "local-1a",
                                          leaderSessionID: 0)])
        #expect(DAXEndpoint.address(Array(repeating: 0, count: 15) + [1]) == "0:0:0:0:0:0:0:1")
    }
}
