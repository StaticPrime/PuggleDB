import Foundation
import Testing
@testable import PuggleDBKit

/// Backups and restores against real servers: a full and a log backup verified, read back from msdb and from the
/// files, planned and restored under a new name with its files moved, and as tasks. Every database and backup file is
/// `puggledb_t_…` and removed.
@Suite("Live: SQL Server backups", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct SQLServerBackupLiveTests {
    @Test("A backup verifies, reads back from msdb and its files, and restores as a copy to the latest point and to a moment before the last change: catches a plan the server refuses",
          arguments: [SQLServerLive.Server.sql2022, .sql2025])
    func roundTrip(_ server: SQLServerLive.Server) async throws {
        guard SQLServerLive.isAvailable(server) else { return }
        try await SQLServerLive.withScratchDatabase("backup", on: server) { session, database in
            let copy = database + "_copy"
            var files: [String] = []
            do {
                _ = try await session.execute("ALTER DATABASE \(AdminDataSQL.name(database)) SET RECOVERY FULL;", in: "master")
                _ = try await session.execute("CREATE TABLE dbo.t (id int PRIMARY KEY); INSERT dbo.t VALUES (1), (2);", in: database)
                let clock = try await SQLServerServerClock.read(session: session)
                let folders = try await SQLServerServerFiles.folders(session: session)
                let facts = try await SQLServerBackup.facts(for: database, session: session)
                #expect(facts.recoveryModel == "FULL" && !facts.hasLogChain)
                let full = SQLServerBackupDevice(kind: .disk, path: SQLServerServerPath.join(folders.backup, database + "_full.bak", style: folders.style))
                files.append(full.path)
                let progress = LockedValue<[Int]>([])
                let result = try await SQLServerBackup.run(SQLServerBackupOptions(database: database, destinations: [full], checksum: true, media: .overwrite),
                                                           session: session) { step in progress.withLock { $0.append(step.percent) } }
                #expect(result.isVerified == true && (result.pages ?? 0) > 0 && progress.value.last == 100)
                _ = try await session.execute("INSERT dbo.t VALUES (3);", in: database)
                try await Task.sleep(for: .seconds(2))
                let beforeDelete = try await SQLServerServerClock.read(session: session).now
                try await Task.sleep(for: .seconds(2))
                _ = try await session.execute("DELETE dbo.t WHERE id = 1;", in: database)
                let log = SQLServerBackupDevice(kind: .disk, path: SQLServerServerPath.join(folders.backup, database + "_log.trn", style: folders.style))
                files.append(log.path)
                _ = try await SQLServerBackup.run(SQLServerBackupOptions(database: database, kind: .log, destinations: [log], media: .overwrite), session: session)

                let history = try await SQLServerBackupHistory.backups(of: database, clock: clock, session: session)
                #expect(history.map(\.type) == [.log, .full] && history.allSatisfy(\.isRestorable))
                let reading = try await SQLServerBackupHistory.read([full, log], clock: clock, session: session)
                #expect(reading.problems.isEmpty && reading.sets.map(\.type) == [.full, .log])
                let contents = try await SQLServerBackupHistory.files(of: reading.sets[0], session: session)
                #expect(contents.map(\.kind) == [.data, .log])

                let moves = SQLServerRestore.fileMoves(for: contents, sourceDatabase: database, targetDatabase: copy, folders: folders)
                #expect(moves.count == 2 && moves.allSatisfy { $0.path.contains(copy) })
                let latest = SQLServerRestorePlanner.plan(reading.sets, to: .latest, timeZone: clock.timeZone)
                #expect(latest.isRunnable && latest.steps.count == 2)
                let script = try SQLServerRestore.script(latest, options: SQLServerRestoreOptions(targetDatabase: copy, fileMoves: moves, checksum: true),
                                                         server: session.server, clock: clock)
                let restored = try await SQLServerRestore.run(script, session: session)
                #expect(restored.summary == "Restored \(copy) from 2 backups.")
                #expect(try await session.query("SELECT COUNT(*) AS n FROM dbo.t", in: copy).rows.first?.first == "2")
                let restores = try await SQLServerBackupHistory.restores(of: copy, clock: clock, session: session)
                #expect(restores.count == 2)

                let earlier = SQLServerRestorePlanner.plan(history, to: .time(beforeDelete), timeZone: clock.timeZone)
                #expect(earlier.isRunnable && earlier.steps.last?.stopAt != nil)
                let replace = try SQLServerRestore.script(earlier, options: SQLServerRestoreOptions(targetDatabase: copy, replaces: true, fileMoves: moves),
                                                          server: session.server, clock: clock)
                _ = try await SQLServerRestore.run(replace, session: session)
                #expect(try await session.query("SELECT COUNT(*) AS n FROM dbo.t", in: copy).rows.first?.first == "3")
                let last = try await SQLServerBackupHistory.lastBackups(clock: clock, session: session)
                #expect(last.first { $0.database == database }?.lastLog != nil)
            } catch {
                await AdminDataLive.dropDatabase(copy, session: session)
                await AdminDataLive.deleteBackupFiles(files, session: session)
                throw error
            }
            await AdminDataLive.dropDatabase(copy, session: session)
            await AdminDataLive.deleteBackupFiles(files, session: session)
            _ = try? await session.execute(SQLServerBackupHistory.deleteHistorySQL(of: database), in: "msdb")
        }
    }

    @Test("A backup task and a test-restore task run through the task runner: catches a task that names its file but never writes it")
    func tasks() async throws {
        try await SQLServerLive.withScratchDatabase("backuptask") { session, database in
            let id = TaskTest.id("live")
            let runner = TaskRunner(sessions: { throw TaskRunner.MissingConnection($0) }, relationalSessions: { _ in session })
            let folders = try await SQLServerServerFiles.folders(session: session)
            let template = database + "_{kind}_{date}_{time}.bak"
            let backup = await runner.run(TaskDefinition(name: "Backup", job: .sqlServerBackup(SQLServerBackupTask(connectionID: id, database: database,
                                                                                                                    fileNameTemplate: template, overwrites: true))),
                                          scheduled: false)
            let output = backup.output ?? ""
            #expect(backup.outcome == .succeeded && output.contains(folders.backup) && output.hasSuffix("The backup is valid."))
            let listing = try await SQLServerServerFiles.list(folders.backup, session: session)
            let written = listing.entries.filter { $0.name.hasPrefix(database + "_full_") }.map(\.path)
            #expect(written.count == 1)
            let copy = database + "_restored"
            let restore = await runner.run(TaskDefinition(name: "Test restore", job: .sqlServerRestore(SQLServerRestoreTask(
                connectionID: id, backupFiles: written, targetDatabase: copy, checksIntegrity: true, dropsAfterwards: true))), scheduled: false)
            #expect(restore.outcome == .succeeded && restore.output?.contains("DBCC CHECKDB found no problems") == true)
            #expect(try await session.query("SELECT DB_ID(N'\(copy)') AS id", in: "master").rows.first?.first == .some(nil))
            await AdminDataLive.dropDatabase(copy, session: session)
            await AdminDataLive.deleteBackupFiles(written, session: session)
            _ = try? await session.execute(SQLServerBackupHistory.deleteHistorySQL(of: database), in: "msdb")
        }
    }
}
