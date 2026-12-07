import Foundation

/// Names as the access tools write them, for users, groups, roles and the objects grants are on.
///
/// Redshift folds a name to lower case, quoted or not, unless `enable_case_sensitive_identifier` is on (dg/r_names.html),
/// but **a user name in double quotes always keeps its case**, whatever that setting says
/// (dg/r_enable_case_sensitive_identifier.html). So a name read back from Redshift is written with the dialect's quoting,
/// which quotes any name that isn't plain lower case, and still means the same user; and a name typed for a new user,
/// group or role is folded first (`folded`), so it's made as Redshift makes a name typed bare.
public enum RedshiftAccessNames {
    /// A name as SQL refers to it: as it is when it's plain lower case, otherwise in double quotes (`jane`, `"IAM:jane"`,
    /// `"sys:dba"`).
    public static func quoted(_ name: String) -> String {
        RedshiftDialect().quoteIdentifier(name)
    }

    /// Names joined with dots, each quoted as it needs: `public.orders`, `shop.public."Order Lines"`.
    public static func qualified(_ parts: [String]) -> String {
        parts.map(quoted).joined(separator: ".")
    }

    /// The name Redshift keeps for one typed bare: its ASCII letters in lower case, the rest as typed ("Jane" is "jane",
    /// "Ünal" is "Ünal"). Redshift folds only ASCII letters (dg/r_names.html).
    public static func folded(_ name: String) -> String {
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
    public static func newName(_ typed: String) -> String {
        folded(typed.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Whether two names are one to Redshift: the same scalar by scalar. Names come back from Redshift already folded,
    /// and a user name kept in quotes keeps its case, so case matters here.
    static func same(_ lhs: String, _ rhs: String) -> Bool {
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

/// One row of a result, by column name in lower case, as the access tools read SHOW GRANTS and Redshift's system views.
/// Columns are read by name: AWS says the views' layouts change between releases.
struct RedshiftAccessRow: Hashable, Sendable {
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
    static func rows(of result: RelationalResult) -> [RedshiftAccessRow] {
        let columns = result.columns.map { $0.name.lowercased() }
        return result.rows.map { RedshiftAccessRow(columns: columns, row: $0) }
    }

    /// A column's text as sent; nil when it's NULL or the result has no such column.
    subscript(_ column: String) -> String? { values[column] }

    /// A column's text without the spaces around it (CHAR columns come padded); nil when it's NULL, empty or missing.
    func text(_ column: String) -> String? {
        guard let value = values[column]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    /// Whether a column says yes: `t`, `true`, `y`, `yes`, `on` or `1`, in any case.
    func flag(_ column: String) -> Bool {
        ["T", "TRUE", "Y", "YES", "ON", "1"].contains((values[column] ?? "").trimmingCharacters(in: .whitespaces).uppercased())
    }

    /// A column's whole number; nil when it isn't one.
    func int(_ column: String) -> Int? {
        values[column].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }
}

/// Reading the access tools' SQL on a connection.
enum RedshiftAccessQueries {
    /// A query's rows.
    static func rows(_ sql: String, on connection: any RelationalConnection) async throws -> [RedshiftAccessRow] {
        RedshiftAccessRow.rows(of: try await connection.query(sql))
    }

    /// A query's rows on a pooled connection to `database`.
    static func rows(_ sql: String, in database: String, session: any RelationalSession) async throws -> [RedshiftAccessRow] {
        RedshiftAccessRow.rows(of: try await session.query(sql, in: database))
    }

    /// Whether Redshift refused the statement (an error it sent, not a time limit running out), which says nothing of the
    /// connection: another statement may still be tried.
    static func isRefusal(_ error: any Error) -> Bool {
        guard let error = error as? any RelationalServerError else { return false }
        return !error.isTimeout
    }

    /// What Redshift said, in its words; another error's description.
    static func message(of error: any Error) -> String {
        if let error = error as? any RelationalServerError { return error.serverMessage.message }
        return error.localizedDescription
    }
}
