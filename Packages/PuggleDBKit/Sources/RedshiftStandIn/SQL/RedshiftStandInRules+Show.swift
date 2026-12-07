import Foundation

// MARK: Rules

extension RedshiftStandInRules {
    static let showListing = RedshiftStandInRule(
        "show.listing",
        sources: ["dg/r_SHOW_DATABASES.html", "dg/r_SHOW_SCHEMAS.html", "dg/r_SHOW_TABLES.html", "dg/r_SHOW_COLUMNS.html",
                  "dg/r_SHOW_CONSTRAINTS.html", "dg/r_SHOW_FUNCTIONS.html", "dg/r_SHOW_PROCEDURES.html", "dg/r_SHOW_PARAMETERS.html",
                  "dg/r_SHOW_DATASHARES.html", "dg/r_DESC_DATASHARE.html"],
        summary: "SHOW DATABASES, SCHEMAS, TABLES, COLUMNS, CONSTRAINTS, FUNCTIONS, PROCEDURES, PARAMETERS and DATASHARES, and DESC DATASHARE, in their pages' forms, read the stand-in's function for the command (pg_standin.show_databases and the rest, desc_datashare for DESC), names folded as identifiers are, LIKE's pattern and LIMIT's number as written. SHOW TABLES and SHOW COLUMNS also take the schema without its database and the table without its database, as the pages' examples do. They're tagged SHOW, and DESC DATASHARE DESC (inferred). The functions check LIMIT's range and refuse more than 10,000 rows without one.")

    static let showDefinition = RedshiftStandInRule(
        "show.definition",
        sources: ["dg/r_SHOW_TABLE.html", "dg/r_SHOW_VIEW.html", "dg/r_SHOW_PROCEDURE.html", "dg/r_SHOW_EXTERNAL_TABLE.html"],
        summary: "SHOW TABLE and SHOW VIEW of [schema.]name, SHOW PROCEDURE [schema.]name [(argument types)] and SHOW EXTERNAL TABLE schema.table [PARTITION] read the statement that recreates the object from pg_standin.show_table, show_view, show_procedure and show_external_table, tagged SHOW.")

    static let showGrants = RedshiftStandInRule(
        "show.grants",
        sources: ["dg/r_SHOW_GRANTS.html", "dg/r_SHOW_COLUMN_GRANTS.html"],
        summary: "SHOW GRANTS ON DATABASE, SCHEMA, TABLE (or a table's name alone) or FUNCTION with its argument types, each [FOR {user | ROLE role | PUBLIC}] [LIMIT n]; SHOW GRANTS FOR {user | ROLE role} [FROM DATABASE db] [LIMIT n]; and SHOW COLUMN GRANTS ON TABLE read pg_standin.show_grants_on_database, show_grants_on_object, show_grants_for and show_column_grants, tagged SHOW. A user's or role's name keeps the case it's quoted in, as user names do everywhere.")

    static let showOtherDatabase = RedshiftStandInRule(
        "show.other-database",
        sources: ["dg/r_SHOW_SCHEMAS.html", "dg/r_SHOW_TABLES.html", "dg/r_SHOW_COLUMNS.html", "dg/r_SHOW_GRANTS.html"],
        summary: "A SHOW command that names another database of the cluster reads that database: alone in its text, it runs on a connection of the session's own to that database. Beside other statements, the stand-in's function refuses it in the stand-in's words.")

    static let showGap = RedshiftStandInRule(
        "show.gap",
        sources: ["dg/r_SHOW_CATALOGS.html", "dg/r_SHOW_MODEL.html", "dg/r_SHOW_POLICIES.html", "dg/r_SHOW_TEMPLATE.html", "dg/r_SHOW_TEMPLATES.html",
                  "dg/r_SHOW_USER_LOCKOUT.html", "dg/r_DESC_IDENTITY_PROVIDER.html", "dg/r_SHOW_DATABASES.html", "dg/r_SHOW_GRANTS.html",
                  "dg/r_SHOW_EXTERNAL_TABLE.html"],
        summary: "SHOW CATALOGS, SHOW MODEL, SHOW RLS POLICIES, SHOW MASKING POLICIES, SHOW TEMPLATE, SHOW TEMPLATES, SHOW USER LOCKOUT, DESC IDENTITY PROVIDER, SHOW DATABASES FROM DATA CATALOG or FROM CATALOG, SHOW GRANTS ON TEMPLATE, SHOW GRANTS ON a FUNCTION without its argument types (the page's form for external schemas and databases made from datashares) and SHOW EXTERNAL TABLE with a database's name are refused in the stand-in's words.",
        isGap: true)

    /// The rules of SHOW's commands for objects and DESC.
    static let showRules: [RedshiftStandInRule] = [showListing, showDefinition, showGrants, showOtherDatabase, showGap]

    /// The backend's own databases, which the stand-in doesn't list: a SHOW naming one stays on the session's
    /// connection, where its function says the database doesn't exist.
    static let unlistedDatabases: Set<String> = ["postgres", "template0", "template1"]
}

// MARK: Planning

extension RedshiftStandInStatementPlanner {
    /// A SHOW command for objects, from the word after SHOW: the stand-in's function for it, or a refusal.
    mutating func planShowObject(context: RedshiftStandInRewriteContext) {
        plan.commandTag = "SHOW"
        var index = 2
        switch statement.keyword(1) {
        case "DATABASES":
            if statement.isWord(index, "FROM") {
                if statement.isWord(index + 1, "DATA"), statement.isWord(index + 2, "CATALOG") {
                    gap("SHOW DATABASES FROM DATA CATALOG", rule: Rules.showGap, at: 0)
                } else if statement.isWord(index + 1, "CATALOG") {
                    gap("SHOW DATABASES FROM CATALOG", rule: Rules.showGap, at: 0)
                } else {
                    refuseSyntax(at: index + 1)
                }
                return
            }
            guard let pattern = showPattern(&index), let limit = showLimit(&index), showEnds(at: index) else { return }
            showCall(Rules.showListing, "show_databases", [pattern, limit])
        case "SCHEMAS":
            guard expectWords(["FROM", "DATABASE"], at: &index), let name = showName(&index, parts: 1...1),
                  let pattern = showPattern(&index), let limit = showLimit(&index), showEnds(at: index) else { return }
            showCall(Rules.showListing, "show_schemas", [showDatabase(name[0], context: context), pattern, limit])
        case "TABLES", "FUNCTIONS", "PROCEDURES":
            let function = "show_" + statement.keyword(1).lowercased()
            guard expectWords(["FROM", "SCHEMA"], at: &index), let name = showName(&index, parts: 1...2),
                  let pattern = showPattern(&index), let limit = showLimit(&index), showEnds(at: index) else { return }
            let database = name.count == 2 ? showDatabase(name[0], context: context) : "NULL"
            showCall(Rules.showListing, function, [database, showValue(name.last), pattern, limit])
        case "COLUMNS":
            guard expectWords(["FROM", "TABLE"], at: &index), let name = showName(&index, parts: 2...3),
                  let pattern = showPattern(&index), let limit = showLimit(&index), showEnds(at: index) else { return }
            let (database, schema, table) = showParts(name, context: context)
            showCall(Rules.showListing, "show_columns", [database, schema, table, pattern, limit])
        case "CONSTRAINTS":
            planShowConstraints(context: context)
        case "PARAMETERS":
            planShowParameters(context: context)
        case "DATASHARES":
            guard let pattern = showPattern(&index), showEnds(at: index) else { return }
            showCall(Rules.showListing, "show_datashares", [pattern, "NULL"])
        case "TABLE", "VIEW":
            let function = statement.isWord(1, "TABLE") ? "show_table" : "show_view"
            guard let name = showName(&index, parts: 1...2), showEnds(at: index) else { return }
            showCall(Rules.showDefinition, function, ["NULL", name.count == 2 ? showValue(name[0]) : "NULL", showValue(name.last)])
        case "PROCEDURE":
            guard let name = showName(&index, parts: 1...2) else { return }
            var types = "NULL"
            if statement.isPunctuation(index, "(") {
                guard let close = statement.closing(index) else {
                    refuseSyntax(at: statement.count)
                    return
                }
                types = RedshiftStandInSQLText.dollarQuoted(statement.text(index + 1, through: close - 1))
                index = close + 1
            }
            guard showEnds(at: index) else { return }
            showCall(Rules.showDefinition, "show_procedure", ["NULL", name.count == 2 ? showValue(name[0]) : "NULL", showValue(name.last), types])
        case "EXTERNAL":
            guard expectWords(["TABLE"], at: &index), let name = showName(&index, parts: 2...3) else { return }
            if name.count == 3 {
                gap("SHOW EXTERNAL TABLE with a database's name", rule: Rules.showGap, at: 3)
                return
            }
            let partition = statement.isWord(index, "PARTITION")
            if partition { index += 1 }
            guard showEnds(at: index) else { return }
            showCall(Rules.showDefinition, "show_external_table", [showValue(name[0]), showValue(name[1]), partition ? "true" : "false"])
        case "GRANTS":
            planShowGrants(context: context)
        case "COLUMN":
            guard expectWords(["GRANTS", "ON", "TABLE"], at: &index), let name = showName(&index, parts: 2...3),
                  let principal = showPrincipal(&index, allowsPublic: true), let limit = showLimit(&index), showEnds(at: index) else { return }
            let (database, schema, table) = showParts(name, context: context)
            showCall(Rules.showGrants, "show_column_grants", [database, schema, table, principal.kind, principal.name, limit])
        case "USER", "RLS", "MASKING":
            // SHOW USER LOCKOUT, SHOW RLS POLICIES and SHOW MASKING POLICIES.
            gap("SHOW \(statement.keyword(1)) \(statement.keyword(2))", rule: Rules.showGap, at: 0)
        default:
            // SHOW CATALOGS, MODEL, TEMPLATE and TEMPLATES.
            gap("SHOW " + statement.keyword(1), rule: Rules.showGap, at: 0)
        }
    }

    /// SHOW CONSTRAINTS {PRIMARY KEYS | FOREIGN KEYS [EXPORTED]} FROM TABLE [database.]schema.table [LIMIT n].
    private mutating func planShowConstraints(context: RedshiftStandInRewriteContext) {
        var index = 2
        let primary = statement.isWord(index, "PRIMARY")
        guard expectWords([primary ? "PRIMARY" : "FOREIGN", "KEYS"], at: &index) else { return }
        let exported = !primary && statement.isWord(index, "EXPORTED")
        if exported { index += 1 }
        guard expectWords(["FROM", "TABLE"], at: &index), let name = showName(&index, parts: 2...3), let limit = showLimit(&index),
              showEnds(at: index) else { return }
        let (database, schema, table) = showParts(name, context: context)
        if primary {
            showCall(Rules.showListing, "show_primary_keys", [database, schema, table, limit])
        } else {
            showCall(Rules.showListing, "show_foreign_keys", [database, schema, table, exported ? "true" : "false", limit])
        }
    }

    /// SHOW PARAMETERS OF {FUNCTION | PROCEDURE} [database.]schema.name(types) [LIKE 'pattern'].
    private mutating func planShowParameters(context: RedshiftStandInRewriteContext) {
        var index = 2
        guard expectWords(["OF"], at: &index) else { return }
        guard statement.isWord(index, oneOf: ["FUNCTION", "PROCEDURE"]) else {
            refuseSyntax(at: index)
            return
        }
        let kind = statement.keyword(index)
        index += 1
        guard let name = showName(&index, parts: 2...3) else { return }
        guard statement.isPunctuation(index, "(") else {
            refuseSyntax(at: index)
            return
        }
        guard let close = statement.closing(index) else {
            refuseSyntax(at: statement.count)
            return
        }
        let types = RedshiftStandInSQLText.dollarQuoted(statement.text(index + 1, through: close - 1))
        index = close + 1
        guard let pattern = showPattern(&index), showEnds(at: index) else { return }
        let (database, schema, routine) = showParts(name, context: context)
        showCall(Rules.showListing, "show_parameters", [RedshiftStandInSQLText.dollarQuoted(kind), database, schema, routine, types, pattern, "NULL"])
    }

    /// SHOW GRANTS ON … [FOR …] [LIMIT n], and SHOW GRANTS FOR {user | ROLE role} [FROM DATABASE db] [LIMIT n].
    private mutating func planShowGrants(context: RedshiftStandInRewriteContext) {
        var index = 2
        if statement.isWord(index, "FOR") {
            guard let principal = showPrincipal(&index, allowsPublic: false) else { return }
            var database = "NULL"
            if statement.isWord(index, "FROM") {
                index += 1
                guard expectWords(["DATABASE"], at: &index), let name = showName(&index, parts: 1...1) else { return }
                database = showDatabase(name[0], context: context)
            }
            guard let limit = showLimit(&index), showEnds(at: index) else { return }
            showCall(Rules.showGrants, "show_grants_for", [principal.kind, principal.name, database, limit])
            return
        }
        guard expectWords(["ON"], at: &index) else { return }
        let call: (function: String, arguments: [String])
        switch statement.keyword(index) {
        case "DATABASE":
            index += 1
            guard let name = showName(&index, parts: 1...1) else { return }
            call = ("show_grants_on_database", [showDatabase(name[0], context: context)])
        case "SCHEMA":
            index += 1
            guard let name = showName(&index, parts: 1...2) else { return }
            let database = name.count == 2 ? showDatabase(name[0], context: context) : "NULL"
            call = ("show_grants_on_object", [RedshiftStandInSQLText.dollarQuoted("SCHEMA"), database, showValue(name.last), "NULL", "NULL"])
        case "TABLE":
            index += 1
            guard let name = showName(&index, parts: 2...3) else { return }
            let (database, schema, table) = showParts(name, context: context)
            call = ("show_grants_on_object", [RedshiftStandInSQLText.dollarQuoted("TABLE"), database, schema, table, "NULL"])
        case "FUNCTION":
            index += 1
            guard let name = showName(&index, parts: 2...3) else { return }
            guard statement.isPunctuation(index, "(") else {
                gap("SHOW GRANTS ON FUNCTION without its argument types", rule: Rules.showGap, at: 0)
                return
            }
            guard let close = statement.closing(index) else {
                refuseSyntax(at: statement.count)
                return
            }
            let types = RedshiftStandInSQLText.dollarQuoted(statement.text(index + 1, through: close - 1))
            index = close + 1
            let (database, schema, function) = showParts(name, context: context)
            call = ("show_grants_on_object", [RedshiftStandInSQLText.dollarQuoted("FUNCTION"), database, schema, function, types])
        case "TEMPLATE":
            gap("SHOW GRANTS ON TEMPLATE", rule: Rules.showGap, at: 0)
            return
        default:
            // A table's name alone, found on the search path.
            guard let name = showName(&index, parts: 1...1) else { return }
            call = ("show_grants_on_object", [RedshiftStandInSQLText.dollarQuoted("TABLE"), "NULL", "NULL", showValue(name[0]), "NULL"])
        }
        guard let principal = showPrincipal(&index, allowsPublic: true), let limit = showLimit(&index), showEnds(at: index) else { return }
        showCall(Rules.showGrants, call.function, call.arguments + [principal.kind, principal.name, limit])
    }

    /// DESC DATASHARE name [OF [ACCOUNT 'id'] NAMESPACE 'guid'], and DESC IDENTITY PROVIDER, which the stand-in doesn't
    /// play.
    mutating func planDescribe(context: RedshiftStandInRewriteContext) {
        plan.isLeaderNodeOnly = true
        plan.apply(Rules.leaderNodeStatement)
        if statement.isWord(1, "IDENTITY"), statement.isWord(2, "PROVIDER") {
            gap("DESC IDENTITY PROVIDER", rule: Rules.showGap, at: 0)
            return
        }
        guard statement.isWord(1, "DATASHARE") else {
            refuseSyntax(at: 1)
            return
        }
        plan.commandTag = "DESC"
        var index = 2
        guard let name = showName(&index, parts: 1...1) else { return }
        var account = "NULL"
        var namespace = "NULL"
        if statement.isWord(index, "OF") {
            index += 1
            if statement.isWord(index, "ACCOUNT") {
                index += 1
                guard let value = showString(&index) else { return }
                account = value
            }
            guard expectWords(["NAMESPACE"], at: &index), let value = showString(&index) else { return }
            namespace = value
        }
        guard showEnds(at: index) else { return }
        showCall(Rules.showListing, "desc_datashare", [showValue(name[0]), account, namespace])
    }

    // MARK: Pieces

    /// Sends `SELECT * FROM pg_standin.<function>(arguments)` in the command's place.
    private mutating func showCall(_ rule: RedshiftStandInRule, _ function: String, _ arguments: [String]) {
        plan.apply(rule)
        plan.action = .replace("SELECT * FROM pg_standin.\(function)(\(arguments.joined(separator: ", ")))")
    }

    /// A name's text for the backend, or NULL.
    private func showValue(_ name: String?) -> String {
        RedshiftStandInSQLText.value(name)
    }

    /// The words `words`, in order, from `index` on; the text is refused at the first that isn't there.
    private mutating func expectWords(_ words: [String], at index: inout Int) -> Bool {
        for word in words {
            guard statement.isWord(index, word) else {
                refuseSyntax(at: index)
                return false
            }
            index += 1
        }
        return true
    }

    /// The parts of a name of `parts` parts at `index`, folded as identifiers are; the text is refused when there's no
    /// name there or it has too few or too many parts.
    private mutating func showName(_ index: inout Int, parts: ClosedRange<Int>) -> [String]? {
        guard let name = statement.qualifiedName(at: index) else {
            refuseSyntax(at: index)
            return nil
        }
        guard parts.contains(name.parts.count) else {
            // Too few parts: whatever follows the name; too many: the dot before the first part too many.
            refuseSyntax(at: name.parts.count < parts.lowerBound ? name.end : name.parts[parts.upperBound] - 1)
            return nil
        }
        index = name.end
        return name.parts.map { statement.name($0, caseSensitive: caseSensitive) ?? "" }
    }

    /// The database, schema and object of a name of two or three parts, for the backend; a database other than the
    /// session's sends the text to it.
    private mutating func showParts(_ name: [String], context: RedshiftStandInRewriteContext) -> (String, String, String) {
        let database = name.count == 3 ? showDatabase(name[0], context: context) : "NULL"
        return (database, showValue(name[name.count - 2]), showValue(name[name.count - 1]))
    }

    /// The database a SHOW names, for its function. When it's another database of the cluster and the text holds this
    /// statement alone, the text runs on a connection to it; in a failed transaction block it stays, and the server
    /// refuses it as it refuses everything there.
    private mutating func showDatabase(_ name: String, context: RedshiftStandInRewriteContext) -> String {
        if name != session.database, context.statementCount == 1, !context.inFailedBlock, !Rules.unlistedDatabases.contains(name) {
            plan.database = name
            plan.apply(Rules.showOtherDatabase)
        }
        return showValue(name)
    }

    /// `LIKE 'pattern'` at `index`, as the pattern's text for the backend, or NULL without one; nil when the text is
    /// refused.
    private mutating func showPattern(_ index: inout Int) -> String? {
        guard statement.isWord(index, "LIKE") else { return "NULL" }
        index += 1
        return showString(&index)
    }

    /// An ordinary string at `index`, as its text for the backend; nil when the text is refused. An `E'…'` string is
    /// refused as everywhere else (`syntax.escape-string`).
    private mutating func showString(_ index: inout Int) -> String? {
        if statement.token(index)?.kind == .escapeString {
            plan.action = .refuseText(Rules.escapeString.refusal(["token": String(statement.text(index).dropFirst())],
                                                                 position: position(index).map { $0 + 1 }, logText: logText))
            return nil
        }
        guard statement.token(index)?.kind == .string, let value = statement.stringValue(index) else {
            refuseSyntax(at: index)
            return nil
        }
        index += 1
        return RedshiftStandInSQLText.dollarQuoted(value)
    }

    /// `LIMIT n` at `index`, as the number for the backend, or NULL without one; nil when the text is refused. A number
    /// outside 0 to 10,000 goes as one just past the range, so the function refuses it in its words.
    private mutating func showLimit(_ index: inout Int) -> String? {
        guard statement.isWord(index, "LIMIT") else { return "NULL" }
        index += 1
        let negative = statement.isOperator(index, "-")
        if negative { index += 1 }
        guard statement.token(index)?.kind == .number, statement.text(index).allSatisfy({ ("0"..."9").contains($0) }) else {
            refuseSyntax(at: index)
            return nil
        }
        let digits = statement.text(index)
        index += 1
        if negative { return digits.allSatisfy { $0 == "0" } ? "0" : "-1" }
        guard let value = Int(digits), value <= 10_000 else { return "10001" }
        return String(value)
    }

    /// `FOR {user | ROLE role | PUBLIC}` at `index`, as the kind and name for the backend (NULL and NULL without one);
    /// nil when the text is refused. Names keep the case they're quoted in.
    private mutating func showPrincipal(_ index: inout Int, allowsPublic: Bool) -> (kind: String, name: String)? {
        guard statement.isWord(index, "FOR") else { return ("NULL", "NULL") }
        index += 1
        if allowsPublic, statement.isWord(index, "PUBLIC") {
            index += 1
            return (RedshiftStandInSQLText.dollarQuoted("public"), "NULL")
        }
        var kind = "user"
        if statement.isWord(index, "ROLE"), statement.isName(index + 1) {
            kind = "role"
            index += 1
        }
        guard statement.isName(index), let name = statement.name(index, caseSensitive: caseSensitive, keepCase: true) else {
            refuseSyntax(at: index)
            return nil
        }
        index += 1
        return (RedshiftStandInSQLText.dollarQuoted(kind), RedshiftStandInSQLText.dollarQuoted(name))
    }

    /// Whether the command ends at `index`; the text is refused at what follows otherwise.
    private mutating func showEnds(at index: Int) -> Bool {
        guard index >= statement.count else {
            refuseSyntax(at: index)
            return false
        }
        return true
    }
}
