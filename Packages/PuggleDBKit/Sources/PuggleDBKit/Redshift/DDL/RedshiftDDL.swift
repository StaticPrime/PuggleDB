import Foundation

/// Names as Redshift's DDL writes them (dg/r_names.html). A name read from Redshift is written as it is, in double
/// quotes when it needs them. A name typed for something new is folded to lower case first, since Redshift folds every
/// name, quoted or not, unless the session keeps names' case (`enable_case_sensitive_identifier`): so a statement shows
/// the name Redshift will keep.
public struct RedshiftDDLNames: Hashable, Sendable {
    /// The session keeps the case of names in double quotes.
    public let isCaseSensitive: Bool

    public init(isCaseSensitive: Bool = false) {
        self.isCaseSensitive = isCaseSensitive
    }

    /// The names a dialect's session writes.
    public init(_ dialect: RedshiftDialect) {
        self.init(isCaseSensitive: dialect.isCaseSensitiveIdentifier)
    }

    private var dialect: RedshiftDialect { RedshiftDialect(isCaseSensitiveIdentifier: isCaseSensitive) }

    /// A name read from Redshift, as SQL refers to it: as it is when it's plain lower case, otherwise in double quotes.
    public func quoted(_ name: String) -> String {
        dialect.quoteIdentifier(name)
    }

    /// An object's name as DDL writes it, `schema.name`, each part quoted as it needs: DDL makes and changes objects in
    /// the database the connection is in, so the database isn't named.
    public func qualified(_ ref: RelationalObjectRef) -> String {
        qualified(schema: ref.schema, name: ref.name)
    }

    /// `schema.name`, or the name alone without a schema.
    public func qualified(schema: String, name: String) -> String {
        schema.isEmpty ? quoted(name) : quoted(schema) + "." + quoted(name)
    }

    /// The name Redshift keeps for one typed for something new: trimmed and, unless the session keeps case, its ASCII
    /// letters in lower case (Redshift folds only those).
    public func newName(_ typed: String) -> String {
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return isCaseSensitive ? trimmed : RedshiftDDLText.folded(trimmed)
    }

    /// A name typed for something new as SQL writes it: folded (`newName`), then quoted as it needs.
    public func quotedNew(_ typed: String) -> String {
        quoted(newName(typed))
    }

    /// Whether two names are one to Redshift: the same once folded as the session folds them.
    public func same(_ lhs: String, _ rhs: String) -> Bool {
        ScalarName.same(newName(lhs), newName(rhs))
    }
}

/// Small pieces of text the DDL area reads and writes.
enum RedshiftDDLText {
    /// The text without the white space around it; nil when that leaves nothing.
    static func nonEmpty(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    /// A name without the double quotes around it, doubled quotes inside made one: `"Order ""Lines"""` is
    /// `Order "Lines"`. A bare name is returned as it is.
    static func unquoted(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, trimmed.hasPrefix("\""), trimmed.hasSuffix("\"") else { return trimmed }
        return String(trimmed.dropFirst().dropLast()).replacingOccurrences(of: "\"\"", with: "\"")
    }

    /// A name's ASCII letters in lower case, the rest as it is ("Ünal" stays "Ünal"), as Redshift folds names.
    static func folded(_ name: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            if ("A"..."Z").contains(scalar), let lower = Unicode.Scalar(scalar.value + 32) {
                scalars.append(lower)
            } else {
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    /// Text split at its commas outside parentheses, quotes and strings, each piece trimmed.
    static func splitTopLevel(_ text: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var depth = 0
        var quote: Character?
        for character in text {
            if let open = quote {
                current.append(character)
                if character == open { quote = nil }
                continue
            }
            switch character {
            case "\"", "'":
                quote = character
                current.append(character)
            case "(":
                depth += 1
                current.append(character)
            case ")":
                depth -= 1
                current.append(character)
            case "," where depth == 0:
                parts.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
                current = ""
            default:
                current.append(character)
            }
        }
        parts.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
        return parts.filter { !$0.isEmpty }
    }

    /// A whole number as it's written (digits, maybe after a minus); nil for anything else.
    static func wholeNumber(_ text: String?) -> String? {
        guard let text = nonEmpty(text) else { return nil }
        let digits = text.hasPrefix("-") ? text.dropFirst() : Substring(text)
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return text
    }

    /// Whether `words` (a statement's keywords, `RedshiftDDLScanner.Token.keyword`) hold `sequence` one after another.
    static func contains(_ sequence: [String], in words: [String]) -> Bool {
        guard !sequence.isEmpty, words.count >= sequence.count else { return false }
        return (0...(words.count - sequence.count)).contains { start in
            sequence.indices.allSatisfy { words[start + $0] == sequence[$0] }
        }
    }

    /// Items as a sentence lists them: “a”, “a and b”, “a, b and c”.
    static func list(_ items: [String]) -> String {
        guard let last = items.last else { return "" }
        return items.count == 1 ? last : items.dropLast().joined(separator: ", ") + " and " + last
    }

    /// A statement without the white space around it and the semicolons it ends with.
    static func withoutClosingSemicolons(_ statement: String) -> String {
        var text = statement.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix(";") {
            text.removeLast()
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    /// UTF-8 bytes at most `limit`, cut at a character's end: Redshift's names are at most 127 bytes.
    static func prefix(_ text: String, bytes limit: Int) -> String {
        var result = ""
        var count = 0
        for character in text {
            let size = String(character).utf8.count
            guard count + size <= limit else { break }
            result.append(character)
            count += size
        }
        return result
    }
}

/// Redshift's DDL text: column definitions, CREATE TABLE with its layout, constraints, comments, and the words each kind
/// of object takes (dg/r_CREATE_TABLE_NEW.html, dg/r_COMMENT.html).
enum RedshiftDDL {
    /// The longest name Redshift keeps, in bytes.
    static let maxNameBytes = 127

    /// A column's definition. In CREATE TABLE: `name type [DEFAULT expr | IDENTITY(seed, step) | GENERATED BY DEFAULT AS
    /// IDENTITY(seed, step)] [ENCODE e] [COLLATE c] [NOT NULL]`. In ALTER TABLE … ADD (`isAdded`), which takes no identity:
    /// `name type [DEFAULT expr] [ENCODE e] [NOT NULL] [COLLATE c]`. An identity's IDENTITY is GENERATED ALWAYS's
    /// counterpart (`isAlways`).
    static func column(_ draft: RelationalColumnDraft, names: RedshiftDDLNames, encoding: RedshiftEncoding? = nil, isAdded: Bool = false) -> String {
        var text = names.quotedNew(draft.name) + " " + typeText(draft.type)
        if !isAdded, let identity = draft.identity {
            let numbers = "(" + number(identity.seed) + ", " + number(identity.increment) + ")"
            text += identity.isAlways ? " IDENTITY" + numbers : " GENERATED BY DEFAULT AS IDENTITY" + numbers
        } else if let value = RedshiftDDLText.nonEmpty(draft.defaultExpression) {
            text += " DEFAULT " + value
        }
        if let encoding { text += " ENCODE " + encoding.keyword }
        let collate = collation(draft.collation).map { " COLLATE " + $0 } ?? ""
        if !isAdded { text += collate }
        if !draft.isNullable { text += " NOT NULL" }
        if isAdded { text += collate }
        return text
    }

    /// A type as written, without the space around it; VARCHAR(256) for none.
    static func typeText(_ type: String) -> String {
        RedshiftDDLText.nonEmpty(type) ?? "varchar(256)"
    }

    /// A seed or step as written: a whole number, 1 for anything else (the planner refuses those first).
    static func number(_ text: String) -> String {
        RedshiftDDLText.wholeNumber(text) ?? "1"
    }

    /// A column's collation as COLLATE takes it: CASE_SENSITIVE or CASE_INSENSITIVE (CS and CI too); nil for none, and for
    /// anything else, which Redshift's COLLATE doesn't take.
    static func collation(_ text: String?) -> String? {
        guard let text = RedshiftDDLText.nonEmpty(text)?.uppercased() else { return nil }
        switch text {
        case "CASE_SENSITIVE", "CS": return "CASE_SENSITIVE"
        case "CASE_INSENSITIVE", "CI": return "CASE_INSENSITIVE"
        default: return nil
        }
    }

    /// CREATE TABLE with its columns and constraints one to a line, then BACKUP NO and the layout's DISTSTYLE, DISTKEY,
    /// SORTKEY and ENCODE AUTO, each on a line of its own; without a layout, Redshift picks them (AUTO). A NONE sort key
    /// isn't written: only ALTER SORTKEY NONE makes one (`RedshiftTableAlter.sortKey`).
    static func createTable(_ ref: RelationalObjectRef, columns: [RelationalColumnDraft], constraints: [RelationalConstraintDraft] = [],
                            layout: RedshiftTableLayout?, names: RedshiftDDLNames, ifNotExists: Bool = false) -> String {
        let lines = columns.map { column($0, names: names, encoding: layout?.encoding(of: $0.name)) }
            + constraints.compactMap { constraint($0, names: names) }
        var sql = "CREATE TABLE " + (ifNotExists ? "IF NOT EXISTS " : "") + names.qualified(ref) + " (\n  " + lines.joined(separator: ",\n  ") + "\n)"
        for attribute in layout.map({ attributes($0, names: names) }) ?? [] { sql += "\n" + attribute }
        return sql
    }

    /// A layout's table attributes, as CREATE TABLE writes them after its columns.
    static func attributes(_ layout: RedshiftTableLayout, names: RedshiftDDLNames) -> [String] {
        var attributes: [String] = []
        if !layout.isBackedUp { attributes.append("BACKUP NO") }
        switch layout.distribution {
        case .key(let column): attributes.append("DISTSTYLE KEY DISTKEY (" + names.quotedNew(column) + ")")
        default: attributes.append("DISTSTYLE " + layout.distribution.style)
        }
        switch layout.sortKey {
        case .auto: attributes.append("SORTKEY AUTO")
        case .none: break
        case .compound(let columns): attributes.append("COMPOUND SORTKEY (" + columns.map(names.quotedNew).joined(separator: ", ") + ")")
        case .interleaved(let columns): attributes.append("INTERLEAVED SORTKEY (" + columns.map(names.quotedNew).joined(separator: ", ") + ")")
        }
        if layout.encodesAutomatically { attributes.append("ENCODE AUTO") }
        return attributes
    }

    /// A constraint in a table's definition or an ALTER TABLE … ADD: `CONSTRAINT name PRIMARY KEY (…)`, `UNIQUE (…)`,
    /// `FOREIGN KEY (…) REFERENCES … (…)`. Redshift's keys are informational: a foreign key takes no ON UPDATE or ON
    /// DELETE, and there's no CHECK or exclusion; NOT NULL and defaults belong to columns. Nil for those, and for a key
    /// without columns.
    static func constraint(_ draft: RelationalConstraintDraft, names: RedshiftDDLNames) -> String? {
        guard !draft.columns.isEmpty else { return nil }
        let columns = "(" + draft.columns.map(names.quotedNew).joined(separator: ", ") + ")"
        var body: String
        switch draft.kind {
        case .primaryKey: body = "PRIMARY KEY " + columns
        case .unique: body = "UNIQUE " + columns
        case .foreignKey:
            guard let target = draft.foreignKey else { return nil }
            body = "FOREIGN KEY " + columns + " REFERENCES " + names.qualified(target.table)
            if !target.columns.isEmpty { body += " (" + target.columns.map(names.quotedNew).joined(separator: ", ") + ")" }
        case .check, .exclusion, .notNull, .default:
            return nil
        }
        if let name = RedshiftDDLText.nonEmpty(draft.name) { body = "CONSTRAINT " + names.quotedNew(name) + " " + body }
        return body
    }

    /// The words an object's kind takes in DDL: TABLE, VIEW, MATERIALIZED VIEW. An external table is dropped and changed
    /// as a TABLE.
    static func objectWords(_ kind: RelationalObjectKind) -> String {
        switch kind {
        case .view: "VIEW"
        case .materializedView: "MATERIALIZED VIEW"
        case .sequence: "SEQUENCE"
        case .table, .partitionedTable, .foreignTable, .externalTable, .synonym: "TABLE"
        }
    }

    /// A function or procedure named with its arguments as the catalog lists them, as DROP and ALTER tell overloads
    /// apart: `public.tax(amount numeric, region varchar)` (names and modes are taken there too).
    static func routineSignature(_ routine: RelationalRoutine, names: RedshiftDDLNames) -> String {
        names.qualified(schema: routine.schema, name: routine.name) + "(" + routine.arguments.trimmingCharacters(in: .whitespacesAndNewlines) + ")"
    }

    /// `COMMENT ON <what> IS '…'`, or `IS NULL` for an empty text, which removes it. The text is a literal from
    /// `RedshiftLiterals`.
    static func comment(on what: String, text: String) -> String {
        "COMMENT ON " + what + " IS " + (text.isEmpty ? "NULL" : RedshiftLiterals.string(text))
    }

    /// A name for a table a rebuild makes or sets aside: the prefix and the table's name, cut to Redshift's 127 bytes.
    static func scratchName(_ prefix: String, for name: String) -> String {
        RedshiftDDLText.prefix(prefix + name, bytes: maxNameBytes)
    }

    /// A schema or database option as SQL writes a number: digits only, else nil.
    static func count(_ text: String?) -> Int? {
        RedshiftDDLText.wholeNumber(text).flatMap { Int($0) }
    }
}
