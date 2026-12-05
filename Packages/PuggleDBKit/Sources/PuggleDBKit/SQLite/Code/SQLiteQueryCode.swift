import Foundation

// MARK: Query Code

/// A SQLite statement as a program in another language, each with the language's usual SQLite library. The program
/// opens the connection's file the connection's way (read-only or immutable, foreign keys, how long it waits for a lock,
/// the attached databases), runs the statement with its parameters, and prints its rows, or how many rows it changed.
public enum SQLiteQueryCode {
    /// The languages, each with the library its program uses.
    public enum Language: String, Hashable, Sendable, CaseIterable, Identifiable {
        case python, javascript, java, csharp, go, ruby, php, rust, swift

        public var id: Self { self }

        /// The language itself, so the languages fill a picker.
        public var displayName: String {
            switch self {
            case .python: "Python"
            case .javascript: "JavaScript (Node.js)"
            case .java: "Java"
            case .csharp: "C#"
            case .go: "Go"
            case .ruby: "Ruby"
            case .php: "PHP"
            case .rust: "Rust"
            case .swift: "Swift"
            }
        }

        /// The extension of a file holding the program.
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
            case .swift: "swift"
            }
        }

        /// The library the program uses: Python's own module, the Node.js package, the JDBC driver, the .NET package, the
        /// Go driver, the Ruby gem, PHP's PDO driver, the Rust crate, and the SQLite that comes with macOS.
        public var libraryName: String {
            switch self {
            case .python: "sqlite3"
            case .javascript: "better-sqlite3"
            case .java: "SQLite JDBC"
            case .csharp: "Microsoft.Data.Sqlite"
            case .go: "go-sqlite3"
            case .ruby: "sqlite3"
            case .php: "PDO_SQLITE"
            case .rust: "rusqlite"
            case .swift: "SQLite3"
            }
        }
    }

    /// A complete program that opens the profile's file and its attached databases the connection's way, runs `sql` with
    /// its parameters (typed as the console sends them: whole numbers, real numbers, bytes or text), and prints its rows,
    /// or how many rows it changed. Every parameter is written `?` and given its value in order (a name used twice, twice),
    /// except in C#, whose library binds by name: there names stay and `?`s are numbered. The libraries run one statement
    /// at a time, so of several statements the program runs the first. What a library can't do the connection's way is
    /// said in a comment at the top, with what the program does instead.
    public static func generate(sql: String, parameters: [RelationalParameter], profile: SQLiteProfile, language: Language) -> String {
        SQLiteQueryCodePrograms.program(SQLiteQueryCodeInput(sql: sql, parameters: parameters, profile: profile), language: language)
    }
}

/// What every program states: the file and how it opens, the statement, and its parameters' values.
struct SQLiteQueryCodeInput {
    /// A parameter's value as the program writes it.
    enum Value: Hashable {
        case null
        case integer(Int64)
        case real(Double)
        case text(String)
        case blob([UInt8])
    }

    /// A parameter as the statement writes it (`?`, `?2`, `:id`), SQLite's number for it, and its value.
    struct Placeholder {
        var range: NSRange
        var text: String
        var number: Int
        var isNamed: Bool
        var value: Value
    }

    /// An attached database: its name on the connection and its file.
    struct Attachment {
        var schema: String
        var path: String
        var isReadOnly: Bool
    }

    var path: String
    var isReadOnly: Bool
    var isImmutable: Bool
    var enforcesForeignKeys: Bool
    var busyTimeoutMilliseconds: Int
    var attachments: [Attachment]
    /// How many statements the SQL holds; the program runs the first.
    var statementCount: Int
    /// The statement returns rows (a SELECT, VALUES, PRAGMA or EXPLAIN, or one with RETURNING).
    var returnsRows: Bool
    var placeholders: [Placeholder]
    /// The parameters given no value, as written: the program sends NULL for them.
    var missing: [String]
    private let source: SQLiteSource
    private let end: Int

    init(sql: String, parameters: [RelationalParameter], profile: SQLiteProfile) {
        path = profile.path
        isImmutable = profile.isImmutable
        isReadOnly = profile.isReadOnly || profile.isImmutable
        enforcesForeignKeys = profile.enforcesForeignKeys
        busyTimeoutMilliseconds = max(profile.busyTimeoutMilliseconds, 0)
        // An attachment opens read-only with a read-only file too, as SQLite opens it with the connection's own flags.
        attachments = profile.attachments.map { Attachment(schema: $0.schemaName, path: $0.path, isReadOnly: $0.isReadOnly || profile.isReadOnly) }
        source = SQLiteSource(sql)
        let statements = Self.statements(in: source)
        statementCount = statements.count
        end = statements.count > 1 ? statements.firstEnd ?? source.units.count : source.units.count
        returnsRows = Self.returnsRows(source, before: end)

        // SQLite's numbers: `?` the next after the largest so far, `?NNN` its own, a name the next at its first use. Values
        // go as the console binds them: a name by name, a number from the values without names, in order.
        let positional = parameters.filter { $0.name == nil }
        var largest = 0
        var numbers: [String: Int] = [:]
        var placeholders: [Placeholder] = []
        var missing: [String] = []
        for token in source.tokens where token.kind == .parameter && token.location < end {
            let text = source.text(of: token)
            let isNamed = !text.hasPrefix("?")
            let number: Int
            if !isNamed {
                number = text == "?" ? largest + 1 : Int(text.dropFirst()) ?? largest + 1
            } else if let known = numbers[text] {
                number = known
            } else {
                number = largest + 1
                numbers[text] = number
            }
            largest = max(largest, number)
            let parameter: RelationalParameter? = if isNamed {
                parameters.first { $0.name == text } ?? parameters.first { $0.name.map(Self.bare) == Self.bare(text) }
            } else {
                positional.indices.contains(number - 1) ? positional[number - 1] : nil
            }
            let written = isNamed ? text : "?\(number)"
            if parameter == nil, !missing.contains(written) { missing.append(written) }
            placeholders.append(Placeholder(range: token.range, text: text, number: number, isNamed: isNamed, value: Self.value(of: parameter)))
        }
        self.placeholders = placeholders
        self.missing = missing
    }

    /// The statement with every parameter written `?`, and the values in order of use.
    var anonymous: (sql: String, values: [Value]) {
        (rewritten { _ in "?" }, placeholders.map(\.value))
    }

    /// The statement with names kept and `?` and `?NNN` numbered `?1`, `?2`… so that SQLite numbers every parameter in
    /// order of first use, without gaps; and each parameter's name (`?1`, `:id`) and value, once, in that order.
    var named: (sql: String, values: [(name: String, value: Value)]) {
        var names: [String: String] = [:]
        var values: [(name: String, value: Value)] = []
        let sql = rewritten { index in
            let placeholder = placeholders[index]
            let key = placeholder.isNamed ? placeholder.text : "?\(placeholder.number)"
            if let name = names[key] { return name }
            let name = placeholder.isNamed ? placeholder.text : "?\(values.count + 1)"
            names[key] = name
            values.append((name, placeholder.value))
            return name
        }
        return (sql, values)
    }

    /// The statement with each parameter replaced by `marker(its index in placeholders)`, without the space around it.
    private func rewritten(_ marker: (Int) -> String) -> String {
        var result = ""
        var position = 0
        for (index, placeholder) in placeholders.enumerated() {
            result += source.text(NSRange(location: position, length: placeholder.range.location - position)) + marker(index)
            position = placeholder.range.location + placeholder.range.length
        }
        result += source.text(NSRange(location: position, length: end - position))
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `ATTACH DATABASE '…' AS name`: with `uri`, a read-only attachment's file as a URI that opens it read-only (the
    /// connection must take URIs); its path otherwise.
    func attachStatement(_ attachment: Attachment, uri: Bool) -> String {
        let file = uri && attachment.isReadOnly ? Self.uri(attachment.path, readOnly: true, immutable: false) : attachment.path
        return "ATTACH DATABASE " + SQLiteNames.literal(file) + " AS " + SQLiteNames.quoted(attachment.schema)
    }

    /// The attachments a library that takes no URIs opens read-write although they're read-only.
    var readOnlyAttachments: [String] {
        isReadOnly ? [] : attachments.filter(\.isReadOnly).map(\.schema)
    }

    /// The main file as a URI that opens it read-only or immutable, or its path for a library that opens it so itself.
    func database(asURI: Bool) -> String {
        asURI ? Self.uri(path, readOnly: isReadOnly, immutable: isImmutable) : path
    }

    // MARK: Reading the SQL

    /// A file's URI: `file:` and the path, each byte other than a letter, digit or `-._~/` written `%XX`, then
    /// `mode=ro` and `immutable=1` as asked.
    static func uri(_ path: String, readOnly: Bool, immutable: Bool) -> String {
        let plain = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/".utf8)
        var result = "file:"
        for byte in path.utf8 {
            result += plain.contains(byte) ? String(UnicodeScalar(byte)) : "%" + QueryCodeText.hexDigits(byte, width: 2, uppercase: true)
        }
        var settings: [String] = []
        if readOnly || immutable { settings.append("mode=ro") }
        if immutable { settings.append("immutable=1") }
        return settings.isEmpty ? result : result + "?" + settings.joined(separator: "&")
    }

    /// How many statements the SQL holds, and where the first one's `;` is, read as SQLite reads them: a `;` ends a
    /// statement, except inside a trigger's BEGIN … END.
    static func statements(in source: SQLiteSource) -> (count: Int, firstEnd: Int?) {
        var count = 0
        var firstEnd: Int?
        var words: [String] = []
        var hasContent = false
        var inBody = false
        var cases = 0
        for token in source.tokens where token.kind != .comment {
            if source.isMark(token, ";"), !inBody {
                if hasContent {
                    count += 1
                    if firstEnd == nil { firstEnd = token.location }
                }
                hasContent = false
                words = []
                continue
            }
            hasContent = true
            guard let word = source.word(token) else { continue }
            if words.count < 3 { words.append(word) }
            guard words.first == "create", words.dropFirst().contains("trigger") else { continue }
            if !inBody, word == "begin" {
                inBody = true
                cases = 0
            } else if inBody, word == "case" {
                cases += 1
            } else if inBody, word == "end" {
                if cases > 0 { cases -= 1 } else { inBody = false }
            }
        }
        if hasContent { count += 1 }
        return (count, firstEnd)
    }

    /// Whether the statement before `end` returns rows: a SELECT, VALUES, PRAGMA or EXPLAIN, a WITH that leads to a
    /// SELECT, or a statement with RETURNING.
    static func returnsRows(_ source: SQLiteSource, before end: Int) -> Bool {
        var depth = 0
        var verb: String?
        var isFirst = true
        for token in source.tokens where token.kind != .comment && token.location < end {
            if source.isMark(token, "(") {
                depth += 1
            } else if source.isMark(token, ")") {
                depth -= 1
            } else if depth == 0, let word = source.word(token) {
                if isFirst {
                    if ["select", "values", "pragma", "explain"].contains(word) { return true }
                    if word != "with" { verb = word }
                } else if verb == nil, ["select", "values", "insert", "replace", "update", "delete"].contains(word) {
                    if word == "select" || word == "values" { return true }
                    verb = word
                } else if word == "returning" {
                    return true
                }
            }
            isFirst = false
        }
        return false
    }

    /// A parameter's value as the console binds it: a whole number for integer and boolean types, a real number for
    /// floating-point ones, bytes for binary ones written `0x…`, text otherwise; NULL without a value.
    static func value(of parameter: RelationalParameter?) -> Value {
        guard let parameter, let text = parameter.value else { return .null }
        switch parameter.type?.category {
        case .integer?, .boolean?:
            if let number = Int64(text) { return .integer(number) }
        case .floatingPoint?:
            if let number = Double(text) { return .real(number) }
        case .binary?:
            if let bytes = SQLiteValueModel.bytes(ofHex: text) { return .blob(bytes) }
        default:
            break
        }
        return .text(text)
    }

    private static func bare(_ name: String) -> String {
        guard let first = name.first, ":@$".contains(first) else { return name }
        return String(name.dropFirst())
    }
}
