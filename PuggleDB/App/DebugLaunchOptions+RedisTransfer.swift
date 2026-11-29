#if DEBUG
import AppKit
import PuggleDBKit
import SwiftUI

extension DebugLaunchOptions {
    /// The Transfer area's own launch options, applied after `-DBConnect` has opened a Redis connection and the shared
    /// options (`-DBRedisTab`, `-DBRedisDrawer`, `-DBRedisInspector`) have run. `-DBRedisTransfer <screen>` shows, on the
    /// first connection and its database (`-DBRedisDatabase`):
    /// - `export`: the Export Keys sheet for `-DBRedisPattern` (`user:*` unless given), in `-DBRedisExportFormat
    ///   keyfile|commands|csv`, with `-DBRedisExportFolder YES` writing to a folder;
    /// - `import`: the Import Keys sheet, reading a key file of those keys (`-DBRedisImportCommands YES`: a commands file);
    /// - `copy`: the Copy Keys sheet, those keys to db1 (`-DBRedisCopyTarget other`: to a production connection that
    ///   isn't open, made for it); `copy-report` runs that copy and shows its report;
    /// - `upload`: the Upload Commands sheet with a small file of commands; `upload-done` runs it (two lines fail);
    /// - `tasks`: the Tasks window with a Redis task of each kind, the copy selected and run; `task-editor`: the copy
    ///   task's editor, over the Redis window.
    static func applyRedisTransferOptions(in controller: RedisWindowController, connection: RedisOpenConnection, database: Int) async {
        guard let screen = defaults.string(forKey: "DBRedisTransfer")?.lowercased(), let session = connection.session,
              let app = connection.workspace?.app else { return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB Redis transfer screens", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pattern = defaults.string(forKey: "DBRedisPattern") ?? "user:*"
        let filter = RedisTransferFilter(database: database, pattern: pattern)
        func settle() async { try? await Task.sleep(for: .milliseconds(400)) }

        /// A key file (or a commands file) of the pattern's keys.
        func exportedFile(commands: Bool) async -> URL? {
            let url = folder.appendingPathComponent(commands ? "pug-cache-users.txt" : "pug-cache-users.jsonl")
            let format: RedisExportFormat = commands ? .commands(replacesKeys: true, includesStreamGroups: true) : .jsonLines(includesStreamGroups: true)
            let job = RedisExportJob(filter: filter, format: format, destination: .file(url))
            return (try? await job.run(session: session)) != nil ? url : nil
        }

        /// A file of commands, two of whose lines fail.
        func commandsFile() -> URL {
            let url = folder.appendingPathComponent("seed-treats.txt")
            let text = """
                # Treats for the shop's leaderboard
                ZADD leaderboard:treats 120 Basil 98 Luna 87 Winston
                HSET treat:peanut-butter name "Peanut butter bites" price 4.50 stock 120
                HSET treat:salmon name "Salmon twists" price 6.25 stock 48
                SET treat:of-the-day peanut-butter EX 86400
                SADD treat:tags crunchy soft grain-free
                INCRBY stats:treats:sold 3
                RPUSH queue:restock treat:salmon
                HSET treat:carob name "Carob drops
                LPUSH queue:restock
                EXPIRE queue:restock 3600
                """
            try? Data(text.utf8).write(to: url)
            return url
        }

        /// A production connection to the same server that isn't open, for copies and tasks.
        func otherConnection() async -> SavedConnection? {
            guard var profile = connection.saved.redis else { return nil }
            profile.id = ConnectionProfile.ID(UUID())
            profile.name = "Pug Cache Archive"
            profile.database = 0
            profile.environment = .production
            profile.color = .purple
            let saved = SavedConnection(redis: profile)
            try? await app.library.save(saved, secrets: ConnectionSecrets())
            return saved
        }

        switch screen {
        case "export":
            guard let state = controller.exportKeys(matching: filter, in: connection) else { return }
            switch defaults.string(forKey: "DBRedisExportFormat")?.lowercased() {
            case "commands": state.format = .commands
            case "csv", "keylist": state.format = .keyList
            default: break
            }
            if defaults.bool(forKey: "DBRedisExportFolder") { state.destination = .folder }
            state.refreshPreview(after: .zero)
        case "import":
            guard let file = await exportedFile(commands: defaults.bool(forKey: "DBRedisImportCommands")) else { return }
            let state = controller.importKeys(from: file, into: connection, database: database == 1 ? 3 : 1)
            state?.adding = defaults.bool(forKey: "DBRedisImportCommands") ? "" : "restored:"
        case "copy", "copy-report":
            guard let state = controller.copyKeys(matching: filter, from: connection) else { return }
            if defaults.string(forKey: "DBRedisCopyTarget") == "other" || screen == "copy-report", let other = await otherConnection() {
                // The sheet lists the library's connections as it opens: make it again with the new one.
                state.closer.close()
                await settle()
                guard let again = controller.copyKeys(matching: filter, from: connection) else { return }
                again.chooseTarget(other.id)
                again.adding = "archive:"
                if screen == "copy-report" { again.start() }
            } else {
                state.targetDatabase = database == 1 ? 2 : 1
            }
        case "upload", "upload-done":
            guard let state = controller.uploadCommands(from: commandsFile(), into: connection, database: database) else { return }
            if screen == "upload-done" {
                await settle()
                state.start()
            }
        case "tasks", "task-editor":
            guard let other = await otherConnection() else { return }
            let exportFile = folder.appendingPathComponent("users.jsonl")
            let commands = commandsFile()
            guard let exportLocation = try? TaskLocation(url: exportFile, isFolder: false, bookmarksFolder: true),
                  let commandsLocation = try? TaskLocation(url: commands, isFolder: false) else { return }
            _ = await exportedFile(commands: false)
            let keyFile = folder.appendingPathComponent("pug-cache-users.jsonl")
            let now = Date()
            var tasks = [
                TaskDefinition(name: "Nightly users export", job: .redisExport(RedisExportTask(connectionID: connection.id, filter: filter,
                                                                                               format: .jsonLines(includesStreamGroups: true),
                                                                                               destination: exportLocation, datesFileNames: true)),
                               schedule: TaskSchedule(recurrence: .daily(hour: 3, minute: 0), start: now)),
                TaskDefinition(name: "Users to the archive", job: .redisCopy(RedisCopyTask(sourceConnectionID: connection.id, targetConnectionID: other.id,
                                                                                           filter: filter, targetDatabase: 0,
                                                                                           rename: RedisTransferKeyRename(adding: "archive:"), existing: .skip)),
                               schedule: TaskSchedule(recurrence: .weekly(weekdays: [2, 5], hour: 21, minute: 30), start: now)),
                TaskDefinition(name: "Seed treats", job: .redisUpload(RedisUploadTask(connectionID: connection.id, file: commandsLocation, database: 1))),
            ]
            if let keyLocation = try? TaskLocation(url: keyFile, isFolder: false) {
                tasks.append(TaskDefinition(name: "Restore users", job: .redisImport(RedisImportTask(connectionID: connection.id, source: keyLocation,
                                                                                                     format: .jsonLines, database: 2))))
            }
            for task in tasks { app.tasks.save(task) }
            app.tasks.run(tasks[1])
            for _ in 0..<150 where app.tasks.library.lastRun(of: tasks[1].id) == nil { try? await Task.sleep(for: .milliseconds(40)) }
            if screen == "tasks" {
                TasksWindowController.show(app.tasks, selecting: tasks[1].id)
            } else if let editor = RedisTaskEditorState(task: tasks[1], model: app.tasks), let window = controller.window {
                // Over the Redis window, where a snapshot draws sheets.
                let closer = SheetCloser()
                let sheet = NSWindow(contentViewController: NSHostingController(rootView: RedisTaskEditor(state: editor) { closer.close() }))
                closer.window = sheet
                window.beginSheet(sheet, completionHandler: nil)
            }
        default:
            break
        }
    }
}
#endif
