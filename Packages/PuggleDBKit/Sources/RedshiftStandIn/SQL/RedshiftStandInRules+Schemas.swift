import Foundation

// MARK: The rules

extension RedshiftStandInRules {
    static let schemaQuota = RedshiftStandInRule(
        "schema.quota",
        sources: ["dg/r_CREATE_SCHEMA.html", "dg/r_ALTER_SCHEMA.html"],
        summary: "CREATE SCHEMA … QUOTA and ALTER SCHEMA … QUOTA set the schema's quota through pg_standin.set_schema_quota, in megabytes: a quota in MB, GB (the unit when none is given) or TB, each 1024 of the one before, or UNLIMITED for none. CREATE SCHEMA IF NOT EXISTS sets it only on a schema it made. The client hears the statement's own tag.")

    /// The rules of the schema area.
    static let schemaRules: [RedshiftStandInRule] = [schemaQuota]
}

// MARK: Planning

extension RedshiftStandInStatementPlanner {
    /// CREATE SCHEMA and ALTER SCHEMA with QUOTA (https://docs.aws.amazon.com/redshift/latest/dg/r_CREATE_SCHEMA.html,
    /// https://docs.aws.amazon.com/redshift/latest/dg/r_ALTER_SCHEMA.html): true when the statement is one this plans.
    /// Without QUOTA they go through the expression rules as written.
    mutating func planSchemas(context: inout RedshiftStandInRewriteContext) -> Bool {
        guard statement.isWord(1, "SCHEMA") else { return false }
        // A schema's name is one name: Redshift makes and alters schemas of the connected database only.
        if statement.isWord(0, "CREATE") || statement.isWord(0, "ALTER") {
            var index = 2
            if statement.isWord(0, "CREATE"), statement.isWord(2, "IF"), statement.isWord(3, "NOT"), statement.isWord(4, "EXISTS") { index = 5 }
            if statement.isWord(index, "AUTHORIZATION") { index += 1 }
            if statement.isName(index), statement.isPunctuation(index + 1, ".") {
                refuseSyntax(at: index + 1)
                return true
            }
        }
        if statement.isWord(0, "CREATE") { return planCreateSchema(context: &context) }
        if statement.isWord(0, "ALTER") { return planAlterSchema(context: &context) }
        return false
    }

    /// CREATE SCHEMA [IF NOT EXISTS] name [AUTHORIZATION user] QUOTA …, or CREATE SCHEMA AUTHORIZATION user QUOTA …, its
    /// schema elements after: the statement without its QUOTA, then the quota set on the schema it named.
    private mutating func planCreateSchema(context: inout RedshiftStandInRewriteContext) -> Bool {
        var index = 2
        let ifNotExists = statement.isWord(index, "IF") && statement.isWord(index + 1, "NOT") && statement.isWord(index + 2, "EXISTS")
        if ifNotExists { index += 3 }
        let schema: String
        if statement.isWord(index, "AUTHORIZATION") {
            // The schema takes the user's name, which keeps the case it's quoted in.
            guard statement.isName(index + 1), let user = statement.name(index + 1, caseSensitive: caseSensitive, keepCase: true) else {
                return false
            }
            schema = user
            index += 2
        } else {
            guard statement.isName(index), let name = statement.name(index, caseSensitive: caseSensitive) else { return false }
            schema = name
            index += 1
            if statement.isWord(index, "AUTHORIZATION") {
                guard statement.isName(index + 1) else { return false }
                index += 2
            }
        }
        guard statement.isWord(index, "QUOTA") else { return false }
        guard let (megabytes, end) = schemaQuota(at: index + 1) else { return true }
        rewriteExpressions(context: context)
        if case .refuseText = plan.action { return true }
        context.hasWorkInTransaction = true
        if case .refuse = plan.action { return true }
        mergeTableEdits([removal(index..<end)])
        plan.apply(Rules.schemaQuota)
        // UNLIMITED: a new schema has no quota.
        guard let megabytes else { return true }
        let arguments = [RedshiftStandInSQLText.dollarQuoted(schema), String(megabytes)] + (ifNotExists ? ["true"] : [])
        plan.action = .replace(Self.doBlock("EXECUTE \(RedshiftStandInSQLText.dollarQuoted(renderedStatement())); "
            + "PERFORM pg_standin.set_schema_quota(\(arguments.joined(separator: ", ")));"))
        plan.commandTag = "CREATE SCHEMA"
        return true
    }

    /// ALTER SCHEMA name QUOTA …: the quota set on the schema, NULL for UNLIMITED.
    private mutating func planAlterSchema(context: inout RedshiftStandInRewriteContext) -> Bool {
        guard statement.isName(2), let schema = statement.name(2, caseSensitive: caseSensitive), statement.isWord(3, "QUOTA") else { return false }
        guard let (megabytes, end) = schemaQuota(at: 4) else { return true }
        guard end == statement.count else {
            refuseSyntax(at: end)
            return true
        }
        context.hasWorkInTransaction = true
        let quota = megabytes.map(String.init) ?? "NULL"
        plan.action = .replace(Self.doBlock("PERFORM pg_standin.set_schema_quota(\(RedshiftStandInSQLText.dollarQuoted(schema)), \(quota));"))
        plan.commandTag = "ALTER SCHEMA"
        plan.apply(Rules.schemaQuota)
        return true
    }

    /// QUOTA's value from token `start`: megabytes (nil for UNLIMITED) and the index just past it, or nil with the whole
    /// text refused for what isn't a quota.
    private mutating func schemaQuota(at start: Int) -> (megabytes: Int64?, end: Int)? {
        if statement.isWord(start, "UNLIMITED") { return (nil, start + 1) }
        guard let digits = unsignedInteger(start) else {
            refuseSyntax(at: start)
            return nil
        }
        var factor: Int64 = 1024
        var end = start + 1
        if statement.isWord(end, oneOf: ["MB", "GB", "TB"]) {
            factor = ["MB": 1, "GB": 1024, "TB": 1_048_576][statement.keyword(end)] ?? 1024
            end += 1
        }
        let (megabytes, overflow) = (Int64(digits) ?? Int64.max).multipliedReportingOverflow(by: factor)
        return (overflow ? Int64.max : megabytes, end)
    }
}
