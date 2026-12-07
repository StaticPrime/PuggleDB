import Foundation

/// What a read-only Snowflake connection refuses, before it's sent (Snowflake has no read-only session).
///
/// Only these read, and run: SELECT, WITH … SELECT, VALUES, SHOW, DESCRIBE and DESC, EXPLAIN, LIST and LS, and GET (it
/// copies a stage's files out, changing nothing in Snowflake). These change only the session, and run too: USE
/// (databases, schemas, warehouses, roles and secondary roles: what a role may do is still checked statement by
/// statement), SET and UNSET of variables, ALTER SESSION, and the transaction's BEGIN, START TRANSACTION, COMMIT and
/// ROLLBACK.
///
/// Everything else is refused: INSERT, UPDATE, DELETE, MERGE, TRUNCATE, COPY INTO (loading or unloading), PUT,
/// REMOVE, CREATE (temporary objects and CREATE OR REPLACE too), ALTER, DROP, UNDROP, GRANT, REVOKE, COMMENT; CALL and
/// EXECUTE IMMEDIATE, EXECUTE TASK and the like, whose work can't be seen beforehand; Snowflake Scripting blocks; a
/// SELECT that calls a SYSTEM$ function that acts (cancels, aborts, suspends, enables…) or takes a sequence's NEXTVAL;
/// and statements PuggleDB doesn't know. Statements chained with `->>` are checked one by one.
enum SnowflakeStatementSafety {
    /// The sentence a read-only connection refuses the script with, for its first statement that would change
    /// something; nil when every statement only reads or changes only the session.
    static func readOnlyRefusal(_ script: SnowflakeScript) -> String? {
        for statement in script.statements {
            if let verb = changingVerb(statement, in: script) { return "This connection is read-only, so it can’t run \(verb)." }
        }
        return nil
    }

    /// What a statement that changes something does, in its words ("UPDATE", "CREATE OR REPLACE TABLE", "CALL", "a
    /// Snowflake Scripting block"); nil when it only reads or changes only the session.
    static func changingVerb(_ statement: SnowflakeScript.Statement, in script: SnowflakeScript) -> String? {
        if statement.isBlock { return "a Snowflake Scripting block" }
        let source = script.source
        let tokens = script.codeTokens(of: statement)
        // Statements chained with ->> each run.
        var parts: [[SnowflakeSource.Token]] = [[]]
        var depth = 0
        for token in tokens {
            if source.isMark(token, "(") { depth += 1 } else if source.isMark(token, ")") { depth -= 1 }
            if depth == 0, source.isMark(token, "->>") {
                parts.append([])
            } else {
                parts[parts.count - 1].append(token)
            }
        }
        for part in parts {
            if let verb = changingVerb(part, source: source) { return verb }
        }
        return nil
    }

    /// The words after CREATE, ALTER, DROP and UNDROP that say what they make or change.
    private static let objectWords: Set<String> = [
        "or", "replace", "temporary", "temp", "transient", "volatile", "local", "global", "secure", "recursive", "materialized", "external",
        "dynamic", "hybrid", "iceberg", "event", "table", "tables", "view", "views", "schema", "database", "warehouse", "stage", "file", "format",
        "sequence", "stream", "task", "pipe", "function", "procedure", "alert", "role", "user", "integration", "share", "tag", "policy", "masking",
        "row", "access", "network", "rule", "secret", "notebook", "service", "compute", "pool", "image", "repository", "application", "package",
        "api", "storage", "notification", "security", "password", "authentication", "resource", "monitor", "connection", "failover",
        "replication", "group", "organization", "account", "index", "aggregation", "projection", "session", "streamlit", "model", "snapshot",
        "listing", "dataset", "semantic", "cortex", "search", "catalog", "join", "privacy", "contact", "backup", "set", "lineage",
    ]

    private static func changingVerb(_ tokens: [SnowflakeSource.Token], source: SnowflakeSource) -> String? {
        var index = 0
        while index < tokens.count, source.isMark(tokens[index], "(") { index += 1 }
        guard index < tokens.count else { return nil }
        guard let first = source.word(tokens[index]) else { return source.text(of: tokens[index]) }
        func word(_ at: Int) -> String? { at < tokens.count ? source.word(tokens[at]) : nil }
        switch first {
        case "select", "values":
            return actingCall(in: tokens[index...], source: source)
        case "with":
            var depth = 0
            var position = index + 1
            while position < tokens.count {
                let token = tokens[position]
                if source.isMark(token, "(") { depth += 1 } else if source.isMark(token, ")") { depth -= 1 }
                if depth == 0, let verb = word(position), ["select", "insert", "update", "delete", "merge"].contains(verb) {
                    return verb == "select" ? actingCall(in: tokens[position...], source: source) : verb.uppercased()
                }
                position += 1
            }
            return actingCall(in: tokens[index...], source: source)
        case "show", "describe", "desc", "explain", "list", "ls", "get", "use", "set", "unset", "commit", "rollback":
            return nil
        case "begin":
            return nil
        case "start":
            return word(index + 1) == "transaction" ? nil : "START"
        case "alter":
            if word(index + 1) == "session" { return nil }
            return objectVerb("ALTER", after: index, tokens: tokens, source: source)
        case "create", "drop", "undrop":
            return objectVerb(first.uppercased(), after: index, tokens: tokens, source: source)
        case "insert":
            return word(index + 1) == "overwrite" ? "INSERT OVERWRITE" : "INSERT"
        case "copy":
            return "COPY INTO"
        case "execute":
            return word(index + 1).map { "EXECUTE " + $0.uppercased() } ?? "EXECUTE"
        case "comment":
            return "COMMENT"
        default:
            return first.uppercased()
        }
    }

    /// `CREATE OR REPLACE TABLE`, `DROP FILE FORMAT`: the verb and the words after it that say what it acts on.
    private static func objectVerb(_ verb: String, after index: Int, tokens: [SnowflakeSource.Token], source: SnowflakeSource) -> String {
        var words = [verb]
        var position = index + 1
        while position < tokens.count, let word = source.word(tokens[position]), objectWords.contains(word) {
            words.append(word.uppercased())
            position += 1
        }
        return words.joined(separator: " ")
    }

    /// The words in a SYSTEM$ function's name that say it acts rather than reads.
    private static let actingWords: Set<String> = [
        "cancel", "abort", "force", "enable", "disable", "resume", "suspend", "pause", "cleanup", "migrate", "revoke", "authorize", "unset", "set",
        "create", "drop", "delete", "add", "remove", "refresh", "start", "stop", "link", "unlink", "convert", "send", "upgrade", "rotate", "reset",
        "restore", "register", "unregister", "deploy", "purge", "provision", "finalize", "log", "trigger", "execute", "commit",
    ]

    /// The first call in a query that acts: a SYSTEM$ function whose name has a word in `actingWords`
    /// (`SYSTEM$CANCEL_QUERY`, `SYSTEM$TASK_DEPENDENTS_ENABLE`), or a sequence's NEXTVAL; nil when it only reads.
    private static func actingCall(in tokens: ArraySlice<SnowflakeSource.Token>, source: SnowflakeSource) -> String? {
        let tokens = Array(tokens)
        for (index, token) in tokens.enumerated() {
            guard let word = source.word(token) else { continue }
            if word == "nextval", index > 0, source.isMark(tokens[index - 1], ".") { return "NEXTVAL" }
            guard word.hasPrefix("system$"), index + 1 < tokens.count, source.isMark(tokens[index + 1], "(") else { continue }
            let parts = word.dropFirst("system$".count).split(separator: "_").map(String.init)
            if parts.contains(where: actingWords.contains) { return source.text(of: token).uppercased() }
        }
        return nil
    }
}
