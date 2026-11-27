import Foundation
import Testing
@testable import PuggleDBKit

/// MongoDB's comparison order, which the sample server's queries and sorts and the app's table sorting use.
@Suite("BSON ordering")
struct BSONOrderingTests {
    @Test("Types sort in MongoDB's order, whatever their values")
    func typeOrder() throws {
        let ascending: [BSONValue] = [
            .minKey,
            .undefined,
            .null,
            .double(-.infinity),
            .int32(-5),
            .int64(2),
            .decimal128(Decimal128("2.5")!),
            .double(1e300),
            .string(""),
            .symbol("a"),
            .string("b"),
            .document([:]),
            .document(["a": .int32(1)]),
            .array([]),
            .array([.int32(1)]),
            .binary(BSONBinary(subtype: 0, data: Data())),
            .objectId(try #require(ObjectId(hex: "000000000000000000000000"))),
            .objectId(try #require(ObjectId(hex: "ffffffffffffffffffffffff"))),
            .bool(false),
            .bool(true),
            .date(BSONDate(millisecondsSinceEpoch: -1)),
            .date(BSONDate(millisecondsSinceEpoch: 0)),
            .timestamp(BSONTimestamp(seconds: 1, increment: 0)),
            .regex(BSONRegex(pattern: "a")),
            .dbPointer(namespace: "a.b", id: try #require(ObjectId(hex: "000000000000000000000000"))),
            .javascript("x"),
            .javascriptWithScope(code: "x", scope: [:]),
            .maxKey,
        ]
        for (index, value) in ascending.enumerated() {
            for (otherIndex, other) in ascending.enumerated() {
                let expected: ComparisonResult = index == otherIndex ? .orderedSame : (index < otherIndex ? .orderedAscending : .orderedDescending)
                #expect(BSONValue.compare(value, other) == expected, "\(ShellSyntax.format(value)) vs \(ShellSyntax.format(other))")
            }
        }
        #expect(ascending.shuffled().sorted { BSONValue.compare($0, $1) == .orderedAscending } == ascending)
    }

    @Test("Numbers compare by value across types, exactly between Int64 and Double")
    func numbers() throws {
        #expect(BSONValue.int32(1).isEquivalent(to: .double(1)))
        #expect(BSONValue.int64(1).isEquivalent(to: .decimal128(Decimal128("1.000")!)))
        #expect(BSONValue.double(-0.0).isEquivalent(to: .int32(0)))
        #expect(!BSONValue.int32(1).isEquivalent(to: .string("1")))
        // 2^53 + 1 isn't representable as a Double; the comparison must not round it.
        #expect(BSONValue.compare(.int64(9_007_199_254_740_993), .double(9_007_199_254_740_992)) == .orderedDescending)
        #expect(BSONValue.compare(.int64(.max), .double(9_223_372_036_854_775_808)) == .orderedAscending)
        #expect(BSONValue.compare(.double(2.5), .int64(2)) == .orderedDescending)
        #expect(BSONValue.compare(.double(-2.5), .int64(-2)) == .orderedAscending)
        #expect(BSONValue.compare(.decimal128(Decimal128("0.1")!), .double(0.2)) == .orderedAscending)
        #expect(BSONValue.compare(.decimal128(Decimal128("9223372036854775807")!), .int64(.max)) == .orderedSame)
        // NaN sorts below every other number and equals itself.
        #expect(BSONValue.compare(.double(.nan), .double(-.infinity)) == .orderedAscending)
        #expect(BSONValue.compare(.double(.nan), .decimal128(.nan)) == .orderedSame)
        #expect(BSONValue.compare(.double(.nan), .null) == .orderedDescending)
    }

    @Test("Strings compare by UTF-8 bytes: uppercase before lowercase, no collation")
    func strings() {
        #expect(BSONValue.compare(.string("Zebra"), .string("aardvark")) == .orderedAscending)
        #expect(BSONValue.compare(.string("é"), .string("z")) == .orderedDescending)
        #expect(BSONValue.compare(.string("pug"), .string("pugs")) == .orderedAscending)
        #expect(BSONValue.string("a").isEquivalent(to: .symbol("a")))
        // Precomposed and decomposed é are different bytes, so different strings.
        #expect(!BSONValue.string("\u{E9}").isEquivalent(to: .string("e\u{301}")))
    }

    @Test("Documents compare field by field: value type, then name, then value; a prefix sorts first")
    func documents() {
        func compare(_ lhs: BSONDocument, _ rhs: BSONDocument) -> ComparisonResult { BSONDocument.compare(lhs, rhs) }
        #expect(compare(["a": .int32(1)], ["a": .int32(1), "b": .int32(0)]) == .orderedAscending)
        #expect(compare(["a": .int32(2)], ["b": .int32(1)]) == .orderedAscending)
        // The value's type counts before the field name.
        #expect(compare(["b": .int32(1)], ["a": .string("x")]) == .orderedAscending)
        #expect(compare(["a": .int32(1), "b": .int32(2)], ["b": .int32(2), "a": .int32(1)]) == .orderedAscending)
        #expect(compare(["a": .int32(1)], ["a": .double(1)]) == .orderedSame)
    }

    @Test("Arrays compare element by element; BinData by length, then subtype, then bytes")
    func arraysAndBinary() {
        #expect(BSONValue.compare(.array([.int32(1), .int32(2)]), .array([.int32(1), .int32(3)])) == .orderedAscending)
        #expect(BSONValue.compare(.array([.int32(2)]), .array([.int32(1), .int32(9)])) == .orderedDescending)
        #expect(BSONValue.compare(.array([]), .array([.minKey])) == .orderedAscending)
        let short = BSONValue.binary(BSONBinary(subtype: 9, data: Data([0xFF])))
        let long = BSONValue.binary(BSONBinary(subtype: 0, data: Data([0x00, 0x00])))
        #expect(BSONValue.compare(short, long) == .orderedAscending)
        let subtypeLow = BSONValue.binary(BSONBinary(subtype: 0, data: Data([0xFF])))
        #expect(BSONValue.compare(subtypeLow, short) == .orderedAscending)
    }

    @Test("Equivalent values hash alike, so grouping treats 1, 1.0 and NumberLong(1) as one key")
    func equivalenceKeys() throws {
        let keys: Set<BSONEquivalenceKey> = [
            BSONEquivalenceKey(.int32(1)), BSONEquivalenceKey(.double(1)), BSONEquivalenceKey(.int64(1)),
            BSONEquivalenceKey(.decimal128(Decimal128("1.0")!)), BSONEquivalenceKey(.string("1")),
            BSONEquivalenceKey(.document(["a": .int32(1)])), BSONEquivalenceKey(.document(["a": .double(1)])),
            BSONEquivalenceKey(.double(.nan)), BSONEquivalenceKey(.decimal128(.nan)),
            BSONEquivalenceKey(.double(0)), BSONEquivalenceKey(.double(-0.0)),
        ]
        #expect(keys.count == 5)
    }

    @Test("Sorting a field that holds arrays uses the smallest element ascending and the largest descending")
    func arraySortKeys() throws {
        // As a real mongo:8.0 sorted these: an empty array sorts below null and missing either way.
        let documents = try [
            "{ _id: 1, arr: [3, 1] }", "{ _id: 2, arr: [] }", "{ _id: 3, arr: [2] }", "{ _id: 4 }", "{ _id: 5, arr: null }",
            "{ _id: 6, arr: [[0], 9] }",
        ].map(SampleTest.document)
        let ascending = try SortSpecification(SampleTest.document("{ arr: 1 }")).sorted(documents)
        #expect(ascending.compactMap { $0["_id"]?.exactInteger } == [2, 4, 5, 1, 3, 6])
        let descending = try SortSpecification(SampleTest.document("{ arr: -1 }")).sorted(documents)
        #expect(descending.compactMap { $0["_id"]?.exactInteger } == [6, 1, 3, 4, 5, 2])
    }
}
