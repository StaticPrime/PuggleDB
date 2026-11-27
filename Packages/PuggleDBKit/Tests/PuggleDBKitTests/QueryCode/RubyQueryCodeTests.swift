import Foundation
import Testing
@testable import PuggleDBKit

/// Ruby on the `mongo` gem: hashes with string keys, keyword options, and the `bson` gem's classes
/// for exact types, deprecated ones included.
@Suite("Query Code: Ruby")
struct RubyQueryCodeTests {
    private static func literal(_ value: BSONValue) -> (code: String, writer: RubyQueryCode.Writer) {
        var writer = RubyQueryCode.Writer()
        let code = writer.value(value).flatText
        return (code, writer)
    }

    @Test("A simple find is a complete script: require, a client on the database, the find, each document printed, the client closed")
    func simpleFind() {
        #expect(QueryCode.generate(QueryCodeFixtures.simpleFind, language: .ruby) == """
            require "mongo"

            client = Mongo::Client.new("mongodb://localhost:27017", database: "shop")
            begin
              collection = client["orders"]
              cursor = collection.find({ "status" => "shipped" })
              cursor.each do |document|
                puts document
              end
            ensure
              client.close
            end

            """)
    }

    @Test("A find with every option passes them as keyword options")
    func findWithEveryOption() {
        #expect(QueryCode.generate(QueryCodeFixtures.findWithEveryOption, language: .ruby) == """
            require "mongo"

            client = Mongo::Client.new("mongodb://localhost:27017", database: "shop")
            begin
              collection = client["orders"]
              cursor = collection.find(
                { "status" => "shipped", "total" => { "$gte" => 100.5 } },
                projection: { "orderNo" => 1, "total" => 1 },
                sort: { "total" => -1 },
                skip: 20,
                limit: 10,
                hint: { "status" => 1, "total" => -1 },
                collation: { "locale" => "en", "strength" => 2 },
                allow_disk_use: true,
                max_time_ms: 5000,
                comment: "monthly report"
              )
              cursor.each do |document|
                puts document
              end
            ensure
              client.close
            end

            """)
    }

    @Test("An aggregation passes the pipeline and its keyword options")
    func aggregateWithOptions() {
        #expect(QueryCode.generate(QueryCodeFixtures.aggregateWithOptions, language: .ruby) == """
            require "mongo"

            client = Mongo::Client.new("mongodb://localhost:27017", database: "shop")
            begin
              collection = client["orders"]
              cursor = collection.aggregate(
                [
                  { "$match" => { "status" => "shipped" } },
                  {
                    "$group" => { "_id" => "$customer", "total" => { "$sum" => "$total" } }
                  },
                  { "$sort" => { "total" => -1 } }
                ],
                allow_disk_use: true,
                collation: { "locale" => "en", "strength" => 2 },
                hint: "status_1",
                max_time_ms: 5000,
                comment: "top customers"
              )
              cursor.each do |document|
                puts document
              end
            ensure
              client.close
            end

            """)
    }

    static let literals = QueryCodeFixtures.literals([
        "42",
        "-2147483648",
        "BSON::Int64.new(42)",
        "BSON::Int64.new(9007199254740993)",
        "BSON::Int64.new(-9223372036854775808)",
        "42.0",
        "0.1",
        "-7.0",
        "1e300",
        "5e-324",
        "-0.0",
        "Float::NAN",
        "Float::INFINITY",
        "-Float::INFINITY",
        #"BSON::Decimal128.new("1.50")"#,
        #""shipped""#,
        #"BSON::ObjectId.from_string("66f1c0a2e4b0c9a1d2f3e4a5")"#,
        "true",
        #"Time.iso8601("2026-09-28T14:03:11.123Z")"#,
        #"Time.iso8601("2026-09-28T14:03:11.000Z")"#,
        "Time.at(253402300800, 0, :millisecond).utc",
        "nil",
        #"BSON::Regexp::Raw.new("^sku", "i")"#,
        #"BSON::Regexp::Raw.new("a.b", "ilmsux")"#,
        #"BSON::Binary.new("AQID".unpack1("m0"), :generic)"#,
        #"BSON::Binary.from_uuid("0e3b2a7c-91d4-4f6a-8b5e-2c1d0f9a8b7e")"#,
        #"BSON::Binary.new("CAk=".unpack1("m0"), "\x81".b)"#,
        "BSON::Timestamp.new(1790604191, 7)",
        "BSON::MinKey.new",
        "BSON::MaxKey.new",
        #"BSON::Code.new("x + 1")"#,
        #"BSON::CodeWithScope.new("x + y", { "y" => 1 })"#,
        #"BSON::Symbol::Raw.new("sym")"#,
        "BSON::Undefined.new",
        #"BSON::DbPointer.new("shop.orders", BSON::ObjectId.from_string("66f1c0a2e4b0c9a1d2f3e4a5"))"#,
        #"{ "b" => 1, "a" => 2 }"#,
        "{}",
        #"[1, "two", nil]"#,
        "[]",
    ])

    @Test("Each BSON type keeps its type: catches an Int64 written as an Integer, which is sent as an Int32 when it fits, or a Ruby Regexp, whose flags mean other things",
          arguments: literals)
    func literal(_ literalCase: LiteralCase) {
        let (code, writer) = Self.literal(literalCase.value)
        #expect(code == literalCase.code)
        #expect(writer.notes.sentences.isEmpty)
    }

    static let strings = QueryCodeFixtures.strings([
        #""say \"hi\"""#,
        #"'C:\temp'"#,
        #""line\nbreak\ttab\rreturn""#,
        #""a\u{0000}b\u{0001}c\u{007F}""#,
        #""\u{2028}\u{FEFF}\u{202E}""#,
        "\"caf\u{E9} \u{1F4E6} \u{65E5}\u{672C}\"",
        ##""$x \#{y} it's""##,
        #"'^\d+\.\d*$'"#,
    ])

    @Test("Strings escape # where it would start interpolation, and are single-quoted where that saves escaping backslashes",
          arguments: strings)
    func string(_ stringCase: StringCase) {
        #expect(RubyQueryCode.string(stringCase.text) == stringCase.code)
    }

    @Test("Every way # starts interpolation is escaped, and no other #")
    func interpolation() {
        #expect(RubyQueryCode.string("#{a} #$b #@c #d #") == ##""\#{a} \#$b \#@c #d #""##)
    }

    @Test("The time library is required only for dates, which Time.iso8601 reads")
    func requiresTimeForDates() {
        let withDate = QueryCode.generate(QueryCodeFixtures.find(.date(BSONDate(millisecondsSinceEpoch: 0))), language: .ruby)
        #expect(withDate.hasPrefix("require \"mongo\"\nrequire \"time\"\n\n"))
        #expect(withDate.contains(#""value" => Time.iso8601("1970-01-01T00:00:00.000Z")"#))
        #expect(!QueryCode.generate(QueryCodeFixtures.simpleFind, language: .ruby).contains("require \"time\""))
    }

    @Test("A date before 1970 outside ISO-8601's years keeps its exact milliseconds")
    func distantDates() {
        #expect(Self.literal(.date(BSONDate(millisecondsSinceEpoch: -62_198_755_200_001))).code == "Time.at(-62198755201, 999, :millisecond).utc")
    }
}
