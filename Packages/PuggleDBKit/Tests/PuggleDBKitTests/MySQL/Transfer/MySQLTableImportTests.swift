import Foundation
import Testing
@testable import PuggleDBKit

/// The shared import on MySQL: MySQL’s types for a file’s columns, and a guessed column widened part way, which MySQL
/// commits for.
@Suite("MySQL imports", .timeLimit(.minutes(1)))
struct MySQLTableImportTests {
    @Test("An import’s preview names MySQL’s types for the file’s columns: catches T-SQL or standard names offered for a MySQL table")
    func previewTypes() throws {
        try RelationalTransferTest.withFolderSync { folder in
            let file = try RelationalTransferTest.file("people.csv", "id,name,joined,score,ok,doc\n1,Ann,2026-12-01 10:00:00.5,1.25,true,\"{\"\"a\"\": 1}\"\n", in: folder)
            let preview = try RelationalImportJob.preview(of: file, format: .csv(delimiter: ",", hasHeader: true, nullText: ""), dialect: MySQLDialect(server: nil))
            #expect(preview.columns.map(\.guessedType) == ["int", "varchar(50)", "datetime(1)", "decimal(3,2)", "tinyint(1)", "json"])
        }
    }

    @Test("A guessed column widened part way through a long file (an ALTER TABLE, which MySQL commits for) leaves the rest of the import in a transaction, and a later bad row is reported, not taken for a lost transaction: catches an import that stops claiming nothing was kept")
    func widenedColumn() async throws {
        try await RelationalTransferTest.withFolder { folder in
            var text = "id,name\n"
            for id in 1...RelationalImportJob.scanLimit { text += "\(id),n\(id)\n" }
            text += "\(RelationalImportJob.scanLimit + 1),\(String(repeating: "w", count: 60))\n\(RelationalImportJob.scanLimit + 2),bad\n"
            let file = try RelationalTransferTest.file("names.csv", text, in: folder)
            let session = ScriptedMySQLTransferSession(dialect: MySQLTransferTestDialect()) { sql, _, _ in
                if sql.hasPrefix("INSERT INTO"), sql.contains("'bad'") { return [.message(MySQLTransferTest.error("Duplicate entry 'bad' for key 'names.name'"))] }
                if sql.hasPrefix("INSERT INTO") { return [Scripted.affected(sql.components(separatedBy: "), (").count)] }
                return [Scripted.affected(0)]
            }
            let target = RelationalObjectRef(database: "shop", schema: "", name: "names")
            let report = try await RelationalImportJob(file: file, format: .csv(delimiter: ",", hasHeader: true, nullText: ""), target: target, createsTable: true)
                .run(session: session)
            #expect(report.documents == RelationalImportJob.scanLimit + 1 && report.failed == 1)
            #expect(report.issues == [TransferIssue(location: "row 10,003", message: "Duplicate entry 'bad' for key 'names.name'")])
            let sent = session.dedicatedSQL
            let alter = try #require(sent.firstIndex { $0.hasPrefix("ALTER TABLE `shop`.`names` MODIFY `name` varchar(100)") })
            #expect(sent[alter + 1] == "START TRANSACTION" && sent.last == "COMMIT")
        }
    }
}

extension RelationalTransferTest {
    /// A folder of its own for one test that doesn’t wait, removed afterwards.
    static func withFolderSync<T>(_ body: (URL) throws -> T) throws -> T {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("puggledb-transfer-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        return try body(folder)
    }
}
