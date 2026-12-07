import Foundation

/// Names as the external schema, external table and datashare tools write them.
///
/// Redshift folds a name to lower case, quoted or not, unless `enable_case_sensitive_identifier` is on, and it folds only
/// ASCII letters (dg/r_names.html). So a name typed for something new is folded first (`newName`), and the review shows
/// the name Redshift will keep; a name read back from Redshift is written as it is, with the dialect's quoting.
public enum RedshiftSharingNames {
    /// The most bytes a name may have (dg/r_names.html).
    public static let maxNameBytes = 127

    /// A name as SQL refers to it: as it is when it's plain lower case, otherwise in double quotes.
    public static func quoted(_ name: String, dialect: RedshiftDialect = RedshiftDialect()) -> String {
        dialect.quoteIdentifier(name)
    }

    /// `schema.name`, each part quoted as it needs; the name alone without a schema.
    public static func qualified(schema: String, name: String, dialect: RedshiftDialect = RedshiftDialect()) -> String {
        schema.isEmpty ? quoted(name, dialect: dialect) : quoted(schema, dialect: dialect) + "." + quoted(name, dialect: dialect)
    }

    /// `schema.name` for an object, without its database: external tables and datashare objects are named in two parts.
    public static func qualified(_ ref: RelationalObjectRef, dialect: RedshiftDialect = RedshiftDialect()) -> String {
        qualified(schema: ref.schema, name: ref.name, dialect: dialect)
    }

    /// The name Redshift keeps for one typed: its ASCII letters in lower case ("Sales" is "sales", "Ünal" is "Ünal"),
    /// unless the session keeps the case of quoted names.
    public static func folded(_ name: String, dialect: RedshiftDialect = RedshiftDialect()) -> String {
        guard !dialect.isCaseSensitiveIdentifier else { return name }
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

    /// A name typed for something new, trimmed and folded as Redshift will keep it.
    public static func newName(_ typed: String, dialect: RedshiftDialect = RedshiftDialect()) -> String {
        folded(typed.trimmingCharacters(in: .whitespacesAndNewlines), dialect: dialect)
    }

    /// Why a typed name can't be used, in a sentence; nil when it can. `what` says what it names: "the datashare".
    public static func problem(_ typed: String, naming what: String) -> String? {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return "Type a name for \(what)." }
        if name.utf8.count > maxNameBytes { return "The name of \(what) is longer than the \(maxNameBytes) bytes Redshift allows." }
        if name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return "The name of \(what) has a control character in it."
        }
        return nil
    }

    /// Whether two names are one to Redshift: the same scalar by scalar. Names come back from Redshift already folded.
    public static func same(_ lhs: String, _ rhs: String) -> Bool {
        ScalarName.same(lhs, rhs)
    }

    /// The way people read names: without regard to case, numbers by value, then by bytes so the order is total.
    static func precedes(_ lhs: String, _ rhs: String) -> Bool {
        switch lhs.compare(rhs, options: [.caseInsensitive, .numeric]) {
        case .orderedAscending: true
        case .orderedDescending: false
        case .orderedSame: lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
        }
    }
}

/// One row of a result by column name in lower case, as the sharing tools read Redshift's system views and SHOW
/// commands. Columns are read by name: AWS says the views' layouts change between releases.
struct RedshiftSharingRow: Hashable, Sendable {
    /// The columns' texts; a NULL column isn't here.
    let values: [String: String]

    init(_ values: [String: String]) {
        self.values = values
    }

    /// A row of a result whose columns are `columns`; of two columns with one name, the first.
    init(columns: [String], row: RelationalRow) {
        var values: [String: String] = [:]
        for (column, value) in zip(columns, row) where values[column] == nil {
            if let value { values[column] = value }
        }
        self.values = values
    }

    /// Every row of a result.
    static func rows(of result: RelationalResult) -> [RedshiftSharingRow] {
        let columns = result.columns.map { $0.name.lowercased() }
        return result.rows.map { RedshiftSharingRow(columns: columns, row: $0) }
    }

    /// A column's text without the spaces around it (CHAR columns come padded); "" when it's NULL or missing.
    func text(_ column: String) -> String {
        (values[column] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether a column says yes: `t`, `true`, `y`, `yes`, `on` or `1`, in any case.
    func flag(_ column: String) -> Bool {
        ["T", "TRUE", "Y", "YES", "ON", "1"].contains(text(column).uppercased())
    }

    /// A column's whole number; nil when it isn't one.
    func int(_ column: String) -> Int? {
        Int(text(column))
    }
}

/// The JSON objects Redshift keeps as text in its system views: an external schema's options (`esoptions`), a table's
/// `parameters` and `serde_parameters`.
enum RedshiftSharingJSON {
    /// The object's keys and values, each value as text (a number or a boolean as JSON writes it, a list or an object as
    /// its JSON); empty for text that isn't a JSON object.
    static func object(_ text: String) -> [String: String] {
        guard let data = text.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any] else { return [:] }
        var values: [String: String] = [:]
        for (key, value) in object { values[key] = Self.text(value) }
        return values
    }

    /// A JSON list's items as text (`["2008-01","101"]`); nil for text that isn't a JSON list.
    static func list(_ text: String) -> [String]? {
        guard let data = text.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let list = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [Any] else { return nil }
        return list.map(Self.text)
    }

    private static func text(_ value: Any) -> String {
        switch value {
        case let string as String:
            return string
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
            return number.stringValue
        case is NSNull:
            return ""
        default:
            guard JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else {
                return String(describing: value)
            }
            return String(decoding: data, as: UTF8.self)
        }
    }
}

/// What Redshift warned about while it ran something. Problems with a datashare arrive as WARNING notices rather than
/// errors ("Amazon Redshift reports a WARNING, not an ERROR, if a database response fails for any reason",
/// dg/svv_views.html), so the sharing tools show them beside what was read or done.
public enum RedshiftSharingWarnings {
    /// The warnings and notices among a run's messages, each in Redshift's words with its detail, in order, without
    /// repeats. A message without a full stop gets one before its detail.
    public static func warnings(in messages: [RelationalMessage]) -> [String] {
        var seen: Set<String> = []
        var warnings: [String] = []
        for message in messages where message.severity == .warning || message.severity == .notice {
            var text = message.message.trimmingCharacters(in: .whitespacesAndNewlines)
            if let detail = message.detail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty {
                if let last = text.last { text += (".!?:;".contains(last) ? " " : ". ") + detail } else { text = detail }
            }
            guard !text.isEmpty, seen.insert(text).inserted else { continue }
            warnings.append(text)
        }
        return warnings
    }
}
