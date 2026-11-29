import Foundation

// MARK: Scripts

/// Text from the Workbench editor, a tutorial’s code block or the CLI, read into the commands it holds.
///
/// A line that starts with a character other than a space or tab starts a command; an indented line continues the
/// command above it, joined with a space. `//` starts a comment when it’s at the start of a line or after a space,
/// and isn’t inside quotes (so `http://example.com` stays an argument). Blank lines and whole-line comments are
/// skipped. A command may start with a repeat count (`5 INCR counter` runs `INCR counter` five times). The first line
/// may hold parameters in brackets (`[results=group;pipeline=10]`), as tutorials and pasted scripts write them.
///
/// Each command keeps the lines and the range of text it came from, so an editor can underline a problem, run the
/// command at the cursor, or run only the selected commands.
public struct RedisScript: Hashable, Sendable {
    /// The most times one line may be repeated (`100000 INCR counter`).
    public static let maximumRepeatCount = 100_000

    /// The text the script was read from.
    public var text: String
    /// The parameters line, when the first line has one.
    public var parameters: RedisScriptParameters?
    /// The commands, in order. A command that couldn’t be read has no arguments and a `problem`.
    public var commands: [RedisScriptCommand]
    /// Everything wrong with the script, in order: the parameters line’s warnings and each command’s error.
    public var problems: [RedisScriptProblem]
    /// Where each line starts, as UTF-16 offsets into `text`.
    private var lineStarts: [Int]

    /// Reads a script.
    public init(_ text: String) {
        self = RedisScriptParser(text).parse()
    }

    init(text: String, parameters: RedisScriptParameters?, commands: [RedisScriptCommand], problems: [RedisScriptProblem], lineStarts: [Int]) {
        self.text = text
        self.parameters = parameters
        self.commands = commands
        self.problems = problems
        self.lineStarts = lineStarts
    }

    /// Whether every command could be read and there’s at least one to run (warnings about parameters don’t count).
    public var isRunnable: Bool {
        !commands.isEmpty && !commands.contains { $0.problem != nil }
    }

    /// The problems that stop a command from running (not the parameters line’s warnings).
    public var errors: [RedisScriptProblem] {
        problems.filter { $0.severity == .error }
    }

    /// How many times commands will be sent, counting repeats.
    public var executionCount: Int {
        commands.reduce(0) { $0 + ($1.problem == nil ? $1.repeatCount : 1) }
    }

    // MARK: Lines and selections

    /// The line (from 1) a UTF-16 offset is on.
    public func line(atOffset offset: Int) -> Int {
        var low = 0
        var high = lineStarts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if lineStarts[middle] <= offset { low = middle } else { high = middle - 1 }
        }
        return low + 1
    }

    /// The command to run for a cursor at a UTF-16 offset: the one whose lines hold the cursor, else the nearest one
    /// above it, else the first one below it.
    public func command(atOffset offset: Int) -> RedisScriptCommand? {
        let line = line(atOffset: offset)
        if let containing = commands.first(where: { $0.lines.contains(line) }) { return containing }
        return commands.last { $0.lines.upperBound < line } ?? commands.first { $0.lines.lowerBound > line }
    }

    /// The commands a selection touches: each command with a line inside the selected lines. An empty selection
    /// gives the command at its position.
    public func commands(in selection: NSRange) -> [RedisScriptCommand] {
        guard selection.length > 0 else { return command(atOffset: selection.location).map { [$0] } ?? [] }
        let first = line(atOffset: selection.location)
        // A selection that ends at the start of a line doesn’t take that line.
        let last = line(atOffset: max(selection.location, selection.location + selection.length - 1))
        return commands.filter { $0.lines.lowerBound <= last && $0.lines.upperBound >= first }
    }

    /// The commands as plain lines, each repeat written out and comments left out: what Copy puts on the pasteboard
    /// for a tutorial’s code block.
    public var expandedText: String {
        commands.flatMap { command in
            Array(repeating: command.text, count: command.problem == nil ? command.repeatCount : 1)
        }.joined(separator: "\n")
    }
}

/// One command of a script, as written and as the arguments sent.
public struct RedisScriptCommand: Hashable, Sendable, Identifiable {
    /// The command’s position in the script, from 0.
    public var id: Int
    /// The command as written, its lines joined with spaces, without comments or the repeat count.
    public var text: String
    /// The arguments to send, the name first; empty when the command couldn’t be read.
    public var arguments: [Data]
    /// How many times to send it (1 unless the line starts with a count).
    public var repeatCount: Int
    /// The lines it was written on, from 1.
    public var lines: ClosedRange<Int>
    /// The UTF-16 range of its text in the script, from its first character to the end of its last line’s command
    /// text (comments left out).
    public var range: NSRange
    /// Why it can’t be sent, when it couldn’t be read.
    public var problem: RedisScriptProblem?

    public init(id: Int, text: String, arguments: [Data], repeatCount: Int = 1, lines: ClosedRange<Int>, range: NSRange,
                problem: RedisScriptProblem? = nil) {
        self.id = id
        self.text = text
        self.arguments = arguments
        self.repeatCount = repeatCount
        self.lines = lines
        self.range = range
        self.problem = problem
    }

    /// A command made from arguments rather than read from text (on line 1, with an empty range).
    public init(_ command: RedisCommand, id: Int = 0, repeatCount: Int = 1) {
        self.init(id: id, text: command.description, arguments: command.arguments, repeatCount: repeatCount, lines: 1...1,
                  range: NSRange(location: 0, length: 0))
    }

    /// The command to send.
    public var command: RedisCommand { RedisCommand(arguments: arguments) }

    /// The command’s name in capitals (“SET”), empty when it couldn’t be read.
    public var name: String { command.name }
}

/// The settings a script’s first line may give in brackets: `[results=group;mode=raw;pipeline=10]`, and in tutorials
/// `[run_confirmation=true]` and `[executable=false]`. Settings left out (nil) follow the Workbench’s own.
public struct RedisScriptParameters: Hashable, Sendable {
    /// `results=single|group|silent`.
    public var resultsMode: RedisWorkbenchResultsMode?
    /// `mode=ascii|raw`.
    public var replyMode: RedisReplyText.Mode?
    /// `pipeline=<n>`: commands sent together (0 or 1 sends them one at a time).
    public var batchSize: Int?
    /// `run_confirmation=true`: a tutorial asks before running the block, because it changes data.
    public var runConfirmation: Bool?
    /// `executable=false`: a tutorial’s block can be copied but not run.
    public var executable: Bool?
    /// Settings PuggleDB doesn’t know, kept as written (names in lowercase).
    public var other: [String: String]

    public init(resultsMode: RedisWorkbenchResultsMode? = nil, replyMode: RedisReplyText.Mode? = nil, batchSize: Int? = nil,
                runConfirmation: Bool? = nil, executable: Bool? = nil, other: [String: String] = [:]) {
        self.resultsMode = resultsMode
        self.replyMode = replyMode
        self.batchSize = batchSize
        self.runConfirmation = runConfirmation
        self.executable = executable
        self.other = other
    }

    /// Reads the settings between the brackets (`results=group;pipeline=10`), with a sentence for each one that’s
    /// unknown or has a value PuggleDB can’t use (those are left out).
    public static func parse(_ text: String) -> (parameters: RedisScriptParameters, warnings: [String]) {
        var parameters = RedisScriptParameters()
        var warnings: [String] = []
        for part in text.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let name = pair.first?.lowercased(), !name.isEmpty else { continue }
            guard pair.count == 2 else {
                warnings.append("The parameter “\(name)” has no value; write it as \(name)=value.")
                continue
            }
            let value = pair[1]
            switch name {
            case "results":
                switch value.lowercased() {
                case "single", "default": parameters.resultsMode = .separate
                case "group", "group_mode": parameters.resultsMode = .group
                case "silent": parameters.resultsMode = .silent
                default: warnings.append("“\(value)” isn’t a results setting; use single, group or silent.")
                }
            case "mode":
                switch value.lowercased() {
                case "ascii": parameters.replyMode = .escaped
                case "raw": parameters.replyMode = .raw
                default: warnings.append("“\(value)” isn’t an output mode; use ascii or raw.")
                }
            case "pipeline":
                if let count = Int(value), count >= 0 {
                    parameters.batchSize = count
                } else {
                    warnings.append("The pipeline setting needs a whole number of 0 or more, not “\(value)”.")
                }
            case "run_confirmation", "executable":
                guard let flag = Self.flag(value) else {
                    warnings.append("The \(name) setting needs true or false, not “\(value)”.")
                    continue
                }
                if name == "executable" { parameters.executable = flag } else { parameters.runConfirmation = flag }
            default:
                parameters.other[name] = value
                warnings.append("PuggleDB doesn’t know the parameter “\(name)”, so it’s ignored.")
            }
        }
        return (parameters, warnings)
    }

    private static func flag(_ value: String) -> Bool? {
        switch value.lowercased() {
        case "true", "yes", "1": true
        case "false", "no", "0": false
        default: nil
        }
    }
}

/// Something wrong with a script, where it is and what to do about it.
public struct RedisScriptProblem: Error, Hashable, Sendable, LocalizedError {
    public enum Severity: String, Hashable, Sendable {
        /// The command can’t be sent.
        case error
        /// A setting is ignored; the commands still run.
        case warning
    }

    /// The line (from 1) it’s on.
    public var line: Int
    /// The UTF-16 range in the script to underline.
    public var range: NSRange
    /// What’s wrong, as a sentence.
    public var message: String
    public var severity: Severity

    public init(line: Int, range: NSRange, message: String, severity: Severity = .error) {
        self.line = line
        self.range = range
        self.message = message
        self.severity = severity
    }

    /// “Line 3: A quote isn’t closed. …”
    public var errorDescription: String? { "Line \(line): \(message)" }
}

// MARK: Reading

/// Reads a script’s lines into commands.
struct RedisScriptParser {
    /// One line of the script, without its line break.
    struct Line {
        /// From 1.
        var number: Int
        /// UTF-16 offset of its first character.
        var start: Int
        var text: String
        /// Whether it starts with a space or a tab.
        var isIndented: Bool { text.first == " " || text.first == "\t" }
    }

    /// The part of a line that holds command text (comments and the surrounding spaces taken off).
    struct Piece {
        var line: Line
        var text: String
        /// UTF-16 offset of `text` in the script.
        var start: Int
    }

    let text: String
    let lines: [Line]

    init(_ text: String) {
        self.text = text
        // Split on scalars, not characters: “\r\n” is one character, and must still end a line.
        var lines: [Line] = []
        var start = 0
        var offset = 0
        var current = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if scalar == "\n" {
                if current.last == "\r" { current.removeLast() }
                lines.append(Line(number: lines.count + 1, start: start, text: String(current)))
                current = String.UnicodeScalarView()
                offset += 1
                start = offset
            } else {
                current.append(scalar)
                offset += scalar.utf16.count
            }
        }
        if current.last == "\r" { current.removeLast() }
        lines.append(Line(number: lines.count + 1, start: start, text: String(current)))
        self.lines = lines
    }

    func parse() -> RedisScript {
        var problems: [RedisScriptProblem] = []
        var parameters: RedisScriptParameters?
        var remaining = lines[...]
        var firstCommandLine: Line?

        if let first = lines.first {
            let leading = first.text.prefix { $0 == " " || $0 == "\t" }
            let trimmed = first.text.dropFirst(leading.count)
            if trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") {
                let inside = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
                let (read, warnings) = RedisScriptParameters.parse(inside)
                parameters = read
                let range = NSRange(location: first.start, length: first.text.utf16.count)
                problems += warnings.map { RedisScriptProblem(line: 1, range: range, message: $0, severity: .warning) }
                remaining = lines.dropFirst()
                // Text after the brackets on the same line starts the first command.
                let after = trimmed[trimmed.index(after: close)...]
                let afterTrimmed = after.drop { $0 == " " || $0 == "\t" }
                if !afterTrimmed.isEmpty, !afterTrimmed.hasPrefix("//") {
                    let offset = first.text.utf16.count - String(afterTrimmed).utf16.count
                    firstCommandLine = Line(number: 1, start: first.start + offset, text: String(afterTrimmed))
                }
            }
        }

        // Groups lines into commands: an indented line continues the command above it.
        var groups: [[Line]] = []
        if let firstCommandLine { groups.append([firstCommandLine]) }
        for line in remaining {
            let trimmed = line.text.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("//") { continue }
            if line.isIndented, !groups.isEmpty {
                groups[groups.count - 1].append(line)
            } else {
                groups.append([line])
            }
        }

        var commands: [RedisScriptCommand] = []
        for group in groups {
            let command = Self.command(from: group, id: commands.count)
            if let problem = command.problem { problems.append(problem) }
            commands.append(command)
        }
        return RedisScript(text: text, parameters: parameters, commands: commands, problems: problems, lineStarts: lines.map(\.start))
    }

    /// One command from its lines: comments taken off, lines joined, the repeat count read, and the arguments split.
    static func command(from group: [Line], id: Int) -> RedisScriptCommand {
        let pieces = Self.pieces(of: group)
        let joined = pieces.map(\.text).filter { !$0.isEmpty }.joined(separator: " ")
        let first = pieces.first { !$0.text.isEmpty } ?? pieces[0]
        let last = pieces.last { !$0.text.isEmpty } ?? pieces[pieces.count - 1]
        let range = NSRange(location: first.start, length: max(0, last.start + last.text.utf16.count - first.start))
        let lines = group[0].number...group[group.count - 1].number

        func failed(_ message: String, text: String = joined) -> RedisScriptCommand {
            RedisScriptCommand(id: id, text: text, arguments: [], repeatCount: 1, lines: lines, range: range,
                               problem: RedisScriptProblem(line: lines.lowerBound, range: range, message: message))
        }

        // A first word that’s a number is a repeat count.
        var body = Substring(joined)
        var repeatCount = 1
        let firstWord = body.prefix { $0 != " " && $0 != "\t" }
        if Self.looksNumeric(firstWord) {
            guard let count = Int(firstWord), count >= 1 else {
                return failed("The repeat count “\(firstWord)” must be a whole number of 1 or more.")
            }
            guard count <= RedisScript.maximumRepeatCount else {
                return failed("A command can be repeated at most \(RedisScript.maximumRepeatCount.formatted()) times, not \(count.formatted()).")
            }
            body = body.dropFirst(firstWord.count).drop { $0 == " " || $0 == "\t" }
            guard !body.isEmpty else { return failed("There’s no command after the repeat count \(count).") }
            repeatCount = count
        }

        let text = String(body)
        do {
            let arguments = try RedisCommandLine.split(text)
            guard !arguments.isEmpty else { return failed("There’s no command here.", text: text) }
            return RedisScriptCommand(id: id, text: text, arguments: arguments, repeatCount: repeatCount, lines: lines, range: range)
        } catch {
            return failed(error.errorDescription ?? "The command can’t be read.", text: text)
        }
    }

    /// Each line’s command text: comments taken off (quotes carry over from one line to the next), and the spaces
    /// around it.
    static func pieces(of group: [Line]) -> [Piece] {
        var inDoubleQuotes = false
        var inSingleQuotes = false
        var pieces: [Piece] = []
        for line in group {
            let scalars = Array(line.text.unicodeScalars)
            var end = scalars.count
            var index = 0
            while index < scalars.count {
                let scalar = scalars[index]
                if inDoubleQuotes {
                    if scalar == "\\" { index += 2; continue }
                    if scalar == "\"" { inDoubleQuotes = false }
                } else if inSingleQuotes {
                    if scalar == "\\", index + 1 < scalars.count, scalars[index + 1] == "'" { index += 2; continue }
                    if scalar == "'" { inSingleQuotes = false }
                } else if scalar == "\"" {
                    inDoubleQuotes = true
                } else if scalar == "'" {
                    inSingleQuotes = true
                } else if scalar == "/", index + 1 < scalars.count, scalars[index + 1] == "/",
                          index == 0 || scalars[index - 1] == " " || scalars[index - 1] == "\t" {
                    end = index
                    break
                }
                index += 1
            }
            var kept = String.UnicodeScalarView(scalars[0..<min(end, scalars.count)])
            // Spaces before the text are dropped (and counted, to keep the offset right), and spaces after it.
            var leading = 0
            while let first = kept.first, first == " " || first == "\t" {
                kept.removeFirst()
                leading += 1
            }
            while let last = kept.last, last == " " || last == "\t" { kept.removeLast() }
            pieces.append(Piece(line: line, text: String(kept), start: line.start + leading))
        }
        return pieces
    }

    /// Whether a word reads as a number (`5`, `0`, `-2`, `1.5`), so it’s taken as a repeat count rather than a command.
    static func looksNumeric(_ word: Substring) -> Bool {
        var digits = word
        if digits.first == "-" || digits.first == "+" { digits = digits.dropFirst() }
        guard let first = digits.first, first.isASCII, first.isNumber else { return false }
        var seenPoint = false
        for character in digits {
            if character == "." {
                if seenPoint { return false }
                seenPoint = true
            } else if !(character.isASCII && character.isNumber) {
                return false
            }
        }
        return true
    }
}
