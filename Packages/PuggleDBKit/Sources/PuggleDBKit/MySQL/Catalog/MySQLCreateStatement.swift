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

    // MARK: Reading the header

    /// The words a CREATE statement starts with, up to and including the kind of object: “CREATE ALGORITHM=UNDEFINED
    /// DEFINER=`admin`@`%` SQL SECURITY DEFINER VIEW”, “CREATE DEFINER=`admin`@`%` PROCEDURE”, “CREATE TABLE”. Its end
    /// is where the object’s name begins.
    static let objectWords = ["TABLE", "VIEW", "PROCEDURE", "FUNCTION", "TRIGGER", "EVENT", "DATABASE", "SCHEMA"]

    /// The range of the object kind’s word in the header, skipping quoted accounts (a DEFINER named “view” never counts).
    static func objectWordRange(in text: String) -> Range<String.Index>? {
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if character == "`" || character == "'" || character == "\"" {
                index = skipQuoted(text, from: index)
                continue
            }
            if character.isLetter, index == text.startIndex || !(text[text.index(before: index)].isLetter || text[text.index(before: index)] == "_") {
                let word = text[index...].prefix { $0.isLetter || $0 == "_" }
                if objectWords.contains(word.uppercased()) { return index..<text.index(index, offsetBy: word.count) }
                index = text.index(index, offsetBy: word.count)
                continue
            }
            index = text.index(after: index)
        }
        return nil
    }

    /// The index just past a quoted name or literal that starts at `start`, doubled quotes and (in strings) backslashes
    /// skipped.
    static func skipQuoted(_ text: String, from start: String.Index) -> String.Index {
        let quote = text[start]
        var index = text.index(after: start)
        while index < text.endIndex {
            let character = text[index]
            if character == "\\" && quote != "`" {
                index = text.index(after: index)
                if index < text.endIndex { index = text.index(after: index) }
                continue
            }
            if character == quote {
                let next = text.index(after: index)
                if next < text.endIndex && text[next] == quote {
                    index = text.index(after: next)
                    continue
                }
                return next
            }
            index = text.index(after: index)
        }
        return text.endIndex
    }

    // MARK: Editing

    /// The statement without its `DEFINER=…` clause, so the object is made for whoever runs the script (a different
    /// definer needs SET_USER_ID on Aurora MySQL 3, SET_ANY_DEFINER on 8.4).
    var withoutDefiner: String {
        guard let word = Self.objectWordRange(in: text) else { return text }
        let header = text[..<word.lowerBound]
        guard let definer = header.range(of: "DEFINER=", options: .caseInsensitive) else { return text }
        var end = definer.upperBound
        // The account: `user`@`host`, 'user'@'host', or CURRENT_USER[()].
        while end < header.endIndex, !header[end].isWhitespace {
            if header[end] == "`" || header[end] == "'" || header[end] == "\"" {
                end = Self.skipQuoted(text, from: end)
            } else {
                end = text.index(after: end)
            }
        }
        while end < header.endIndex, header[end].isWhitespace { end = text.index(after: end) }
        return String(text[..<definer.lowerBound]) + String(text[end...])
    }

    /// The statement with `IF NOT EXISTS` after its kind of object: for tables, databases and events always, and for
    /// procedures, functions and triggers from 8.0.29 (nil before, or for a view, which takes OR REPLACE instead).
    func ifNotExists(server: MySQLServerInfo?) -> String? {
        guard text.uppercased().hasPrefix("CREATE "), let word = Self.objectWordRange(in: text) else { return nil }
        let kind = text[word].uppercased()
        switch kind {
        case "TABLE", "DATABASE", "SCHEMA", "EVENT": break
        case "PROCEDURE", "FUNCTION", "TRIGGER": guard server?.isAtLeast(8, 0, 29) ?? true else { return nil }
        default: return nil
        }
        let rest = text[word.upperBound...]
        if rest.trimmingCharacters(in: .whitespaces).uppercased().hasPrefix("IF NOT EXISTS") { return text }
        return String(text[..<word.upperBound]) + " IF NOT EXISTS" + rest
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
    var viewQuery: String? {
        guard let word = Self.objectWordRange(in: text), text[word].uppercased() == "VIEW" else { return nil }
        var index = word.upperBound
        func skipSpaces() { while index < text.endIndex, text[index].isWhitespace { index = text.index(after: index) } }
        skipSpaces()
        // The name, maybe `database`.`name`.
        while index < text.endIndex, !text[index].isWhitespace, text[index] != "(" {
            index = text[index] == "`" ? Self.skipQuoted(text, from: index) : text.index(after: index)
        }
        skipSpaces()
        if index < text.endIndex, text[index] == "(" {
            var depth = 0
            while index < text.endIndex {
                if text[index] == "`" {
                    index = Self.skipQuoted(text, from: index)
                    continue
                }
                if text[index] == "(" { depth += 1 }
                if text[index] == ")" {
                    depth -= 1
                    if depth == 0 {
                        index = text.index(after: index)
                        break
                    }
                }
                index = text.index(after: index)
            }
            skipSpaces()
        }
        guard text[index...].uppercased().hasPrefix("AS"), text.index(index, offsetBy: 2, limitedBy: text.endIndex) != nil else { return nil }
        return text[text.index(index, offsetBy: 2)...].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A view’s ALGORITHM: "UNDEFINED", "MERGE" or "TEMPTABLE".
    var viewAlgorithm: String? {
        guard let range = text.range(of: "ALGORITHM=", options: .caseInsensitive) else { return nil }
        let word = text[range.upperBound...].prefix { $0.isLetter }
        return word.isEmpty ? nil : word.uppercased()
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
        var lines = text.components(separatedBy: "\n")
        guard let first = lines.first, first.hasSuffix("(") else { return nil }
        lines.removeFirst()
        guard let closing = lines.firstIndex(where: { $0.hasPrefix(")") }) else { return nil }
        let definitions = lines[..<closing].map { line -> String in
            var trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasSuffix(",") { trimmed.removeLast() }
            return trimmed
        }
        let options = String(lines[closing].dropFirst()).trimmingCharacters(in: .whitespaces)
        var partitioning = lines[(closing + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if partitioning.hasPrefix("/*!"), partitioning.hasSuffix("*/") {
            partitioning = String(partitioning.dropFirst(3).dropLast(2))
            partitioning = String(partitioning.drop { $0.isNumber }).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return TableParts(header: first, definitions: definitions, options: options, partitioning: partitioning)
    }

    /// The next AUTO_INCREMENT value a table statement’s options give.
    var autoIncrement: UInt64? {
        guard let options = tableParts?.options, let range = options.range(of: "AUTO_INCREMENT=", options: .caseInsensitive) else { return nil }
        return UInt64(options[range.upperBound...].prefix(while: \.isNumber))
    }

    /// The tablespace a table statement names (`TABLESPACE `ts``), when it isn’t the table’s own file.
    var tablespace: String? {
        guard let options = tableParts?.options, let range = options.range(of: "TABLESPACE `", options: .caseInsensitive) else { return nil }
        let start = options.index(before: range.upperBound)
        let end = Self.skipQuoted(options, from: start)
        let quoted = options[start..<end]
        guard quoted.count >= 2 else { return nil }
        return String(quoted.dropFirst().dropLast()).replacingOccurrences(of: "``", with: "`")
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
    }

    /// Whether a table definition line is a foreign key.
    static func isForeignKey(_ line: String) -> Bool {
        let upper = line.uppercased()
        return upper.hasPrefix("CONSTRAINT ") && upper.contains(" FOREIGN KEY ")
    }

    // MARK: Compound bodies

    /// A statement without the white space around it and one closing semicolon.
    static func withoutSemicolon(_ statement: String) -> String {
        let trimmed = statement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix(";") else { return trimmed }
        return String(trimmed.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The statement as a script writes it: with a semicolon, or between DELIMITER lines when its body holds semicolons
    /// (a BEGIN … END block), so it runs as one statement anywhere.
    static func scripted(_ statement: String) -> String {
        let text = withoutSemicolon(statement)
        guard text.contains(";") else { return text + ";" }
        let delimiter = ["//", "$$", ";;", "@@"].first { !text.contains($0) } ?? "//"
        let lastLine = text.components(separatedBy: "\n").last ?? ""
        let ending = lastLine.contains("--") || lastLine.contains("#") || lastLine.contains("/*") ? "\n" + delimiter : delimiter
        return "DELIMITER " + delimiter + "\n" + text + ending + "\nDELIMITER ;"
    }
}

