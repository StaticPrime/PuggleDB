import Foundation
import Testing
@testable import PuggleDBKit

/// One value and how a language's code writes it.
struct LiteralCase: Sendable, CustomTestStringConvertible {
    let name: String
    let value: BSONValue
    let code: String
    var testDescription: String { name + " → " + code }
}

/// One string and how a language's code quotes it.
struct StringCase: Sendable, CustomTestStringConvertible {
    let text: String
    let code: String
    var testDescription: String { code }
}

/// The queries and values every language's tests share.
enum QueryCodeFixtures {
    static let orders = CollectionNamespace(database: "shop", collection: "orders")
    static let id = ObjectId(head: 0x66F1_C0A2_E4B0_C9A1, tail: 0xD2F3_E4A5)
    /// 1.50: coefficient 150, exponent -2.
    static let decimal = Decimal128(high: 0x303C_0000_0000_0000, low: 150)
    /// UUID 0e3b2a7c-91d4-4f6a-8b5e-2c1d0f9a8b7e (subtype 4).
    static let uuid = BSONBinary(
        subtype: 4,
        data: Data([0x0E, 0x3B, 0x2A, 0x7C, 0x91, 0xD4, 0x4F, 0x6A, 0x8B, 0x5E, 0x2C, 0x1D, 0x0F, 0x9A, 0x8B, 0x7E])
    )

    static let simpleFind = QueryCodeInput.find(orders, QuerySpec(filter: ["status": .string("shipped")]))

    static let findWithEveryOption = QueryCodeInput.find(orders, QuerySpec(
        filter: ["status": .string("shipped"), "total": .document(["$gte": .double(100.5)])],
        projection: ["orderNo": .int32(1), "total": .int32(1)],
        sort: ["total": .int32(-1)],
        skip: 20,
        limit: 10,
        hint: .keyPattern(["status": .int32(1), "total": .int32(-1)]),
        collation: ["locale": .string("en"), "strength": .int32(2)],
        allowDiskUse: true,
        maxTimeMS: 5000,
        comment: "monthly report"
    ))

    static let aggregateWithOptions = QueryCodeInput.aggregate(orders, pipeline: [
        ["$match": .document(["status": .string("shipped")])],
        ["$group": .document(["_id": .string("$customer"), "total": .document(["$sum": .string("$total")])])],
        ["$sort": .document(["total": .int32(-1)])],
    ], options: AggregateOptions(
        allowDiskUse: true,
        collation: ["locale": .string("en"), "strength": .int32(2)],
        hint: .indexName("status_1"),
        maxTimeMS: 5000,
        comment: "top customers"
    ))

    /// A find whose filter is `{ value: <value> }`.
    static func find(_ value: BSONValue, sort: BSONDocument? = nil) -> QueryCodeInput {
        .find(orders, QuerySpec(filter: ["value": value], sort: sort))
    }

    /// Every BSON type, with the values that are hardest to write: limits, a whole-number and a
    /// negative-zero Double, special doubles, dates outside ISO-8601's years, every regex flag,
    /// a user-defined binary subtype, the deprecated types, field order, and empty containers.
    /// Each language's `literals` lists its code for these, in this order.
    static let typeValues: [(String, BSONValue)] = [
        ("Int32", .int32(42)),
        ("Int32 minimum", .int32(.min)),
        ("Int64", .int64(42)),
        ("Int64 past 2^53", .int64(9_007_199_254_740_993)),
        ("Int64 minimum", .int64(.min)),
        ("Double, whole number", .double(42)),
        ("Double, fraction", .double(0.1)),
        ("Double, negative whole number", .double(-7)),
        ("Double, 1e300", .double(1e300)),
        ("Double, smallest", .double(5e-324)),
        ("Double, negative zero", .double(-0.0)),
        ("Double, NaN", .double(.nan)),
        ("Double, Infinity", .double(.infinity)),
        ("Double, -Infinity", .double(-.infinity)),
        ("Decimal128", .decimal128(decimal)),
        ("String", .string("shipped")),
        ("ObjectId", .objectId(id)),
        ("Boolean", .bool(true)),
        ("Date", .date(BSONDate(millisecondsSinceEpoch: 1_790_604_191_123))),
        ("Date, whole second", .date(BSONDate(millisecondsSinceEpoch: 1_790_604_191_000))),
        ("Date past year 9999", .date(BSONDate(millisecondsSinceEpoch: 253_402_300_800_000))),
        ("Null", .null),
        ("Regex", .regex(BSONRegex(pattern: "^sku", options: "i"))),
        ("Regex, every flag", .regex(BSONRegex(pattern: "a.b", options: "ilmsux"))),
        ("Binary", .binary(BSONBinary(subtype: 0, data: Data([1, 2, 3])))),
        ("UUID", .binary(uuid)),
        ("Binary, user-defined subtype", .binary(BSONBinary(subtype: 0x81, data: Data([8, 9])))),
        ("Timestamp", .timestamp(BSONTimestamp(seconds: 1_790_604_191, increment: 7))),
        ("MinKey", .minKey),
        ("MaxKey", .maxKey),
        ("JavaScript", .javascript("x + 1")),
        ("JavaScript with scope", .javascriptWithScope(code: "x + y", scope: ["y": .int32(1)])),
        ("Symbol", .symbol("sym")),
        ("Undefined", .undefined),
        ("DBPointer", .dbPointer(namespace: "shop.orders", id: id)),
        ("Document, in its order", .document(["b": .int32(1), "a": .int32(2)])),
        ("Empty document", .document([:])),
        ("Array", .array([.int32(1), .string("two"), .null])),
        ("Empty array", .array([])),
    ]

    /// `typeValues` paired with one language's code for each.
    static func literals(_ codes: [String]) -> [LiteralCase] {
        precondition(codes.count == typeValues.count, "\(codes.count) codes for \(typeValues.count) values")
        return zip(typeValues, codes).map { LiteralCase(name: $0.0, value: $0.1, code: $1) }
    }

    /// Strings every language must escape: quotes, a backslash, line breaks and tabs, control
    /// characters, invisible ones (line separator, byte order mark, right-to-left override),
    /// text outside ASCII (kept as it is), interpolation characters, and a regular expression.
    /// Each language's `strings` lists its code for these, in this order.
    static let stringValues = [
        "say \"hi\"",
        "C:\\temp",
        "line\nbreak\ttab\rreturn",
        "a\u{0}b\u{1}c\u{7F}",
        "\u{2028}\u{FEFF}\u{202E}",
        "caf\u{E9} \u{1F4E6} \u{65E5}\u{672C}",
        "$x #{y} it's",
        "^\\d+\\.\\d*$",
    ]

    static func strings(_ codes: [String]) -> [StringCase] {
        precondition(codes.count == stringValues.count, "\(codes.count) codes for \(stringValues.count) strings")
        return zip(stringValues, codes).map { StringCase(text: $0, code: $1) }
    }

    /// Lines of `text` that end in a space or tab.
    static func linesWithTrailingWhitespace(_ text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init).filter { $0.hasSuffix(" ") || $0.hasSuffix("\t") }
    }
}
