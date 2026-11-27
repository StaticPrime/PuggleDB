import Foundation

/// One top-level statement of a script: JavaScript up to its `;` or the end of its line, or a shell command line such
/// as `use shop`.
public struct ShellStatement: Hashable, Sendable {
    /// UTF-16 range in the script the statement came from.
    public var range: NSRange
    public var text: String
    /// 1-based line of the statement's first character in that script.
    public var line: Int

    public init(range: NSRange, text: String, line: Int) {
        self.range = range
        self.text = text
        self.line = line
    }
}

/// What a run reports, in order, as each statement runs.
public enum ShellEvent: Sendable {
    case started(ShellStatement)
    /// Text a statement printed: one event per `print()`, `printjson()` or `console.log()` call, and each message a
    /// shell command prints ("switched to db shop", the table `show dbs` prints). It doesn't end with a newline.
    case output(String)
    case result(ShellResult, ShellStatement)
    /// `use`, or `db = db.getSiblingDB(…)`, changed the shell's current database.
    case databaseChanged(String)
    /// The error and the statement that failed; nil when the run stopped between statements or never started (an
    /// interrupt, a closed shell). A syntax error fails the run before any statement starts.
    case failed(ShellError, ShellStatement?)
    /// Always the last event.
    case finished(elapsed: Duration, interrupted: Bool)
}

/// A statement's value, when it has one worth showing: none for `undefined`, declarations, and commands that print.
public enum ShellResult: Sendable {
    /// A statement whose value is a find cursor nobody iterated yet: the app shows it as a paged, editable result.
    case find(CollectionNamespace, QuerySpec)
    /// A statement whose value is an aggregation cursor nobody iterated yet: shown as a paged, read-only result.
    case aggregate(CollectionNamespace, pipeline: [BSONDocument], options: AggregateOptions)
    /// A document, or an array whose items are all documents (findOne, toArray(), getIndexes(), a command's reply…).
    case documents([BSONDocument])
    /// Anything else, as the shell prints it (numbers, strings, booleans, write results' acknowledgements in shell
    /// syntax, arrays of scalars…).
    case value(String)
}

/// Why a statement failed.
public struct ShellError: Error, Sendable, Hashable, LocalizedError {
    public enum Kind: Sendable, Hashable {
        /// The script isn't valid JavaScript; nothing ran.
        case syntax
        /// JavaScript threw: a `TypeError`, an unknown variable, a helper used wrongly, a cancelled confirmation…
        case runtime
        /// The server refused, or couldn't be reached.
        case server
        /// The run was stopped.
        case interrupted
        /// The connection is read-only, so the write wasn't sent.
        case readOnly
    }

    public var kind: Kind
    /// What to show. A server error includes its code: "E11000 duplicate key …", "(13) not authorized …".
    public var message: String
    /// 1-based line in the script passed to `run`, when known.
    public var line: Int?
    /// 1-based column on that line, in UTF-16 units, when known.
    public var column: Int?

    public init(kind: Kind, message: String, line: Int? = nil, column: Int? = nil) {
        self.kind = kind
        self.message = message
        self.line = line
        self.column = column
    }

    public var errorDescription: String? { message }
}

/// A question the shell asks before a statement changes or deletes data (`MongoShell.Options.confirm`).
public struct ShellConfirmation: Sendable, Hashable {
    /// "Delete documents?", "Drop collection “orders”?"
    public var title: String
    /// What it would change: the namespace, and the filter in shell syntax.
    public var detail: String

    public init(title: String, detail: String) {
        self.title = title
        self.detail = detail
    }
}

/// The lines the shell reads as commands rather than JavaScript, as the MongoDB shell does: they stand alone on a line
/// at the top level of a script.
enum ShellCommand: Hashable, Sendable {
    /// `use shop`
    case use(String)
    /// `show dbs`, `show collections`, `show users`… with what follows, which only `show log` takes.
    case show(String, argument: String?)
    /// `it`: the next documents of the last cursor.
    case it
    /// `help`, or `help <topic>`.
    case help(String?)
    /// `exit` or `quit`: ends the run.
    case exit

    /// Characters a word after `use` can't hold: JavaScript, not a database name.
    private static let notInNames = CharacterSet(charactersIn: "=(){}[],'\"`+!&|^%~<>")

    /// The command a line holds (without its trailing `;` or comment), or nil when it's JavaScript.
    static func parse(_ line: String) -> ShellCommand? {
        let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard let first = words.first else { return nil }
        func isWord(_ text: String) -> Bool {
            !text.isEmpty && text.unicodeScalars.allSatisfy { CharacterSet.letters.contains($0) || $0 == "_" || ("0"..."9").contains($0) }
        }
        switch (first, words.count) {
        case ("use", 2):
            let name = words[1]
            guard name.rangeOfCharacter(from: notInNames) == nil, !name.hasPrefix("."), !name.hasPrefix("/") else { return nil }
            return .use(name)
        case ("show", 2) where isWord(words[1]):
            return .show(words[1], argument: nil)
        case ("show", 3) where isWord(words[1]) && isWord(words[2]):
            return .show(words[1], argument: words[2])
        case ("it", 1):
            return .it
        case ("help", 1):
            return .help(nil)
        case ("help", 2) where isWord(words[1]):
            return .help(words[1])
        case ("exit", 1), ("quit", 1):
            return .exit
        default:
            return nil
        }
    }
}
