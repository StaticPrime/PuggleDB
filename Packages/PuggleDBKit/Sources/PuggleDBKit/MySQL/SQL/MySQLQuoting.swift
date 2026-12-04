import Foundation

/// MySQL’s quoting and escaping of names, strings, LIKE patterns and JSON paths, one Unicode scalar at a time, as the
/// server reads them.
///
/// Swift compares whole characters: a quote with a combining mark after it (or after a character that joins the next
/// one) is one character with it, and isn’t equal to the quote. Code that compares characters, or calls
/// `replacingOccurrences`, leaves such a quote undoubled, and the server, which sees the quote and the mark apart, ends
/// the name or the string there. Everything that writes a name or a value into MySQL text goes through here.
public enum MySQLQuoting {
    // MARK: Names

    /// `` `name` ``, any backtick in it doubled: safe in any statement, whatever `sql_mode` says.
    public static func name(_ name: String) -> String {
        "`" + doubling("`", in: name) + "`"
    }

    /// `` `database`.`name` ``, or `` `name` `` alone when the database is empty.
    public static func name(_ name: String, in database: String) -> String {
        database.isEmpty ? self.name(name) : self.name(database) + "." + self.name(name)
    }

    /// What a quoted name or text stands for: without its quotes (the first scalar, and the same one at the end while
    /// `isClosed`), each doubled quote made one. Backslashes are plain text, as in a name.
    public static func unquoted(_ written: String, isClosed: Bool = true) -> String {
        var scalars = Array(written.unicodeScalars)
        guard let quote = scalars.first else { return "" }
        scalars.removeFirst()
        if isClosed, scalars.last == quote { scalars.removeLast() }
        return undoubled(quote, in: scalars)
    }

    /// Why MySQL can’t keep a name as it’s given, in a sentence; nil when it can. Its names hold no characters past U+FFFF: it
    /// puts a question mark in the place of each, with only a warning, so `DROP TABLE `😺t`` drops the table `?t`.
    public static func nameProblem(_ name: String) -> String? {
        nameProblem(name, server: nil)
    }

    /// `nameProblem(_:)`, naming the server the sentence is about.
    public static func nameProblem(_ name: String, server: MySQLServerInfo?) -> String? {
        name.unicodeScalars.contains { $0.value > 0xFFFF }
            ? "\(mySQLOrMariaDB(server))’s names can’t hold emoji (characters past U+FFFF): it would put question marks there. Choose another name." : nil
    }

    /// Why MySQL can’t keep a comment as it’s given, in a sentence; nil when it can. MySQL keeps the comments of tables,
    /// columns, indexes, partitions, routines and events in utf8mb3, so each character past U+FFFF becomes a
    /// question mark (with only a warning, 1300, even in a strict `sql_mode`; 8.0, 8.4, 9.7 and 26.10 alike). An
    /// account’s comment is JSON in utf8mb4 and keeps them.
    public static func commentProblem(_ comment: String) -> String? {
        commentProblem(comment, server: nil)
    }

    /// `commentProblem(_:)`, naming the server the sentence is about.
    public static func commentProblem(_ comment: String, server: MySQLServerInfo?) -> String? {
        comment.unicodeScalars.contains { $0.value > 0xFFFF }
            ? "\(mySQLOrMariaDB(server))’s comments can’t hold emoji (characters past U+FFFF): it would put question marks there. Leave them out." : nil
    }

    /// Whether two names are one column’s, index’s or constraint’s to MySQL: scalar by scalar, capitals and small letters
    /// alike. Swift takes canonically equivalent texts (`é` and `e` with U+0301) for the same; MySQL keeps both.
    public static func isSameName(_ one: String, _ other: String) -> Bool {
        one.lowercased().utf8.elementsEqual(other.lowercased().utf8)
    }

    /// Whether two texts are the same scalar by scalar, as MySQL compares names in a binary collation (databases, tables
    /// and routines where `lower_case_table_names` is 0). Swift’s `==` takes canonically equivalent texts for the same.
    public static func isSameText(_ one: String, _ other: String) -> Bool {
        one.utf8.elementsEqual(other.utf8)
    }

    // MARK: Strings

    /// A string literal that reads back as `text`: `'it''s'`. While backslashes are escapes, a backslash is written `\\`
    /// and a NUL `\0` (and with `onOneLine`, line breaks `\n` and `\r`, and Control-Z `\Z`); in a session with
    /// `NO_BACKSLASH_ESCAPES` they’re plain text and stay as they are.
    public static func string(_ text: String, backslashEscapes: Bool = true, onOneLine: Bool = false) -> String {
        "'" + rewriting(text) { scalar in
            switch scalar {
            case "'": "''"
            case "\\" where backslashEscapes: "\\\\"
            case "\u{0}" where backslashEscapes: "\\0"
            case "\n" where backslashEscapes && onOneLine: "\\n"
            case "\r" where backslashEscapes && onOneLine: "\\r"
            case "\u{1A}" where backslashEscapes && onOneLine: "\\Z"
            default: nil
            }
        } + "'"
    }

    /// A string literal that reads back as `text` whatever the session’s `sql_mode`: `'it''s'`, or, for text that holds a
    /// backslash or a control character, its UTF-8 bytes with their character set (`_utf8mb4 X'615C62'`).
    public static func portableString(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0 == "\\" || $0.value < 0x20 || $0.value == 0x7F }) else { return string(text, backslashEscapes: false) }
        return "_utf8mb4 X'" + text.utf8.map { String(format: "%02X", $0) }.joined() + "'"
    }

    // MARK: Patterns and paths

    /// Text made literal in a LIKE pattern with `ESCAPE '!'` (or another `escape`): `%`, `_` and the escape itself each get
    /// one before them.
    public static func escapedForLike(_ text: String, escape: Unicode.Scalar = "!") -> String {
        rewriting(text) { $0 == "%" || $0 == "_" || $0 == escape ? String(escape) + String($0) : nil }
    }

    /// A key as a JSON path names any member, in quotes: `"first name"`, with a quote or a backslash in it escaped, and
    /// control characters as JSON writes them.
    public static func jsonPathKey(_ key: String) -> String {
        "\"" + rewriting(key) { scalar in
            switch scalar {
            case "\"", "\\": "\\" + String(scalar)
            case _ where scalar.value < 0x20: String(format: "\\u%04X", scalar.value)
            default: nil
            }
        } + "\""
    }

    // MARK: Scalars

    /// `text` with every `mark` (a quote, a backtick, a backslash) written twice.
    public static func doubling(_ mark: Unicode.Scalar, in text: String) -> String {
        rewriting(text) { $0 == mark ? String(mark) + String(mark) : nil }
    }

    /// `text` with every doubled `mark` written once; a single one stays.
    public static func undoubling(_ mark: Unicode.Scalar, in text: String) -> String {
        undoubled(mark, in: Array(text.unicodeScalars))
    }

    /// Whether `text` holds `mark` as a scalar of its own, with or without a combining mark after it.
    public static func contains(_ mark: Unicode.Scalar, in text: String) -> Bool {
        text.unicodeScalars.contains(mark)
    }

    /// `text` with each scalar that `spelling` gives one for written that way, and the rest as they are.
    private static func rewriting(_ text: String, _ spelling: (Unicode.Scalar) -> String?) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if let spelled = spelling(scalar) {
                result.append(contentsOf: spelled.unicodeScalars)
            } else {
                result.append(scalar)
            }
        }
        return String(result)
    }

    private static func undoubled(_ mark: Unicode.Scalar, in scalars: [Unicode.Scalar]) -> String {
        var result = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            result.append(scalars[index])
            index += scalars[index] == mark && index + 1 < scalars.count && scalars[index + 1] == mark ? 2 : 1
        }
        return String(result)
    }
}
