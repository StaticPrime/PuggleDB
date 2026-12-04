import Foundation

/// What a read-only SQL Server connection refuses before anything is sent: statements that change data, structure,
/// permissions or the server, and EXEC of any procedure except SQL Server’s own procedures that only read.
///
/// It lets through what only reads: SELECT (with common table expressions, subqueries, FOR XML and FOR JSON), DECLARE
/// and SET (variables and session options), IF, WHILE, blocks and TRY … CATCH around statements that read, transactions,
/// cursors, USE, PRINT, RAISERROR, THROW, WAITFOR, EXECUTE AS and REVERT, DBCC commands that only look (SHOW_STATISTICS,
/// CHECKDB without a repair option, CHECKIDENT with NORESEED…) and RESTORE HEADERONLY, FILELISTONLY, LABELONLY and
/// VERIFYONLY. Temporary tables (`#name`, `##name`) and table variables belong to the session, so they may be made,
/// filled, changed and dropped.
///
/// It refuses everything else: INSERT, UPDATE, DELETE, MERGE and TRUNCATE of other tables (an OUTPUT … INTO one
/// included), SELECT … INTO a table, CREATE, ALTER and DROP, GRANT, DENY and REVOKE, BACKUP and RESTORE, KILL and the
/// like, NEXT VALUE FOR (which moves a sequence on), and EXEC of a procedure that isn’t in `readOnlyProcedures`. SQL in a
/// string that EXEC or sp_executesql runs is checked the same way; SQL built from variables is refused, since what it
/// does can’t be known, and so is any statement PuggleDB doesn’t recognize.
public enum SQLServerStatementSafety {
    /// Why a read-only connection refuses a batch, and the statement it refuses.
    public struct Refusal: Hashable, Sendable {
        /// The sentence to show: “This connection is read-only, so it can’t run UPDATE.”
        public var message: String
        /// UTF-16 range of the refused statement in the batch.
        public var range: NSRange

        /// Makes a refusal.
        public init(message: String, range: NSRange) {
            self.message = message
            self.range = range
        }
    }

    /// The sentence that refuses a batch on a read-only connection ("This connection is read-only, so it can’t run
    /// UPDATE."), or nil when every statement in it only reads.
    public static func refusal(forBatch sql: String) -> String? {
        check(batch: sql)?.message
    }

    /// The first statement of a batch a read-only connection refuses, with the sentence that says why; nil when every
    /// statement only reads. `GO` and script command lines aren’t looked for: the batch is what goes to the server.
    public static func check(batch sql: String) -> Refusal? {
        TSQLSafetyChecker(sql, clientCommands: false, depth: 0).check()
    }

    /// The first statement of a script (with `GO` lines and script commands) a read-only connection refuses; nil when
    /// every statement only reads.
    public static func check(script: String) -> Refusal? {
        TSQLSafetyChecker(script, clientCommands: true, depth: 0).check()
    }

    /// The sentence that refuses calling a procedure by name (a remote procedure call) on a read-only connection, or nil
    /// when it may run: one of `readOnlyProcedures`, with arguments that keep it reading, or `sp_executesql` running a
    /// statement that only reads.
    public static func refusal(forProcedure name: String, parameters: [SQLServerParameter]) -> String? {
        let arguments = parameters.map { TSQLSafetyChecker.Argument(name: $0.name.isEmpty ? nil : $0.name, value: $0.value, isLiteral: true) }
        // The name’s parts as the server reads them: a dot inside brackets or quotes is part of a name.
        let source = TSQLSource(name, clientCommands: false)
        var parts = [""]
        for token in source.tokens where token.kind != .comment {
            if source.isMark(token, ".") {
                parts.append("")
            } else {
                parts[parts.count - 1] += source.name(token) ?? source.text(of: token)
            }
        }
        return TSQLSafetyChecker.procedureRefusal(parts: parts, arguments: arguments, depth: 0)
    }

    /// SQL Server’s own procedures that only read, which a read-only connection may EXEC (in lower case; they may be
    /// written qualified, `sys.sp_help`, `master..xp_readerrorlog`, `msdb.dbo.sp_help_job`, in any case). Every other
    /// procedure is refused, since what it does can’t be known. `sp_spaceused` is allowed except with
    /// `@updateusage = 'true'`, which updates the server’s counts; `sp_configure` only to show settings, with one name at
    /// most; `sp_statistics` except with `@accuracy = 'E'`. `sp_executesql` isn’t here: the statement it runs is checked
    /// instead. PuggleDB’s own reads use these too: the error logs, the registry’s settings, the server’s folders and
    /// files, linked servers, and SQL Server Agent’s jobs, schedules, alerts, operators and proxies.
    public static let readOnlyProcedures: Set<String> = [
        "sp_catalogs", "sp_column_privileges", "sp_column_privileges_ex", "sp_columns", "sp_columns_ex", "sp_configure", "sp_databases",
        "sp_datatype_info", "sp_depends", "sp_describe_first_result_set", "sp_describe_undeclared_parameters", "sp_enumerrorlogs", "sp_fkeys",
        "sp_foreignkeys", "sp_help", "sp_help_alert", "sp_help_category", "sp_help_job", "sp_help_jobactivity", "sp_help_jobcount",
        "sp_help_jobhistory", "sp_help_jobs_in_schedule", "sp_help_jobschedule", "sp_help_jobserver", "sp_help_jobstep", "sp_help_jobsteplog", "sp_help_notification",
        "sp_help_operator", "sp_help_proxy", "sp_help_schedule", "sp_helpconstraint", "sp_helpdb", "sp_helpdbfixedrole", "sp_helpextendedproc",
        "sp_helpfile", "sp_helpfilegroup", "sp_helpindex", "sp_helplanguage", "sp_helplinkedsrvlogin", "sp_helplogins", "sp_helpntgroup",
        "sp_helprole", "sp_helprolemember", "sp_helprotect", "sp_helpserver", "sp_helpsort", "sp_helpsrvrole", "sp_helpsrvrolemember",
        "sp_helpstats", "sp_helptext", "sp_helptrigger", "sp_helpuser", "sp_indexes", "sp_linkedservers", "sp_lock", "sp_pkeys",
        "sp_primarykeys", "sp_readerrorlog", "sp_server_info", "sp_spaceused", "sp_special_columns", "sp_sproc_columns", "sp_statistics",
        "sp_stored_procedures", "sp_table_privileges", "sp_table_privileges_ex", "sp_tables", "sp_tables_ex", "sp_testlinkedserver", "sp_who",
        "sp_who2", "xp_dirtree", "xp_enumerrorlogs", "xp_fileexist", "xp_fixeddrives", "xp_instance_regread", "xp_msver", "xp_readerrorlog",
    ]
}

// MARK: Checking

/// Checks a batch’s or a script’s statements for a read-only connection: the work behind `SQLServerStatementSafety`.
struct TSQLSafetyChecker {
    /// An argument of a procedure call: its name when it’s given one, and its value when it’s a literal.
    struct Argument {
        var name: String?
        var value: String?
        /// The value is a literal (or a parameter’s value), not a variable or an expression.
        var isLiteral: Bool
    }

    private let list: TSQLTokenList
    private let parser: TSQLStatementParser
    /// How many EXEC strings deep this check is.
    private let depth: Int

    /// The most EXEC strings inside EXEC strings PuggleDB follows.
    private static let maximumDepth = 4

    init(_ sql: String, clientCommands: Bool, depth: Int) {
        list = TSQLTokenList(TSQLSource(sql, clientCommands: clientCommands))
        parser = TSQLStatementParser(list: list)
        self.depth = depth
    }

    /// The first refused statement, or nil.
    func check() -> SQLServerStatementSafety.Refusal? {
        for batch in list.batches {
            for (index, statement) in parser.statements(in: batch).enumerated() {
                if let message = refusal(statement, firstInBatch: index == 0) {
                    return SQLServerStatementSafety.Refusal(message: message, range: list.range(statement.positions))
                }
            }
        }
        return nil
    }

    // MARK: Statements

    private func refusal(_ statement: TSQLStatement, firstInBatch: Bool) -> String? {
        switch statement.kind {
        case .label:
            return nil
        case .module:
            return Self.sentence(displayName(statement))
        case .block, .tryCatch, .conditional, .loop:
            if let condition = statement.condition, let message = nextValueRefusal(condition) { return message }
            for child in statement.children + statement.otherChildren {
                if let message = refusal(child, firstInBatch: false) { return message }
            }
            return nil
        case .simple:
            if let message = nextValueRefusal(statement.positions) { return message }
            return simpleRefusal(statement, firstInBatch: firstInBatch)
        }
    }

    private func simpleRefusal(_ statement: TSQLStatement, firstInBatch: Bool) -> String? {
        let start = statement.positions.lowerBound
        let end = statement.positions.upperBound
        let keyword = statement.mainKeyword ?? statement.keyword
        let main = statement.mainPosition ?? start
        switch keyword {
        case "select", "with":
            return selectIntoRefusal(from: main, to: end)
        case "insert":
            var position = skipTop(main + 1, end: end)
            if list.isWord(position, "into") { position += 1 }
            guard let target = name(at: position, end: end) else { return Self.sentence("INSERT") }
            guard isSessionTable(target.parts) else { return Self.sentence("INSERT") }
            if let message = outputIntoRefusal(from: target.end, to: end) { return message }
            if let exec = firstWord(in: ["exec", "execute"], from: target.end, to: end) { return execRefusal(at: exec, end: end) }
            return nil
        case "update":
            if list.isWord(main + 1, "statistics") { return Self.sentence("UPDATE STATISTICS") }
            let position = skipTop(main + 1, end: end)
            guard let target = name(at: position, end: end), changesSessionTable(target, statementEnd: end) else { return Self.sentence("UPDATE") }
            return outputIntoRefusal(from: target.end, to: end)
        case "delete":
            var position = skipTop(main + 1, end: end)
            if list.isWord(position, "from") { position += 1 }
            guard let target = name(at: position, end: end), changesSessionTable(target, statementEnd: end) else { return Self.sentence("DELETE") }
            return outputIntoRefusal(from: target.end, to: end)
        case "merge":
            var position = skipTop(main + 1, end: end)
            if list.isWord(position, "into") { position += 1 }
            guard let target = name(at: position, end: end), isSessionTable(target.parts) else { return Self.sentence("MERGE") }
            return outputIntoRefusal(from: target.end, to: end)
        case "truncate":
            let position = list.isWord(start + 1, "table") ? start + 2 : start + 1
            guard let target = name(at: position, end: end), isSessionTable(target.parts) else { return Self.sentence("TRUNCATE TABLE") }
            return nil
        case "bulk":
            let position = list.isWord(start + 1, "insert") ? start + 2 : start + 1
            guard let target = name(at: position, end: end), isSessionTable(target.parts) else { return Self.sentence("BULK INSERT") }
            return nil
        case "create":
            return createRefusal(statement, end: end)
        case "alter":
            if list.isWord(start + 1, "table"), let target = name(at: start + 2, end: end), isSessionTable(target.parts) { return nil }
            if list.isWord(start + 1, "index"), let on = (start..<end).first(where: { list.isWord($0, "on") }),
               let target = name(at: on + 1, end: end), isSessionTable(target.parts) {
                return nil
            }
            return Self.sentence(displayName(statement))
        case "drop":
            return dropRefusal(statement, end: end)
        case "exec", "execute":
            if list.isWord(start + 1, "as") { return nil }
            return execRefusal(at: start, end: end)
        case "dbcc":
            return dbccRefusal(start: start, end: end)
        case "restore":
            let what = list.word(start + 1) ?? ""
            return ["headeronly", "filelistonly", "labelonly", "verifyonly", "rewindonly"].contains(what) ? nil : Self.sentence(displayName(statement))
        case "begin":
            let what = list.word(start + 1) ?? ""
            return ["tran", "transaction", "distributed"].contains(what) ? nil : Self.sentence(displayName(statement))
        case "waitfor":
            return (start..<end).contains { list.isWord($0, "receive") } ? Self.sentence("RECEIVE") : nil
        case "get":
            return list.isWord(start + 1, "conversation") ? nil : Self.unknown(list.text(start..<(start + 1)))
        case "declare", "set", "print", "raiserror", "throw", "return", "goto", "break", "continue", "use", "commit", "rollback", "save", "open",
             "close", "fetch", "deallocate", "revert", "setuser", "readtext":
            return nil
        case "end":
            return list.isWord(start + 1, "conversation") ? Self.sentence(displayName(statement)) : nil
        case "else":
            for child in statement.children {
                if let message = refusal(child, firstInBatch: false) { return message }
            }
            return nil
        case "backup", "grant", "deny", "revoke", "kill", "shutdown", "checkpoint", "reconfigure", "writetext", "updatetext", "enable", "disable",
             "receive", "send", "move", "add":
            return Self.sentence(displayName(statement))
        default:
            if list.isMark(start, "(") { return selectIntoRefusal(from: start, to: end) }
            // The first statement of a batch may call a procedure without EXEC.
            if firstInBatch, let target = name(at: start, end: end), !TSQLStatementParser.starters.contains(keyword) {
                let arguments = self.arguments(from: target.end, to: end)
                return Self.procedureRefusal(parts: target.parts, arguments: arguments, depth: depth)
            }
            return Self.unknown(list.text(start..<min(start + 1, end)))
        }
    }

    // MARK: Data changes

    /// SELECT … INTO a table that isn’t the session’s own.
    private func selectIntoRefusal(from start: Int, to end: Int) -> String? {
        var position = start
        while let into = firstWord(in: ["into"], from: position, to: end) {
            guard let target = name(at: into + 1, end: end), isSessionTable(target.parts) else { return Self.sentence("SELECT … INTO") }
            position = into + 1
        }
        return nil
    }

    /// An OUTPUT … INTO a table that isn’t the session’s own.
    private func outputIntoRefusal(from start: Int, to end: Int) -> String? {
        guard let output = firstWord(in: ["output"], from: start, to: end), let into = firstWord(in: ["into"], from: output + 1, to: end) else { return nil }
        guard let target = name(at: into + 1, end: end), isSessionTable(target.parts) else { return Self.sentence("OUTPUT … INTO") }
        return nil
    }

    /// The first of `words` from `start` to `end` that isn’t inside parentheses opened in between.
    private func firstWord(in words: Set<String>, from start: Int, to end: Int) -> Int? {
        var depth = 0
        var position = start
        while position < end {
            if list.isMark(position, "(") {
                depth += 1
            } else if list.isMark(position, ")") {
                depth -= 1
            } else if depth <= 0, let word = list.word(position), words.contains(word) {
                return position
            }
            position += 1
        }
        return nil
    }

    /// Whether an UPDATE’s or DELETE’s target is the session’s own table, looking its alias up in FROM when it’s one.
    private func changesSessionTable(_ target: (parts: [String], end: Int), statementEnd: Int) -> Bool {
        if isSessionTable(target.parts) { return true }
        guard target.parts.count == 1, let alias = target.parts.first?.lowercased() else { return false }
        var position = target.end
        while let from = firstWord(in: ["from"], from: position, to: statementEnd) {
            // Each table of the FROM clause, with its alias: `#recent AS r`, `@rows r`.
            var source = from + 1
            while source < statementEnd, !["where", "option", "output"].contains(list.word(source) ?? "") {
                if list.isMark(source, "(") {
                    source = list.closing(source, limit: statementEnd) + 1
                    continue
                }
                guard let found = name(at: source, end: statementEnd) else {
                    source += 1
                    continue
                }
                var after = found.end
                if list.isWord(after, "as") { after += 1 }
                if let token = list.token(after), [.word, .bracketed, .quoted].contains(token.kind), list.source.name(token)?.lowercased() == alias {
                    return isSessionTable(found.parts)
                }
                source = found.end
            }
            position = from + 1
        }
        return false
    }

    /// CREATE of a temporary table, or of an index or statistics on one; everything else is refused.
    private func createRefusal(_ statement: TSQLStatement, end: Int) -> String? {
        let start = statement.positions.lowerBound
        var position = start + 1
        while ["unique", "clustered", "nonclustered", "columnstore"].contains(list.word(position) ?? "") { position += 1 }
        switch list.word(position) {
        case "table":
            if let target = name(at: position + 1, end: end), isSessionTable(target.parts) { return nil }
        case "index", "statistics":
            if let on = (position..<end).first(where: { list.isWord($0, "on") }), let target = name(at: on + 1, end: end), isSessionTable(target.parts) {
                return nil
            }
        default:
            break
        }
        return Self.sentence(displayName(statement))
    }

    /// DROP of temporary tables (or an index or statistics on one); everything else is refused.
    private func dropRefusal(_ statement: TSQLStatement, end: Int) -> String? {
        let start = statement.positions.lowerBound
        var position = start + 2
        if list.isWord(position, "if"), list.isWord(position + 1, "exists") { position += 2 }
        switch list.word(start + 1) {
        case "table":
            var allTemporary = true
            var any = false
            while position < end, let target = name(at: position, end: end) {
                any = true
                allTemporary = allTemporary && isSessionTable(target.parts)
                position = target.end
                guard list.isMark(position, ",") else { break }
                position += 1
            }
            if any, allTemporary { return nil }
        case "index", "statistics":
            if let on = (position..<end).first(where: { list.isWord($0, "on") }) {
                if let target = name(at: on + 1, end: end), isSessionTable(target.parts) { return nil }
            } else if let target = name(at: position, end: end), target.parts.count >= 2, target.parts[target.parts.count - 2].hasPrefix("#") {
                return nil
            }
        default:
            break
        }
        return Self.sentence(displayName(statement))
    }

    /// NEXT VALUE FOR anywhere in a stretch: it moves a sequence on.
    private func nextValueRefusal(_ positions: Range<Int>) -> String? {
        for position in positions where list.isWord(position, "next") && list.isWord(position + 1, "value") && list.isWord(position + 2, "for") {
            return "This connection is read-only, so it can’t run NEXT VALUE FOR, which moves a sequence on."
        }
        return nil
    }

    // MARK: Procedures

    /// EXEC at `position`: a string of SQL, checked like a batch; a procedure, by name, against the allowlist.
    private func execRefusal(at position: Int, end: Int) -> String? {
        var current = position + 1
        if list.isMark(current, "(") {
            let close = list.closing(current, limit: end)
            guard let sql = literalText(from: current + 1, to: close) else { return Self.dynamicSQL }
            return nestedRefusal(sql)
        }
        if list.token(current)?.kind == .variable, list.isMark(current + 1, "=") { current += 2 }
        if list.token(current)?.kind == .variable { return Self.dynamicSQL }
        guard let target = name(at: current, end: end) else { return Self.unknown("EXEC") }
        var after = target.end
        if list.isMark(after, ";"), list.token(after + 1)?.kind == .number { after += 2 }
        return Self.procedureRefusal(parts: target.parts, arguments: arguments(from: after, to: end), depth: depth)
    }

    /// Whether a procedure may run on a read-only connection, by its name’s parts and its arguments; nil when it may.
    static func procedureRefusal(parts: [String], arguments: [Argument], depth: Int) -> String? {
        guard let last = parts.last?.lowercased(), !last.isEmpty else { return unknown("EXEC") }
        let schema = parts.count >= 2 ? parts[parts.count - 2].lowercased() : ""
        let display = parts.joined(separator: ".")
        guard ["", "sys", "dbo"].contains(schema) else { return procedureSentence(display) }
        if last == "sp_executesql" {
            let statement = arguments.first { $0.name?.lowercased() == "@stmt" } ?? arguments.first { $0.name == nil }
            guard let statement, statement.isLiteral, let sql = statement.value else { return dynamicSQL }
            return nestedRefusal(sql, depth: depth)
        }
        guard SQLServerStatementSafety.readOnlyProcedures.contains(last) else { return procedureSentence(display) }
        func argument(_ name: String, position: Int) -> Argument? {
            if let named = arguments.first(where: { $0.name?.lowercased() == name }) { return named }
            let positional = arguments.prefix { $0.name == nil }
            return positional.count > position ? positional[positional.startIndex + position] : nil
        }
        switch last {
        case "sp_spaceused":
            if let update = argument("@updateusage", position: 1), !update.isLiteral || update.value?.trimmingCharacters(in: .whitespaces).lowercased() == "true" {
                return "This connection is read-only, so it can’t run sp_spaceused with @updateusage = 'true', which corrects the server’s counts."
            }
        case "sp_configure":
            if argument("@configvalue", position: 1) != nil {
                return "This connection is read-only, so it can’t run sp_configure with a value, which changes a server setting."
            }
        case "sp_statistics":
            if let accuracy = argument("@accuracy", position: 5), !accuracy.isLiteral || accuracy.value?.trimmingCharacters(in: .whitespaces).uppercased() == "E" {
                return "This connection is read-only, so it can’t run sp_statistics with @accuracy = 'E', which updates the statistics."
            }
        default:
            break
        }
        return nil
    }

    /// A procedure call’s arguments, from after its name to the statement’s end (or its WITH options).
    private func arguments(from start: Int, to end: Int) -> [Argument] {
        var result: [Argument] = []
        var position = start
        while position < end {
            if list.isMark(position, ";") || list.isWord(position, "with") { break }
            var name: String?
            if list.token(position)?.kind == .variable, list.isMark(position + 1, "=") {
                name = list.text(position..<(position + 1))
                position += 2
            }
            var valueEnd = position
            var depth = 0
            while valueEnd < end {
                if list.isMark(valueEnd, "(") { depth += 1 }
                if list.isMark(valueEnd, ")") { depth -= 1 }
                if depth == 0, list.isMark(valueEnd, ",") || list.isMark(valueEnd, ";") || list.isWord(valueEnd, "with") { break }
                valueEnd += 1
            }
            var valuePositions = position..<valueEnd
            if let last = valuePositions.last, list.isWord(last, "output") || list.isWord(last, "out") { valuePositions = position..<last }
            var value: String?
            var isLiteral = false
            if valuePositions.count == 1, let token = list.token(valuePositions.lowerBound) {
                switch token.kind {
                case .string, .nationalString:
                    value = list.source.stringValue(token)
                    isLiteral = true
                case .number, .binary:
                    value = list.source.text(of: token)
                    isLiteral = true
                case .word:
                    value = list.source.text(of: token)
                    isLiteral = ["null", "default"].contains(list.word(valuePositions.lowerBound) ?? "") || !TSQLVocabulary.reservedKeywords.contains(list.word(valuePositions.lowerBound) ?? "")
                default:
                    break
                }
            } else if valuePositions.count == 2, list.isMark(valuePositions.lowerBound, "-"), let token = list.token(valuePositions.lowerBound + 1), token.kind == .number {
                value = "-" + list.source.text(of: token)
                isLiteral = true
            }
            if !valuePositions.isEmpty || name != nil { result.append(Argument(name: name, value: value, isLiteral: isLiteral)) }
            position = valueEnd
            if list.isMark(position, ",") { position += 1 } else { break }
        }
        return result
    }

    /// The text of string literals joined with `+` (all of `start..<end`), or nil when anything else is in it.
    private func literalText(from start: Int, to end: Int) -> String? {
        guard start < end else { return "" }
        var text = ""
        var expectsString = true
        for position in start..<end {
            guard let token = list.token(position) else { return nil }
            if expectsString {
                guard token.kind == .string || token.kind == .nationalString, let value = list.source.stringValue(token) else { return nil }
                text += value
            } else {
                guard list.isMark(position, "+") else { return nil }
            }
            expectsString.toggle()
        }
        // It must end with a string, not a `+`.
        return expectsString ? nil : text
    }

    private func nestedRefusal(_ sql: String) -> String? {
        Self.nestedRefusal(sql, depth: depth)
    }

    /// SQL that EXEC or sp_executesql runs, checked like a batch.
    static func nestedRefusal(_ sql: String, depth: Int) -> String? {
        guard depth < maximumDepth else {
            return "This connection is read-only, so it can’t run SQL nested this deeply in EXEC strings: PuggleDB can’t check it."
        }
        return TSQLSafetyChecker(sql, clientCommands: false, depth: depth + 1).check()?.message
    }

    // MARK: DBCC

    /// The DBCC commands that only look at the server, with the options that would make them change something.
    private func dbccRefusal(start: Int, end: Int) -> String? {
        let command = list.word(start + 1) ?? ""
        let rest = ((start + 2)..<end).compactMap { position -> String? in
            if let word = list.word(position) { return word }
            if let token = list.token(position), token.kind == .string || token.kind == .nationalString { return list.source.stringValue(token)?.lowercased() }
            return nil
        }
        let name = "DBCC " + command.uppercased()
        switch command {
        case "checkdb", "checktable", "checkalloc", "checkcatalog", "checkfilegroup", "checkconstraints":
            if rest.contains(where: { $0.hasPrefix("repair_") }) { return "This connection is read-only, so it can’t run \(name) with a REPAIR option." }
            return nil
        case "checkident":
            return rest.contains("noreseed") ? nil : "This connection is read-only, so it can’t run DBCC CHECKIDENT without NORESEED, which can reset the identity."
        case "sqlperf":
            return rest.contains("logspace") && !rest.contains("clear") ? nil : Self.sentence(name)
        case "show_statistics", "inputbuffer", "outputbuffer", "opentran", "useroptions", "tracestatus", "proccache", "showcontig", "memorystatus",
             "help", "loginfo", "page", "showfilestats", "dbinfo", "checkprimaryfile":
            return nil
        default:
            return Self.sentence(name)
        }
    }

    // MARK: Names

    /// A table’s or procedure’s name at `position`: `t`, `dbo.t`, `shop.dbo.t`, `shop..t`, `[a b].t`, `#t`, `@t`; with
    /// its parts (unquoted) and where it ends.
    private func name(at position: Int, end: Int) -> (parts: [String], end: Int)? {
        guard position < end, let first = list.token(position) else { return nil }
        if first.kind == .variable { return ([list.source.text(of: first)], position + 1) }
        var parts: [String] = []
        var current = position
        while current < end, let token = list.token(current) {
            let isPart = token.kind == .bracketed || token.kind == .quoted || token.kind == .scriptVariable
                || (token.kind == .word && !TSQLVocabulary.reservedKeywords.contains(list.word(current) ?? ""))
            guard isPart else { break }
            parts.append(list.source.name(token) ?? list.source.text(of: token))
            current += 1
            guard list.isMark(current, ".") else { break }
            current += 1
            // `shop..t` leaves the schema out: an empty part.
            while list.isMark(current, ".") {
                parts.append("")
                current += 1
            }
        }
        return parts.isEmpty ? nil : (parts, current)
    }

    /// Whether a table belongs to the session: a temporary table (`#t`, `##t`) or a table variable (`@t`).
    private func isSessionTable(_ parts: [String]) -> Bool {
        guard let last = parts.last else { return false }
        return last.hasPrefix("#") || (parts.count == 1 && last.hasPrefix("@"))
    }

    /// Past an optional `TOP (n) [PERCENT]`.
    private func skipTop(_ position: Int, end: Int) -> Int {
        guard list.isWord(position, "top") else { return position }
        var current = position + 1
        if list.isMark(current, "(") { current = list.closing(current, limit: end) + 1 } else { current += 1 }
        if list.isWord(current, "percent") { current += 1 }
        return current
    }

    // MARK: Sentences

    /// How a refused statement is named: its first word, and for CREATE, ALTER, DROP and the like the keywords that say
    /// what it acts on (“CREATE UNIQUE INDEX”, “DROP TABLE”, “BACKUP LOG”).
    private func displayName(_ statement: TSQLStatement) -> String {
        let start = statement.positions.lowerBound
        let end = statement.positions.upperBound
        var words = [list.word(start)?.uppercased() ?? list.text(start..<(start + 1))]
        guard ["create", "alter", "drop", "backup", "restore", "truncate", "begin", "end", "enable", "disable", "add", "grant", "deny", "revoke"]
            .contains(statement.keyword) else { return words[0] }
        if ["grant", "deny", "revoke"].contains(statement.keyword) { return words[0] }
        var position = start + 1
        while position < end, words.count < 5, let word = list.word(position), TSQLVocabulary.keywords.contains(word), !list.isMark(position + 1, "."),
              !["if", "with", "as", "on", "for", "to", "from", "set"].contains(word) {
            words.append(word.uppercased())
            position += 1
        }
        return words.joined(separator: " ")
    }

    /// “This connection is read-only, so it can’t run UPDATE.”
    static func sentence(_ what: String) -> String {
        "This connection is read-only, so it can’t run \(what)."
    }

    private static func procedureSentence(_ name: String) -> String {
        "This connection is read-only, so it can’t run the procedure \(name): only SQL Server’s own procedures that read, like sp_help and sp_who, run on it."
    }

    private static func unknown(_ text: String) -> String {
        "This connection is read-only, so it can’t run “\(text)”: PuggleDB can’t tell that it only reads."
    }

    /// EXEC of SQL built while the batch runs.
    private static let dynamicSQL = "This connection is read-only, so it can’t run SQL built while the batch runs (EXEC with a variable): what it does can’t be known."
}
