import Foundation
import Observation
import PuggleDBKit

// MARK: - Output

/// One entry in a console's Output: a statement and what came of it (its command tag or error, how long it took, the
/// notices it raised), or a note from PuggleDB.
struct PostgresLogEntry: Identifiable, Equatable {
    enum Status: Equatable {
        /// Still running.
        case running
        /// Ran: its command tag ("UPDATE 3", "SELECT 47"), or what it brought ("First 50 rows").
        case succeeded(String)
        case failed(PostgresStatementFailure)
        /// Stopped before it finished.
        case stopped
        /// Never sent, and why.
        case refused(String)
        /// A note from PuggleDB: connected, a transaction started.
        case note
    }

    let id = UUID()
    let time: Date
    /// The statement's first line, or the note.
    var text: String
    /// The statement's line in the script, when it came from there.
    var line: Int?
    var status: Status
    var duration: Duration?
    /// NOTICEs, WARNINGs and the like it raised (RAISE NOTICE…), in order.
    var notices: [PGNotice] = []
    /// Notices left out once the entry had `noticeLimit` of them.
    var droppedNotices = 0
    /// The result tabs its rows went to.
    var resultTitles: [String] = []
    /// Bumped whenever the entry changes, so Output redraws it.
    var revision = 0

    static let noticeLimit = 500
}

/// Why a statement failed, ready to show: the message, the SQLSTATE, and the lines that say more (where, detail, hint,
/// context).
struct PostgresStatementFailure: Equatable {
    var message: String
    var code: String?
    var details: [String] = []
}

// MARK: - Results

/// A statement's rows, in a result tab under the editor: the first page as it came, and more on request, shown in a
/// read-only results grid (`grid`).
@Observable
final class PostgresConsoleResult: Identifiable {
    /// The statement as it was sent, to run again for the next page.
    struct Source: Equatable {
        var sql: String
        var parameters: [String?]
    }

    let id = UUID()
    /// "orders · line 3"
    let title: String
    let columns: [PGColumn]
    private(set) var rows: [PGRow]
    /// More rows than were fetched: Load More brings the next page.
    private(set) var hasMore: Bool
    /// What Load More runs again; nil when the statement can't be run again (it changes data).
    let source: Source?
    /// The statement's command tag, once every row is in ("SELECT 47").
    private(set) var commandTag: String
    var isLoadingMore = false
    var loadError: String?
    /// The rows as the grid shows them: its selection, layout and copies.
    @ObservationIgnored let grid = PostgresResultsGridModel()
    /// User types the catalog described (enums, domains over numbers…), by OID.
    @ObservationIgnored private var types: [UInt32: PGType] = [:]

    init(title: String, result: PGResult, source: Source?) {
        self.title = title
        columns = result.columns
        rows = result.rows
        hasMore = result.commandTag.isEmpty && !result.columns.isEmpty
        self.source = source
        commandTag = result.commandTag
        grid.show(result)
    }

    /// The next page's rows, and whether there are more after them.
    func append(_ more: [PGRow], hasMore: Bool) {
        rows += more
        self.hasMore = hasMore
        if !hasMore, commandTag.isEmpty { commandTag = "SELECT \(rows.count)" }
        grid.show(columns: columns, types: types, rows: rows)
    }

    /// User types, once the catalog has described them.
    func describeTypes(_ described: [UInt32: PGType]) {
        guard !described.isEmpty else { return }
        types.merge(described) { _, new in new }
        grid.show(columns: columns, types: types, rows: rows)
    }

    /// The rows selected in the grid, else every row fetched, as text.
    func text(_ format: PGRowsText.Format) -> String {
        grid.text(rows: grid.selectedRows.isEmpty ? IndexSet(rows.indices) : grid.selectedRows, format: RelationalCopyFormat(rawValue: format.rawValue) ?? .csv)
    }

    /// "47 rows", "First 50 rows" while there are more.
    var rowsReadout: String {
        let count = rows.count.formatted()
        if hasMore { return "First \(count) \(rows.count == 1 ? "row" : "rows")" }
        return "\(count) \(rows.count == 1 ? "row" : "rows")"
    }
}

// MARK: - Parameters

/// The parameters statements use, to ask for before they're sent.
struct PostgresParameterRequest: Equatable {
    /// `$1` up to `$n`.
    var positional = 0
    /// `:name` and `:'name'`: values, sent apart from the SQL.
    var valueNames: [String] = []
    /// `:"name"`: names, written into the statement as quoted identifiers.
    var identifierNames: [String] = []

    var isEmpty: Bool { positional == 0 && valueNames.isEmpty && identifierNames.isEmpty }

    /// Every parameter the statements use; `$1` is the same value in each of them, as is each name.
    init(statements: [String]) {
        for statement in statements {
            let found = PostgresSQL.parameters(in: statement)
            positional = max(positional, found.positional)
            let values = PostgresSQL.numberingNamedParameters(statement).names
            for name in found.named {
                if values.contains(name), !valueNames.contains(name) { valueNames.append(name) }
                // A name used as `:"name"` changes the statement when it's given a value.
                if !identifierNames.contains(name), PostgresSQL.substitutingIdentifierParameters(statement, values: [name: "name"]) != statement {
                    identifierNames.append(name)
                }
            }
        }
    }

    init(positional: Int, valueNames: [String], identifierNames: [String]) {
        self.positional = positional
        self.valueNames = valueNames
        self.identifierNames = identifierNames
    }

    /// The keys values are remembered by: "$1", ":name", ":\"name\"".
    static func positionalKey(_ index: Int) -> String { "$\(index)" }
    static func valueKey(_ name: String) -> String { ":" + name }
    static func identifierKey(_ name: String) -> String { ":\"" + name + "\"" }

    /// Every key, in the order the sheet asks for them.
    var keys: [String] {
        (0..<positional).map { Self.positionalKey($0 + 1) } + valueNames.map(Self.valueKey) + identifierNames.map(Self.identifierKey)
    }

    /// The values for a statement from what was typed (nil for NULL), by key.
    func values(from typed: [String: String?]) -> PostgresParameterValues {
        var values = PostgresParameterValues()
        values.positional = (0..<positional).map { typed[Self.positionalKey($0 + 1)] ?? nil }
        for name in valueNames { values.named[name] = typed[Self.valueKey(name)] ?? nil }
        // A name left empty stays as it's written.
        for name in identifierNames {
            if let value = typed[Self.identifierKey(name)] ?? nil, !value.isEmpty { values.identifiers[name] = value }
        }
        return values
    }
}

/// What was given for a statement's parameters.
struct PostgresParameterValues: Equatable {
    /// `$1`… in order, nil for NULL.
    var positional: [String?] = []
    /// `:name` values, nil for NULL.
    var named: [String: String?] = [:]
    /// `:"name"` names.
    var identifiers: [String: String] = [:]

    /// The statement as it's sent: names written in, named values numbered after the statement's own `$n`, and the
    /// values in order.
    func prepare(_ statement: String) -> (sql: String, parameters: [String?]) {
        let named = PostgresSQL.substitutingIdentifierParameters(statement, values: identifiers)
        let numbered = PostgresSQL.numberingNamedParameters(named)
        let count = PostgresSQL.parameters(in: named).positional
        var parameters: [String?] = (0..<count).map { positional.indices.contains($0) ? positional[$0] : nil }
        parameters += numbered.names.map { self.named[$0] ?? nil }
        return (numbered.sql, parameters)
    }
}

// MARK: - EXPLAIN

/// The plan the console last explained, or why it couldn't be.
struct PostgresPlanState: Equatable {
    /// The statement's first line.
    var statement: String
    var analyze: Bool
    var plan: PGExplainPlan?
    var error: String?
    /// Explain Analyze ran a statement that changes data inside a transaction it then rolled back.
    var rolledBack = false
}

// MARK: - Between threads

/// Notices and notifications the console's connection hears, kept until the console takes them on the main thread:
/// its reader hands them over as they arrive, before the statement they belong to has finished.
nonisolated final class PostgresNoticeInbox: @unchecked Sendable {
    // Unchecked: every access goes through `lock`.
    private let lock = NSLock()
    private var notices: [PGNotice] = []
    private var notifications: [PGNotification] = []

    func add(_ notice: PGNotice) {
        lock.withLock { notices.append(notice) }
    }

    func add(_ notification: PGNotification) {
        lock.withLock { notifications.append(notification) }
    }

    /// Everything that came since the last time, emptied.
    func take() -> (notices: [PGNotice], notifications: [PGNotification]) {
        lock.withLock {
            defer {
                notices = []
                notifications = []
            }
            return (notices, notifications)
        }
    }
}

/// Load More's rows from a statement run again: the rows already shown skipped, the next page kept, and one more to
/// tell whether there are others after it. Throws `Enough` to stop the statement once it has them.
nonisolated final class PostgresRowCollector: @unchecked Sendable {
    struct Enough: Error {}

    // Unchecked: every access goes through `lock`.
    private let lock = NSLock()
    private var skipped = 0
    private var kept: [PGRow] = []
    private let skip: Int
    private let take: Int

    init(skip: Int, take: Int) {
        self.skip = skip
        self.take = take
    }

    func add(_ batch: [PGRow]) throws {
        let full = lock.withLock { () -> Bool in
            for row in batch {
                if skipped < skip {
                    skipped += 1
                } else {
                    kept.append(row)
                    if kept.count > take { return true }
                }
            }
            return false
        }
        if full { throw Enough() }
    }

    /// The page, and whether more rows came after it.
    var page: (rows: [PGRow], hasMore: Bool) {
        lock.withLock { (Array(kept.prefix(take)), kept.count > take) }
    }
}

/// The data of a COPY … FROM STDIN, handed over once.
nonisolated final class PostgresCopySource: @unchecked Sendable {
    // Unchecked: every access goes through `lock`.
    private let lock = NSLock()
    private var data: Data?

    init(_ data: Data) {
        self.data = data
    }

    func next() -> Data? {
        lock.withLock {
            defer { data = nil }
            return data
        }
    }
}

// MARK: - Text

/// How the console words what it shows.
enum PostgresConsoleText {
    /// The statement's first line that says something (comments before it skipped), with "…" when there's more.
    static func firstLine(of statement: String) -> String {
        let lines = statement.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let meaningful = lines.drop { $0.isEmpty || $0.hasPrefix("--") }
        guard let first = meaningful.first ?? lines.first else { return "" }
        let more = meaningful.count > 1
        let cut = first.count > 160 ? String(first.prefix(160)) + "…" : first
        return more && !cut.hasSuffix("…") ? cut + " …" : cut
    }

    /// "3 ms", "1.24 s", "2 min 5 s".
    static func duration(_ duration: Duration) -> String {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        if seconds < 0.001 { return "under 1 ms" }
        if seconds < 1 { return "\(Int((seconds * 1000).rounded())) ms" }
        if seconds < 60 { return String(format: "%.2f s", seconds) }
        let whole = Int(seconds.rounded())
        return "\(whole / 60) min \(whole % 60) s"
    }

    /// A result tab's name: the table it reads ("orders"), else the statement's first word ("SHOW", "VALUES").
    static func resultTitle(for statement: String) -> String {
        let text = statement as NSString
        let tokens = PostgresSQL.tokens(in: statement).filter { $0.kind != .comment }
        func word(_ index: Int) -> String { text.substring(with: tokens[index].range) }
        var depth = 0
        for index in tokens.indices {
            let token = tokens[index]
            if token.kind == .punctuation {
                let mark = word(index)
                if mark == "(" { depth += 1 } else if mark == ")" { depth -= 1 }
                continue
            }
            guard depth == 0, token.kind == .keyword else { continue }
            let keyword = word(index).lowercased()
            guard keyword == "from" || keyword == "update" || keyword == "into" || (index == 0 && keyword == "table") else { continue }
            var position = index + 1
            if position < tokens.count, word(position).lowercased() == "only" { position += 1 }
            var name: String?
            while position < tokens.count, tokens[position].kind == .identifier || tokens[position].kind == .quotedIdentifier {
                var part = word(position)
                if tokens[position].kind == .quotedIdentifier {
                    // Without its quotes, its doubled ones made one, whatever mark joins them.
                    let range = tokens[position].range
                    part = text.substring(with: NSRange(location: range.location + 1, length: max(range.length - 2, 0)))
                        .replacingOccurrences(of: "\"\"", with: "\"", options: .literal)
                }
                name = part
                guard position + 2 < tokens.count, word(position + 1) == "." else { break }
                position += 2
            }
            if let name { return name }
        }
        return tokens.isEmpty ? "Result" : word(0).uppercased()
    }

    /// Whether the statement may be run again to fetch more of its rows: it's a query (SELECT, WITH, VALUES, TABLE)
    /// that changes nothing.
    static func canRunAgain(_ statement: String) -> Bool {
        guard let first = firstWord(of: statement) else { return false }
        return ["select", "with", "values", "table"].contains(first) && !PostgresSQL.changesData(statement)
    }

    /// The statement's first word in lower case, past any opening parentheses and comments.
    static func firstWord(of statement: String) -> String? {
        let text = statement as NSString
        for token in PostgresSQL.tokens(in: statement) where token.kind != .comment {
            let word = text.substring(with: token.range)
            if word == "(" { continue }
            return token.kind == .keyword || token.kind == .identifier ? word.lowercased() : nil
        }
        return nil
    }

    /// The statement's first two words in lower case ("create index", "drop database").
    static func leadingWords(of statement: String, count: Int = 4) -> [String] {
        let text = statement as NSString
        return PostgresSQL.tokens(in: statement).lazy.filter { $0.kind != .comment }.prefix(count)
            .map { text.substring(with: $0.range).lowercased() }
    }

    /// Statements that end or start transactions themselves: a manual commit's BEGIN doesn't go before them.
    static func controlsTransaction(_ statement: String) -> Bool {
        let words = leadingWords(of: statement, count: 2)
        guard let first = words.first else { return false }
        switch first {
        case "begin", "start", "commit", "rollback", "abort", "end", "savepoint", "release":
            return true
        case "prepare":
            return words.dropFirst().first == "transaction"
        default:
            return false
        }
    }

    /// Statements PostgreSQL won't run inside a transaction block: a manual commit's BEGIN doesn't go before them.
    static func runsOutsideTransactions(_ statement: String) -> Bool {
        let words = leadingWords(of: statement, count: 4)
        guard let first = words.first else { return false }
        switch first {
        case "vacuum", "checkpoint":
            return true
        case "create", "drop":
            let rest = Array(words.dropFirst())
            if rest.first == "database" || rest.first == "tablespace" || rest.first == "subscription" { return true }
            return rest.contains("concurrently")
        case "alter":
            return words.dropFirst().first == "system"
        case "reindex":
            return words.contains("concurrently") || words.dropFirst().first == "system" || words.dropFirst().first == "database"
        case "cluster":
            return words.count == 1
        default:
            return false
        }
    }

    /// A `COPY … FROM STDIN` with its data lines after it, as a dump writes them: the command (up to its semicolon) and
    /// the data, without the `\.` that ends it. Nil for any other statement.
    static func copyFromStdin(_ statement: String) -> (command: String, data: Data)? {
        let text = statement as NSString
        let tokens = PostgresSQL.tokens(in: statement).filter { $0.kind != .comment }
        guard let first = tokens.first, text.substring(with: first.range).lowercased() == "copy" else { return nil }
        var depth = 0
        var fromStdin = false
        var end = text.length
        for (index, token) in tokens.enumerated() {
            let word = text.substring(with: token.range).lowercased()
            if word == "(" { depth += 1 } else if word == ")" { depth -= 1 }
            // The semicolon itself: Swift takes a Greek question mark, a letter to PostgreSQL, for one.
            if token.kind == .punctuation, word == ";", depth == 0 {
                end = NSMaxRange(token.range)
                break
            }
            if depth == 0, word == "from", index + 1 < tokens.count, text.substring(with: tokens[index + 1].range).lowercased() == "stdin" {
                fromStdin = true
            }
        }
        guard fromStdin else { return nil }
        // The data starts on the line after the command, and ends at a line of its own that's `\.`. A line ends as the
        // server ends it, at a line feed, a carriage return or both, whatever mark starts the next, and keeps its own end;
        // the last, when nothing ends it, gets the first's.
        let rest = Array(text.substring(from: end).unicodeScalars)
        var lines: [(body: String, end: String)] = []
        var start = 0, index = 0
        while index < rest.count {
            guard rest[index] == "\n" || rest[index] == "\r" else { index += 1; continue }
            let length = rest[index] == "\r" && index + 1 < rest.count && rest[index + 1] == "\n" ? 2 : 1
            lines.append((String(String.UnicodeScalarView(rest[start..<index])), String(String.UnicodeScalarView(rest[index..<index + length]))))
            index += length
            start = index
        }
        if start < rest.count { lines.append((String(String.UnicodeScalarView(rest[start...])), "")) }
        var data = lines.dropFirst()
        if let stop = data.firstIndex(where: { $0.body.trimmingCharacters(in: .whitespaces) == "\\." }) { data = data[..<stop] }
        let ending = data.first(where: { !$0.end.isEmpty })?.end ?? "\n"
        return (text.substring(to: end), Data(data.map { $0.body + ($0.end.isEmpty ? ending : $0.end) }.joined().utf8))
    }

    /// Whether the statement may change what the search path is.
    static func mayChangeSearchPath(_ statement: String) -> Bool {
        if statement.range(of: "search_path", options: .caseInsensitive) != nil { return true }
        guard let first = firstWord(of: statement) else { return false }
        if first == "set" { return leadingWords(of: statement, count: 3).contains("schema") }
        return ["reset", "discard", "rollback", "abort", "commit", "end"].contains(first)
    }

    /// Whether the statement may add, change or drop tables, views or functions (completions read them again).
    static func mayChangeObjects(_ statement: String) -> Bool {
        guard let first = firstWord(of: statement) else { return false }
        return ["create", "alter", "drop", "import", "commit", "end", "refresh"].contains(first)
    }

    /// A PostgreSQL error, worded for Output: its message, where it happened in the script (its position counts
    /// characters from the statement's start), the server's detail, hint and context.
    static func failure(_ error: PGError, statement: String?, statementStart: Int?, script: String?) -> (failure: PostgresStatementFailure, range: NSRange?) {
        let notice = error.notice
        var details: [String] = []
        var range: NSRange?
        if let position = notice.position, let statement, let statementStart, let script {
            let utf16 = utf16Offset(ofCharacter: position - 1, in: statement)
            let location = statementStart + utf16
            range = tokenRange(at: location, in: script)
            details.append(lineAndColumn(at: location, in: script))
        }
        if let detail = notice.detail { details.append("Detail: " + detail) }
        if let hint = notice.hint { details.append("Hint: " + hint) }
        if let context = notice.context { details.append("Where: " + context.replacingOccurrences(of: "\n", with: " ← ")) }
        return (PostgresStatementFailure(message: notice.message, code: notice.code.isEmpty ? nil : notice.code, details: details), range)
    }

    /// The UTF-16 offset of the `index`th character (Unicode scalar, as PostgreSQL counts them) of `text`.
    static func utf16Offset(ofCharacter index: Int, in text: String) -> Int {
        var offset = 0
        for (count, scalar) in text.unicodeScalars.enumerated() {
            if count >= index { break }
            offset += scalar.utf16.count
        }
        return offset
    }

    /// "Line 3, column 7" for a UTF-16 location in the script.
    static func lineAndColumn(at location: Int, in script: String) -> String {
        let text = script as NSString
        let prefix = text.substring(to: min(max(location, 0), text.length))
        let lines = prefix.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        return "Line \(lines.count), column \((lines.last?.count ?? 0) + 1)"
    }

    /// The token starting at (or holding) `location`, to underline, a dotted name whole (`o.total`); one character
    /// when there's none.
    static func tokenRange(at location: Int, in script: String) -> NSRange {
        let text = script as NSString
        let length = text.length
        let tokens = PostgresSQL.tokens(in: script)
        if var index = tokens.firstIndex(where: { NSLocationInRange(location, $0.range) }) {
            var range = tokens[index].range
            let names: Set<PostgresSQL.TokenKind> = [.identifier, .quotedIdentifier, .keyword, .function, .type]
            while names.contains(tokens[index].kind), index + 2 < tokens.count, text.substring(with: tokens[index + 1].range) == ".",
                  NSMaxRange(tokens[index].range) == tokens[index + 1].range.location, names.contains(tokens[index + 2].kind) {
                index += 2
                range = NSUnionRange(range, tokens[index].range)
            }
            return range
        }
        let start = min(max(location, 0), max(length - 1, 0))
        return NSRange(location: start, length: length == 0 ? 0 : 1)
    }

    /// "NOTICE: …", with the detail and hint after it.
    static func noticeText(_ notice: PGNotice) -> String {
        var text = (notice.localizedSeverity ?? notice.severity) + ": " + notice.message
        if let detail = notice.detail { text += "\n" + "Detail: " + detail }
        if let hint = notice.hint { text += "\n" + "Hint: " + hint }
        return text
    }
}
