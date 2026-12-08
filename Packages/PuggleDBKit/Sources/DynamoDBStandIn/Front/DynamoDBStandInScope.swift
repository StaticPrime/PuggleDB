import AuroraStandIn

/// What a control command acts on: the accounts, tables and temporary access keys its URL names
/// (`POST /_puggledb/settle?table=Music&table=Orders&account=123456789012`, each name repeated or comma-separated), or
/// everything in the run when it names none.
///
/// Live suites share one stand-in, so a command one test sends for its own tables mustn't end another test's CREATING
/// table or fault rules: a test names its tables (and, for `expire`, its account or its session's access key).
/// - `settle`: only the named tables' changes (table and index statuses, backups, restores, exports, imports, replicas,
///   Kinesis destinations, Contributor Insights, table settings and resource policies) end now.
/// - `replicate`: only the named global tables are caught up.
/// - `refresh-counts`: only the named tables are counted afresh.
/// - `faults`: `POST` replaces only the rules within the scope, and each rule posted is narrowed to it (a rule naming
///   no table matches the scope's tables); `DELETE` removes those rules and `GET` lists them.
/// - `expire`: only the named accounts' temporary keys (those the stand-in has given out or seen so far) and the named
///   access keys expire; tokens and assertions expire only when nothing is named.
/// A table is named by its name (in any region of the named accounts, or of any account when none is named).
package struct DynamoDBStandInScope: Sendable, Hashable {
    package var accounts: Set<String>
    package var tables: Set<String>
    /// Temporary access key IDs, for `expire`.
    package var accessKeys: Set<String>

    /// The whole run.
    package static let everything = DynamoDBStandInScope()

    package init(accounts: Set<String> = [], tables: Set<String> = [], accessKeys: Set<String> = []) {
        self.accounts = accounts
        self.tables = tables
        self.accessKeys = accessKeys
    }

    /// The scope a control request's URL names: `account`, `table` and `accessKeyId` items, each repeated or
    /// comma-separated.
    package init(request: StandInHTTPServer.Request) {
        func values(_ name: String) -> Set<String> {
            Set(request.query.filter { $0.name == name }.flatMap { $0.value.split(separator: ",").map(String.init) }.filter { !$0.isEmpty })
        }
        self.init(accounts: values("account"), tables: values("table"), accessKeys: values("accessKeyId"))
    }

    /// Whether it names nothing, so commands act on the whole run.
    package var isEverything: Bool { accounts.isEmpty && tables.isEmpty && accessKeys.isEmpty }

    /// Whether `account`'s table `table` is in it; a nil `table` (something of the account's that isn't a table's) is
    /// in it only when it names no tables.
    package func contains(account: String, table: String?) -> Bool {
        if isEverything { return true }
        if accounts.isEmpty, tables.isEmpty { return false }
        if !accounts.isEmpty, !accounts.contains(account) { return false }
        return tables.isEmpty || table.map(tables.contains) == true
    }

    /// Whether the table a DynamoDB ARN (a table's, or a backup's, export's, import's or stream's under it) belongs to is
    /// in it; an ARN that isn't one is in it only when it names nothing.
    package func contains(arn: String) -> Bool {
        guard let parsed = DynamoDBStandInRewrite.ARN(arn) else { return isEverything }
        return contains(account: parsed.account, table: parsed.table)
    }

    /// `rule` narrowed to the scope: its tables and accounts, when it names none, are the scope's; when it names some,
    /// those outside the scope are dropped (so it matches nothing if none is left).
    package func narrowing(_ rule: DynamoDBStandInFaultRule) -> DynamoDBStandInFaultRule {
        var rule = rule
        if !tables.isEmpty { rule.match.tables = rule.match.tables.map { $0.filter(tables.contains) } ?? tables.sorted() }
        if !accounts.isEmpty { rule.match.accounts = rule.match.accounts.map { $0.filter(accounts.contains) } ?? accounts.sorted() }
        return rule
    }

    /// Whether a fault rule lies within the scope: every table and account it's limited to is the scope's.
    package func owns(_ rule: DynamoDBStandInFaultRule) -> Bool {
        if isEverything { return true }
        if !tables.isEmpty { guard let named = rule.match.tables, Set(named).isSubset(of: tables) else { return false } }
        if !accounts.isEmpty { guard let named = rule.match.accounts, Set(named).isSubset(of: accounts) else { return false } }
        return !tables.isEmpty || !accounts.isEmpty
    }

    /// The scope as the control endpoint's replies give it: `{"accounts": [...], "tables": [...]}`, or "everything".
    package var json: DynamoDBStandInJSON {
        guard !isEverything else { return "everything" }
        var members: [String: DynamoDBStandInJSON] = [:]
        if !accounts.isEmpty { members["accounts"] = .array(accounts.sorted().map(DynamoDBStandInJSON.string)) }
        if !tables.isEmpty { members["tables"] = .array(tables.sorted().map(DynamoDBStandInJSON.string)) }
        if !accessKeys.isEmpty { members["accessKeys"] = .array(accessKeys.sorted().map(DynamoDBStandInJSON.string)) }
        return .object(members)
    }
}
