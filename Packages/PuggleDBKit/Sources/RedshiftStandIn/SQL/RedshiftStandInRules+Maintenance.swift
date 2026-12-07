import Foundation

// MARK: The rules

extension RedshiftStandInRules {
    static let vacuum = RedshiftStandInRule(
        "command.vacuum",
        sources: ["dg/r_VACUUM_command.html"],
        summary: "VACUUM in Redshift's forms (FULL, SORT ONLY, DELETE ONLY, REINDEX or RECLUSTER, a table, TO n PERCENT, BOOST and FORCE), tagged VACUUM. FULL, DELETE ONLY and REINDEX run as PostgreSQL's VACUUM (INDEX_CLEANUP ON) of the same table, which reclaims every deleted row whatever the threshold above 0, keeps none for materialized views that aren't up to date (so the page's INFO and HINT about them never come), and doesn't hold off other sessions' updates and deletes for BOOST. Two VACUUMs of one table run one after the other, and one of the whole database does its tables one at a time, as the page says. REINDEX and RECLUSTER need a table.")

    static let vacuumOption = RedshiftStandInRule(
        "command.vacuum-option",
        sources: ["dg/r_VACUUM_command.html"],
        summary: "VACUUM's options where the page rules them out (TO, BOOST or FORCE without a table; TO with REINDEX or RECLUSTER; BOOST with REINDEX; FORCE with SORT ONLY or RECLUSTER) and a threshold that isn't an integer from 0 to 100 refuse the whole text. The page says such a VACUUM fails without giving the words; these are a syntax error's, for a live round to confirm.",
        code: "42601", message: "syntax error at or near \"{token}\"")

    static let vacuumSkip = RedshiftStandInRule(
        "command.vacuum-skip",
        sources: ["dg/r_VACUUM_command.html", "dg/r_STL_VACUUM.html"],
        summary: "SORT ONLY, and FULL or DELETE ONLY TO 0 PERCENT, leave the table as it is, tagged VACUUM: the stand-in keeps every table sorted, and the page says a threshold of 0 never sorts and never reclaims space. The statement only looks the table up, so a table that doesn't exist fails as it would for any VACUUM.")

    static let vacuumRecluster = RedshiftStandInRule(
        "command.vacuum-recluster",
        sources: ["dg/r_VACUUM_command.html"],
        summary: "RECLUSTER sorts a table's unsorted rows without reclaiming every deleted one; as the stand-in keeps every table sorted, it leaves the table as it is, tagged VACUUM. For a user who may vacuum it, a table with an interleaved sort key or ALL distribution (an automatic one included) and a materialized view are refused, as the page says RECLUSTER doesn't support them, in the stand-in's words for a live round to confirm.",
        code: "0A000", message: "VACUUM RECLUSTER isn't supported on {object}")

    static let vacuumRecord = RedshiftStandInRule(
        "command.vacuum-record",
        sources: ["dg/r_STL_VACUUM.html", "dg/SYS_VACUUM_HISTORY.html", "dg/r_SVV_VACUUM_SUMMARY.html", "dg/r_SVV_VACUUM_PROGRESS.html"],
        summary: "Once a VACUUM completes, before its client hears so, the front records it as the server's superuser through pg_standin.record_vacuum, for STL_VACUUM, SYS_VACUUM_HISTORY, SVV_VACUUM_SUMMARY and SVV_VACUUM_PROGRESS: the user, the session's process, the table as the VACUUM named it (none for the whole database), the kind, the threshold and BOOST, which the page says DELETE ONLY ignores. A table the user may not vacuum isn't recorded, as the page says such a VACUUM has no effect.")

    static let vacuumWarnings = RedshiftStandInRule(
        "command.vacuum-warnings",
        sources: ["dg/r_VACUUM_command.html"],
        summary: "A VACUUM the server runs says nothing of the tables its user may not vacuum, as the page says such a VACUUM completes successfully without effect: the server's warnings that it skipped them are dropped.")

    static let analyze = RedshiftStandInRule(
        "command.analyze",
        sources: ["dg/r_ANALYZE.html", "dg/r_analyze_threshold_percent.html", "dg/r_STL_ANALYZE.html", "dg/SYS_ANALYZE_HISTORY.html"],
        summary: "ANALYZE [VERBOSE] [table [(columns)]] [PREDICATE COLUMNS | ALL COLUMNS] runs as the stand-in's pg_standin.analyze, inside a transaction block too: it skips a table analyzed before when fewer than analyze_threshold_percent of its rows changed since, analyzes the others (taking the distribution and sort keys for predicate columns, as it doesn't track the columns queries use), records each table for STL_ANALYZE and SYS_ANALYZE_HISTORY, and gives the command tag: ANALYZE SKIP when it skipped every table it considered, else ANALYZE. A change made in another session within about the last second isn't counted until that session's counts reach the server, so an ANALYZE right after it can skip the table.")

    static let analyzeCompression = RedshiftStandInRule(
        "command.analyze-compression",
        sources: ["dg/r_ANALYZE_COMPRESSION.html", "dg/r_SYS_ANALYZE_COMPRESSION_HISTORY.html"],
        summary: "ANALYZE COMPRESSION [table [(columns)]] [COMPROWS n] runs as the stand-in's pg_standin.analyze_compression: a row of Table, Column, Encoding and Est_reduction_pct for each column of each table, with each table locked until the transaction ends. It's tagged ANALYZE COMPRESSION and may run inside a transaction block, both inferred, as the page says neither.")

    static let compressionRowsTable = RedshiftStandInRule(
        "command.compression-rows",
        sources: ["dg/r_ANALYZE_COMPRESSION.html"],
        summary: "ANALYZE COMPRESSION with COMPROWS and no table fails when it runs, as the page says, in the stand-in's words for a live round to confirm.",
        code: "42601", message: "COMPROWS requires a table name")

    static let compressionRowsRange = RedshiftStandInRule(
        "command.compression-rows-range",
        sources: ["dg/r_ANALYZE_COMPRESSION.html"],
        summary: "ANALYZE COMPRESSION with COMPROWS outside the page's 1,000 to 1,000,000,000 fails when it runs, in the stand-in's words for a live round to confirm.",
        code: "22023", message: "COMPROWS must be between 1000 and 1000000000")

    /// The rules of the maintenance area: VACUUM, ANALYZE and ANALYZE COMPRESSION.
    static let maintenanceRules: [RedshiftStandInRule] = [
        vacuum, vacuumOption, vacuumSkip, vacuumRecluster, vacuumRecord, vacuumWarnings, analyze, analyzeCompression, compressionRowsTable,
        compressionRowsRange,
    ]

    /// COMPROWS' range (dg/r_ANALYZE_COMPRESSION.html).
    static let compressionRows = 1_000...1_000_000_000
}

// MARK: Planning

extension RedshiftStandInStatementPlanner {
    /// Plans Redshift's maintenance statements, VACUUM, ANALYZE and ANALYZE COMPRESSION, and returns true; returns false,
    /// leaving the plan alone, for any other statement.
    mutating func planMaintenance(context: inout RedshiftStandInRewriteContext) -> Bool {
        if statement.isWord(0, "VACUUM") {
            planVacuum(context: context)
        } else if statement.isWord(0, "ANALYZE"), statement.isWord(1, "COMPRESSION") {
            planAnalyzeCompression()
        } else if statement.isWord(0, "ANALYZE") {
            planAnalyze()
        } else {
            return false
        }
        context.hasWorkInTransaction = true
        return true
    }

    // MARK: VACUUM

    mutating func planVacuum(context: RedshiftStandInRewriteContext) {
        if context.isInBlock {
            refuse(Rules.runAlone, ["command": "VACUUM"], at: 0)
            return
        }
        var index = 1
        var kind = "FULL"
        if statement.isWord(index, oneOf: ["FULL", "REINDEX", "RECLUSTER"]) {
            kind = statement.keyword(index)
            index += 1
        } else if statement.isWord(index, "SORT") || statement.isWord(index, "DELETE") {
            guard statement.isWord(index + 1, "ONLY") else {
                refuseSyntax(at: index + 1)
                return
            }
            kind = statement.keyword(index)
            index += 2
        }
        var table: ClosedRange<Int>?
        if index < statement.count, !statement.isWord(index, oneOf: ["TO", "BOOST", "FORCE"]) {
            guard let name = statement.qualifiedName(at: index) else {
                refuseSyntax(at: index)
                return
            }
            table = index...(name.end - 1)
            index = name.end
        }
        // The options, in the page's order. Each needs a table; REINDEX and RECLUSTER take no threshold, REINDEX no
        // BOOST, and SORT ONLY and RECLUSTER no FORCE.
        var threshold: Int?
        if statement.isWord(index, "TO") {
            guard table != nil, kind != "REINDEX", kind != "RECLUSTER" else {
                refuseVacuumOption(at: index)
                return
            }
            guard statement.token(index + 1)?.kind == .number, let value = Int(statement.text(index + 1)), (0...100).contains(value) else {
                refuseVacuumOption(at: index + 1)
                return
            }
            guard statement.isWord(index + 2, "PERCENT") else {
                refuseSyntax(at: index + 2)
                return
            }
            threshold = value
            index += 3
        }
        var boost = false
        if statement.isWord(index, "BOOST") {
            guard table != nil, kind != "REINDEX" else {
                refuseVacuumOption(at: index)
                return
            }
            boost = true
            index += 1
        }
        if statement.isWord(index, "FORCE") {
            guard table != nil, kind != "SORT", kind != "RECLUSTER" else {
                refuseVacuumOption(at: index)
                return
            }
            index += 1
        }
        if index < statement.count {
            refuseSyntax(at: index)
            return
        }
        if table == nil, kind == "REINDEX" || kind == "RECLUSTER" {
            refuseSyntax(at: index)
            return
        }
        plan.apply(Rules.vacuum)
        plan.commandTag = "VACUUM"
        var name: String?
        if let table { name = maintainedTable(table) }
        if kind == "RECLUSTER", let name {
            plan.apply(Rules.vacuumRecluster)
            plan.action = .replace(Self.vacuumBlock(reclusterCheck(name)))
        } else if kind == "SORT" || threshold == 0 {
            // Nothing to sort or reclaim: the table is only looked up, in the session, so its name resolves as the
            // VACUUM's would.
            plan.apply(Rules.vacuumSkip)
            plan.action = .replace(Self.vacuumBlock(name.map { "BEGIN PERFORM \(RedshiftStandInSQLText.dollarQuoted($0))::regclass; END" } ?? "BEGIN NULL; END"))
        } else {
            // INDEX_CLEANUP ON, so deleted rows' line pointers go even when PostgreSQL would skip a table's indexes
            // because few rows were deleted: SVV_TABLE_INFO and STV_TBL_PERM count rows from those pointers, as Redshift
            // counts deleted rows until VACUUM.
            plan.action = .replace("VACUUM (INDEX_CLEANUP ON)" + (name.map { " " + $0 } ?? ""))
            plan.dropsWarnings = true
            plan.apply(Rules.vacuumWarnings)
        }
        // What the VACUUM did goes on record, for the views that show it, by the superuser: the session's user may not
        // write the record itself.
        var target: (schema: String?, table: String)?
        if let table { target = vacuumedTable(table) }
        let recordedKind = ["FULL": "Full", "SORT": "Sort", "DELETE": "Delete", "REINDEX": "Reindex", "RECLUSTER": "Recluster"][kind] ?? "Full"
        let arguments = [
            RedshiftStandInSQLText.value(session.user), RedshiftStandInSQLText.value(target?.schema), RedshiftStandInSQLText.value(target?.table),
            "'\(recordedKind)'", threshold.map(String.init) ?? "NULL", String(boost && kind != "DELETE"), String(session.processID),
        ]
        plan.effects.append(.superuserSQL("SELECT pg_standin.record_vacuum(" + arguments.joined(separator: ", ") + ")"))
        plan.apply(Rules.vacuumRecord)
    }

    /// The schema and table the VACUUM names at `range`, as pg_standin.record_vacuum looks them up: each folded as the
    /// backend's names are, no schema when the VACUUM names none, and a #name's temporary table without its #.
    func vacuumedTable(_ range: ClosedRange<Int>) -> (schema: String?, table: String)? {
        guard let name = statement.qualifiedName(at: range.lowerBound), let last = name.parts.last,
              var table = statement.name(last, caseSensitive: caseSensitive) else { return nil }
        let schema = name.parts.count > 1 ? statement.name(name.parts[name.parts.count - 2], caseSensitive: caseSensitive) : nil
        if name.parts.count == 1, table.hasPrefix("#") { table.removeFirst() }
        return (schema, table)
    }

    /// Refuses the whole text for a VACUUM option the page rules out where it stands, at token `index`.
    mutating func refuseVacuumOption(at index: Int) {
        guard index < statement.count else {
            refuseSyntax(at: index)
            return
        }
        plan.action = .refuseText(Rules.vacuumOption.refusal(["token": statement.text(index)], position: position(index), logText: logText))
    }

    /// The body of a DO block that looks up the table RECLUSTER names (`name`, as the backend takes it) and refuses one
    /// the page says RECLUSTER doesn't support, when the session's user may vacuum it: a user who may not gets the
    /// VACUUM's success without effect.
    func reclusterCheck(_ name: String) -> String {
        func refusal(_ object: String) -> String {
            "RAISE EXCEPTION USING ERRCODE = '\(Rules.vacuumRecluster.code ?? Rules.gapCode)', MESSAGE = "
                + RedshiftStandInSQLText.dollarQuoted(Rules.vacuumRecluster.message(["object": object])) + ";"
        }
        return """
            DECLARE
                subject oid := \(RedshiftStandInSQLText.dollarQuoted(name))::regclass;
                attributes pg_standin.table_attributes := pg_standin.attributes_of(subject);
            BEGIN
                IF pg_standin.may_maintain(session_user, subject, 'VACUUM') THEN
                    IF (SELECT c.relkind FROM pg_catalog.pg_class c WHERE c.oid = subject) = 'm' THEN
                        \(refusal("materialized views"))
                    ELSIF attributes.sortkey_style = 'INTERLEAVED' THEN
                        \(refusal("tables with interleaved sort keys"))
                    ELSIF attributes.diststyle = 'ALL' OR (attributes.diststyle = 'AUTO' AND attributes.effective_diststyle = 'ALL') THEN
                        \(refusal("tables with ALL distribution style"))
                    END IF;
                END IF;
            END
            """
    }

    /// `body` as a DO block, in dollar quotes whose tag doesn't occur in it.
    static func vacuumBlock(_ body: String) -> String {
        var tag = "$m$"
        var counter = 0
        while body.contains(tag) || body.hasSuffix(String(tag.dropLast())) {
            counter += 1
            tag = "$m\(counter)$"
        }
        return "DO " + tag + body + tag
    }

    // MARK: ANALYZE

    /// ANALYZE [VERBOSE] [table [(column, …)]] [PREDICATE COLUMNS | ALL COLUMNS] (dg/r_ANALYZE.html), as a call of
    /// pg_standin.analyze whose one value is the command tag: ANALYZE, or ANALYZE SKIP.
    mutating func planAnalyze() {
        var index = 1
        let verbose = statement.isWord(index, "VERBOSE")
        if verbose { index += 1 }
        var table: ClosedRange<Int>?
        if index < statement.count, !isColumnsClause(at: index) {
            guard let name = statement.qualifiedName(at: index) else {
                refuseSyntax(at: index)
                return
            }
            table = index...(name.end - 1)
            index = name.end
        }
        var columns: [String]?
        if table != nil, statement.isPunctuation(index, "(") {
            guard let list = maintainedColumns(at: index) else { return }
            columns = list.names
            index = list.end
        }
        var predicateColumns = false
        if isColumnsClause(at: index) {
            predicateColumns = statement.isWord(index, "PREDICATE")
            index += 2
        }
        if index < statement.count {
            refuseSyntax(at: index)
            return
        }
        plan.apply(Rules.analyze)
        var tableSQL = "NULL::regclass"
        if let table { tableSQL = RedshiftStandInSQLText.dollarQuoted(maintainedTable(table)) + "::regclass" }
        plan.action = .replace("SELECT pg_standin.analyze(\(tableSQL), \(Self.textArraySQL(columns)), \(predicateColumns), \(verbose))")
        plan.commandTagFromResult = true
    }

    /// Whether `PREDICATE COLUMNS` or `ALL COLUMNS` starts at token `index`.
    func isColumnsClause(at index: Int) -> Bool {
        statement.isWord(index, oneOf: ["PREDICATE", "ALL"]) && statement.isWord(index + 1, "COLUMNS")
    }

    // MARK: ANALYZE COMPRESSION

    /// ANALYZE COMPRESSION [table [(column, …)]] [COMPROWS n] (dg/r_ANALYZE_COMPRESSION.html), as a query of
    /// pg_standin.analyze_compression.
    mutating func planAnalyzeCompression() {
        var index = 2
        var table: ClosedRange<Int>?
        if index < statement.count, !statement.isWord(index, "COMPROWS") {
            guard let name = statement.qualifiedName(at: index) else {
                refuseSyntax(at: index)
                return
            }
            table = index...(name.end - 1)
            index = name.end
        }
        var columns: [String]?
        if table != nil, statement.isPunctuation(index, "(") {
            guard let list = maintainedColumns(at: index) else { return }
            columns = list.names
            index = list.end
        }
        // COMPROWS takes a whole number; one too long for an integer is out of the range all the same.
        var hasRows = false
        var rows: Int?
        if statement.isWord(index, "COMPROWS") {
            let text = statement.text(index + 1)
            guard statement.token(index + 1)?.kind == .number, !text.isEmpty, text.allSatisfy({ ("0"..."9").contains($0) }) else {
                refuseSyntax(at: index + 1)
                return
            }
            hasRows = true
            rows = Int(text)
            index += 2
        }
        if index < statement.count {
            refuseSyntax(at: index)
            return
        }
        if hasRows, table == nil {
            refuse(Rules.compressionRowsTable)
            return
        }
        if hasRows, !Rules.compressionRows.contains(rows ?? Int.max) {
            refuse(Rules.compressionRowsRange)
            return
        }
        plan.apply(Rules.analyzeCompression)
        var tableSQL = "NULL::regclass"
        if let table { tableSQL = RedshiftStandInSQLText.dollarQuoted(maintainedTable(table)) + "::regclass" }
        let rowsSQL = rows.map(String.init) ?? "NULL"
        plan.action = .replace("SELECT * FROM pg_standin.analyze_compression(\(tableSQL), \(Self.textArraySQL(columns)), \(rowsSQL))")
        plan.commandTag = "ANALYZE COMPRESSION"
    }

    // MARK: Shared

    /// The table name at `range` as the backend takes it: quoted names folded unless enable_case_sensitive_identifier
    /// is on, and a #name the session's temporary table.
    mutating func maintainedTable(_ range: ClosedRange<Int>) -> String {
        var pass = RedshiftStandInExpressionPass(statement: statement, session: session, caseSensitive: caseSensitive, logText: logText)
        pass.rewrite(from: range.lowerBound, to: range.upperBound + 1)
        for rule in pass.rules where !plan.rules.contains(rule) { plan.rules.append(rule) }
        return pass.render(range.lowerBound, through: range.upperBound)
    }

    /// The names of the column list whose `(` is at token `open`, folded as the backend's names are, and the index just
    /// past its `)`; nil, the whole text refused as a syntax error, for a list that's empty, unclosed or holds anything
    /// but names.
    mutating func maintainedColumns(at open: Int) -> (names: [String], end: Int)? {
        guard let close = statement.closing(open) else {
            refuseSyntax(at: statement.count)
            return nil
        }
        var names: [String] = []
        for piece in statement.commaSeparated(from: open + 1, before: close) {
            guard piece.count == 1, statement.isName(piece.lowerBound), let name = statement.name(piece.lowerBound, caseSensitive: caseSensitive) else {
                refuseSyntax(at: piece.isEmpty || !statement.isName(piece.lowerBound) ? piece.lowerBound : piece.lowerBound + 1)
                return nil
            }
            names.append(name)
        }
        guard !names.isEmpty else {
            refuseSyntax(at: close)
            return nil
        }
        return (names, close + 1)
    }

    /// Names as a text[] for the backend, or a NULL one.
    static func textArraySQL(_ names: [String]?) -> String {
        guard let names else { return "NULL::text[]" }
        return "ARRAY[" + names.map(RedshiftStandInSQLText.dollarQuoted).joined(separator: ", ") + "]::text[]"
    }
}
