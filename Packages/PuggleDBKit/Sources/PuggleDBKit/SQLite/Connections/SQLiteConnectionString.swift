import Foundation

/// SQLite's ways of naming a database file in a connection string: a plain path (`/Users/pug/shop.sqlite`,
/// `~/shop.sqlite`), a `file:` URI (with `mode=ro` and `immutable=1`), `sqlite://` and `sqlite:///` links, JDBC's
/// `jdbc:sqlite:` and .NET's `Data Source=…` settings.
///
/// A string only names the file: the sandboxed app can't reach it from a path, so the profile it gives is a draft without
/// a bookmark, and the person then picks the file in an open panel (which the path can start in).
public enum SQLiteConnectionString {
    /// Reads a connection string into a profile draft: the file's full path (`~` expanded to the home folder), and
    /// read-only or immutable when the string says so. Throws `ConnectionStringError` with a sentence for a string that
    /// names no file, or names one only SQLite's memory or another program could open (`:memory:`, `mode=memory`).
    ///
    /// What each form takes besides the file: a URI's `mode=ro`, `immutable=1`, `_foreign_keys` (`_fk`) and
    /// `_busy_timeout` (`_timeout`, in milliseconds); .NET's `Read Only`, `Mode=ReadOnly`, `Foreign Keys`, `BusyTimeout`
    /// (milliseconds) and `Default Timeout` (seconds). A password is refused, since PuggleDB opens databases that aren't
    /// encrypted; other settings are left out.
    public static func parse(_ text: String) throws -> SQLiteProfile {
        var rest = unquoted(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !rest.isEmpty else { throw ConnectionStringError.emptySQLite }
        if rest.lowercased().hasPrefix("jdbc:sqlite:") { rest = String(rest.dropFirst("jdbc:sqlite:".count)) }
        var profile = SQLiteProfile()
        let lower = rest.lowercased()
        if lower.hasPrefix("file:") {
            try readURI(String(rest.dropFirst(5)), into: &profile)
        } else if lower.hasPrefix("sqlite:") {
            try readURI(String(rest.dropFirst(7)), into: &profile)
        } else if dataSource(in: rest) != nil {
            try readSettings(rest, into: &profile)
        } else if rest.contains("://") || (rest.contains("=") && rest.contains(";")) {
            // Another kind's link or settings.
            throw ConnectionStringError.notSQLite
        } else {
            profile.path = try fullPath(rest)
        }
        return profile
    }

    /// The `file:` URI for a profile's file (`file:///Users/pug/shop.sqlite`): its path percent-encoded where a URI
    /// needs it (spaces, `?`, `#`, `%`), then `immutable=1` or `mode=ro` when the profile opens that way.
    public static func format(_ profile: SQLiteProfile) -> String {
        uri(path: profile.path, query: profile.isImmutable ? "immutable=1" : profile.isReadOnly ? "mode=ro" : nil)
    }

    /// Whether `text` looks like a SQLite connection string rather than another kind's, for pasting: `file:`,
    /// `sqlite:` and `jdbc:sqlite:` strings, `Data Source=` settings naming a file, and paths ending in a SQLite file
    /// extension (`.sqlite`, `.sqlite3`, `.db`, `.db3`, `.s3db`, `.sl3`).
    public static func looksLikeConnectionString(_ text: String) -> Bool {
        let text = unquoted(text.trimmingCharacters(in: .whitespacesAndNewlines))
        let lower = text.lowercased()
        if ["file:", "sqlite:", "jdbc:sqlite:"].contains(where: { lower.hasPrefix($0) }) { return true }
        if let source = dataSource(in: text) {
            // SQL Server's settings name a server where SQLite's name a file, and say more about where to sign in.
            let keys = Set(settings(text).map(\.key))
            guard keys.isDisjoint(with: ["server", "initialcatalog", "database", "userid", "uid", "user", "host", "address", "integratedsecurity"]) else {
                return false
            }
            return source.contains("/") || source.hasPrefix("~") || source == ":memory:" || hasDatabaseExtension(source)
        }
        return (text.hasPrefix("/") || text.hasPrefix("~")) && !text.contains("://") && hasDatabaseExtension(text)
    }

    // MARK: Reading

    /// The `file:` URI of a path, with an optional query (`mode=ro`).
    static func uri(path: String, query: String? = nil) -> String {
        let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        return "file:" + (encoded.hasPrefix("/") ? "//" : "") + encoded + (query.map { "?" + $0 } ?? "")
    }

    /// A URI after its scheme: `//host/path`, `/path` or `path`, then a query.
    private static func readURI(_ text: String, into profile: inout SQLiteProfile) throws {
        var text = text
        if let hash = text.firstIndex(of: "#") { text = String(text[..<hash]) }
        var query = ""
        if let mark = text.firstIndex(of: "?") {
            query = String(text[text.index(after: mark)...])
            text = String(text[..<mark])
        }
        if text.hasPrefix("//") {
            let afterSlashes = text.dropFirst(2)
            let slash = afterSlashes.firstIndex(of: "/") ?? afterSlashes.endIndex
            let authority = String(afterSlashes[..<slash])
            let path = String(afterSlashes[slash...])
            // `sqlite://~/shop.db` and `sqlite://shop.db` name the file where the host would be.
            text = authority.isEmpty || authority.lowercased() == "localhost" ? path : authority + path
        }
        // `sqlite:////Users/pug/shop.db` (four slashes) is a full path too.
        while text.hasPrefix("//") { text.removeFirst() }
        let path = text.removingPercentEncoding ?? text
        for (key, value) in query.split(separator: "&").map(pair) {
            switch key.lowercased() {
            case "mode":
                switch value.lowercased() {
                case "ro": profile.isReadOnly = true
                case "memory": throw ConnectionStringError.unsupportedSQLiteSetting(key: "mode=memory", reason: memoryReason)
                default: break
                }
            case "immutable":
                profile.isImmutable = isTrue(value)
            case "_foreign_keys", "_fk", "foreign_keys":
                profile.enforcesForeignKeys = isTrue(value)
            case "_busy_timeout", "_timeout", "busy_timeout":
                if let milliseconds = Int(value), milliseconds >= 0 { profile.busyTimeoutMilliseconds = milliseconds }
            default:
                break
            }
        }
        profile.path = try fullPath(path)
    }

    /// .NET's `key=value;…` settings.
    private static func readSettings(_ text: String, into profile: inout SQLiteProfile) throws {
        var path: String?
        for (key, value) in settings(text) {
            switch key {
            case "datasource", "filename":
                path = value
            case "readonly":
                profile.isReadOnly = isTrue(value)
            case "mode":
                switch value.lowercased() {
                case "readonly", "ro": profile.isReadOnly = true
                case "memory": throw ConnectionStringError.unsupportedSQLiteSetting(key: "Mode=Memory", reason: memoryReason)
                default: break
                }
            case "foreignkeys":
                profile.enforcesForeignKeys = isTrue(value)
            case "busytimeout":
                if let milliseconds = Int(value), milliseconds >= 0 { profile.busyTimeoutMilliseconds = milliseconds }
            case "defaulttimeout":
                if let seconds = Int(value), seconds >= 0 { profile.busyTimeoutMilliseconds = seconds * 1000 }
            case "password", "pwd", "hexpassword":
                guard value.isEmpty else {
                    throw ConnectionStringError.unsupportedSQLiteSetting(key: "A password",
                                                                         reason: "PuggleDB opens SQLite databases that aren’t encrypted.")
                }
            default:
                break
            }
        }
        guard let path else { throw ConnectionStringError.notSQLite }
        if path.lowercased().hasPrefix("file:") {
            try readURI(String(path.dropFirst(5)), into: &profile)
        } else {
            profile.path = try fullPath(path)
        }
    }

    /// A file's full path: `~` is the home folder; a database in memory, or a path from no folder in particular, is
    /// refused.
    private static func fullPath(_ path: String) throws -> String {
        let path = unquoted(path.trimmingCharacters(in: .whitespaces))
        guard !path.isEmpty else { throw ConnectionStringError.emptySQLite }
        if path == ":memory:" || path.lowercased().hasPrefix("file::memory:") {
            throw ConnectionStringError.unsupportedSQLiteSetting(key: "A database in memory", reason: memoryReason)
        }
        var full = path
        if path == "~" || path.hasPrefix("~/") { full = SQLiteProfile.homeFolder + path.dropFirst() }
        guard full.hasPrefix("/") else {
            throw ConnectionStringError.unsupportedSQLiteSetting(key: "A relative path",
                                                                 reason: "enter the file’s full path, like ~/Documents/shop.sqlite.")
        }
        return URL(fileURLWithPath: full).standardizedFileURL.path
    }

    private static let memoryReason = "PuggleDB opens database files, not databases held in memory."

    /// The file `Data Source=`, `DataSource=` or `Filename=` names, when `text` is .NET's settings.
    private static func dataSource(in text: String) -> String? {
        guard text.contains("=") else { return nil }
        return settings(text).first { $0.key == "datasource" || $0.key == "filename" }?.value
    }

    /// .NET's settings as keys in lower case without spaces or underscores, and values without their quotes.
    private static func settings(_ text: String) -> [(key: String, value: String)] {
        text.split(separator: ";").compactMap { part in
            guard let equals = part.firstIndex(of: "=") else { return nil }
            let key = part[..<equals].lowercased().filter { $0 != " " && $0 != "_" }
            let value = unquoted(part[part.index(after: equals)...].trimmingCharacters(in: .whitespaces))
            return key.isEmpty ? nil : (key, value)
        }
    }

    private static func pair(_ item: Substring) -> (String, String) {
        let parts = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let key = String(parts[0]).removingPercentEncoding ?? String(parts[0])
        let value = parts.count > 1 ? (String(parts[1]).removingPercentEncoding ?? String(parts[1])) : ""
        return (key, value)
    }

    private static func isTrue(_ value: String) -> Bool {
        ["1", "true", "yes", "on", ""].contains(value.lowercased())
    }

    private static func unquoted(_ text: String) -> String {
        guard text.count >= 2, let first = text.first, first == text.last, first == "\"" || first == "'" else { return text }
        return String(text.dropFirst().dropLast())
    }

    private static func hasDatabaseExtension(_ path: String) -> Bool {
        let name = path.lowercased()
        return [".sqlite", ".sqlite3", ".db", ".db3", ".s3db", ".sl3"].contains { name.hasSuffix($0) }
    }
}
