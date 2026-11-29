import Foundation
import Testing
@testable import PuggleDBKit

/// Scripts read into batches: `GO` lines with their exact grammar, the SQLCMD commands PuggleDB runs, and server lines
/// mapped back to the script’s.
@Suite("SQL Server scripts and batches", .timeLimit(.minutes(1)))
struct SQLServerScriptTests {
    // MARK: GO

    @Test("GO ends a batch in any case, with spaces, a count or a comment, and at the end without a line break: catches a batch sent with its GO")
    func goLines() throws {
        #expect(try SyntaxTesting.batchTexts("SELECT 1\nGO\nSELECT 2") == ["SELECT 1", "SELECT 2"])
        #expect(try SyntaxTesting.batchTexts("SELECT 1\n  go  \nSELECT 2\nGo") == ["SELECT 1", "SELECT 2"])
        #expect(try SyntaxTesting.batchTexts("SELECT 1\nGO -- done\nSELECT 2\nGO /* twice */ ") == ["SELECT 1", "SELECT 2"])
        #expect(try SyntaxTesting.batchTexts("SELECT 1\r\nGO\r\nSELECT 2") == ["SELECT 1", "SELECT 2"])
        let script = try SQLServerScript("INSERT INTO t DEFAULT VALUES\nGO 5\nSELECT COUNT(*) FROM t\nGO\t2 -- again")
        #expect(script.batches.map(\.repeatCount) == [5, 2])
    }

    @Test("GO inside a string, a quoted name or a comment, or not first on its line, is just text: catches a string split in two at a GO line")
    func goAsText() throws {
        #expect(try SyntaxTesting.batchTexts("SELECT 'a\nGO\nb'") == ["SELECT 'a\nGO\nb'"])
        #expect(try SyntaxTesting.batchTexts("SELECT [a\nGO\nb], \"c\nGO\"") == ["SELECT [a\nGO\nb], \"c\nGO\""])
        #expect(try SyntaxTesting.batchTexts("/* one\n/* nested\nGO\n*/\nGO\n*/ SELECT 1") == ["/* one\n/* nested\nGO\n*/\nGO\n*/ SELECT 1"])
        #expect(try SyntaxTesting.batchTexts("SELECT 1 GO\nGOTO done\ndone: SELECT 2") == ["SELECT 1 GO\nGOTO done\ndone: SELECT 2"])
        #expect(try SyntaxTesting.batchTexts("/* c */ GO\nSELECT 1") == ["/* c */ GO\nSELECT 1"])
        #expect(try SyntaxTesting.batchTexts("-- GO\nSELECT 1") == ["-- GO\nSELECT 1"])
    }

    @Test("A GO line with anything but a count and a comment is a mistake said before anything is sent: catches GO; sent to the server")
    func goMistakes() {
        let semicolon = SyntaxTesting.scriptError("SELECT 1\nGO;\nSELECT 2")
        #expect(semicolon?.line == 2 && semicolon?.message.contains("semicolon") == true && semicolon?.range == NSRange(location: 11, length: 1))
        #expect(SyntaxTesting.scriptError("SELECT 1\nGO x")?.message.contains("only be followed by") == true)
        #expect(SyntaxTesting.scriptError("SELECT 1\nGO 3 4")?.line == 2)
        #expect(SyntaxTesting.scriptError("SELECT 1\nGO 0")?.message.contains("GO 0") == true)
        #expect(SyntaxTesting.scriptError("SELECT 1\nGO 99999999999")?.message.contains("too large") == true)
        #expect(SyntaxTesting.scriptError("SELECT 1\nGO (1)")?.line == 2)
        #expect(SyntaxTesting.scriptError("SELECT 1\nGO 1 /* spans\nlines */ SELECT 2") != nil)
        #expect(SyntaxTesting.scriptError("SELECT 1\nGO 1 /* spans\nlines */\nSELECT 2") == nil)
    }

    @Test("Batches of only white space and comments are left out, and blank lines around a batch go: catches an empty batch sent, or lines that don’t match")
    func emptyBatches() throws {
        let script = try SQLServerScript("GO\n\n-- nothing\nGO\n\n\n  SELECT 1   \n\nGO\nGO 4")
        #expect(script.batches.map(\.text) == ["  SELECT 1"])
        #expect(script.batches.first?.startLine == 7)
        #expect(try SQLServerScript("").batches.isEmpty && (try SQLServerScript("  \n\n").batches.isEmpty))
    }

    // MARK: Lines

    @Test("Each batch knows its script line, and a server line maps back to the script’s: catches an error placed on the batch’s line instead of the script’s")
    func lineMapping() throws {
        let script = try SQLServerScript("SELECT 1\nGO\n\n-- second\nSELECT 2\nSELECT x\r\nGO\nSELECT 3")
        #expect(script.batches.map(\.startLine) == [1, 4, 8])
        let second = script.batches[1]
        #expect(second.text == "-- second\nSELECT 2\nSELECT x")
        #expect(second.scriptLine(ofLine: 3) == 6 && second.scriptLine(ofLine: 1) == 4 && second.scriptLine(ofLine: 9) == nil)
        #expect(second.range == NSRange(location: 13, length: 27))
        #expect(second.relational.startLine == 4 && second.relational.text == second.text)
    }

    @Test("Run Batch picks the batch whose lines hold the cursor, its GO line included: catches the batch after the cursor run instead")
    func batchAtCursor() throws {
        let text = "SELECT 1\nGO\n\nSELECT 2\nGO\n-- only a comment\nGO\nSELECT 3"
        let script = try SQLServerScript(text)
        #expect(script.batch(at: 3)?.text == "SELECT 1")
        #expect(script.batch(at: 10)?.text == "SELECT 1")
        #expect(script.batch(at: 12)?.text == "SELECT 2")
        #expect(script.batch(at: SyntaxTesting.offset(of: "only", in: text)) == nil)
        #expect(script.batch(at: (text as NSString).length)?.text == "SELECT 3")
        #expect(SyntaxTesting.dialect.batch(at: 12, in: text)?.text == "SELECT 2")
        #expect(try SyntaxTesting.dialect.batches(in: text).map(\.text) == ["SELECT 1", "SELECT 2", "SELECT 3"])
    }

    @Test("A selection runs alone, split at its GO lines, with ranges and lines still the script’s: catches a selection’s errors placed at line 1")
    func selections() throws {
        let text = "SELECT 0\nSELECT 1\nGO\nSELECT 2 FROM t\nSELECT 3"
        let selection = NSRange(location: SyntaxTesting.offset(of: "SELECT 1", in: text), length: SyntaxTesting.offset(of: " FROM t", in: text) - 9)
        let script = try SQLServerScript(text, range: selection)
        #expect(script.batches.map(\.text) == ["SELECT 1", "SELECT 2"])
        #expect(script.batches.map(\.startLine) == [2, 4])
        // A selection that starts in the middle of a line doesn’t make “GO” there a batch separator.
        let middle = try SQLServerScript("PRINT 'x' GO\nSELECT 1", range: NSRange(location: 10, length: 12))
        #expect(middle.batches.map(\.text) == ["GO\nSELECT 1"])
    }

    // MARK: SQLCMD

    @Test("SQLCMD variables are replaced in code, strings and GO counts, :setvar overriding the options’ and names in any case: catches $(name) sent to the server")
    func variables() throws {
        let script = try SQLServerScript(":setvar Table orders\n:setvar Label \"it's \"\"big\"\"\"\nSELECT '$(label)' FROM dbo.$(TABLE)\nGO $(times)",
                                         options: SQLServerScriptOptions(variables: ["times": "2", "Table": "ignored"]))
        #expect(script.batches.first?.text == "SELECT 'it's \"big\"' FROM dbo.orders")
        #expect(script.batches.first?.repeatCount == 2)
        #expect(script.variables["Table"] == "orders" && script.variables["Label"] == "it's \"big\"")
        let removed = SyntaxTesting.scriptError(":setvar x 1\n:setvar x\nSELECT $(x)")
        #expect(removed?.line == 3 && removed?.message.contains("x has no value") == true)
        #expect(SyntaxTesting.scriptError(":setvar x hello world")?.message.contains("double quotes") == true)
        #expect(SyntaxTesting.scriptError(":setvar 1x a")?.message.contains("name") == true)
    }

    @Test("An undefined variable is a mistake, except in a string of a script with no SQLCMD in it: catches a script that never meant SQLCMD refused")
    func undefinedVariables() throws {
        #expect(try SyntaxTesting.batchTexts("SELECT '$(not a variable)', N'cost: $(price)'") == ["SELECT '$(not a variable)', N'cost: $(price)'"])
        #expect(SyntaxTesting.scriptError("SELECT * FROM $(table)")?.message.contains("table has no value") == true)
        #expect(SyntaxTesting.scriptError(":setvar a 1\nSELECT '$(price)'")?.line == 2)
        #expect(SyntaxTesting.scriptError("SELECT '$(price)'", options: SQLServerScriptOptions(variables: ["a": "1"])) != nil)
        #expect(SyntaxTesting.scriptError("SELECT $(1x)")?.message.contains("starts a SQLCMD variable") == true)
        #expect(try SyntaxTesting.batchTexts("-- $(nothing) in a comment\nSELECT 1") == ["-- $(nothing) in a comment\nSELECT 1"])
    }

    @Test("Command lines go as empty lines, so the server’s line numbers still match the script’s: catches errors a line off after a :setvar")
    func commandLines() throws {
        let script = try SQLServerScript("SELECT 1\n:setvar x 2\nSELECT $(x)\nSELECT y")
        let batch = try #require(script.batches.first)
        #expect(batch.text == "SELECT 1\n\nSELECT 2\nSELECT y")
        #expect(batch.scriptLine(ofLine: 4) == 4)
    }

    @Test(":on error exit makes the batches after it stop the script when they fail, and :on error ignore lets it go on: catches a script that ploughs on after an error it was told to stop at")
    func onError() throws {
        let script = try SQLServerScript("SELECT 1\nGO\n:on error exit\nSELECT 2\nGO\n:on error ignore\nSELECT 3")
        #expect(script.batches.map(\.stopsOnError) == [false, true, false])
        #expect(SyntaxTesting.scriptError(":on error retry")?.message.contains("exit or ignore") == true)
    }

    @Test(":r puts a file in place of its line, GO lines and commands in it working, with its lines traced to the file: catches an included file’s errors placed in the script")
    func includes() throws {
        let files = ["tables.sql": "CREATE TABLE a (x int)\nGO\nCREATE TABLE b (y int)\nSELECT $(mark)", "loop.sql": ":r loop.sql"]
        let options = SQLServerScriptOptions(variables: ["mark": "1"]) { path in
            guard let text = files[path] else { throw DatabaseError.configuration(message: "There’s no file named \(path).") }
            return text
        }
        let script = try SQLServerScript("SELECT 0\n:r tables.sql\nSELECT 9", options: options)
        #expect(script.batches.map(\.text) == ["SELECT 0\nCREATE TABLE a (x int)", "CREATE TABLE b (y int)\nSELECT 1\nSELECT 9"])
        let second = script.batches[1]
        #expect(second.origin(ofLine: 1) == SQLServerLineOrigin(file: "tables.sql", line: 3, scriptLine: 2))
        #expect(second.origin(ofLine: 3) == SQLServerLineOrigin(file: nil, line: 3, scriptLine: 3))
        #expect(script.batches[0].origin(ofLine: 2)?.file == "tables.sql")
        let loop = SyntaxTesting.scriptError(":r \"loop.sql\"", options: options)
        #expect(loop?.message.contains("includes itself") == true && loop?.line == 1)
        #expect(SyntaxTesting.scriptError(":r missing.sql", options: options)?.message.contains("no file named missing.sql") == true)
        #expect(SyntaxTesting.scriptError(":r tables.sql")?.message.contains("can’t include") == true)
    }

    @Test(":connect and !! are refused with a sentence, and other commands are noted and skipped: catches a shell command run from a script")
    func refusedAndSkipped() throws {
        #expect(SyntaxTesting.scriptError("SELECT 1\n:connect other")?.message.contains(":connect") == true)
        #expect(SyntaxTesting.scriptError("!! rm -rf /")?.message.contains("shell command") == true)
        let script = try SQLServerScript(":out results.txt\n:setvar a 1\n:listvar\nSELECT 1\nGO\n:ed\n:frobnicate")
        #expect(script.notes.count == 4 && script.notes.map(\.beforeBatch) == [0, 0, 1, 1])
        #expect(script.notes[0].message.contains(":out on line 1") && script.notes[1].message.contains("a = \"1\""))
        #expect(script.notes[3].message.contains("isn’t a SQLCMD command"))
    }

    @Test(":exit(query) runs the batch with the query and stops, :quit stops without it, and :reset throws the batch away: catches text after :quit run")
    func exitQuitReset() throws {
        let exit = try SQLServerScript("SELECT 1\n:exit(SELECT 2)\nSELECT 3")
        #expect(exit.batches.map(\.text) == ["SELECT 1\nSELECT 2"] && exit.notes.count == 1)
        let quit = try SQLServerScript("SELECT 1\nGO\nSELECT 2\n:quit\nSELECT 3")
        #expect(quit.batches.map(\.text) == ["SELECT 1"] && quit.notes.first?.message.contains("isn’t run") == true)
        let reset = try SQLServerScript("SELECT 1\n:reset\nSELECT 2")
        #expect(reset.batches.map(\.text) == ["SELECT 2"])
    }

    @Test("The :setvar and :on error lines above a selection count for it: catches a selected statement refused for a variable set above it")
    func settingsBeforeSelection() throws {
        let text = ":setvar db shop\n:on error exit\nGO\nSELECT * FROM $(db).dbo.t"
        let selection = NSRange(location: SyntaxTesting.offset(of: "SELECT", in: text), length: 26)
        let script = try SQLServerScript(text, range: selection)
        #expect(script.batches.first?.text == "SELECT * FROM shop.dbo.t" && script.batches.first?.stopsOnError == true)
    }

    @Test("A script error reads as a sentence with its line, or the included file’s: catches an error without a place")
    func errorDescriptions() {
        #expect(SQLServerScriptError(message: "Oops.", range: NSRange(location: 0, length: 1), line: 3).errorDescription == "Line 3: Oops.")
        #expect(SQLServerScriptError(message: "Oops.", range: NSRange(location: 0, length: 1), line: 3, file: "a.sql", fileLine: 7).errorDescription
                == "a.sql, line 7 (included on line 3): Oops.")
    }
}
