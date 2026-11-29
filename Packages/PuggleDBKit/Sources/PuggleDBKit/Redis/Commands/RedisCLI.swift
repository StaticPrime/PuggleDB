import Foundation

// MARK: The CLI

/// What the CLI needs besides the runner: reading a typed line, the prompt with its database, the echo of a command,
/// the gray hint after the cursor, the names Tab cycles through, and each reply’s output.
///
/// The CLI runs commands with a `RedisWorkbenchRunner` of its own (connection name `puggledb-cli`), one at a time and
/// without a time limit, so blocking commands wait as long as they’re told to; Cancel (⌃C) stops them.
public enum RedisCLI {
    /// The name the CLI’s connection gives itself.
    public static let connectionName = "puggledb-cli"

    /// How the CLI runs commands: one at a time, each with its own result, no time limit.
    public static let options = RedisWorkbenchOptions(batchSize: 1, resultsMode: .separate, replyMode: .escaped, timeout: nil)

    /// A runner for a CLI session.
    public static func runner(session: any RedisSession, database: Int, node: RedisNode? = nil) -> RedisWorkbenchRunner {
        RedisWorkbenchRunner(session: session, database: database, node: node, connectionName: connectionName)
    }

    /// What a typed line asks for.
    public enum Input: Hashable, Sendable {
        /// Nothing to do.
        case empty
        /// `clear`, in lowercase: empty the screen (sent to nobody).
        case clear
        /// Commands to run (one line, perhaps with a repeat count).
        case script(RedisScript)
    }

    /// Reads a typed line: blank does nothing, `clear` clears the screen, anything else is commands.
    public static func interpret(_ line: String) -> Input {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .empty }
        if trimmed == "clear" { return .clear }
        return .script(RedisScript(trimmed))
    }

    /// The prompt: `> `, or `[db2] > ` in a database other than 0.
    public static func prompt(database: Int) -> String {
        database == 0 ? "> " : "[db\(database)] > "
    }

    /// A command as the output echoes it, after the prompt it was typed at.
    public static func echo(_ line: String, database: Int) -> String {
        prompt(database: database) + line.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A result as the CLI prints it: the reply (or what went wrong) and a blank line.
    public static func output(for result: RedisWorkbenchResult, mode: RedisReplyText.Mode = .escaped) -> String {
        result.text(mode: mode) + "\n"
    }

    /// The gray text after the cursor: the arguments still to type for the command on the line, or nil when the line
    /// isn’t a known command. It starts with a space when the line doesn’t end with one.
    public static func hint(for line: String, catalog: RedisCommandCatalog) -> String? {
        let cursor = (line as NSString).length
        guard let help = RedisCompletion.signatureHelp(in: line, cursor: cursor, catalog: catalog), !help.remainingSyntax.isEmpty else {
            return nil
        }
        return (line.last == " " ? "" : " ") + help.remainingSyntax
    }

    /// What Tab cycles through for a line holding only a command name (one or two words): the line as typed, then the
    /// command names that start with it. Empty when there’s nothing to cycle.
    public static func tabCompletions(for line: String, catalog: RedisCommandCatalog) -> [String] {
        let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
        guard !words.isEmpty, words.count <= 2 else { return [] }
        let names = RedisCompletion.commandNames(startingWith: line, catalog: catalog)
        return names.isEmpty ? [] : [line] + names
    }
}

// MARK: CLI history

/// The lines typed in the CLI, kept for each connection (the newest 500), in a folder the app gives, or in memory.
/// Blank lines aren’t kept, nor a line that repeats the one before it.
public final class RedisCLIHistory: Sendable {
    public static let maximumLines = 500

    private let directory: URL?
    private let lines = LockedValue<[RedisProfile.ID: [String]]>([:])

    /// A history saved in `directory` (one JSON file per connection), or kept in memory when it’s nil.
    public init(directory: URL? = nil) {
        self.directory = directory
    }

    /// A connection’s lines, oldest first.
    public func lines(for connection: RedisProfile.ID) -> [String] {
        let directory = directory
        return lines.withLock { lines in Self.load(connection, into: &lines, directory: directory) }
    }

    /// Keeps a typed line.
    public func add(_ line: String, for connection: RedisProfile.ID) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let directory = directory
        lines.withLock { lines in
            var list = Self.load(connection, into: &lines, directory: directory)
            guard list.last != trimmed else { return }
            list.append(trimmed)
            if list.count > Self.maximumLines { list.removeFirst(list.count - Self.maximumLines) }
            lines[connection] = list
            Self.save(list, connection: connection, directory: directory)
        }
    }

    /// Forgets a connection’s lines, and deletes its file.
    public func deleteHistory(of connection: RedisProfile.ID) {
        let directory = directory
        lines.withLock { lines in
            lines[connection] = []
            if let url = Self.url(connection, directory: directory) { try? FileManager.default.removeItem(at: url) }
        }
    }

    private static func url(_ connection: RedisProfile.ID, directory: URL?) -> URL? {
        directory?.appendingPathComponent("cli-" + connection.rawValue.uuidString + ".json")
    }

    private static func load(_ connection: RedisProfile.ID, into lines: inout [RedisProfile.ID: [String]], directory: URL?) -> [String] {
        if let list = lines[connection] { return list }
        var list: [String] = []
        if let url = url(connection, directory: directory), let data = try? Data(contentsOf: url),
           let read = try? JSONDecoder().decode([String].self, from: data) {
            list = read
        }
        lines[connection] = list
        return list
    }

    private static func save(_ list: [String], connection: RedisProfile.ID, directory: URL?) {
        guard let directory, let url = url(connection, directory: directory) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(list).write(to: url, options: .atomic)
    }
}

/// Walking the CLI’s history with ↑ and ↓: ↑ goes to older lines, ↓ back to newer ones and finally to what was being
/// typed before the walk began.
public struct RedisCLIHistoryCursor: Hashable, Sendable {
    public let lines: [String]
    /// The line shown, as an index into `lines`; nil while on the line being typed.
    public private(set) var index: Int?
    /// What was typed before the walk began.
    public private(set) var draft = ""

    public init(lines: [String]) {
        self.lines = lines
    }

    /// The next older line (from the newest), or nil at the oldest.
    public mutating func older(typing current: String) -> String? {
        guard !lines.isEmpty else { return nil }
        if let index {
            guard index > 0 else { return nil }
            self.index = index - 1
        } else {
            draft = current
            index = lines.count - 1
        }
        return index.map { lines[$0] }
    }

    /// The next newer line, or what was being typed after the newest; nil when already there.
    public mutating func newer() -> String? {
        guard let index else { return nil }
        if index + 1 < lines.count {
            self.index = index + 1
            return lines[index + 1]
        }
        self.index = nil
        return draft
    }
}
