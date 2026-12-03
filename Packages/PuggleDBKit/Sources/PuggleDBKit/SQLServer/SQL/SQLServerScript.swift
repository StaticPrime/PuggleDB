import Foundation

// MARK: Scripts

/// A T-SQL script read into what PuggleDB sends: its batches, split at `GO` lines, with the script commands PuggleDB runs
/// already applied.
///
/// **Batches.** A line whose first word is `GO` (in any case, after spaces or tabs only) ends a batch and is never sent.
/// It may have a count, `GO 3`, which runs the batch that many times, and a comment after it; anything else on its line
/// is a mistake (`GO;`, `GO x`), and so is a count of 0. A `GO` inside a string, a quoted name or a comment is just text.
/// Batches that hold only white space and comments are left out.
///
/// **Script commands.** These lines, also first on their line, are PuggleDB’s rather than the server’s:
/// - `:setvar name value` sets a variable (a value with spaces goes in double quotes, `""` for a quote), and
///   `:setvar name` removes one. `$(name)` is replaced by its value wherever the script isn’t a comment, strings included,
///   and in a `GO` count. Names are compared without regard to case; the options’ variables come first, and `:setvar`
///   overrides them.
/// - `:on error exit` makes the batches after it stop the script when they fail (`stopsOnError`); `:on error ignore`
///   lets the script go on, as it does to begin with.
/// - `:r file` puts a file’s text in place of the line, through the options’ `readFile`; it may hold `GO` lines and
///   commands of its own. A file that includes itself, however indirectly, is refused.
/// - `:exit(query)` runs the batch so far with the query and stops; `:exit`, `:exit()` and `:quit` stop without running
///   it; `:reset` throws away the batch so far.
/// - `:connect` and `!!` (a shell command) are refused: PuggleDB never runs them. Other commands (`:out`, `:error`,
///   `:listvar`…) are noted and skipped.
///
/// A command’s line is sent as an empty line, so the server’s line numbers still match the script’s.
///
/// **Values that aren’t defined.** A `$(name)` without a value is a mistake, except inside a string or a quoted name of a
/// script that uses no script command and was given no variables: there it’s most likely just text, and stays as written.
public struct SQLServerScript: Hashable, Sendable {
    /// The batches to send, in order.
    public var batches: [SQLServerBatch]
    /// What PuggleDB says about the script’s commands, in order: commands it skips, `:listvar`’s list, where the script
    /// stops.
    public var notes: [SQLServerScriptNote]
    /// The script variables when the script ends: the options’ and those `:setvar` set, by name.
    public var variables: [String: String]
    /// The script uses script commands (it has one, or was given variables): a `$(name)` without a value is a mistake,
    /// even in a string. Pass it on in the options when reading the rest of a script in pieces.
    public var usesScriptCommands: Bool

    /// Reads `script`, or only the part of it in `range` (a selection, or the statement ⌘↩ runs): ranges and lines
    /// stay the script’s, and the `:setvar` and `:on error` lines before `range` count, so a selection can use variables
    /// set above it. Throws for a `GO` line or a command PuggleDB can’t run, a variable without a value, or a file `:r`
    /// can’t include.
    public init(_ script: String, range: NSRange? = nil, options: SQLServerScriptOptions = SQLServerScriptOptions()) throws(SQLServerScriptError) {
        var reader = TSQLScriptReader(script: script, options: options)
        self = try reader.read(range: range)
    }

    /// Makes a script from what was read.
    init(batches: [SQLServerBatch], notes: [SQLServerScriptNote], variables: [String: String], usesScriptCommands: Bool) {
        self.batches = batches
        self.notes = notes
        self.variables = variables
        self.usesScriptCommands = usesScriptCommands
    }

    /// The batch whose part of the script holds `location` (from the line after the `GO` before it through its own `GO`
    /// line), for Run Batch; nil when the script has none there (only white space or comments).
    public func batch(at location: Int) -> SQLServerBatch? {
        batches.first { NSLocationInRange(location, $0.region) || NSMaxRange($0.region) == location }
    }
}

/// What reading a script needs from outside it.
public struct SQLServerScriptOptions: Sendable {
    /// Script variables the script starts with, by name (a variables inspector’s); `:setvar` overrides them.
    public var variables: [String: String]
    /// Read the script as one that uses script commands even when it holds none: a `$(name)` without a value is a
    /// mistake, even in a string. For the rest of a script read in pieces, after a piece that used them.
    public var usesScriptCommands: Bool
    /// Reads a file `:r` names, as written (variables already replaced), and returns its text; nil when files can’t be
    /// included here, which makes `:r` a mistake. The app resolves the path (next to the script, with access the person
    /// granted) and throws a sentence when it can’t read it.
    public var readFile: (@Sendable (String) throws -> String)?

    /// Options with these variables and file reader.
    public init(variables: [String: String] = [:], usesScriptCommands: Bool = false, readFile: (@Sendable (String) throws -> String)? = nil) {
        self.variables = variables
        self.usesScriptCommands = usesScriptCommands
        self.readFile = readFile
    }
}

/// One batch of a script, ready to send.
public struct SQLServerBatch: Hashable, Sendable {
    /// The text to send: the script’s lines with `$(name)` replaced, command lines empty and included files in place,
    /// without the leading blank lines and trailing white space.
    public var text: String
    /// UTF-16 range of the batch’s text in the script, from the start of its first line to its last character (for a
    /// batch from an included file, the `:r` line).
    public var range: NSRange
    /// The script’s text the batch takes in: from the line after the `GO` before it through its own `GO` line.
    public var region: NSRange
    /// The script’s line its text starts on, from 1.
    public var startLine: Int
    /// How many times it runs (`GO 3`); 1 normally.
    public var repeatCount: Int
    /// A failure in it stops the script (`:on error exit`); otherwise the batches after it still run.
    public var stopsOnError: Bool
    /// Where each line of `text` comes from, as the server counts lines (a new line after each line feed), from its
    /// first.
    public var lines: [SQLServerLineOrigin]
    /// The script variables where its text starts in the script. To read a long script in pieces, start the piece that
    /// begins at this batch’s `range` with them (and with `usesScriptCommands` when the script used script commands).
    public var variables: [String: String]

    /// Makes a batch.
    public init(text: String, range: NSRange, region: NSRange, startLine: Int, repeatCount: Int = 1, stopsOnError: Bool = false,
                lines: [SQLServerLineOrigin], variables: [String: String] = [:]) {
        self.text = text
        self.range = range
        self.region = region
        self.startLine = startLine
        self.repeatCount = repeatCount
        self.stopsOnError = stopsOnError
        self.lines = lines
        self.variables = variables
    }

    /// Where a line the server names comes from (its `line`, counting from 1 in the batch); nil for a line the batch
    /// doesn’t have. A line from an included file names the file and its line there, and the `:r` line in the script.
    public func origin(ofLine line: Int) -> SQLServerLineOrigin? {
        lines.indices.contains(line - 1) ? lines[line - 1] : nil
    }

    /// The script’s line for a line the server names (its `line`, counting from 1 in the batch): the line itself, or the
    /// `:r` line for text from an included file; nil for a line the batch doesn’t have.
    public func scriptLine(ofLine line: Int) -> Int? {
        origin(ofLine: line)?.scriptLine
    }

    /// The batch as the shared relational code takes it.
    public var relational: RelationalBatch {
        RelationalBatch(text: text, range: range, startLine: startLine, repeatCount: repeatCount)
    }
}

/// Where a line of a batch comes from.
public struct SQLServerLineOrigin: Hashable, Sendable {
    /// The file `:r` included it from, as `:r` named it; nil for the script itself.
    public var file: String?
    /// Its line in the file, or in the script, from 1.
    public var line: Int
    /// Its line in the script: `line` itself, or the line of the `:r` that included the file.
    public var scriptLine: Int

    /// Makes an origin.
    public init(file: String? = nil, line: Int, scriptLine: Int) {
        self.file = file
        self.line = line
        self.scriptLine = scriptLine
    }
}

/// Something PuggleDB says about a script’s commands, shown in the run’s messages where it happens.
public struct SQLServerScriptNote: Hashable, Sendable {
    /// What happened: “:out on line 4 is skipped: PuggleDB shows output in the Messages pane.”
    public var message: String
    /// The script’s line of the command (for a command in an included file, the `:r` line).
    public var line: Int
    /// The included file the command is in; nil for the script itself.
    public var file: String?
    /// The batch it comes before: an index into `batches`, or their count when it comes after them all.
    public var beforeBatch: Int

    /// Makes a note.
    public init(message: String, line: Int, file: String? = nil, beforeBatch: Int) {
        self.message = message
        self.line = line
        self.file = file
        self.beforeBatch = beforeBatch
    }
}

/// Why a script can’t be run as it is, and where: a `GO` line that’s wrong, a command PuggleDB doesn’t run, a variable
/// without a value, a file `:r` can’t include.
public struct SQLServerScriptError: Error, LocalizedError, Hashable, Sendable {
    /// What’s wrong and what to do: “GO can’t be followed by a semicolon: remove it.”
    public var message: String
    /// UTF-16 range in the script of what’s wrong (for something in an included file, its `:r` line).
    public var range: NSRange
    /// The script’s line, from 1.
    public var line: Int
    /// The included file it’s in, and its line there; nil for the script itself.
    public var file: String?
    public var fileLine: Int?

    /// Makes an error.
    public init(message: String, range: NSRange, line: Int, file: String? = nil, fileLine: Int? = nil) {
        self.message = message
        self.range = range
        self.line = line
        self.file = file
        self.fileLine = fileLine
    }

    /// “Line 4: …”, or “orders.sql, line 2 (included on line 4): …”.
    public var errorDescription: String? {
        if let file, let fileLine { return "\(file), line \(fileLine) (included on line \(line)): \(message)" }
        return "Line \(line): \(message)"
    }
}

// MARK: Lines

/// Where a text’s lines start, for turning offsets into lines: a line ends at a carriage return, a line feed, or both.
struct TSQLLineTable: Sendable {
    /// The UTF-16 offset each line starts at.
    private(set) var starts: [Int] = [0]

    /// The line starts of `units`.
    init(_ units: some Collection<UInt16>) {
        var offset = 0
        var previous: UInt16 = 0
        for unit in units {
            offset += 1
            if unit == 0x0A {
                if previous == 0x0D { starts[starts.count - 1] = offset } else { starts.append(offset) }
            } else if unit == 0x0D {
                starts.append(offset)
            }
            previous = unit
        }
    }

    /// The line of an offset, from 1.
    func line(of offset: Int) -> Int {
        var low = 0
        var high = starts.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle] <= offset { low = middle } else { high = middle - 1 }
        }
        return low + 1
    }

    /// Where the line holding `offset` starts.
    func lineStart(of offset: Int) -> Int {
        starts[line(of: offset) - 1]
    }
}

// MARK: Reading

/// Reads a script into batches: the work behind `SQLServerScript`.
struct TSQLScriptReader {
    /// A text being read: the script, or a file `:r` included.
    private struct Source {
        let units: [UInt16]
        let lines: TSQLLineTable
        /// The included file’s name; nil for the script.
        let file: String?
        /// For an included file, the range and line of the `:r` that included it (the outermost one, in the script).
        let includedAt: (range: NSRange, line: Int)?

        /// Where an offset in this text is, in the script’s terms.
        func origin(of offset: Int) -> SQLServerLineOrigin {
            let line = lines.line(of: offset)
            return SQLServerLineOrigin(file: file, line: line, scriptLine: includedAt?.line ?? line)
        }
    }

    /// The batch being put together.
    private struct Pending {
        var units: [UInt16] = []
        var lines: [SQLServerLineOrigin] = []
        /// The next unit appended starts a line.
        var startsLine = true
        /// The script’s range of what it holds that isn’t white space (an included file counts as its `:r` line).
        var firstScript: Int?
        var lastScriptEnd: Int?
        /// Where its part of the script starts.
        var regionStart: Int
        /// The variables when its first character was added.
        var variables: [String: String]?

        init(regionStart: Int) {
            self.regionStart = regionStart
        }
    }

    private let script: [UInt16]
    private let scriptLines: TSQLLineTable
    private let options: SQLServerScriptOptions
    private var batches: [SQLServerBatch] = []
    private var notes: [SQLServerScriptNote] = []
    /// Variables by their name in lower case: the name as last written, and the value.
    private var variables: [String: (name: String, value: String)] = [:]
    private var stopsOnError = false
    private var stopped = false
    /// Undefined variables in strings are mistakes too.
    private var isStrict = false
    private var pending = Pending(regionStart: 0)
    private var includes: [String] = []

    /// A reader for `script`.
    init(script: String, options: SQLServerScriptOptions) {
        self.script = Array(script.utf16)
        scriptLines = TSQLLineTable(self.script)
        self.options = options
        for (name, value) in options.variables { variables[name.lowercased()] = (name, value) }
    }

    /// Reads the script, or the part of it in `range`.
    mutating func read(range: NSRange?) throws(SQLServerScriptError) -> SQLServerScript {
        let range = range ?? NSRange(location: 0, length: script.count)
        let lower = min(max(range.location, 0), script.count)
        let upper = min(max(NSMaxRange(range), lower), script.count)
        isStrict = !options.variables.isEmpty || options.usesScriptCommands
        // The commands before a selection count: its variables, and whether failures stop the script.
        if lower > 0 { try applySettings(before: lower) }
        let lineStart = scriptLines.lineStart(of: lower)
        let startsLine = script[lineStart..<lower].allSatisfy(TSQLLexer.isSpace)
        let source = Source(units: script, lines: scriptLines, file: nil, includedAt: nil)
        let tokens = TSQLSource(units: Array(script[lower..<upper]), clientCommands: true, startsAtLineStart: startsLine).tokens
            .map { token -> TSQLToken in
                var shifted = token
                shifted.range.location += lower
                if case .go(let count)? = token.directive {
                    shifted.directive = .go(count: count.map { NSRange(location: $0.location + lower, length: $0.length) })
                } else if case .command(let name, let arguments)? = token.directive {
                    shifted.directive = .command(name: name, arguments: NSRange(location: arguments.location + lower, length: arguments.length))
                }
                return shifted
            }
        if tokens.contains(where: { $0.directive.map(Self.isCommand) == true }) { isStrict = true }
        pending = Pending(regionStart: lower)
        try read(source, tokens: tokens, from: lower, to: upper)
        if !stopped { finish(repeatCount: 1, regionEnd: upper) }
        return SQLServerScript(batches: batches, notes: notes, variables: namedVariables, usesScriptCommands: isStrict)
    }

    /// The variables by the names they were last written with.
    private var namedVariables: [String: String] {
        var named: [String: String] = [:]
        for entry in variables.values { named[entry.name] = entry.value }
        return named
    }

    private static func isCommand(_ directive: TSQLToken.Directive) -> Bool {
        if case .command = directive { return true }
        return false
    }

    /// Applies the `:setvar` and `:on error` lines of the script before `offset`.
    private mutating func applySettings(before offset: Int) throws(SQLServerScriptError) {
        let source = TSQLSource(units: Array(script[0..<offset]))
        for token in source.tokens {
            guard case .command(let name, let arguments)? = token.directive else { continue }
            if name == "setvar" {
                try setVariable(arguments: arguments, in: script, at: token.range, line: scriptLines.line(of: token.range.location), file: nil)
                isStrict = true
            } else if name == "on" {
                applyOnError(String(decoding: script[arguments.location..<NSMaxRange(arguments)], as: UTF16.self))
            }
        }
    }

    // MARK: Tokens

    /// Reads a text’s tokens from `start` to `end`, adding to the pending batch and finishing batches at `GO` lines.
    private mutating func read(_ source: Source, tokens: [TSQLToken], from start: Int, to end: Int) throws(SQLServerScriptError) {
        var cursor = start
        var index = 0
        while index < tokens.count, !stopped {
            let token = tokens[index]
            index += 1
            switch token.kind {
            case .directive:
                let lineStart = source.lines.lineStart(of: token.range.location)
                append(source, from: cursor, to: max(cursor, lineStart))
                let lineEnd = try endOfDirectiveLine(token, tokens: tokens, after: &index, in: source)
                switch token.directive {
                case .go(let count)?:
                    let repeatCount = try goCount(count, of: token, in: source)
                    finish(repeatCount: repeatCount, regionEnd: source.includedAt.map { NSMaxRange($0.range) } ?? lineEnd)
                    cursor = lineEnd
                case .command(let name, let arguments)?:
                    // The command’s line goes as an empty one, so line numbers stay the script’s; an included file takes
                    // the place of its `:r` line.
                    if try command(name, arguments: arguments, token: token, in: source), !stopped {
                        appendLineBreak(source, at: lineEnd)
                    }
                    cursor = lineEnd
                case .shell?:
                    throw error("“!!” runs a shell command, which PuggleDB never does: run the command in Terminal instead.", at: token.range, in: source)
                case nil:
                    cursor = lineEnd
                }
                // Skip the line break that ends the directive’s line: it was accounted for.
                cursor = skipLineBreak(in: source, at: cursor)
            case .scriptVariable:
                append(source, from: cursor, to: token.range.location)
                let name = String(decoding: source.units[(token.range.location + 2)..<(token.end - 1)], as: UTF16.self)
                guard let value = variables[name.lowercased()]?.value else {
                    throw error("The script variable \(name) has no value: set it with :setvar \(name) followed by its value.", at: token.range, in: source)
                }
                appendValue(value, source, at: token.range.location)
                cursor = token.end
            case .unknown where source.units[token.range.location] == 0x24 && token.end < source.units.count && source.units[token.end] == 0x28:
                throw error("“$(” starts a script variable, whose name starts with a letter and ends at “)”: $(DatabaseName).",
                            at: NSRange(location: token.range.location, length: 2), in: source)
            case .string, .nationalString, .quoted, .bracketed:
                guard containsVariable(source.units, token.range) else { continue }
                append(source, from: cursor, to: token.range.location)
                try appendSubstituting(token, in: source)
                cursor = token.end
            default:
                continue
            }
        }
        if !stopped { append(source, from: cursor, to: end) }
    }

    /// Where a directive’s line ends (after its line break), checking that only comments follow a `GO` on it; moves
    /// `index` past the comments.
    private func endOfDirectiveLine(_ token: TSQLToken, tokens: [TSQLToken], after index: inout Int, in source: Source) throws(SQLServerScriptError) -> Int {
        var lineEnd = lineBreak(in: source, from: token.end)
        while index < tokens.count, tokens[index].range.location < lineEnd {
            let next = tokens[index]
            guard next.kind == .comment else {
                if token.isGo {
                    if source.units[next.range.location] == 0x3B {
                        throw error("GO can’t be followed by a semicolon: remove it, and GO ends the batch.", at: next.range, in: source)
                    }
                    throw error("GO can only be followed by how many times to run the batch (GO 3) and a comment: put the rest on a line of its own.",
                                at: next.range, in: source)
                }
                return lineEnd
            }
            if next.end > lineEnd { lineEnd = lineBreak(in: source, from: next.end) }
            index += 1
        }
        return lineEnd
    }

    /// The offset of the line break at or after `offset`, or the text’s end.
    private func lineBreak(in source: Source, from offset: Int) -> Int {
        var position = offset
        while position < source.units.count, source.units[position] != 0x0A, source.units[position] != 0x0D { position += 1 }
        return position
    }

    /// Past the line break at `offset`, if there is one.
    private func skipLineBreak(in source: Source, at offset: Int) -> Int {
        var position = offset
        if position < source.units.count, source.units[position] == 0x0D { position += 1 }
        if position < source.units.count, source.units[position] == 0x0A { position += 1 }
        return position
    }

    /// How many times a `GO` runs its batch.
    private func goCount(_ count: NSRange?, of token: TSQLToken, in source: Source) throws(SQLServerScriptError) -> Int {
        guard let count else { return 1 }
        var text = String(decoding: source.units[count.location..<NSMaxRange(count)], as: UTF16.self)
        if text.unicodeScalars.first == "$" {
            let name = String(text.unicodeScalars.dropFirst(2).dropLast())
            guard let value = variables[name.lowercased()]?.value else {
                throw error("The script variable \(name) has no value: set it with :setvar \(name) followed by its value.", at: count, in: source)
            }
            text = value.trimmingCharacters(in: .whitespaces)
        }
        guard !text.isEmpty, text.utf16.allSatisfy(TSQLLexer.isDigit) else {
            throw error("GO’s count must be a whole number, like GO 3: “\(text)” isn’t one.", at: count, in: source)
        }
        guard let value = Int32(text) else {
            throw error("GO’s count is too large: the most is 2,147,483,647.", at: count, in: source)
        }
        guard value > 0 else {
            throw error("GO 0 would run the batch no times: write a count of 1 or more, or remove the batch.", at: count, in: source)
        }
        return Int(value)
    }

    // MARK: Commands

    /// Runs a script command; false when its line is replaced by something (an included file) rather than left empty.
    private mutating func command(_ name: String, arguments: NSRange, token: TSQLToken, in source: Source) throws(SQLServerScriptError) -> Bool {
        let text = String(decoding: source.units[arguments.location..<NSMaxRange(arguments)], as: UTF16.self)
        let line = source.includedAt?.line ?? source.lines.line(of: token.range.location)
        switch name {
        case "setvar":
            try setVariable(arguments: arguments, in: source.units, at: token.range, line: line, file: source.file, source: source)
        case "on":
            guard applyOnError(text) else {
                throw error(":on error takes exit or ignore: “:on error exit” stops the script at the first failure.", at: token.range, in: source)
            }
        case "r":
            try include(text, token: token, in: source)
            return false
        case "exit":
            let query = text.trimmingCharacters(in: .whitespaces).unicodeScalars
            if query.first == "(", query.last == ")", query.count > 2 {
                let inside = String(query.dropFirst().dropLast())
                if !pending.units.isEmpty, !pending.startsLine { appendValue("\n", source, at: token.range.location) }
                appendValue(inside, source, at: token.range.location + 1)
                note("The script stops after the batch that :exit runs on line \(line).", line: line, file: source.file)
                finish(repeatCount: 1, regionEnd: lineBreak(in: source, from: token.end))
            } else {
                stop(at: line, command: ":exit", file: source.file)
            }
            stopped = true
        case "quit":
            stop(at: line, command: ":quit", file: source.file)
            stopped = true
        case "reset":
            if pending.units.contains(where: { !TSQLLexer.isSpace($0) && $0 != 0x0A && $0 != 0x0D }) {
                note("The text before :reset on line \(line), back to the GO before it, isn’t run.", line: line, file: source.file)
            }
            pending = Pending(regionStart: pending.regionStart)
        case "connect":
            throw error(":connect isn’t run by PuggleDB: open a console on the other connection, and run that part there.", at: token.range, in: source)
        case "listvar":
            let list = variables.values.sorted { $0.name.lowercased() < $1.name.lowercased() }.map { "\($0.name) = \"\($0.value)\"" }
            note(list.isEmpty ? "No script variables are set (:listvar on line \(line))." : "Script variables (:listvar on line \(line)): "
                 + list.joined(separator: ", ") + ".", line: line, file: source.file)
        case "out", "error":
            note(":\(name) on line \(line) is skipped: PuggleDB shows the output and errors in the run’s messages.", line: line, file: source.file)
        case "ed", "help", "list", "perftrace", "serverlist", "xml":
            note(":\(name) on line \(line) is skipped: it’s a command-line tool’s, and does nothing here.", line: line, file: source.file)
        default:
            note(":\(name) on line \(line) is skipped: it isn’t a script command PuggleDB knows.", line: line, file: source.file)
        }
        return true
    }

    /// `:setvar name value`, `:setvar name "value"` or `:setvar name` (which removes it).
    private mutating func setVariable(arguments: NSRange, in units: [UInt16], at range: NSRange, line: Int, file: String?,
                                      source: Source? = nil) throws(SQLServerScriptError) {
        let text = Array(units[arguments.location..<NSMaxRange(arguments)])
        func fail(_ message: String) -> SQLServerScriptError {
            if let source { return error(message, at: range, in: source) }
            return SQLServerScriptError(message: message, range: range, line: line, file: file)
        }
        var position = 0
        while position < text.count, TSQLLexer.isScriptVariableNameCharacter(text[position]) { position += 1 }
        guard position > 0, TSQLLexer.isScriptVariableNameStart(text[0]) else {
            throw fail(":setvar needs a variable’s name, starting with a letter: “:setvar DatabaseName shop”.")
        }
        let name = String(decoding: text[0..<position], as: UTF16.self)
        while position < text.count, TSQLLexer.isSpace(text[position]) { position += 1 }
        guard position < text.count else {
            variables[name.lowercased()] = nil
            return
        }
        var value: String
        if text[position] == 0x22 {
            var characters: [UInt16] = []
            var index = position + 1
            var closed = false
            while index < text.count {
                if text[index] == 0x22 {
                    if index + 1 < text.count, text[index + 1] == 0x22 {
                        characters.append(0x22)
                        index += 2
                        continue
                    }
                    closed = true
                    index += 1
                    break
                }
                characters.append(text[index])
                index += 1
            }
            guard closed else { throw fail("The value of \(name) needs a \" at its end.") }
            guard text[index...].allSatisfy(TSQLLexer.isSpace) else {
                throw fail(":setvar takes one value after the name: put a value with spaces in double quotes.")
            }
            value = String(decoding: characters, as: UTF16.self)
        } else {
            let rest = text[position...]
            guard !rest.contains(where: TSQLLexer.isSpace) else {
                throw fail(":setvar takes one value after the name: put a value with spaces in double quotes.")
            }
            value = String(decoding: rest, as: UTF16.self)
        }
        variables[name.lowercased()] = (name, value)
    }

    /// `:on error exit` or `:on error ignore`; false for anything else.
    @discardableResult
    private mutating func applyOnError(_ arguments: String) -> Bool {
        let words = arguments.lowercased().split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard words.count == 2, words[0] == "error" else { return false }
        switch words[1] {
        case "exit": stopsOnError = true
        case "ignore": stopsOnError = false
        default: return false
        }
        return true
    }

    /// `:r file`: the file’s text, read in place of the line.
    private mutating func include(_ argument: String, token: TSQLToken, in source: Source) throws(SQLServerScriptError) {
        var path = argument.trimmingCharacters(in: .whitespaces)
        let written = path.unicodeScalars
        if written.count >= 2, written.first == "\"", written.last == "\"" { path = String(written.dropFirst().dropLast()) }
        path = try substitutingVariables(in: path, at: token.range, in: source)
        guard !path.isEmpty else { throw error(":r needs a file’s name: “:r create-tables.sql”.", at: token.range, in: source) }
        guard let readFile = options.readFile else {
            throw error(":r can’t include “\(path)” here: files can be included only in scripts run from a console that can read them.", at: token.range, in: source)
        }
        guard !includes.contains(where: { $0.caseInsensitiveCompare(path) == .orderedSame }) else {
            throw error("“\(path)” includes itself, through :r: it would never end.", at: token.range, in: source)
        }
        let text: String
        do {
            text = try readFile(path)
        } catch let thrown {
            let reason = (thrown as? LocalizedError)?.errorDescription ?? thrown.localizedDescription
            throw error(":r couldn’t read “\(path)”: \(reason)", at: token.range, in: source)
        }
        let units = Array(text.utf16)
        let included = Source(units: units, lines: TSQLLineTable(units), file: path,
                              includedAt: source.includedAt ?? (token.range, source.lines.line(of: token.range.location)))
        includes.append(path)
        // The file starts on a line of its own, and the line after it does too.
        if !pending.startsLine { appendValue("\n", source, at: token.range.location) }
        try read(included, tokens: TSQLSource(units: units).tokens, from: 0, to: units.count)
        includes.removeLast()
        if !stopped, !pending.startsLine { appendValue("\n", included, at: units.count) }
    }

    /// The text with each `$(name)` replaced by its value (for a `:r` path).
    private func substitutingVariables(in text: String, at range: NSRange, in source: Source) throws(SQLServerScriptError) -> String {
        var output = ""
        var rest = text.unicodeScalars[...]
        while let dollar = rest.indices.first(where: { rest[$0...].starts(with: "$(".unicodeScalars) }) {
            output += String(rest[..<dollar])
            guard let close = rest[dollar...].firstIndex(of: ")") else { return output + String(rest[dollar...]) }
            let name = String(rest[dollar..<close].dropFirst(2))
            guard let value = variables[name.lowercased()]?.value else {
                throw error("The script variable \(name) has no value: set it with :setvar \(name) followed by its value.", at: range, in: source)
            }
            output += value
            rest = rest[rest.index(after: close)...]
        }
        return output + String(rest)
    }

    // MARK: Text

    /// Whether a token’s text holds a well-formed `$(name)`.
    private func containsVariable(_ units: [UInt16], _ range: NSRange) -> Bool {
        var index = range.location
        while index + 3 < NSMaxRange(range) {
            if units[index] == 0x24, units[index + 1] == 0x28, variableEnd(units, at: index, limit: NSMaxRange(range)) != nil { return true }
            index += 1
        }
        return false
    }

    /// Where a `$(name)` at `index` ends, within `limit`.
    private func variableEnd(_ units: [UInt16], at index: Int, limit: Int) -> Int? {
        var end = index + 2
        guard end < limit, TSQLLexer.isScriptVariableNameStart(units[end]) else { return nil }
        end += 1
        while end < limit, TSQLLexer.isScriptVariableNameCharacter(units[end]) { end += 1 }
        guard end < limit, units[end] == 0x29 else { return nil }
        return end + 1
    }

    /// A string or quoted name with the variables in it replaced; one without a value stays as written in a script that
    /// isn’t strict.
    private mutating func appendSubstituting(_ token: TSQLToken, in source: Source) throws(SQLServerScriptError) {
        var cursor = token.range.location
        var index = cursor
        let limit = token.end
        while index < limit {
            if source.units[index] == 0x24, index + 1 < limit, source.units[index + 1] == 0x28, let end = variableEnd(source.units, at: index, limit: limit) {
                let name = String(decoding: source.units[(index + 2)..<(end - 1)], as: UTF16.self)
                if let value = variables[name.lowercased()]?.value {
                    append(source, from: cursor, to: index)
                    appendValue(value, source, at: index)
                    cursor = end
                } else if isStrict {
                    throw error("The script variable \(name) has no value: set it with :setvar \(name) followed by its value.",
                                at: NSRange(location: index, length: end - index), in: source)
                }
                index = end
            } else {
                index += 1
            }
        }
        append(source, from: cursor, to: limit)
    }

    /// Adds a stretch of a source’s text to the pending batch.
    private mutating func append(_ source: Source, from start: Int, to end: Int) {
        guard start < end else { return }
        for offset in start..<end {
            let unit = source.units[offset]
            add(unit, origin: pending.startsLine ? source.origin(of: offset) : nil)
            if !TSQLLexer.isSpace(unit), unit != 0x0A, unit != 0x0D { noteScript(source, offset) }
        }
    }

    /// Adds text that isn’t in the source as written (a variable’s value), placed at `offset`.
    private mutating func appendValue(_ value: String, _ source: Source, at offset: Int) {
        let origin = source.origin(of: min(offset, max(source.units.count - 1, 0)))
        for unit in value.utf16 {
            add(unit, origin: pending.startsLine ? origin : nil)
            if !TSQLLexer.isSpace(unit), unit != 0x0A, unit != 0x0D { noteScript(source, offset) }
        }
    }

    /// Adds the line break that stands for a command’s line, which ends at `offset`.
    private mutating func appendLineBreak(_ source: Source, at offset: Int) {
        if pending.startsLine { pending.lines.append(source.origin(of: max(0, min(offset, source.units.count) - 1))) }
        pending.units.append(0x0A)
        pending.startsLine = true
    }

    private mutating func add(_ unit: UInt16, origin: SQLServerLineOrigin?) {
        if let origin { pending.lines.append(origin) }
        pending.units.append(unit)
        pending.startsLine = unit == 0x0A
    }

    /// Notes that the pending batch holds something at `offset` of `source`, for its range in the script.
    private mutating func noteScript(_ source: Source, _ offset: Int) {
        let range = source.includedAt?.range ?? NSRange(location: offset, length: 1)
        if pending.firstScript == nil {
            pending.firstScript = range.location
            pending.variables = namedVariables
        }
        pending.lastScriptEnd = max(pending.lastScriptEnd ?? 0, NSMaxRange(range))
    }

    /// Ends the pending batch, keeping it unless it holds only white space and comments.
    private mutating func finish(repeatCount: Int, regionEnd: Int) {
        defer { pending = Pending(regionStart: regionEnd) }
        var units = pending.units
        var lines = pending.lines
        // Leading blank lines go; the first line with something on it starts the batch.
        guard let first = units.firstIndex(where: { !TSQLLexer.isSpace($0) && $0 != 0x0A && $0 != 0x0D }) else { return }
        var cut = first
        while cut > 0, units[cut - 1] != 0x0A { cut -= 1 }
        let droppedLines = units[0..<cut].reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
        units.removeFirst(cut)
        lines.removeFirst(min(droppedLines, lines.count))
        // Trailing white space goes too.
        while let last = units.last, TSQLLexer.isSpace(last) || last == 0x0A || last == 0x0D { units.removeLast() }
        let lineCount = units.reduce(1) { $0 + ($1 == 0x0A ? 1 : 0) }
        if lines.count > lineCount { lines.removeLast(lines.count - lineCount) }
        guard TSQLSource(units: units, clientCommands: false).tokens.contains(where: { $0.kind != .comment }) else { return }
        let start = pending.firstScript.map { max(scriptLines.lineStart(of: $0), pending.regionStart) } ?? pending.regionStart
        let end = pending.lastScriptEnd ?? start
        let startLine = lines.first?.scriptLine ?? scriptLines.line(of: start)
        batches.append(SQLServerBatch(text: String(decoding: units, as: UTF16.self), range: NSRange(location: start, length: max(0, end - start)),
                                      region: NSRange(location: pending.regionStart, length: max(0, regionEnd - pending.regionStart)),
                                      startLine: startLine, repeatCount: repeatCount, stopsOnError: stopsOnError, lines: lines,
                                      variables: pending.variables ?? namedVariables))
    }

    /// Notes where the script stops, and that the batch so far isn’t run.
    private mutating func stop(at line: Int, command: String, file: String?) {
        let hasText = pending.units.contains { !TSQLLexer.isSpace($0) && $0 != 0x0A && $0 != 0x0D }
        note("The script stops at \(command) on line \(line)" + (hasText ? ", so the text before it, back to the GO before it, isn’t run." : "."),
             line: line, file: file)
    }

    private mutating func note(_ message: String, line: Int, file: String?) {
        notes.append(SQLServerScriptNote(message: message, line: line, file: file, beforeBatch: batches.count))
    }

    /// An error at a range of a source: in the script, or at the `:r` line that included the file.
    private func error(_ message: String, at range: NSRange, in source: Source) -> SQLServerScriptError {
        if let includedAt = source.includedAt {
            return SQLServerScriptError(message: message, range: includedAt.range, line: includedAt.line, file: source.file,
                                        fileLine: source.lines.line(of: range.location))
        }
        return SQLServerScriptError(message: message, range: range, line: source.lines.line(of: range.location))
    }
}
