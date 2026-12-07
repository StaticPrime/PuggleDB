import Foundation

/// Run SQL File… and script tasks in one transaction on Amazon Redshift: a script that holds a statement one transaction
/// can't keep whole is refused before a connection opens or anything is sent, as `RedshiftDDLTransactions` and
/// `RedshiftSQLSafety` tell those statements. TRUNCATE commits the transaction it runs in, with everything before it
/// (dg/r_TRUNCATE.html), so a later failure couldn't take that back; VACUUM, CREATE and DROP DATABASE (CREATE DATABASE …
/// FROM DATASHARE too) and the rest of Redshift's list can't run inside a transaction block at all
/// (dg/r_VACUUM_command.html, dg/r_CREATE_DATABASE.html); and the script's own BEGIN, COMMIT or ROLLBACK would start,
/// close or stop transactions of its own (dg/r_BEGIN.html), so what follows a COMMIT or ROLLBACK would run outside the
/// one transaction. The statements are read as those lists read them, so words in comments and strings don't count.
enum RedshiftScriptTransactions {
    /// The most lines the refusal lists for one kind of statement before saying how many more there are.
    static let listedLines = 10

    /// Why a script's own transaction statement can't run in the one transaction the script runs in, in Redshift's words
    /// (dg/r_BEGIN.html): BEGIN and START TRANSACTION start a transaction, COMMIT and END close one, and ROLLBACK and
    /// ABORT stop one that's in progress.
    static let transactionStatementProblems: [String: String] = [
        "BEGIN": "BEGIN starts a transaction, and the file already runs in one",
        "START TRANSACTION": "START TRANSACTION starts a transaction, and the file already runs in one",
        "COMMIT": "COMMIT closes the transaction the file runs in, keeping everything before it",
        "END": "END closes the transaction the file runs in, keeping everything before it",
        "ROLLBACK": "ROLLBACK stops the transaction the file runs in, undoing everything before it",
        "ABORT": "ABORT stops the transaction the file runs in, undoing everything before it",
    ]

    /// Why one transaction can't keep the statement whole, naming it as `RedshiftDDLTransactions` and `RedshiftSQLSafety`
    /// do: “TRUNCATE commits the transaction it runs in, with everything before it”, “VACUUM can’t run inside a
    /// transaction block”, “COMMIT closes the transaction the file runs in, keeping everything before it”; nil when it can.
    static func problem(_ statement: String) -> String? {
        // An INSERT is on no list, as its first word says, so a dump's rows (most of its bytes) aren't read through again.
        if RedshiftDDLScanner.tokens(String(statement.prefix(32))).first?.keyword == "INSERT" { return nil }
        if let verb = RedshiftSQLSafety.transactionStatement(statement) { return transactionStatementProblems[verb] }
        let runsAlone = RedshiftDDLTransactions.runsAlone(statement)
        guard runsAlone || RedshiftDDLTransactions.commitsOnItsOwn(statement) else { return nil }
        // A column's type change is the one statement the list doesn't name by its command.
        let command = RedshiftDDLTransactions.command(statement) ?? "ALTER TABLE … ALTER COLUMN … TYPE"
        return runsAlone ? command + " can’t run inside a transaction block" : command + " commits the transaction it runs in, with everything before it"
    }

    /// The sentence a script is refused with: each kind of statement with the lines it's on, then how to run the file
    /// instead. “Amazon Redshift can’t run this file in one transaction: TRUNCATE commits the transaction it runs in, with
    /// everything before it (lines 3 and 8); VACUUM can’t run inside a transaction block (line 20). Run it statement by
    /// statement instead, without one transaction, or take those statements out and run them on their own.” A script's
    /// own BEGIN and COMMIT are only to be taken out.
    static func refusal(_ problems: [(line: Int, problem: String)]) -> String {
        var order: [String] = []
        var lines: [String: [Int]] = [:]
        for (line, problem) in problems {
            if lines[problem] == nil { order.append(problem) }
            lines[problem, default: []].append(line)
        }
        let groups = order.map { problem -> String in
            let numbers = lines[problem] ?? []
            var listed = numbers.prefix(listedLines).map(TransferText.number)
            if numbers.count > listedLines { listed.append(TransferText.number(numbers.count - listedLines) + " more") }
            return problem + " (" + (numbers.count == 1 ? "line " : "lines ") + TransferText.list(listed) + ")"
        }
        let transactionStatements = Set(transactionStatementProblems.values)
        let instead = if problems.allSatisfy({ transactionStatements.contains($0.problem) }) {
            problems.count == 1 ? "take that statement out." : "take those statements out."
        } else {
            problems.count == 1 ? "take that statement out and run it on its own." : "take those statements out and run them on their own."
        }
        return "Amazon Redshift can’t run this file in one transaction: " + groups.joined(separator: "; ")
            + ". Run it statement by statement instead, without one transaction, or " + instead
    }
}

extension RedshiftDialect: RelationalSingleTransactionChecking {
    func singleTransactionProblem(_ statement: String) -> String? {
        RedshiftScriptTransactions.problem(statement)
    }

    func singleTransactionRefusal(_ problems: [(line: Int, problem: String)]) -> String {
        RedshiftScriptTransactions.refusal(problems)
    }
}
