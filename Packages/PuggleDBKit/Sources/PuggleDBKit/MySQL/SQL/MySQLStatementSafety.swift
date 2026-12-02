import Foundation

/// What a read-only Amazon Aurora MySQL or MySQL connection refuses before anything is sent: every statement except the
/// ones known to only read (the user’s rule: refuse, except what’s known to be safe).
///
/// It lets through:
/// - SELECT, TABLE and VALUES, with common table expressions, subqueries, unions and locking reads (`FOR UPDATE`,
///   `FOR SHARE`); `… INTO @variable` sets only the session’s variables, so it passes, but `INTO OUTFILE` and
///   `INTO DUMPFILE` write files on the server and are refused;
/// - SHOW, DESCRIBE and DESC, EXPLAIN (but not `EXPLAIN ANALYZE` of a statement that writes, which runs it), USE, HELP,
///   DO, CHECK TABLE and CHECKSUM TABLE, HANDLER’s reads, GET DIAGNOSTICS, SIGNAL and RESIGNAL;
/// - SET of the session’s own state (`SET @total = …`, `SET SESSION sql_mode = …`, `SET NAMES …`, `SET ROLE …`,
///   `SET TRANSACTION ISOLATION LEVEL …`), but not SET GLOBAL or SET PERSIST, SET PASSWORD, SET DEFAULT ROLE, or anything
///   that makes the session’s transactions read-write;
/// - transactions (START TRANSACTION but not `READ WRITE`, BEGIN, COMMIT, ROLLBACK, SAVEPOINT, RELEASE SAVEPOINT),
///   UNLOCK TABLES, PREPARE of a statement written out that passes (not of a variable’s text), EXECUTE and
///   DEALLOCATE PREPARE;
/// - temporary tables: CREATE TEMPORARY TABLE (filled from a SELECT that passes) and DROP TEMPORARY TABLE;
/// - CALL of `readOnlyProcedures` only.
///
/// Everything else is refused with a sentence: INSERT, UPDATE, DELETE, REPLACE and LOAD DATA, CREATE, ALTER, DROP,
/// RENAME and TRUNCATE, GRANT and REVOKE, ANALYZE, OPTIMIZE and REPAIR TABLE, LOCK, KILL, FLUSH, RESET, PURGE,
/// replication and XA statements (but XA RECOVER), CALL of any other procedure, and any statement PuggleDB doesn’t
/// recognize. The text of `/*! … */` comments counts, since the server may run it.
///
/// A SELECT or DO that calls a stored function which writes can’t be told apart from one that only reads: a read-only
/// session should also have `transaction_read_only` on, so the server refuses such writes to tables too.
public enum MySQLStatementSafety {
    /// Why a read-only connection refuses some SQL, and the statement it refuses.
    public struct Refusal: Hashable, Sendable {
        /// The sentence to show: “This connection is read-only, so it can’t run UPDATE.”
        public var message: String
        /// UTF-16 range of the refused statement in the SQL.
        public var range: NSRange

        /// Makes a refusal.
        public init(message: String, range: NSRange) {
            self.message = message
            self.range = range
        }
    }

    /// The sentence that refuses a statement on a read-only connection ("This connection is read-only, so it can’t run
    /// UPDATE."), or nil when the statement only reads. Text with several statements is refused when any of them is.
    public static func refusal(forStatement sql: String) -> String? {
        check(sql)?.message
    }

    /// The sentence that refuses a statement on a read-only connection whose session reads strings by `sqlMode`
    /// (`MySQLServerInfo.sqlMode`), or nil when the statement only reads.
    public static func refusal(forStatement sql: String, sqlMode: String) -> String? {
        check(sql, sqlMode: sqlMode)?.message
    }

    /// The first statement of the SQL (a statement, or a script with `DELIMITER` commands) a read-only connection
    /// refuses, with the sentence that says why and its range; nil when every statement only reads.
    public static func check(_ sql: String, sqlMode: String = "") -> Refusal? {
        MySQLSafetyChecker(MySQLTokenList(MySQLSplit(sql, mode: MySQLSyntaxMode(sqlMode: sqlMode))), depth: 0).check()
    }

    /// The procedures known to only read, which a read-only connection may CALL (in lower case, with their schema; they
    /// may be written in any case, quoted or not, but always with their schema): the `sys` schema’s procedures that show
    /// the Performance Schema’s setup and summaries, `sys.table_exists`, and Amazon RDS’s `mysql.rds_show_configuration`.
    /// Every other procedure is refused, since what it does can’t be known.
    public static let readOnlyProcedures: Set<String> = [
        "sys.ps_setup_show_disabled", "sys.ps_setup_show_disabled_consumers", "sys.ps_setup_show_disabled_instruments",
        "sys.ps_setup_show_enabled", "sys.ps_setup_show_enabled_consumers", "sys.ps_setup_show_enabled_instruments",
        "sys.ps_statement_avg_latency_histogram", "sys.table_exists", "mysql.rds_show_configuration",
    ]
}

// MARK: Checking

/// Checks a text’s statements for a read-only connection: the work behind `MySQLStatementSafety`.
struct MySQLSafetyChecker {
    private let list: MySQLTokenList
    /// How many prepared statements’ texts deep this check is.
    private let depth: Int

    /// The most prepared statements’ texts inside one another PuggleDB follows.
    private static let maximumDepth = 4

    init(_ list: MySQLTokenList, depth: Int) {
        self.list = list
        self.depth = depth
    }

    /// The first refused statement, or nil.
    func check() -> MySQLStatementSafety.Refusal? {
        for (index, positions) in list.statements.enumerated() where !positions.isEmpty {
            if let message = refusal(positions) {
                return MySQLStatementSafety.Refusal(message: message, range: list.split.statements[index].range)
            }
        }
        return nil
    }

    // MARK: Statements

    private func refusal(_ positions: Range<Int>) -> String? {
        var start = positions.lowerBound
        let end = positions.upperBound
        // `(SELECT …) UNION (SELECT …)`.
        while start < end, list.isMark(start, "(") { start += 1 }
        guard start < end else { return Self.unknown("(") }
        guard let keyword = list.word(start) else { return Self.unknown(list.text(start..<(start + 1))) }
        switch keyword {
        case "select", "table", "values":
            return queryRefusal(start..<end)
        case "with":
            return withRefusal(start..<end)
        case "show", "help", "use", "do", "checksum", "deallocate", "signal", "resignal", "begin", "commit", "rollback", "savepoint", "unlock",
             "handler", "execute":
            return nil
        case "describe", "desc", "explain":
            return explainRefusal(start..<end)
        case "set":
            return setRefusal(start..<end)
        case "call":
            return callRefusal(start..<end)
        case "start":
            return startRefusal(start..<end)
        case "release":
            return list.isWord(start + 1, "savepoint") ? nil : Self.sentence(displayName(start..<end))
        case "check":
            return list.isWord(start + 1, "table") ? nil : Self.sentence(displayName(start..<end))
        case "get":
            return (start..<end).contains { list.isWord($0, "diagnostics") } ? nil : Self.unknown(list.text(start..<(start + 1)))
        case "prepare":
            return prepareRefusal(start..<end)
        case "xa":
            return list.isWord(start + 1, "recover") ? nil : Self.sentence("XA " + (list.word(start + 1)?.uppercased() ?? ""))
        case "create":
            return createRefusal(start..<end)
        case "drop":
            return list.isWord(start + 1, "temporary") ? nil : Self.sentence(displayName(start..<end))
        default:
            if MySQLVocabulary.statementWords.contains(keyword) { return Self.sentence(displayName(start..<end)) }
            return Self.unknown(list.text(start..<(start + 1)))
        }
    }

    // MARK: Queries

    /// A query writes only with `INTO OUTFILE` or `INTO DUMPFILE`, anywhere in it.
    private func queryRefusal(_ positions: Range<Int>) -> String? {
        for position in positions where list.isWord(position, "into") {
            if list.isWord(position + 1, "outfile") || list.isWord(position + 1, "dumpfile") {
                let what = list.word(position + 1)?.uppercased() ?? "OUTFILE"
                return "This connection is read-only, so it can’t run SELECT … INTO \(what), which writes a file on the server."
            }
        }
        return nil
    }

    /// `WITH name AS (…), … main`: the main statement decides (a SELECT, or an UPDATE or DELETE, which write).
    private func withRefusal(_ positions: Range<Int>) -> String? {
        let main = mainStatement(afterWith: positions)
        guard main < positions.upperBound, let word = list.word(main) else {
            return list.isMark(main, "(") ? queryRefusal(positions) : Self.unknown("WITH")
        }
        switch word {
        case "select", "table", "values": return queryRefusal(positions)
        case "update", "delete", "insert", "replace": return Self.sentence(word.uppercased())
        default: return Self.unknown(list.text(main..<(main + 1)))
        }
    }

    /// Where a WITH’s main statement starts: after its common table expressions.
    private func mainStatement(afterWith positions: Range<Int>) -> Int {
        let end = positions.upperBound
        var position = positions.lowerBound + 1
        if list.isWord(position, "recursive") { position += 1 }
        while position < end {
            guard list.isName(position) else { return position }
            position += 1
            if list.isMark(position, "(") { position = list.closing(position, limit: end) + 1 }
            guard list.isWord(position, "as") else { return position }
            position += 1
            guard list.isMark(position, "(") else { return position }
            position = list.closing(position, limit: end) + 1
            guard list.isMark(position, ",") else { return position }
            position += 1
        }
        return position
    }

    /// EXPLAIN and DESCRIBE show a plan or a table without running anything, except `EXPLAIN ANALYZE`, which runs the
    /// statement: it passes only for a query that passes.
    private func explainRefusal(_ positions: Range<Int>) -> String? {
        let end = positions.upperBound
        var position = positions.lowerBound + 1
        var analyze = false
        while position < end {
            if list.isWord(position, "analyze") {
                analyze = true
                position += 1
            } else if list.isWord(position, "format"), list.isMark(position + 1, "=") {
                position += 3
            } else if list.isWord(position, "into"), list.token(position + 1)?.kind == .userVariable {
                position += 2
            } else if list.isWord(position, "extended") || list.isWord(position, "partitions") {
                position += 1
            } else {
                break
            }
        }
        guard analyze else { return nil }
        while position < end, list.isMark(position, "(") { position += 1 }
        switch position < end ? list.word(position) : nil {
        case "select", "table", "values":
            return queryRefusal(position..<end)
        case "with":
            return withRefusal(position..<end)
        case let word?:
            return "This connection is read-only, so it can’t run EXPLAIN ANALYZE of \(Self.article(word)) \(word.uppercased()), which runs it: use EXPLAIN "
                + "without ANALYZE to see its plan."
        default:
            return Self.unknown("EXPLAIN ANALYZE")
        }
    }

    // MARK: Session state

    /// SET of the session’s own state passes; SET GLOBAL and PERSIST, SET PASSWORD, SET DEFAULT ROLE, SET RESOURCE GROUP
    /// for other threads, and making transactions read-write are refused.
    private func setRefusal(_ positions: Range<Int>) -> String? {
        let start = positions.lowerBound
        let end = positions.upperBound
        switch list.word(start + 1) {
        case "password":
            return Self.sentence("SET PASSWORD")
        case "default":
            if list.isWord(start + 2, "role") { return Self.sentence("SET DEFAULT ROLE") }
        case "role", "names", "charset":
            return nil
        case "character":
            if list.isWord(start + 2, "set") { return nil }
        case "resource":
            return (start..<end).contains { list.isWord($0, "for") } ? Self.sentence("SET RESOURCE GROUP … FOR") : nil
        default:
            break
        }
        // Each assignment, split at the commas between them.
        var itemStart = start + 1
        var depth = 0
        var position = itemStart
        while position <= end {
            if position < end {
                if list.isMark(position, "(") { depth += 1 } else if list.isMark(position, ")") { depth -= 1 }
            }
            if position == end || (depth == 0 && list.isMark(position, ",")) {
                if let message = assignmentRefusal(itemStart..<position) { return message }
                itemStart = position + 1
            }
            position += 1
        }
        return nil
    }

    /// One assignment of a SET: refused when it’s global or persisted, or makes transactions read-write.
    private func assignmentRefusal(_ positions: Range<Int>) -> String? {
        guard !positions.isEmpty else { return nil }
        var position = positions.lowerBound
        if let word = list.word(position), ["global", "persist", "persist_only"].contains(word) {
            return Self.globalSentence(word == "global" ? "SET GLOBAL" : "SET PERSIST")
        }
        if let word = list.word(position), ["session", "local"].contains(word) { position += 1 }
        // `SET [SESSION] TRANSACTION …`.
        if list.isWord(position, "transaction") {
            for current in position..<positions.upperBound where list.isWord(current, "read") && list.isWord(current + 1, "write") {
                return Self.readWriteSentence
            }
            return nil
        }
        guard let token = list.token(position) else { return nil }
        var name: String
        switch token.kind {
        case .userVariable:
            return nil
        case .systemVariable:
            let text = list.source.text(of: token).dropFirst(2).lowercased()
            let parts = text.split(separator: ".", maxSplits: 1).map(String.init)
            if parts.count == 2, MySQLVocabulary.variableScopes.contains(parts[0]) {
                if ["global", "persist", "persist_only"].contains(parts[0]) { return Self.globalSentence(parts[0] == "global" ? "SET GLOBAL" : "SET PERSIST") }
                name = parts[1]
            } else {
                name = text
            }
            name = name.replacingOccurrences(of: "`", with: "")
        default:
            guard let word = list.name(position) else { return Self.unknown(list.text(positions)) }
            name = word.lowercased()
        }
        if name == "transaction_read_only" || name == "tx_read_only" {
            var value = position + 1
            if list.isMark(value, "=") || list.isMark(value, ":=") { value += 1 }
            let text = list.token(value).map { list.source.stringValue($0) ?? list.source.text(of: $0) }?.lowercased()
            guard let text, ["on", "1", "true"].contains(text), value + 1 == positions.upperBound else { return Self.readWriteSentence }
        }
        return nil
    }

    /// START TRANSACTION passes, but not `READ WRITE`; START REPLICA and the like are refused.
    private func startRefusal(_ positions: Range<Int>) -> String? {
        guard list.isWord(positions.lowerBound + 1, "transaction") else { return Self.sentence(displayName(positions)) }
        for position in positions where list.isWord(position, "read") && list.isWord(position + 1, "write") {
            return Self.readWriteSentence
        }
        return nil
    }

    // MARK: Procedures and prepared statements

    /// CALL passes only for a procedure in `readOnlyProcedures`, named with its schema.
    private func callRefusal(_ positions: Range<Int>) -> String? {
        var parts: [String] = []
        var position = positions.lowerBound + 1
        while position < positions.upperBound, let name = list.name(position) {
            parts.append(name)
            position += 1
            guard list.isMark(position, ".") else { break }
            position += 1
        }
        guard !parts.isEmpty else { return Self.unknown("CALL") }
        let name = parts.joined(separator: ".")
        if MySQLStatementSafety.readOnlyProcedures.contains(name.lowercased()) { return nil }
        return "This connection is read-only, so it can’t run the procedure \(name): only the procedures known to only read, like sys.ps_setup_show_enabled, "
            + "run on it."
    }

    /// `PREPARE name FROM '…'` passes when the statement in the string does; from a variable, what it runs can’t be
    /// known.
    private func prepareRefusal(_ positions: Range<Int>) -> String? {
        guard let from = positions.first(where: { list.isWord($0, "from") }), let token = list.token(from + 1) else { return Self.unknown("PREPARE") }
        guard token.kind == .string || token.kind == .nationalString, let sql = list.source.stringValue(token) else {
            return "This connection is read-only, so it can’t prepare a statement from a variable: what it runs can’t be known."
        }
        guard depth < Self.maximumDepth else {
            return "This connection is read-only, so it can’t prepare statements nested this deeply: PuggleDB can’t check them."
        }
        return MySQLSafetyChecker(MySQLTokenList(MySQLSplit(sql, mode: list.source.mode)), depth: depth + 1).check()?.message
    }

    // MARK: Structure

    /// CREATE TEMPORARY TABLE passes (its SELECT must too); every other CREATE is refused.
    private func createRefusal(_ positions: Range<Int>) -> String? {
        guard list.isWord(positions.lowerBound + 1, "temporary") else { return Self.sentence(displayName(positions)) }
        return queryRefusal(positions)
    }

    // MARK: Sentences

    /// How a refused statement is named: its first word, and for CREATE, ALTER, DROP and the like the keywords that say
    /// what it acts on (“CREATE UNIQUE INDEX”, “DROP TABLE”, “LOAD DATA”), leaving out DEFINER, ALGORITHM and SQL
    /// SECURITY clauses and IF [NOT] EXISTS.
    private func displayName(_ positions: Range<Int>) -> String {
        let start = positions.lowerBound
        let end = positions.upperBound
        let first = list.word(start) ?? ""
        var words = [first.uppercased()]
        let extended: Set<String> = [
            "create", "alter", "drop", "rename", "truncate", "analyze", "optimize", "repair", "check", "load", "start", "stop", "reset", "change",
            "flush", "purge", "lock", "release", "install", "uninstall", "cache", "import",
        ]
        guard extended.contains(first) else { return words[0] }
        var position = start + 1
        while position < end, words.count < 4 {
            if list.isWord(position, "definer"), list.isMark(position + 1, "=") {
                // DEFINER = user, with its host.
                position += 3
                while position < end, list.isMark(position, "@") || list.token(position)?.kind == .userVariable || list.isMark(position, "(")
                    || list.isMark(position, ")") {
                    position += list.isMark(position, "@") ? 2 : 1
                }
                continue
            }
            if list.isWord(position, "algorithm"), list.isMark(position + 1, "=") {
                position += 3
                continue
            }
            if list.isWord(position, "sql"), list.isWord(position + 1, "security") {
                position += 3
                continue
            }
            if list.isWord(position, "if") {
                position += list.isWord(position + 1, "not") ? 3 : 2
                continue
            }
            guard let word = list.word(position), MySQLVocabulary.keywords.contains(word), !list.isMark(position + 1, "."),
                  !["on", "to", "from", "for", "as", "with", "where", "into", "set", "local", "low_priority", "concurrent", "before", "after", "like",
                    "using", "values", "select"].contains(word) else { break }
            words.append(word.uppercased())
            position += 1
        }
        return words.joined(separator: " ")
    }

    /// “a” or “an” before a statement’s first word.
    private static func article(_ word: String) -> String {
        guard let first = word.first else { return "a" }
        return "aeiou".contains(first) ? "an" : "a"
    }

    /// “This connection is read-only, so it can’t run UPDATE.”
    static func sentence(_ what: String) -> String {
        "This connection is read-only, so it can’t run \(what)."
    }

    /// SET GLOBAL and SET PERSIST, which change the server’s settings.
    private static func globalSentence(_ what: String) -> String {
        "This connection is read-only, so it can’t change the server’s settings with \(what): change this session’s with SET SESSION instead."
    }

    /// Making transactions read-write.
    private static let readWriteSentence = "This connection is read-only, so it can’t make its transactions read-write."

    private static func unknown(_ text: String) -> String {
        "This connection is read-only, so it can’t run “\(text)”: PuggleDB can’t tell that it only reads."
    }
}
