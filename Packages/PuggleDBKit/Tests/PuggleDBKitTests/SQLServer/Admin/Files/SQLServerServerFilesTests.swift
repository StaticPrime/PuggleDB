import Foundation
import Testing
@testable import PuggleDBKit

/// The server’s own files: paths in Windows and Linux styles, default folders, listings, checks, drives and the folders
/// remembered per connection.
@Suite("SQL Server server files", .timeLimit(.minutes(1)))
struct SQLServerServerFilesTests {
    // MARK: Paths

    @Test("Paths split at either separator and join in the server’s style: catches a Windows backup’s file named by its whole path on Linux")
    func paths() {
        #expect(SQLServerServerPath.lastComponent("C:\\Program Files\\Data\\shop.mdf") == "shop.mdf")
        #expect(SQLServerServerPath.lastComponent("/var/opt/mssql/data/shop.mdf") == "shop.mdf")
        #expect(SQLServerServerPath.lastComponent("/var/opt/mssql/data/") == "data" && SQLServerServerPath.lastComponent("shop.bak") == "shop.bak")
        #expect(SQLServerServerPath.folder(of: "/var/opt/mssql/data/shop.mdf") == "/var/opt/mssql/data")
        #expect(SQLServerServerPath.folder(of: "/shop.bak") == "/" && SQLServerServerPath.folder(of: "C:\\shop.bak") == "C:\\")
        #expect(SQLServerServerPath.folder(of: "shop.bak") == "")
        #expect(SQLServerServerPath.join("/var/opt/mssql/backup/", "shop.bak", style: .posix) == "/var/opt/mssql/backup/shop.bak")
        #expect(SQLServerServerPath.join("C:\\Backups", "shop.bak", style: .windows) == "C:\\Backups\\shop.bak")
        #expect(SQLServerServerPath.join("C:\\", "shop.bak", style: .windows) == "C:\\shop.bak" && SQLServerServerPath.join("/", "x", style: .posix) == "/x")
        #expect(SQLServerServerPath.trimmingTrailingSeparators("/var/opt/mssql/data/") == "/var/opt/mssql/data")
        #expect(SQLServerServerPath.baseName("shop.full.bak") == "shop.full" && SQLServerServerPath.pathExtension("shop.bak") == "bak")
        #expect(SQLServerServerPath.baseName(".hidden") == ".hidden" && SQLServerServerPath.pathExtension("README") == "")
    }

    @Test("A path’s style shows in how it starts, and a server’s comes from its platform: catches a share taken for a relative path")
    func styles() {
        #expect(SQLServerPathStyle.of("C:\\x") == .windows && SQLServerPathStyle.of("\\\\nas\\backups") == .windows && SQLServerPathStyle.of("/x") == .posix)
        #expect(SQLServerPathStyle.of("shop.bak") == nil && SQLServerPathStyle(hostPlatform: "Windows") == .windows && SQLServerPathStyle(hostPlatform: "Linux") == .posix)
        #expect(SQLServerServerPath.isAbsolute("\\\\nas\\backups\\x.bak", style: .windows) && SQLServerServerPath.isAbsolute("D:\\x", style: .windows))
        #expect(!SQLServerServerPath.isAbsolute("D:x", style: .windows) && !SQLServerServerPath.isAbsolute("backups/x", style: .posix))
    }

    @Test("A path the server can’t take gets a sentence saying how to write it: catches a relative path sent to BACKUP")
    func pathProblems() {
        #expect(SQLServerServerPath.problem("", style: .posix) == "Enter a path on the server.")
        #expect(SQLServerServerPath.problem("backups/shop.bak", style: .posix)?.contains("start it with “/”") == true)
        #expect(SQLServerServerPath.problem("C:\\b\\shop.bak", style: .posix) == "“C:\\b\\shop.bak” is a Windows path, but this server runs on Linux.")
        #expect(SQLServerServerPath.problem("shop.bak", style: .windows)?.contains("drive") == true)
        #expect(SQLServerServerPath.problem("/var/opt/mssql/backup/shop.bak", style: .posix) == nil)
        #expect(SQLServerServerPath.safeFileName("a/b\\c:d*e?f\"g<h>i|j") == "a_b_c_d_e_f_g_h_i_j")
    }

    // MARK: Folders

    @Test("Default folders lose their trailing separators, and before 2019 on Linux the backup folder is the usual one, said to be assumed: catches “//shop.bak”")
    func defaultFolders() async throws {
        let session = AdminDataTest.session([("InstanceDefaultDataPath", AdminDataTest.rows(["data_path", "log_path", "backup_path", "error_log"],
                                                                                              [["/var/opt/mssql/data/", "/var/opt/mssql/log/", "/var/opt/mssql/backup", "/var/opt/mssql/log/errorlog"]]))])
        let folders = try await SQLServerServerFiles.folders(session: session)
        #expect(folders == SQLServerServerFolders(style: .posix, data: "/var/opt/mssql/data", log: "/var/opt/mssql/log", backup: "/var/opt/mssql/backup",
                                                  errorLog: "/var/opt/mssql/log"))
        #expect(folders.folder(for: .events) == "/var/opt/mssql/log" && folders.folder(for: .attach) == "/var/opt/mssql/data")
        let old = AdminDataTest.session(server: AdminDataTest.sql2017, [("InstanceDefaultDataPath", AdminDataTest.rows(["data_path", "log_path", "backup_path", "error_log"],
                                                                                                                        [["/var/opt/mssql/data/", "/var/opt/mssql/data/", nil, nil]]))])
        let assumed = try await SQLServerServerFiles.folders(session: old)
        #expect(assumed.backup == "/var/opt/mssql/data" && assumed.backupIsAssumed && assumed.errorLog == nil)
    }

    @Test("On Windows before 2019 the backup folder comes from the server’s registry when the login may read it: catches backups sent to a made-up folder")
    func windowsBackupFolder() async throws {
        let session = AdminDataTest.session(server: AdminDataTest.server(major: 14, platform: "Windows"), [
            ("InstanceDefaultDataPath", AdminDataTest.rows(["data_path", "log_path", "backup_path", "error_log"], [["D:\\Data\\", "L:\\Logs\\", nil, "D:\\Log\\ERRORLOG"]])),
            ("xp_instance_regread", AdminDataTest.rows(["backup_path"], [["E:\\Backups\\"]])),
        ])
        let folders = try await SQLServerServerFiles.folders(session: session)
        #expect(folders.style == .windows && folders.data == "D:\\Data" && folders.log == "L:\\Logs" && folders.backup == "E:\\Backups" && !folders.backupIsAssumed)
        #expect(folders.errorLog == "D:\\Log")
    }

    @Test("Azure SQL Database and Managed Instance say why their files can’t be browsed, before anything is sent: catches a raw “not supported” error")
    func unavailable() async {
        for server in [AdminDataTest.azure, AdminDataTest.managedInstance] {
            let session = AdminDataTest.session(server: server)
            await #expect(throws: SQLServerToolsError.self) { try await SQLServerServerFiles.folders(session: session) }
            await #expect(throws: SQLServerToolsError.self) { try await SQLServerServerFiles.list("/x", session: session) }
            #expect(session.sentSQL.isEmpty && SQLServerServerFiles.unavailableReason(server: server) != nil)
        }
        #expect(SQLServerServerFiles.unavailableReason(server: AdminDataTest.sql2022) == nil)
    }

    // MARK: Listing

    @Test("A listing keeps the folder’s own entries, folders first then files in name order, with sizes and dates: catches a folder’s subfolders’ files listed as its own")
    func listing() async throws {
        let columns = ["file_or_directory_name", "full_filesystem_path", "level", "is_directory", "is_read_only", "is_hidden", "size_in_bytes", "last_write_time"]
        let session = AdminDataTest.session([("sys.dm_os_enumerate_filesystem", AdminDataTest.rows(columns, [
            ["shop10.bak", "/b/shop10.bak", "0", "0", "0", "0", "2048", "2026-11-29T09:00:00"],
            ["old", "/b/old", "0", "1", "0", "0", "4096", "2026-11-28T09:00:00"],
            ["shop2.bak", "/b/shop2.bak", "0", "0", "1", "0", "1024", "2026-11-29T08:00:00"],
            ["inside.bak", "/b/old/inside.bak", "1", "0", "0", "0", "1", "2026-11-28T09:00:00"],
        ]))])
        let listing = try await SQLServerServerFiles.list("/b/", session: session)
        #expect(listing.folder == "/b" && !listing.detailsLeftOut)
        #expect(listing.entries.map(\.name) == ["old", "shop2.bak", "shop10.bak"])
        #expect(listing.entries[0].isDirectory && listing.entries[0].size == nil && listing.entries[1].size == 1024 && listing.entries[1].isReadOnly)
        #expect(listing.entries[2].modified == AdminDataTest.local("2026-11-29T09:00:00"))
        #expect(session.calls[0].options.timeout == .seconds(5))
    }

    @Test("A folder too big to read below in a few seconds, or a view the login can’t use, is listed by name alone: catches a sheet stuck on the root folder")
    func listingFallback() async throws {
        let dirtree = AdminDataTest.rows(["subdirectory", "depth", "file"], [["shop.bak", "1", "1"], ["archive", "1", "0"]])
        let timedOut = AdminDataSession(server: AdminDataTest.sql2022) { sql, _ in
            if sql.contains("enumerate_filesystem") { throw RelationalStatementError(Scripted.error("Timeout"), isTimeout: true) }
            if sql.contains("xp_dirtree") { return dirtree }
            return [.message(Scripted.error("Not scripted"))]
        }
        let listing = try await SQLServerServerFiles.list("/b", session: timedOut)
        #expect(listing.detailsLeftOut && listing.entries.map(\.path) == ["/b/archive", "/b/shop.bak"] && listing.entries[0].isDirectory)
        let denied = AdminDataTest.session([("enumerate_filesystem", [AdminDataTest.error("The user does not have permission.", number: 297)]), ("xp_dirtree", dirtree)])
        #expect(try await SQLServerServerFiles.list("/b", session: denied).detailsLeftOut)
        let nothing = AdminDataTest.session([("enumerate_filesystem", [AdminDataTest.error("Denied.", number: 297)]),
                                             ("xp_dirtree", [AdminDataTest.error("EXECUTE permission denied.", number: 229)])])
        await #expect(throws: SQLServerToolsError.self) { try await SQLServerServerFiles.list("/b", session: nothing) }
    }

    @Test("A listing that fills the row limit with the folder’s own entries falls back to names, so none is missed: catches a folder of 3,000 backups shown as 2,000")
    func listingLimit() async throws {
        let columns = ["file_or_directory_name", "full_filesystem_path", "level", "is_directory", "is_read_only", "is_hidden", "size_in_bytes", "last_write_time"]
        let many = (0..<SQLServerServerFiles.detailLimit).map { ["f\($0).bak", "/b/f\($0).bak", "0", "0", "0", "0", "1", nil] as [String?] }
        let session = AdminDataTest.session([("enumerate_filesystem", AdminDataTest.rows(columns, many)),
                                             ("xp_dirtree", AdminDataTest.rows(["subdirectory", "depth", "file"], [["only.bak", "1", "1"]]))])
        let listing = try await SQLServerServerFiles.list("/b", session: session)
        #expect(listing.detailsLeftOut && listing.entries.count == 1)
    }

    @Test("A path check tells files, folders and missing parents apart, through the view or else the procedure: catches a folder taken for a backup file")
    func checks() async throws {
        let view = AdminDataTest.session([("sys.dm_os_file_exists", AdminDataTest.rows(["file_exists", "is_directory", "parent_exists"], [["0", "1", "1"]]))])
        let folder = try await SQLServerServerFiles.check("/var/opt/mssql/data", session: view)
        #expect(folder == SQLServerPathCheck(isFile: false, isDirectory: true, parentExists: true) && folder.exists)
        let procedure = AdminDataTest.session([("sys.dm_os_file_exists", [AdminDataTest.error("Invalid object name.", number: 208)]),
                                               ("xp_fileexist", AdminDataTest.rows(["File Exists", "File is a Directory", "Parent Directory Exists"], [["1", "0", "1"]]))])
        #expect(try await SQLServerServerFiles.check("/b/shop.bak", session: procedure) == SQLServerPathCheck(isFile: true, isDirectory: false, parentExists: true))
        await #expect(throws: SQLServerToolsError.self) { try await SQLServerServerFiles.check("relative.bak", session: view) }
    }

    @Test("Drives read with their free space: catches a free-space column read as text")
    func drives() async throws {
        let session = AdminDataTest.session([("enumerate_fixed_drives", AdminDataTest.rows(["fixed_drive_path", "free_space_in_bytes"], [["/", "1843946676224"]]))])
        #expect(try await SQLServerServerFiles.drives(session: session) == [SQLServerServerDrive(path: "/", freeBytes: 1_843_946_676_224)])
    }

    // MARK: Remembered folders

    @Test("Folders are remembered per connection and purpose, newest first, without repeats, eight at most: catches one server’s folders offered for another")
    func remembered() throws {
        let shop = TaskTest.id("shop")
        let other = TaskTest.id("other")
        var memory = SQLServerRememberedFolders()
        for index in 1...10 { memory.remember("/b/\(index)", for: .backup, connection: shop) }
        memory.remember("/b/3/", for: .backup, connection: shop)
        #expect(memory.folders(for: .backup, connection: shop) == ["/b/3", "/b/10", "/b/9", "/b/8", "/b/7", "/b/6", "/b/5", "/b/4"])
        #expect(memory.folders(for: .backup, connection: other).isEmpty && memory.folders(for: .restore, connection: shop).isEmpty)
        let defaults = SQLServerServerFolders(style: .posix, data: "/d", log: "/l", backup: "/b")
        #expect(memory.startingFolder(for: .backup, connection: shop, defaults: defaults) == "/b/3")
        #expect(memory.startingFolder(for: .log, connection: shop, defaults: defaults) == "/l")
        memory.forget(shop)
        #expect(memory.folders(for: .backup, connection: shop).isEmpty)
    }

    @Test("Remembered folders are kept in their own file and read back: catches folders forgotten at the next launch")
    func rememberedStore() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("puggledb-folders-\(UUID().uuidString)/SQLServerFolders.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var memory = SQLServerRememberedFolders()
        memory.remember("C:\\Backups", for: .backup, connection: TaskTest.id("shop"))
        let store = LibraryFileStore<SQLServerRememberedFolders>.sqlServerFolders(at: url)
        try store.save(memory)
        #expect(store.load().contents == memory)
    }
}

extension SQLServerServerFilesTests {
    @Test("An empty listing of a folder that isn’t there says so, while an empty folder lists as empty: catches a mistyped folder shown as empty")
    func missingFolder() async throws {
        let columns = ["file_or_directory_name", "full_filesystem_path", "level", "is_directory", "is_read_only", "is_hidden", "size_in_bytes", "last_write_time"]
        let missing = AdminDataTest.session([("enumerate_filesystem", AdminDataTest.rows(columns, [])),
                                             ("sys.dm_os_file_exists", AdminDataTest.rows(["file_exists", "is_directory", "parent_exists"], [["0", "0", "1"]]))])
        await #expect(throws: SQLServerToolsError.self) { try await SQLServerServerFiles.list("/nope", session: missing) }
        let empty = AdminDataTest.session([("enumerate_filesystem", AdminDataTest.rows(columns, [])),
                                           ("sys.dm_os_file_exists", AdminDataTest.rows(["file_exists", "is_directory", "parent_exists"], [["0", "1", "1"]]))])
        #expect(try await SQLServerServerFiles.list("/empty", session: empty).entries.isEmpty)
    }

    // MARK: Joined marks

    @Test("Separators, drives and dots in a path are found whatever they’re joined to: catches a file’s name that still holds a folder")
    func joinedPaths() {
        let (accent, sign) = (SQLServerJoinedMarks.accent, SQLServerJoinedMarks.sign)
        func same(_ text: String, _ expected: String) -> Bool { SQLServerJoinedMarks.scalars(text) == SQLServerJoinedMarks.scalars(expected) }
        for separator in ["/", "\\"] {
            #expect(same(SQLServerServerPath.lastComponent("a" + separator + accent + "x.mdf"), accent + "x.mdf"))
            #expect(same(SQLServerServerPath.lastComponent("a" + sign + separator + "x.mdf"), "x.mdf"))
            #expect(same(SQLServerServerPath.folder(of: "a" + separator + accent + "x.mdf"), "a"))
            #expect(same(SQLServerServerPath.folder(of: "a" + sign + separator + "x.mdf"), "a" + sign))
            #expect(same(SQLServerServerPath.trimmingTrailingSeparators("ab" + sign + separator), "ab" + sign))
            #expect(SQLServerServerPath.join("ab" + sign + separator, "x", style: .posix).unicodeScalars.filter { $0 == "/" || $0 == "\\" }.count == 1)
        }
        #expect(SQLServerPathStyle.of("/" + accent + "x") == .posix && SQLServerPathStyle.of("\\\\" + accent + "nas") == .windows && SQLServerPathStyle.of("C:" + accent) == .windows)
        #expect(SQLServerPathStyle.of("a\\" + accent) == .windows)
        #expect(SQLServerServerPath.isAbsolute("/" + accent + "x", style: .posix) && SQLServerServerPath.isAbsolute("C:\\" + accent + "x", style: .windows))
        #expect(same(SQLServerServerPath.baseName("shop." + accent + "bak"), "shop") && same(SQLServerServerPath.pathExtension("shop." + accent + "bak"), accent + "bak"))
        #expect(same(SQLServerServerPath.folder(of: "/" + accent + "x"), "/"))
    }

    @Test("A name made safe for a file holds no separator, whatever joins it, and a backup’s file stays in its folder: catches a database’s name that takes its backup elsewhere")
    func joinedFileNames() {
        for mark in ["/", "\\", ":", "*", "?", "\"", "<", ">", "|", "\u{1}"] {
            for name in SQLServerJoinedMarks.texts(with: mark) {
                let safe = SQLServerServerPath.safeFileName(name)
                #expect(!safe.unicodeScalars.contains { String($0) == mark }, "\(SQLServerJoinedMarks.scalars(name) ?? [])")
            }
        }
        #expect(SQLServerServerPath.safeFileName("a\r\nb\nc") == "a_b_c" && SQLServerServerPath.safeFileName("prénom 2") == "prénom 2")
        let file = SQLServerBackupFileName.render("{database}.bak", database: "../" + SQLServerJoinedMarks.accent + "x", kind: .full, at: Date(timeIntervalSince1970: 0),
                                                  clock: AdminDataTest.utcClock)
        #expect(!file.unicodeScalars.contains("/"))
        let server = SQLServerBackupFileName.render("{server}.bak", database: "x", kind: .full, serverName: "a\\" + SQLServerJoinedMarks.accent + "b",
                                                    at: Date(timeIntervalSince1970: 0), clock: AdminDataTest.utcClock)
        #expect(!server.unicodeScalars.contains("\\"))
        #expect(SQLServerBackupFileName.problem("a/" + SQLServerJoinedMarks.accent) != nil && SQLServerBackupFileName.problem("a" + SQLServerJoinedMarks.sign + "\\b") != nil)
    }
}
