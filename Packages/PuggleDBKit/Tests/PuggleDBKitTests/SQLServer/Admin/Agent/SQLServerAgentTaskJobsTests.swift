import Foundation
import Testing
@testable import PuggleDBKit

/// Backup and maintenance tasks made into SQL Server Agent jobs: file names made when the job runs, verification,
/// maintenance steps over each database, and what can’t be scheduled.
@Suite("SQL Server Agent task jobs", .timeLimit(.minutes(1)))
struct SQLServerAgentTaskJobsTests {
    private static let local = TaskTest.id("local")
    private static let folders = SQLServerServerFolders(style: .posix, data: "/var/opt/mssql/data", log: "/var/opt/mssql/data", backup: "/var/opt/mssql/backup")
    private static let daily = SQLServerAgentSchedule(name: "Nightly", frequency: .daily(every: 1), dailyFrequency: .once(at: SQLServerAgentTime(hour: 3)),
                                                      startDate: SQLServerAgentDay(year: 2026, month: 11, day: 29))

    @Test("A backup job’s step names its file from the template with the server’s clock when it runs, backs up to it and verifies it: catches every night’s backup written to one file")
    func backupJob() throws {
        let task = SQLServerBackupTask(connectionID: Self.local, database: "sh'op", kind: .full, compression: .compressed)
        let draft = try SQLServerAgentTaskJobs.backupJob(task, name: "Nightly backup", schedules: [Self.daily], folders: Self.folders, server: AdminDataTest.sql2022)
        #expect(draft.name == "Nightly backup" && draft.schedules == [Self.daily] && draft.steps.count == 1 && draft.problems.isEmpty)
        #expect(draft.description == "Made by PuggleDB from its task: Back up sh'op (full) to the server’s backup folder.")
        let sql = draft.steps[0].command
        #expect(sql.hasPrefix("DECLARE @now datetime2(0) = SYSDATETIME();\nDECLARE @name nvarchar(4000) = N'{database}_{kind}_{date}_{time}.bak';"))
        #expect(sql.contains("SET @name = REPLACE(@name, N'{database}', N'sh''op');") && sql.contains("SET @name = REPLACE(@name, N'{date}', CONVERT(char(10), @now, 23));"))
        #expect(sql.contains("SET @name = REPLACE(@name, N'{time}', REPLACE(CONVERT(char(8), @now, 108), N':', N'-'));"))
        #expect(sql.contains("DECLARE @path nvarchar(4000) = N'/var/opt/mssql/backup/' + @name;"))
        #expect(sql.contains("BACKUP DATABASE [sh'op] TO DISK = @path\n    WITH NOINIT, NAME = N'sh''op full backup', COMPRESSION, CHECKSUM, STATS = 10;"))
        #expect(sql.contains("bmf.physical_device_name = @path") && sql.contains("RESTORE VERIFYONLY FROM DISK = @path WITH FILE = @position, CHECKSUM;"))
        #expect(draft.steps[0].database == "master" && draft.steps[0].flags == .outputToStepHistory)
    }

    @Test("A backup job on Managed Instance backs up to a URL, and one that couldn’t run there is refused in a sentence: catches a job that fails every night")
    func backupJobPlatforms() throws {
        var task = SQLServerBackupTask(connectionID: Self.local, database: "shop", folder: "https://acct.blob.core.windows.net/backups", copyOnly: true, verify: false)
        let sql = try SQLServerAgentTaskJobs.backupStepSQL(task, folders: nil, server: AdminDataTest.managedInstance)
        #expect(sql.contains("DECLARE @path nvarchar(4000) = N'https://acct.blob.core.windows.net/backups/' + @name;") && sql.contains("TO URL = @path"))
        #expect(!sql.contains("VERIFYONLY"))
        task.copyOnly = false
        #expect(throws: SQLServerToolsError.self) { try SQLServerAgentTaskJobs.backupStepSQL(task, folders: nil, server: AdminDataTest.managedInstance) }
        #expect(throws: SQLServerToolsError.self) { try SQLServerAgentTaskJobs.backupStepSQL(task, folders: Self.folders, server: AdminDataTest.azure) }
        #expect(throws: SQLServerToolsError.self) { try SQLServerAgentTaskJobs.backupStepSQL(task, folders: Self.folders, server: AdminDataTest.express) }
    }

    @Test("A maintenance job has a step for each part chosen, in order, each over the task’s databases with failures noted and counted: catches a corrupt database that stops the rest unchecked")
    func maintenanceJob() throws {
        let task = SQLServerMaintenanceTask(connectionID: Self.local, databases: ["shop", "or'ders"], physicalOnly: true, reorganizeAbove: 10, rebuildAbove: 40,
                                            minimumPageCount: 500, rebuildsOnline: true, statisticsFullScan: true)
        let draft = try SQLServerAgentTaskJobs.maintenanceJob(task, name: "Maintenance", schedules: [Self.daily], server: AdminDataTest.sql2022)
        #expect(draft.steps.map(\.name) == ["Check integrity", "Maintain indexes", "Update statistics"] && draft.problems.isEmpty)
        #expect(draft.steps.map(\.onSuccess) == [.goToNextStep, .goToNextStep, .quitWithSuccess] && draft.steps.allSatisfy { $0.onFailure == .quitWithFailure })
        let integrity = draft.steps[0].command
        #expect(integrity.contains("INSERT @databases (name) VALUES (N'shop'), (N'or''ders');"))
        #expect(integrity.contains("SET @sql = N'USE ' + QUOTENAME(@db) + N';' + NCHAR(10) + N'DBCC CHECKDB WITH NO_INFOMSGS, ALL_ERRORMSGS, PHYSICAL_ONLY;';"))
        #expect(integrity.contains("RAISERROR(N'DBCC CHECKDB found problems in %d database(s): see the step’s output.', 16, 1, @failed);"))
        let indexes = draft.steps[1].command
        #expect(indexes.contains("MAX(ps.avg_fragmentation_in_percent) >= 40 THEN N'' REBUILD WITH (ONLINE = ON)''"))
        #expect(indexes.contains("HAVING SUM(ps.page_count) >= 500 AND MAX(ps.avg_fragmentation_in_percent) >= 10;"))
        #expect(draft.steps[2].command.contains("WITH FULLSCAN") && draft.description.hasPrefix("Made by PuggleDB from its task: Check integrity, maintain indexes and update statistics of 2 databases"))
    }

    @Test("Every user database is maintained when the task names none, read-only ones left out of index and statistics work, and rebuilds stay offline on Standard: catches ONLINE sent to an edition without it")
    func everyDatabase() throws {
        let task = SQLServerMaintenanceTask(connectionID: Self.local, checksIntegrity: true, maintainsIndexes: true, rebuildsOnline: true, updatesStatistics: true)
        let draft = try SQLServerAgentTaskJobs.maintenanceJob(task, name: "M", schedules: [], server: AdminDataTest.server(major: 16, edition: .standard))
        #expect(draft.steps[0].command.contains("WHERE database_id > 4 AND state = 0 AND source_database_id IS NULL;"))
        #expect(draft.steps[1].command.contains("AND source_database_id IS NULL AND is_read_only = 0;") && !draft.steps[1].command.contains("ONLINE"))
        #expect(draft.steps[2].command.contains("EXEC sys.sp_updatestats;"))
        let nothing = SQLServerMaintenanceTask(connectionID: Self.local, checksIntegrity: false, maintainsIndexes: false, updatesStatistics: false)
        #expect(throws: SQLServerToolsError.self) { try SQLServerAgentTaskJobs.maintenanceJob(nothing, name: "M", schedules: [], server: AdminDataTest.sql2022) }
    }

    @Test("A job’s URL keeps its folder and leaves out its file’s name, whatever joins the last slash: catches a job that writes into a blob named by the template twice")
    func joinedFolders() throws {
        for folder in ["https://acct.blob.core.windows.net/a" + SQLServerJoinedMarks.sign, "https://acct.blob.core.windows.net/" + SQLServerJoinedMarks.accent + "a"] {
            let task = SQLServerBackupTask(connectionID: Self.local, database: "shop", folder: folder, copyOnly: true, verify: false)
            let sql = try SQLServerAgentTaskJobs.backupStepSQL(task, folders: nil, server: AdminDataTest.managedInstance)
            let line = try #require(sql.components(separatedBy: "\n").first { $0.hasPrefix("DECLARE @path") })
            #expect(SQLServerJoinedMarks.scalars(line) == SQLServerJoinedMarks.scalars("DECLARE @path nvarchar(4000) = N'" + folder + "/' + @name;"))
        }
    }
}
