import Foundation
import Testing
@testable import PuggleDBKit

/// PUT against the local Snowflake stand-in, which answers with presigned URLs to storage of its own and keeps a file
/// that's already there. It has no GET, so downloads are tested with the scripted server and storage only.
@Suite("Live: Snowflake file transfers", .enabled(if: SnowflakeLive.isAvailable), .serialized, .timeLimit(.minutes(5)))
struct LiveSnowflakeFileTransferTests {
    static let database = "LIVE_SF_FILES"
    static let stage = RelationalObjectRef(database: database, schema: "S", name: "DROPS")

    /// A connection with the stage made again, empty.
    static func connect() async throws -> (any SnowflakeSession, any RelationalConnection) {
        let session = try await SnowflakeConnector().open(SnowflakeLive.profile(), secrets: SnowflakeLive.secrets)
        do {
            let connection = try await session.openSnowflakeConnection(to: "")
            for statement in ["CREATE DATABASE IF NOT EXISTS \(database)", "CREATE SCHEMA IF NOT EXISTS \(database).S",
                              "CREATE OR REPLACE STAGE \(SnowflakeNames.qualified(stage))"] {
                let events = try await SnowflakeLive.events(connection, statement)
                #expect(SnowflakeLive.errors(events).isEmpty, "\(statement): \(SnowflakeLive.errors(events))")
            }
            return (session, connection)
        } catch {
            await session.disconnect()
            throw error
        }
    }

    static func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LiveSnowflakeFiles-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// The names LIST gives for the stage.
    static func listed(_ connection: any RelationalConnection) async throws -> [String] {
        let events = try await SnowflakeLive.events(connection, "LIST @\(SnowflakeNames.qualified(stage))")
        #expect(SnowflakeLive.errors(events).isEmpty)
        return SnowflakeLive.rows(events).compactMap { $0.first ?? nil }.sorted()
    }

    @Test("A console's PUT gzips a file into the stage, and PUT again without OVERWRITE keeps the stage's copy")
    func put() async throws {
        let (session, connection) = try await Self.connect()
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            let file = folder.appendingPathComponent("orders.csv")
            let text = "ID,NAME\n" + (1...400).map { "\($0),Order number \($0)\n" }.joined()
            try text.write(to: file, atomically: true, encoding: .utf8)
            let progress = LockedValue<[SnowflakeFileTransferProgress]>([])
            let job = SnowflakeFileTransferJob(uploads: [file]) { event in progress.withLock { $0.append(event) } }
            let sql = "PUT 'file://\(file.path)' @\(SnowflakeNames.qualified(Self.stage))"

            var events = try await SnowflakeFileTransferJob.$current.withValue(job) { try await SnowflakeLive.events(connection, sql) }
            #expect(SnowflakeLive.errors(events).isEmpty, "\(SnowflakeLive.errors(events))")
            guard case .columns(let columns) = events.first else {
                Issue.record("No columns: \(events)")
                return
            }
            #expect(columns.map(\.name) == SnowflakeFileResults.uploadColumns)
            var rows = SnowflakeLive.rows(events)
            #expect(rows.count == 1)
            if let row = rows.first {
                #expect(row[0] == "orders.csv")
                #expect(row[1] == "orders.csv.gz")
                #expect(row[2] == String(text.utf8.count))
                #expect(Int(row[3] ?? "") ?? 0 > 0 && Int(row[3] ?? "") ?? 0 < text.utf8.count)
                #expect(Array(row[4...]) == ["NONE", "GZIP", SnowflakeFileResults.uploaded, ""])
            }
            #expect(progress.value.last?.status == SnowflakeFileResults.uploaded)
            #expect(try await Self.listed(connection) == ["drops/orders.csv.gz"])

            events = try await SnowflakeFileTransferJob.$current.withValue(job) { try await SnowflakeLive.events(connection, sql) }
            #expect(SnowflakeLive.errors(events).isEmpty)
            rows = SnowflakeLive.rows(events)
            #expect(rows.map { $0[6] } == [SnowflakeFileResults.skipped])
            #expect(try await Self.listed(connection) == ["drops/orders.csv.gz"])
        } catch {
            await connection.close()
            await session.disconnect()
            throw error
        }
        await connection.close()
        await session.disconnect()
    }

    @Test("Upload Files… sends each file with a PUT of its own into the stage's folder, gzipping only what isn't")
    func uploadFiles() async throws {
        let (session, connection) = try await Self.connect()
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            let plain = folder.appendingPathComponent("notes.txt")
            try "plain text\n".write(to: plain, atomically: true, encoding: .utf8)
            let zipped = folder.appendingPathComponent("events.json.gz")
            let (size, _) = try SnowflakeGzipWriter.gzip(plain, to: zipped) { _ in }
            #expect(size > 0)
            let into = SnowflakeStageLocation(.named(Self.stage), path: "in/")
            let report = await SnowflakeFileTransfers.upload([SnowflakeFileUpload(file: plain, folder: into), SnowflakeFileUpload(file: zipped, folder: into)],
                                                                 on: connection) { _ in }
            #expect(report.errors.isEmpty, "\(report.errors)")
            #expect(report.count(of: SnowflakeFileResults.uploaded) == 2)
            #expect(report.rows.map { [$0[0], $0[1], $0[4], $0[5]] } == [["notes.txt", "notes.txt.gz", "NONE", "GZIP"],
                                                                       ["events.json.gz", "events.json.gz", "GZIP", "GZIP"]])
            #expect(try await Self.listed(connection) == ["drops/in/events.json.gz", "drops/in/notes.txt.gz"])
        } catch {
            await connection.close()
            await session.disconnect()
            throw error
        }
        await connection.close()
        await session.disconnect()
    }
}
