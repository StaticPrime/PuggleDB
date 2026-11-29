import Foundation

// MARK: Options

/// How results are shown: a card per command, all in one card, or only the failures.
public enum RedisWorkbenchResultsMode: String, Hashable, Sendable, Codable, CaseIterable {
    /// Each command gets a result card of its own.
    case separate
    /// All results go in one card, as text: each command and its reply.
    case group
    /// Like `group`, keeping only the commands that failed.
    case silent

    public var displayName: String {
        switch self {
        case .separate: "Separate Results"
        case .group: "Group Results"
        case .silent: "Failures Only"
        }
    }
}

/// How the Workbench (or the CLI) runs commands.
public struct RedisWorkbenchOptions: Hashable, Sendable {
    /// Commands sent together when nothing says otherwise.
    public static let defaultBatchSize = 5
    /// How long a command may take when nothing says otherwise.
    public static let defaultTimeout = Duration.seconds(30)

    /// Commands sent together as one pipeline, in order; 0 or 1 sends them one at a time.
    public var batchSize: Int
    public var resultsMode: RedisWorkbenchResultsMode
    /// How the run’s replies are shown at first (kept with the run; the text can be shown either way later).
    public var replyMode: RedisReplyText.Mode
    /// How long to wait for a command’s reply (for a pipeline, for all of its replies) before giving up and closing
    /// the connection; nil waits as long as it takes. A blocking command with a longer timeout of its own
    /// (`BLPOP list 60`) gets that long, and two seconds more.
    public var timeout: Duration?
    /// In a cluster, runs commands about the whole server (KEYS, DBSIZE, INFO, SCAN, FLUSHDB, CONFIG GET, SLOWLOG…) on
    /// every primary, with a reply from each, instead of on one.
    public var runsOnEveryPrimary: Bool

    public init(batchSize: Int = RedisWorkbenchOptions.defaultBatchSize, resultsMode: RedisWorkbenchResultsMode = .separate,
                replyMode: RedisReplyText.Mode = .escaped, timeout: Duration? = RedisWorkbenchOptions.defaultTimeout, runsOnEveryPrimary: Bool = false) {
        self.batchSize = batchSize
        self.resultsMode = resultsMode
        self.replyMode = replyMode
        self.timeout = timeout
        self.runsOnEveryPrimary = runsOnEveryPrimary
    }

    /// These options with a script’s parameters line applied over them.
    public func applying(_ parameters: RedisScriptParameters?) -> RedisWorkbenchOptions {
        guard let parameters else { return self }
        var options = self
        if let mode = parameters.resultsMode { options.resultsMode = mode }
        if let mode = parameters.replyMode { options.replyMode = mode }
        if let size = parameters.batchSize { options.batchSize = size }
        return options
    }
}

// MARK: Results

/// What became of one command.
public enum RedisWorkbenchOutcome: Hashable, Sendable {
    /// The server’s reply, which may be an error reply (`.error`).
    case reply(RedisValue)
    /// Not sent: the command couldn’t be read, isn’t run from the Workbench, or the connection is read-only.
    case refused(String)
    /// Not sent, because an earlier failure stopped the run.
    case skipped(String)
    /// Sent, but no reply came in time; the connection was closed, so the command may or may not have run.
    case timedOut(String)
    /// The run was cancelled while the command was sent or waiting to be; it may or may not have run.
    case cancelled
    /// Sent, but the connection failed; the command may or may not have run.
    case failed(String)
    /// From history: the reply was too large to keep.
    case notStored(String)

    /// The reply, when there is one.
    public var reply: RedisValue? {
        if case .reply(let value) = self { value } else { nil }
    }

    /// A reply that isn’t an error.
    public var isSuccess: Bool {
        switch self {
        case .reply(let value): value.error == nil
        case .notStored: true
        default: false
        }
    }

    /// What went wrong, as a sentence; nil for a successful reply.
    public var problem: String? {
        switch self {
        case .reply(let value): value.error?.message
        case .refused(let message), .skipped(let message), .timedOut(let message), .failed(let message): message
        case .cancelled: "The run was cancelled, so the command may or may not have run."
        case .notStored: nil
        }
    }

    /// The outcome as text: the reply in the classic rendering (or as lines for a report like INFO), or what went
    /// wrong.
    public func text(for command: RedisCommand?, mode: RedisReplyText.Mode) -> String {
        switch self {
        case .reply(let value): RedisReplyText.format(value, for: command, mode: mode)
        case .notStored(let message): message
        default: "(error) " + (problem ?? "")
        }
    }
}

/// A command’s reply from one primary, when a whole-server command ran on every primary of a cluster.
public struct RedisWorkbenchNodeResult: Hashable, Sendable {
    public var node: RedisNode
    public var outcome: RedisWorkbenchOutcome
    public var roundTrip: Duration

    public init(node: RedisNode, outcome: RedisWorkbenchOutcome, roundTrip: Duration) {
        self.node = node
        self.outcome = outcome
        self.roundTrip = roundTrip
    }
}

/// One command’s result card: the command, what became of it, when, how long the round trip took, on which server
/// and in which logical database.
public struct RedisWorkbenchResult: Hashable, Sendable, Identifiable {
    /// Its position in the run, from 0.
    public var id: Int
    /// The script command it came from (repeats share it).
    public var commandID: Int
    /// The command as written.
    public var text: String
    /// The arguments sent.
    public var arguments: [Data]
    public var outcome: RedisWorkbenchOutcome
    public var executedAt: Date
    /// The time from sending to the last reply arriving, measured by PuggleDB: for a pipeline, the whole pipeline’s.
    public var roundTrip: Duration
    /// How many commands shared that round trip (1 when sent alone).
    public var batchCount: Int
    /// The server it ran on.
    public var node: RedisNode?
    /// The logical database it was sent in.
    public var database: Int
    /// A reply from each primary, when it ran on every primary of a cluster (`outcome` then maps each node’s address
    /// to its reply).
    public var nodeResults: [RedisWorkbenchNodeResult]
    /// The lines of the script it was written on.
    public var lines: ClosedRange<Int>?

    public init(id: Int, commandID: Int, text: String, arguments: [Data], outcome: RedisWorkbenchOutcome, executedAt: Date = Date(),
                roundTrip: Duration = .zero, batchCount: Int = 1, node: RedisNode? = nil, database: Int = 0,
                nodeResults: [RedisWorkbenchNodeResult] = [], lines: ClosedRange<Int>? = nil) {
        self.id = id
        self.commandID = commandID
        self.text = text
        self.arguments = arguments
        self.outcome = outcome
        self.executedAt = executedAt
        self.roundTrip = roundTrip
        self.batchCount = batchCount
        self.node = node
        self.database = database
        self.nodeResults = nodeResults
        self.lines = lines
    }

    public var command: RedisCommand { RedisCommand(arguments: arguments) }

    /// The reply (or the problem) as text.
    public func text(mode: RedisReplyText.Mode) -> String {
        outcome.text(for: command, mode: mode)
    }

    /// The command as a prompt shows it: `[db2] > SET a 1`, without the database for database 0.
    public var prompt: String {
        (database == 0 ? "" : "[db\(database)] ") + "> " + text
    }
}

/// One run of the Workbench: its commands’ results, counts, timing, and how it was run.
public struct RedisWorkbenchRun: Hashable, Sendable, Identifiable {
    public var id: UUID
    /// The script as written.
    public var script: String
    public var resultsMode: RedisWorkbenchResultsMode
    public var replyMode: RedisReplyText.Mode
    /// The results, in order; in silent mode, only the failures.
    public var results: [RedisWorkbenchResult]
    /// How many commands were sent or refused, counting repeats.
    public var commandCount: Int
    public var succeeded: Int
    public var failed: Int
    public var startedAt: Date
    public var duration: Duration
    public var wasCancelled: Bool
    /// The logical database the connection is in after the run.
    public var database: Int

    public init(id: UUID = UUID(), script: String, resultsMode: RedisWorkbenchResultsMode, replyMode: RedisReplyText.Mode, results: [RedisWorkbenchResult],
                commandCount: Int, succeeded: Int, failed: Int, startedAt: Date, duration: Duration, wasCancelled: Bool, database: Int) {
        self.id = id
        self.script = script
        self.resultsMode = resultsMode
        self.replyMode = replyMode
        self.results = results
        self.commandCount = commandCount
        self.succeeded = succeeded
        self.failed = failed
        self.startedAt = startedAt
        self.duration = duration
        self.wasCancelled = wasCancelled
        self.database = database
    }

    /// “3 commands: 2 succeeded, 1 failed”, and whether the run was cancelled.
    public var summary: String {
        var text = "\(commandCount) \(commandCount == 1 ? "command" : "commands"): \(succeeded) succeeded, \(failed) failed"
        if wasCancelled { text += "; the run was cancelled" }
        return text
    }

    /// The text of a group card: each command as a prompt shows it, then its reply, with a blank line between them.
    public func transcript(mode: RedisReplyText.Mode? = nil) -> String {
        results.map { $0.prompt + "\n" + $0.text(mode: mode ?? replyMode) }.joined(separator: "\n\n")
    }
}
