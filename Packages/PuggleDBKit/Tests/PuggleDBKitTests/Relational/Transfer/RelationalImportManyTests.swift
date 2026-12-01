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
}
