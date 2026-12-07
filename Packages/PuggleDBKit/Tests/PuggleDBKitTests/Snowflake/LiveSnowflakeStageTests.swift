import Foundation
import Testing
@testable import PuggleDBKit

/// Stages against the local Snowflake stand-in: CREATE STAGE as the stage form writes it, SHOW STAGES read back, and
/// LIST and COPY as the stand-in answers them.
@Suite("Live: Snowflake stages", .enabled(if: SnowflakeLive.isAvailable), .serialized, .timeLimit(.minutes(5)))
struct LiveSnowflakeStageTests {
    static let database = "LIVE_SF_STAGES"
    static let stage = RelationalObjectRef(database: database, schema: "PUBLIC", name: "RAW")

    /// A session in the database, made with its schema and a table once per run (the stand-in keeps them until it stops).
    static func session() async throws -> any SnowflakeSession {
        let setup = try await SnowflakeConnector().open(SnowflakeLive.profile(), secrets: SnowflakeLive.secrets)
        let connection = try await setup.openSnowflakeConnection(to: "")
        do {
            if try await connection.query("SHOW DATABASES LIKE '\(database)'").rows.isEmpty {
                for statement in ["CREATE DATABASE \(database)", "CREATE SCHEMA IF NOT EXISTS \(database).PUBLIC",
                                  "CREATE TABLE \(database).PUBLIC.ORDERS (ID NUMBER(38,0), NOTE VARCHAR)"] {
                    let events = try await SnowflakeLive.events(connection, statement)
                    #expect(SnowflakeLive.errors(events).isEmpty, "\(statement): \(SnowflakeLive.errors(events).map(\.message))")
                }
            }
        } catch {
            await connection.close()
            await setup.disconnect()
            throw error
        }
        await connection.close()
        await setup.disconnect()
        return try await SnowflakeConnector().open(SnowflakeLive.profile(database: database), secrets: SnowflakeLive.secrets)
    }

    @Test("A stage made with the stage form's CREATE STAGE is listed by SHOW STAGES with its comment")
    func createAndShow() async throws {
        let session = try await Self.session()
        do {
            var draft = SnowflakeStageDraft(ref: Self.stage)
            draft.comment = "Live stage"
            if try await SnowflakeStages.info(Self.stage, session: session) == nil {
                _ = try await session.execute(draft.createSQL, parameters: [], in: Self.database, options: RelationalExecuteOptions())
            }
            let stages = try await SnowflakeStages.stages(inDatabase: Self.database, schema: "PUBLIC", session: session)
            let made = try #require(stages.first { $0.ref.name == "RAW" })
            #expect(!made.isExternal && made.url.isEmpty && made.ref == Self.stage)
            #expect(try await SnowflakeStages.info(Self.stage, session: session)?.ref == Self.stage)
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }

    @Test("LIST reads a named stage's files (none here), and a COPY of an empty folder goes and reads as nothing copied")
    func listAndCopy() async throws {
        let session = try await Self.session()
        do {
            if try await SnowflakeStages.info(Self.stage, session: session) == nil {
                _ = try await session.execute(SnowflakeStageDraft(ref: Self.stage).createSQL, parameters: [], in: Self.database, options: RelationalExecuteOptions())
            }
            // The stand-in keeps no files, has no user stage (`LIST @~` fails there) and takes no PATTERN: a named stage, whole.
            let (files, isPartial) = try await SnowflakeStageFiles.list(.named(Self.stage), url: nil, pattern: "", session: session,
                                                                        database: Self.database)
            #expect(files.isEmpty && !isPartial)
            let copy = SnowflakeCopyIntoTable(table: RelationalObjectRef(database: Self.database, schema: "PUBLIC", name: "ORDERS"),
                                              source: SnowflakeStageLocation.named(Self.stage).at("none/"))
            let result = try await session.query(copy.sql, in: Self.database)
            let read = SnowflakeCopyResult(columns: result.columns.map(\.name), rows: result.rows)
            #expect(read.files.isEmpty && read.errors.isEmpty && (read.kind == .message || read.kind == .load), "\(read.kind) \(read.summary)")
        } catch {
            await session.disconnect()
            throw error
        }
        await session.disconnect()
    }
}
