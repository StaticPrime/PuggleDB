import Foundation

/// Amazon Redshift's names as text: quoting, qualified names, and the name Redshift takes a written one for.
///
/// Redshift folds the ASCII letters of every name to lower case, quoted or not, unless the session has
/// `enable_case_sensitive_identifier` on; then a quoted name keeps its case. A bare name is read back unchanged when
/// it's lower case letters, digits, `_` and `$`, doesn't start with a digit or `$`, and isn't a word Redshift reserves.
enum RedshiftSQLNames {
    /// A name bare when Redshift reads it back as written, otherwise in double quotes with any double quote doubled:
    /// `orders`, `"Order Lines"`, `"user"`, `"Orders"`. With case-sensitive names off, `"Orders"` and `orders` are one
    /// name; on, the quotes keep `Orders` apart.
    static func quoted(_ name: String) -> String {
        isBare(name) ? name : alwaysQuoted(name)
    }

    /// A name always in double quotes.
    static func alwaysQuoted(_ name: String) -> String {
        "\"" + ScalarText.doubling("\"", in: name) + "\""
    }

    /// Whether a name may go bare.
    static func isBare(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, first == "_" || ("a"..."z").contains(first) else { return false }
        let allowed = name.unicodeScalars.allSatisfy { $0 == "_" || $0 == "$" || ("a"..."z").contains($0) || ("0"..."9").contains($0) }
        return allowed && !RedshiftSQLVocabulary.quotedWords.contains(name)
    }

    /// `schema.name`, or `database.schema.name` with the database, each part quoted as needed; empty parts are left out.
    static func qualified(_ object: RelationalObjectRef, includingDatabase: Bool) -> String {
        let parts = includingDatabase ? [object.database, object.schema, object.name] : [object.schema, object.name]
        return parts.filter { !$0.isEmpty }.map(quoted).joined(separator: ".")
    }

    /// A name with its ASCII letters in lower case, as Redshift folds names.
    static func folded(_ name: String) -> String {
        String(String.UnicodeScalarView(name.unicodeScalars.map { $0.isASCII && $0.properties.isUppercase ? Unicode.Scalar($0.value + 32)! : $0 }))
    }

    /// A quoted name without its quotes, doubled quotes undoubled: `"a""b"` is `a"b`. Text that isn't quoted comes back as
    /// it is.
    static func unquoted(_ text: String) -> String {
        guard text.hasPrefix("\"") else { return text }
        return ScalarText.unquoted(text, open: "\"", close: "\"")
    }

    /// A name as written in SQL (bare or quoted) as Redshift resolves it: a bare one in lower case, a quoted one without
    /// its quotes, in lower case too unless the session keeps quoted names' case.
    static func resolved(_ written: String, caseSensitive: Bool = false) -> String {
        let text = written.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("\"") else { return folded(text) }
        return caseSensitive ? unquoted(text) : folded(unquoted(text))
    }

    /// Whether two names as Redshift keeps them are one: the same, scalar by scalar.
    static func same(_ lhs: String, _ rhs: String) -> Bool {
        ScalarName.same(lhs, rhs)
    }
}
