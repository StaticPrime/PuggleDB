import Foundation

// MARK: The rules

extension RedshiftStandInRules {
    static let alterTable = RedshiftStandInRule(
        "table.alter",
        sources: ["dg/r_ALTER_TABLE.html", "dg/r_ALTER_TABLE_examples_basic.html"],
        summary: "ALTER TABLE takes the page's actions only. RENAME TO, RENAME COLUMN … TO, OWNER TO and DROP CONSTRAINT … [RESTRICT | CASCADE] go to the backend as written, names rewritten as everywhere; a view takes RENAME TO and OWNER TO too. ADD table_constraint, in CREATE TABLE's grammar, adds an informational key: UNIQUE and PRIMARY KEY through table.add-key, FOREIGN KEY through table.foreign-key, NOT VALID. A new name longer than the backend keeps is table.gap's. One statement takes one action: a second after a comma is a syntax error at the comma, except where the page combines them (ALTER [COMPOUND] SORTKEY (…) with ALTER DISTKEY or with ALTER DISTSTYLE ALL, in either order, and several ALTER COLUMN … ENCODE), where it's one at the first word that breaks the combination; inferred. PostgreSQL's other forms (IF EXISTS, ONLY, RENAME without COLUMN, OWNER TO CURRENT_USER, SET SCHEMA, ALTER COLUMN … SET or DROP, CHECK and EXCLUDE constraints, ENABLE, INHERIT, ATTACH and the rest) are syntax errors at their first word the page doesn't have.")

    static let alterTableTempName = RedshiftStandInRule(
        "table.alter-temp-name",
        sources: ["dg/r_ALTER_TABLE.html", "dg/r_CREATE_TABLE_NEW.html"],
        summary: "RENAME TO a name that begins with # renames a temporary table, which keeps the name without the #, as # names make temporary tables; the page says a permanent table can't take such a name, and the backend checks which kind the table is first. The words and SQLSTATE are the stand-in's own.",
        code: "0A000", message: "a permanent table can't be renamed to a name that begins with '#'")

    static let alterTableLastColumn = RedshiftStandInRule(
        "table.alter-last-column",
        sources: ["dg/r_ALTER_TABLE.html"],
        summary: "DROP COLUMN of a table's only column is refused, as the page says a table must have at least one column, where PostgreSQL would leave the table without one. The words and SQLSTATE are the stand-in's own.",
        code: "0A000", message: "cannot drop the last column of table \"{table}\"")

    static let alterTableDropKey = RedshiftStandInRule(
        "table.alter-drop-key",
        sources: ["dg/r_ALTER_TABLE.html"],
        summary: "DROP COLUMN of the table's distribution key (DISTSTYLE KEY's column) or of a column in its COMPOUND or INTERLEAVED sort key is refused, as the page says, where PostgreSQL would drop it from the layout. The sort key's words are Redshift's as reported outside AWS's pages, and the distribution key's follow them; the SQLSTATE is inferred. A column SORTKEY AUTO keeps in the sort key drops with it, also inferred.",
        code: "0A000", message: "cannot drop {key} column \"{column}\"")

    static let alterTableDropDependency = RedshiftStandInRule(
        "table.alter-drop-dependency",
        sources: ["dg/r_ALTER_TABLE.html", "dg/r_ALTER_TABLE_COL_ex-add-drop.html"],
        summary: "DROP COLUMN without CASCADE (RESTRICT is the default) of a column in a PRIMARY KEY, UNIQUE or FOREIGN KEY constraint of its own table is refused, where PostgreSQL drops the constraint with the column: the page lists a primary key, a foreign key and a UNIQUE restriction among the objects RESTRICT keeps a column for, and a key of several columns among RESTRICT's cases, so a key of one column is refused too, inferred. A view or another table's foreign key that uses the column stops it in the backend's own words, and CASCADE drops them all. The words are PostgreSQL's for a dependent object, with its detail and hint.",
        code: "2BP01", message: "cannot drop column {column} of table {table} because other objects depend on it")

    static let alterTableLayout = RedshiftStandInRule(
        "table.alter-layout",
        sources: ["dg/r_ALTER_TABLE.html", "dg/r_ALTER_TABLE_examples_basic.html"],
        summary: "ALTER DISTKEY column, ALTER DISTSTYLE {ALL | EVEN | AUTO | KEY DISTKEY column}, ALTER [COMPOUND] SORTKEY (column, …), ALTER SORTKEY {AUTO | NONE}, ALTER ENCODE AUTO and ALTER COLUMN column ENCODE encoding (several in one statement), and the page's two combinations of a sort key with a distribution, change the table's layout through pg_standin.set_table_layout, tagged ALTER TABLE, in the transaction the statement runs in. A column's encoding turns the table's ENCODE AUTO off; ALTER ENCODE AUTO and ALTER SORTKEY AUTO keep the columns' encodings and the sort key's columns, and a column ALTER SORTKEY puts in the sort key becomes RAW, as the page says. Its other checks are the table's owner, a superuser or a holder of the ALTER TABLE permission (42501 otherwise), a column that isn't there (42703), a relation that isn't a table (42809) and an encoding Redshift doesn't have (table.encoding). Whether a column's type takes the encoding isn't checked.")

    static let alterTableLayoutInterleaved = RedshiftStandInRule(
        "table.alter-layout-interleaved",
        sources: ["dg/r_ALTER_TABLE.html"],
        summary: "ALTER DISTSTYLE ALL or EVEN, ALTER DISTKEY (and DISTSTYLE KEY) and ALTER COLUMN … ENCODE of a table whose sort key is INTERLEAVED, as the statement's own ALTER SORTKEY leaves it, are refused by pg_standin.set_table_layout, as the page says. The words are the stand-in's own, after the page's.",
        code: "0A000", message: "{clause} is not supported for tables with interleaved sort keys")

    static let alterTableLayoutTemporary = RedshiftStandInRule(
        "table.alter-layout-temporary",
        sources: ["dg/r_ALTER_TABLE.html"],
        summary: "ALTER DISTSTYLE ALL or EVEN and ALTER SORTKEY (AUTO and NONE too) of a temporary table are refused by pg_standin.set_table_layout, as the page says. The words are the stand-in's own, after the page's.",
        code: "0A000", message: "{clause} is not supported for temporary tables")

    static let alterTableEncodeSame = RedshiftStandInRule(
        "table.alter-encode-same",
        sources: ["dg/r_ALTER_TABLE.html", "dg/c_Compression_encodings.html"],
        summary: "ALTER COLUMN … ENCODE giving a column the encoding it has (the one it was given, or its type's default) is refused by pg_standin.set_table_layout, as the page says. The words are the stand-in's own.",
        code: "22023", message: "column \"{column}\" is already encoded as {encoding}")

    static let alterTableEncodeTwice = RedshiftStandInRule(
        "table.alter-encode-twice",
        sources: ["dg/r_ALTER_TABLE.html"],
        summary: "Several ALTER COLUMN … ENCODE naming one column more than once are refused when the statement runs, as the page says a column can't be altered twice in a command. The words and SQLSTATE are PostgreSQL's for a column named twice, inferred.",
        code: "42701", message: "column \"{column}\" specified more than once")

    static let alterColumnType = RedshiftStandInRule(
        "table.alter-column-type",
        sources: ["dg/r_ALTER_TABLE.html", "dg/r_ALTER_TABLE_examples_basic.html", "dg/r_SVL_MULTI_STATEMENT_VIOLATIONS.html"],
        summary: "ALTER COLUMN column TYPE changes the size of a VARCHAR or (as the examples page shows) a VARBYTE column: one DO block, tagged ALTER TABLE, runs pg_standin.check_varchar_resize and the stand-in's own checks, then the backend's ALTER COLUMN TYPE. It's refused inside a transaction block or a text of several statements (transaction.run-alone, ALTER TABLE ALTER COLUMN), for a target that isn't VARCHAR or VARBYTE and a column that isn't already of the target's type, in Redshift's words as reported outside AWS's pages (the SQLSTATE inferred), and for a column encoded BYTEDICT, RUNLENGTH, TEXT255 or TEXT32K, with a default or in a key, in the stand-in's. A target length past the limits is table.type-limit's; data longer than the new size is the backend's own 22001.",
        code: "0A000", message: "cannot alter column \"{column}\" of relation \"{table}\"")

    static let alterColumnTypeUsing = RedshiftStandInRule(
        "table.alter-column-type-using",
        sources: ["dg/r_ALTER_TABLE.html"],
        summary: "ALTER COLUMN … TYPE … USING is refused when the statement runs: the page's syntax has no USING. The words are Redshift's as reported outside AWS's pages; the SQLSTATE is inferred.",
        code: "0A000", message: "ALTER TABLE ALTER COLUMN does not support USING expression")

    static let alterColumnTypeSize = RedshiftStandInRule(
        "table.alter-column-type-size",
        sources: ["dg/r_ALTER_TABLE.html"],
        summary: "ALTER COLUMN … TYPE to the VARCHAR or VARBYTE size the column already has is refused when the statement runs, where PostgreSQL would change nothing. Redshift's message for a VARCHAR is reported to hold \"target column size should be different\"; the rest of the sentence, the SQLSTATE and VARBYTE's are inferred.",
        code: "0A000", message: "cannot alter column \"{column}\" of relation \"{table}\", target column size should be different")

    static let alterColumnTypeEncoded = RedshiftStandInRule(
        "table.alter-column-type-encoded",
        sources: ["dg/r_ALTER_TABLE.html"],
        summary: "ALTER COLUMN … TYPE of a column encoded BYTEDICT, RUNLENGTH, TEXT255 or TEXT32K is refused by pg_standin.check_varchar_resize, as the page says. The words are the stand-in's own.",
        code: "0A000", message: "can't alter column \"{column}\", which is encoded {encoding}")

    static let alterColumnTypeDefault = RedshiftStandInRule(
        "table.alter-column-type-default",
        sources: ["dg/r_ALTER_TABLE.html"],
        summary: "ALTER COLUMN … TYPE of a column with a default value is refused by pg_standin.check_varchar_resize, as the page says. The words are the stand-in's own.",
        code: "0A000", message: "can't alter column \"{column}\", which has a default value")

    static let alterColumnTypeKey = RedshiftStandInRule(
        "table.alter-column-type-key",
        sources: ["dg/r_ALTER_TABLE.html"],
        summary: "ALTER COLUMN … TYPE of a column in a UNIQUE, PRIMARY KEY or FOREIGN KEY constraint, on either side of a foreign key, is refused by pg_standin.check_varchar_resize, as the page says. The words are the stand-in's own.",
        code: "0A000", message: "can't alter column \"{column}\", which is in a UNIQUE, PRIMARY KEY or FOREIGN KEY constraint")

    static let addColumn = RedshiftStandInRule(
        "table.add-column",
        sources: ["dg/r_ALTER_TABLE.html", "dg/r_ALTER_TABLE_COL_ex-add-drop.html"],
        summary: "ADD [COLUMN] column type [DEFAULT …] [ENCODE …] [NOT NULL | NULL] [COLLATE …] adds one column as the backend's ADD COLUMN, its type and COLLATE as CREATE TABLE takes them, and its ENCODE set just before for the stand-in's DDL trigger, which leaves the table's ENCODE AUTO as it is, as the page says. A column with IDENTITY or GENERATED BY DEFAULT AS IDENTITY, UNIQUE, PRIMARY KEY, REFERENCES, DISTKEY or SORTKEY is refused when the statement runs, as the page says: the words for IDENTITY are Redshift's as reported outside AWS's pages, the others follow them, and the SQLSTATE is inferred. A named constraint (CONSTRAINT) and CHECK are syntax errors.",
        code: "0A000", message: "ALTER TABLE ADD COLUMN does not support {what}")

    /// The rules of ALTER TABLE's forms.
    static let alterTableRules: [RedshiftStandInRule] = [
        alterTable, alterTableTempName, alterTableLastColumn, alterTableDropKey, alterTableDropDependency, alterTableLayout,
        alterTableLayoutInterleaved, alterTableLayoutTemporary, alterTableEncodeSame, alterTableEncodeTwice, alterColumnType,
        alterColumnTypeUsing, alterColumnTypeSize, alterColumnTypeEncoded, alterColumnTypeDefault, alterColumnTypeKey, addColumn,
    ]

    /// The detail `table.alter-drop-dependency` gives, as the backend words a dependent object: the constraint, the
    /// table and the column, for format's `%1$s`, `%2$s` and `%3$s`.
    static let dropDependencyDetail = "constraint %1$s on table %2$s depends on column %3$s of table %2$s"

    /// The hint the backend gives with a dependent object's error, which `table.alter-drop-dependency` gives too.
    static let dropDependencyHint = "Use DROP ... CASCADE to drop the dependent objects too."
}

// MARK: Planning

/// One action of an ALTER TABLE statement, as dg/r_ALTER_TABLE.html's syntax gives it. Token indices are the
/// statement's.
fileprivate enum RedshiftStandInAlterTableAction {
    /// OWNER TO and DROP CONSTRAINT, which go as written.
    case asWritten
    /// ADD table_constraint.
    case addConstraint(RedshiftStandInTableConstraint)
    /// ADD [COLUMN]: the column, and the first of its attributes the page rules out for a new column, if any.
    case addColumn(RedshiftStandInColumnDefinition, ruledOut: (what: String, index: Int)?)
    /// RENAME TO the name at this token.
    case rename(to: Int)
    /// RENAME COLUMN … TO the name at this token.
    case renameColumn(to: Int)
    /// DROP [COLUMN] of the column at this token, with CASCADE or not.
    case dropColumn(Int, cascades: Bool)
    /// ALTER [COLUMN] … TYPE: the column's token, the type, and USING's token if it's given.
    case columnType(Int, RedshiftStandInColumnType, using: Int?)
    /// ALTER [COLUMN] … ENCODE: the column's and the encoding's tokens.
    case columnEncode(Int, encoding: Int)
    /// ALTER DISTKEY of the column at this token.
    case distKey(Int)
    /// ALTER DISTSTYLE ALL, EVEN or AUTO, or KEY with the DISTKEY column at `key`.
    case distStyle(String, key: Int?)
    /// ALTER [COMPOUND] SORTKEY of the columns at these tokens.
    case sortKey([Int])
    /// ALTER SORTKEY AUTO or NONE.
    case sortKeyStyle(String)
    /// ALTER ENCODE AUTO.
    case encodeAuto

    /// Whether the page lets more actions follow this one in the same statement: ALTER SORTKEY with ALTER DISTKEY or
    /// ALTER DISTSTYLE ALL, and ALTER COLUMN … ENCODE with more of them.
    var takesPartner: Bool {
        switch self {
        case .sortKey, .distKey, .columnEncode: true
        case .distStyle(let style, let key): style == "ALL" && key == nil
        default: false
        }
    }

    /// Whether it's one of several ALTER COLUMN … ENCODE.
    var isColumnEncode: Bool {
        if case .columnEncode = self { return true }
        return false
    }

    /// Whether it changes the table's layout.
    var isLayout: Bool {
        switch self {
        case .distKey, .distStyle, .sortKey, .sortKeyStyle, .encodeAuto, .columnEncode: true
        default: false
        }
    }
}

extension RedshiftStandInStatementPlanner {
    /// What reading one ALTER TABLE action came to.
    fileprivate enum AlterTableParse {
        /// The action and the index just past it.
        case action(RedshiftStandInAlterTableAction, end: Int)
        /// A syntax error, which refuses the whole text: the plan says so.
        case refused
    }

    /// ALTER TABLE's forms (https://docs.aws.amazon.com/redshift/latest/dg/r_ALTER_TABLE.html): true when the statement
    /// is one this plans or refuses. ALTER TABLE APPEND (planStatement's), the external tables' clauses (the sharing
    /// area's), ROW LEVEL SECURITY and MASKING (the access area's) are planned elsewhere.
    mutating func planAlterTable(context: inout RedshiftStandInRewriteContext) -> Bool {
        guard statement.isWord(0, "ALTER"), statement.isWord(1, "TABLE") else { return false }
        // ONLY is one of PostgreSQL 8.0's reserved words, which the page's ALTER TABLE doesn't take; IF EXISTS reads as a
        // table named "if" followed by a word that isn't an action.
        guard !statement.isWord(2, "ONLY"), let name = statement.qualifiedName(at: 2) else {
            refuseSyntax(at: 2)
            return planned(&context)
        }
        guard !isOtherAreasAlterTable(at: name.end) else { return false }
        let table = layoutTarget(name, isTemporary: false).table
        var actions: [RedshiftStandInAlterTableAction] = []
        var index = name.end
        while true {
            switch alterTableAction(at: index, table: table) {
            case .action(let action, let end):
                actions.append(action)
                index = end
            case .refused:
                return planned(&context)
            }
            guard index < statement.count else { break }
            guard statement.isPunctuation(index, ","), let first = actions.first, first.takesPartner,
                  actions.count == 1 || first.isColumnEncode else {
                refuseSyntax(at: index)
                return planned(&context)
            }
            if let breaks = partnerBreak(after: first, at: index + 1) {
                refuseSyntax(at: breaks)
                return planned(&context)
            }
            index += 1
        }
        if actions.allSatisfy(\.isLayout) {
            planAlterTableLayout(actions, name: name)
            return planned(&context)
        }
        switch actions[0] {
        case .addConstraint(let constraint):
            planAddConstraint(constraint, name: name, context: context)
        case .addColumn(let column, let ruledOut):
            planAddColumn(column, ruledOut: ruledOut, name: name, context: context)
        case .rename(let target):
            planRename(name: name, target: target, context: context)
        case .renameColumn(let target):
            planAlterTableAsWritten(newName: target, context: context)
        case .dropColumn(let column, let cascades):
            planDropColumn(name: name, column: column, cascades: cascades)
        case .columnType(let column, let type, let using):
            planAlterColumnType(name: name, table: table, column: column, type: type, using: using, context: context)
        default:
            planAlterTableAsWritten(context: context)
        }
        return planned(&context)
    }

    /// Ends planning a statement this area took: it runs in the transaction as any other.
    private mutating func planned(_ context: inout RedshiftStandInRewriteContext) -> Bool {
        context.hasWorkInTransaction = true
        return true
    }

    /// Whether ALTER TABLE's first action at `index` is another area's: APPEND (planStatement runs it alone, or refuses
    /// it), an external table's clause (the sharing area's) or ROW LEVEL SECURITY and MASKING (the access area's).
    private func isOtherAreasAlterTable(at index: Int) -> Bool {
        if statement.isWord(index, oneOf: ["APPEND", "MASKING", "PARTITION"]) { return true }
        if statement.isWord(index, "ROW") { return statement.isWord(index + 1, "LEVEL") && statement.isWord(index + 2, "SECURITY") }
        if statement.isWord(index, "SET") {
            return statement.isWord(index + 1, "LOCATION") || (statement.isWord(index + 1, "FILE") && statement.isWord(index + 2, "FORMAT"))
                || (statement.isWord(index + 1, "TABLE") && statement.isWord(index + 2, "PROPERTIES"))
        }
        if statement.isWord(index, "ADD") { return statement.isWord(statement.isWord(index + 1, "IF") ? index + 4 : index + 1, "PARTITION") }
        return statement.isWord(index, "DROP") && statement.isWord(index + 1, "PARTITION")
    }

    /// Refuses the whole text at token `index` and says so.
    private mutating func alterTableSyntax(at index: Int) -> AlterTableParse {
        refuseSyntax(at: index)
        return .refused
    }

    /// The action at `start` of `table` (its name as stored), read as the page's syntax gives it.
    private mutating func alterTableAction(at start: Int, table: String) -> AlterTableParse {
        switch statement.keyword(start) {
        case "RENAME":
            if statement.isWord(start + 1, "TO") {
                guard statement.isName(start + 2) else { return alterTableSyntax(at: start + 2) }
                return .action(.rename(to: start + 2), end: start + 3)
            }
            // The page's RENAME COLUMN takes COLUMN, which PostgreSQL lets go; RENAME CONSTRAINT isn't Redshift's.
            guard statement.isWord(start + 1, "COLUMN") else { return alterTableSyntax(at: start + 1) }
            guard statement.isName(start + 2) else { return alterTableSyntax(at: start + 2) }
            guard statement.isWord(start + 3, "TO") else { return alterTableSyntax(at: start + 3) }
            guard statement.isName(start + 4) else { return alterTableSyntax(at: start + 4) }
            return .action(.renameColumn(to: start + 4), end: start + 5)
        case "OWNER":
            guard statement.isWord(start + 1, "TO") else { return alterTableSyntax(at: start + 1) }
            // CURRENT_USER, SESSION_USER and CURRENT_ROLE are reserved words in PostgreSQL 8.0's grammar, not names.
            guard statement.isName(start + 2), !statement.isWord(start + 2, oneOf: ["CURRENT_USER", "SESSION_USER", "CURRENT_ROLE"]) else {
                return alterTableSyntax(at: start + 2)
            }
            return .action(.asWritten, end: start + 3)
        case "DROP":
            if statement.isWord(start + 1, "CONSTRAINT") {
                guard statement.isName(start + 2) else { return alterTableSyntax(at: start + 2) }
                return .action(.asWritten, end: statement.isWord(start + 3, oneOf: ["RESTRICT", "CASCADE"]) ? start + 4 : start + 3)
            }
            let column = statement.isWord(start + 1, "COLUMN") ? start + 2 : start + 1
            guard statement.isName(column) else { return alterTableSyntax(at: column) }
            let cascades = statement.isWord(column + 1, "CASCADE")
            let end = cascades || statement.isWord(column + 1, "RESTRICT") ? column + 2 : column + 1
            return .action(.dropColumn(column, cascades: cascades), end: end)
        case "ALTER":
            return alterTableAlterAction(at: start + 1)
        case "ADD":
            if statement.isWord(start + 1, oneOf: ["CONSTRAINT", "UNIQUE", "PRIMARY", "FOREIGN", "CHECK", "EXCLUDE"]) {
                do throws(RedshiftStandInTableSyntaxError) {
                    return .action(.addConstraint(try tableConstraint((start + 1)..<statement.count)), end: statement.count)
                } catch {
                    return alterTableSyntax(at: error.index)
                }
            }
            return addColumnAction(at: statement.isWord(start + 1, "COLUMN") ? start + 2 : start + 1, table: table)
        case "SET":
            // SET takes only an external table's LOCATION, FILE FORMAT and TABLE PROPERTIES.
            return alterTableSyntax(at: start + 1)
        default:
            return alterTableSyntax(at: start)
        }
    }

    /// ADD [COLUMN]'s column from its name at `start` to the first comma outside brackets: CREATE TABLE's column
    /// grammar, then the attributes the page rules out for a new column. A named constraint isn't the page's.
    private mutating func addColumnAction(at start: Int, table: String) -> AlterTableParse {
        let end = statement.commaSeparated(from: start, before: statement.count).first?.upperBound ?? statement.count
        do throws(RedshiftStandInTableSyntaxError) {
            let column = try columnDefinition(start..<end, table: table, forAddColumn: false)
            var ruledOut: [(what: String, index: Int)] = []
            if let index = column.identityIndex { ruledOut.append(("columns with type IDENTITY", index)) }
            if let index = column.distkeyIndex { ruledOut.append(("DISTKEY", index)) }
            if let index = column.sortkeyIndex { ruledOut.append(("SORTKEY", index)) }
            var index = column.type.tokens.upperBound
            while index < end {
                if statement.isPunctuation(index, "(") || statement.isPunctuation(index, "["), let close = statement.closing(index) {
                    index = close + 1
                    continue
                }
                switch statement.keyword(index) {
                case "CONSTRAINT": throw TableSyntaxError(index: index)
                case "UNIQUE": ruledOut.append(("UNIQUE", index))
                case "PRIMARY": ruledOut.append(("PRIMARY KEY", index))
                case "REFERENCES": ruledOut.append(("REFERENCES", index))
                default: break
                }
                index += 1
            }
            return .action(.addColumn(column, ruledOut: ruledOut.min { $0.index < $1.index }), end: end)
        } catch {
            return alterTableSyntax(at: error.index)
        }
    }

    /// The action after ALTER, whose next word is at `index`.
    private mutating func alterTableAlterAction(at index: Int) -> AlterTableParse {
        switch statement.keyword(index) {
        case "DISTKEY":
            guard statement.isName(index + 1) else { return alterTableSyntax(at: index + 1) }
            return .action(.distKey(index + 1), end: index + 2)
        case "DISTSTYLE":
            let style = statement.keyword(index + 1)
            switch style {
            case "ALL", "EVEN", "AUTO":
                return .action(.distStyle(style, key: nil), end: index + 2)
            case "KEY":
                guard statement.isWord(index + 2, "DISTKEY") else { return alterTableSyntax(at: index + 2) }
                guard statement.isName(index + 3) else { return alterTableSyntax(at: index + 3) }
                return .action(.distStyle(style, key: index + 3), end: index + 4)
            default:
                return alterTableSyntax(at: index + 1)
            }
        case "COMPOUND", "SORTKEY":
            let compound = statement.isWord(index, "COMPOUND")
            let sortKey = compound ? index + 1 : index
            guard statement.isWord(sortKey, "SORTKEY") else { return alterTableSyntax(at: sortKey) }
            if !compound, statement.isWord(sortKey + 1, oneOf: ["AUTO", "NONE"]) {
                return .action(.sortKeyStyle(statement.keyword(sortKey + 1)), end: sortKey + 2)
            }
            guard statement.isPunctuation(sortKey + 1, "(") else { return alterTableSyntax(at: sortKey + 1) }
            var columns: [Int] = []
            var at = sortKey + 2
            while true {
                guard statement.isName(at) else { return alterTableSyntax(at: at) }
                columns.append(at)
                if statement.isPunctuation(at + 1, ",") {
                    at += 2
                    continue
                }
                guard statement.isPunctuation(at + 1, ")") else { return alterTableSyntax(at: at + 1) }
                return .action(.sortKey(columns), end: at + 2)
            }
        case "ENCODE":
            guard statement.isWord(index + 1, "AUTO") else { return alterTableSyntax(at: index + 1) }
            return .action(.encodeAuto, end: index + 2)
        case "INTERLEAVED", "CONSTRAINT":
            // The page's ALTER takes only a [COMPOUND] SORTKEY: a sort key can't become interleaved. ALTER CONSTRAINT is
            // PostgreSQL's.
            return alterTableSyntax(at: index)
        default:
            // ALTER [COLUMN] column TYPE or ENCODE; PostgreSQL's SET and DROP of a default, NOT NULL and the rest aren't
            // Redshift's.
            let column = statement.isWord(index, "COLUMN") ? index + 1 : index
            guard statement.isName(column) else { return alterTableSyntax(at: column) }
            if statement.isWord(column + 1, "ENCODE") {
                guard statement.isName(column + 2) else { return alterTableSyntax(at: column + 2) }
                return .action(.columnEncode(column, encoding: column + 2), end: column + 3)
            }
            guard statement.isWord(column + 1, "TYPE") else { return alterTableSyntax(at: column + 1) }
            do throws(RedshiftStandInTableSyntaxError) {
                let type = try columnType(at: column + 2, before: statement.count)
                let end = type.tokens.upperBound
                // USING's expression runs to the end: the statement is refused for it whatever follows.
                guard statement.isWord(end, "USING") else { return .action(.columnType(column, type, using: nil), end: end) }
                guard end + 1 < statement.count else { throw TableSyntaxError(index: end + 1) }
                return .action(.columnType(column, type, using: end), end: statement.count)
            } catch {
                return alterTableSyntax(at: error.index)
            }
        }
    }

    /// Where the action starting at `index` stops being one the page lets follow `first`, or nil when its first words
    /// are: ALTER DISTKEY or ALTER DISTSTYLE ALL after a sort key, ALTER [COMPOUND] SORTKEY ( after either of those, and
    /// ALTER [COLUMN] column ENCODE after another ALTER COLUMN … ENCODE.
    private func partnerBreak(after first: RedshiftStandInAlterTableAction, at index: Int) -> Int? {
        guard statement.isWord(index, "ALTER") else { return index }
        switch first {
        case .sortKey:
            if statement.isWord(index + 1, "DISTKEY") { return nil }
            guard statement.isWord(index + 1, "DISTSTYLE") else { return index + 1 }
            return statement.isWord(index + 2, "ALL") ? nil : index + 2
        case .columnEncode:
            let hasColumnWord = statement.isWord(index + 1, "COLUMN")
            let column = hasColumnWord ? index + 2 : index + 1
            let isLayoutWord = statement.isWord(column, oneOf: ["DISTKEY", "DISTSTYLE", "COMPOUND", "SORTKEY", "ENCODE", "INTERLEAVED", "CONSTRAINT"])
            guard statement.isName(column), hasColumnWord || !isLayoutWord else { return column }
            return statement.isWord(column + 1, "ENCODE") ? nil : column + 1
        default:
            let sortKey = statement.isWord(index + 1, "COMPOUND") ? index + 2 : index + 1
            guard statement.isWord(sortKey, "SORTKEY") else { return sortKey }
            return statement.isPunctuation(sortKey + 1, "(") ? nil : sortKey + 1
        }
    }

    // MARK: As written

    /// RENAME COLUMN, OWNER TO and DROP CONSTRAINT: the statement goes as written, its names rewritten as everywhere. A
    /// new name at `newName` the backend would cut short is refused.
    private mutating func planAlterTableAsWritten(newName: Int? = nil, context: RedshiftStandInRewriteContext) {
        if let newName, let refusal = longNameRefusal(at: newName) {
            plan.action = .refuse(refusal)
            return
        }
        plan.apply(Rules.alterTable)
        rewriteExpressions(context: context)
    }

    /// ADD table_constraint, an informational key: a PRIMARY KEY or UNIQUE through pg_standin.add_key; a FOREIGN KEY as
    /// written but NOT VALID, while the keys of the table it references are enforced.
    private mutating func planAddConstraint(_ constraint: RedshiftStandInTableConstraint, name: RedshiftStandInQualifiedName,
                                            context: RedshiftStandInRewriteContext) {
        plan.apply(Rules.alterTable)
        guard constraint.kind == "FOREIGN KEY", let referenced = constraint.referencedTable else {
            planAddKey(constraint, table: name)
            return
        }
        rewriteExpressions(context: context)
        if case .refuseText = plan.action { return }
        let end = statement.byteRange.upperBound
        plan.edits.append(RedshiftStandInEdit(end..<end, " NOT VALID"))
        planForeignKeys(referencing: [referenced], commandTag: "ALTER TABLE")
    }

    /// RENAME TO: as written, but a name the backend would cut short is refused and a # name is a temporary table's.
    private mutating func planRename(name: RedshiftStandInQualifiedName, target: Int, context: RedshiftStandInRewriteContext) {
        if statement.isTemporaryName(target), longNameRefusal(at: target) == nil {
            planRenameToTemporary(name: name, target: target)
        } else {
            planAlterTableAsWritten(newName: target, context: context)
        }
    }

    // MARK: Layout

    /// ALTER DISTKEY, DISTSTYLE, SORTKEY, ENCODE AUTO and ALTER COLUMN … ENCODE, one or the page's combinations
    /// together: one call of pg_standin.set_table_layout, whose result is the tag.
    private mutating func planAlterTableLayout(_ actions: [RedshiftStandInAlterTableAction], name: RedshiftStandInQualifiedName) {
        var layout: [String: Any?] = [:]
        var encodings: [String: Any?] = [:]
        for action in actions {
            switch action {
            case .distKey(let column):
                layout["distkey"] = alterColumnName(column)
            case .distStyle(let style, let key):
                layout["diststyle"] = style
                if let key { layout["distkey"] = alterColumnName(key) }
            case .sortKey(let columns):
                layout["sortkey_style"] = "COMPOUND"
                layout["sortkey"] = columns.map { alterColumnName($0) as Any? }
            case .sortKeyStyle(let style):
                layout["sortkey_style"] = style
            case .encodeAuto:
                layout["encode_auto"] = true
            case .columnEncode(let column, let encoding):
                let columnName = alterColumnName(column)
                let encodingName = (statement.name(encoding, caseSensitive: false) ?? "").lowercased()
                guard encodings[columnName] == nil else {
                    refuse(Rules.alterTableEncodeTwice, ["column": columnName])
                    return
                }
                // Only the encoding's name: the column's type is the backend's to know.
                let anyType = RedshiftStandInColumnType(family: .other, tokens: encoding..<(encoding + 1), name: "")
                if let refusal = encodingRefusal(encodingName, column: columnName, type: anyType) {
                    plan.action = .refuse(refusal)
                    return
                }
                encodings[columnName] = encodingName
            case .asWritten, .addConstraint, .addColumn, .rename, .renameColumn, .dropColumn, .columnType:
                break
            }
        }
        if !encodings.isEmpty { layout["encodings"] = encodings }
        plan.apply(Rules.alterTableLayout)
        let target = alterTableTarget(name)
        plan.action = .replace("SELECT 'ALTER TABLE'::text FROM pg_standin.set_table_layout(" + RedshiftStandInSQLText.dollarQuoted(target)
            + "::pg_catalog.regclass, " + RedshiftStandInSQLText.dollarQuoted(RedshiftStandInSQLText.json(layout)) + ", true)")
        plan.commandTagFromResult = true
    }

    // MARK: RENAME TO a temporary table's name

    /// RENAME TO #name: a table named with # is temporary and takes the name without it; any other table is checked
    /// first, since only a temporary one may.
    private mutating func planRenameToTemporary(name: RedshiftStandInQualifiedName, target: Int) {
        plan.apply(Rules.alterTable)
        plan.apply(Rules.alterTableTempName)
        let newName = RedshiftStandInSQLText.quotedName(String((statement.name(target, caseSensitive: false) ?? "").dropFirst()))
        if name.parts.count == 1, statement.isTemporaryName(name.parts[0]) {
            var pass = RedshiftStandInExpressionPass(statement: statement, session: session, caseSensitive: caseSensitive, logText: logText)
            pass.rewrite(from: 0, to: target)
            pass.replace(target, through: target, with: newName)
            plan.edits = pass.edits
            for rule in pass.rules where !plan.rules.contains(rule) { plan.rules.append(rule) }
            return
        }
        let table = alterTableTarget(name)
        let refusal = Rules.alterTableTempName
        let body = "BEGIN IF (SELECT c.relpersistence FROM pg_catalog.pg_class c WHERE c.oid = " + RedshiftStandInSQLText.dollarQuoted(table)
            + "::pg_catalog.regclass) <> 't' THEN RAISE EXCEPTION USING ERRCODE = '\(refusal.code ?? Rules.gapCode)', MESSAGE = "
            + RedshiftStandInSQLText.dollarQuoted(refusal.message()) + "; END IF; ALTER TABLE " + table + " RENAME TO " + newName + "; END"
        plan.action = .replace("DO " + RedshiftStandInSQLText.dollarQuoted(body))
        plan.commandTag = "ALTER TABLE"
    }

    // MARK: ADD COLUMN

    /// ADD [COLUMN]: the backend's ADD COLUMN with the column's type and COLLATE as CREATE TABLE takes them, its ENCODE
    /// set just before for the stand-in's DDL trigger; refused for what the page rules out for a new column.
    private mutating func planAddColumn(_ column: RedshiftStandInColumnDefinition, ruledOut: (what: String, index: Int)?,
                                        name: RedshiftStandInQualifiedName, context: RedshiftStandInRewriteContext) {
        plan.apply(Rules.addColumn)
        rewriteExpressions(context: context)
        if case .refuseText = plan.action { return }
        if let refusal = longNameRefusal(at: column.nameIndex) {
            plan.action = .refuse(refusal)
            return
        }
        if let ruledOut {
            refuse(Rules.addColumn, ["what": ruledOut.what])
            return
        }
        if let refusal = column.refusal {
            plan.action = .refuse(refusal)
            return
        }
        if case .refuse = plan.action { return }
        mergeTableEdits(column.edits)
        if column.type.backend != nil { plan.apply(Rules.tableTypes) }
        if column.collateIndex != nil { plan.apply(Rules.tableCollate) }
        guard let encoding = column.encoding else { return }
        let target = layoutTarget(name, isTemporary: false)
        var layout = RedshiftStandInTableLayout(table: target.table, schema: target.schema)
        layout.addColumn = column.name
        layout.addColumnEncoding = encoding.name
        setLayout(layout, context: context)
    }

    // MARK: ALTER COLUMN … TYPE

    /// ALTER COLUMN … TYPE: alone in its text and outside a transaction block, to a VARCHAR or VARBYTE size. One DO block
    /// checks the column (pg_standin.check_varchar_resize, that it's already of the target's type, and that its size
    /// changes), then runs the statement with Redshift's types for the backend, tagged ALTER TABLE.
    private mutating func planAlterColumnType(name: RedshiftStandInQualifiedName, table: String, column: Int, type: RedshiftStandInColumnType,
                                              using: Int?, context: RedshiftStandInRewriteContext) {
        plan.apply(Rules.alterColumnType)
        if context.isInBlock {
            refuse(Rules.runAlone, ["command": "ALTER TABLE ALTER COLUMN"], at: 0)
            return
        }
        if using != nil {
            refuse(Rules.alterColumnTypeUsing)
            return
        }
        let columnName = alterColumnName(column)
        guard type.family == .varchar || type.family == .varbyte else {
            refuse(Rules.alterColumnType, ["column": columnName, "table": table])
            return
        }
        switch type.problem {
        case .limit(let reason)?:
            plan.action = .refuse(Rules.tableTypeLimit.refusal(["reason": reason], logText: logText))
            return
        case .gap(let what)?:
            plan.action = .refuse(Rules.gap(what, rule: Rules.tableGap, logText: logText))
            return
        case .unsupported?, nil:
            break
        }
        var pass = RedshiftStandInExpressionPass(statement: statement, session: session, caseSensitive: caseSensitive, logText: logText)
        pass.rewrite(from: 0, to: statement.count)
        if let backend = type.backend {
            pass.replace(type.tokens.lowerBound, through: type.tokens.upperBound - 1, with: backend)
            plan.apply(Rules.tableTypes)
        }
        for rule in pass.rules where !plan.rules.contains(rule) { plan.rules.append(rule) }
        // The column must already be of the target's type, and a size the backend keeps as the length plus 4 must change.
        let relation = RedshiftStandInSQLText.dollarQuoted(alterTableTarget(name)) + "::pg_catalog.regclass"
        let values: [(placeholder: String, sql: String)] = [("column", RedshiftStandInSQLText.dollarQuoted(columnName)),
                                                            ("table", RedshiftStandInSQLText.dollarQuoted(table))]
        let typeName = type.family == .varchar ? "pg_catalog.varchar" : "pg_catalog.varbyte"
        var body = "DECLARE standin_type pg_catalog.oid; standin_modifier integer; BEGIN"
            + " PERFORM pg_standin.check_varchar_resize(" + relation + ", " + values[0].sql + ");"
            + " SELECT a.atttypid, a.atttypmod INTO standin_type, standin_modifier FROM pg_catalog.pg_attribute a"
            + " WHERE a.attrelid = " + relation + " AND a.attname = " + values[0].sql + " AND a.attnum > 0 AND NOT a.attisdropped;"
            + " IF standin_type <> '\(typeName)'::pg_catalog.regtype THEN " + Self.alterTableRaise(Rules.alterColumnType, values) + " END IF;"
        if let length = typeLength(type) {
            body += " IF standin_modifier = \(length + 4) THEN " + Self.alterTableRaise(Rules.alterColumnTypeSize, values) + " END IF;"
            plan.apply(Rules.alterColumnTypeSize)
        }
        body += " " + pass.render(0, through: statement.count - 1) + "; END"
        plan.action = .replace("DO " + RedshiftStandInSQLText.dollarQuoted(body))
        plan.commandTag = "ALTER TABLE"
    }

    /// A VARCHAR's or VARBYTE's length as the backend gets it.
    private func typeLength(_ type: RedshiftStandInColumnType) -> Int? {
        if let backend = type.backend, let open = backend.firstIndex(of: "("), let close = backend.lastIndex(of: ")") {
            return Int(backend[backend.index(after: open)..<close])
        }
        return type.tokens.first { statement.token($0)?.kind == .number }.flatMap { Int(statement.text($0)) }
    }

    // MARK: DROP COLUMN

    /// DROP [COLUMN] column [RESTRICT | CASCADE]: one DO block that refuses what Redshift refuses and PostgreSQL would
    /// do (the table's last column, its distribution key or a column of its sort key, and without CASCADE a column in a
    /// key of the table's), then drops the column as written.
    private mutating func planDropColumn(name: RedshiftStandInQualifiedName, column: Int, cascades: Bool) {
        plan.apply(Rules.alterTable)
        plan.apply(Rules.alterTableLastColumn)
        plan.apply(Rules.alterTableDropKey)
        if !cascades { plan.apply(Rules.alterTableDropDependency) }
        var pass = RedshiftStandInExpressionPass(statement: statement, session: session, caseSensitive: caseSensitive, logText: logText)
        pass.rewrite(from: 0, to: statement.count)
        for rule in pass.rules where !plan.rules.contains(rule) { plan.rules.append(rule) }
        let table = RedshiftStandInSQLText.dollarQuoted(pass.render(2, through: name.end - 1))
        let columnValue = RedshiftStandInSQLText.dollarQuoted(alterColumnName(column))
        var checks = "IF NOT EXISTS (SELECT FROM pg_catalog.pg_attribute a WHERE a.attrelid = standin_relation AND a.attnum > 0"
            + " AND NOT a.attisdropped AND a.attnum <> standin_column) THEN "
            + Self.alterTableRaise(Rules.alterTableLastColumn, [("table", "standin_table")]) + " END IF;"
            + " standin_layout := pg_standin.attributes_of(standin_relation);"
            + " IF standin_layout.diststyle = 'KEY' AND standin_layout.distkey = standin_column THEN "
            + Self.alterTableRaise(Rules.alterTableDropKey, [("key", "'distkey'"), ("column", columnValue)]) + " END IF;"
            + " IF standin_layout.sortkey_style IN ('COMPOUND', 'INTERLEAVED') AND standin_column = ANY (standin_layout.sortkey) THEN "
            + Self.alterTableRaise(Rules.alterTableDropKey, [("key", "'sortkey'"), ("column", columnValue)]) + " END IF;"
        if !cascades {
            let detail = "pg_catalog.format(" + RedshiftStandInSQLText.dollarQuoted(Rules.dropDependencyDetail)
                + ", standin_constraint, standin_table, " + columnValue + ")"
            checks += " SELECT k.conname INTO standin_constraint FROM pg_catalog.pg_constraint k WHERE k.conrelid = standin_relation"
                + " AND k.contype IN ('p', 'u', 'f') AND standin_column = ANY (k.conkey) ORDER BY k.conname LIMIT 1;"
                + " IF FOUND THEN " + Self.alterTableRaise(Rules.alterTableDropDependency, [("column", columnValue), ("table", "standin_table")],
                                                          detail: detail, hint: Rules.dropDependencyHint) + " END IF;"
        }
        let body = "DECLARE standin_relation pg_catalog.regclass := " + table + "::pg_catalog.regclass; standin_table text; standin_column smallint;"
            + " standin_layout pg_standin.table_attributes; standin_constraint text; BEGIN"
            + " SELECT a.attnum, c.relname INTO standin_column, standin_table FROM pg_catalog.pg_attribute a"
            + " JOIN pg_catalog.pg_class c ON c.oid = a.attrelid WHERE a.attrelid = standin_relation AND c.relkind IN ('r', 'p')"
            + " AND a.attname = " + columnValue + " AND a.attnum > 0 AND NOT a.attisdropped;"
            + " IF FOUND THEN " + checks + " END IF; " + pass.render(0, through: statement.count - 1) + "; END"
        plan.action = .replace("DO " + RedshiftStandInSQLText.dollarQuoted(body))
        plan.commandTag = "ALTER TABLE"
    }

    /// PL/pgSQL that raises `rule`'s refusal, each placeholder filled in by the SQL expression paired with it, in order;
    /// a DETAIL expression and a HINT if given.
    private static func alterTableRaise(_ rule: RedshiftStandInRule, _ values: [(placeholder: String, sql: String)], detail: String? = nil,
                                        hint: String? = nil) -> String {
        var placeholders: [String: String] = [:]
        for (place, value) in values.enumerated() { placeholders[value.placeholder] = "%\(place + 1)$s" }
        var text = "RAISE EXCEPTION USING ERRCODE = '\(rule.code ?? RedshiftStandInRules.gapCode)', MESSAGE = pg_catalog.format("
            + RedshiftStandInSQLText.dollarQuoted(rule.message(placeholders)) + ", " + values.map(\.sql).joined(separator: ", ") + ")"
        if let detail { text += ", DETAIL = " + detail }
        if let hint { text += ", HINT = " + RedshiftStandInSQLText.dollarQuoted(hint) }
        return text + ";"
    }

    // MARK: Names

    /// The column at token `index`, as stored: folded unless enable_case_sensitive_identifier is on.
    private func alterColumnName(_ index: Int) -> String {
        statement.name(index, caseSensitive: caseSensitive) ?? ""
    }

    /// The table's name as the backend reads it, for a regclass: # names in pg_temp, quoted names folded, another
    /// database's name kept for the backend to refuse. The rules that rewrote it go in the plan.
    private mutating func alterTableTarget(_ name: RedshiftStandInQualifiedName) -> String {
        var pass = RedshiftStandInExpressionPass(statement: statement, session: session, caseSensitive: caseSensitive, logText: logText)
        pass.rewrite(from: 2, to: name.end)
        for rule in pass.rules where !plan.rules.contains(rule) { plan.rules.append(rule) }
        return pass.render(2, through: name.end - 1)
    }
}

fileprivate extension RedshiftStandInStatementTokens {
    /// Whether token `index` is a word that names a temporary table: `#name`.
    func isTemporaryName(_ index: Int) -> Bool {
        guard let token = token(index), token.kind == .word else { return false }
        return tokens.bytes[token.range.lowerBound] == UInt8(ascii: "#")
    }
}
