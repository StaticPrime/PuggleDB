import Foundation

extension PGQueryCode.Language {
    /// The extension a file of this code takes, without the dot.
    public var fileExtension: String {
        switch self {
        case .python: "py"
        case .javascript: "js"
        case .java: "java"
        case .csharp: "cs"
        case .go: "go"
        case .ruby: "rb"
        case .php: "php"
        case .rust: "rs"
        }
    }

    /// The library the program uses: "psycopg 3", "node-postgres"…
    public var libraryName: String {
        switch self {
        case .python: "psycopg 3"
        case .javascript: "node-postgres"
        case .java: "JDBC"
        case .csharp: "Npgsql"
        case .go: "pgx v5"
        case .ruby: "pg"
        case .php: "PDO"
        case .rust: "tokio-postgres"
        }
    }
}

/// What every program states: the statement, its parameters, and where it connects.
struct PGQueryCodeInput {
    var sql: String
    /// The parameters `$1`… the statement uses (the highest it names), each a value given or NULL.
    var parameters: [String?]
    var host: String
    var port: Int
    var database: String
    var user: String
    /// The SSL mode the program connects with: the connection’s, except that IAM sign-in, which PuggleDB does only over
    /// TLS, takes require in place of a mode that can go on without it (disable, allow, prefer).
    var sslMode: PostgresSSLMode
    /// The connection’s own SSL mode, which `sslMode` differs from only for IAM sign-in.
    var connectionSSLMode: PostgresSSLMode
    /// Whether the connection signs in with a password, read from `PGPASSWORD`.
    var usesPassword: Bool
    /// For IAM sign-in, the region the program’s token is signed for; it makes the token for `host`, `port` and `user`.
    var iamRegion: String?

    init(sql: String, parameters: [String?], profile: PostgresProfile, database: String) {
        var trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.unicodeScalars.last == ";" { trimmed = String(trimmed.unicodeScalars.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        self.sql = trimmed
        let used = PGQueryCodeSQL.highestParameter(in: trimmed)
        self.parameters = (0..<used).map { $0 < parameters.count ? parameters[$0] : nil }
        host = profile.hosts.first?.host ?? "localhost"
        port = profile.hosts.first?.port ?? PostgresHost.defaultPort
        self.database = database.isEmpty ? profile.initialDatabase : database
        user = profile.username
        sslMode = profile.sslMode
        connectionSSLMode = profile.sslMode
        usesPassword = profile.auth == .password
        if profile.auth == .awsIAM {
            // As PuggleDB signs it: for the endpoint’s name in lower case, and for this Mac’s user when the profile names none.
            host = host.lowercased()
            if user.isEmpty { user = NSUserName() }
            iamRegion = profile.awsRegion.flatMap { $0.isEmpty ? nil : $0 } ?? PGRDSAuthToken.region(forHost: host) ?? "us-east-1"
            // The token works like a password, so, as PuggleDB sends it, it goes only over TLS: a library given prefer
            // (or allow) goes on in plain text with a server that takes no TLS, and one with no prefer never tries TLS.
            if !sslMode.requiresTLS { sslMode = .require }
        }
    }

    static let passwordVariable = "PGPASSWORD"

    /// For IAM sign-in, the comment over the code that makes the token, each line starting with `prefix` (an indent and
    /// the comment marker): how long the token lasts and, where the connection’s SSL mode can go on without TLS, that
    /// the program uses require in its place.
    func tokenComment(_ prefix: String) -> [String] {
        var lines = [prefix + "A sign-in token lasts 15 minutes; it’s made for the host and port connected to."]
        if sslMode != connectionSSLMode {
            lines += [prefix + "The token works like a password, so it goes only over TLS: this program uses the SSL mode require",
                      prefix + "in place of the connection’s " + connectionSSLMode.rawValue + "."]
        }
        return lines
    }
}

/// A statement's SQL as the libraries take it: `$n` parameters found outside strings, quoted names, comments and
/// dollar-quoted bodies, and rewritten for libraries that number them otherwise.
enum PGQueryCodeSQL {
    private enum Piece {
        case text(String)
        /// A string, a quoted name, a comment or a dollar-quoted body, as written.
        case quoted(String)
        /// `$n`.
        case parameter(Int)
        /// A `?` outside strings and comments: an operator (jsonb's `?`), which `?` placeholders make a library misread.
        case questionMark
    }

    private static func pieces(_ sql: String) -> [Piece] {
        let scalars = Array(sql.unicodeScalars)
        var pieces: [Piece] = []
        var text = String.UnicodeScalarView()
        var index = 0
        func flush() {
            if !text.isEmpty { pieces.append(.text(String(text))) }
            text = String.UnicodeScalarView()
        }
        func take(through end: Int) {
            flush()
            var quoted = String.UnicodeScalarView()
            quoted.append(contentsOf: scalars[index..<min(end, scalars.count)])
            pieces.append(.quoted(String(quoted)))
            index = min(end, scalars.count)
        }
        while index < scalars.count {
            let scalar = scalars[index]
            let next = index + 1 < scalars.count ? scalars[index + 1] : nil
            switch scalar {
            case "'", "\"":
                let escapes = scalar == "'" && index > 0 && (scalars[index - 1] == "e" || scalars[index - 1] == "E") && (index < 2 || !isWord(scalars[index - 2]))
                var end = index + 1
                while end < scalars.count {
                    if escapes, scalars[end] == "\\" {
                        end += 2
                        continue
                    }
                    if scalars[end] == scalar {
                        if end + 1 < scalars.count, scalars[end + 1] == scalar {
                            end += 2
                            continue
                        }
                        break
                    }
                    end += 1
                }
                take(through: end + 1)
            case "-" where next == "-":
                var end = index
                while end < scalars.count, scalars[end] != "\n" { end += 1 }
                take(through: end)
            case "/" where next == "*":
                var depth = 0
                var end = index
                while end < scalars.count {
                    if scalars[end] == "/", end + 1 < scalars.count, scalars[end + 1] == "*" {
                        depth += 1
                        end += 2
                    } else if scalars[end] == "*", end + 1 < scalars.count, scalars[end + 1] == "/" {
                        depth -= 1
                        end += 2
                        if depth == 0 { break }
                    } else {
                        end += 1
                    }
                }
                take(through: end)
            case "$" where index == 0 || !isWord(scalars[index - 1]):
                if let next, ("0"..."9").contains(next) {
                    var end = index + 1
                    while end < scalars.count, ("0"..."9").contains(scalars[end]) { end += 1 }
                    var digits = String.UnicodeScalarView()
                    digits.append(contentsOf: scalars[(index + 1)..<end])
                    flush()
                    pieces.append(.parameter(Int(String(digits)) ?? 0))
                    index = end
                    continue
                }
                // A dollar quote: `$$` or `$tag$`, to the same tag.
                var tagEnd = index + 1
                while tagEnd < scalars.count, scalars[tagEnd] != "$", isWord(scalars[tagEnd]) { tagEnd += 1 }
                guard tagEnd < scalars.count, scalars[tagEnd] == "$" else {
                    text.append(scalar)
                    index += 1
                    continue
                }
                let tag = Array(scalars[index...tagEnd])
                var end = tagEnd + 1
                while end < scalars.count {
                    if scalars[end] == "$", end + tag.count <= scalars.count, Array(scalars[end..<end + tag.count]) == tag {
                        end += tag.count
                        break
                    }
                    end += 1
                }
                take(through: end)
            case "?":
                flush()
                pieces.append(.questionMark)
                index += 1
            default:
                text.append(scalar)
                index += 1
            }
        }
        flush()
        return pieces
    }

    /// Whether PostgreSQL reads `scalar` as part of a word, a name or a keyword: any scalar outside ASCII is a letter to it.
    private static func isWord(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "_" || scalar == "$" || !scalar.isASCII || scalar.properties.isAlphabetic || ("0"..."9").contains(scalar)
    }

    /// The highest `$n` the statement names: how many parameters it takes.
    static func highestParameter(in sql: String) -> Int {
        pieces(sql).reduce(0) { highest, piece in
            if case .parameter(let number) = piece { return max(highest, number) }
            return highest
        }
    }

    /// For libraries with `?` placeholders: each `$n` a `?`, a `?` operator written `??`, and the parameters in the
    /// order the `?`s take them (`$1` used twice is passed twice).
    static func questionMarks(_ sql: String) -> (sql: String, order: [Int]) {
        var result = ""
        var order: [Int] = []
        for piece in pieces(sql) {
            switch piece {
            case .text(let text), .quoted(let text): result += text
            case .parameter(let number):
                result += "?"
                order.append(number)
            case .questionMark: result += "??"
            }
        }
        return (result, order)
    }

    /// For PDO: the statement as `questionMarks` writes it, with what PDO’s own reading of SQL gets wrong written so PDO
    /// reads it right. Each dollar-quoted string becomes an E'…' string of the same text: PDO reads a quote or a comment
    /// inside a dollar quote as part of the statement, and before PHP 8.4 a `?` too. A colon PDO would take for the
    /// start of a `:name` placeholder (one before a letter, digit or `_`, after anything but a letter or digit, as in
    /// `[:2]`) gets a space after it. A string or quoted name with a backslash right before a quote is written as
    /// `backslashQuotes` says. The flags say whether each was done: `backslashes` for strings and names written with
    /// their backslashes doubled, `unicodeEscapes` for Unicode ones written with their UESCAPE character’s 005C, and
    /// `defaultEscapes` for a UESCAPE '\' left out.
    static func pdo(_ sql: String)
        -> (sql: String, order: [Int], dollarQuotes: Bool, colons: Bool, backslashes: Bool, unicodeEscapes: Bool, defaultEscapes: Bool) {
        let all = pieces(sql)
        let rewritten = backslashQuotes(all)
        var result = String.UnicodeScalarView()
        var order: [Int] = []
        var dollarQuotes = false
        var colons = false
        var backslashes = false
        var unicodeEscapes = false
        var defaultEscapes = false
        func isNamePart(_ scalar: Unicode.Scalar) -> Bool {
            scalar == "_" || ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar)
        }
        for (number, piece) in all.enumerated() {
            switch piece {
            case .text(let text):
                // The keyword of a UESCAPE '\' left out, its line breaks kept.
                if let rewrite = rewritten[number] {
                    result.append(contentsOf: rewrite.text.unicodeScalars)
                    continue
                }
                let scalars = Array(text.unicodeScalars)
                for (index, scalar) in scalars.enumerated() {
                    let previous = result.last
                    result.append(scalar)
                    guard scalar == ":", index + 1 < scalars.count, isNamePart(scalars[index + 1]), previous != ":" else { continue }
                    if let previous, previous != "_", isNamePart(previous) { continue }
                    result.append(" ")
                    colons = true
                }
            case .quoted(let text):
                if let rewrite = rewritten[number] {
                    result.append(contentsOf: rewrite.text.unicodeScalars)
                    switch rewrite.form {
                    case .doubled: backslashes = true
                    case .unicodeEscapes: unicodeEscapes = true
                    case .leftOut: defaultEscapes = true
                    }
                } else if let string = escapeString(dollarQuoted: text) {
                    result.append(contentsOf: string.unicodeScalars)
                    dollarQuotes = true
                } else {
                    result.append(contentsOf: text.unicodeScalars)
                }
            case .parameter(let number):
                result.append("?")
                order.append(number)
            case .questionMark: result.append(contentsOf: "??".unicodeScalars)
            }
        }
        return (String(result), order, dollarQuotes, colons, backslashes, unicodeEscapes, defaultEscapes)
    }

    /// A piece written another way for PDO before PHP 8.4: the text in its place, and how it’s written.
    private struct Rewrite {
        enum Form {
            /// An E'…' string, U&"…" name or NCHAR E'…' string with its backslashes doubled, or a later part of the string.
            case doubled
            /// A Unicode string or name with each backslash as its UESCAPE character and 005C.
            case unicodeEscapes
            /// A UESCAPE '\' left out: its keyword (only the line breaks around it written) and its string.
            case leftOut
        }

        var text: String
        var form: Form
    }

    /// What PDO before PHP 8.4 misreads, rewritten, by the pieces’ indices. It reads a backslash before a quote as
    /// escaping it, so it reads on past a string or quoted name with an odd run of backslashes right before a quote
    /// (`'C:\'`, `ESCAPE '\'`). Such a string becomes the E'…' string of the same text, its backslashes doubled, with the
    /// parts it continues with on later lines (which PostgreSQL then reads as part of the E'…' string, so theirs are
    /// doubled too); such a name becomes `U&"…"`, the same name with its backslashes doubled. A national string, N'…',
    /// becomes NCHAR E'…', which PostgreSQL reads as the same; an E'…', B'…' or X'…' string is left as written.
    ///
    /// A Unicode string or name, U&'…' or U&"…", whose UESCAPE names another escape character than the backslash has
    /// each backslash (there just itself) written as that character and 005C, in every part, whether UESCAPE names it
    /// as `'!'` or, as PostgreSQL 13 and later also take, `E'!'` or `$$!$$`. Without UESCAPE a backslash right before a
    /// quote is no escape PostgreSQL takes, so it’s left as written; and a UESCAPE '\', which names the escape character
    /// such a string or name has anyway, is left out, since PDO reads `'\'` on past its end and PostgreSQL 12 takes no
    /// other string there. Written `E'\\'` or `$$\$$`, which PDO reads to their end, it stays.
    private static func backslashQuotes(_ pieces: [Piece]) -> [Int: Rewrite] {
        var rewritten: [Int: Rewrite] = [:]
        // The statement’s last three scalars before the piece.
        var before: [Unicode.Scalar] = []
        var index = 0
        while index < pieces.count {
            var parts = [index]
            // The last piece read at this step: the string’s last part, or the string of its UESCAPE.
            var end = index
            if case .quoted(let text) = pieces[index], let quote = text.unicodeScalars.first, quote == "'" || quote == "\"" {
                while quote == "'", let next = continuation(pieces, after: parts[parts.count - 1]) { parts.append(next) }
                end = parts[parts.count - 1]
                let escapes = parts.contains { escapesQuote(pieces[$0]) }
                if unicodePrefix(before) {
                    if let clause = uescape(pieces, after: end) {
                        end = clause.string
                        if clause.character == "\\" {
                            // The keyword’s line breaks stay, in case a line comment ends with one.
                            if clause.plain, case .text(let keyword) = pieces[clause.keyword] {
                                let lineBreaks = String(keyword.unicodeScalars.filter { $0 == "\n" || $0 == "\r" })
                                rewritten[clause.keyword] = Rewrite(text: lineBreaks, form: .leftOut)
                                rewritten[clause.string] = Rewrite(text: "", form: .leftOut)
                            }
                        } else if escapes {
                            let escape = String(clause.character) + "005C"
                            for part in parts {
                                guard case .quoted(let quoted) = pieces[part] else { continue }
                                rewritten[part] = Rewrite(text: ScalarText.replacing("\\", with: escape, in: quoted), form: .unicodeEscapes)
                            }
                        }
                    }
                } else if let space = plainStart(after: before, quote: quote), escapes {
                    for part in parts {
                        guard case .quoted(let quoted) = pieces[part] else { continue }
                        let prefix = part == index ? space + (quote == "'" ? "E" : "U&") : ""
                        rewritten[part] = Rewrite(text: prefix + ScalarText.replacing("\\", with: "\\\\", in: quoted), form: .doubled)
                    }
                }
            }
            for part in index...end { before = Array((before + Array(written(pieces[part]).unicodeScalars)).suffix(3)) }
            index = end + 1
        }
        return rewritten
    }

    /// The UESCAPE after the Unicode string or name that ends with the piece at `index`, past spaces and comments as
    /// PostgreSQL reads it: the pieces of its keyword and its string, the escape character the string names, and whether
    /// that string is a plain `'x'` (not E'…' or dollar-quoted, as `uescapeCharacter` reads them). Nil when none follows,
    /// as the string or name then has the backslash as its escape character, or when its string names no one character.
    private static func uescape(_ pieces: [Piece], after index: Int) -> (keyword: Int, string: Int, character: Unicode.Scalar, plain: Bool)? {
        var keyword: Int?
        // The text before the string ends in the E of an E'…' string.
        var escapeString = false
        for next in (index + 1)..<pieces.count {
            switch pieces[next] {
            case .text(let text):
                var words = text.unicodeScalars.split(whereSeparator: isSpace).map { String(String.UnicodeScalarView($0)).lowercased() }[...]
                if words.isEmpty { continue }
                if keyword == nil {
                    guard words.first == "uescape" else { return nil }
                    keyword = next
                    words = words.dropFirst()
                    if words.isEmpty { continue }
                }
                guard words == ["e"], let last = text.unicodeScalars.last, !isSpace(last) else { return nil }
                escapeString = true
            case .quoted(let text) where !escapeString && (text.unicodeScalars.starts(with: "--".unicodeScalars) || text.unicodeScalars.starts(with: "/*".unicodeScalars)):
                continue
            case .quoted(let text):
                guard let keyword, let character = uescapeCharacter(text, escapeString: escapeString) else { return nil }
                return (keyword, next, character, !escapeString && text.unicodeScalars.first == "'")
            default:
                return nil
            }
        }
        return nil
    }

    /// The one character a UESCAPE’s string names, as PostgreSQL reads the string: that of `'x'`; for an E'…' string
    /// (`escapeString`), the one it makes with or without an escape (`'!'`, `'\\'`, `'\!'`, `'\x21'`, `'\041'`,
    /// `'\u0021'`); or that of a dollar-quoted `$$x$$` or `$tag$x$tag$`. Nil for anything else, and for a character
    /// PostgreSQL refuses there: one outside ASCII, a hexadecimal digit, +, a quote or white space.
    private static func uescapeCharacter(_ text: String, escapeString: Bool) -> Unicode.Scalar? {
        let scalars = Array(text.unicodeScalars)
        var character: Unicode.Scalar?
        if !escapeString, scalars.first == "$", let tagEnd = scalars.dropFirst().firstIndex(of: "$") {
            let tag = Array(scalars[0...tagEnd])
            if scalars.count == tag.count * 2 + 1, Array(scalars.suffix(tag.count)) == tag { character = scalars[tag.count] }
        } else if scalars.count >= 3, scalars.first == "'", scalars.last == "'" {
            let inner = Array(scalars[1..<(scalars.count - 1)])
            if inner.count == 1 {
                character = inner[0]
            } else if escapeString, inner.count >= 2, inner[0] == "\\" {
                // An escape: octal digits, or hexadecimal ones after x, u or U, for a code; a letter for a control
                // character; any other character for itself.
                let letter = inner[1]
                let rest = Array(inner.dropFirst(2))
                func code(_ digits: [Unicode.Scalar], radix: UInt32, counts: ClosedRange<Int>) -> UInt32? {
                    guard counts.contains(digits.count) else { return nil }
                    var value: UInt32 = 0
                    for digit in digits {
                        guard digit.properties.isASCIIHexDigit, let number = Character(digit).hexDigitValue, UInt32(number) < radix else { return nil }
                        value = value * radix + UInt32(number)
                    }
                    return value
                }
                let value: UInt32? = switch letter {
                case "0"..."7": code([letter] + rest, radix: 8, counts: 1...3)
                case "x" where !rest.isEmpty: code(rest, radix: 16, counts: 1...2)
                case "u": code(rest, radix: 16, counts: 4...4)
                case "U": code(rest, radix: 16, counts: 8...8)
                case "b": rest.isEmpty ? 0x08 : nil
                // White space, which PostgreSQL refuses there.
                case "f", "n", "r", "t": nil
                default: rest.isEmpty ? letter.value : nil
                }
                character = value.flatMap { Unicode.Scalar($0) }
            }
        }
        guard let character, character.isASCII, !character.properties.isASCIIHexDigit, !"+'\"".unicodeScalars.contains(character), !isSpace(character)
        else { return nil }
        return character
    }

    /// Whether `before` (the statement’s last scalars) ends in the U& of a Unicode string or name, not the end of a word.
    private static func unicodePrefix(_ before: [Unicode.Scalar]) -> Bool {
        guard before.count >= 2, before[before.count - 1] == "&", before[before.count - 2] == "u" || before[before.count - 2] == "U" else { return false }
        return before.count == 2 || !isWord(before[before.count - 3])
    }

    /// A space, tab, line break, vertical tab or form feed: what PostgreSQL reads as white space.
    private static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
        " \t\n\r\u{0B}\u{0C}".unicodeScalars.contains(scalar)
    }

    /// The index of the string that continues the one at `index`: PostgreSQL joins a string to the next when only spaces
    /// and line comments, with a line break among them, come between. Nil when none does.
    private static func continuation(_ pieces: [Piece], after index: Int) -> Int? {
        var lineBreak = false
        for next in (index + 1)..<pieces.count {
            switch pieces[next] {
            case .text(let text) where text.unicodeScalars.allSatisfy(isSpace):
                lineBreak = lineBreak || text.unicodeScalars.contains { $0 == "\n" || $0 == "\r" }
            case .quoted(let text) where text.unicodeScalars.starts(with: "--".unicodeScalars):
                continue
            case .quoted(let text) where text.unicodeScalars.first == "'":
                return lineBreak ? next : nil
            default:
                return nil
            }
        }
        return nil
    }

    /// What goes before the E or U& a string or quoted name takes, when its opening `quote` comes after `before` (the
    /// statement’s last scalars): nothing; a space after a letter, digit or `_` the E or U& would join; or after the N of
    /// a national string, N'…' (to PostgreSQL the type NCHAR and a string), the rest of NCHAR in the N’s case and a
    /// space. Nil for one with another prefix already: E'…', B'…', X'…' (the letter alone, not the end of a word), U&'…'
    /// or U&"…".
    private static func plainStart(after before: [Unicode.Scalar], quote: Unicode.Scalar) -> String? {
        func alone(_ offset: Int) -> Bool { before.count <= offset || !isWord(before[before.count - 1 - offset]) }
        let last = before.last
        if quote == "'", let last, alone(1) {
            if last == "N" { return "CHAR " }
            if last == "n" { return "char " }
            if "eEbBxX".unicodeScalars.contains(last) { return nil }
        }
        if unicodePrefix(before) { return nil }
        return last.map(isWord) == true ? " " : ""
    }

    /// Whether a string or quoted name holds an odd run of backslashes right before a quote, its closing one or one of a
    /// doubled pair: what PDO before PHP 8.4 reads as an escaped quote.
    private static func escapesQuote(_ piece: Piece) -> Bool {
        guard case .quoted(let text) = piece else { return false }
        let scalars = Array(text.unicodeScalars)
        guard let quote = scalars.first, quote == "'" || quote == "\"" else { return false }
        var run = 0
        for scalar in scalars.dropFirst() {
            if scalar == quote, run % 2 == 1 { return true }
            run = scalar == "\\" ? run + 1 : 0
        }
        return false
    }

    /// A piece as the statement writes it.
    private static func written(_ piece: Piece) -> String {
        switch piece {
        case .text(let text), .quoted(let text): text
        case .parameter(let number): "$\(number)"
        case .questionMark: "?"
        }
    }

    /// A dollar-quoted string (`$$…$$` or `$tag$…$tag$`, closed) as the E'…' string of the same text, each `\` and `'`
    /// doubled; nil for anything else.
    private static func escapeString(dollarQuoted text: String) -> String? {
        let scalars = Array(text.unicodeScalars)
        guard scalars.first == "$", let tagEnd = scalars.dropFirst().firstIndex(of: "$") else { return nil }
        let tag = Array(scalars[0...tagEnd])
        guard scalars.count >= tag.count * 2, Array(scalars.suffix(tag.count)) == tag else { return nil }
        var body = String.UnicodeScalarView()
        body.append(contentsOf: scalars[tag.count..<(scalars.count - tag.count)])
        return "E'" + ScalarText.rewriting(String(body)) { $0 == "\\" || $0 == "'" ? String($0) + String($0) : nil } + "'"
    }

    /// For psycopg: each `$n` a `%s` when they come in order once each (otherwise `%(pn)s`), and every `%` doubled,
    /// as psycopg reads `%` everywhere in a statement with parameters.
    static func pyformat(_ sql: String) -> (sql: String, named: Bool) {
        let all = pieces(sql)
        let numbers = all.compactMap { piece -> Int? in
            if case .parameter(let number) = piece { return number }
            return nil
        }
        let named = numbers != (0..<numbers.count).map { $0 + 1 }
        var result = ""
        for piece in all {
            switch piece {
            case .text(let text), .quoted(let text): result += ScalarText.doubling("%", in: text)
            case .parameter(let number): result += named ? "%(p\(number))s" : "%s"
            case .questionMark: result += "?"
            }
        }
        return (result, named)
    }

    /// Whether the statement returns rows that can be read as a query's: it starts with SELECT, VALUES or TABLE, or
    /// WITH without a data-changing statement inside.
    static func returnsRows(_ sql: String) -> Bool {
        let words = pieces(sql).compactMap { piece -> String? in
            if case .text(let text) = piece { return text }
            return nil
        }.joined(separator: " ").uppercased().split(whereSeparator: { !$0.isLetter && $0 != "_" }).map(String.init)
        guard let first = words.first else { return false }
        if ["SELECT", "VALUES", "TABLE"].contains(first) { return true }
        if first == "WITH" { return !words.contains { ["INSERT", "UPDATE", "DELETE", "MERGE"].contains($0) } }
        return false
    }

    /// A `key=value` connection string's value: as it is, or in single quotes with `\` and `'` escaped when it needs them.
    static func connectionStringValue(_ value: String) -> String {
        guard value.isEmpty || value.unicodeScalars.contains(where: { $0 == "'" || $0 == "\\" || $0 == ";" || $0.properties.isWhitespace }) else { return value }
        return "'" + ScalarText.rewriting(value) { $0 == "\\" || $0 == "'" ? "\\" + String($0) : nil } + "'"
    }

    /// Whether `sql` holds `part` as a language reads it, scalar for scalar, whatever mark joins its ends.
    static func holds(_ sql: String, _ part: String) -> Bool {
        sql.range(of: part, options: .literal) != nil
    }
}

// MARK: Programs

/// The programs, one per language. Each connects with the profile's settings (the password from the `PGPASSWORD`
/// environment variable, or for IAM sign-in a token made with the language’s AWS library), runs the statement with its
/// parameters bound and sent untyped so the server reads each as the type it needs, and prints each row (or, for a
/// statement without rows, what it did).
enum PGQueryCodePrograms {
    static func program(_ input: PGQueryCodeInput, language: PGQueryCode.Language) -> String {
        let lines: [String] = switch language {
        case .python: python(input)
        case .javascript: javascript(input)
        case .java: java(input)
        case .csharp: csharp(input)
        case .go: go(input)
        case .ruby: ruby(input)
        case .php: php(input)
        case .rust: rust(input)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Python

    static func python(_ input: PGQueryCodeInput) -> [String] {
        let (sql, named) = input.parameters.isEmpty ? (input.sql, false) : PGQueryCodeSQL.pyformat(input.sql)
        var lines: [String] = []
        if input.usesPassword { lines += ["import os", ""] }
        if input.iamRegion != nil { lines.append("import boto3") }
        lines += ["import psycopg", "from psycopg.rows import dict_row", ""]
        lines += ["QUERY = " + pythonQuery(sql), ""]
        if let region = input.iamRegion {
            lines += input.tokenComment("# ")
            lines += ["token = boto3.client(\"rds\", region_name=" + PythonQueryCode.string(region) + ").generate_db_auth_token(",
                      "    DBHostname=" + PythonQueryCode.string(input.host) + ", Port=\(input.port), DBUsername=" + PythonQueryCode.string(input.user), ")", ""]
        }
        lines.append("with psycopg.connect(")
        lines.append("    host=" + PythonQueryCode.string(input.host) + ",")
        lines.append("    port=\(input.port),")
        lines.append("    dbname=" + PythonQueryCode.string(input.database) + ",")
        if !input.user.isEmpty { lines.append("    user=" + PythonQueryCode.string(input.user) + ",") }
        if input.usesPassword { lines.append("    password=os.environ[" + PythonQueryCode.string(PGQueryCodeInput.passwordVariable) + "],") }
        if input.iamRegion != nil { lines.append("    password=token,") }
        lines.append("    sslmode=" + PythonQueryCode.string(input.sslMode.rawValue) + ",")
        lines.append("    row_factory=dict_row,")
        lines.append(") as conn:")
        if input.parameters.isEmpty {
            lines.append("    cursor = conn.execute(QUERY)")
        } else {
            let values = input.parameters.map { $0.map(PythonQueryCode.string) ?? "None" }
            let parameters: String
            if named {
                parameters = "{" + values.enumerated().map { PythonQueryCode.string("p\($0.offset + 1)") + ": " + $0.element }.joined(separator: ", ") + "}"
            } else {
                parameters = "(" + values.joined(separator: ", ") + (values.count == 1 ? ",)" : ")")
            }
            lines.append("    cursor = conn.execute(QUERY, " + parameters + ")")
        }
        lines += [
            "    if cursor.description is None:",
            "        print(cursor.statusmessage)",
            "    else:",
            "        for row in cursor:",
            "            print(row)",
        ]
        return lines
    }

    /// A triple-quoted string for SQL of several lines, when nothing in it needs an escape; a plain literal otherwise.
    private static func pythonQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !PGQueryCodeSQL.holds(sql, "\"\"\""), !PGQueryCodeSQL.holds(sql, "\\"), !sql.hasSuffix("\""),
              !sql.unicodeScalars.contains(where: { $0 != "\n" && $0 != "\t" && QueryCodeText.needsEscape($0) }) else {
            return PythonQueryCode.string(sql)
        }
        return "\"\"\"\n" + sql + "\n\"\"\""
    }

    // MARK: JavaScript

    static func javascript(_ input: PGQueryCodeInput) -> [String] {
        var lines = ["const { Client } = require(\"pg\");"]
        if input.iamRegion != nil { lines.append("const { Signer } = require(\"@aws-sdk/rds-signer\");") }
        lines += ["", "const query = " + javascriptQuery(input.sql) + ";", ""]
        if let region = input.iamRegion {
            lines += input.tokenComment("// ")
            lines += ["const signer = new Signer({ hostname: " + JavaScriptQueryCode.string(input.host) + ", port: \(input.port), username: "
                + JavaScriptQueryCode.string(input.user) + ", region: " + JavaScriptQueryCode.string(region) + " });", ""]
        }
        lines.append("const client = new Client({")
        lines.append("  host: " + JavaScriptQueryCode.string(input.host) + ",")
        lines.append("  port: \(input.port),")
        lines.append("  database: " + JavaScriptQueryCode.string(input.database) + ",")
        if !input.user.isEmpty { lines.append("  user: " + JavaScriptQueryCode.string(input.user) + ",") }
        if input.usesPassword { lines.append("  password: process.env." + PGQueryCodeInput.passwordVariable + ",") }
        if input.iamRegion != nil { lines.append("  password: () => signer.getAuthToken(),") }
        switch input.sslMode {
        case .disable, .allow, .prefer: break
        case .require: lines.append("  ssl: { rejectUnauthorized: false },")
        case .verifyCA, .verifyFull: lines.append("  ssl: true,")
        }
        lines += ["});", "", "async function main() {", "  await client.connect();", "  try {"]
        if input.parameters.isEmpty {
            lines.append("    const result = await client.query(query);")
        } else {
            let values = input.parameters.map { $0.map(JavaScriptQueryCode.string) ?? "null" }
            lines.append("    const result = await client.query(query, [" + values.joined(separator: ", ") + "]);")
        }
        lines += [
            "    if (result.fields.length === 0) {",
            "      console.log(`${result.command} ${result.rowCount}`);",
            "    }",
            "    for (const row of result.rows) {",
            "      console.log(row);",
            "    }",
            "  } finally {",
            "    await client.end();",
            "  }",
            "}",
            "",
            "main().catch((error) => {",
            "  console.error(error);",
            "  process.exitCode = 1;",
            "});",
        ]
        return lines
    }

    /// A template literal for SQL of several lines, when nothing in it needs an escape; a plain string otherwise.
    private static func javascriptQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !PGQueryCodeSQL.holds(sql, "`"), !PGQueryCodeSQL.holds(sql, "${"), !PGQueryCodeSQL.holds(sql, "\\"),
              !sql.unicodeScalars.contains(where: { $0 != "\n" && $0 != "\t" && QueryCodeText.needsEscape($0) }) else {
            return JavaScriptQueryCode.string(sql)
        }
        return "`\n" + sql + "\n`"
    }

    // MARK: Java

    static func java(_ input: PGQueryCodeInput) -> [String] {
        let (sql, order) = PGQueryCodeSQL.questionMarks(input.sql)
        let host = input.host.contains(":") ? "[" + input.host + "]" : input.host
        let database = input.database.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#"))) ?? input.database
        var lines = [
            "import java.sql.Connection;",
            "import java.sql.DriverManager;",
            "import java.sql.PreparedStatement;",
            "import java.sql.ResultSet;",
            "import java.sql.ResultSetMetaData;",
        ]
        if order.contains(where: { input.parameters[$0 - 1] == nil }) { lines.append("import java.sql.Types;") }
        lines += ["import java.util.LinkedHashMap;", "import java.util.Map;", "import java.util.Properties;"]
        if input.iamRegion != nil {
            lines += ["import software.amazon.awssdk.auth.credentials.DefaultCredentialsProvider;", "import software.amazon.awssdk.regions.Region;",
                      "import software.amazon.awssdk.services.rds.RdsUtilities;",
                      "import software.amazon.awssdk.services.rds.model.GenerateAuthenticationTokenRequest;"]
        }
        lines.append("")
        lines += ["public class Query {", "    static final String QUERY = " + javaQuery(sql) + ";", ""]
        lines.append("    public static void main(String[] args) throws Exception {")
        lines.append("        String url = " + JavaQueryCode.string("jdbc:postgresql://" + host + ":\(input.port)/" + database) + ";")
        lines.append("        Properties properties = new Properties();")
        if !input.user.isEmpty { lines.append("        properties.setProperty(\"user\", " + JavaQueryCode.string(input.user) + ");") }
        if input.usesPassword {
            lines.append("        String password = System.getenv(\"" + PGQueryCodeInput.passwordVariable + "\");")
            lines.append("        if (password != null) {")
            lines.append("            properties.setProperty(\"password\", password);")
            lines.append("        }")
        }
        if let region = input.iamRegion {
            lines += input.tokenComment("        // ")
            lines += [
                "        RdsUtilities utilities = RdsUtilities.builder()",
                "            .region(Region.of(" + JavaQueryCode.string(region) + "))",
                "            .credentialsProvider(DefaultCredentialsProvider.create())",
                "            .build();",
                "        String token = utilities.generateAuthenticationToken(GenerateAuthenticationTokenRequest.builder()",
                "            .hostname(" + JavaQueryCode.string(input.host) + ").port(\(input.port)).username(" + JavaQueryCode.string(input.user) + ").build());",
                "        properties.setProperty(\"password\", token);",
            ]
        }
        lines.append("        properties.setProperty(\"sslmode\", " + JavaQueryCode.string(input.sslMode.rawValue) + ");")
        if !order.isEmpty {
            lines.append("        // Parameters are sent untyped, so the server reads each as the type it needs.")
            lines.append("        properties.setProperty(\"stringtype\", \"unspecified\");")
        }
        lines.append("        try (Connection connection = DriverManager.getConnection(url, properties);")
        lines.append("             PreparedStatement statement = connection.prepareStatement(QUERY)) {")
        for (position, number) in order.enumerated() {
            if let value = input.parameters[number - 1] {
                lines.append("            statement.setString(\(position + 1), " + JavaQueryCode.string(value) + ");")
            } else {
                lines.append("            statement.setNull(\(position + 1), Types.OTHER);")
            }
        }
        lines += [
            "            if (!statement.execute()) {",
            "                System.out.println(statement.getUpdateCount() + \" rows\");",
            "                return;",
            "            }",
            "            try (ResultSet rows = statement.getResultSet()) {",
            "                ResultSetMetaData columns = rows.getMetaData();",
            "                while (rows.next()) {",
            "                    Map<String, Object> row = new LinkedHashMap<>();",
            "                    for (int i = 1; i <= columns.getColumnCount(); i++) {",
            "                        row.put(columns.getColumnLabel(i), rows.getObject(i));",
            "                    }",
            "                    System.out.println(row);",
            "                }",
            "            }",
            "        }",
            "    }",
            "}",
        ]
        return lines
    }

    /// A text block for SQL of several lines, when nothing in it needs an escape and no line ends in a space (which a
    /// text block drops); a plain string otherwise.
    private static func javaQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !PGQueryCodeSQL.holds(sql, "\"\"\""), !PGQueryCodeSQL.holds(sql, "\\"),
              !PGQueryCodeSQL.holds(sql + "\n", " \n"), !PGQueryCodeSQL.holds(sql + "\n", "\t\n"),
              !sql.unicodeScalars.contains(where: { $0 != "\n" && $0 != "\t" && QueryCodeText.needsEscape($0) }) else {
            return JavaQueryCode.string(sql)
        }
        let body = sql.split(separator: "\n", omittingEmptySubsequences: false).map { $0.isEmpty ? "" : "            " + $0 }
        return "\"\"\"\n" + body.joined(separator: "\n") + "\n            \"\"\""
    }

    // MARK: C#

    static func csharp(_ input: PGQueryCodeInput) -> [String] {
        var lines = ["using System;", "using System.Collections.Generic;", "using Npgsql;"]
        if !input.parameters.isEmpty { lines.append("using NpgsqlTypes;") }
        if input.iamRegion != nil { lines += ["using Amazon;", "using Amazon.RDS.Util;"] }
        lines += ["", "const string query = " + csharpQuery(input.sql) + ";", ""]
        if let region = input.iamRegion {
            lines += input.tokenComment("// ")
            lines += ["var token = RDSAuthTokenGenerator.GenerateAuthToken(RegionEndpoint.GetBySystemName(" + CSharpQueryCode.string(region) + "), "
                + CSharpQueryCode.string(input.host) + ", \(input.port), " + CSharpQueryCode.string(input.user) + ");", ""]
        }
        lines.append("var builder = new NpgsqlConnectionStringBuilder")
        lines.append("{")
        lines.append("    Host = " + CSharpQueryCode.string(input.host) + ",")
        lines.append("    Port = \(input.port),")
        lines.append("    Database = " + CSharpQueryCode.string(input.database) + ",")
        if !input.user.isEmpty { lines.append("    Username = " + CSharpQueryCode.string(input.user) + ",") }
        if input.usesPassword { lines.append("    Password = Environment.GetEnvironmentVariable(\"" + PGQueryCodeInput.passwordVariable + "\"),") }
        if input.iamRegion != nil { lines.append("    Password = token,") }
        lines.append("    SslMode = SslMode." + csharpSSLMode(input.sslMode) + ",")
        lines += ["};", "", "await using var connection = new NpgsqlConnection(builder.ConnectionString);", "await connection.OpenAsync();", ""]
        lines.append("await using var command = new NpgsqlCommand(query, connection);")
        if !input.parameters.isEmpty {
            lines.append("// Parameters are sent untyped, so the server reads each as the type it needs.")
            for value in input.parameters {
                let text = value.map(CSharpQueryCode.string) ?? "DBNull.Value"
                lines.append("command.Parameters.Add(new NpgsqlParameter { Value = " + text + ", NpgsqlDbType = NpgsqlDbType.Unknown });")
            }
        }
        lines += [
            "",
            "await using var reader = await command.ExecuteReaderAsync();",
            "if (reader.FieldCount == 0)",
            "{",
            "    Console.WriteLine($\"{reader.RecordsAffected} rows\");",
            "}",
            "while (await reader.ReadAsync())",
            "{",
            "    var fields = new List<string>();",
            "    for (var i = 0; i < reader.FieldCount; i++)",
            "    {",
            "        fields.Add($\"{reader.GetName(i)}: {(reader.IsDBNull(i) ? \"NULL\" : reader.GetValue(i))}\");",
            "    }",
            "    Console.WriteLine(string.Join(\", \", fields));",
            "}",
        ]
        return lines
    }

    /// A verbatim string for SQL of several lines (its quotes doubled), when it holds no character that needs an
    /// escape; a plain string otherwise.
    private static func csharpQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !sql.unicodeScalars.contains(where: { $0 != "\n" && $0 != "\t" && QueryCodeText.needsEscape($0) }) else {
            return CSharpQueryCode.string(sql)
        }
        return "@\"\n" + ScalarText.doubling("\"", in: sql) + "\n\""
    }

    private static func csharpSSLMode(_ mode: PostgresSSLMode) -> String {
        switch mode {
        case .disable: "Disable"
        case .allow: "Allow"
        case .prefer: "Prefer"
        case .require: "Require"
        case .verifyCA: "VerifyCA"
        case .verifyFull: "VerifyFull"
        }
    }

    // MARK: Go

    static func go(_ input: PGQueryCodeInput) -> [String] {
        var settings = ["host=" + PGQueryCodeSQL.connectionStringValue(input.host), "port=\(input.port)", "dbname=" + PGQueryCodeSQL.connectionStringValue(input.database)]
        if !input.user.isEmpty { settings.append("user=" + PGQueryCodeSQL.connectionStringValue(input.user)) }
        settings.append("sslmode=" + input.sslMode.rawValue)
        var lines = [
            "package main",
            "",
            "import (",
            "\t\"context\"",
            "\t\"database/sql/driver\"",
            "\t\"fmt\"",
            "\t\"os\"",
            "",
        ]
        if input.iamRegion != nil {
            lines += ["\tawsconfig \"github.com/aws/aws-sdk-go-v2/config\"", "\t\"github.com/aws/aws-sdk-go-v2/feature/rds/auth\""]
        }
        lines += [
            "\t\"github.com/jackc/pgx/v5\"",
            ")",
            "",
            "const query = " + goQuery(input.sql),
            "",
            "func main() {",
            "\tctx := context.Background()",
            "\tconfig, err := pgx.ParseConfig(" + GoQueryCode.string(settings.joined(separator: " ")) + ")",
            "\tcheck(err)",
        ]
        if input.usesPassword { lines.append("\tconfig.Password = os.Getenv(\"" + PGQueryCodeInput.passwordVariable + "\")") }
        if let region = input.iamRegion {
            let address = (input.host.contains(":") ? "[" + input.host + "]" : input.host) + ":\(input.port)"
            lines += input.tokenComment("\t// ")
            lines += ["\tawsConfig, err := awsconfig.LoadDefaultConfig(ctx, awsconfig.WithRegion(" + GoQueryCode.string(region) + "))", "\tcheck(err)",
                      "\ttoken, err := auth.BuildAuthToken(ctx, " + GoQueryCode.string(address) + ", " + GoQueryCode.string(region) + ", "
                        + GoQueryCode.string(input.user) + ", awsConfig.Credentials)",
                      "\tcheck(err)", "\tconfig.Password = token"]
        }
        lines += ["\tconn, err := pgx.ConnectConfig(ctx, config)", "\tcheck(err)", "\tdefer conn.Close(ctx)", ""]
        if input.parameters.isEmpty {
            lines.append("\trows, err := conn.Query(ctx, query)")
        } else {
            lines.append("\t// The simple protocol sends each parameter as text, for the server to read as the type it needs.")
            let values = input.parameters.map { $0.map(GoQueryCode.string) ?? "nil" }
            lines.append("\trows, err := conn.Query(ctx, query, pgx.QueryExecModeSimpleProtocol, " + values.joined(separator: ", ") + ")")
        }
        lines += [
            "\tcheck(err)",
            "\tdefer rows.Close()",
            "\tfields := rows.FieldDescriptions()",
            "\tfor rows.Next() {",
            "\t\tvalues, err := rows.Values()",
            "\t\tcheck(err)",
            "\t\tfor i, value := range values {",
            "\t\t\t// Values pgx keeps in types of its own (numeric, interval) print as their text.",
            "\t\t\tif valuer, ok := value.(driver.Valuer); ok {",
            "\t\t\t\tif text, err := valuer.Value(); err == nil {",
            "\t\t\t\t\tvalue = text",
            "\t\t\t\t}",
            "\t\t\t}",
            "\t\t\tif i > 0 {",
            "\t\t\t\tfmt.Print(\", \")",
            "\t\t\t}",
            "\t\t\tfmt.Printf(\"%s: %v\", fields[i].Name, value)",
            "\t\t}",
            "\t\tfmt.Println()",
            "\t}",
            "\tcheck(rows.Err())",
            "\tif len(fields) == 0 {",
            "\t\tfmt.Println(rows.CommandTag())",
            "\t}",
            "}",
            "",
            "func check(err error) {",
            "\tif err != nil {",
            "\t\tfmt.Fprintln(os.Stderr, err)",
            "\t\tos.Exit(1)",
            "\t}",
            "}",
        ]
        return lines
    }

    /// A raw string for SQL of several lines, when it has no backquote or carriage return (a raw string drops those);
    /// an interpreted string otherwise.
    private static func goQuery(_ sql: String) -> String {
        guard sql.contains("\n"), !PGQueryCodeSQL.holds(sql, "`"), !sql.contains("\r"),
              !sql.unicodeScalars.contains(where: { $0 != "\n" && $0 != "\t" && QueryCodeText.needsEscape($0) }) else {
            return GoQueryCode.string(sql)
        }
        return "`\n" + sql + "\n`"
    }

    // MARK: Ruby

    static func ruby(_ input: PGQueryCodeInput) -> [String] {
        var lines = ["require \"pg\""]
        if input.iamRegion != nil { lines.append("require \"aws-sdk-rds\"") }
        lines.append("")
        lines += rubyQuery(input.sql)
        lines.append("")
        if let region = input.iamRegion {
            lines += input.tokenComment("# ")
            lines += ["credentials = Aws::RDS::Client.new(region: " + RubyQueryCode.string(region) + ").config.credentials",
                      "token = Aws::RDS::AuthTokenGenerator.new(credentials: credentials).auth_token(",
                      "  region: " + RubyQueryCode.string(region) + ",",
                      "  endpoint: " + RubyQueryCode.string(input.host + ":\(input.port)") + ",",
                      "  user_name: " + RubyQueryCode.string(input.user) + ",",
                      ")", ""]
        }
        lines.append("connection = PG.connect(")
        var settings = [
            "  host: " + RubyQueryCode.string(input.host),
            "  port: \(input.port)",
            "  dbname: " + RubyQueryCode.string(input.database),
        ]
        if !input.user.isEmpty { settings.append("  user: " + RubyQueryCode.string(input.user)) }
        if input.usesPassword { settings.append("  password: ENV[\"" + PGQueryCodeInput.passwordVariable + "\"]") }
        if input.iamRegion != nil { settings.append("  password: token") }
        settings.append("  sslmode: " + RubyQueryCode.string(input.sslMode.rawValue))
        lines.append(settings.joined(separator: ",\n"))
        lines += [")", "begin"]
        if input.parameters.isEmpty {
            lines.append("  result = connection.exec(QUERY)")
        } else {
            let values = input.parameters.map { $0.map(RubyQueryCode.string) ?? "nil" }
            lines.append("  result = connection.exec_params(QUERY, [" + values.joined(separator: ", ") + "])")
        }
        lines += [
            "  puts result.cmd_status if result.nfields.zero?",
            "  result.each do |row|",
            "    p row",
            "  end",
            "ensure",
            "  connection.close",
            "end",
        ]
        return lines
    }

    /// `QUERY = …`: a heredoc that reads its text as written for SQL of several lines, when no line of it would end
    /// the heredoc; a string otherwise.
    private static func rubyQuery(_ sql: String) -> [String] {
        let lines = sql.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > 1, !lines.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "SQL" }), !sql.contains("\r"),
              !sql.unicodeScalars.contains(where: { $0 != "\n" && $0 != "\t" && QueryCodeText.needsEscape($0) }) else {
            return ["QUERY = " + RubyQueryCode.string(sql)]
        }
        return ["QUERY = <<~'SQL'"] + lines.map { $0.isEmpty ? "" : "  " + $0 } + ["SQL"]
    }

    // MARK: PHP

    static func php(_ input: PGQueryCodeInput) -> [String] {
        let (sql, order, dollarQuotes, colons, backslashes, unicodeEscapes, defaultEscapes) = PGQueryCodeSQL.pdo(input.sql)
        // pdo_pgsql turns every semicolon in its DSN into a space, quoted or not; libpq reads a database the DSN doesn’t name
        // from PGDATABASE.
        let databaseInEnvironment = input.database.unicodeScalars.contains(";")
        var settings = ["host=" + PGQueryCodeSQL.connectionStringValue(input.host), "port=\(input.port)"]
        if !databaseInEnvironment { settings.append("dbname=" + PGQueryCodeSQL.connectionStringValue(input.database)) }
        settings.append("sslmode=" + input.sslMode.rawValue)
        var lines = ["<?php", ""]
        if input.iamRegion != nil {
            lines += ["require 'vendor/autoload.php';", "", "use Aws\\Credentials\\CredentialProvider;", "use Aws\\Rds\\AuthTokenGenerator;", ""]
        }
        if dollarQuotes { lines.append("// PDO doesn’t read dollar-quoted strings as PostgreSQL does, so they’re written as E'…' strings.") }
        if colons { lines.append("// A space after a colon keeps PDO from taking what follows for a :name placeholder.") }
        if backslashes {
            lines.append("// PDO before PHP 8.4 reads a backslash before a quote as an escape, so a string or quoted name with one is")
            lines.append("// written as E'…' or U&\"…\" with its backslashes doubled.")
        }
        if unicodeEscapes {
            lines.append("// PDO before PHP 8.4 reads a backslash before a quote as an escape, so in a U&'…' string or U&\"…\" name with")
            lines.append("// UESCAPE each backslash is written as that escape character and 005C.")
        }
        if defaultEscapes {
            lines.append("// PDO before PHP 8.4 reads '\\' as a string that doesn’t end, so UESCAPE '\\' is left out: a U&'…' string or")
            lines.append("// U&\"…\" name has the backslash as its escape character without it.")
        }
        lines += phpQuery(sql)
        lines.append("")
        if databaseInEnvironment {
            lines.append("// PDO turns every semicolon in a DSN into a space, so the database’s name goes to libpq in PGDATABASE.")
            lines.append("putenv(" + PHPQueryCode.string("PGDATABASE=" + input.database) + ");")
        }
        lines.append("$dsn = " + PHPQueryCode.string("pgsql:" + settings.joined(separator: ";")) + ";")
        let user = input.user.isEmpty ? "null" : PHPQueryCode.string(input.user)
        var password = input.usesPassword ? "getenv(\"" + PGQueryCodeInput.passwordVariable + "\") ?: null" : "null"
        if let region = input.iamRegion {
            lines += input.tokenComment("// ")
            lines += ["$generator = new AuthTokenGenerator(CredentialProvider::defaultProvider());",
                      "$token = $generator->createToken(" + PHPQueryCode.string(input.host + ":\(input.port)") + ", " + PHPQueryCode.string(region) + ", "
                        + PHPQueryCode.string(input.user) + ");"]
            password = "$token"
        }
        lines.append("$pdo = new PDO($dsn, " + user + ", " + password + ", [")
        lines.append("    PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION,")
        lines.append("]);")
        lines.append("")
        lines.append("$statement = $pdo->prepare($query);")
        let values = order.map { input.parameters[$0 - 1].map(PHPQueryCode.string) ?? "null" }
        lines.append("$statement->execute([" + values.joined(separator: ", ") + "]);")
        lines += [
            "if ($statement->columnCount() === 0) {",
            "    echo $statement->rowCount(), \" rows\\n\";",
            "}",
            "while ($row = $statement->fetch(PDO::FETCH_ASSOC)) {",
            "    print_r($row);",
            "}",
        ]
        return lines
    }

    /// `$query = …`: a nowdoc, which reads its text as written, for SQL of several lines when no line of it would end
    /// the nowdoc; a string otherwise.
    private static func phpQuery(_ sql: String) -> [String] {
        let lines = sql.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > 1, !lines.contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("SQL") }), !sql.unicodeScalars.contains("\r") else {
            return ["$query = " + PHPQueryCode.string(sql) + ";"]
        }
        return ["$query = <<<'SQL'"] + lines.map(String.init) + ["SQL;"]
    }

    // MARK: Rust

    static func rust(_ input: PGQueryCodeInput) -> [String] {
        let usesTLS = input.sslMode.requiresTLS
        let rows = PGQueryCodeSQL.returnsRows(input.sql)
        var lines = ["// Cargo.toml: tokio (with the \"macros\" and \"rt-multi-thread\" features), tokio-postgres" + (input.parameters.isEmpty ? "" : ", bytes")
            + (usesTLS ? ", native-tls, postgres-native-tls" : "") + (input.iamRegion == nil ? "" : ", aws-config, aws-sdk-rds") + "."]
        // In the order rustfmt sorts them.
        if input.iamRegion != nil {
            lines += ["use aws_config::BehaviorVersion;", "use aws_sdk_rds::auth_token::{AuthTokenGenerator, Config as AuthTokenConfig};",
                      "use aws_sdk_rds::config::Region;"]
        }
        if !input.parameters.isEmpty { lines.append("use bytes::BytesMut;") }
        if usesTLS { lines += ["use native_tls::TlsConnector;", "use postgres_native_tls::MakeTlsConnector;"] }
        lines.append("use std::error::Error;")
        lines.append("use tokio_postgres::config::SslMode;")
        if !input.parameters.isEmpty { lines.append("use tokio_postgres::types::{to_sql_checked, Format, IsNull, ToSql, Type};") }
        lines.append(usesTLS ? "use tokio_postgres::Config;" : "use tokio_postgres::{Config, NoTls};")
        lines.append("")
        if rows {
            lines.append("// Each row comes back as JSON text, which prints whatever the columns' types.")
            lines.append("const QUERY: &str = " + rustRaw("SELECT row_to_json(result)::text FROM (\n" + input.sql + "\n) AS result") + ";")
        } else {
            lines.append("const QUERY: &str = " + rustRaw(input.sql) + ";")
        }
        lines.append("")
        if !input.parameters.isEmpty {
            lines += [
                "/// A parameter sent as text, for the server to read as the type it needs.",
                "#[derive(Debug)]",
                "struct Text(Option<&'static str>);",
                "",
                "impl ToSql for Text {",
                "    fn to_sql(&self, _: &Type, out: &mut BytesMut) -> Result<IsNull, Box<dyn Error + Sync + Send>> {",
                "        match self.0 {",
                "            Some(text) => {",
                "                out.extend_from_slice(text.as_bytes());",
                "                Ok(IsNull::No)",
                "            }",
                "            None => Ok(IsNull::Yes),",
                "        }",
                "    }",
                "",
                "    fn accepts(_: &Type) -> bool {",
                "        true",
                "    }",
                "",
                "    fn encode_format(&self, _: &Type) -> Format {",
                "        Format::Text",
                "    }",
                "",
                "    to_sql_checked!();",
                "}",
                "",
            ]
        }
        lines += ["#[tokio::main]", "async fn main() -> Result<(), Box<dyn Error>> {"]
        if let region = input.iamRegion {
            // The library’s errors are boxed as Send and Sync, which `?` doesn’t turn into main’s error, so they go on as text.
            lines += input.tokenComment("    // ")
            lines += [
                "    let aws_config = aws_config::defaults(BehaviorVersion::latest())",
                "        .region(Region::new(" + rustString(region) + "))",
                "        .load()",
                "        .await;",
                "    let token_config = AuthTokenConfig::builder()",
                "        .hostname(" + rustString(input.host) + ")",
                "        .port(\(input.port))",
                "        .username(" + rustString(input.user) + ")",
                "        .build()",
                "        .map_err(|error| error.to_string())?;",
                "    let token = AuthTokenGenerator::new(token_config)",
                "        .auth_token(&aws_config)",
                "        .await",
                "        .map_err(|error| error.to_string())?;",
            ]
        }
        lines += ["    let mut config = Config::new();", "    config"]
        lines.append("        .host(" + rustString(input.host) + ")")
        lines.append("        .port(\(input.port))")
        lines.append("        .dbname(" + rustString(input.database) + ")")
        if !input.user.isEmpty { lines.append("        .user(" + rustString(input.user) + ")") }
        if input.usesPassword { lines.append("        .password(std::env::var(\"" + PGQueryCodeInput.passwordVariable + "\").unwrap_or_default())") }
        if input.iamRegion != nil { lines.append("        .password(token.as_str())") }
        lines.append("        .ssl_mode(SslMode::" + (input.sslMode == .disable ? "Disable" : usesTLS ? "Require" : "Prefer") + ");")
        if usesTLS {
            let builder = input.sslMode == .require ? "TlsConnector::builder().danger_accept_invalid_certs(true).build()?" : "TlsConnector::builder().build()?"
            lines.append("    let (client, connection) = config.connect(MakeTlsConnector::new(" + builder + ")).await?;")
        } else {
            lines.append("    let (client, connection) = config.connect(NoTls).await?;")
        }
        lines += [
            "    tokio::spawn(async move {",
            "        if let Err(error) = connection.await {",
            "            eprintln!(\"connection error: {error}\");",
            "        }",
            "    });",
            "",
        ]
        let parameters: String
        if input.parameters.isEmpty {
            parameters = "&[]"
        } else {
            let values = input.parameters.map { "&Text(" + ($0.map { "Some(" + rustString($0) + ")" } ?? "None") + ")" }
            lines.append("    let parameters: [&(dyn ToSql + Sync); \(values.count)] = [" + values.joined(separator: ", ") + "];")
            parameters = "&parameters"
        }
        if rows {
            lines += [
                "    for row in client.query(QUERY, " + parameters + ").await? {",
                "        let json: String = row.get(0);",
                "        println!(\"{json}\");",
                "    }",
            ]
        } else {
            lines += [
                "    let count = client.execute(QUERY, " + parameters + ").await?;",
                "    println!(\"{count} rows\");",
            ]
        }
        lines += ["    Ok(())", "}"]
        return lines
    }

    /// A raw string, with enough `#`s that nothing in it ends it early.
    private static func rustRaw(_ text: String) -> String {
        guard !text.unicodeScalars.contains(where: { $0 != "\n" && $0 != "\t" && QueryCodeText.needsEscape($0) }) else { return rustString(text) }
        var hashes = "#"
        while PGQueryCodeSQL.holds(text, "\"" + hashes) { hashes += "#" }
        return "r" + hashes + "\"" + text + "\"" + hashes
    }

    /// A string literal: quotes and backslashes escaped, invisible characters as `\u{…}`.
    static func rustString(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default:
                if QueryCodeText.needsEscape(scalar) {
                    result += "\\u{" + String(scalar.value, radix: 16) + "}"
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result + "\""
    }
}
