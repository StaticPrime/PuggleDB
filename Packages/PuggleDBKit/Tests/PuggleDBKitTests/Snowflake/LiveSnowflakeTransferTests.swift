import Foundation
import Testing
@testable import PuggleDBKit

/// Imports, exports, copies between databases and a dump restored, against the local Snowflake stand-in.
@Suite("Live: Snowflake transfers", .enabled(if: SnowflakeLive.isAvailable), .serialized, .timeLimit(.minutes(5)))
struct LiveSnowflakeTransferTests {
    static let database = "LIVE_SF_TRANSFER"
    static let copies = "LIVE_SF_TRANSFER_COPY"
    static let orders = RelationalObjectRef(database: database, schema: "S", name: "ORDERS")
    static let imported = RelationalObjectRef(database: database, schema: "S", name: "IMPORTED")
    static let dumped = RelationalObjectRef(database: database, schema: "S", name: "DUMPED")
    static let columns = "(ID NUMBER(38,0) NOT NULL PRIMARY KEY, NAME VARCHAR(100), TOTAL NUMBER(10,2), PLACED DATE, PAID BOOLEAN)"
    static let rows = "(1, 'One', 10.5, '2024-01-31', TRUE), (2, 'it''s two', NULL, NULL, FALSE), (3, NULL, 0, '2024-03-01', NULL)"
    static let select = "SELECT ID, NAME, TOTAL, PLACED, PAID FROM %@ ORDER BY ID"

    /// A session in the database, with the tables made (once per run: the stand-in keeps them until it stops). The
    /// stand-in describes a table only in the session's database, so they're made from a session without one first.
    static func session() async throws -> any SnowflakeSession {
        let maker = try await SnowflakeConnector().open(SnowflakeLive.profile(), secrets: SnowflakeLive.secrets)
        do {
            if !SnowflakeLive.hasDatabase(copies, in: try await maker.query("SHOW DATABASES LIKE '\(copies)'", in: "")) {
                for statement in [
                    "CREATE DATABASE \(database)", "CREATE SCHEMA \(database).S", "CREATE DATABASE \(copies)", "CREATE SCHEMA \(copies).S",
                    "CREATE TABLE \(database).S.ORDERS \(columns)", "INSERT INTO \(database).S.ORDERS VALUES \(rows)",
                    "CREATE TABLE \(database).S.IMPORTED \(columns)", "CREATE TABLE \(database).S.DUMPED \(columns)",
                ] {
                    _ = try await maker.execute(statement, in: "")
                }
            }
        } catch {
            await maker.disconnect()
            throw error
        }
        await maker.disconnect()
        return try await SnowflakeConnector().open(SnowflakeLive.profile(database: database), secrets: SnowflakeLive.secrets)
    }

    static func run(_ session: any RelationalSession, _ statements: [String]) async throws {
        for statement in statements { _ = try await session.execute(statement, in: database) }
    }

    static func rows(_ ref: RelationalObjectRef, _ session: any RelationalSession) async throws -> [RelationalRow] {
        try await session.query(String(format: select, SnowflakeNames.qualified(ref)), in: database).rows
    }

    static func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LiveSnowflakeTransfer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test("A CSV file goes into a table with array binding, every value as the column keeps it")
    func importing() async throws {
        let session = try await Self.session()
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            let file = folder.appendingPathComponent("orders.csv")
            try "ID,NAME,TOTAL,PLACED,PAID\n1,One,10.50,2024-01-31,true\n2,it's two,,,false\n3,,0,2024-03-01,\n".write(to: file, atomically: true, encoding: .utf8)
            let job = RelationalImportJob(file: file, format: .csv(delimiter: ",", hasHeader: true, nullText: ""), target: Self.imported, method: .bulkLoad)
            let report = try await job.run(session: session)
            #expect(report.documents == 3 && report.failed == 0, "\(report.issues.map(\.message))")
            #expect(try await Self.rows(Self.imported, session) == (try await Self.rows(Self.orders, session)))
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }

    @Test("A table exports as CSV in canonical text")
    func exporting() async throws {
        let session = try await Self.session()
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            let file = folder.appendingPathComponent("orders.csv")
            let query = RelationalTableQuery(object: Self.orders, orderBy: "ID", columns: ["ID", "NAME", "TOTAL", "PLACED", "PAID"])
            let report = try await RelationalExportJob(source: .object(Self.orders, query), format: .csv(CSVExportOptions()), destination: .file(file))
                .run(session: session)
            #expect(report.documents == 3)
            let lines = try String(contentsOf: file, encoding: .utf8).split(whereSeparator: \.isNewline).map(String.init)
            #expect(lines == ["ID,NAME,TOTAL,PLACED,PAID", "1,One,10.50,2024-01-31,true", "2,it's two,,,false", "3,,0.00,2024-03-01,"])
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }

    @Test("Tables copy into another database: in one session inside the account, and from a second session")
    func copying() async throws {
        let session = try await Self.session()
        let second = try await SnowflakeConnector().open(SnowflakeLive.profile(database: Self.database), secrets: SnowflakeLive.secrets)
        do {
            let copied = RelationalObjectRef(database: Self.copies, schema: "S", name: "ORDERS")
            let report = try await RelationalTableCopy(sources: [Self.orders], targetDatabase: Self.copies, targetSchema: "S", existing: .replace)
                .run(from: session, to: session)
            #expect(report.documents == 3 && report.issues.isEmpty, "\(report.issues.map(\.message))")
            #expect(try await Self.rows(copied, session) == (try await Self.rows(Self.orders, session)))

            let renamed = RelationalObjectRef(database: Self.copies, schema: "S", name: "FROM_SECOND")
            let other = try await RelationalTableCopy(sources: [Self.orders], targetDatabase: Self.copies, targetSchema: "S", renames: [Self.orders: renamed.name],
                                                      existing: .replace).run(from: second, to: session)
            #expect(other.documents == 3 && other.issues.isEmpty, "\(other.issues.map(\.message))")
            #expect(try await Self.rows(renamed, session) == (try await Self.rows(Self.orders, session)))
        } catch {
            await second.disconnect()
            await session.disconnect()
            throw error
        }
        await second.disconnect()
        await session.disconnect()
    }

    @Test("A dump of a table's rows restores through the script runner")
    func dumpAndRestore() async throws {
        let session = try await Self.session()
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try await Self.run(session, ["DELETE FROM \(Self.database).S.DUMPED", "INSERT INTO \(Self.database).S.DUMPED VALUES \(Self.rows)"])
            let file = folder.appendingPathComponent("dumped.sql")
            let report = try await RelationalDumpJob(scope: .objects([Self.dumped]), options: RelationalScriptOptions(data: .dataOnly), file: file)
                .run(session: session)
            #expect(report.output == file && !report.wasStopped)
            #expect(try String(contentsOf: file, encoding: .utf8).contains("INSERT INTO \(Self.database).S.DUMPED"))
            try await Self.run(session, ["DELETE FROM \(Self.database).S.DUMPED"])
            let restored = try await RelationalScriptRunner(script: .file(file), database: Self.database).run(session: session)
            #expect(restored.failed == 0 && restored.issues.isEmpty, "\(restored.issues.map(\.message))")
            #expect(try await Self.rows(Self.dumped, session) == (try await Self.rows(Self.orders, session)))
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }
}
