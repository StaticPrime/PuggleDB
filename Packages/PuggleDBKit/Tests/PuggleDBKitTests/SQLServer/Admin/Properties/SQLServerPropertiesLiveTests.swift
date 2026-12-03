import Foundation
import Testing
@testable import PuggleDBKit

/// Properties against real servers: the overview and settings (one changed and put back), database options, scoped
/// configurations, change tracking, and files and filegroups.
@Suite("Live: SQL Server properties", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct SQLServerPropertiesLiveTests {
    @Test("The overview and settings read on SQL Server 2022 and 2025, and a setting changed with sp_configure is read back and put back: catches RECONFIGURE refused for an advanced setting",
          arguments: [SQLServerLive.Server.sql2022, .sql2025])
    func serverProperties(_ server: SQLServerLive.Server) async throws {
        guard SQLServerLive.isAvailable(server) else { return }
        let session = try await SQLServerLive.session(for: server, database: "master")
        let overview = try await SQLServerServerProperties.overview(session: session)
        #expect(overview.platform == "Linux" && (overview.processors ?? 0) > 0 && !overview.collation.isEmpty && overview.startTime != nil)
        let options = try await SQLServerServerProperties.configurationOptions(session: session)
        let threshold = try #require(options.first { $0.name == "cost threshold for parallelism" })
        #expect(threshold.isAdvanced && threshold.isDynamic && threshold.page == .advanced)
        let original = threshold.value
        do {
            try await SQLServerServerProperties.configure(["cost threshold for parallelism": original + 1], options: options).apply(session: session)
            let changed = try await SQLServerServerProperties.configurationOptions(session: session)
            let after = try #require(changed.first { $0.name == "cost threshold for parallelism" })
            #expect(after.value == original + 1 && after.valueInUse == original + 1)
            #expect(changed.first { $0.name == "show advanced options" }?.value == options.first { $0.name == "show advanced options" }?.value)
        } catch {
            _ = try? await SQLServerServerProperties.configure(["cost threshold for parallelism": original], options: options.map { option in
                var option = option
                if option.name == "cost threshold for parallelism" { option.value = original + 1 }
                return option
            }).apply(session: session)
            await session.disconnect()
            throw error
        }
        let restored = try await SQLServerServerProperties.configurationOptions(session: session)
        try await SQLServerServerProperties.configure(["cost threshold for parallelism": original], options: restored).apply(session: session)
        #expect(try await SQLServerServerProperties.configurationOptions(session: session).first { $0.name == "cost threshold for parallelism" }?.value == original)
        #expect(try await SQLServerServerProperties.securitySettings(session: session).authenticationMode == .mixed)
        await session.disconnect()
    }

    @Test("Database options change and read back, read committed snapshot with others disconnected, and scoped configurations and change tracking too: catches ALTER DATABASE run where it waits forever")
    func databaseOptions() async throws {
        try await ServerAdminLive.withScratch("properties_options") { session, database in
            let server = session.server
            let before = try await SQLServerDatabaseSettings.properties(of: database, session: session)
            #expect(before.state == "ONLINE" && before.sizeMB != nil && before.value(of: .recoveryModel) != nil)
            let change = SQLServerDatabaseSettings.alterOptions(of: database, from: before, changes: [.readCommittedSnapshot: "ON", .recoveryModel: "SIMPLE",
                                                                                                      .autoUpdateStatisticsAsync: "ON"],
                                                                termination: .rollbackImmediate, server: server)
            try await change.apply(session: session)
            let after = try await SQLServerDatabaseSettings.properties(of: database, session: session)
            #expect(after.value(of: .readCommittedSnapshot) == "ON" && after.value(of: .recoveryModel) == "SIMPLE" && after.value(of: .autoUpdateStatisticsAsync) == "ON")

            try await SQLServerDatabaseSettings.setScopedConfiguration(named: "MAXDOP", to: "2", in: database).apply(session: session)
            #expect(try await SQLServerDatabaseSettings.scopedConfigurations(in: database, session: session).first { $0.name == "MAXDOP" }?.value == "2")

            let tracking = SQLServerChangeTracking(isEnabled: true, retention: 3, retentionUnit: .days, autoCleanup: true)
            try await SQLServerDatabaseSettings.changeTrackingChange(of: database, from: SQLServerChangeTracking(), to: tracking, server: server).apply(session: session)
            #expect(try await SQLServerDatabaseSettings.changeTracking(of: database, session: session) == tracking)
            try await SQLServerDatabaseSettings.changeTrackingChange(of: database, from: tracking, to: SQLServerChangeTracking(), server: server).apply(session: session)
            #expect(try await SQLServerDatabaseSettings.changeTracking(of: database, session: session).isEnabled == false)
        }
    }

    @Test("A filegroup and a file are added, the file grows, and both are removed: catches MODIFY FILE written with sizes the server refuses")
    func filesAndFilegroups() async throws {
        try await ServerAdminLive.withScratch("properties_files") { session, database in
            let server = session.server
            let storage = try await SQLServerDatabaseSettings.storage(of: database, session: session)
            let primary = try #require(storage.files.first { !$0.isLog })
            let folder = primary.path.split(separator: "/").dropLast().joined(separator: "/")
            try await SQLServerDatabaseSettings.addFilegroup(named: "ARCHIVE", to: database).apply(session: session)
            let draft = SQLServerFileDraft(logicalName: "archive1", path: "/" + folder + "/\(database)_archive1.ndf", sizeMB: 8, growth: .megabytes(16), filegroup: "ARCHIVE")
            try await SQLServerDatabaseSettings.addFile(draft, to: database, server: server).apply(session: session)
            let added = try #require(try await SQLServerDatabaseSettings.storage(of: database, session: session).files.first { $0.logicalName == "archive1" })
            #expect(added.filegroup == "ARCHIVE" && added.sizeMB == 8 && added.growth == .megabytes(16))
            #expect(SQLServerDatabaseSettings.fileProblems(added, sizeMB: 16, server: server).isEmpty)
            try await SQLServerDatabaseSettings.modifyFile(added, in: database, sizeMB: 16, growth: .percent(10), maxSize: .megabytes(1_024)).apply(session: session)
            let grown = try #require(try await SQLServerDatabaseSettings.storage(of: database, session: session).files.first { $0.logicalName == "archive1" })
            #expect(grown.sizeMB == 16 && grown.growth == .percent(10) && grown.maxSize == .megabytes(1_024))
            try await SQLServerDatabaseSettings.removeFile(grown, from: database).apply(session: session)
            try await SQLServerDatabaseSettings.removeFilegroup(named: "ARCHIVE", from: database).apply(session: session)
            let final = try await SQLServerDatabaseSettings.storage(of: database, session: session)
            #expect(!final.filegroups.contains { $0.name == "ARCHIVE" } && !final.files.contains { $0.logicalName == "archive1" })
        }
    }
}
