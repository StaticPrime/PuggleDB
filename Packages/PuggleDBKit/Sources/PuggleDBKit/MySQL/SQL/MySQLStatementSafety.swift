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
/// - SET of the session’s own state (`SET @total = …`, `SET SESSION sql_mode = …`, `SET NAMES utf8mb4`, `SET ROLE …`,
///   `SET TRANSACTION ISOLATION LEVEL …`), but not SET GLOBAL or SET PERSIST, SET PASSWORD, SET DEFAULT ROLE, anything
///   that makes the session’s transactions read-write, a character set PuggleDB’s text wouldn’t be read in as it’s
///   written, or what the server writes to its logs (`gtid_next`, `sql_log_bin`, `binlog_format`…);
/// - transactions (START TRANSACTION but not `READ WRITE`, BEGIN, COMMIT, ROLLBACK, SAVEPOINT, RELEASE SAVEPOINT),
///   UNLOCK TABLES, PREPARE of a statement written out that passes (not of a variable’s text), EXECUTE and
///   DEALLOCATE PREPARE;
/// - temporary tables: CREATE TEMPORARY TABLE (filled from a SELECT that passes) and DROP TEMPORARY TABLE;
/// - CALL of `readOnlyProcedures` only.
///
/// Everything else is refused with a sentence: INSERT, UPDATE, DELETE, REPLACE and LOAD DATA, CREATE, ALTER, DROP,
/// RENAME and TRUNCATE, GRANT and REVOKE, ANALYZE, OPTIMIZE and REPAIR TABLE, LOCK, KILL, FLUSH, RESET, PURGE,
/// replication and XA statements (but XA RECOVER), CALL of any other procedure, and any statement PuggleDB doesn’t
/// recognize.
///
/// A statement passes only when it only reads however the server may read its text: with the text of its `/*! … */`
/// comments and without it, since a server runs or skips it by its version; and, when it holds a backslash, with the
/// backslash an escape and not, and with `"…"` a string and a name, since a statement sent before may have changed the
/// session’s `sql_mode`. Text is read exactly as the server reads it (`MySQLServerReading`).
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

    /// The same for a server that may be MariaDB, which runs the text of `/*M!` comments as code.
    public static func refusal(forStatement sql: String, sqlMode: String, isMariaDB: Bool) -> String? {
        check(sql, sqlMode: sqlMode, isMariaDB: isMariaDB)?.message
    }

    /// The first statement of the SQL (a statement, or a script with `DELIMITER` commands) a read-only connection
    /// refuses, with the sentence that says why and its range; nil when every statement only reads, both as PuggleDB splits
    /// the SQL into the statements it sends and as the server reads the SQL sent as it is.
    public static func check(_ sql: String, sqlMode: String = "", isMariaDB: Bool = false) -> Refusal? {
        var mode = MySQLSyntaxMode(sqlMode: sqlMode)
        mode.isMariaDB = isMariaDB
        let split = MySQLSplit(sql, mode: mode)
        let units = split.source.units
        let whole = NSRange(location: 0, length: units.count)
        for span in split.statements {
            let text = Array(units[span.range.location..<NSMaxRange(span.range)])
            if let message = MySQLStatementReading.refusal(text, mode: mode, depth: 0) { return Refusal(message: message, range: span.range) }
        }
        // A client command in it is an error to the server, and the statements around it go on their own.
        if split.statements.map(\.range) == [whole] || split.source.tokens.contains(where: { $0.kind == .directive }) { return nil }
        return MySQLStatementReading.refusal(units, mode: mode, depth: 0).map { Refusal(message: $0, range: whole) }
    }

    /// The procedures known to only read, which a read-only connection may CALL (in lower case, with their schema; always
    /// written with their schema, in lower case as MySQL has it, and their name in any case, quoted or not): the `sys`
    /// schema’s procedures that show the Performance Schema’s setup and summaries, `sys.table_exists`, and Amazon RDS’s
    /// `mysql.rds_show_configuration`. Every other procedure is refused, since what it does can’t be known.
    public static let readOnlyProcedures: Set<String> = [
        "sys.ps_setup_show_disabled", "sys.ps_setup_show_disabled_consumers", "sys.ps_setup_show_disabled_instruments",
        "sys.ps_setup_show_enabled", "sys.ps_setup_show_enabled_consumers", "sys.ps_setup_show_enabled_instruments",
        "sys.ps_statement_avg_latency_histogram", "sys.table_exists", "mysql.rds_show_configuration",
    ]
}

// MARK: Readings

/// One way the server may read a statement PuggleDB sends it: the `sql_mode` in effect by then, and which version
/// comments’ text it runs.
struct MySQLStatementReading: Sendable {
    var mode: MySQLSyntaxMode
    var server: MySQLServerReading
    /// What makes the server read it this way, as a sentence for a refusal; nil for the way the session read text when it
    /// connected, every version comment run.
    var cause: String?

    /// The most versions of version comments in one statement PuggleDB follows.
    private static let maximumVersions = 8

    /// The sentence that refuses a statement’s text, as it’s sent, when one of the ways the server may read it does more
    /// than read; nil when it only reads in every one. Text that’s itself read in an unexpected way (a prepared statement’s)
    /// isn’t `isExpected`.
    static func refusal(_ units: [UInt16], mode: MySQLSyntaxMode, depth: Int, isExpected: Bool = true) -> String? {
        guard let readings = all(of: units, mode: mode) else {
            return "This connection is read-only, so it can’t run a statement with so many versions of /*! … */ comments: PuggleDB can’t tell that it only reads."
        }
        for reading in readings {
            let list = MySQLTokenList(MySQLSplit(units: units, mode: reading.mode, reading: reading.server))
            guard let message = MySQLSafetyChecker(list, depth: depth, isExpected: isExpected && reading.cause == nil).refusal() else { continue }
            return reading.cause.map { message + " " + $0 } ?? message
        }
        return nil
    }

    /// Every way the server may read a text, the expected one first; nil when there are too many to check.
    private static func all(of units: [UInt16], mode: MySQLSyntaxMode) -> [MySQLStatementReading]? {
        var modes: [(mode: MySQLSyntaxMode, cause: String?)] = [(mode, nil)]
        if units.contains(0x5C) {
            let others = [MySQLSyntaxMode(), MySQLSyntaxMode(ansiQuotes: true), MySQLSyntaxMode(backslashEscapes: false, ansiQuotes: mode.ansiQuotes)].map {
                var other = $0
                other.isMariaDB = mode.isMariaDB
                return other
            }
            modes += others.filter { $0 != mode }.map { ($0, cause(of: $0)) }
        }
        let versions = MySQLLexer.versions(in: units, readsSix: true, mariaDB: mode.isMariaDB)
        let fiveDigitVersions = MySQLLexer.versions(in: units, readsSix: false, mariaDB: mode.isMariaDB)
        guard versions.count <= maximumVersions, fiveDigitVersions.count <= maximumVersions else { return nil }
        var servers: [(reading: MySQLServerReading, cause: String?)] = [(MySQLServerReading(), nil)]
        servers += versions.sorted().map { (MySQLServerReading(skippedVersion: $0), skipping($0)) }
        if fiveDigitVersions != versions {
            servers.append((MySQLServerReading(readsSixDigitVersions: false), "MySQL 8.0 reads five digits of a /*! comment’s version."))
            servers += fiveDigitVersions.sorted().map { (MySQLServerReading(skippedVersion: $0, readsSixDigitVersions: false), skipping($0)) }
        }
        return servers.flatMap { server in
            modes.map { mode in
                let causes = [server.cause, mode.cause].compactMap { $0 }
                return MySQLStatementReading(mode: mode.mode, server: server.reading, cause: causes.isEmpty ? nil : causes.joined(separator: " "))
            }
        }
    }

    private static func skipping(_ version: Int) -> String {
        "A server older than its /*!\(version) comment skips that comment’s text."
    }

    private static func cause(of mode: MySQLSyntaxMode) -> String {
        if !mode.backslashEscapes { return "A session with NO_BACKSLASH_ESCAPES in its sql_mode reads a backslash as plain text." }
        return mode.ansiQuotes ? "A session with ANSI_QUOTES in its sql_mode reads “\"…\"” as a name."
            : "A session without NO_BACKSLASH_ESCAPES in its sql_mode reads a backslash as an escape."
    }
}

// MARK: Checking

/// Checks a statement for a read-only connection, as read one way: the work behind `MySQLStatementSafety`.
struct MySQLSafetyChecker {
    private let list: MySQLTokenList
    /// How many prepared statements’ texts deep this check is.
    private let depth: Int
    /// The text is read as the session read text when it connected. In the other readings, what isn’t SQL at all is the
    /// server’s to refuse, and only what’s known to do more than read counts.
    private let isExpected: Bool

    /// The most prepared statements’ texts inside one another PuggleDB follows.
    private static let maximumDepth = 2

    init(_ list: MySQLTokenList, depth: Int, isExpected: Bool) {
        self.list = list
        self.depth = depth
        self.isExpected = isExpected
    }

    /// Why the statement is refused, or nil. PuggleDB sends statements one at a time, so the server runs only the first in
    /// the text, and none when more comes after its semicolon.
    func refusal() -> String? {
        list.statements.first { !$0.isEmpty }.flatMap { refusal($0) }
    }

    // MARK: Statements

    private func refusal(_ positions: Range<Int>) -> String? {
        var start = positions.lowerBound
        let end = positions.upperBound
        // `(SELECT …) UNION (SELECT …)`.
        while start < end, list.isMark(start, "(") { start += 1 }
        guard start < end else { return unsure("(") }
        guard let keyword = list.word(start) else { return unsure(list.text(start..<(start + 1))) }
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
            return list.isMark(main, "(") ? queryRefusal(positions) : unsure("WITH")
        }
        switch word {
        case "select", "table", "values": return queryRefusal(positions)
        case "update", "delete", "insert", "replace": return Self.sentence(word.uppercased())
        default: return unsure(list.text(main..<(main + 1)))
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
            return unsure("EXPLAIN ANALYZE")
        }
    }

    // MARK: Session state

    /// SET of the session’s own state passes; SET GLOBAL and PERSIST, SET PASSWORD, SET DEFAULT ROLE, SET RESOURCE GROUP
    /// for other threads, making transactions read-write, a character set PuggleDB’s text isn’t written in, and what the
    /// server writes to its logs are refused.
    private func setRefusal(_ positions: Range<Int>) -> String? {
        let start = positions.lowerBound + 1
        let end = positions.upperBound
        switch list.word(start) {
        case "password":
            return Self.sentence("SET PASSWORD")
        case "default" where list.isWord(start + 1, "role"):
            return Self.sentence("SET DEFAULT ROLE")
        case "role":
            return nil
        case "resource":
            return (start..<max(start, end)).contains { list.isWord($0, "for") } ? Self.sentence("SET RESOURCE GROUP … FOR") : nil
        default:
            break
        }
        // `SET [SESSION | LOCAL] TRANSACTION …`, whose own comma separates its characteristics.
        let hasScope = list.isWord(start, "session") || list.isWord(start, "local")
        if list.isWord(hasScope ? start + 1 : start, "transaction") { return readWriteRefusal(positions) }
        // Each assignment, split at the commas between them.
        var itemStart = start
        var depth = 0
        var position = start
        while position <= end {
            if position < end {
                if list.isMark(position, "(") { depth += 1 } else if list.isMark(position, ")") { depth -= 1 }
            }
            if position == end || (depth == 0 && list.isMark(position, ",")) {
                if itemStart < position, let message = itemRefusal(itemStart..<position) { return message }
                itemStart = position + 1
            }
            position += 1
        }
        return nil
    }

    /// One item of a SET: `NAMES` and `CHARACTER SET` with their character set, a user variable, or a system variable with
    /// its scope before it (`GLOBAL max_connections`) or in it (`@@global.max_connections`, whose dot may have spaces around
    /// it and whose name may be quoted).
    private func itemRefusal(_ positions: Range<Int>) -> String? {
        var position = positions.lowerBound
        switch list.word(position) {
        case "global": return Self.globalSentence("SET GLOBAL")
        case "persist", "persist_only": return Self.globalSentence("SET PERSIST")
        case "names", "charset": return characterSetRefusal(position + 1, limit: positions.upperBound)
        case "character", "char":
            if list.isWord(position + 1, "set") { return characterSetRefusal(position + 2, limit: positions.upperBound) }
        case "session", "local": position += 1
        default: break
        }
        guard position < positions.upperBound, let token = list.token(position) else { return unsure(list.text(positions)) }
        var parts: [String] = []
        switch token.kind {
        case .userVariable:
            return nil
        case .systemVariable:
            let name = list.source.text(of: token).dropFirst(2)
            parts = name.hasPrefix("`") ? [MySQLQuoting.unquoted(String(name))] : name.split(separator: ".").map(String.init)
        default:
            guard let name = list.name(position) else { return unsure(list.text(positions)) }
            parts = [name]
        }
        position += 1
        while list.isMark(position, "."), position + 1 < positions.upperBound, let name = list.name(position + 1) {
            parts.append(name)
            position += 2
        }
        // The server compares variables’ names without their accents, so only ASCII ones can be told apart.
        guard parts.allSatisfy({ $0.unicodeScalars.allSatisfy(\.isASCII) }) else { return Self.unknown("SET " + list.text(positions)) }
        let scope = parts.count > 1 ? parts[0].lowercased() : ""
        if scope == "global" { return Self.globalSentence("SET GLOBAL") }
        if scope.hasPrefix("persist") { return Self.globalSentence("SET PERSIST") }
        if list.isMark(position, "=") || list.isMark(position, ":=") { position += 1 }
        let name = parts.last?.lowercased() ?? ""
        switch name {
        case "transaction_read_only", "tx_read_only":
            let value = list.token(position).map { list.source.stringValue($0) ?? list.source.text(of: $0) }?.lowercased() ?? ""
            return ["on", "1", "true"].contains(value) && position + 1 == positions.upperBound ? nil : Self.readWriteSentence
        case "character_set_client":
            return characterSetRefusal(position, limit: positions.upperBound)
        default:
            return Self.reachesServerLogs(name)
                ? "This connection is read-only, so it can’t set \(name): it changes what the server writes to its logs, not only this session." : nil
        }
    }

    /// Whether setting a session’s variable (in lower case) reaches past the session, to what the server writes in its
    /// binary log (a transaction’s GTID, under which a commit that changed nothing is written too; what’s left out of the
    /// log, or written in another session’s name or another time’s), its general log, or a debugging server’s trace files.
    private static func reachesServerLogs(_ name: String) -> Bool {
        ["gtid_", "binlog_", "pseudo_"].contains(where: name.hasPrefix)
            || ["sql_log_bin", "sql_log_off", "original_commit_timestamp", "original_server_version", "immediate_server_version", "rbr_exec_mode", "debug",
                "debug_sync"].contains(name)
    }

    /// The character sets a session’s statements may be in for the server to read them as PuggleDB writes them: UTF-8’s. In
    /// any other, a byte of one of their characters may be a quote, a backslash or a space of its own.
    private static let readableCharacterSets: Set<String> = ["utf8mb4", "utf8mb3", "utf8"]

    /// Why a session’s statements can’t be read in the character set at `position`, which must be named there; nil when they
    /// can.
    private func characterSetRefusal(_ position: Int, limit: Int) -> String? {
        guard position < limit, let token = list.token(position) else { return unsure("SET NAMES") }
        let name = list.source.stringValue(token) ?? list.name(position) ?? list.source.text(of: token)
        if Self.readableCharacterSets.contains(name.lowercased()) { return nil }
        return "This connection is read-only, so it can’t have its statements read in the character set \(name): PuggleDB couldn’t tell what they run."
    }

    /// Making transactions read-write, anywhere in a SET TRANSACTION or START TRANSACTION.
    private func readWriteRefusal(_ positions: Range<Int>) -> String? {
        positions.contains { list.isWord($0, "read") && list.isWord($0 + 1, "write") } ? Self.readWriteSentence : nil
    }

    /// START TRANSACTION passes, but not `READ WRITE`; START REPLICA and the like are refused.
    private func startRefusal(_ positions: Range<Int>) -> String? {
        list.isWord(positions.lowerBound + 1, "transaction") ? readWriteRefusal(positions) : Self.sentence(displayName(positions))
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
        // Databases’ names are told apart by case on most servers, and routines’ never.
        if parts.count == 2, MySQLStatementSafety.readOnlyProcedures.contains(parts[0] + "." + parts[1].lowercased()) { return nil }
        return "This connection is read-only, so it can’t run the procedure \(name): only the procedures known to only read, like sys.ps_setup_show_enabled, "
            + "run on it."
    }

    /// `PREPARE name FROM '…'` passes when the statement in the string does; from a variable, what it runs can’t be
    /// known.
    private func prepareRefusal(_ positions: Range<Int>) -> String? {
        guard let from = positions.first(where: { list.isWord($0, "from") }), let token = list.token(from + 1) else { return unsure("PREPARE") }
        // Double quotes hold a statement too, unless the session’s ANSI_QUOTES makes them a name’s (an error here).
        let isDoubleQuoted = token.kind == .quotedName && list.source.text(of: token).hasPrefix("\"")
        guard let sql = list.source.stringValue(token) ?? (isDoubleQuoted ? list.name(from + 1) : nil) else {
            return "This connection is read-only, so it can’t prepare a statement from a variable: what it runs can’t be known."
        }
        guard depth < Self.maximumDepth else {
            return "This connection is read-only, so it can’t prepare statements nested this deeply: PuggleDB can’t check them."
        }
        return MySQLStatementReading.refusal(Array(sql.utf16), mode: list.source.mode, depth: depth + 1, isExpected: isExpected)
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

    /// What PuggleDB can’t tell only reads, in the reading it expects.
    private func unsure(_ text: String) -> String? {
        isExpected ? Self.unknown(text) : nil
    }
}
