import Foundation

/// A `SHOW CREATE …` reply: the statement and the settings it was made under, and the edits scripts make to it (no
/// DEFINER, IF NOT EXISTS, OR REPLACE, without secondary indexes).
struct MySQLCreateStatement: Hashable, Sendable {
    /// The statement as the server wrote it, without a closing semicolon.
    var text: String
    /// The `sql_mode` a routine, trigger or event was made under; nil for tables, views and databases.
    var sqlMode: String?
    /// The character set and collation the client used when it was made (`character_set_client`,
    /// `collation_connection`).
    var characterSetClient: String?
    var collationConnection: String?
    /// An event’s time zone.
    var timeZone: String?
    /// What MySQL gave back without its emoji in an index’s or check’s statement PuggleDB writes from the catalog, which has
    /// question marks there, as `SHOW CREATE TABLE` does (`MySQLLostText`): scripts say so above it. Empty for `SHOW CREATE`’s
    /// own statements, whose question marks `MySQLLostText.find` reads.
    var lostText: [MySQLLostText.Part] = []

    /// The statement in a `SHOW CREATE …` result: the column whose name starts with "Create" (or "SQL Original
    /// Statement" for a trigger). Throws a sentence naming `what` when the account may not see it (the column is NULL).
    init(result: RelationalResult, what: String) throws {
        guard let row = result.rows.first else { throw MySQLCatalogError("PuggleDB couldn’t read \(what): the server sent nothing back.") }
        func value(_ predicate: (String) -> Bool) -> String? {
            guard let index = result.columns.firstIndex(where: { predicate($0.name.lowercased()) }), row.indices.contains(index) else { return nil }
            return row[index]
        }
        guard let text = value({ $0.hasPrefix("create ") || $0 == "sql original statement" }) else {
            throw MySQLCatalogError("PuggleDB couldn’t read \(what): the account may not see its definition. Ask for SHOW_ROUTINE (or SHOW VIEW for a view), or the definer’s rights.")
        }
        self.text = Self.withoutSemicolon(text)
        sqlMode = value { $0 == "sql_mode" }
        characterSetClient = value { $0 == "character_set_client" }
        collationConnection = value { $0 == "collation_connection" }
        timeZone = value { $0 == "time_zone" }
    }

    init(text: String, sqlMode: String? = nil, characterSetClient: String? = nil, collationConnection: String? = nil, timeZone: String? = nil) {
        self.text = text
        self.sqlMode = sqlMode
        self.characterSetClient = characterSetClient
        self.collationConnection = collationConnection
        self.timeZone = timeZone
    }

    /// Whether a table’s or view’s statement reads otherwise in some `sql_mode`, or is refused: it holds a backslash, which
    /// `SHOW CREATE` writes as an escape whatever the mode, or a zero date, which NO_ZERO_DATE refuses as a default.
    var dependsOnSQLMode: Bool {
        MySQLQuoting.contains("\\", in: text) || text.contains("'0000-00-00")
    }

    /// Whether a table’s statement gives a TIMESTAMP column a constant default, which `SHOW CREATE` writes, and MySQL reads, in
    /// the session’s time zone.
    var hasTimestampDefault: Bool {
        (tableParts?.definitions ?? []).contains { line in
            guard line.unicodeScalars.first == "`" else { return false }
            let rest = String(line.unicodeScalars[Self.skipQuoted(line, from: line.startIndex)...])
            return rest.uppercased().hasPrefix(" TIMESTAMP") && Self.range(of: " DEFAULT '", outsideQuotesIn: rest) != nil
        }
    }

    // MARK: Reading the header

    /// The words a CREATE statement starts with, up to and including the kind of object: “CREATE ALGORITHM=UNDEFINED
    /// DEFINER=`admin`@`%` SQL SECURITY DEFINER VIEW”, “CREATE DEFINER=`admin`@`%` PROCEDURE”, “CREATE TABLE”. Its end
    /// is where the object’s name begins.
    static let objectWords = ["TABLE", "VIEW", "PROCEDURE", "FUNCTION", "TRIGGER", "EVENT", "DATABASE", "SCHEMA", "SEQUENCE"]

    /// The range of the object kind’s word in the header, skipping quoted accounts (a DEFINER named “view” never counts).
    static func objectWordRange(in text: String) -> Range<String.Index>? {
        let scalars = text.unicodeScalars
        var index = scalars.startIndex
        while index < scalars.endIndex {
            if isQuote(scalars[index]) {
                index = skipQuoted(text, from: index)
            } else if isWordScalar(scalars[index]) {
                let end = scalars[index...].firstIndex { !isWordScalar($0) } ?? scalars.endIndex
                if objectWords.contains(String(scalars[index..<end]).uppercased()) { return index..<end }
                index = end
            } else {
                index = scalars.index(after: index)
            }
        }
        return nil
    }

    /// Whether a scalar is part of a bare word: a letter, a digit, `_`, `$` or anything outside ASCII.
    private static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "_" || scalar == "$" || scalar.value >= 0x80 || ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar)
    }

    /// Whether a scalar opens a quoted name or literal.
    private static func isQuote(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "`" || scalar == "'" || scalar == "\""
    }

    private static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
        scalar == " " || ("\t"..."\r").contains(scalar)
    }

    /// The index just past a quoted name or literal that starts at `start`, doubled quotes and (in strings) backslashes
    /// skipped, a scalar at a time, as the server reads it; the text’s end when it isn’t closed.
    static func skipQuoted(_ text: String, from start: String.Index) -> String.Index {
        quotedEnd(text, from: start) ?? text.endIndex
    }

    /// The index just past a quoted name or literal that starts at `start`; nil when it isn’t closed.
    static func quotedEnd(_ text: String, from start: String.Index) -> String.Index? {
        let scalars = text.unicodeScalars
        let quote = scalars[start]
        var index = scalars.index(after: start)
        while index < scalars.endIndex {
            let scalar = scalars[index]
            index = scalars.index(after: index)
            if scalar == "\\" && quote != "`" {
                if index < scalars.endIndex { index = scalars.index(after: index) }
            } else if scalar == quote {
                guard index < scalars.endIndex, scalars[index] == quote else { return index }
                index = scalars.index(after: index)
            }
        }
        return nil
    }

    /// Where `words` (ASCII, in any case) first come in a text outside its quoted names and literals.
    static func range(of words: String, outsideQuotesIn text: String) -> Range<String.Index>? {
        let scalars = text.unicodeScalars
        let wanted = Array(words.uppercased().unicodeScalars)
        var index = scalars.startIndex
        while index < scalars.endIndex {
            if isQuote(scalars[index]) {
                index = skipQuoted(text, from: index)
                continue
            }
            var end = index
            var matched = 0
            while matched < wanted.count, end < scalars.endIndex, wanted[matched] == uppercased(scalars[end]) {
                matched += 1
                end = scalars.index(after: end)
            }
            if matched == wanted.count { return index..<end }
            index = scalars.index(after: index)
        }
        return nil
    }

    private static func uppercased(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        ("a"..."z").contains(scalar) ? Unicode.Scalar(UInt8(scalar.value - 0x20)) : scalar
    }

    /// The lines of a text, a line break inside a quoted name or literal left in it.
    static func lines(outsideQuotesIn text: String) -> [String] {
        let scalars = text.unicodeScalars
        var lines: [String] = []
        var start = scalars.startIndex
        var index = start
        while index < scalars.endIndex {
            if isQuote(scalars[index]) {
                index = skipQuoted(text, from: index)
            } else if scalars[index] == "\n" {
                lines.append(String(scalars[start..<index]))
                index = scalars.index(after: index)
                start = index
            } else {
                index = scalars.index(after: index)
            }
        }
        lines.append(String(scalars[start...]))
        return lines
    }

    // MARK: Editing

    /// The statement without its `DEFINER=…` clause, so the object is made for whoever runs the script (a different
    /// definer needs SET_USER_ID on Aurora MySQL 3, SET_ANY_DEFINER on 8.4).
    var withoutDefiner: String {
        guard let word = Self.objectWordRange(in: text), let definer = Self.range(of: "DEFINER=", outsideQuotesIn: text), definer.upperBound <= word.lowerBound
        else { return text }
        let scalars = text.unicodeScalars
        var end = definer.upperBound
        // The account: `user`@`host`, 'user'@'host', or CURRENT_USER[()].
        while end < word.lowerBound, !Self.isSpace(scalars[end]) {
            end = Self.isQuote(scalars[end]) ? Self.skipQuoted(text, from: end) : scalars.index(after: end)
        }
        while end < word.lowerBound, Self.isSpace(scalars[end]) { end = scalars.index(after: end) }
        return String(scalars[..<definer.lowerBound]) + String(scalars[end...])
    }

    /// The statement with `IF NOT EXISTS` after its kind of object: for tables, databases and events always, and for
    /// procedures, functions and triggers from 8.0.29 (nil before, or for a view, which takes OR REPLACE instead).
    func ifNotExists(server: MySQLServerInfo?) -> String? {
        guard text.uppercased().hasPrefix("CREATE "), let word = Self.objectWordRange(in: text) else { return nil }
        let kind = text[word].uppercased()
        switch kind {
        case "TABLE", "DATABASE", "SCHEMA", "EVENT": break
        case "PROCEDURE", "FUNCTION", "TRIGGER": guard isMariaDBServer(server) || server?.isAtLeast(8, 0, 29) ?? true else { return nil }
        case "SEQUENCE" where isMariaDBServer(server): break
        default: return nil
        }
        let rest = String(text.unicodeScalars[word.upperBound...])
        if rest.trimmingCharacters(in: .whitespaces).uppercased().hasPrefix("IF NOT EXISTS") { return text }
        return String(text.unicodeScalars[..<word.upperBound]) + " IF NOT EXISTS" + rest
    }

    /// A view’s statement as CREATE OR REPLACE.
    var orReplace: String {
        guard text.uppercased().hasPrefix("CREATE "), !text.uppercased().hasPrefix("CREATE OR REPLACE") else { return text }
        return "CREATE OR REPLACE " + text.dropFirst("CREATE ".count)
    }

    /// A view’s or event’s statement as ALTER: the same text with ALTER for CREATE.
    var asAlter: String {
        guard text.uppercased().hasPrefix("CREATE ") else { return text }
        return "ALTER " + text.dropFirst("CREATE ".count)
    }

    // MARK: Views

    /// A view’s SELECT: what follows `VIEW `name` [(columns)] AS`.
    var viewQuery: String? { viewParts?.query }

    /// The column names a view was given (`VIEW `name` (`a`,`b`) AS`), when it was given any; empty when they’re its query’s
    /// own.
    var viewColumns: [String] { viewParts?.columns ?? [] }

    /// A view’s given column names and its query; nil for text that isn’t a view’s statement.
    private var viewParts: (columns: [String], query: String)? {
        guard let word = Self.objectWordRange(in: text), text[word].uppercased() == "VIEW" else { return nil }
        let scalars = text.unicodeScalars
        var index = word.upperBound
        func skipSpaces() { while index < scalars.endIndex, Self.isSpace(scalars[index]) { index = scalars.index(after: index) } }
        skipSpaces()
        // The name, maybe `database`.`name`, in backticks or (from a session with ANSI_QUOTES) double quotes.
        while index < scalars.endIndex, !Self.isSpace(scalars[index]), scalars[index] != "(" {
            index = Self.isQuote(scalars[index]) ? Self.skipQuoted(text, from: index) : scalars.index(after: index)
        }
        skipSpaces()
        var columns: [String] = []
        if index < scalars.endIndex, scalars[index] == "(" {
            index = scalars.index(after: index)
            while index < scalars.endIndex, scalars[index] != ")" {
                let start = index
                if Self.isQuote(scalars[index]) {
                    index = Self.skipQuoted(text, from: index)
                    columns.append(MySQLQuoting.unquoted(String(scalars[start..<index])))
                } else if Self.isWordScalar(scalars[index]) {
                    index = scalars[index...].firstIndex { !Self.isWordScalar($0) } ?? scalars.endIndex
                    columns.append(String(scalars[start..<index]))
                } else {
                    index = scalars.index(after: index)
                }
            }
            if index < scalars.endIndex { index = scalars.index(after: index) }
            skipSpaces()
        }
        let rest = String(scalars[index...])
        guard rest.uppercased().hasPrefix("AS") else { return nil }
        return (columns, String(rest.unicodeScalars.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// A view’s ALGORITHM: "UNDEFINED", "MERGE" or "TEMPTABLE".
    var viewAlgorithm: String? {
        guard let word = Self.objectWordRange(in: text), let range = Self.range(of: "ALGORITHM=", outsideQuotesIn: text), range.upperBound <= word.lowerBound
        else { return nil }
        let value = text.unicodeScalars[range.upperBound...].prefix(while: Self.isWordScalar)
        return value.isEmpty ? nil : String(value).uppercased()
    }

    // MARK: Tables

    /// A table statement split into its parts: the header (`CREATE TABLE `name` (`), its definitions (one per line, as
    /// `SHOW CREATE TABLE` writes them), the options after the closing parenthesis, and a PARTITION BY clause.
    struct TableParts: Hashable, Sendable {
        var header: String
        var definitions: [String]
        var options: String
        /// The partitioning, without the version comment around it (`PARTITION BY RANGE (…) (…)`); empty without one.
        var partitioning: String
    }

    /// The parts of a `SHOW CREATE TABLE` statement; nil when it isn’t laid out as the server lays one out.
    var tableParts: TableParts? {
        var lines = Self.lines(outsideQuotesIn: text)
        guard let first = lines.first, first.unicodeScalars.last == "(" else { return nil }
        lines.removeFirst()
        guard let closing = lines.firstIndex(where: { $0.unicodeScalars.first == ")" }) else { return nil }
        let definitions = lines[..<closing].map { line -> String in
            let trimmed = line.trimmingCharacters(in: .whitespaces).unicodeScalars
            return trimmed.last == "," ? String(trimmed.dropLast()) : String(trimmed)
        }
        let options = String(lines[closing].unicodeScalars.dropFirst()).trimmingCharacters(in: .whitespaces)
        var partitioning = lines[(closing + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if partitioning.hasPrefix("/*!"), partitioning.hasSuffix("*/") {
            partitioning = String(partitioning.dropFirst(3).dropLast(2))
            partitioning = String(partitioning.drop { $0.isNumber }).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return TableParts(header: first, definitions: definitions, options: options, partitioning: partitioning)
    }

    /// The next AUTO_INCREMENT value a table statement’s options give.
    var autoIncrement: UInt64? {
        guard let options = tableParts?.options, let range = Self.range(of: "AUTO_INCREMENT=", outsideQuotesIn: options) else { return nil }
        return UInt64(String(options.unicodeScalars[range.upperBound...].prefix { ("0"..."9").contains($0) }))
    }

    /// The tablespace a table statement names (`TABLESPACE `ts``), when it isn’t the table’s own file.
    var tablespace: String? {
        guard let options = tableParts?.options, let range = Self.range(of: "TABLESPACE ", outsideQuotesIn: options),
              range.upperBound < options.endIndex, Self.isQuote(options.unicodeScalars[range.upperBound]) else { return nil }
        return MySQLQuoting.unquoted(String(options.unicodeScalars[range.upperBound..<Self.skipQuoted(options, from: range.upperBound)]))
    }

    /// A table statement rebuilt from its parts with some definitions left out (secondary indexes, foreign keys) or
    /// options changed.
    static func table(_ parts: TableParts) -> String {
        var text = parts.header + "\n" + parts.definitions.map { "  " + $0 }.joined(separator: ",\n") + "\n) " + parts.options
        if !parts.partitioning.isEmpty { text += "\n" + parts.partitioning }
        return text
    }

    /// Whether a table definition line is a secondary index (not the primary key, a unique key or a constraint).
    static func isSecondaryIndex(_ line: String) -> Bool {
        let upper = line.uppercased()
        return upper.hasPrefix("KEY ") || upper.hasPrefix("FULLTEXT KEY ") || upper.hasPrefix("SPATIAL KEY ") || upper.hasPrefix("INDEX ")
            || upper.hasPrefix("VECTOR KEY ")
    }

    /// Whether a table definition line is a foreign key.
    static func isForeignKey(_ line: String) -> Bool {
        line.uppercased().hasPrefix("CONSTRAINT ") && range(of: " FOREIGN KEY ", outsideQuotesIn: line) != nil
    }

    // MARK: Table definitions

    /// What a table statement writes for each column after its name (` varchar(40) DEFAULT 0x6120F09F9982`), by the column’s
    /// name: its UTF-8, as MySQL keeps canonically equivalent names apart. Names are in backticks, or in double quotes from a
    /// session with ANSI_QUOTES.
    var columnLines: [[UInt8]: String] {
        var lines: [[UInt8]: String] = [:]
        for line in tableParts?.definitions ?? [] {
            guard let (name, rest) = Self.leadingName(line) else { continue }
            lines[Array(name.utf8)] = rest
        }
        return lines
    }

    /// Each CHECK constraint’s condition as a table statement writes it inside `CHECK (…)`, by the constraint’s name (UTF-8).
    var checkConditions: [[UInt8]: String] {
        var conditions: [[UInt8]: String] = [:]
        for line in tableParts?.definitions ?? [] where line.uppercased().hasPrefix("CONSTRAINT ") {
            guard let (name, rest) = Self.leadingName(String(line.unicodeScalars.dropFirst("CONSTRAINT ".count))),
                  let condition = Self.parenthesized(after: " CHECK ", in: rest) else { continue }
            conditions[Array(name.utf8)] = condition
        }
        return conditions
    }

    /// The CHECK conditions as `checkConditions` reads them, and on MariaDB also those written on a column
    /// (`` `qty` int(11) CHECK (`qty` > 0) ``), which MariaDB names after the column.
    func checkConditions(server: MySQLServerInfo?) -> [[UInt8]: String] {
        var conditions = checkConditions
        guard isMariaDBServer(server) else { return conditions }
        for line in tableParts?.definitions ?? [] {
            guard let (name, rest) = Self.leadingName(line), conditions[Array(name.utf8)] == nil,
                  let condition = Self.parenthesized(after: " CHECK ", in: rest) else { continue }
            conditions[Array(name.utf8)] = condition
        }
        return conditions
    }

    /// Each index’s parts as a table statement writes them between its parentheses (`` `a`(10) ``, `(lower(`b`)) DESC`), by
    /// the index’s name (UTF-8); the primary key’s is "PRIMARY".
    var indexParts: [[UInt8]: [String]] {
        var parts: [[UInt8]: [String]] = [:]
        for line in tableParts?.definitions ?? [] {
            let upper = line.uppercased()
            var name = "PRIMARY"
            var rest: String
            if upper.hasPrefix("PRIMARY KEY ") {
                rest = String(line.unicodeScalars.dropFirst("PRIMARY KEY ".count))
            } else if let words = ["KEY ", "UNIQUE KEY ", "FULLTEXT KEY ", "SPATIAL KEY "].first(where: { upper.hasPrefix($0) }),
                      let named = Self.leadingName(String(line.unicodeScalars.dropFirst(words.count))) {
                (name, rest) = named
            } else {
                continue
            }
            guard let list = Self.group(in: rest, from: rest.startIndex) else { continue }
            parts[Array(name.utf8)] = Self.topLevelParts(list)
        }
        return parts
    }

    /// The quoted name a definition line starts with, and what follows it; nil when it doesn’t start with one.
    static func leadingName(_ line: String) -> (name: String, rest: String)? {
        let scalars = line.unicodeScalars
        guard let first = scalars.first, first == "`" || first == "\"" else { return nil }
        let end = skipQuoted(line, from: scalars.startIndex)
        return (MySQLQuoting.unquoted(String(scalars[..<end])), String(scalars[end...]))
    }

    /// What a definition line holds in the parentheses that follow `words` (ASCII, outside quotes): the expression of
    /// `DEFAULT (…)`, `GENERATED ALWAYS AS (…)` or `CHECK (…)`; nil when no parenthesis follows them.
    static func parenthesized(after words: String, in line: String) -> String? {
        guard let range = range(of: words, outsideQuotesIn: line) else { return nil }
        return group(in: line, from: range.upperBound)
    }

    /// The text inside the parenthesized group that starts at `start` (after spaces), quotes and inner groups skipped; nil
    /// when none starts there, or it isn’t closed.
    static func group(in text: String, from start: String.Index) -> String? {
        let scalars = text.unicodeScalars
        var index = start
        while index < scalars.endIndex, isSpace(scalars[index]) { index = scalars.index(after: index) }
        guard index < scalars.endIndex, scalars[index] == "(" else { return nil }
        let inside = scalars.index(after: index)
        var depth = 0
        while index < scalars.endIndex {
            let scalar = scalars[index]
            if isQuote(scalar) {
                index = skipQuoted(text, from: index)
                continue
            }
            if scalar == "(" {
                depth += 1
            } else if scalar == ")" {
                depth -= 1
                if depth == 0 { return String(scalars[inside..<index]) }
            }
            index = scalars.index(after: index)
        }
        return nil
    }

    /// A list split at its commas outside quotes and parentheses, each part without the spaces around it.
    static func topLevelParts(_ list: String) -> [String] {
        let scalars = list.unicodeScalars
        var parts: [String] = []
        var start = scalars.startIndex
        var index = start
        var depth = 0
        while index < scalars.endIndex {
            let scalar = scalars[index]
            if isQuote(scalar) {
                index = skipQuoted(list, from: index)
                continue
            }
            if scalar == "(" {
                depth += 1
            } else if scalar == ")" {
                depth -= 1
            } else if scalar == ",", depth == 0 {
                parts.append(String(scalars[start..<index]))
                start = scalars.index(after: index)
            }
            index = scalars.index(after: index)
        }
        parts.append(String(scalars[start...]))
        return parts.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// The bytes of a default a column line writes in hexadecimal (`DEFAULT 0x6120F09F9982`), as `SHOW CREATE TABLE` writes a
    /// text, ENUM or SET default that utf8mb3 can’t hold; nil for any other default.
    static func hexadecimalDefault(in line: String) -> [UInt8]? {
        guard let range = range(of: " DEFAULT 0X", outsideQuotesIn: line) else { return nil }
        let digits = Array(line.unicodeScalars[range.upperBound...].prefix { $0.properties.isASCIIHexDigit })
        guard !digits.isEmpty, digits.count.isMultiple(of: 2) else { return nil }
        return stride(from: 0, to: digits.count, by: 2).compactMap { UInt8(String(String.UnicodeScalarView(digits[$0...$0 + 1])), radix: 16) }
    }

    // MARK: Compound bodies

    /// A statement without the white space around it and one closing semicolon.
    static func withoutSemicolon(_ statement: String) -> String {
        let trimmed = statement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.unicodeScalars.last == ";" else { return trimmed }
        return String(trimmed.unicodeScalars.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The statement as a script writes it: with a semicolon, or between DELIMITER lines when its body holds semicolons
    /// (a BEGIN … END block), so it runs as one statement anywhere. The delimiter is one the statement doesn’t hold, after the
    /// first of these a script’s splitter reads it after: nothing, a line break (for a comment at the statement’s end), or a
    /// quote in a comment (for a string that only ends where the routine’s own NO_BACKSLASH_ESCAPES ends it).
    static func scripted(_ statement: String) -> String {
        let text = withoutSemicolon(statement)
        guard MySQLQuoting.contains(";", in: text) else { return text + ";" }
        // `$$` after a `$` (a `$tag$` that ends a routine’s code) would be read a character early.
        func holds(_ delimiter: String) -> Bool {
            text.range(of: delimiter, options: .literal) != nil || (delimiter == "$$" && text.unicodeScalars.last == "$")
        }
        var delimiter = ["//", "$$", ";;", "@@"].first { !holds($0) } ?? "///"
        while holds(delimiter) { delimiter += "/" }
        let opening = "DELIMITER " + delimiter + "\n" + text
        for ending in ["", "\n", " /*'*/\n", " /*\"*/\n", " /*`*/\n"] {
            let script = opening + ending + delimiter + "\nDELIMITER ;"
            let split = MySQLSplit(script)
            guard split.statements.count == 1, let terminator = split.statements[0].terminator, split.finalDelimiter == ";" else { continue }
            if split.source.tokens[terminator].range.location == (opening + ending).utf16.count { return script }
        }
        return opening + "\n" + delimiter + "\nDELIMITER ;"
    }
}
