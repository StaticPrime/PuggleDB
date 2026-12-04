import Foundation
import Testing
@testable import PuggleDBKit

/// Imports whose rows the server refuses, against every live server the run started: through INSERT statements where
/// `local_infile` is off (every fresh install) and LOAD DATA where it’s on (the Aurora-like 8.0), in a strict `sql_mode`
/// and a lenient one, and into a table without transactions. Each refused row is reported by its row of the file with
/// the server’s words, and every other row goes in, once.
@Suite("Live: MySQL transfer refusals", .enabled(if: MySQLLive.isAvailable), .inTurns, .timeLimit(.minutes(5)))
struct LiveMySQLTransferRefusalTests {
    static let owners = "CREATE TABLE owners (id INT PRIMARY KEY, name VARCHAR(20) NOT NULL)"
    static let pets = """
        CREATE TABLE pets (id INT PRIMARY KEY, owner_id INT NOT NULL, name VARCHAR(5) NOT NULL, kind ENUM('pug','beagle') NULL, weight DECIMAL(4,1) NULL,
          UNIQUE KEY pets_name (name), CONSTRAINT pets_owner FOREIGN KEY (owner_id) REFERENCES owners (id), CONSTRAINT pets_weight CHECK (weight > 0))
        """
    /// A file of pets: the good rows, and one of every kind of row MySQL refuses (or, in a lenient mode, would change).
    static let csv = """
        id,owner_id,name,kind,weight
        1,1,Ann,pug,8.5
        2,1,Waytoolong,pug,9.0
        3,99,Bo,beagle,7.0
        1,1,Dup,pug,8.0
        5,1,Ann,pug,8.1
        6,2,Cy,poodle,9.0
        7,2,Di,pug,-1
        8,,El,pug,5
        9,2,Fay,,
        10,2,Gus,beagle,6.4

        """
    /// The file’s rows that can’t go in, and what the report says of each.
    static let refused: [(row: String, words: String)] = [
        ("row 3", "name"), ("row 4", "foreign key constraint fails"), ("row 5", "Duplicate entry '1'"), ("row 6", "Duplicate entry 'Ann'"),
        ("row 7", "kind"), ("row 8", "pets_weight"), ("row 9", "owner_id"),
    ]
    static let kept = ["1", "9", "10"]

    /// A session like the server’s test session, in a `sql_mode` of its own.
    static func session(on server: MySQLLive.Server, database: String, sqlMode: String?, allowsLocalFiles: Bool = true) async throws -> any MySQLSession {
        var profile = MySQLLive.profile(for: server, database: database)
        profile.sqlMode = sqlMode
        profile.allowsLocalFiles = allowsLocalFiles
        return try await MySQLConnector(appVersion: "test").connect(profile, secrets: MySQLLive.secrets)
    }

    @Test("Every row MySQL refuses (a duplicate key, a missing foreign key, a value too long, an unknown label, a failed CHECK, a NULL) is reported by its row with the server’s words and the rest go in, by INSERTs or the bulk load, in a strict sql_mode and in a lenient one that would change the values: catches bad rows that take good ones with them, or go in changed",
          arguments: MySQLLive.Server.allCases)
    func everyRefusal(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await Self.everyRefusal(on: server, localFiles: try await MySQLLive.facts(of: server).localInfile)
    }

    /// The check, `localFiles` saying whether the server’s `local_infile` is on, which `LiveMySQLLocalFilesTests` runs too,
    /// on a fresh install with it turned on.
    static func everyRefusal(on server: MySQLLive.Server, localFiles: Bool) async throws {
        try await MySQLLive.withScratchDatabase("transfer_refusals", on: server) { admin, database in
            try await LiveMySQLTransfer.run([Self.owners, "INSERT INTO owners VALUES (1, 'Ann'), (2, 'Bob')", Self.pets], in: database, session: admin)
            let pets = RelationalObjectRef(database: database, schema: "", name: "pets")
            try await RelationalTransferTest.withFolder { folder in
                let file = try RelationalTransferTest.file("pets.csv", Self.csv, in: folder)
                for sqlMode in [nil, "NO_ENGINE_SUBSTITUTION"] as [String?] {
                    let session = try await Self.session(on: server, database: database, sqlMode: sqlMode)
                    for method in RelationalImportMethod.allCases {
                        let place = "\(sqlMode ?? "the server’s sql_mode"), \(method)"
                        let job = RelationalImportJob(file: file, format: .csv(delimiter: ",", hasHeader: true, nullText: ""), target: pets, method: method, truncatesFirst: true)
                        let report = try await job.run(session: session)
                        #expect(report.documents == Self.kept.count && report.failed == Self.refused.count, "\(place): \(report.issues)")
                        for (issue, expected) in zip(report.issues, Self.refused) {
                            #expect(issue.location == expected.row && issue.message.contains(expected.words) && !issue.message.contains(" at row "),
                                    "\(place): \(issue.location): \(issue.message)")
                        }
                        let ids = try await LiveMySQLTransfer.query("SELECT id FROM pets ORDER BY id", in: database, session: admin).map { $0[0] ?? "" }
                        #expect(ids == Self.kept, "\(place)")
                        let bulk = method == .bulkLoad && localFiles
                        #expect(report.notes.first == (bulk ? "3 rows went in with LOAD DATA LOCAL INFILE, which the server and the connection allow."
                                : localFiles ? "3 rows went in as INSERT statements: the import was set to use them."
                                : "3 rows went in as INSERT statements: the server’s local_infile is OFF, so it takes no LOAD DATA LOCAL INFILE. "
                                    + "An administrator can turn it on with SET PERSIST local_infile = ON."), "\(place): \(report.notes)")
                    }
                    await session.disconnect()
                }
            }
        }
    }

    @Test("A connection that sends no local files imports with INSERTs where the server would take LOAD DATA, and says so: catches an import that fails for a setting of its own connection",
          arguments: MySQLLive.Server.allCases)
    func connectionWithoutLocalFiles(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server), try await MySQLLive.facts(of: server).localInfile else { return }
        try await Self.connectionWithoutLocalFiles(on: server)
    }

    /// The check, which `LiveMySQLLocalFilesTests` runs too, on a fresh install with `local_infile` turned on.
    static func connectionWithoutLocalFiles(on server: MySQLLive.Server) async throws {
        try await MySQLLive.withScratchDatabase("transfer_no_files", on: server) { admin, database in
            try await LiveMySQLTransfer.run([Self.owners], in: database, session: admin)
            let session = try await Self.session(on: server, database: database, sqlMode: nil, allowsLocalFiles: false)
            try await RelationalTransferTest.withFolder { folder in
                let file = try RelationalTransferTest.file("owners.csv", "id,name\n1,Ann\n2,Bob\n", in: folder)
                let job = RelationalImportJob(file: file, format: .csv(delimiter: ",", hasHeader: true, nullText: ""),
                                              target: RelationalObjectRef(database: database, schema: "", name: "owners"), method: .bulkLoad)
                let report = try await job.run(session: session)
                #expect(report.documents == 2 && report.notes.first?.hasPrefix("2 rows went in as INSERT statements: the connection doesn’t let imports send local files") == true,
                        "\(report.notes)")
            }
            await session.disconnect()
        }
    }

    @Test("Rows going into a table without transactions (MyISAM) go in once each, the bad ones reported: catches the rows before a bad one inserted again",
          arguments: MySQLLive.Server.allCases)
    func engineWithoutTransactions(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("transfer_myisam", on: server) { session, database in
            try await LiveMySQLTransfer.run(["CREATE TABLE visits (id INT AUTO_INCREMENT PRIMARY KEY, code CHAR(2) NULL UNIQUE, note VARCHAR(5) NULL) ENGINE=MyISAM"], in: database,
                                            session: session)
            let visits = RelationalObjectRef(database: database, schema: "", name: "visits")
            try await RelationalTransferTest.withFolder { folder in
                let file = try RelationalTransferTest.file("visits.csv", "code,note\naa,one\nbb,two\naa,again\ncc,muchtoolong\ndd,four\n", in: folder)
                for method in RelationalImportMethod.allCases {
                    let job = RelationalImportJob(file: file, format: .csv(delimiter: ",", hasHeader: true, nullText: ""), target: visits, method: method, truncatesFirst: true)
                    let report = try await job.run(session: session)
                    #expect(report.documents == 3 && report.issues.map(\.location) == ["row 4", "row 5"], "\(report.issues)")
                    let codes = try await LiveMySQLTransfer.query("SELECT code FROM visits ORDER BY code", in: database, session: session).map { $0[0] ?? "" }
                    #expect(codes == ["aa", "bb", "dd"])
                    #expect(report.notes.first?.contains("storage engine, MyISAM, has no transactions") == true, "\(report.notes)")
                }
            }
        }
    }

    @Test("An import that ends part way after emptying its table leaves the rows that were there: catches a table lost to an import that didn’t finish",
          arguments: MySQLLive.Server.allCases)
    func emptiedTableComesBack(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("transfer_emptied", on: server) { session, database in
            try await LiveMySQLTransfer.run([Self.owners, "INSERT INTO owners VALUES (1, 'Ann'), (2, 'Bob')"], in: database, session: session)
            let owners = RelationalObjectRef(database: database, schema: "", name: "owners")
            try await RelationalTransferTest.withFolder { folder in
                let rows = 40_000
                let file = try RelationalTransferTest.file("owners.csv", "id,name\n" + (1...rows).map { "\($0),n\($0)\n" }.joined(), in: folder)
                let job = RelationalImportJob(file: file, format: .csv(delimiter: ",", hasHeader: true, nullText: ""), target: owners, truncatesFirst: true, batchSize: 500)
                let started = LockedValue<Task<TransferReport, any Error>?>(nil)
                let running = Task {
                    // Cancelled once rows are going in.
                    try await job.run(session: session, progress: { progress in if progress.documents > 0 { started.value?.cancel() } })
                }
                started.set(running)
                if let report = try? await running.value {
                    // Too quick to cancel: every row went in.
                    #expect(report.documents == rows)
                    return
                }
                let names = try await LiveMySQLTransfer.query("SELECT name FROM owners ORDER BY id", in: database, session: session).map { $0[0] ?? "" }
                #expect(names == ["Ann", "Bob"])
            }
        }
    }
}
