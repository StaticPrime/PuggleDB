import Foundation
import Testing
@testable import PuggleDBKit

/// SQL Server Agent against a real server (the test servers run Agent): a `puggledb_t_…` job made, read, run, changed
/// and deleted, its history and step log, the other lists and the log, and backup and maintenance tasks scheduled on
/// the server. Every job made is removed.
@Suite("Live: SQL Server Agent", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct SQLServerAgentLiveTests {
    private static func job(named name: String, session: any SQLServerSession) async throws -> SQLServerAgentJob? {
        try await SQLServerAgent.jobs(session: session).first { $0.name == name }
    }

    private static func delete(_ names: [String], session: any SQLServerSession) async {
        for name in names where name.hasPrefix("puggledb_t_") {
            _ = try? await session.execute("IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = \(AdminDataSQL.literal(name))) EXEC msdb.dbo.sp_delete_job @job_name = \(AdminDataSQL.literal(name)), @delete_unused_schedule = 1;", in: "msdb")
        }
    }

    @Test("A job is made with its steps and schedule, runs, keeps its history and step log, changes and is deleted: catches a job made but never runnable", arguments: [SQLServerLive.Server.sql2022, .sql2025])
    func jobLife(_ server: SQLServerLive.Server) async throws {
        guard SQLServerLive.isAvailable(server) else { return }
        try await SQLServerLive.withScratchDatabase("agent", on: server) { session, database in
            let name = AdminDataLive.name("agent")
            do {
                let status = try await SQLServerAgent.status(session: session)
                #expect(status.problem == nil && status.isRunning == true && status.canOperateAllJobs)
                let schedule = SQLServerAgentSchedule(name: name, frequency: .weekly(every: 1, on: [.monday, .thursday]),
                                                      dailyFrequency: .once(at: SQLServerAgentTime(hour: 3)), startDate: SQLServerAgentDay(year: 2026, month: 11, day: 29))
                let draft = SQLServerAgentJobDraft(name: name, description: "Live check", steps: [
                    SQLServerAgentStep(id: 1, name: "Count", command: "SELECT COUNT(*) FROM sys.objects; PRINT 'counted';", database: database, onSuccess: .goToNextStep,
                                       flags: [.outputToStepHistory, .logToTable]),
                    SQLServerAgentStep(id: 2, name: "Done", command: "PRINT 'done';"),
                ], schedules: [schedule])
                try await SQLServerAgent.create(draft, session: session)
                let made = try #require(try await Self.job(named: name, session: session))
                #expect(made.isRunnable && made.isScheduled && made.stepCount == 2 && made.nextRun != nil)
                let details = try await SQLServerAgent.job(made.id, session: session)
                #expect(details.steps.map(\.name) == ["Count", "Done"] && details.steps[0].database == database && details.steps[0].onSuccess == .goToNextStep)
                #expect(details.schedules.count == 1 && details.schedules[0].frequency == schedule.frequency && details.schedules[0].dailyFrequency == schedule.dailyFrequency)
                try await SQLServerAgent.start(made.id, session: session)
                let finished = try await AdminDataLive.eventually(within: 60) {
                    try await SQLServerAgent.history(of: made.id, session: session).first.map { $0.outcome != .inProgress } ?? false
                }
                #expect(finished)
                let runs = try await SQLServerAgent.history(of: made.id, session: session)
                #expect(runs.first?.outcome == .succeeded && runs.first?.steps.map(\.stepID) == [1, 2])
                #expect(try await SQLServerAgent.stepLog(job: made.id, step: 1, session: session)?.contains("counted") == true)
                var changed = SQLServerAgentJobDraft(details)
                changed.description = "Changed"
                changed.steps.append(SQLServerAgentStep(id: 3, name: "Again", command: "PRINT 'again';"))
                changed.steps[1].onSuccess = .goToNextStep
                try await SQLServerAgent.save(changed, over: details, session: session)
                let after = try await SQLServerAgent.job(made.id, session: session)
                #expect(after.job.description == "Changed" && after.steps.map(\.name) == ["Count", "Done", "Again"])
                try await SQLServerAgent.setEnabled(made.id, false, session: session)
                #expect(try await Self.job(named: name, session: session)?.isEnabled == false)
                #expect(try await SQLServerAgent.schedules(session: session).contains { $0.name == name })
                #expect(try await SQLServerAgent.categories(session: session).contains("[Uncategorized (Local)]"))
                _ = try await SQLServerAgent.operators(session: session)
                #expect(try await !SQLServerAgent.log(session: session).isEmpty)
                #expect(try await SQLServerAgent.logArchives(session: session).first?.id == 0)
                try await SQLServerAgent.delete(made.id, session: session)
                #expect(try await Self.job(named: name, session: session) == nil)
            } catch {
                await Self.delete([name], session: session)
                throw error
            }
            await Self.delete([name], session: session)
        }
    }

    @Test("A backup task and a maintenance task scheduled on the server run as Agent jobs and succeed: catches a job step whose T-SQL fails every night")
    func taskJobs() async throws {
        try await SQLServerLive.withScratchDatabase("agenttasks") { session, database in
            let backupName = AdminDataLive.name("backupjob")
            let maintenanceName = AdminDataLive.name("maintjob")
            var written: [String] = []
            do {
                _ = try await session.execute("CREATE TABLE dbo.t (id int PRIMARY KEY, v nvarchar(100)); INSERT dbo.t VALUES (1, N'a');", in: database)
                let folders = try await SQLServerServerFiles.folders(session: session)
                let task = SQLServerBackupTask(connectionID: TaskTest.id("live"), database: database, fileNameTemplate: "\(database)_job_{date}_{time}.{extension}")
                try await SQLServerAgent.create(try SQLServerAgentTaskJobs.backupJob(task, name: backupName, schedules: [], folders: folders, server: session.server),
                                                session: session)
                let maintenance = SQLServerMaintenanceTask(connectionID: TaskTest.id("live"), databases: [database], minimumPageCount: 0, statisticsFullScan: true)
                try await SQLServerAgent.create(try SQLServerAgentTaskJobs.maintenanceJob(maintenance, name: maintenanceName, schedules: [], server: session.server),
                                                session: session)
                for name in [backupName, maintenanceName] {
                    let job = try #require(try await Self.job(named: name, session: session))
                    try await SQLServerAgent.start(job.id, session: session)
                    let done = try await AdminDataLive.eventually(within: 90) {
                        try await SQLServerAgent.history(of: job.id, session: session).first.map { $0.outcome != .inProgress } ?? false
                    }
                    let run = try await SQLServerAgent.history(of: job.id, session: session).first
                    #expect(done && run?.outcome == .succeeded, "\(name): \(run?.steps.map(\.message) ?? [])")
                }
                written = try await SQLServerServerFiles.list(folders.backup, session: session).entries.filter { $0.name.hasPrefix(database + "_job_") }.map(\.path)
                #expect(written.count == 1)
            } catch {
                await Self.delete([backupName, maintenanceName], session: session)
                await AdminDataLive.deleteBackupFiles(written, session: session)
                throw error
            }
            await Self.delete([backupName, maintenanceName], session: session)
            await AdminDataLive.deleteBackupFiles(written, session: session)
            _ = try? await session.execute(SQLServerBackupHistory.deleteHistorySQL(of: database), in: "msdb")
        }
    }
}
