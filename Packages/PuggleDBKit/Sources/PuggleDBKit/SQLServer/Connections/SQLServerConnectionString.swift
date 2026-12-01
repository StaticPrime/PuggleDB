import Foundation

/// SQL Server’s connection strings: `key=value` settings (`Server=db.example.com;Database=shop`), the brace-quoted kind
/// that names a `Driver=`, `jdbc:sqlserver://…` strings, and the `sqlserver://` and `mssql://` URLs client libraries use.
public enum SQLServerConnectionString {
    /// Reads any of the forms into settings (everything PuggleDB has a field for, the rest kept in `extraParameters`) and
    /// the password, if the string holds one. Throws `ConnectionStringError` with a sentence that never quotes the
    /// password, for a string that isn’t one.
    public static func parse(_ text: String) throws -> (profile: SQLServerProfile, password: String?) {
        try SQLServerConnectionStringParser.parse(text)
    }

    /// The `key=value` connection string for these settings, in its usual spellings, never with a password unless
    /// `password` is given.
    public static func format(_ profile: SQLServerProfile, password: String? = nil) -> String {
        SQLServerConnectionStringFormatter.format(profile, password: password)
    }

    /// Whether `text` looks like a SQL Server connection string, for pasting: `Server=` or `Data Source=` settings,
    /// `Driver=` settings, `jdbc:sqlserver://`, `sqlserver://` or `mssql://`.
    public static func looksLikeConnectionString(_ text: String) -> Bool {
        SQLServerConnectionStringParser.looksLikeConnectionString(text)
    }
}
