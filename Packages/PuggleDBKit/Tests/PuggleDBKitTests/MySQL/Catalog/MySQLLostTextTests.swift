import Foundation
import Testing
@testable import PuggleDBKit

/// What of a table MySQL gives back without its emoji (`MySQLLostText`): what Copy Table and Paste Tables refuse, and
/// what scripts say above a table’s CREATE, or an index’s or check’s own.
@Suite("MySQL lost text", .timeLimit(.minutes(1)))
struct MySQLLostTextTests {
    typealias Fake = MySQLCatalogFake

    static func find(_ create: MySQLCreateStatement, session: ScriptedRelationalSession) async throws -> [MySQLLostText.Part] {
        try await MySQLLostText.find(in: create, table: MySQLCatalogReaderTests.orders, server: Fake.mysql80) { try await session.query($0, in: "shop").mySQLCatalogRows }
    }

    @Test("An expression, an expression default, a check, an index part and ENUM labels MySQL gave back with question marks are found, columns first, and real question marks aren’t: catches a copy or a script that writes “?” where emoji were without a word",
          arguments: ["`", "\""])
    func finds(_ quote: String) async throws {
        let session = Fake.session(rules: MySQLCatalogReaderTests.lostCharacterRules(quote: quote))
        let create = try MySQLCreateStatement(result: try await session.query("SHOW CREATE TABLE `shop`.`orders`", in: "shop"), what: "the table")
        let parts = try await Self.find(create, session: session)
        #expect(parts == [.labels(column: "e"), .defaultValue(column: "d"), .expression(column: "g"), .check("ck"), .index("fx")], "\(parts)")
        #expect(MySQLLostText.described(parts) == "“e”’s labels, “d”’s default, “g”’s expression, the check “ck” and the index “fx”")
    }

    @Test("A statement without a question mark costs no query, and one with them only in its columns reads only the columns: catches every copied or scripted table paying for three catalog reads")
    func costsLittle() async throws {
        let session = Fake.session(rules: MySQLCatalogReaderTests.detailRules())
        #expect(try await Self.find(MySQLCreateStatement(text: MySQLCatalogReaderTests.createOrders), session: session).isEmpty)
        #expect(session.sentSQL.isEmpty, "\(session.sentSQL)")
        let asked = MySQLCreateStatement(text: "CREATE TABLE `orders` (\n  `id` int NOT NULL,\n  `w` varchar(10) DEFAULT 'why?',\n  PRIMARY KEY (`id`)\n) ENGINE=InnoDB")
        #expect(try await Self.find(asked, session: session).isEmpty)
        #expect(session.sentSQL.count == 1 && session.sentSQL.first?.contains("FROM information_schema.COLUMNS") == true, "\(session.sentSQL)")
    }

    @Test("Script As ▸ Create, DROP and CREATE, and Generate Scripts say above such a table’s CREATE what MySQL gave back with question marks, and script it all the same; a table without them gets no comment: catches a script that makes a table with “?” where emoji were without a word")
    func scripts() async throws {
        let dialect = MySQLDialect(server: Fake.mysql80)
        let table = RelationalDefinitionTarget.object(MySQLCatalogReaderTests.orders, .table)
        let options = RelationalScriptOptions(includeTriggers: false)
        let note = "-- MySQL gave back the emoji in “e”’s labels, “d”’s default, “g”’s expression, the check “ck” and the index “fx” as question marks: "
            + "type them again before running it.\nCREATE TABLE `orders` (\n"
        let session = Fake.session(rules: MySQLCatalogReaderTests.lostCharacterRules(quote: "`"))
        let create = try await dialect.script(.create, for: table, options: options, session: session)
        #expect(create.hasPrefix(note), "\(create)")
        let both = try await dialect.script(.dropAndCreate, for: table, options: options, session: session)
        #expect(both.hasPrefix("DROP TABLE IF EXISTS `orders`;\n\n" + note), "\(both)")
        let generated = try await dialect.scriptObjects([table], options: options, session: session) { _ in }
        #expect(generated.contains(note), "\(generated)")
        let plain = try await dialect.script(.create, for: .object(MySQLScriptingTests.ref("kid"), .table), options: options, session: MySQLScriptingTests.scriptSession())
        #expect(plain.hasPrefix("CREATE TABLE `kid` (") && !plain.contains("-- "), "\(plain)")
    }

    @Test("An index or a check whose expression MySQL gave back without its emoji is scripted with question marks where they were, as SHOW CREATE TABLE writes it, under a comment saying so, by Script As ▸ Create, DROP and CREATE, and Generate Scripts; real question marks are kept without a word, and an index whose text can’t have lost any reads no SHOW CREATE TABLE: catches an index or check scripted with garbled text, or with “?” where emoji were without a word")
    func indexAndCheckScripts() async throws {
        let dialect = MySQLDialect(server: Fake.mysql80)
        let orders = MySQLCatalogReaderTests.orders
        let options = RelationalScriptOptions(includeTriggers: false)
        func check(_ name: String) -> RelationalDefinitionTarget {
            .other(kind: MySQLExplorerKind.checkConstraint.rawValue, database: "shop", schema: nil, name: name, parent: orders)
        }
        func note(_ part: String) -> String { "-- MySQL gave back the emoji in \(part) as question marks: type them again before running it.\n" }
        let session = Fake.session(rules: MySQLCatalogReaderTests.lostCharacterRules(quote: "`"))

        let index = try await dialect.script(.create, for: .index(orders, "fx"), options: options, session: session)
        #expect(index.hasPrefix(note("the index “fx”") + "CREATE INDEX `fx` ON ") && index.contains("((concat(`a`,_utf8mb4'????')))"), "\(index)")
        #expect(!index.contains("\u{F0}") && !index.contains("\u{FFFD}"), "\(index)")
        let condition = try await dialect.script(.create, for: check("ck"), options: options, session: session)
        #expect(condition.hasPrefix(note("the check “ck”") + "ALTER TABLE ") && condition.contains("ADD CONSTRAINT `ck` CHECK (`a` <> _utf8mb4'????')"),
                "\(condition)")
        #expect(!condition.contains("\u{F0}") && !condition.contains("\u{FFFD}"), "\(condition)")
        let both = try await dialect.script(.dropAndCreate, for: .index(orders, "fx"), options: options, session: session)
        #expect(both.hasPrefix("DROP INDEX `fx` ON ") && both.contains(";\n\n" + note("the index “fx”") + "CREATE INDEX `fx` ON "), "\(both)")
        let generated = try await dialect.scriptObjects([.index(orders, "fx"), check("ck")], options: options, session: session) { _ in }
        #expect(generated.contains(note("the index “fx”") + "CREATE INDEX `fx` ON ") && generated.contains(note("the check “ck”") + "ALTER TABLE "),
                "\(generated)")

        // Real question marks stay as they are.
        let real = try await dialect.script(.create, for: .index(orders, "fy"), options: options, session: session)
        #expect(real.contains("(concat(`a`,_utf8mb4'?')) DESC") && !real.contains("-- ") && !real.contains("????"), "\(real)")
        let realCheck = try await dialect.script(.create, for: check("cw"), options: options, session: session)
        #expect(realCheck.contains("CHECK (`w` <> _utf8mb4'?')") && !realCheck.contains("-- ") && !realCheck.contains("????"), "\(realCheck)")

        // The definition has the question marks too; an index without a “?” or a character past ASCII costs no SHOW CREATE TABLE.
        let reader = MySQLCatalogReader(server: Fake.mysql80)
        let reading = Fake.session(rules: MySQLCatalogReaderTests.lostCharacterRules(quote: "`"))
        let definition = try await reader.definition(of: .index(orders, "fx"), session: reading)
        #expect(definition.contains("((concat(`a`,_utf8mb4'????')))") && !definition.contains("\u{FFFD}"), "\(definition)")
        let before = reading.sentSQL.count
        _ = try await reader.definition(of: .index(orders, "PRIMARY"), session: reading)
        #expect(!reading.sentSQL.dropFirst(before).contains { $0.hasPrefix("SHOW CREATE") }, "\(reading.sentSQL)")
    }
}
