import Foundation
import Testing
@testable import PuggleDBKit

/// Several files imported into SQL tables at once, through any relational session.
@Suite("Relational imports of several files", .timeLimit(.minutes(1)))
struct RelationalImportManyTests {
    @Test("Files going into one new table: the first makes it, once, and the others add their rows after it has: catches a second CREATE TABLE failing its file")
    func sharedNewTable() async throws {
        let imported = RelationalObjectRef(database: "shop", schema: "dbo", name: "imported")
        let table = RelationalTableDetails(object: RelationalObject(ref: imported, kind: .table), columns: [
            RelationalTransferTest.column("id", RelationalTestTypes.int, position: 1),
            RelationalTransferTest.column("name", RelationalColumnType(name: "nvarchar(10)", category: .text), position: 2),
        ])
        let dialect = TransferTestDialect()
        let catalog = dialect.tables
        let session = RelationalTransferTest.session(dialect: dialect) { sql, _ in
            if sql.hasPrefix("CREATE TABLE") { catalog.add(table) }
            guard sql.hasSuffix("WHERE 1 = 0") else { return nil }
            return Scripted.resultSet(["id", "name"], [], types: [RelationalTestTypes.int, RelationalColumnType(name: "nvarchar(10)", category: .text)])
        }
        let report = try await RelationalTransferTest.withFolder { folder in
            let jobs = try [("people-1.csv", "id,name\n1,Ann\n2,Bob\n"), ("people-2.csv", "id,name\n3,Cy\n4,Di\n")].map { name, text in
                (name: name, job: RelationalImportJob(file: try RelationalTransferTest.file(name, text, in: folder), format: .csv(delimiter: "", hasHeader: true, nullText: ""),
                                                      target: imported, createsTable: true,
                                                      createColumns: [.init(name: "id", type: "int"), .init(name: "name", type: "nvarchar(10)")],
                                                      mapping: ["id", "name"], truncatesFirst: false))
            }
            return try await RelationalImportJob.run(jobs, session: session, concurrency: ImportConcurrency(maxRunning: 4, byteBudget: 1 << 30))
        }
        #expect(report.documents == 4 && report.failed == 0, "\(report.issues)")
        #expect(report.parts.map(\.problem) == [nil, nil])
        let statements = RelationalTransferTest.statements(session)
        #expect(statements.filter { $0.hasPrefix("CREATE TABLE") }.count == 1)
        let created = try #require(statements.firstIndex { $0.hasPrefix("CREATE TABLE") })
        let second = try #require(statements.firstIndex { $0.contains("N'Cy'") })
        #expect(created < second)
    }

    @Test("Files going into one new table whose name they write two ways, differing only in how an accent is written, take it for one table on SQL Server, whose usual collation does: catches each file making it")
    func sharedNewTableWrittenTwoWays() async throws {
        let composed = RelationalObjectRef(database: "shop", schema: "dbo", name: "caf\u{E9}")
        let decomposed = RelationalObjectRef(database: "shop", schema: "dbo", name: "cafe" + "\u{301}")
        let table = RelationalTableDetails(object: RelationalObject(ref: composed, kind: .table), columns: [
            RelationalTransferTest.column("id", RelationalTestTypes.int, position: 1),
            RelationalTransferTest.column("name", RelationalColumnType(name: "nvarchar(10)", category: .text), position: 2),
        ])
        let dialect = TransferTestDialect()
        let catalog = dialect.tables
        let session = RelationalTransferTest.session(dialect: dialect) { sql, _ in
            if sql.hasPrefix("CREATE TABLE") { catalog.add(table) }
            guard sql.hasSuffix("WHERE 1 = 0") else { return nil }
            return Scripted.resultSet(["id", "name"], [], types: [RelationalTestTypes.int, RelationalColumnType(name: "nvarchar(10)", category: .text)])
        }
        let report = try await RelationalTransferTest.withFolder { folder in
            let jobs = try [("people-1.csv", "id,name\n1,Ann\n2,Bob\n", composed), ("people-2.csv", "id,name\n3,Cy\n4,Di\n", decomposed)].map { name, text, target in
                (name: name, job: RelationalImportJob(file: try RelationalTransferTest.file(name, text, in: folder), format: .csv(delimiter: "", hasHeader: true, nullText: ""),
                                                      target: target, createsTable: true,
                                                      createColumns: [.init(name: "id", type: "int"), .init(name: "name", type: "nvarchar(10)")],
                                                      mapping: ["id", "name"], truncatesFirst: false))
            }
            return try await RelationalImportJob.run(jobs, session: session, concurrency: ImportConcurrency(maxRunning: 4, byteBudget: 1 << 30))
        }
        #expect(report.documents == 4 && report.failed == 0, "\(report.issues)")
        #expect(RelationalTransferTest.statements(session).filter { $0.hasPrefix("CREATE TABLE") }.count == 1)
    }

    @Test("Files making new tables share one only when the server takes their names for one, the later ones going into it as the first names it: SQL Server’s usual collation takes two ways of writing an accent, and capitals, for one, a binary one neither; MySQL keeps the ways of writing an accent apart, and capitals unless lower_case_table_names folds them; PostgreSQL tells them apart scalar by scalar. Files going into tables that are there keep them as named, as the catalog listed each: catches MySQL’s two tables made one, SQL Server’s one table made twice, or orders’ rows put into Orders in a case-sensitive database on a server that isn’t")
    func sharingTables() {
        let composed = RelationalObjectRef(database: "shop", schema: "dbo", name: "caf\u{E9}")
        let decomposed = RelationalObjectRef(database: "shop", schema: "dbo", name: "cafe\u{301}")
        let capitals = RelationalObjectRef(database: "shop", schema: "dbo", name: "CAF\u{C9}")
        func files(_ tables: [RelationalObjectRef], makingThem: Bool) -> [(name: String, job: RelationalImportJob)] {
            tables.map { table in
                (name: table.name + ".csv", job: RelationalImportJob(file: URL(fileURLWithPath: "/" + table.name + ".csv"), format: .json, target: table,
                                                                     createsTable: makingThem))
            }
        }
        let jobs = files([composed, decomposed, capitals], makingThem: true)
        func shared(_ kind: DatabaseKind, _ dialect: (any RelationalDialect)?) -> [RelationalObjectRef] {
            RelationalImportJob.sharingTables(jobs, kind: kind, dialect: dialect).map(\.job.target)
        }
        #expect(shared(.sqlServer, nil) == [composed, composed, composed])
        #expect(shared(.sqlServer, SQLServerDialect(server: SQLServerServerInfo(collation: "Latin1_General_100_BIN2"))) == [composed, decomposed, capitals])
        #expect(shared(.mySQL, MySQLDialect(server: MySQLServerInfo(versionString: "8.0.42"))) == [composed, decomposed, capitals])
        #expect(shared(.mySQL, MySQLDialect(server: MySQLServerInfo(versionString: "8.0.42", lowerCaseTableNames: 1))) == [composed, decomposed, composed])
        #expect(shared(.postgreSQL, nil) == [composed, decomposed, capitals])
        // Each file keeps its own name and settings; only its table is the first one’s.
        #expect(RelationalImportJob.sharingTables(jobs, kind: .sqlServer, dialect: nil).map(\.name) == jobs.map(\.name))
        // Tables that are there keep their names as written, though the server’s collation takes them for one: their
        // database’s own may not, and the catalog listed each. A file making its table never shares one that’s there.
        let there = ["Orders", "orders"].map { RelationalObjectRef(database: "shop", schema: "dbo", name: $0) }
        let usual = SQLServerDialect(server: SQLServerServerInfo(collation: "SQL_Latin1_General_CP1_CI_AS"))
        let kept = [files(there, makingThem: false), files([there[0]], makingThem: false) + files([there[1]], makingThem: true),
                    files([there[0]], makingThem: true) + files([there[1]], makingThem: false)]
            .map { RelationalImportJob.sharingTables($0, kind: .sqlServer, dialect: usual).map(\.job.target) }
        #expect(kept.allSatisfy { $0 == there }, "\(kept)")
    }
}
