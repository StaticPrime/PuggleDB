import Foundation

/// One of Redshift's configuration parameters (https://docs.aws.amazon.com/redshift/latest/dg/cm_chap_ConfigurationRef.html):
/// how its values are read, and whether PostgreSQL keeps it under the same name (`isNative`) or the stand-in keeps it
/// as `pg_standin.<name>`.
struct RedshiftStandInParameter: Sendable {
    enum Kind: Sendable {
        case boolean
        case integer(ClosedRange<Int>?)
        case number(ClosedRange<Double>)
        case text
    }

    let name: String
    let kind: Kind
    let isNative: Bool

    init(_ name: String, _ kind: Kind = .text, isNative: Bool = false) {
        self.name = name
        self.kind = kind
        self.isNative = isNative
    }
}

// MARK: The rules

extension RedshiftStandInRules {
    /// Redshift's parameters by name, the ones `pg_standin.parameters()` lists.
    static let parameters: [String: RedshiftStandInParameter] = Dictionary(uniqueKeysWithValues: [
        RedshiftStandInParameter("analyze_threshold_percent", .number(0...100)),
        RedshiftStandInParameter("cast_super_null_on_error", .boolean),
        RedshiftStandInParameter("datestyle", isNative: true),
        RedshiftStandInParameter("default_geometry_encoding", .integer(1...2)),
        RedshiftStandInParameter("describe_field_name_in_uppercase", .boolean),
        RedshiftStandInParameter("downcase_delimited_identifier", .boolean),
        RedshiftStandInParameter("enable_case_sensitive_identifier", .boolean),
        RedshiftStandInParameter("enable_case_sensitive_super_attribute", .boolean),
        RedshiftStandInParameter("enable_numeric_rounding", .boolean),
        RedshiftStandInParameter("enable_result_cache_for_session", .boolean),
        RedshiftStandInParameter("enable_vacuum_boost", .boolean),
        RedshiftStandInParameter("error_on_nondeterministic_update", .boolean),
        RedshiftStandInParameter("extra_float_digits", isNative: true),
        RedshiftStandInParameter("json_parse_dedupe_duplicates", .boolean),
        RedshiftStandInParameter("json_parse_truncate_strings", .boolean),
        RedshiftStandInParameter("max_concurrency_scaling_clusters", .integer(0...10)),
        RedshiftStandInParameter("mv_enable_aqmv_for_session", .boolean),
        RedshiftStandInParameter("navigate_super_null_on_error", .boolean),
        RedshiftStandInParameter("parse_super_null_on_error", .boolean),
        RedshiftStandInParameter("query_group"),
        RedshiftStandInParameter("search_path", isNative: true),
        RedshiftStandInParameter("spectrum_query_maxerror", .integer(nil)),
        RedshiftStandInParameter("statement_timeout", isNative: true),
        RedshiftStandInParameter("stored_proc_log_min_messages"),
        RedshiftStandInParameter("timezone", isNative: true),
        RedshiftStandInParameter("use_fips_ssl", .boolean),
        RedshiftStandInParameter("wlm_query_slot_count", .integer(1...50)),
    ].map { ($0.name, $0) })

    /// The parameters whose value the front keeps for the session too.
    static let frontParameters: Set<String> = ["query_group", "enable_case_sensitive_identifier"]

    static let setParameter = RedshiftStandInRule(
        "setting.set",
        sources: ["dg/r_SET.html", "dg/cm_chap_ConfigurationRef.html"],
        summary: "SET of a Redshift parameter PostgreSQL doesn't have keeps it in the session as pg_standin.<name>, booleans as on or off; SET … TO DEFAULT resets it.")

    static let nativeParameter = RedshiftStandInRule(
        "setting.native",
        sources: ["dg/r_SET.html", "dg/r_datestyle.html", "dg/r_extra_float_digits.html", "dg/r_search_path.html",
                  "dg/r_statement_timeout.html", "dg/r_timezone_config.html"],
        summary: "SET and RESET of datestyle, extra_float_digits, search_path, statement_timeout and timezone (and SET TIME ZONE) go to the backend as written.")

    static let seed = RedshiftStandInRule(
        "setting.seed",
        sources: ["dg/r_SET.html"],
        summary: "SET SEED goes to the backend as written, seeding RANDOM.")

    static let contextVariable = RedshiftStandInRule(
        "setting.context-variable",
        sources: ["dg/r_SET.html", "dg/r_SET_CONFIG.html"],
        summary: "SET of a name with a dot in it (a context variable such as app_context.user_id) goes to the backend as written.")

    static let unknownParameter = RedshiftStandInRule(
        "setting.unknown",
        sources: ["dg/r_SET.html", "dg/r_SHOW.html", "dg/cm_chap_ConfigurationRef.html"],
        summary: "SET, RESET or SHOW of a name that isn't one of Redshift's parameters is refused.",
        code: "42704", message: "unrecognized configuration parameter \"{name}\"")

    static let booleanValue = RedshiftStandInRule(
        "setting.boolean",
        sources: ["dg/cm_chap_ConfigurationRef.html"],
        summary: "A boolean parameter takes on, off, true, false, yes, no, 1 or 0.",
        code: "22023", message: "parameter \"{name}\" requires a Boolean value")

    static let integerValue = RedshiftStandInRule(
        "setting.integer",
        sources: ["dg/cm_chap_ConfigurationRef.html"],
        summary: "An integer parameter takes a whole number.",
        code: "22023", message: "parameter \"{name}\" requires an integer value")

    static let numericValue = RedshiftStandInRule(
        "setting.number",
        sources: ["dg/r_analyze_threshold_percent.html"],
        summary: "A numeric parameter takes a number.",
        code: "22023", message: "parameter \"{name}\" requires a numeric value")

    static let valueRange = RedshiftStandInRule(
        "setting.range",
        sources: ["dg/r_analyze_threshold_percent.html", "dg/r_wlm_query_slot_count.html", "dg/r_max_concurrency_scaling_clusters.html",
                  "dg/r_default_geometry_encoding.html"],
        summary: "A number outside a parameter's documented values is refused.",
        code: "22023", message: "{value} is outside the valid range for parameter \"{name}\" ({minimum} .. {maximum})")

    static let oneValue = RedshiftStandInRule(
        "setting.one-value",
        sources: ["dg/r_SET.html"],
        summary: "Only search_path and datestyle take a list of values.",
        code: "22023", message: "SET {name} takes only one argument")

    static let localGap = RedshiftStandInRule(
        "setting.local-gap",
        sources: ["dg/r_SET.html", "dg/r_query_group.html", "dg/r_enable_case_sensitive_identifier.html"],
        summary: "SET LOCAL of query_group or enable_case_sensitive_identifier, whose value the front keeps for the session and can't undo when the transaction ends, is refused in the stand-in's words.",
        isGap: true)

    static let hiddenParameter = RedshiftStandInRule(
        "setting.hidden",
        sources: ["dg/r_SET.html"],
        summary: "Names under pg_standin, where the stand-in keeps its own state, are refused in the stand-in's words.",
        isGap: true)

    static let queryGroup = RedshiftStandInRule(
        "setting.query-group",
        sources: ["dg/r_query_group.html"],
        summary: "query_group takes any text; the front labels the session's queries with it in the query log.")

    static let caseSensitiveIdentifier = RedshiftStandInRule(
        "setting.case-sensitive-identifier",
        sources: ["dg/r_enable_case_sensitive_identifier.html"],
        summary: "enable_case_sensitive_identifier decides whether quoted names keep their case, for the rest of the text and the session's later statements.")

    static let reset = RedshiftStandInRule(
        "setting.reset",
        sources: ["dg/r_RESET.html"],
        summary: "RESET of a Redshift parameter PostgreSQL doesn't have resets pg_standin.<name>; RESET ALL resets every Redshift parameter.")

    static let show = RedshiftStandInRule(
        "setting.show",
        sources: ["dg/r_SHOW.html"],
        summary: "SHOW of a parameter answers one row with a column named after it, from pg_standin.show_setting; SHOW ALL answers name and setting for every parameter; both are tagged SHOW.")

    /// The rules of the settings area.
    static let settingRules: [RedshiftStandInRule] = [
        setParameter, nativeParameter, seed, contextVariable, unknownParameter, booleanValue, integerValue, numericValue, valueRange, oneValue,
        localGap, hiddenParameter, queryGroup, caseSensitiveIdentifier, reset, show,
    ]

    /// The words after SHOW that start Redshift's SHOW commands for objects (https://docs.aws.amazon.com/redshift/latest/dg/c_SQL_commands.html),
    /// which aren't parameters. SHOW USER LOCKOUT and SHOW {RLS | MASKING} POLICIES take their second word too
    /// (`isShowObject`).
    static let showObjectWords: Set<String> = [
        "COLUMN", "CATALOGS", "COLUMNS", "CONSTRAINTS", "EXTERNAL", "DATABASES", "FUNCTIONS", "GRANTS", "MODEL", "DATASHARES", "PARAMETERS",
        "PROCEDURE", "PROCEDURES", "SCHEMAS", "TABLE", "TABLES", "TEMPLATE", "TEMPLATES", "VIEW",
    ]

    /// Whether a SHOW is one of Redshift's commands for objects rather than a parameter's.
    static func isShowObject(_ statement: RedshiftStandInStatementTokens) -> Bool {
        switch statement.keyword(1) {
        case "USER": statement.isWord(2, "LOCKOUT")
        case "RLS", "MASKING": statement.isWord(2, "POLICIES")
        default: statement.isWord(1, oneOf: showObjectWords)
        }
    }
}

// MARK: Planning

extension RedshiftStandInStatementPlanner {
    /// A value written after SET … TO: what it stands for, or DEFAULT.
    enum SettingValue {
        case value(String)
        case defaultValue
    }

    /// The name at token `index` (a word or a quoted name, with dotted parts), in lower case, and the index after it.
    func settingName(at index: Int) -> (name: String, end: Int)? {
        guard let name = statement.qualifiedName(at: index) else { return nil }
        let parts = name.parts.map { statement.name($0, caseSensitive: false) ?? "" }
        return (parts.joined(separator: "."), name.end)
    }

    // MARK: SET

    mutating func planSet(context: inout RedshiftStandInRewriteContext) {
        plan.isLeaderNodeOnly = true
        plan.apply(Rules.leaderNodeStatement)
        var index = 1
        var isLocal = false
        if statement.isWord(index, "SESSION") {
            // SET SESSION AUTHORIZATION and SET SESSION CHARACTERISTICS are commands of their own.
            if statement.isWord(index + 1, "AUTHORIZATION") || statement.isWord(index + 1, "CHARACTERISTICS") { return }
            index += 1
        } else if statement.isWord(index, "LOCAL") {
            isLocal = true
            index += 1
        }
        let name: String
        let valueStart: Int
        if statement.isWord(index, "TIME"), statement.isWord(index + 1, "ZONE") {
            name = "timezone"
            valueStart = index + 2
            guard valueStart < statement.count else {
                refuseSyntax(at: valueStart)
                return
            }
        } else {
            guard let parsed = settingName(at: index) else {
                refuseSyntax(at: index)
                return
            }
            name = parsed.name
            guard statement.isWord(parsed.end, "TO") || statement.isOperator(parsed.end, "=") else {
                refuseSyntax(at: parsed.end)
                return
            }
            valueStart = parsed.end + 1
            guard valueStart < statement.count else {
                refuseSyntax(at: valueStart)
                return
            }
        }
        if name == "seed" {
            plan.apply(Rules.seed)
            return
        }
        if name.contains(".") {
            if name.hasPrefix("pg_standin.") {
                gap("settings named pg_standin.*", rule: Rules.hiddenParameter, at: index)
            } else {
                plan.apply(Rules.contextVariable)
            }
            return
        }
        guard let parameter = Rules.parameters[name] else {
            refuse(Rules.unknownParameter, ["name": name], at: index)
            return
        }
        if parameter.isNative {
            plan.apply(Rules.nativeParameter)
            return
        }
        if isLocal, Rules.frontParameters.contains(name) {
            gap("SET LOCAL \(name)", rule: Rules.localGap, at: 0)
            return
        }
        let values = statement.commaSeparated(from: valueStart, before: statement.count)
        guard values.count == 1 else {
            refuse(Rules.oneValue, ["name": name], at: valueStart)
            return
        }
        guard let value = settingValue(values[0]) else {
            refuseSyntax(at: values[0].count <= 1 ? valueStart : values[0].lowerBound + 1)
            return
        }
        plan.apply(Rules.setParameter)
        let setting: String?
        switch value {
        case .defaultValue:
            setting = nil
            plan.action = .replace("RESET pg_standin.\(name)")
            plan.commandTag = "SET"
        case .value(let text):
            guard let normalized = normalizedValue(text, for: parameter, at: valueStart) else { return }
            setting = normalized
            plan.action = .replace("SET \(isLocal ? "LOCAL " : "")pg_standin.\(name) = \(RedshiftStandInSQLText.dollarQuoted(normalized))")
        }
        noteFrontSetting(name, setting, context: &context)
    }

    /// The value a SET's value tokens stand for: a word folded to lower case, a quoted name, a string, or a number
    /// (with its sign); nil when the tokens aren't one of those.
    func settingValue(_ range: Range<Int>) -> SettingValue? {
        guard !range.isEmpty else { return nil }
        if range.count == 1 {
            let index = range.lowerBound
            guard let token = statement.token(index) else { return nil }
            switch token.kind {
            case .word:
                return statement.isWord(index, "DEFAULT") ? .defaultValue : .value(statement.name(index, caseSensitive: false) ?? "")
            case .quotedName:
                return .value(statement.name(index, caseSensitive: true) ?? "")
            case .string, .escapeString, .dollarString:
                return statement.stringValue(index).map(SettingValue.value)
            case .number:
                return .value(statement.text(index))
            default:
                return nil
            }
        }
        if range.count == 2, statement.isOperator(range.lowerBound, "-") || statement.isOperator(range.lowerBound, "+"),
           statement.token(range.lowerBound + 1)?.kind == .number {
            let sign = statement.isOperator(range.lowerBound, "-") ? "-" : ""
            return .value(sign + statement.text(range.lowerBound + 1))
        }
        return nil
    }

    /// The value as the stand-in keeps it (a boolean as on or off), or nil after refusing it.
    mutating func normalizedValue(_ text: String, for parameter: RedshiftStandInParameter, at index: Int) -> String? {
        switch parameter.kind {
        case .boolean:
            switch text.lowercased() {
            case "on", "true", "yes", "1", "t", "y":
                return "on"
            case "off", "false", "no", "0", "f", "n":
                return "off"
            default:
                refuse(Rules.booleanValue, ["name": parameter.name], at: index)
                return nil
            }
        case .integer(let range):
            guard let number = Int(text) else {
                refuse(Rules.integerValue, ["name": parameter.name], at: index)
                return nil
            }
            if let range, !range.contains(number) {
                refuse(Rules.valueRange, ["value": text, "name": parameter.name, "minimum": String(range.lowerBound),
                                          "maximum": String(range.upperBound)], at: index)
                return nil
            }
            return String(number)
        case .number(let range):
            guard let number = Double(text), number.isFinite else {
                refuse(Rules.numericValue, ["name": parameter.name], at: index)
                return nil
            }
            if !range.contains(number) {
                refuse(Rules.valueRange, ["value": text, "name": parameter.name, "minimum": Self.formatted(range.lowerBound),
                                          "maximum": Self.formatted(range.upperBound)], at: index)
                return nil
            }
            return text
        case .text:
            return text
        }
    }

    static func formatted(_ number: Double) -> String {
        number == number.rounded() ? String(Int(number)) : String(number)
    }

    /// Tells the front about a parameter it keeps for the session, and the rest of the text about case-sensitive names.
    mutating func noteFrontSetting(_ name: String, _ value: String?, context: inout RedshiftStandInRewriteContext) {
        switch name {
        case "query_group":
            plan.effects.append(.setting(name: name, value: value))
            plan.apply(Rules.queryGroup)
        case "enable_case_sensitive_identifier":
            plan.effects.append(.setting(name: name, value: value))
            plan.apply(Rules.caseSensitiveIdentifier)
            context.caseSensitiveIdentifiers = value == "on"
        default:
            break
        }
    }

    // MARK: RESET

    mutating func planReset(context: inout RedshiftStandInRewriteContext) {
        plan.isLeaderNodeOnly = true
        plan.apply(Rules.leaderNodeStatement)
        if statement.isWord(1, "SESSION"), statement.isWord(2, "AUTHORIZATION") { return }
        if statement.isWord(1, "TIME"), statement.isWord(2, "ZONE"), statement.count == 3 {
            plan.apply(Rules.nativeParameter)
            return
        }
        if statement.isWord(1, "ALL"), statement.count == 2 {
            plan.apply(Rules.reset)
            let names = Rules.parameters.values.sorted { $0.name < $1.name }
                .map { $0.isNative ? "RESET \($0.name)" : "RESET pg_standin.\($0.name)" }
            plan.action = .replace("DO $reset$BEGIN " + names.joined(separator: "; ") + "; END$reset$")
            plan.commandTag = "RESET"
            for name in Rules.frontParameters.sorted() {
                noteFrontSetting(name, nil, context: &context)
            }
            return
        }
        guard let parsed = settingName(at: 1) else {
            refuseSyntax(at: 1)
            return
        }
        if parsed.end < statement.count {
            refuseSyntax(at: parsed.end)
            return
        }
        let name = parsed.name
        if name == "seed" {
            refuse(Rules.unknownParameter, ["name": name], at: 1)
            return
        }
        if name.contains(".") {
            if name.hasPrefix("pg_standin.") {
                gap("settings named pg_standin.*", rule: Rules.hiddenParameter, at: 1)
            } else {
                plan.apply(Rules.contextVariable)
            }
            return
        }
        guard let parameter = Rules.parameters[name] else {
            refuse(Rules.unknownParameter, ["name": name], at: 1)
            return
        }
        if parameter.isNative {
            plan.apply(Rules.nativeParameter)
            return
        }
        plan.apply(Rules.reset)
        plan.action = .replace("RESET pg_standin.\(name)")
        noteFrontSetting(name, nil, context: &context)
    }

    // MARK: SHOW

    mutating func planShow(context: RedshiftStandInRewriteContext) {
        plan.isLeaderNodeOnly = true
        plan.apply(Rules.leaderNodeStatement)
        if Rules.isShowObject(statement) {
            planShowObject(context: context)
            return
        }
        plan.commandTag = "SHOW"
        if statement.isWord(1, "ALL"), statement.count == 2 {
            plan.apply(Rules.show)
            plan.action = .replace("SELECT * FROM pg_standin.show_all()")
            return
        }
        let name: String
        if statement.isWord(1, "TIME"), statement.isWord(2, "ZONE"), statement.count == 3 {
            name = "timezone"
        } else {
            guard let parsed = settingName(at: 1) else {
                refuseSyntax(at: 1)
                return
            }
            if parsed.end < statement.count {
                refuseSyntax(at: parsed.end)
                return
            }
            name = parsed.name
        }
        guard Rules.parameters[name] != nil else {
            if name.hasPrefix("pg_standin.") {
                gap("settings named pg_standin.*", rule: Rules.hiddenParameter, at: 1)
            } else {
                refuse(Rules.unknownParameter, ["name": name], at: 1)
            }
            return
        }
        plan.apply(Rules.show)
        plan.action = .replace("SELECT pg_standin.show_setting(\(RedshiftStandInSQLText.dollarQuoted(name))) AS \(RedshiftStandInSQLText.quotedName(name))")
    }
}
