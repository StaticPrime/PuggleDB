import Foundation

// MARK: The rules

extension RedshiftStandInRules {
    static let lateBindingView = RedshiftStandInRule(
        "view.late-binding",
        sources: ["dg/r_CREATE_VIEW.html", "dg/PG_GET_LATE_BINDING_VIEW_COLS.html", "dg/r_SHOW_VIEW.html"],
        summary: "CREATE [OR REPLACE] VIEW … WITH NO SCHEMA BINDING makes the view without the clause and marks it late-binding (pg_standin.set_view_attributes), as SHOW VIEW, SHOW TABLES, PG_GET_LATE_BINDING_VIEW_COLS and SVV_DATASHARE_OBJECTS then show it, in one step tagged CREATE VIEW. A schema its query names that doesn't exist is refused in PostgreSQL 8.0's words, as the page says the schema must exist. CREATE OR REPLACE VIEW without the clause makes a late-binding view a standard one again. CREATE MATERIALIZED VIEW takes no WITH NO SCHEMA BINDING: it's a syntax error at WITH. The backend binds the view to what it reads, so dropping or altering that is refused as for a standard view, where Redshift lets it go: inferred, as the stand-in can't play late binding there.")

    static let lateBindingQualified = RedshiftStandInRule(
        "view.late-binding-qualified",
        sources: ["dg/r_CREATE_VIEW.html"],
        summary: "A late-binding view's query must name its tables and views with their schema, as the page says; one that doesn't is refused when the statement runs, in Redshift's words as reported outside AWS's pages (the SQLSTATE inferred).",
        code: "XX000", message: "All the relation names inside should be qualified")

    static let lateBindingRecursive = RedshiftStandInRule(
        "view.late-binding-recursive",
        sources: ["dg/r_CREATE_VIEW.html"],
        summary: "A late-binding view's query can't have a recursive common table expression, as the page says; it's refused when the statement runs, in the stand-in's own words.",
        code: "0A000", message: "recursive common table expressions aren't supported in a late-binding view")

    static let lateBindingGap = RedshiftStandInRule(
        "view.late-binding-gap",
        sources: ["dg/r_CREATE_VIEW.html"],
        summary: "A late-binding view that reads a table, view, column or function that doesn't exist yet, which Redshift takes, is refused in the stand-in's own words when the statement runs: the backend binds a view to what it reads.",
        isGap: true)

    /// The rules of the view area.
    static let viewRules: [RedshiftStandInRule] = [lateBindingView, lateBindingQualified, lateBindingRecursive, lateBindingGap]
}

// MARK: Planning

extension RedshiftStandInStatementPlanner {
    /// CREATE [OR REPLACE] VIEW … WITH NO SCHEMA BINDING, CREATE OR REPLACE VIEW, and CREATE MATERIALIZED VIEW with the
    /// clause (https://docs.aws.amazon.com/redshift/latest/dg/r_CREATE_VIEW.html): true when the statement is one this
    /// plans. A plain CREATE VIEW goes through the expression rules as written.
    mutating func planViews(context: inout RedshiftStandInRewriteContext) -> Bool {
        guard statement.isWord(0, "CREATE") else { return false }
        let replaces = statement.isWord(1, "OR") && statement.isWord(2, "REPLACE")
        var index = replaces ? 3 : 1
        let isMaterialized = statement.isWord(index, "MATERIALIZED")
        if isMaterialized { index += 1 }
        guard statement.isWord(index, "VIEW") else { return false }
        let count = statement.count
        let clause = count >= 4 && statement.isWord(count - 4, "WITH") && statement.isWord(count - 3, "NO") && statement.isWord(count - 2, "SCHEMA")
            && statement.isWord(count - 1, "BINDING") ? count - 4 : nil
        if isMaterialized {
            guard let clause else { return false }
            refuseSyntax(at: clause)
            return true
        }
        guard let name = statement.qualifiedName(at: index + 1) else { return false }
        if let refusal = otherDatabaseRefusal(name) {
            rewriteExpressions(context: context)
            if case .refuseText = plan.action { return true }
            context.hasWorkInTransaction = true
            plan.action = .refuse(refusal)
            return true
        }
        if let clause {
            planLateBindingView(name, clause: clause, context: &context)
            return true
        }
        guard replaces else { return false }
        planReplacedView(name, context: &context)
        return true
    }

    /// CREATE [OR REPLACE] VIEW name [(columns)] AS query WITH NO SCHEMA BINDING: the view made without the clause and
    /// marked late-binding, in one DO block.
    private mutating func planLateBindingView(_ name: RedshiftStandInQualifiedName, clause: Int, context: inout RedshiftStandInRewriteContext) {
        var index = name.end
        if statement.isPunctuation(index, "(") {
            guard let close = statement.closing(index), close < clause else {
                refuseSyntax(at: index)
                return
            }
            index = close + 1
        }
        guard statement.isWord(index, "AS"), index + 1 < clause else {
            refuseSyntax(at: statement.isWord(index, "AS") ? clause : index)
            return
        }
        let query = index + 1
        var pass = RedshiftStandInExpressionPass(statement: statement, session: session, caseSensitive: caseSensitive, logText: logText)
        pass.analyze()
        rewriteExpressions(context: context)
        if case .refuseText = plan.action { return }
        context.hasWorkInTransaction = true
        if statement.isWord(query, "WITH"), statement.isWord(query + 1, "RECURSIVE") {
            refuse(Rules.lateBindingRecursive)
            return
        }
        if pass.relations.contains(where: { $0.count < 2 }) {
            refuse(Rules.lateBindingQualified)
            return
        }
        if case .refuse = plan.action { return }
        mergeTableEdits([removal(clause..<statement.count)])
        var schemas: [String] = []
        for parts in pass.relations {
            let schema = statement.name(parts[parts.count - 2], caseSensitive: caseSensitive) ?? statement.text(parts[parts.count - 2])
            if !schemas.contains(schema) { schemas.append(schema) }
        }
        let quoted = RedshiftStandInSQLText.dollarQuoted
        // The page: "The schema must exist when the view is created, even if the referenced table doesn't exist."
        var body = schemas.map { schema in
            "IF pg_catalog.to_regnamespace(\(quoted(RedshiftStandInSQLText.quotedName(schema)))) IS NULL THEN "
                + "RAISE EXCEPTION USING ERRCODE = '3F000', MESSAGE = \(quoted("schema \"\(schema)\" does not exist")); END IF; "
        }.joined()
        body += "EXECUTE \(quoted(renderedStatement())); "
            + "PERFORM pg_standin.set_view_attributes(\(quoted(backendRelationName(name)))::pg_catalog.regclass, \(quoted("{\"late_binding\":true}"))); "
            + "EXCEPTION WHEN undefined_table OR undefined_column OR undefined_function THEN RAISE EXCEPTION USING ERRCODE = '\(Rules.gapCode)', "
            + "MESSAGE = \(quoted(Rules.gapSentence("a late-binding view that reads objects that don't exist yet")));"
        plan.action = .replace(Self.doBlock(body))
        plan.commandTag = "CREATE VIEW"
        plan.apply(Rules.lateBindingView)
    }

    /// CREATE OR REPLACE VIEW without the clause: as written, after a statement that makes the view a standard one again
    /// if it was late-binding.
    private mutating func planReplacedView(_ name: RedshiftStandInQualifiedName, context: inout RedshiftStandInRewriteContext) {
        rewriteExpressions(context: context)
        if case .refuseText = plan.action { return }
        context.hasWorkInTransaction = true
        guard case .forward = plan.action, !context.inFailedBlock else { return }
        let quoted = RedshiftStandInSQLText.dollarQuoted
        plan.hiddenBefore.append("SELECT pg_standin.set_view_attributes(a.reloid::pg_catalog.regclass, \(quoted("{\"late_binding\":false}"))) "
            + "FROM pg_standin.view_attributes a WHERE a.reloid = pg_catalog.to_regclass(\(quoted(backendRelationName(name)))) AND a.late_binding")
        plan.apply(Rules.lateBindingView)
    }
}
