import Foundation
import Testing
@testable import PuggleDBKit

/// Go on the v2 driver: ordered `bson.D` with keyed fields, options builders, every error checked,
/// `must…` helpers for values the bson package parses with an error, all in Go's standard format.
@Suite("Query Code: Go")
struct GoQueryCodeTests {
    private static func literal(_ value: BSONValue) -> (code: String, writer: GoQueryCode.Writer) {
        var writer = GoQueryCode.Writer()
        let code = writer.value(value).flatText
        return (code, writer)
    }

    /// The program's text, with its tabs shown as four spaces so the expected code below lines up.
    private static func generate(_ input: QueryCodeInput) -> String {
        QueryCode.generate(input, language: .go).replacingOccurrences(of: "\t", with: "    ")
    }

    @Test("A simple find is a complete program: imports, connect, disconnect when done, find, print each document as Extended JSON")
    func simpleFind() {
        #expect(Self.generate(QueryCodeFixtures.simpleFind) == """
            package main

            import (
                "context"
                "fmt"
                "log"

                "go.mongodb.org/mongo-driver/v2/bson"
                "go.mongodb.org/mongo-driver/v2/mongo"
                "go.mongodb.org/mongo-driver/v2/mongo/options"
            )

            func main() {
                client, err := mongo.Connect(options.Client().ApplyURI("mongodb://localhost:27017"))
                if err != nil {
                    log.Fatal(err)
                }
                defer func() {
                    if err := client.Disconnect(context.Background()); err != nil {
                        log.Fatal(err)
                    }
                }()

                collection := client.Database("shop").Collection("orders")
                filter := bson.D{{Key: "status", Value: "shipped"}}
                ctx := context.Background()
                cursor, err := collection.Find(ctx, filter)
                if err != nil {
                    log.Fatal(err)
                }
                defer cursor.Close(ctx)
                for cursor.Next(ctx) {
                    text, err := bson.MarshalExtJSON(cursor.Current, false, false)
                    if err != nil {
                        log.Fatal(err)
                    }
                    fmt.Println(string(text))
                }
                if err := cursor.Err(); err != nil {
                    log.Fatal(err)
                }
            }

            """)
    }

    @Test("A find with every option builds them with options.Find(), and the time limit is the context's deadline")
    func findWithEveryOption() {
        #expect(Self.generate(QueryCodeFixtures.findWithEveryOption) == """
            package main

            import (
                "context"
                "fmt"
                "log"
                "time"

                "go.mongodb.org/mongo-driver/v2/bson"
                "go.mongodb.org/mongo-driver/v2/mongo"
                "go.mongodb.org/mongo-driver/v2/mongo/options"
            )

            func main() {
                client, err := mongo.Connect(options.Client().ApplyURI("mongodb://localhost:27017"))
                if err != nil {
                    log.Fatal(err)
                }
                defer func() {
                    if err := client.Disconnect(context.Background()); err != nil {
                        log.Fatal(err)
                    }
                }()

                collection := client.Database("shop").Collection("orders")
                filter := bson.D{
                    {Key: "status", Value: "shipped"},
                    {Key: "total", Value: bson.D{{Key: "$gte", Value: 100.5}}},
                }
                opts := options.Find().
                    SetProjection(bson.D{{Key: "orderNo", Value: int32(1)}, {Key: "total", Value: int32(1)}}).
                    SetSort(bson.D{{Key: "total", Value: int32(-1)}}).
                    SetSkip(20).
                    SetLimit(10).
                    SetHint(bson.D{{Key: "status", Value: int32(1)}, {Key: "total", Value: int32(-1)}}).
                    SetCollation(&options.Collation{Locale: "en", Strength: 2}).
                    SetAllowDiskUse(true).
                    SetComment("monthly report")
                // The query's time limit. The v2 driver doesn't send maxTimeMS with a query that
                // returns a cursor; this context's deadline stops it instead.
                ctx, cancel := context.WithTimeout(context.Background(), 5000*time.Millisecond)
                defer cancel()
                cursor, err := collection.Find(ctx, filter, opts)
                if err != nil {
                    log.Fatal(err)
                }
                defer cursor.Close(ctx)
                for cursor.Next(ctx) {
                    text, err := bson.MarshalExtJSON(cursor.Current, false, false)
                    if err != nil {
                        log.Fatal(err)
                    }
                    fmt.Println(string(text))
                }
                if err := cursor.Err(); err != nil {
                    log.Fatal(err)
                }
            }

            """)
    }

    @Test("An aggregation is a mongo.Pipeline of stages, each on its own line, a one-field stage kept on its opening line")
    func aggregateWithOptions() {
        let code = Self.generate(QueryCodeFixtures.aggregateWithOptions)
        #expect(code.contains("""
                collection := client.Database("shop").Collection("orders")
                pipeline := mongo.Pipeline{
                    {{Key: "$match", Value: bson.D{{Key: "status", Value: "shipped"}}}},
                    {{Key: "$group", Value: bson.D{
                        {Key: "_id", Value: "$customer"},
                        {Key: "total", Value: bson.D{{Key: "$sum", Value: "$total"}}},
                    }}},
                    {{Key: "$sort", Value: bson.D{{Key: "total", Value: int32(-1)}}}},
                }
                opts := options.Aggregate().
                    SetAllowDiskUse(true).
                    SetCollation(&options.Collation{Locale: "en", Strength: 2}).
                    SetHint("status_1").
                    SetComment("top customers")
                // The query's time limit. The v2 driver doesn't send maxTimeMS with a query that
                // returns a cursor; this context's deadline stops it instead.
                ctx, cancel := context.WithTimeout(context.Background(), 5000*time.Millisecond)
                defer cancel()
                cursor, err := collection.Aggregate(ctx, pipeline, opts)
            """))
    }

    static let literals = QueryCodeFixtures.literals([
        "int32(42)",
        "int32(-2147483648)",
        "int64(42)",
        "int64(9007199254740993)",
        "int64(-9223372036854775808)",
        "42.0",
        "0.1",
        "-7.0",
        "1e300",
        "5e-324",
        "math.Copysign(0, -1)",
        "math.NaN()",
        "math.Inf(1)",
        "math.Inf(-1)",
        #"mustDecimal128("1.50")"#,
        #""shipped""#,
        #"mustObjectID("66f1c0a2e4b0c9a1d2f3e4a5")"#,
        "true",
        "time.Date(2026, time.September, 28, 14, 3, 11, 123000000, time.UTC)",
        "time.Date(2026, time.September, 28, 14, 3, 11, 0, time.UTC)",
        "bson.DateTime(253402300800000)",
        "nil",
        #"bson.Regex{Pattern: "^sku", Options: "i"}"#,
        #"bson.Regex{Pattern: "a.b", Options: "ilmsux"}"#,
        #"bson.Binary{Subtype: bson.TypeBinaryGeneric, Data: mustBase64("AQID")}"#,
        #"mustUUID("0e3b2a7c-91d4-4f6a-8b5e-2c1d0f9a8b7e")"#,
        #"bson.Binary{Subtype: 0x81, Data: mustBase64("CAk=")}"#,
        "bson.Timestamp{T: 1790604191, I: 7}",
        "bson.MinKey{}",
        "bson.MaxKey{}",
        #"bson.JavaScript("x + 1")"#,
        #"bson.CodeWithScope{Code: "x + y", Scope: bson.D{{Key: "y", Value: int32(1)}}}"#,
        #"bson.Symbol("sym")"#,
        "bson.Undefined{}",
        #"bson.DBPointer{DB: "shop.orders", Pointer: mustObjectID("66f1c0a2e4b0c9a1d2f3e4a5")}"#,
        #"bson.D{{Key: "b", Value: int32(1)}, {Key: "a", Value: int32(2)}}"#,
        "bson.D{}",
        #"bson.A{int32(1), "two", nil}"#,
        "bson.A{}",
    ])

    @Test("Each BSON type keeps its type: catches an Int64 written as a bare 5, which the driver sends as an Int32, or -0.0, which Go constants can't hold",
          arguments: literals)
    func literal(_ literalCase: LiteralCase) {
        let (code, writer) = Self.literal(literalCase.value)
        #expect(code == literalCase.code)
        #expect(writer.notes.sentences.isEmpty)
    }

    static let strings = QueryCodeFixtures.strings([
        #""say \"hi\"""#,
        "`C:\\temp`",
        #""line\nbreak\ttab\rreturn""#,
        #""a\u0000b\u0001c\u007f""#,
        #""\u2028\ufeff\u202e""#,
        "\"caf\u{E9} \u{1F4E6} \u{65E5}\u{672C}\"",
        #""$x #{y} it's""#,
        "`^\\d+\\.\\d*$`",
    ])

    @Test("Strings are raw where that saves escaping backslashes, otherwise interpreted, with control and invisible characters as \\u",
          arguments: strings)
    func string(_ stringCase: StringCase) {
        #expect(GoQueryCode.string(stringCase.text) == stringCase.code)
    }

    @Test("A string holding a backquote isn't raw")
    func backquotes() {
        #expect(GoQueryCode.string("a`\\b") == #""a`\\b""#)
    }

    @Test("Helpers and imports are exactly what the values need, the helpers after main")
    func helpersOnlyWhenUsed() {
        let code = Self.generate(QueryCodeFixtures.find(.array([.objectId(QueryCodeFixtures.id), .binary(QueryCodeFixtures.uuid), .double(.nan)])))
        #expect(code.contains("""
            import (
                "context"
                "encoding/hex"
                "fmt"
                "log"
                "math"
                "strings"

            """))
        #expect(code.hasSuffix("""
            }

            // mustObjectID returns the ObjectID these 24 hex digits spell, and stops the program if they don't.
            func mustObjectID(text string) bson.ObjectID {
                id, err := bson.ObjectIDFromHex(text)
                if err != nil {
                    log.Fatal(err)
                }
                return id
            }

            // mustUUID returns a UUID as BSON binary subtype 4, and stops the program if the text isn't one.
            func mustUUID(text string) bson.Binary {
                data, err := hex.DecodeString(strings.ReplaceAll(text, "-", ""))
                if err != nil || len(data) != 16 {
                    log.Fatalf("invalid UUID %q", text)
                }
                return bson.Binary{Subtype: bson.TypeBinaryUUID, Data: data}
            }

            """))
        #expect(!code.contains("mustDecimal128"))
        #expect(!code.contains("mustBase64"))
    }

    @Test("A document with one field whose value is a document keeps that field on its opening line, as Go code usually does")
    func oneFieldDocumentsHug() {
        let input = QueryCodeFixtures.find(.document([
            "$elemMatch": .document(["sku": .string(String(repeating: "x", count: 50)), "qty": .document(["$gt": .int32(5)])]),
        ]))
        #expect(Self.generate(input).contains("""
                filter := bson.D{{Key: "value", Value: bson.D{{Key: "$elemMatch", Value: bson.D{
                    {Key: "sku", Value: "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"},
                    {Key: "qty", Value: bson.D{{Key: "$gt", Value: int32(5)}}},
                }}}}}
            """))
    }

    @Test("A collation is the driver's struct with each option the query sets, and anything it can't hold is noted")
    func collationStruct() {
        let input = QueryCodeInput.find(QueryCodeFixtures.orders, QuerySpec(collation: [
            "locale": .string("fr"), "caseLevel": .bool(true), "caseFirst": .string("upper"), "strength": .int64(3),
            "numericOrdering": .bool(true), "alternate": .string("shifted"), "maxVariable": .string("space"),
            "normalization": .bool(false), "backwards": .bool(true), "colour": .string("blue"),
        ]))
        let code = Self.generate(input)
        #expect(code.contains("opts := options.Find().\n        " + #"SetCollation(&options.Collation{Locale: "fr", CaseLevel: true, CaseFirst: "upper", "#
            + #"Strength: 3, NumericOrdering: true, Alternate: "shifted", MaxVariable: "space", Normalization: false, Backwards: true})"# + "\n"))
        #expect(code.contains("// The Go driver builds a collation from its known options, so the collation's\n"))
        #expect(code.contains("// \"colour\" field is left out.\n"))
    }
}
