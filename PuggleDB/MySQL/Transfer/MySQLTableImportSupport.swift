import Foundation
import PuggleDBKit

/// MySQL's word in the Import sheet before an import: whether the bulk load will send the rows with
/// `LOAD DATA LOCAL INFILE` (the server's local_infile is ON and the connection lets imports send local files) or as
/// multi-row INSERT statements, and what to change for the first. When it ends, the report's notes say how its rows went
/// in and what the server noted (the Kit's `MySQLLoadNotes`); rows the server refused, with its warnings, are the
/// report's issues (the shared import finds each one).
nonisolated struct MySQLTableImportSupport: RelationalImportSupport {
    @MainActor
    func bulkLoadNote(on connection: RelationalOpenConnection) async -> String? {
        guard let session = connection.mySQLSession else { return nil }
        let value = (try? await session.query("SELECT @@GLOBAL.local_infile", in: session.defaultDatabase))?.rows.first?.first ?? nil
        return Self.methodNote(serverAllows: value.map { ["1", "on", "true"].contains($0.lowercased()) },
                               connectionAllows: connection.mySQLProfile?.allowsLocalFiles ?? true,
                               isManagedByAWS: connection.isAurora || session.server.isAmazonRDS)
    }

    /// How the bulk load will send rows, in a sentence: `serverAllows` is the server's local_infile (nil when it couldn't
    /// be read), `connectionAllows` the connection's setting; on Amazon Aurora and Amazon RDS for MySQL (`isManagedByAWS`)
    /// the server's is in a parameter group.
    static func methodNote(serverAllows: Bool?, connectionAllows: Bool, isManagedByAWS: Bool) -> String {
        if serverAllows == false {
            return "The server’s local_infile is OFF, so the rows go in as multi-row INSERT statements. To load them with LOAD DATA LOCAL INFILE, "
                + (isManagedByAWS ? "turn local_infile on in the instance’s DB parameter group." : "an administrator turns it on with SET PERSIST local_infile = ON.")
        }
        if !connectionAllows {
            return "This connection doesn’t let imports send local files, so the rows go in as multi-row INSERT statements. To load them with LOAD DATA "
                + "LOCAL INFILE, turn on “Let PuggleDB’s imports send local files” in the connection’s Advanced settings."
        }
        if serverAllows == true { return "The rows go in with LOAD DATA LOCAL INFILE: the server and the connection allow local files." }
        return "The rows go in with LOAD DATA LOCAL INFILE where the server allows local files, and as multi-row INSERT statements where it doesn’t."
    }
}
