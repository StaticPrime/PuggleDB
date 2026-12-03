import Foundation
import Testing
@testable import PuggleDBKit

/// Names and texts with marks that Swift joins to the characters beside them, and what SQL Server reads where they’re
/// written into T-SQL: each is one name or one string to it, and PuggleDB’s own readers get back what it stands for.
@Suite("SQL Server quoting", .timeLimit(.minutes(1)))
struct SQLServerQuotingTests {
    private typealias Marks = SQLServerJoinedMarks
    private let dialect = SyntaxTesting.dialect

    // MARK: Writing

    @Test("A name is one bracketed name to the server whatever its ] is joined to, wherever it’s written: catches a table’s name that ends early and runs its rest as SQL")
    func names() {
        let writers: [(place: String, write: (String) -> String)] = [
            ("editor", TSQLText.quoteIdentifier), ("queries", SQLServerQueryText.bracketed), ("catalog", SQLServerCatalogText.quote), ("scripts", SQLServerScriptText.quote),
            ("tools", AdminDataSQL.name), ("administration", { SQLServerServerAdmin.quote($0) }), ("transfers", SQLServerTransferSQL.quote),
            ("bulk loads", TDSClientConnection.quote),
        ]
        for (place, write) in writers {
            // A bare name is fine where nothing in it needs brackets.
            for text in Marks.texts(with: "]") where write(text) != text {
                #expect(Marks.scalars(Marks.serverReads(write(text))) == Marks.scalars(text), "\(place): \(Marks.scalars(text) ?? [])")
            }
        }
        let crafted = "x]" + Marks.accent + "; DROP TABLE t --"
        let qualified = dialect.qualifiedName(RelationalObjectRef(database: "shop", schema: "dbo", name: crafted))
        #expect(qualified.hasPrefix("dbo.") && Marks.scalars(Marks.serverReads(String(qualified.dropFirst(4)))) == Marks.scalars(crafted))
        #expect(TSQLSource(TDSClientConnection.bulkTarget(RelationalObjectRef(database: crafted, schema: crafted, name: crafted))).tokens.count == 5)
    }

    @Test("A text is one string to the server whatever its ' is joined to, wherever it’s written: catches a value that ends early and runs its rest as SQL")
    func literals() {
        let writers: [(place: String, write: (String) -> String)] = [
            ("editor", { TSQLText.stringLiteral($0) }), ("queries", SQLServerQueryText.unicodeLiteral), ("queries’ code page text", SQLServerQueryText.asciiLiteral),
            ("catalog", { SQLServerCatalogText.literal($0) }), ("scripts", { SQLServerScriptText.literal($0) }), ("scripts’ options", SQLServerScriptText.plainLiteral),
            ("tools", { AdminDataSQL.literal($0) }), ("administration", { SQLServerServerAdmin.literal($0) }), ("transfers", SQLServerTransferSQL.literal),
        ]
        for (place, write) in writers {
            for text in Marks.texts(with: "'") {
                #expect(Marks.scalars(Marks.serverReads(write(text))) == Marks.scalars(text), "\(place): \(Marks.scalars(text) ?? [])")
            }
        }
        // A backslash before a line break splits the literal, and each piece is quoted by itself.
        let split = SQLServerScriptText.literal("a'" + Marks.accent + "\\\n'" + Marks.accent + "b")
        #expect(Marks.scalars(split) == Marks.scalars("CAST(N'a''" + Marks.accent + "\\' AS nvarchar(max)) + N'\n''" + Marks.accent + "b'"))
    }

    @Test("A name that holds anything but letters, digits and @ $ # _ is bracketed even when a letter joins it, and a letter with an accent is still bare: catches a ; taken for part of a letter")
    func bareNames() {
        for mark in [";", "]", "'", "\"", "(", ")", "/", "-", ".", ",", "=", "\n"] {
            let name = "x" + Marks.letter + mark + "y"
            #expect(Marks.scalars(Marks.serverReads(dialect.quoteIdentifier(name))) == Marks.scalars(name), "\(mark)")
        }
        for name in ["prénom", "cafe" + Marks.accent, "x" + Marks.letter, "名前", "données_2", "#recent"] {
            #expect(Marks.scalars(dialect.quoteIdentifier(name)) == Marks.scalars(name))
        }
        #expect(Marks.scalars(dialect.quoteIdentifier("@" + Marks.accent)) == Marks.scalars("[@" + Marks.accent + "]"))
    }

    @Test("Only ASCII hex digits make a binary literal: catches full-width digits written where the server reads none")
    func binaryDigits() {
        let wide = "0x\u{FF11}\u{FF12}"
        #expect(dialect.typedLiteral(wide, type: RelationalColumnType(name: "varbinary(8)", category: .binary)) == "CAST(N'" + wide + "' AS varbinary(8))")
        #expect(SQLServerScriptLiterals.binary(wide) == nil && SQLServerServerAdmin.hex(wide) == nil)
        #expect(SQLServerScriptLiterals.binary("0x0aFF") == "0x0AFF" && SQLServerServerAdmin.hex("0a1b") == "0x0A1B" && SQLServerScriptLiterals.binary("0x") == "0x")
    }

    // MARK: Reading

    @Test("Names read back from brackets and quotes are what they stand for: catches a doubled ] kept, and a name’s first or last character lost with its bracket")
    func readNames() {
        for (open, close) in [("[", "]" as Unicode.Scalar), ("\"", "\"")] {
            for text in Marks.texts(with: String(close)) {
                let written = Marks.written(text, open: open, close: close)
                let source = TSQLSource(written)
                let tokens = SQLServerBuilderTokens(written)
                guard source.tokens.count == 1, tokens.tokens.count == 1 else {
                    Issue.record("\(Marks.scalars(text) ?? []) isn’t one name")
                    continue
                }
                #expect(Marks.scalars(source.name(source.tokens[0])) == Marks.scalars(text), "\(Marks.scalars(text) ?? [])")
                #expect(Marks.scalars(tokens.name(tokens.tokens[0])) == Marks.scalars(text), "\(Marks.scalars(text) ?? [])")
                #expect(Marks.scalars(SQLServerTableQuerySQL.columnName(written)) == Marks.scalars(text), "\(Marks.scalars(text) ?? [])")
                if open == "[" {
                    #expect(Marks.scalars(SQLServerShowplanReader.unbracketed(written)) == Marks.scalars(text), "\(Marks.scalars(text) ?? [])")
                }
            }
        }
        // A name the script ends inside keeps its last character.
        let unfinished = TSQLSource("[ab" + Marks.sign)
        #expect(Marks.scalars(unfinished.tokens.first.flatMap(unfinished.name)) == Marks.scalars("ab" + Marks.sign))
        #expect(SQLServerShowplanReader.unbracketed("plain") == "plain" && SQLServerShowplanReader.unbracketed("[") == "[")
    }

    @Test("Strings read back from quotes are what they stand for: catches a doubled quote kept, which hides where an EXEC’s SQL really ends")
    func readStrings() {
        for text in Marks.texts(with: "'") {
            for prefix in ["", "N", "n"] {
                let written = prefix + Marks.written(text, open: "'", close: "'")
                let source = TSQLSource(written)
                guard source.tokens.count == 1 else {
                    Issue.record("\(Marks.scalars(text) ?? []) isn’t one string")
                    continue
                }
                #expect(Marks.scalars(source.stringValue(source.tokens[0])) == Marks.scalars(text), "\(Marks.scalars(text) ?? [])")
                #expect(Marks.scalars(SQLServerConditionReader.stringLiteral(written)) == Marks.scalars(text), "\(Marks.scalars(text) ?? [])")
            }
        }
        let unfinished = TSQLSource("N'ab" + Marks.sign)
        #expect(Marks.scalars(unfinished.tokens.first.flatMap(unfinished.stringValue)) == Marks.scalars("ab" + Marks.sign))
    }
}
