import Foundation
import Testing
@testable import PuggleDBKit

/// A database’s details: its defaults, counts and sizes, by what the server’s version has.
@Suite("MySQL database details", .timeLimit(.minutes(1)))
struct MySQLDatabaseDetailsTests {
    private typealias Fake = MySQLCatalogFake

    private static let row: [String: String?] = [
        "character_set": "utf8mb4", "collation": "utf8mb4_0900_ai_ci", "encryption": "NO", "options": "READ ONLY=1", "table_count": "6", "view_count": "2",
        "procedure_count": "1", "function_count": "2", "trigger_count": "1", "event_count": "3", "data_length": "114688", "index_length": "98304",
    ]

    @Test("One query reads a database’s defaults, counts, sizes and read-only flag: catches views counted as tables, or a read-only database shown writable")
    func reads() async throws {
        let session = Fake.session(rules: [.init("FROM information_schema.SCHEMATA AS s", Fake.table([Self.row]))])
        let details = try await MySQLCatalogReader(server: Fake.mysql80).databaseDetails("it's", session: session)
        #expect(details.info.characterSet == "utf8mb4" && details.info.collation == "utf8mb4_0900_ai_ci" && details.info.encryption == "NO" && !details.info.isSystem)
        #expect(details.isReadOnly == true && details.tables == 6 && details.views == 2 && details.procedures == 1 && details.functions == 2)
        #expect(details.triggers == 1 && details.events == 3 && details.dataLength == 114_688 && details.indexLength == 98_304)
        #expect(session.sentSQL.count == 1 && session.sentSQL[0].contains("'it''s'") && session.calls[0].database.isEmpty)
    }

    @Test("Servers before 8.0.22 have no read-only databases, and before 8.0.16 no encryption by default: catches a query they refuse")
    func olderServers() async throws {
        var row = Self.row
        row["options"] = .some(nil)
        let session = Fake.session(rules: [.init("FROM information_schema.SCHEMATA AS s", Fake.table([row]))])
        let details = try await MySQLCatalogReader(server: Fake.server("8.0.15")).databaseDetails("shop", session: session)
        #expect(details.isReadOnly == nil && !session.sentSQL[0].contains("SCHEMATA_EXTENSIONS") && !session.sentSQL[0].contains("DEFAULT_ENCRYPTION"))
        _ = try await MySQLCatalogReader(server: Fake.mysql84).databaseDetails("shop", session: session)
        #expect(session.sentSQL[1].contains("SCHEMATA_EXTENSIONS") && session.sentSQL[1].contains("DEFAULT_ENCRYPTION"))
    }

    @Test("A database that’s gone says so with MySQL’s number: catches an empty database shown for one that was dropped")
    func missing() async throws {
        let session = Fake.session(rules: [.init("FROM information_schema.SCHEMATA AS s", Fake.rows(["character_set"], []))])
        await #expect(throws: RelationalStatementError.self) {
            _ = try await MySQLCatalogReader(server: Fake.mysql80).databaseDetails("gone", session: session)
        }
    }
}

/// A database’s details on every live server the run started.
@Suite("Live: MySQL database details", .enabled(if: MySQLLive.isAvailable), .inTurns, .timeLimit(.minutes(5)))
struct LiveMySQLDatabaseDetailsTests {
    @Test("A database’s defaults, counts and sizes read back, whether it’s read-only, and an index’s reads: catches a count from another database, or reads never counted",
          arguments: MySQLLive.Server.allCases)
    func readsBack(server: MySQLLive.Server) async throws {
        guard MySQLLive.isAvailable(server) else { return }
        try await MySQLLive.withScratchDatabase("dbdetails", on: server) { session, database in
            for statement in ["ALTER DATABASE CHARACTER SET latin1 COLLATE latin1_general_ci", "CREATE TABLE a (id INT PRIMARY KEY, name VARCHAR(20))",
                              "CREATE TABLE b (id INT PRIMARY KEY)", "CREATE VIEW v AS SELECT id FROM a", "CREATE PROCEDURE p() SELECT 1",
                              "CREATE EVENT e ON SCHEDULE EVERY 1 DAY DISABLE DO SELECT 1"] {
                _ = try await session.execute(statement, in: database)
            }
            let reader = MySQLCatalogReader(server: session.server)
            let details = try await reader.databaseDetails(database, session: session)
            #expect(details.info.characterSet == "latin1" && details.info.collation == "latin1_general_ci")
            #expect(details.tables == 2 && details.views == 1 && details.procedures == 1 && details.functions == 0 && details.events == 1 && details.triggers == 0)
            #expect(details.isReadOnly == (session.server.isAtLeast(8, 0, 22) ? false : nil) && details.dataLength > 0)
            // An index’s reads, as the Performance Schema counts them, and its size.
            _ = try await session.execute("INSERT INTO a VALUES (1, 'x'), (2, 'y')", in: database)
            _ = try await session.query("SELECT name FROM a WHERE id = 1", in: database)
            let table = try await reader.mysqlDetails(of: RelationalObjectRef(database: database, schema: "", name: "a"), session: session)
            let primary = try #require(table.details.indexes.first { $0.isPrimary })
            #expect(primary.scans.map { $0 >= 1 } == (session.server.performanceSchema ? true : nil), "\(server): \(primary.scans.map(String.init) ?? "no reads")")
            let pugshop = try await reader.databaseDetails("pugshop", session: session)
            #expect(pugshop.tables == 6 && pugshop.views == 2 && pugshop.procedures == 1 && pugshop.functions == 2 && pugshop.triggers == 1 && pugshop.events == 1)
        }
    }
}
