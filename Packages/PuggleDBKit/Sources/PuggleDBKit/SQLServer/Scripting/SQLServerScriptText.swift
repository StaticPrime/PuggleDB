import Foundation

/// The T-SQL text scripting writes: bracketed names, `N'…'` literals that survive a backslash before a line break, type
/// names as SQL Server prints them, and scripts of batches that each end with a `GO` line.
enum SQLServerScriptText {
    // MARK: Names

    /// `[name]`, with `]` doubled.
    static func quote(_ name: String) -> String {
        "[" + ScalarText.doubling("]", in: name) + "]"
    }

    /// `[schema].[name]`, or `[name]` alone when there’s no schema.
    static func qualified(_ schema: String, _ name: String) -> String {
        schema.isEmpty ? quote(name) : quote(schema) + "." + quote(name)
    }

    /// `[schema].[name]` for an object.
    static func qualified(_ ref: RelationalObjectRef) -> String {
        qualified(ref.schema, ref.name)
    }

    /// `[schema].[table].[name]`: a column’s, index’s or statistic’s name as `sp_rename` and `DROP STATISTICS` take it.
    static func qualified(_ ref: RelationalObjectRef, _ name: String) -> String {
        qualified(ref) + "." + quote(name)
    }

    /// "schema.name", unquoted: for notes and progress, never for SQL.
    static func display(_ schema: String?, _ name: String) -> String {
        guard let schema, !schema.isEmpty else { return name }
        return schema + "." + name
    }

    // MARK: Literals

    /// `N'it''s'`. Inside a T-SQL string a backslash just before a line break joins the two lines and both disappear,
    /// so the literal is split right after such a backslash and the pieces are joined with `+`, the first one made
    /// `nvarchar(max)` so the joined text isn’t cut at 4,000 characters.
    static func literal(_ text: String) -> String {
        var pieces: [String] = []
        var current = String.UnicodeScalarView()
        var previous: Unicode.Scalar?
        for scalar in text.unicodeScalars {
            if previous == "\\", scalar == "\n" || scalar == "\r" {
                pieces.append(String(current))
                current = String.UnicodeScalarView()
            }
            current.append(scalar)
            previous = scalar
        }
        pieces.append(String(current))
        let quoted = pieces.map { "N'" + ScalarText.doubling("'", in: $0) + "'" }
        guard quoted.count > 1 else { return quoted[0] }
        return "CAST(" + quoted[0] + " AS nvarchar(max)) + " + quoted.dropFirst().joined(separator: " + ")
    }

    /// `NULL`, or the text as a literal.
    static func literal(_ text: String?) -> String {
        text.map { literal($0) } ?? "NULL"
    }

    /// Whether `literal` splits the text: it has a backslash right before a line break.
    static func splits(_ text: String) -> Bool {
        var previous: Unicode.Scalar?
        for scalar in text.unicodeScalars {
            if previous == "\\", scalar == "\n" || scalar == "\r" { return true }
            previous = scalar
        }
        return false
    }

    /// Why text can’t go where T-SQL takes only quoted text, not even a variable (a module’s EXECUTE AS, a FileTable’s
    /// directory), as a sentence naming it `subject` and what the place takes; nil when `literal` writes it as one
    /// literal.
    static func quotedOnlyProblem(_ text: String, _ subject: String, takes what: String) -> String? {
        splits(text) ? TSQLText.lineEndProblem(subject, takes: what) : nil
    }

    /// Variables for text a script puts where T-SQL takes no expression, which a split literal is (a procedure’s
    /// argument, DBCC’s): `TSQLVariables` writing the script’s own literals, skipping the names in `avoiding`.
    static func variables(after count: Int = 0, avoiding names: [String] = []) -> TSQLVariables {
        TSQLVariables(after: count, avoiding: names, literal: { literal($0) }, needsVariable: { splits($0) })
    }

    /// A batch of its own that puts text where T-SQL takes no expression: `write` gets the script’s variables, and
    /// the ones it uses are declared before what it writes.
    static func declaring(_ write: (inout TSQLVariables) -> String) -> String {
        var variables = variables()
        let statement = write(&variables)
        return variables.statement(statement)
    }

    /// A plain `'…'` literal for text the server reads as an option rather than a value (a mask function, an
    /// algorithm’s name), quotes doubled.
    static func plainLiteral(_ text: String) -> String {
        "'" + ScalarText.doubling("'", in: text) + "'"
    }

    // MARK: Types

    /// A system type as T-SQL writes it from the catalog’s numbers: `nvarchar(40)` (whose length the catalog counts in
    /// bytes), `varbinary(max)`, `decimal(10, 2)`, `datetime2(3)`; types without a size by their name alone.
    static func systemTypeName(_ name: String, maxLength: Int, precision: Int, scale: Int) -> String {
        switch name.lowercased() {
        case "varchar", "char", "varbinary", "binary":
            return maxLength == -1 ? name + "(max)" : name + "(\(maxLength))"
        case "nvarchar", "nchar":
            return maxLength == -1 ? name + "(max)" : name + "(\(maxLength / 2))"
        case "decimal", "numeric":
            return name + "(\(precision), \(scale))"
        case "datetime2", "time", "datetimeoffset":
            return name + "(\(scale))"
        case "float":
            return precision == 53 || precision == 0 ? name : name + "(\(precision))"
        default:
            return name
        }
    }

    /// A column’s or parameter’s type: a system type with its size; a user-defined type (alias, CLR or table type)
    /// schema-qualified in brackets; `xml` with its schema collection; `vector` with its dimensions.
    static func typeName(_ name: String, schema: String?, isUserDefined: Bool, maxLength: Int, precision: Int, scale: Int,
                         xmlCollection: (schema: String, name: String, isDocument: Bool)? = nil,
                         vector: (dimensions: Int, baseType: String?)? = nil) -> String {
        if isUserDefined { return qualified(schema ?? "", name) }
        if name.lowercased() == "xml", let xmlCollection {
            return "xml(" + (xmlCollection.isDocument ? "DOCUMENT " : "CONTENT ") + qualified(xmlCollection.schema, xmlCollection.name) + ")"
        }
        if name.lowercased() == "vector", let vector {
            guard let base = vector.baseType?.lowercased(), base != "float32" else { return "vector(\(vector.dimensions))" }
            return "vector(\(vector.dimensions), \(base))"
        }
        return systemTypeName(name, maxLength: maxLength, precision: precision, scale: scale)
    }

    /// A type name the way plans compare them: lower case, without spaces or brackets ("decimal(10, 2)" and
    /// "DECIMAL(10,2)" are the same).
    static func normalizedType(_ type: String) -> String {
        type.lowercased().filter { !$0.isWhitespace && $0 != "[" && $0 != "]" }
    }

    /// The base type of a type as written, without its size: "nvarchar" for "nvarchar(40)".
    static func baseType(_ type: String) -> String {
        let normalized = normalizedType(type)
        return String(normalized.prefix { $0 != "(" })
    }

    // MARK: Batches

    /// What CREATE or ALTER makes when the statement must be the first in its batch; SCHEMA, DEFAULT and RULE only
    /// with CREATE.
    private static let modules: Set<String> = ["view", "procedure", "proc", "function", "trigger"]
    private static let createdAlone: Set<String> = ["schema", "default", "rule"]

    /// Whether a statement must start its batch, comments before it aside: CREATE, ALTER or CREATE OR ALTER of a view,
    /// procedure, function or trigger, and CREATE SCHEMA, DEFAULT or RULE.
    static func startsItsBatch(_ statement: String) -> Bool {
        let list = SQLServerBuilderTokens.List(statement)
        switch list.word(0) {
        case "create":
            let what = list.isWord(1, "or") && list.isWord(2, "alter") ? list.word(3) : list.word(1)
            return what.map { modules.contains($0) || createdAlone.contains($0) } ?? false
        case "alter":
            return list.word(1).map(modules.contains) ?? false
        default:
            return false
        }
    }

    // MARK: Expressions

    /// The expression wrapped in parentheses unless one pair already wraps all of it, as CHECK and DEFAULT want:
    /// `([Price]>(0))` stays, `Price > 0` becomes `(Price > 0)`.
    static func parenthesized(_ expression: String) -> String {
        let text = expression.trimmingCharacters(in: .whitespacesAndNewlines)
        return isWrapped(text) ? text : "(" + text + ")"
    }

    /// Whether the first character is an opening parenthesis that closes at the last character, strings, quoted names
    /// and comments skipped.
    static func isWrapped(_ text: String) -> Bool {
        let characters = Array(text.unicodeScalars)
        guard characters.first == "(", characters.last == ")" else { return false }
        var depth = 0
        var index = 0
        while index < characters.count {
            let character = characters[index]
            switch character {
            case "'", "\"":
                index = skipQuoted(characters, from: index, closing: character)
                continue
            case "[":
                index = skipQuoted(characters, from: index, closing: "]")
                continue
            case "(":
                depth += 1
            case ")":
                depth -= 1
                if depth == 0, index != characters.count - 1 { return false }
            default:
                break
            }
            index += 1
        }
        return depth == 0
    }

    /// The index just after a quoted stretch that starts at `start`, a doubled closing character counting as one.
    private static func skipQuoted(_ characters: [Unicode.Scalar], from start: Int, closing: Unicode.Scalar) -> Int {
        var index = start + 1
        while index < characters.count {
            if characters[index] == closing {
                if index + 1 < characters.count, characters[index + 1] == closing {
                    index += 2
                    continue
                }
                return index + 1
            }
            index += 1
        }
        return index
    }

    /// Whether a definition the server stores (a check’s, a computed column’s, a filter’s) names a column: the server
    /// writes column names in brackets there, so `[Price]` is looked for, `]` doubled.
    static func mentions(_ definition: String, column: String) -> Bool {
        definition.range(of: quote(column), options: .caseInsensitive) != nil
    }

    // MARK: Scripts

    /// Batches joined into a script: each ends with a `GO` line, a blank line separates them, and the script ends with
    /// a line break. Empty batches are left out.
    static func script(_ batches: [String]) -> String {
        let kept = batches.map { $0.trimmingCharacters(in: .newlines) }.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !kept.isEmpty else { return "" }
        return kept.map { $0 + "\nGO\n" }.joined(separator: "\n")
    }

    /// A comment line for a script: `-- text`, each line of the text its own comment, however its lines end (the text may
    /// hold names, and a name may hold any line break).
    static func comment(_ text: String) -> String {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { "-- " + $0 }.joined(separator: "\n")
    }
}
