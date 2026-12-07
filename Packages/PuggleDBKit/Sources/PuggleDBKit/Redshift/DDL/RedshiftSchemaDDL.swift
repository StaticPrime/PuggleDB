import Foundation

/// Amazon Redshift's schema and database statements: CREATE SCHEMA with its owner and disk quota, ALTER SCHEMA's quota,
/// owner and name (dg/r_CREATE_SCHEMA.html, dg/r_ALTER_SCHEMA.html), and CREATE DATABASE with its owner, connection
/// limit, collation and isolation level (dg/r_CREATE_DATABASE.html).
///
/// **CREATE DATABASE and DROP DATABASE run only outside a transaction block**, each in a request of its own
/// (`RedshiftDDLTransactions`). Names typed for something new are folded as Redshift folds them (`RedshiftDDLNames`).
public enum RedshiftSchemaDDL {
    /// The most disk space a schema's tables may take, or no limit.
    public enum Quota: Hashable, Sendable {
        case unlimited
        /// A size in megabytes; written in GB or TB when it's a whole number of them.
        case megabytes(Int)

        /// As QUOTA takes it: `UNLIMITED`, `512 MB`, `50 GB`, `2 TB`.
        public var sql: String {
            switch self {
            case .unlimited: return "UNLIMITED"
            case .megabytes(let size):
                if size > 0, size % (1024 * 1024) == 0 { return "\(size / (1024 * 1024)) TB" }
                if size > 0, size % 1024 == 0 { return "\(size / 1024) GB" }
                return "\(max(size, 0)) MB"
            }
        }

        /// A quota as a person types it or SVV_SCHEMA_QUOTA_STATE shows it: "UNLIMITED", "50 GB", "2tb", "512" (megabytes);
        /// nil for anything else.
        public init?(_ text: String) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if trimmed == "UNLIMITED" || trimmed == "-1" {
                self = .unlimited
                return
            }
            let digits = trimmed.prefix { $0.isASCII && $0.isNumber }
            guard let number = Int(digits) else { return nil }
            switch trimmed.dropFirst(digits.count).trimmingCharacters(in: .whitespaces) {
            case "", "MB": self = .megabytes(number)
            case "GB": self = .megabytes(number * 1024)
            case "TB": self = .megabytes(number * 1024 * 1024)
            default: return nil
            }
        }
    }

    /// `CREATE SCHEMA [IF NOT EXISTS] name [AUTHORIZATION owner] [QUOTA …]`.
    public static func create(_ name: String, owner: String? = nil, quota: Quota? = nil, names: RedshiftDDLNames = RedshiftDDLNames(),
                              ifNotExists: Bool = false) -> String {
        var sql = "CREATE SCHEMA " + (ifNotExists ? "IF NOT EXISTS " : "") + names.quotedNew(name)
        if let owner = RedshiftDDLText.nonEmpty(owner) { sql += " AUTHORIZATION " + names.quotedNew(owner) }
        if let quota { sql += " QUOTA " + quota.sql }
        return sql
    }

    /// `ALTER SCHEMA name QUOTA …`: a schema over a new quota takes no more rows until it's back under.
    public static func quota(_ quota: Quota, on schema: String, names: RedshiftDDLNames = RedshiftDDLNames()) -> String {
        "ALTER SCHEMA " + names.quoted(schema) + " QUOTA " + quota.sql
    }

    /// `ALTER SCHEMA name OWNER TO user`.
    public static func owner(_ owner: String, of schema: String, names: RedshiftDDLNames = RedshiftDDLNames()) -> String {
        "ALTER SCHEMA " + names.quoted(schema) + " OWNER TO " + names.quotedNew(owner)
    }

    /// `ALTER SCHEMA name RENAME TO new`.
    public static func rename(_ schema: String, to newName: String, names: RedshiftDDLNames = RedshiftDDLNames()) -> String {
        "ALTER SCHEMA " + names.quoted(schema) + " RENAME TO " + names.quotedNew(newName)
    }

    /// The options CREATE DATABASE takes, by the names a form gives them.
    public enum DatabaseOption {
        /// The user who owns it.
        public static let owner = "OWNER"
        /// How many connections it takes at once: a number, or "UNLIMITED".
        public static let connectionLimit = "CONNECTION LIMIT"
        /// "CASE_SENSITIVE" (the default) or "CASE_INSENSITIVE": how its names and strings compare.
        public static let collation = "COLLATE"
        /// "SNAPSHOT" or "SERIALIZABLE".
        public static let isolationLevel = "ISOLATION LEVEL"
    }

    /// `CREATE DATABASE name [OWNER …] [CONNECTION LIMIT …] [COLLATE …] [ISOLATION LEVEL …]`, with the options a form
    /// gives (`DatabaseOption`); one it doesn't know, or a value an option doesn't take, is left out. **Runs only
    /// outside a transaction block.**
    public static func createDatabase(_ name: String, options: [String: String] = [:], names: RedshiftDDLNames = RedshiftDDLNames()) -> String {
        var sql = "CREATE DATABASE " + names.quotedNew(name)
        func option(_ key: String) -> String? {
            options.first { $0.key.uppercased() == key }.flatMap { RedshiftDDLText.nonEmpty($0.value) }
        }
        if let owner = option(DatabaseOption.owner) { sql += " OWNER " + names.quotedNew(owner) }
        if let limit = option(DatabaseOption.connectionLimit) {
            if limit.uppercased() == "UNLIMITED" {
                sql += " CONNECTION LIMIT UNLIMITED"
            } else if let count = RedshiftDDL.count(limit), count >= 0 {
                sql += " CONNECTION LIMIT \(count)"
            }
        }
        if let collation = option(DatabaseOption.collation).flatMap(RedshiftDDL.collation) { sql += " COLLATE " + collation }
        if let level = option(DatabaseOption.isolationLevel)?.uppercased(), ["SNAPSHOT", "SERIALIZABLE"].contains(level) {
            sql += " ISOLATION LEVEL " + level
        }
        return sql
    }

    /// `DROP DATABASE name`. **Runs only outside a transaction block**, with nobody connected to the database.
    public static func dropDatabase(_ name: String, names: RedshiftDDLNames = RedshiftDDLNames()) -> String {
        "DROP DATABASE " + names.quoted(name)
    }
}
