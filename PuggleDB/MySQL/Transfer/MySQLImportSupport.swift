import Foundation
import PuggleDBKit

/// MySQL's word in the Import sheet. Before an import: whether the bulk load will send the rows with
/// `LOAD DATA LOCAL INFILE` (the server's local_infile is ON and the connection lets imports send local files) or as
/// multi-row INSERT statements, and what to change for the first. When it ends: how its rows went in, as
/// `MySQLBulkLoader.recorder` heard each load, and what the server noted. Rows the server refused, with its warnings,
/// are the report's issues (the shared import finds each one).
nonisolated struct MySQLImportSupport: RelationalImportSupport {
    @MainActor
    func bulkLoadNote(on connection: RelationalOpenConnection) async -> String? {
        guard let session = connection.mySQLSession else { return nil }
        let value = (try? await session.query("SELECT @@GLOBAL.local_infile", in: session.defaultDatabase))?.rows.first?.first ?? nil
        return Self.methodNote(serverAllows: value.map { ["1", "on", "true"].contains($0.lowercased()) },
                               connectionAllows: connection.mySQLProfile?.allowsLocalFiles ?? true, isAurora: connection.isAurora)
    }

    func watch(method: RelationalImportMethod, _ run: @Sendable () async throws -> TransferReport) async throws -> (report: TransferReport, notes: [String]) {
        let recorder = MySQLBulkLoader.Recorder()
        let report = try await MySQLBulkLoader.$recorder.withValue(recorder) { try await run() }
        return (report, Self.outcome(method: method, results: recorder.results, report: report))
    }

    /// How the bulk load will send rows, in a sentence: `serverAllows` is the server's local_infile (nil when it couldn't
    /// be read), `connectionAllows` the connection's setting.
    static func methodNote(serverAllows: Bool?, connectionAllows: Bool, isAurora: Bool) -> String {
        if serverAllows == false {
            return "The server’s local_infile is OFF, so the rows go in as multi-row INSERT statements. To load them with LOAD DATA LOCAL INFILE, "
                + (isAurora ? "turn local_infile on in the instance’s DB parameter group." : "turn local_infile on.")
        }
        if !connectionAllows {
            return "This connection doesn’t let imports send local files, so the rows go in as multi-row INSERT statements. To load them with LOAD DATA "
                + "LOCAL INFILE, turn on “Let PuggleDB’s imports send local files” in the connection’s Advanced settings."
        }
        if serverAllows == true { return "The rows go in with LOAD DATA LOCAL INFILE: the server and the connection allow local files." }
        return "The rows go in with LOAD DATA LOCAL INFILE where the server allows local files, and as multi-row INSERT statements where it doesn’t."
    }

    /// How an import's rows went in, in sentences: which way the loads sent them (LOAD DATA LOCAL INFILE, multi-row INSERT
    /// statements or both), or that they went in as INSERT statements because a bulk load couldn't write a column, then
    /// what the server noted. None when nothing went in.
    static func outcome(method: RelationalImportMethod, results: [MySQLBulkLoader.Result], report: TransferReport) -> [String] {
        var notes: [String] = []
        let loaded = results.filter { $0.method == .loadData }.reduce(0) { $0 + $1.rows }
        let inserted = results.filter { $0.method != .loadData }.reduce(0) { $0 + $1.rows }
        if method == .insert {
            if report.documents > 0 { notes.append("\(rows(report.documents)) went in as INSERT statements, as chosen.") }
        } else if results.isEmpty {
            if report.documents > 0 {
                notes.append("\(rows(report.documents)) went in as INSERT statements: a bulk load can’t write one of the table’s columns (a generated or spatial one).")
            }
        } else if inserted == 0 {
            notes.append("\(rows(loaded)) went in with LOAD DATA LOCAL INFILE.")
        } else if loaded == 0 {
            notes.append("\(rows(inserted)) went in as multi-row INSERT statements, since LOAD DATA LOCAL INFILE needs local_infile ON on the server and "
                         + "local files allowed in the connection’s settings.")
        } else {
            notes.append("\(rows(loaded)) went in with LOAD DATA LOCAL INFILE and \(inserted.formatted()) as multi-row INSERT statements.")
        }
        var seen: [String] = []
        for note in results.flatMap(\.notes) where !seen.contains(note.message) { seen.append(note.message) }
        if !seen.isEmpty {
            let shown = seen.prefix(3).map { $0.hasSuffix(".") ? $0 : $0 + "." }.joined(separator: " ")
            let more = seen.count > 3 ? " (and \((seen.count - 3).formatted()) more)" : ""
            notes.append("The server noted: \(shown)\(more)")
        }
        return notes
    }

    /// "1 row", "1,200 rows".
    private static func rows(_ count: Int) -> String {
        count == 1 ? "1 row" : "\(count.formatted()) rows"
    }
}
