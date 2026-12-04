import Foundation
import Testing
@testable import PuggleDBKit

/// PHP on the mongodb/mongodb library: arrays for documents (objects where an array would be sent
/// as a BSON array), the extension's BSON classes for exact types, and Extended JSON for the output.
@Suite("Query Code: PHP")
struct PHPQueryCodeTests {
    private static func literal(_ value: BSONValue) -> (code: String, writer: PHPQueryCode.Writer) {
        var writer = PHPQueryCode.Writer()
        let code = writer.value(value).flatText
        return (code, writer)
    }

    @Test("A simple find is a complete script: use statements, the autoloader, a client, the find, each document printed")
    func simpleFind() {
        #expect(QueryCode.generate(QueryCodeFixtures.simpleFind, language: .php) == """
            <?php

            use MongoDB\\BSON\\Document;
            use MongoDB\\Client;

            require __DIR__ . '/vendor/autoload.php';

            $client = new Client('mongodb://localhost:27017');
            $collection = $client->selectCollection('shop', 'orders');

            $cursor = $collection->find(['status' => 'shipped']);

            foreach ($cursor as $document) {
                echo Document::fromPHP($document)->toRelaxedExtendedJSON(), PHP_EOL;
            }

            """)
    }

    @Test("A find with every option passes them in the options array")
    func findWithEveryOption() {
        #expect(QueryCode.generate(QueryCodeFixtures.findWithEveryOption, language: .php) == """
            <?php

            use MongoDB\\BSON\\Document;
            use MongoDB\\Client;

            require __DIR__ . '/vendor/autoload.php';

            $client = new Client('mongodb://localhost:27017');
            $collection = $client->selectCollection('shop', 'orders');

            $cursor = $collection->find(
                ['status' => 'shipped', 'total' => ['$gte' => 100.5]],
                [
                    'projection' => ['orderNo' => 1, 'total' => 1],
                    'sort' => ['total' => -1],
                    'skip' => 20,
                    'limit' => 10,
                    'hint' => ['status' => 1, 'total' => -1],
                    'collation' => ['locale' => 'en', 'strength' => 2],
                    'allowDiskUse' => true,
                    'maxTimeMS' => 5000,
                    'comment' => 'monthly report',
                ],
            );

            foreach ($cursor as $document) {
                echo Document::fromPHP($document)->toRelaxedExtendedJSON(), PHP_EOL;
            }

            """)
    }

    @Test("An aggregation passes the pipeline and its options array")
    func aggregateWithOptions() {
        #expect(QueryCode.generate(QueryCodeFixtures.aggregateWithOptions, language: .php) == """
            <?php

            use MongoDB\\BSON\\Document;
            use MongoDB\\Client;

            require __DIR__ . '/vendor/autoload.php';

            $client = new Client('mongodb://localhost:27017');
            $collection = $client->selectCollection('shop', 'orders');

            $cursor = $collection->aggregate(
                [
                    ['$match' => ['status' => 'shipped']],
                    ['$group' => ['_id' => '$customer', 'total' => ['$sum' => '$total']]],
                    ['$sort' => ['total' => -1]],
                ],
                [
                    'allowDiskUse' => true,
                    'collation' => ['locale' => 'en', 'strength' => 2],
                    'hint' => 'status_1',
                    'maxTimeMS' => 5000,
                    'comment' => 'top customers',
                ],
            );

            foreach ($cursor as $document) {
                echo Document::fromPHP($document)->toRelaxedExtendedJSON(), PHP_EOL;
            }

            """)
    }

    static let literals = QueryCodeFixtures.literals([
        "42",
        "-2147483648",
        "new Int64(42)",
        "new Int64(9007199254740993)",
        "new Int64('-9223372036854775808')",
        "42.0",
        "0.1",
        "-7.0",
        "1e300",
        "5e-324",
        "-0.0",
        "NAN",
        "INF",
        "-INF",
        "new Decimal128('1.50')",
        "'shipped'",
        "new ObjectId('66f1c0a2e4b0c9a1d2f3e4a5')",
        "true",
        "new UTCDateTime(new DateTimeImmutable('2026-09-28T14:03:11.123Z'))",
        "new UTCDateTime(new DateTimeImmutable('2026-09-28T14:03:11.000Z'))",
        "new UTCDateTime(253402300800000)",
        "null",
        "new Regex('^sku', 'i')",
        "new Regex('a.b', 'ilmsux')",
        "new Binary(base64_decode('AQID'), Binary::TYPE_GENERIC)",
        "new Binary(hex2bin('0e3b2a7c91d44f6a8b5e2c1d0f9a8b7e'), Binary::TYPE_UUID)",
        "new Binary(base64_decode('CAk='), 0x81)",
        "new Timestamp(increment: 7, timestamp: 1790604191)",
        "new MinKey()",
        "new MaxKey()",
        "new Javascript('x + 1')",
        "new Javascript('x + y', ['y' => 1])",
        #"Document::fromJSON('{"value":{"$symbol":"sym"}}')->get('value')"#,
        #"Document::fromJSON('{"value":{"$undefined":true}}')->get('value')"#,
        #"Document::fromJSON('{"value":{"$dbPointer":{"$ref":"shop.orders","$id":{"$oid":"66f1c0a2e4b0c9a1d2f3e4a5"}}}}')->get('value')"#,
        "['b' => 1, 'a' => 2]",
        "(object) []",
        "[1, 'two', null]",
        "[]",
    ])

    @Test("Each BSON type keeps its type: catches an Int64 written as a PHP int, which is sent as an Int32 when it fits, and an empty document sent as an array",
          arguments: literals)
    func literal(_ literalCase: LiteralCase) {
        #expect(Self.literal(literalCase.value).code == literalCase.code)
    }

    static let strings = QueryCodeFixtures.strings([
        #"'say "hi"'"#,
        #"'C:\temp'"#,
        #""line\nbreak\ttab\rreturn""#,
        #""a\u{0000}b\u{0001}c\u{007F}""#,
        #""\u{2028}\u{FEFF}\u{202E}""#,
        "'caf\u{E9} \u{1F4E6} \u{65E5}\u{672C}'",
        #"'$x #{y} it\'s'"#,
        #"'^\d+\.\d*$'"#,
    ])

    @Test("Strings are single-quoted, escaping only what PHP reads as an escape there; double-quoted with \\$ where control or invisible characters need escapes",
          arguments: strings)
    func string(_ stringCase: StringCase) {
        #expect(PHPQueryCode.string(stringCase.text) == stringCase.code)
    }

    @Test("A single-quoted string doubles a backslash only before a backslash, a quote or its end")
    func singleQuotedBackslashes() {
        #expect(PHPQueryCode.string("a\\\\b") == #"'a\\\b'"#)
        #expect(PHPQueryCode.string("end\\") == #"'end\\'"#)
        #expect(PHPQueryCode.string("q\\'") == #"'q\\\''"#)
        #expect(PHPQueryCode.string("$x\n") == #""\$x\n""#)
    }

    @Test("A nested document whose fields are named 0, 1, 2… or that's empty is an object, which PHP sends as a document; at the top level an array is always a document",
          arguments: [
              (["0": .string("a"), "1": .string("b")] as BSONDocument, false, "(object) ['0' => 'a', '1' => 'b']"),
              (["1": .string("a"), "0": .string("b")] as BSONDocument, false, "['1' => 'a', '0' => 'b']"),
              ([:] as BSONDocument, false, "(object) []"),
              (["0": .string("a")] as BSONDocument, true, "['0' => 'a']"),
              ([:] as BSONDocument, true, "[]"),
          ])
    func listShapedDocuments(_ document: BSONDocument, _ topLevel: Bool, _ expected: String) {
        var writer = PHPQueryCode.Writer()
        #expect(writer.document(document, topLevel: topLevel).flatText == expected)
    }

    @Test("The use statements are exactly the classes the code uses, sorted")
    func importsWhatItUses() {
        let input = QueryCodeFixtures.find(.array([.int64(1), .objectId(QueryCodeFixtures.id), .date(BSONDate(millisecondsSinceEpoch: 0))]))
        #expect(QueryCode.generate(input, language: .php).hasPrefix("""
            <?php

            use MongoDB\\BSON\\Document;
            use MongoDB\\BSON\\Int64;
            use MongoDB\\BSON\\ObjectId;
            use MongoDB\\BSON\\UTCDateTime;
            use MongoDB\\Client;

            """))
    }

    @Test("A find filter with an empty field name, which the PHP driver refuses, comes with a comment saying so")
    func emptyFieldName() {
        let input = QueryCodeFixtures.find(.document(["": .int32(1)]))
        #expect(QueryCode.generate(input, language: .php).contains("""
            // The PHP driver refuses a find filter with an empty field name (""), so this
            // find fails until it's renamed.
            $cursor = $collection->find(['value' => ['' => 1]]);
            """))
        let aggregate = QueryCodeInput.aggregate(QueryCodeFixtures.orders, pipeline: [["$match": .document(["": .int32(1)])]], options: AggregateOptions())
        #expect(!QueryCode.generate(aggregate, language: .php).contains("// The PHP driver"))
    }

    @Test("A UUID (binary subtype 3 or 4) that isn't 16 bytes long, which Binary refuses with an exception, is written as subtype 0 with a comment saying so")
    func uuidLengths() {
        let input = QueryCodeFixtures.find(.array([
            .binary(BSONBinary(subtype: 4, data: Data([1, 2, 3]))), .binary(BSONBinary(subtype: 3, data: Data())),
            .binary(QueryCodeFixtures.uuid), .binary(BSONBinary(subtype: 3, data: Data(repeating: 7, count: 16))),
        ]))
        let code = QueryCode.generate(input, language: .php)
        #expect(code.contains("""
            // The PHP driver refuses a UUID (binary subtype 3 or 4) that isn't 16 bytes
            // long, so it's written as subtype 0.
            $cursor = $collection->find(
            """))
        #expect(code.contains("new Binary(base64_decode('AQID'), Binary::TYPE_GENERIC)"))
        #expect(code.contains("new Binary(base64_decode(''), Binary::TYPE_GENERIC)"))
        #expect(code.contains("new Binary(hex2bin('0e3b2a7c91d44f6a8b5e2c1d0f9a8b7e'), Binary::TYPE_UUID)"))
        #expect(code.contains("new Binary(base64_decode('BwcHBwcHBwcHBwcHBwcHBw=='), Binary::TYPE_OLD_UUID)"))
    }
}
