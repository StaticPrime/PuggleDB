import Foundation
import Testing
@testable import PuggleDBKit

/// Java on the synchronous driver: `org.bson.Document` chains, `FindIterable` calls for the options,
/// and the BSON library's own classes for every type, deprecated ones included.
@Suite("Query Code: Java")
struct JavaQueryCodeTests {
    private static func literal(_ value: BSONValue) -> (code: String, writer: JavaQueryCode.Writer) {
        var writer = JavaQueryCode.Writer()
        let code = writer.value(value).flatText
        return (code, writer)
    }

    @Test("A simple find is a complete program: imports, a client in try-with-resources, the filter, forEach printing JSON")
    func simpleFind() {
        #expect(QueryCode.generate(QueryCodeFixtures.simpleFind, language: .java) == """
            import com.mongodb.client.MongoClient;
            import com.mongodb.client.MongoClients;
            import com.mongodb.client.MongoCollection;
            import org.bson.Document;

            public class Main {
                public static void main(String[] args) {
                    try (MongoClient client = MongoClients.create("mongodb://localhost:27017")) {
                        MongoCollection<Document> collection = client.getDatabase("shop").getCollection("orders");
                        Document filter = new Document("status", "shipped");
                        collection.find(filter).forEach(document -> System.out.println(document.toJson()));
                    }
                }
            }

            """)
    }

    @Test("A find with every option chains a FindIterable call for each, a collation from its builder")
    func findWithEveryOption() {
        #expect(QueryCode.generate(QueryCodeFixtures.findWithEveryOption, language: .java) == """
            import com.mongodb.client.MongoClient;
            import com.mongodb.client.MongoClients;
            import com.mongodb.client.MongoCollection;
            import com.mongodb.client.model.Collation;
            import com.mongodb.client.model.CollationStrength;
            import java.util.concurrent.TimeUnit;
            import org.bson.Document;

            public class Main {
                public static void main(String[] args) {
                    try (MongoClient client = MongoClients.create("mongodb://localhost:27017")) {
                        MongoCollection<Document> collection = client.getDatabase("shop").getCollection("orders");
                        Document filter = new Document("status", "shipped")
                                .append("total", new Document("$gte", 100.5));
                        collection.find(filter)
                                .projection(new Document("orderNo", 1).append("total", 1))
                                .sort(new Document("total", -1))
                                .skip(20)
                                .limit(10)
                                .hint(new Document("status", 1).append("total", -1))
                                .collation(Collation.builder()
                                        .locale("en")
                                        .collationStrength(CollationStrength.SECONDARY)
                                        .build())
                                .allowDiskUse(true)
                                .maxTime(5000, TimeUnit.MILLISECONDS)
                                .comment("monthly report")
                                .forEach(document -> System.out.println(document.toJson()));
                    }
                }
            }

            """)
    }

    @Test("An aggregation is a List of stage Documents and an AggregateIterable call for each option")
    func aggregateWithOptions() {
        #expect(QueryCode.generate(QueryCodeFixtures.aggregateWithOptions, language: .java) == """
            import com.mongodb.client.MongoClient;
            import com.mongodb.client.MongoClients;
            import com.mongodb.client.MongoCollection;
            import com.mongodb.client.model.Collation;
            import com.mongodb.client.model.CollationStrength;
            import java.util.Arrays;
            import java.util.List;
            import java.util.concurrent.TimeUnit;
            import org.bson.Document;

            public class Main {
                public static void main(String[] args) {
                    try (MongoClient client = MongoClients.create("mongodb://localhost:27017")) {
                        MongoCollection<Document> collection = client.getDatabase("shop").getCollection("orders");
                        List<Document> pipeline = Arrays.asList(
                                new Document("$match", new Document("status", "shipped")),
                                new Document("$group", new Document("_id", "$customer")
                                        .append("total", new Document("$sum", "$total"))),
                                new Document("$sort", new Document("total", -1)));
                        collection.aggregate(pipeline)
                                .allowDiskUse(true)
                                .collation(Collation.builder()
                                        .locale("en")
                                        .collationStrength(CollationStrength.SECONDARY)
                                        .build())
                                .hintString("status_1")
                                .maxTime(5000, TimeUnit.MILLISECONDS)
                                .comment("top customers")
                                .forEach(document -> System.out.println(document.toJson()));
                    }
                }
            }

            """)
    }

    static let literals = QueryCodeFixtures.literals([
        "42",
        "-2147483648",
        "42L",
        "9007199254740993L",
        "-9223372036854775808L",
        "42.0",
        "0.1",
        "-7.0",
        "1e300",
        "5e-324",
        "-0.0",
        "Double.NaN",
        "Double.POSITIVE_INFINITY",
        "Double.NEGATIVE_INFINITY",
        #"Decimal128.parse("1.50")"#,
        #""shipped""#,
        #"new ObjectId("66f1c0a2e4b0c9a1d2f3e4a5")"#,
        "true",
        #"Instant.parse("2026-09-28T14:03:11.123Z")"#,
        #"Instant.parse("2026-09-28T14:03:11.000Z")"#,
        "Instant.ofEpochMilli(253402300800000L)",
        "null",
        #"new BsonRegularExpression("^sku", "i")"#,
        #"new BsonRegularExpression("a.b", "ilmsux")"#,
        #"new Binary(BsonBinarySubType.BINARY, Base64.getDecoder().decode("AQID"))"#,
        #"new BsonBinary(UUID.fromString("0e3b2a7c-91d4-4f6a-8b5e-2c1d0f9a8b7e"))"#,
        #"new Binary((byte) 0x81, Base64.getDecoder().decode("CAk="))"#,
        "new BsonTimestamp(1790604191, 7)",
        "new MinKey()",
        "new MaxKey()",
        #"new Code("x + 1")"#,
        #"new CodeWithScope("x + y", new Document("y", 1))"#,
        #"new Symbol("sym")"#,
        "new BsonUndefined()",
        #"new BsonDbPointer("shop.orders", new ObjectId("66f1c0a2e4b0c9a1d2f3e4a5"))"#,
        #"new Document("b", 1).append("a", 2)"#,
        "new Document()",
        #"Arrays.asList(1, "two", null)"#,
        "Arrays.asList()",
    ])

    @Test("Each BSON type keeps its type: Integer, Long and Double literals, and the BSON library's classes for the rest",
          arguments: literals)
    func literal(_ literalCase: LiteralCase) {
        let (code, writer) = Self.literal(literalCase.value)
        #expect(code == literalCase.code)
        #expect(writer.notes.sentences.isEmpty)
    }

    static let strings = QueryCodeFixtures.strings([
        #""say \"hi\"""#,
        #""C:\\temp""#,
        #""line\nbreak\ttab\rreturn""#,
        #""a\u0000b\u0001c\u007f""#,
        #""\u2028\ufeff\u202e""#,
        "\"caf\u{E9} \u{1F4E6} \u{65E5}\u{672C}\"",
        #""$x #{y} it's""#,
        #""^\\d+\\.\\d*$""#,
    ])

    @Test("Strings use named escapes for line breaks, which Java reads before its \\u escapes, and \\u for other control and invisible characters",
          arguments: strings)
    func string(_ stringCase: StringCase) {
        #expect(JavaQueryCode.string(stringCase.text) == stringCase.code)
    }

    @Test("The imports are exactly the classes the code uses, sorted")
    func importsWhatItUses() {
        let input = QueryCodeFixtures.find(.array([.binary(QueryCodeFixtures.uuid), .date(BSONDate(millisecondsSinceEpoch: 0)), .undefined]))
        #expect(QueryCode.generate(input, language: .java).hasPrefix("""
            import com.mongodb.client.MongoClient;
            import com.mongodb.client.MongoClients;
            import com.mongodb.client.MongoCollection;
            import java.time.Instant;
            import java.util.Arrays;
            import java.util.UUID;
            import org.bson.BsonBinary;
            import org.bson.BsonUndefined;
            import org.bson.Document;

            public class Main {
            """))
    }

    @Test("A list of just null casts it, which Arrays.asList would otherwise take as no list at all")
    func singleNull() {
        #expect(Self.literal(.array([.null])).code == "Arrays.asList((Object) null)")
        #expect(Self.literal(.array([.null, .null])).code == "Arrays.asList(null, null)")
    }

    @Test("A timestamp past 2^31 seconds, which BsonTimestamp(int, int) can't take, is its 64-bit value")
    func largeTimestamp() {
        #expect(Self.literal(.timestamp(BSONTimestamp(seconds: 4_294_967_295, increment: 7))).code == "new BsonTimestamp(0xFFFFFFFF00000007L)")
    }

    @Test("A collation is built from every option it sets, with the driver's enum constants, and anything it can't hold is noted")
    func collationBuilder() {
        let input = QueryCodeInput.find(QueryCodeFixtures.orders, QuerySpec(collation: [
            "locale": .string("fr"), "caseLevel": .bool(true), "caseFirst": .string("upper"), "strength": .int32(5),
            "numericOrdering": .bool(true), "alternate": .string("shifted"), "maxVariable": .string("punct"),
            "normalization": .bool(false), "backwards": .bool(true), "colour": .string("blue"),
        ]))
        let code = QueryCode.generate(input, language: .java)
        let expected = [
            "                    .collation(Collation.builder()",
            "                            .locale(\"fr\")",
            "                            .caseLevel(true)",
            "                            .collationCaseFirst(CollationCaseFirst.UPPER)",
            "                            .collationStrength(CollationStrength.IDENTICAL)",
            "                            .numericOrdering(true)",
            "                            .collationAlternate(CollationAlternate.SHIFTED)",
            "                            .collationMaxVariable(CollationMaxVariable.PUNCT)",
            "                            .normalization(false)",
            "                            .backwards(true)",
            "                            .build())",
        ].joined(separator: "\n")
        #expect(code.contains(expected))
        #expect(code.contains("// The Java driver builds a collation from its known options, so the"))
        #expect(code.contains("// collation's \"colour\" field is left out."))
    }

    @Test("A hint by index name is hintString, a key pattern is hint")
    func hints() {
        let byName = QueryCodeInput.find(QueryCodeFixtures.orders, QuerySpec(hint: .indexName("status_1")))
        let byPattern = QueryCodeInput.find(QueryCodeFixtures.orders, QuerySpec(hint: .keyPattern(["status": .int32(1)])))
        #expect(QueryCode.generate(byName, language: .java).contains("\n                    .hintString(\"status_1\")\n"))
        #expect(QueryCode.generate(byPattern, language: .java).contains("\n                    .hint(new Document(\"status\", 1))\n"))
    }

    @Test("A document that repeats a field name is noted: a Document keeps only the last value")
    func repeatedNames() {
        let document = BSONDocument(elements: [BSONElement(key: "a", value: .int32(1)), BSONElement(key: "a", value: .int32(2))])
        let (code, writer) = Self.literal(.document(document))
        #expect(code == #"new Document("a", 1).append("a", 2)"#)
        #expect(writer.notes.sentences == ["A document repeats a field name; a Document keeps only the last value."])
    }
}
