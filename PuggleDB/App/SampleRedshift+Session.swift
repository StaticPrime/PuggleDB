#if DEBUG
import Foundation
import PuggleDBKit

/// What the made-up account answers about the session itself, after every other area has had its turn: transactions
/// (BEGIN, COMMIT, ROLLBACK and their other spellings), SET, RESET and SHOW of Redshift's settings (`search_path` among
/// them), and a SELECT without FROM of the session's facts: `version()`, `current_user`, `current_database()`,
/// `current_schema()`, `pg_backend_pid()`, `getdate()`, `current_setting('…')` and constants.
nonisolated extension SampleRedshiftData {
    /// The settings SET, RESET and SHOW know, with what each is until SET changes it. `search_path` is the state's own.
    static let defaultSettings: [String: String] = [
        "analyze_threshold_percent": "10", "application_name": "", "client_encoding": "UNICODE", "datestyle": "ISO, MDY",
        "describe_field_name_in_uppercase": "off", "enable_case_sensitive_identifier": "off", "enable_case_sensitive_super_attribute": "off",
        "enable_numeric_rounding": "on", "enable_result_cache_for_session": "on", "error_on_nondeterministic_update": "off", "extra_float_digits": "0",
        "json_serialization_enable": "off", "max_concurrency_scaling_clusters": "1", "mv_enable_aqmv_for_session": "on",
        "navigate_super_null_on_error": "on", "parse_super_null_on_error": "off", "query_group": "unset", "statement_timeout": "0",
        "timezone": "UTC", "wlm_query_slot_count": "1",
    ]

    /// The answer to a statement about the session; nil for any other.
    static func sessionAnswer(to text: String, upper: String, parameters: [RelationalParameter], state: inout SampleRedshiftSessionState)
        -> [RelationalEvent]? {
        let words = upper.split(whereSeparator: \.isWhitespace).map(String.init)
        switch words.first ?? "" {
        case "BEGIN", "START":
            guard state.transactionStatus == .idle else {
                return [.message(RelationalMessage(severity: .warning, code: "25001", message: "there is already a transaction in progress")),
                        done(words.first == "START" ? "START TRANSACTION" : "BEGIN")]
            }
            state.transactionStatus = .inTransaction
            return [.transactionStatus(.inTransaction), done(words.first == "START" ? "START TRANSACTION" : "BEGIN")]
        case "COMMIT", "END":
            return endTransaction(committing: true, state: &state)
        case "ROLLBACK", "ABORT":
            return endTransaction(committing: false, state: &state)
        case "SET":
            return set(text, words: words, state: &state)
        case "RESET":
            return reset(words: words, state: &state)
        case "SHOW":
            return show(words: words, state: state)
        case "SELECT":
            return keywordRange(" FROM ", in: upper) == nil ? facts(text, state: state) : nil
        default:
            return nil
        }
    }

    // MARK: Transactions

    private static func endTransaction(committing: Bool, state: inout SampleRedshiftSessionState) -> [RelationalEvent] {
        guard state.transactionStatus != .idle else {
            return [.message(RelationalMessage(severity: .warning, code: "25P01", message: "there is no transaction in progress")),
                    done(committing ? "COMMIT" : "ROLLBACK")]
        }
        // COMMIT of a failed transaction rolls it back.
        let tag = committing && state.transactionStatus != .failed ? "COMMIT" : "ROLLBACK"
        state.transactionStatus = .idle
        return [.transactionStatus(.idle), done(tag)]
    }

    // MARK: SET, RESET and SHOW

    /// `SET [SESSION] name { TO | = } value`, `DEFAULT` putting it back.
    private static func set(_ text: String, words: [String], state: inout SampleRedshiftSessionState) -> [RelationalEvent] {
        var rest = Array(text.replacingOccurrences(of: "=", with: " = ").split(whereSeparator: \.isWhitespace).map(String.init).dropFirst())
        if let scope = rest.first?.uppercased(), scope == "SESSION" || scope == "LOCAL" { rest.removeFirst() }
        guard rest.count >= 2 else { return [.message(syntaxError(text))] }
        let name = rest[0].lowercased()
        var valueWords = Array(rest.dropFirst())
        if let word = valueWords.first?.uppercased(), word == "TO" || word == "=" { valueWords.removeFirst() }
        let value = valueWords.joined(separator: " ")
        guard !value.isEmpty else { return [.message(syntaxError(text))] }
        guard name == "search_path" || defaultSettings[name] != nil else {
            return [.message(error("42704", "unrecognized configuration parameter \"\(name)\""))]
        }
        let isDefault = value.uppercased() == "DEFAULT"
        if name == "search_path" {
            state.searchPath = isDefault ? ["$user", "public"]
                : value.split(separator: ",").map { unquote(String($0)) }.map { $0 == "$user" ? $0 : $0.lowercased() }
        } else {
            state.settings[name] = isDefault ? nil : unquote(value)
        }
        return [done("SET")]
    }

    private static func reset(words: [String], state: inout SampleRedshiftSessionState) -> [RelationalEvent] {
        guard words.count >= 2 else { return [.message(syntaxError("RESET"))] }
        let name = words[1].lowercased()
        switch name {
        case "all":
            state.searchPath = ["$user", "public"]
            state.settings = [:]
        case "search_path":
            state.searchPath = ["$user", "public"]
        default:
            guard defaultSettings[name] != nil else { return [.message(error("42704", "unrecognized configuration parameter \"\(name)\""))] }
            state.settings[name] = nil
        }
        return [done("RESET")]
    }

    /// `SHOW name` and `SHOW ALL`; nil for the catalog's SHOW statements (SHOW TABLES, SHOW DATABASES…).
    private static func show(words: [String], state: SampleRedshiftSessionState) -> [RelationalEvent]? {
        guard words.count == 2 else { return nil }
        let name = words[1].lowercased()
        if name == "all" {
            let all = [("search_path", searchPathText(state))] + defaultSettings.keys.sorted().map { ($0, setting($0, state: state) ?? "") }
            return rows([("name", "name"), ("setting", "text")], all.sorted { $0.0 < $1.0 }.map { [$0.0, $0.1] })
        }
        guard let value = setting(name, state: state) else {
            return ["databases", "schemas", "tables", "columns", "datashares", "grants", "functions", "procedures", "models"].contains(name)
                ? nil : [.message(error("42704", "unrecognized configuration parameter \"\(name)\""))]
        }
        return rows([(name, "text")], [[value]])
    }

    /// A setting as the session has it; nil for one it doesn't know.
    static func setting(_ name: String, state: SampleRedshiftSessionState) -> String? {
        name == "search_path" ? searchPathText(state) : state.settings[name] ?? defaultSettings[name]
    }

    /// The search path as SHOW gives it: `$user, public`.
    static func searchPathText(_ state: SampleRedshiftSessionState) -> String {
        state.searchPath.joined(separator: ", ")
    }

    // MARK: The session's facts

    /// A SELECT without FROM: each item one of the session's facts or a constant, named by AS when it says so. Nil when
    /// one isn't.
    private static func facts(_ text: String, state: SampleRedshiftSessionState) -> [RelationalEvent]? {
        let list = String(text.dropFirst(7))
        var columns: [(name: String, type: String)] = []
        var values: [String?] = []
        for item in list.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            var expression = item, alias: String?
            if let range = upperCase(item).range(of: " AS ") {
                expression = String(item[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                alias = unquote(String(item[range.upperBound...])).lowercased()
            }
            guard let fact = fact(expression, state: state) else { return nil }
            columns.append((alias ?? fact.name, fact.type))
            values.append(fact.value)
        }
        return columns.isEmpty ? nil : rows(columns, [values])
    }

    /// One of the session's facts: its column's name and type, and its value.
    private static func fact(_ expression: String, state: SampleRedshiftSessionState) -> (name: String, type: String, value: String?)? {
        let lowered = expression.lowercased()
        switch lowered {
        case "version()": return ("version", "character varying", versionText)
        case "current_user", "user", "current_user()": return ("current_user", "name", state.user)
        case "session_user": return ("session_user", "name", state.user)
        case "current_database()": return ("current_database", "name", state.database)
        case "current_schema()": return ("current_schema", "name", currentSchema(state))
        case "pg_backend_pid()": return ("pg_backend_pid", "integer", String(state.processID))
        case "getdate()", "sysdate": return (lowered == "sysdate" ? "timestamp" : "getdate", "timestamp without time zone", "2026-03-05 12:00:00")
        case "now()": return ("now", "timestamp with time zone", "2026-03-05 12:00:00+00")
        default:
            if lowered.hasPrefix("current_setting("), lowered.hasSuffix(")") {
                let name = unquote(String(lowered.dropFirst(16).dropLast())).lowercased()
                guard let value = setting(name, state: state) else { return nil }
                return ("current_setting", "text", value)
            }
            if Int(expression) != nil { return ("?column?", "integer", expression) }
            if expression.count >= 2, expression.hasPrefix("'"), expression.hasSuffix("'") {
                return ("?column?", "character varying", String(expression.dropFirst().dropLast()))
            }
            return nil
        }
    }
}
#endif
