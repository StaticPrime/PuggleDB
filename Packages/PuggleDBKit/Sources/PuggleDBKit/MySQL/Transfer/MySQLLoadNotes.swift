import Foundation

/// How imports’ rows went into Amazon Aurora MySQL or MySQL, in sentences for their report and their task’s run: with
/// `LOAD DATA LOCAL INFILE` or as INSERT statements, why, and what the server noted about them.
public enum MySQLLoadNotes {
    /// The most notes of the server’s the sentences name.
    static let maxServerNotes = 3

    /// The sentences for what imports’ rows did, all their rows together: “4 rows went in with LOAD DATA LOCAL INFILE,
    /// which the server and the connection allow.”, or as INSERT statements and why, then whether an import started over
    /// and what the server noted. None when nothing went in and there’s nothing else to say.
    public static func sentences(_ imports: [MySQLBulkLoader.ImportedRows]) -> [String] {
        var sentences: [String] = []
        let loaded = imports.reduce(0) { $0 + $1.loaded }
        let inserted = imports.reduce(0) { $0 + $1.inserted }
        if loaded > 0, inserted == 0 {
            sentences.append("\(rows(loaded)) went in with LOAD DATA LOCAL INFILE, which the server and the connection allow.")
        } else if loaded > 0 {
            sentences.append("\(rows(loaded)) went in with LOAD DATA LOCAL INFILE, and \(TransferText.number(inserted)) as INSERT statements" + why(imports))
        } else if inserted > 0 {
            sentences.append("\(rows(inserted)) went in as INSERT statements" + why(imports))
        }
        let restarts = imports.reduce(0) { $0 + $1.restarts }
        if restarts > 0 {
            sentences.append("The server ended an import’s transaction to break a deadlock, so the import started over"
                             + (restarts == 1 ? "." : " (\(TransferText.number(restarts)) times)."))
        }
        var noted: [String] = []
        for note in imports.flatMap(\.notes) where !noted.contains(note.message) { noted.append(note.message) }
        if !noted.isEmpty {
            let shown = noted.prefix(maxServerNotes).map { $0.hasSuffix(".") ? $0 : $0 + "." }.joined(separator: " ")
            let more = noted.count > maxServerNotes ? " (and \(TransferText.number(noted.count - maxServerNotes)) more)" : ""
            sentences.append("The server noted: \(shown)\(more)")
        }
        return sentences
    }

    /// Why rows went in as INSERT statements, as the end of a sentence about them: “: the import was set to use them.”,
    /// “: the server’s local_infile is OFF, …”.
    private static func why(_ imports: [MySQLBulkLoader.ImportedRows]) -> String {
        var reasons: [String] = []
        for rows in imports {
            for reason in rows.reasons {
                let text = text(reason, isManagedByAWS: rows.isManagedByAWS)
                if !reasons.contains(text) { reasons.append(text) }
            }
        }
        return reasons.isEmpty ? "." : ": " + reasons.joined(separator: " Also, ")
    }

    /// A reason in a sentence of its own.
    static func text(_ reason: MySQLBulkLoader.InsertsReason, isManagedByAWS: Bool) -> String {
        switch reason {
        case .chosen:
            return "the import was set to use them."
        case .localFilesOff:
            return "the server’s local_infile is OFF, so it takes no LOAD DATA LOCAL INFILE. "
                + (isManagedByAWS ? "It’s turned on in \(MySQLAmazonRDS.parameterGroup)." : "An administrator can turn it on with SET PERSIST local_infile = ON.")
        case .localFilesNotAllowed:
            return "the connection doesn’t let imports send local files (“Let PuggleDB’s imports send local files” in its Advanced settings)."
        case .localFilesRefused:
            return "LOAD DATA LOCAL INFILE was refused, though the server’s local_infile is ON and the connection sends local files."
        case .column(let sentence):
            return sentence
        case .engine(let engine):
            return "the table’s storage engine, \(engine), has no transactions, so each row was a statement of its own (a batch with a bad row couldn’t be undone)."
        }
    }

    /// "1 row", "1,200 rows".
    private static func rows(_ count: Int) -> String {
        count == 1 ? "1 row" : TransferText.number(count) + " rows"
    }
}
