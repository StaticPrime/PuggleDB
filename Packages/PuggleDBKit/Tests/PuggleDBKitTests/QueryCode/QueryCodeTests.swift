import Foundation
import Testing
@testable import PuggleDBKit

/// What every language's Query Code shares: the language menu's names, the connection string, which
/// options a query writes, and code that's tidy to paste.
@Suite("Query Code")
struct QueryCodeTests {
    @Test("The languages are listed in menu order with their names and file extensions")
    func languages() {
        #expect(QueryCodeLanguage.allCases == [.shell, .javascript, .python, .java, .csharp, .php, .ruby, .go])
        #expect(QueryCodeLanguage.allCases.map(\.displayName) == [
            "MongoDB Shell", "JavaScript (Node.js)", "Python", "Java", "C#", "PHP", "Ruby", "Go",
        ])
        #expect(QueryCodeLanguage.allCases.map(\.fileExtension) == ["js", "js", "py", "java", "cs", "php", "rb", "go"])
        #expect(QueryCodeLanguage.go.id == .go)
    }

    @Test("Programs connect to localhost when no connection string is given, and the shell's code doesn't connect at all",
          arguments: QueryCodeLanguage.allCases)
    func defaultConnectionString(_ language: QueryCodeLanguage) {
        let code = QueryCode.generate(QueryCodeFixtures.simpleFind, language: language)
        #expect(code.contains("mongodb://localhost:27017") == (language != .shell))
    }

    @Test("The connection string appears as given, as a string literal with its quotes and backslashes escaped: catches code that doesn't compile for an odd password-free URI",
          arguments: [
              (QueryCodeLanguage.javascript, #"new MongoClient("mongodb://h:1/?appName=say \"hi\" \\ end")"#),
              (.python, #"MongoClient(r'mongodb://h:1/?appName=say "hi" \ end')"#),
              (.java, #"MongoClients.create("mongodb://h:1/?appName=say \"hi\" \\ end")"#),
              (.csharp, #"new MongoClient(@"mongodb://h:1/?appName=say ""hi"" \ end")"#),
              (.php, #"new Client('mongodb://h:1/?appName=say "hi" \ end')"#),
              (.ruby, #"Mongo::Client.new('mongodb://h:1/?appName=say "hi" \ end', database: "shop")"#),
              (.go, #"ApplyURI(`mongodb://h:1/?appName=say "hi" \ end`)"#),
          ])
    func connectionStringIsEscaped(_ language: QueryCodeLanguage, _ expected: String) {
        let code = QueryCode.generate(QueryCodeFixtures.simpleFind, language: language, connectionString: #"mongodb://h:1/?appName=say "hi" \ end"#)
        #expect(code.contains(expected))
    }

    @Test("Options that change nothing aren't written: no skip, a limit or time limit of 0, an empty comment, projection or sort; catches the app's own defaults leaking into the code",
          arguments: QueryCodeLanguage.allCases)
    func unsetOptionsAreLeftOut(_ language: QueryCodeLanguage) {
        let unset = QueryCodeInput.find(QueryCodeFixtures.orders, QuerySpec(
            filter: ["status": .string("shipped")], projection: [:], sort: [:], skip: 0, limit: 0, maxTimeMS: 0, comment: ""
        ))
        let negative = QueryCodeInput.find(QueryCodeFixtures.orders, QuerySpec(filter: ["status": .string("shipped")], skip: -5, limit: -1))
        let simple = QueryCode.generate(QueryCodeFixtures.simpleFind, language: language)
        #expect(QueryCode.generate(unset, language: language) == simple)
        #expect(QueryCode.generate(negative, language: language) == simple)
        #expect(!simple.contains("PuggleDB"))
        #expect(!simple.contains("60000"))
    }

    @Test("Every program ends in a new line and no line ends in a space; only Go indents with tabs, as Go's standard format does",
          arguments: QueryCodeLanguage.allCases)
    func tidyText(_ language: QueryCodeLanguage) {
        for input in [QueryCodeFixtures.simpleFind, QueryCodeFixtures.findWithEveryOption, QueryCodeFixtures.aggregateWithOptions] {
            let code = QueryCode.generate(input, language: language)
            #expect(code.hasSuffix("\n") && !code.hasSuffix("\n\n"))
            #expect(QueryCodeFixtures.linesWithTrailingWhitespace(code).isEmpty)
            #expect(code.contains("\t") == (language == .go))
        }
    }

    @Test("A long filter breaks into one field per line, a short one stays on one line: catches a layout that never wraps",
          arguments: QueryCodeLanguage.allCases)
    func longDocumentsBreak(_ language: QueryCodeLanguage) {
        let long = QueryCodeInput.find(QueryCodeFixtures.orders, QuerySpec(filter: BSONDocument(elements: (1...12).map {
            BSONElement(key: "field\($0)", value: .string("value number \($0)"))
        })))
        let shortLines = QueryCode.generate(QueryCodeFixtures.simpleFind, language: language).split(separator: "\n")
        let longLines = QueryCode.generate(long, language: language).split(separator: "\n")
        #expect(longLines.filter { $0.contains("field") }.count == 12)
        #expect(shortLines.filter { $0.contains("status") }.count == 1)
    }

    @Test("A find on an empty filter and an aggregation with an empty pipeline still make whole programs",
          arguments: QueryCodeLanguage.allCases)
    func emptyQueries(_ language: QueryCodeLanguage) {
        let find = QueryCode.generate(.find(QueryCodeFixtures.orders, QuerySpec()), language: language)
        let aggregate = QueryCode.generate(.aggregate(QueryCodeFixtures.orders, pipeline: [], options: AggregateOptions()), language: language)
        let emptyFilter = ["{}", "{}", "{}", "new Document()", "new BsonDocument()", "[]", "{}", "bson.D{}"]
        let emptyPipeline = ["aggregate([])", "aggregate([])", "aggregate([])", "Arrays.asList()", "Array.Empty<BsonDocument>()", "aggregate([])",
                             "aggregate([])", "mongo.Pipeline{}"]
        let index = QueryCodeLanguage.allCases.firstIndex(of: language)!
        #expect(find.contains(emptyFilter[index]))
        #expect(aggregate.contains(emptyPipeline[index]))
    }

    @Test("Text the same query generates twice is the same text")
    func deterministic() {
        for language in QueryCodeLanguage.allCases {
            let input = QueryCodeFixtures.find(.document(BSONDocument(elements: QueryCodeFixtures.typeValues.map { BSONElement(key: $0.0, value: $0.1) })))
            #expect(QueryCode.generate(input, language: language) == QueryCode.generate(input, language: language))
        }
    }

    // MARK: Shared text

    @Test("Doubles are written with their shortest exact digits and a tidy exponent",
          arguments: [
              (5.0, "5.0"), (0.1, "0.1"), (-2.5, "-2.5"), (1e16, "1e16"), (1e-7, "1e-7"), (2.5e-5, "2.5e-5"), (1e300, "1e300"),
              (5e-324, "5e-324"), (1.7976931348623157e308, "1.7976931348623157e308"), (-0.0, "-0.0"), (123456789012345.0, "123456789012345.0"),
          ])
    func doubleLiterals(_ value: Double, _ expected: String) {
        #expect(QueryCodeText.doubleLiteral(value) == expected)
        #expect(Double(expected)?.bitPattern == value.bitPattern)
    }

    @Test("A date's calendar parts are UTC, with exact milliseconds, and there are none past year 9999")
    func dateParts() throws {
        let parts = try #require(QueryCodeText.dateParts(BSONDate(millisecondsSinceEpoch: -1500)))
        let fields: [Int] = [parts.year, parts.month, parts.day, parts.hour, parts.minute, parts.second, parts.millisecond]
        #expect(fields == [1969, 12, 31, 23, 59, 58, 500])
        #expect(QueryCodeText.dateParts(BSONDate(millisecondsSinceEpoch: 253_402_300_800_000)) == nil)
    }

    @Test("Notes are said once each and wrapped to fit a comment")
    func notesWrap() {
        var notes = QueryCodeNotes()
        notes.add("PyMongo can't send BSON undefined, so it's written as None, which is the closest type that it can send.")
        notes.add("PyMongo can't send BSON undefined, so it's written as None, which is the closest type that it can send.")
        #expect(notes.sentences.count == 1)
        #expect(notes.commentLines(width: 40) == [
            "PyMongo can't send BSON undefined, so", "it's written as None, which is the", "closest type that it can send.",
        ])
    }

    @Test("A collation's typed options are read, and anything else is reported as left out, its name escaped: catches a line break ending the comment early")
    func collationOptions() {
        let options = CollationOptions([
            "locale": .string("fr"), "strength": .double(2), "caseLevel": .bool(true), "backwards": .string("yes"), "strenght": .int32(1),
        ])
        #expect(options.locale == "fr")
        #expect(options.strength == 2)
        #expect(options.caseLevel == true)
        #expect(options.unsupported == ["backwards", "strenght"])
        #expect(options.note(driver: "The Java driver")
            == "The Java driver builds a collation from its known options, so the collation's \"backwards\", \"strenght\" fields are left out.")
        #expect(CollationOptions(["line\nbreak": .int32(1)]).note(driver: "The Go driver")
            == #"The Go driver builds a collation from its known options, so the collation's "line\nbreak" field is left out."#)
    }
}
