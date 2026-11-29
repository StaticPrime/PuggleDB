import Foundation
import Testing
@testable import PuggleDBKit

/// Workbench scripts read into commands: lines, continuations, comments, repeat counts, the parameters line, problems
/// with their lines, and the commands a cursor or selection picks.
@Suite("Redis Workbench scripts", .timeLimit(.minutes(1)))
struct RedisScriptTests {
    private func arguments(_ command: RedisScriptCommand) -> [String] {
        command.arguments.map { String(decoding: $0, as: UTF8.self) }
    }

    @Test("Each unindented line starts a command, an indented one continues it, and blank lines are skipped: catches an indented argument sent as a command of its own")
    func continuations() {
        let script = RedisScript("SET a 1\nFT.CREATE idx\n    ON HASH\n\n    SCHEMA name TEXT\nGET a")
        #expect(script.commands.count == 3)
        #expect(arguments(script.commands[1]) == ["FT.CREATE", "idx", "ON", "HASH", "SCHEMA", "name", "TEXT"])
        #expect(script.commands[1].text == "FT.CREATE idx ON HASH SCHEMA name TEXT")
        #expect(script.commands[1].lines == 2...5)
        #expect(script.commands[2].lines == 6...6)
        #expect(script.problems.isEmpty)
        #expect(script.isRunnable)
    }

    @Test("An indented first line starts a command, and tabs indent too: catches a script whose first line is lost")
    func indentedFirstLine() {
        let script = RedisScript("   PING\n\tHELLO")
        #expect(script.commands.count == 1)
        #expect(arguments(script.commands[0]) == ["PING", "HELLO"])
    }

    @Test("// starts a comment at the start of a line or after a space, outside quotes: catches a URL argument or a quoted // cut short")
    func comments() {
        let script = RedisScript("""
            // a whole-line comment
            SET url http://example.com // the home page
            SET quoted "a // b" 'c // d'
                // an indented comment
            ECHO "escaped \\" quote // still inside"
            GET a// not a comment start
            """)
        #expect(script.commands.count == 4)
        #expect(arguments(script.commands[0]) == ["SET", "url", "http://example.com"])
        #expect(arguments(script.commands[1]) == ["SET", "quoted", "a // b", "c // d"])
        #expect(arguments(script.commands[2]) == ["ECHO", "escaped \" quote // still inside"])
        #expect(arguments(script.commands[3]) == ["GET", "a//", "not", "a", "comment", "start"])
    }

    @Test("A quote opened on one line is still open on the next, so // there isn’t a comment: catches a continued string cut at //")
    func quotesAcrossLines() {
        let script = RedisScript("SET k \"one\n  // two\"")
        // A line that is only a comment is skipped before quotes are considered, as in the editor.
        #expect(script.commands[0].problem != nil)
        let continued = RedisScript("SET k \"one\n  two // three\"")
        #expect(arguments(continued.commands[0]) == ["SET", "k", "one two // three"])
    }

    @Test("A leading number repeats the command: catches a repeat count sent to the server as the command name")
    func repeats() {
        let script = RedisScript("5 INCR counter\n2 SET a \"b c\"")
        #expect(script.commands[0].repeatCount == 5)
        #expect(arguments(script.commands[0]) == ["INCR", "counter"])
        #expect(script.commands[0].text == "INCR counter")
        #expect(script.commands[1].repeatCount == 2)
        #expect(script.executionCount == 7)
        #expect(script.expandedText == "INCR counter\nINCR counter\nINCR counter\nINCR counter\nINCR counter\nSET a \"b c\"\nSET a \"b c\"")
    }

    @Test("Repeat counts that aren’t whole numbers of 1 or more, or that have no command, are problems on their line", arguments: [
        ("0 INCR x", "The repeat count “0” must be a whole number of 1 or more."),
        ("-2 INCR x", "The repeat count “-2” must be a whole number of 1 or more."),
        ("1.5 INCR x", "The repeat count “1.5” must be a whole number of 1 or more."),
        ("3", "There’s no command after the repeat count 3."),
        ("1000001 PING", "A command can be repeated at most 100,000 times, not 1,000,001."),
    ])
    func badRepeats(_ line: String, _ message: String) {
        let script = RedisScript("PING\n" + line)
        #expect(script.commands.count == 2)
        let problem = script.commands[1].problem
        #expect(problem?.message == message)
        #expect(problem?.line == 2)
        #expect(problem?.errorDescription == "Line 2: " + message)
        #expect(script.commands[1].arguments.isEmpty)
        #expect(!script.isRunnable)
        #expect(script.errors.count == 1)
    }

    @Test("A command that can’t be split keeps its line and range for underlining: catches an error reported on the wrong line")
    func unbalancedQuote() {
        let text = "PING\n  \nSET a \"open\nGET b"
        let script = RedisScript(text)
        let problem = script.commands[1].problem
        #expect(problem?.line == 3)
        #expect(problem?.message == RedisCommandLineError.unbalancedQuotes.errorDescription)
        let range = try? #require(problem?.range)
        #expect(range.map { (text as NSString).substring(with: $0) } == "SET a \"open")
        #expect(script.commands[2].problem == nil)
    }

    @Test("A first line in brackets gives the run’s settings, with a warning for each it can’t use: catches a tutorial’s parameters sent as a command")
    func parametersLine() {
        let script = RedisScript("[results=group;mode=raw;pipeline=10;run_confirmation=true;executable=false;color=blue;pipeline2]\nPING")
        let parameters = script.parameters
        #expect(parameters?.resultsMode == .group)
        #expect(parameters?.replyMode == .raw)
        #expect(parameters?.batchSize == 10)
        #expect(parameters?.runConfirmation == true)
        #expect(parameters?.executable == false)
        #expect(parameters?.other == ["color": "blue"])
        #expect(script.problems.map(\.severity) == [.warning, .warning])
        #expect(script.problems.allSatisfy { $0.line == 1 })
        #expect(script.commands.count == 1)
        #expect(script.isRunnable)
        let options = RedisWorkbenchOptions().applying(script.parameters)
        #expect(options.resultsMode == .group && options.replyMode == .raw && options.batchSize == 10)
    }

    @Test("Parameter values the Workbench reads its own way are accepted, and bad ones fall back with a sentence", arguments: [
        ("results=DEFAULT", RedisScriptParameters(resultsMode: .separate), 0),
        ("results=GROUP_MODE", RedisScriptParameters(resultsMode: .group), 0),
        ("results=SILENT", RedisScriptParameters(resultsMode: .silent), 0),
        ("mode=ASCII", RedisScriptParameters(replyMode: .escaped), 0),
        ("pipeline=-1", RedisScriptParameters(), 1),
        ("mode=hex", RedisScriptParameters(), 1),
        (" results = group ; pipeline = 0 ", RedisScriptParameters(resultsMode: .group, batchSize: 0), 0),
    ])
    func parameterValues(_ text: String, _ expected: RedisScriptParameters, _ warnings: Int) {
        let (parameters, problems) = RedisScriptParameters.parse(text)
        #expect(parameters == expected)
        #expect(problems.count == warnings)
    }

    @Test("Text after the parameters on the first line starts the first command: catches a one-line tutorial block losing its command")
    func commandAfterParameters() {
        let script = RedisScript("[pipeline=2] SET a 1\nGET a")
        #expect(script.parameters?.batchSize == 2)
        #expect(script.commands.map(\.text) == ["SET a 1", "GET a"])
        #expect(script.commands[0].lines == 1...1)
    }

    @Test("Only the first line can hold parameters: catches a later bracketed line swallowed")
    func laterBrackets() {
        let script = RedisScript("PING\n[pipeline=2]")
        #expect(script.parameters == nil)
        #expect(script.commands.count == 2)
        #expect(arguments(script.commands[1]) == ["[pipeline=2]"])
    }

    @Test("The command at the cursor is the one on its line, else the nearest above, else the first below: catches Run Current running nothing on a blank line")
    func cursor() {
        let text = "\nSET a 1\n  EX 10\n\nGET a\n"
        let script = RedisScript(text)
        func command(atLine line: Int) -> String? {
            let offset = text.split(separator: "\n", omittingEmptySubsequences: false).prefix(line - 1).reduce(0) { $0 + $1.utf16.count + 1 }
            return script.command(atOffset: offset)?.text
        }
        #expect(command(atLine: 1) == "SET a 1 EX 10")
        #expect(command(atLine: 3) == "SET a 1 EX 10")
        #expect(command(atLine: 4) == "SET a 1 EX 10")
        #expect(command(atLine: 5) == "GET a")
        #expect(command(atLine: 6) == "GET a")
        #expect(script.line(atOffset: 0) == 1)
        #expect(script.line(atOffset: (text as NSString).length) == 6)
    }

    @Test("A selection runs every command it touches, and a selection ending at a line’s start doesn’t take that line: catches Run Selection sending one command too many")
    func selection() {
        let text = "PING\nSET a 1\n  EX 10\nGET a\nDEL a"
        let script = RedisScript(text)
        let ns = text as NSString
        let fromSetToGet = NSRange(location: ns.range(of: "a 1").location, length: ns.range(of: "GET").location + 1 - ns.range(of: "a 1").location)
        #expect(script.commands(in: fromSetToGet).map(\.name) == ["SET", "GET"])
        let wholeLines = NSRange(location: 0, length: ns.range(of: "GET").location)
        #expect(script.commands(in: wholeLines).map(\.name) == ["PING", "SET"])
        #expect(script.commands(in: NSRange(location: ns.range(of: "DEL").location, length: 0)).map(\.name) == ["DEL"])
    }

    @Test("Command ranges cover their text without comments, in UTF-16, across emoji and CRLF lines: catches underlines drawn in the wrong place")
    func ranges() {
        let text = "SET 🐶 \"pug\" // dog\r\nGET 🐶\r\n"
        let script = RedisScript(text)
        let ns = text as NSString
        #expect(ns.substring(with: script.commands[0].range) == "SET 🐶 \"pug\"")
        #expect(ns.substring(with: script.commands[1].range) == "GET 🐶")
        #expect(arguments(script.commands[0]) == ["SET", "🐶", "pug"])
    }

    @Test("Binary-safe escapes become the bytes they stand for: catches \\x escapes sent as text")
    func binaryArguments() {
        let script = RedisScript(#"SET bin "\x00\xff\n""#)
        #expect(script.commands[0].arguments[2] == Data([0x00, 0xFF, 0x0A]))
    }

    @Test("An empty or comment-only script has no commands and nothing to run: catches an empty run sent to the server")
    func emptyScripts() {
        for text in ["", "\n\n", "// only a comment", "[pipeline=1]"] {
            let script = RedisScript(text)
            #expect(script.commands.isEmpty)
            #expect(!script.isRunnable)
        }
    }

    @Test("A command made from arguments keeps them and writes itself as a line: catches a re-run from history losing its arguments")
    func madeCommands() {
        let command = RedisScriptCommand(RedisCommand("SET", "a key", "v"), id: 3, repeatCount: 2)
        #expect(command.text == "SET \"a key\" v")
        #expect(command.repeatCount == 2)
        #expect(command.name == "SET")
    }
}
