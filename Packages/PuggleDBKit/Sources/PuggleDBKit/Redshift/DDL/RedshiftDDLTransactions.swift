import Foundation

/// Which statements Amazon Redshift runs only on their own, outside any transaction block, and which commit the
/// transaction they're in, so a runner sends them alone, each in its own request. The one list the app has: a
/// console's check (`RedshiftDialect.mustRunOutsideTransactionBlock`) asks it too.
///
/// Refused inside a transaction block, and in a request that holds more than one statement
/// (dg/r_SVL_MULTI_STATEMENT_VIOLATIONS.html, with dg/r_ALTER_TABLE.html, dg/r_ALTER_TABLE_APPEND.html,
/// dg/r_CREATE_DATABASE.html, dg/r_DROP_DATABASE.html, dg/r_ALTER_DATABASE.html, dg/r_CREATE_EXTERNAL_TABLE.html,
/// dg/r_CREATE_LIBRARY.html, dg/r_DROP_LIBRARY.html, dg/r_VACUUM_command.html, dg/r_GRANT.html, dg/r_COPY-JOB.html,
/// dg/r_ALTER_USER.html):
/// - ALTER TABLE … ALTER COLUMN … TYPE, and ALTER TABLE … APPEND;
/// - CREATE DATABASE and DROP DATABASE, and ALTER DATABASE … ISOLATION LEVEL;
/// - an external table's DDL: CREATE EXTERNAL TABLE, and ALTER TABLE with a clause only an external table takes (SET
///   LOCATION, SET FILE FORMAT, SET TABLE PROPERTIES, ADD and DROP PARTITION, PARTITION (…) SET LOCATION). Its DROP
///   TABLE, RENAME and other ALTERs read like a table's: `runsAlone(_:)` of its kind tells those;
/// - CREATE LIBRARY and DROP LIBRARY, VACUUM, COPY … JOB CREATE and COPY JOB DROP (COPY JOB's ALTER, RUN, LIST and
///   SHOW run anywhere), and GRANT or REVOKE on an external table or schema;
/// - ALTER USER … FEDERATION and ALTER USER … RESET FEDERATION (a federated user's later ALTER USER and DROP USER too,
///   which the text can't tell);
/// - CREATE and DROP TABLESPACE, REBUILDCAT, INDEXCAT, REINDEX DATABASE and CLUSTER.
///
/// CREATE and DROP EXTERNAL SCHEMA have no such rule: they run in a transaction like other DDL.
///
/// TRUNCATE, VACUUM, ALTER TABLE APPEND, CREATE OR REPLACE LIBRARY and DROP LIBRARY commit on their own
/// (dg/r_TRUNCATE.html, dg/r_DROP_LIBRARY.html): in a transaction they commit what ran before them, so they can't be
/// rolled back with it.
public enum RedshiftDDLTransactions {
    /// Whether Redshift refuses the statement inside a transaction block.
    public static func runsAlone(_ sql: String) -> Bool {
        let tokens = RedshiftDDLScanner.tokens(sql)
        let words = tokens.map(\.keyword)
        func word(_ index: Int) -> String { words.indices.contains(index) ? words[index] : "" }
        switch word(0) {
        case "CREATE":
            if ["DATABASE", "LIBRARY", "TABLESPACE"].contains(word(1)) || (word(1) == "EXTERNAL" && word(2) == "TABLE") { return true }
            if word(1) == "OR" && word(2) == "REPLACE" && word(3) == "LIBRARY" { return true }
        case "DROP":
            if ["DATABASE", "LIBRARY", "TABLESPACE"].contains(word(1)) || (word(1) == "EXTERNAL" && word(2) == "TABLE") { return true }
        case "ALTER":
            switch word(1) {
            case "DATABASE":
                return RedshiftDDLText.contains(["ISOLATION", "LEVEL"], in: words)
            case "TABLE":
                let after = afterName(tokens, from: 2)
                if word(after) == "APPEND" { return true }
                return altersExternalTable(words, from: after) || altersColumnType(tokens, words: words, from: after)
            case "EXTERNAL":
                return word(2) == "TABLE"
            case "USER":
                let clauses = Array(words.dropFirst(3))
                return RedshiftDDLText.contains(["RESET", "FEDERATION"], in: clauses) || RedshiftDDLText.contains(["FEDERATION", "WITH", "GROUPS"], in: clauses)
                    || RedshiftDDLText.contains(["FEDERATION", "WITHOUT", "GROUPS"], in: clauses)
            default:
                break
            }
        case "VACUUM", "REBUILDCAT", "INDEXCAT", "CLUSTER":
            return true
        case "REINDEX":
            return word(1) == "DATABASE"
        case "COPY":
            if word(1) == "JOB" { return word(2) == "DROP" }
            return RedshiftDDLText.contains(["JOB", "CREATE"], in: words)
        case "GRANT", "REVOKE":
            return RedshiftDDLText.contains(["ON", "EXTERNAL"], in: words)
        default:
            break
        }
        return false
    }

    /// Whether the statement commits the transaction it's in: TRUNCATE, VACUUM, ALTER TABLE … APPEND, CREATE OR REPLACE
    /// LIBRARY and DROP LIBRARY.
    public static func commitsOnItsOwn(_ sql: String) -> Bool {
        let tokens = RedshiftDDLScanner.tokens(sql)
        let words = tokens.map(\.keyword)
        func word(_ index: Int) -> String { words.indices.contains(index) ? words[index] : "" }
        switch word(0) {
        case "TRUNCATE", "VACUUM": return true
        case "ALTER": return word(1) == "TABLE" && word(afterName(tokens, from: 2)) == "APPEND"
        case "CREATE": return word(1) == "OR" && word(2) == "REPLACE" && word(3) == "LIBRARY"
        case "DROP": return word(1) == "LIBRARY"
        default: return false
        }
    }

    /// Whether DDL on an object of the kind runs only on its own: an external table's ALTER TABLE and DROP TABLE.
    public static func runsAlone(_ kind: RelationalObjectKind) -> Bool {
        kind == .externalTable
    }

    /// Whether statements meant to run together in one transaction must go one at a time instead: one of them runs only
    /// on its own, or commits on its own. A single statement always can go as it is.
    public static func mustRunOneAtATime(_ statements: [String]) -> Bool {
        statements.count > 1 && statements.contains { runsAlone($0) || commitsOnItsOwn($0) }
    }

    /// Why statements meant to run together go one at a time instead (`mustRunOneAtATime(_:)`), in a sentence for their
    /// review: “Redshift commits each TRUNCATE as it runs, so each statement runs on its own: if one fails, the ones
    /// before it stay emptied.” Nil when they can run together.
    public static func oneAtATimeNote(for statements: [String]) -> String? {
        guard mustRunOneAtATime(statements) else { return nil }
        var truncates = false
        var widens = false
        var commands: [String] = []
        for statement in statements {
            if runsAlone(statement) {
                guard let command = command(statement) else {
                    widens = true
                    continue
                }
                if !commands.contains(command) { commands.append(command) }
            } else if commitsOnItsOwn(statement) {
                truncates = true
            }
        }
        var reasons: [String] = []
        if truncates { reasons.append("commits each TRUNCATE as it runs") }
        if widens { reasons.append("makes a VARCHAR longer only outside a transaction") }
        if !commands.isEmpty { reasons.append("runs " + RedshiftDDLText.list(commands) + " only outside a transaction") }
        let onlyTruncates = statements.allSatisfy { RedshiftDDLScanner.tokens($0).first?.keyword == "TRUNCATE" }
        return "Redshift " + RedshiftDDLText.list(reasons) + ", so each statement runs on its own: if one fails, the ones before it "
            + (onlyTruncates ? "stay emptied." : "stay done.")
    }

    /// The command a statement that runs only on its own, or commits on its own, starts with, as a note names it: “DROP
    /// DATABASE”, “ALTER TABLE … APPEND”, “VACUUM”, “TRUNCATE”. Nil for a column's type change, which the note tells in
    /// words.
    static func command(_ sql: String) -> String? {
        let tokens = RedshiftDDLScanner.tokens(sql)
        let words = tokens.map(\.keyword)
        func word(_ index: Int) -> String { words.indices.contains(index) ? words[index] : "" }
        switch word(0) {
        case "CREATE", "DROP":
            if word(1) == "OR" { return "CREATE LIBRARY" }
            return word(1) == "EXTERNAL" ? "\(word(0)) EXTERNAL TABLE" : "\(word(0)) \(word(1))"
        case "ALTER":
            switch word(1) {
            case "DATABASE": return "ALTER DATABASE … ISOLATION LEVEL"
            case "USER": return "ALTER USER … FEDERATION"
            case "EXTERNAL": return "ALTER EXTERNAL TABLE"
            default:
                let after = afterName(tokens, from: 2)
                if word(after) == "APPEND" { return "ALTER TABLE … APPEND" }
                return altersExternalTable(words, from: after) ? "an external table’s ALTER TABLE" : nil
            }
        case "REINDEX": return "REINDEX DATABASE"
        case "COPY": return word(1) == "JOB" ? "COPY JOB DROP" : "COPY … JOB CREATE"
        case "GRANT", "REVOKE": return "\(word(0)) on an external schema or table"
        default: return word(0)
        }
    }

    /// The index of the token after a name that starts at `start`: `name`, `schema.name` or `db.schema.name`, each part
    /// bare or quoted.
    private static func afterName(_ tokens: [RedshiftDDLScanner.Token], from start: Int) -> Int {
        var index = start
        if tokens.indices.contains(index), tokens[index].keyword == "IF", tokens.indices.contains(index + 1), tokens[index + 1].keyword == "EXISTS" {
            index += 2
        }
        guard tokens.indices.contains(index), tokens[index].kind == .word || tokens[index].kind == .quoted else { return index }
        index += 1
        while tokens.indices.contains(index + 1), tokens[index].isSymbol("."), tokens[index + 1].kind == .word || tokens[index + 1].kind == .quoted {
            index += 2
        }
        return index
    }

    /// Whether an ALTER TABLE's clause is one only an external table takes: `SET LOCATION`, `SET FILE FORMAT`, `SET
    /// TABLE PROPERTIES`, `ADD [IF NOT EXISTS] PARTITION`, `DROP PARTITION` or `PARTITION (…) SET LOCATION`.
    private static func altersExternalTable(_ words: [String], from start: Int) -> Bool {
        func word(_ index: Int) -> String { words.indices.contains(index) ? words[index] : "" }
        switch word(start) {
        case "SET": return word(start + 1) == "LOCATION" || (word(start + 1) == "FILE" && word(start + 2) == "FORMAT")
            || (word(start + 1) == "TABLE" && word(start + 2) == "PROPERTIES")
        case "ADD": return word(start + 1) == "PARTITION" || (word(start + 1) == "IF" && word(start + 2) == "NOT" && word(start + 3) == "EXISTS"
            && word(start + 4) == "PARTITION")
        case "DROP": return word(start + 1) == "PARTITION"
        case "PARTITION": return true
        default: return false
        }
    }

    /// Whether an ALTER TABLE's clauses change a column's type: `ALTER [COLUMN] name TYPE …`.
    private static func altersColumnType(_ tokens: [RedshiftDDLScanner.Token], words: [String], from start: Int) -> Bool {
        var index = start
        while index < tokens.count {
            if words[index] == "ALTER" {
                var column = index + 1
                if column < tokens.count, words[column] == "COLUMN" { column += 1 }
                if column + 1 < tokens.count, tokens[column].kind == .word || tokens[column].kind == .quoted,
                   words[column] != "DISTKEY", words[column] != "DISTSTYLE", words[column] != "SORTKEY", words[column] != "COMPOUND",
                   words[column + 1] == "TYPE" {
                    return true
                }
            }
            index += 1
        }
        return false
    }
}
