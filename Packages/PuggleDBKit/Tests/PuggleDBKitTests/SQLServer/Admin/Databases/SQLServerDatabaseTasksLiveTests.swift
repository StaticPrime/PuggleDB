import Foundation
import Testing
@testable import PuggleDBKit

/// Server files and database tasks against a real server: default folders and listings, a scratch database’s state,
/// files and shrinking, offline and online, and detached and attached again.
@Suite("Live: SQL Server database tasks", .enabled(if: SQLServerLive.isAvailable), .oneAtATime, .timeLimit(.minutes(15)))
struct SQLServerDatabaseTasksLiveTests {
    @Test("The server’s folders list with details, paths are checked and drives read: catches a listing that reads a folder’s whole tree")
    func serverFiles() async throws {
        let session = try await SQLServerLive.session(database: "master")
        defer { Task { await session.disconnect() } }
        let folders = try await SQLServerServerFiles.folders(session: session)
        #expect(folders.style == SQLServerPathStyle(server: session.server) && !folders.data.isEmpty && !folders.backup.hasSuffix("/"))
        let listing = try await SQLServerServerFiles.list(folders.data, session: session)
        #expect(listing.entries.contains { $0.name.lowercased() == "master.mdf" && !$0.isDirectory && ($0.size ?? 0) > 0 })
        #expect(listing.entries.allSatisfy { SQLServerServerPath.folder(of: $0.path) == folders.data })
        let check = try await SQLServerServerFiles.check(folders.data, session: session)
        #expect(check.isDirectory && check.parentExists)
        let missing = try await SQLServerServerFiles.check(SQLServerServerPath.join(folders.data, "puggledb_t_missing.bak", style: folders.style), session: session)
        #expect(!missing.exists && missing.parentExists)
        #expect(try await !SQLServerServerFiles.drives(session: session).isEmpty)
        await #expect(throws: SQLServerToolsError.self) {
            try await SQLServerServerFiles.list(SQLServerServerPath.join(folders.data, "puggledb_t_no_such_folder", style: folders.style), session: session)
        }
    }

    @Test("A database’s status, files and shrinks read and run, and it goes offline and online again: catches a shrink statement the server refuses")
    func stateFilesAndShrink() async throws {
        try await SQLServerLive.withScratchDatabase("dbtasks") { session, database in
            let status = try await SQLServerDatabaseTasks.status(of: database, session: session)
            #expect(status.state == "ONLINE" && status.userAccess == "MULTI_USER" && !status.isSystem)
            let files = try await SQLServerDatabaseTasks.fileSpace(in: database, session: session)
            #expect(files.contains { $0.isLog } && files.allSatisfy { $0.sizeBytes > 0 })
            let log = try #require(files.first { $0.isLog })
            try await SQLServerDatabaseTasks.shrink(SQLServerDatabaseTasks.shrinkFileSQL(log.name, action: .releaseUnusedSpace), in: database, session: session)
            try await SQLServerDatabaseTasks.shrink(SQLServerDatabaseTasks.shrinkDatabaseSQL(database, freePercent: 10), in: database, session: session)
            try await SQLServerDatabaseTasks.takeOffline(database, connections: .rollbackImmediate, session: session)
            #expect(try await SQLServerDatabaseTasks.status(of: database, session: session).state == "OFFLINE")
            try await SQLServerDatabaseTasks.bringOnline(database, session: session)
            #expect(try await SQLServerDatabaseTasks.status(of: database, session: session).state == "ONLINE")
            #expect(try await SQLServerDatabaseTasks.progress(ofProcess: 1, session: session)?.percent ?? 0 >= 0)
        }
    }

    @Test("A database detaches, its primary file names it and its files, and it attaches again: catches an attach that leaves its log behind")
    func detachAndAttach() async throws {
        try await SQLServerLive.withScratchDatabase("detach") { session, database in
            let files = try await SQLServerDatabaseTasks.fileSpace(in: database, session: session)
            let check = SQLServerDatabaseTasks.detachCheck(try await SQLServerDatabaseTasks.status(of: database, session: session), dropsConnections: true)
            #expect(check.isReady)
            try await SQLServerDatabaseTasks.detach(database, dropsConnections: true, updatesStatistics: false, session: session)
            do {
                let primary = try #require(files.first { $0.fileID == 1 })
                let candidate = try await SQLServerDatabaseTasks.primaryFile(primary.path, session: session)
                #expect(candidate.database == database && candidate.files.count == files.count && candidate.files.contains { $0.isLog })
                try await SQLServerDatabaseTasks.attach(database, files: candidate.files.map(\.path), owner: SQLServerLive.user, session: session)
            } catch {
                try? await SQLServerDatabaseTasks.attach(database, files: files.map(\.path), session: session)
                throw error
            }
            #expect(try await SQLServerDatabaseTasks.status(of: database, session: session).state == "ONLINE")
        }
    }
}
