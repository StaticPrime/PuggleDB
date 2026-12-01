import Foundation

/// MySQL’s connection strings: `mysql://user@host:3306/shop?ssl-mode=VERIFY_IDENTITY` URIs, and the common `key=value`
/// form (`Server=db.example.com;Port=3306;Database=shop;Uid=admin`).
public enum MySQLConnectionString {
    /// Reads either form into settings (everything PuggleDB has a field for, the rest kept in `extraParameters`) and
    /// the password, if the string holds one. The profile is a MySQL one; the caller makes it Amazon Aurora MySQL, with
    /// AWS settings for the host, when that’s the kind being made. Throws `ConnectionStringError` with a sentence that
    /// never quotes the password, for a string that isn’t one.
    public static func parse(_ text: String) throws -> (profile: MySQLProfile, password: String?) {
        fatalError("MySQLConnectionString isn't built yet")
    }

    /// The `mysql://` URI for these settings, never with a password unless `password` is given. The port when it isn’t
    /// 3306, the database when set, and settings that differ from MySQL’s defaults are written; `extraParameters` come
    /// last, by name.
    public static func format(_ profile: MySQLProfile, password: String? = nil) -> String {
        fatalError("MySQLConnectionString isn't built yet")
    }

    /// Whether `text` looks like a MySQL connection string, for pasting: a `mysql://` URI, or `Server=` settings with
    /// MySQL’s keywords.
    public static func looksLikeConnectionString(_ text: String) -> Bool {
        fatalError("MySQLConnectionString isn't built yet")
    }
}
