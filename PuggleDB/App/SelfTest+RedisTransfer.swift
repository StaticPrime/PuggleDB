#if DEBUG
import AppKit
import PuggleDBKit

/// The self-tests' checks of the Redis transfers (Transfer area): Export Keys… in each format and to a folder under a
/// dated name, Import Keys… of a key file back into another database (replacing, skipping, stopping, renaming), Upload
/// Commands… with lines that fail, a commands file and a key file dropped on a database in the explorer, Copy Keys To…
/// between databases (with COPY) and to a saved connection that isn't open (whole, or by type on a server without
/// DUMP), and Redis tasks run through `TaskLibraryModel`, edited, and failing once their connection is deleted. Check
/// names start with "redis transfer: ".
///
/// The same checks run twice: in the main self-test against the sample Redis (`checkRedisTransferSample`, databases
/// 11–14, which the sample leaves empty), and in the Redis self-test against a real server (`checkRedisTransfer`,
/// databases 9–12). They write only keys named `puggledb:selftest:…`, and delete them.
extension SelfTest {
    /// The Redis self-test's transfer checks, against the real server.
    static func checkRedisTransfer(app: AppModel, controller: RedisWindowController, connection: RedisOpenConnection) async {
        let isCluster = connection.isCluster
        await checkRedisTransferFlow(app: app, controller: controller, connection: connection,
                                     databases: isCluster ? (0, 0, 0, 0) : (9, 10, 11, 12), expectsWholeCopies: true, includesStream: true)
    }

    /// The main self-test's transfer checks, against the sample Redis: the sample library's Redis connection opened in a
    /// Redis window of its own, which is closed afterwards.
    static func checkRedisTransferSample(app: AppModel, from mongoWindow: MainWindowController) async {
        guard let mongoNSWindow = mongoWindow.window, let saved = app.library.connections.first(where: { $0.kind == .redis }) else {
            check("redis transfer: the sample Redis connection is there", false)
            return
        }
        guard let controller = app.connect([saved], from: mongoNSWindow, inNewWindow: false) as? RedisWindowController,
              let connection = controller.workspace.connection(saved.id) else {
            check("redis transfer: the sample Redis connection opens in a Redis window", false)
            return
        }
        let connected = await waitFor(10) { connection.session != nil && connection.keyspace != nil }
        check("redis transfer: the sample Redis connection connects", connected, "\(connection.state)")
        if connected {
            // The sample has no DUMP or RESTORE, nor XSETID (which writing a stream back needs): copies between sessions go
            // by type, and the checks leave streams out.
            await checkRedisTransferFlow(app: app, controller: controller, connection: connection, databases: (11, 12, 13, 14), expectsWholeCopies: false,
                                         includesStream: false)
        }
        controller.window?.close()
        mongoWindow.bringForward()
    }

    // MARK: The checks

    /// The keys the checks make, each with its type: in `source`, named `puggledb:selftest:transfer:…`.
    private static func seedTransferKeys(_ session: any RedisSession, database: Int, json: Bool, stream: Bool) async throws -> [RedisKey] {
        let prefix = "puggledb:selftest:transfer:"
        var commands: [RedisCommand] = [
            RedisCommand("SET", RedisArgument(prefix + "string"), "a value that expires", "PX", 600_000),
            RedisCommand("HSET", RedisArgument(prefix + "hash"), "name", "Basil", "species", "pug", "treats", "12"),
            RedisCommand("RPUSH", RedisArgument(prefix + "list"), "first", "second", "third"),
            RedisCommand("SADD", RedisArgument(prefix + "set"), "red", "green", "blue"),
            RedisCommand("ZADD", RedisArgument(prefix + "zset"), "1.5", "Basil", "2", "Luna", "inf", "Winston"),
            RedisCommand(arguments: [Data("SET".utf8), Data((prefix + "binary\\").utf8) + Data([0xFF, 0xFE]), Data([0x00, 0x9F, 0x92, 0x96])]),
        ]
        var keys = ["string", "hash", "list", "set", "zset"].map { RedisKey(prefix + $0) }
        keys.append(RedisKey(Data((prefix + "binary\\").utf8) + Data([0xFF, 0xFE])))
        if json {
            commands.append(RedisCommand("JSON.SET", RedisArgument(prefix + "json"), "$", #"{"name":"Luna","age":3,"toys":["ball","rope"],"good":true}"#))
            keys.append(RedisKey(prefix + "json"))
        }
        if stream {
            commands.append(RedisCommand("XADD", RedisArgument(prefix + "stream"), "1700000000000-0", "event", "ordered", "id", "1"))
            commands.append(RedisCommand("XADD", RedisArgument(prefix + "stream"), "1700000000001-0", "event", "shipped", "id", "1"))
            commands.append(RedisCommand("XGROUP", "CREATE", RedisArgument(prefix + "stream"), "shipping", "0"))
            keys.append(RedisKey(prefix + "stream"))
        }
        let replies = try await session.pipeline(commands, database: database)
        if let error = replies.compactMap(\.error).first { throw error }
        return keys
    }

    /// What a key holds, as text to compare two copies by: its type and its value read by type.
    private static func describe(_ key: RedisKey, database: Int, session: any RedisSession) async -> String {
        let argument = RedisArgument(key.bytes)
        guard let type = try? await session.send(RedisCommand("TYPE", argument), database: database).string else { return "unreadable" }
        func text(_ value: RedisValue?) -> String {
            switch value {
            case .array(let items)?, .set(let items)?: "[" + items.map { text($0) }.joined(separator: ",") + "]"
            case .map(let pairs)?: "{" + pairs.map { text($0.key) + ":" + text($0.value) }.sorted().joined(separator: ",") + "}"
            case .double(let number)?: RedisArgument.text(number)
            case let value?: value.data.map { $0.base64EncodedString() } ?? value.string ?? "nil"
            case nil: "nil"
            }
        }
        let command: RedisCommand? = switch type {
        case "string": RedisCommand("GET", argument)
        case "hash": RedisCommand("HGETALL", argument)
        case "list": RedisCommand("LRANGE", argument, 0, -1)
        case "set": RedisCommand("SMEMBERS", argument)
        case "zset": RedisCommand("ZRANGE", argument, 0, -1, "WITHSCORES")
        case "ReJSON-RL": RedisCommand("JSON.GET", argument, "$")
        case "stream": RedisCommand("XRANGE", argument, "-", "+")
        default: nil
        }
        guard let command, let value = try? await session.send(command, database: database) else { return type }
        var described = text(value)
        if type == "hash" || type == "set", case .array(let items) = value {
            // Hashes and sets come in no particular order.
            described = type == "set" ? items.map { text($0) }.sorted().joined(separator: ",")
                : stride(from: 0, to: items.count - 1, by: 2).map { text(items[$0]) + ":" + text(items[$0 + 1]) }.sorted().joined(separator: ",")
        }
        return type + " " + described
    }

    /// Deletes the self-test's keys from a database.
    private static func deleteSelfTestKeys(_ session: any RedisSession, database: Int) async {
        guard let names = try? await session.send(RedisCommand("KEYS", "puggledb:selftest:*"), database: database).elements, !names.isEmpty else { return }
        _ = try? await session.pipeline(names.compactMap(\.data).map { RedisCommand("DEL", RedisArgument($0)) }, database: database)
    }

    /// Waits for a transfer to end, puts away the report sheet it may have shown (so the next sheet shows), and gives its
    /// report.
    private static func finishTransfer(_ operation: OperationsModel.Operation?, in controller: RedisWindowController, seconds: Double = 60) async -> TransferReport? {
        guard let operation else { return nil }
        _ = await waitFor(seconds) { !operation.isRunning }
        dismissSheets(of: controller)
        return operation.report
    }

    private static func dismissSheets(of controller: RedisWindowController) {
        guard let window = controller.window else { return }
        for _ in 0..<5 {
            guard let sheet = window.attachedSheet else { return }
            window.endSheet(sheet)
        }
    }

    private static func failure(_ operation: OperationsModel.Operation?) -> String {
        if case .failed(let message)? = operation?.state { return message }
        return ""
    }

    private static func checkRedisTransferFlow(app: AppModel, controller: RedisWindowController, connection: RedisOpenConnection,
                                               databases: (source: Int, imported: Int, copied: Int, other: Int), expectsWholeCopies: Bool,
                                               includesStream: Bool) async {
        guard let session = connection.session, let window = controller.window else { return }
        let workspace = controller.workspace
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PuggleDB Redis transfer self-test \(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let all = [databases.source, databases.imported, databases.copied, databases.other]
        for database in Set(all) { await deleteSelfTestKeys(session, database: database) }
        let keys: [RedisKey]
        do {
            keys = try await seedTransferKeys(session, database: databases.source, json: connection.capabilities.json, stream: includesStream)
        } catch {
            check("redis transfer: the keys to move are made", false, OpenConnection.message(error))
            return
        }
        await connection.refreshKeyspace()
        let pattern = "puggledb:selftest:transfer:*"
        func values(in database: Int, of names: [RedisKey]? = nil, renamed rename: RedisTransferKeyRename = .none) async -> [String] {
            var described: [String] = []
            for key in names ?? keys { described.append(await describe(rename.apply(key), database: database, session: session)) }
            return described
        }
        let original = await values(in: databases.source)

        // MARK: The commands
        workspace.treeSelection = .database(connection.id, databases.source)
        check("redis transfer: Export Keys…, Import Keys…, Upload Commands… and Copy Keys To… can run on a connected database",
              isEnabled(#selector(RedisWindowController.exportDocuments(_:)), in: window) && isEnabled(#selector(RedisWindowController.importDocuments(_:)), in: window)
                  && isEnabled(#selector(RedisWindowController.uploadCommands(_:)), in: window) && isEnabled(#selector(RedisWindowController.copyKeysTo(_:)), in: window))
        check("redis transfer: the commands start from the selected database", controller.transferSource?.database == databases.source
              && controller.transferSource?.connection === connection && controller.importTarget === connection)
        let exportItem = NSMenuItem(title: "Export Keys…", action: #selector(RedisWindowController.exportDocuments(_:)), keyEquivalent: "")
        controller.updateTransferItem(exportItem)
        check("redis transfer: without keys selected in a Browser, Export Keys… keeps its name", exportItem.title == "Export Keys…")

        // MARK: Export
        let filter = RedisTransferFilter(database: databases.source, pattern: pattern)
        guard let export = controller.exportKeys(matching: filter, in: connection) else {
            check("redis transfer: the Export sheet opens", false)
            return
        }
        check("redis transfer: the Export sheet starts from the pattern it's given", export.choice.scope == .matching && export.choice.pattern == pattern
              && export.database == databases.source)
        let previewed = await waitFor(10) { !export.isLoadingPreview && !export.preview.isEmpty }
        check("redis transfer: the Export sheet previews the first keys in PuggleDB's key file",
              previewed && export.preview.hasPrefix("{\"key\":") && export.previewKeys > 0 && export.previewKeys <= RedisExportPreview.shownKeys,
              export.previewNote ?? String(export.preview.prefix(80)))
        let keyFile = folder.appendingPathComponent("keys.jsonl")
        let exported = await finishTransfer(export.start(to: .file(keyFile)), in: controller)
        let lines = ((try? String(contentsOf: keyFile, encoding: .utf8)) ?? "").split(separator: "\n")
        check("redis transfer: the keys are exported to a key file in Operations, a line each",
              exported?.documents == keys.count && exported?.failed == 0 && lines.count == keys.count, "\(exported?.documents ?? -1) keys, \(lines.count) lines")
        check("redis transfer: a key whose name isn't UTF-8 is written in base64", lines.contains { $0.contains("\"key\":{\"base64\":") })
        check("redis transfer: a key's time to live is kept with it", lines.contains { $0.contains("transfer:string") && $0.contains("\"ttl\":") })

        if let commands = controller.exportKeys(matching: filter, in: connection) {
            commands.format = .commands
            let file = folder.appendingPathComponent("keys.txt")
            let report = await finishTransfer(commands.start(to: .file(file)), in: controller)
            let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            check("redis transfer: a commands file recreates each key, replacing it first and setting its time to live",
                  report?.documents == keys.count && text.contains("DEL puggledb:selftest:transfer:hash\nHSET puggledb:selftest:transfer:hash")
                      && text.contains("PEXPIRE puggledb:selftest:transfer:string") && text.contains("ZADD puggledb:selftest:transfer:zset"),
                  String(text.prefix(200)))
        }
        if let list = controller.exportKeys(matching: filter, in: connection) {
            list.format = .keyList
            list.columns["memory"] = true
            check("redis transfer: the key list's preview is its CSV", await waitFor(10) { !list.isLoadingPreview && list.preview.hasPrefix("key,type,ttl,memory,length") },
                  String(list.preview.prefix(60)))
            let file = folder.appendingPathComponent("keys.csv")
            let report = await finishTransfer(list.start(to: .file(file)), in: controller)
            let rows = ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n")
            check("redis transfer: a CSV key list has a row for each key, under its header",
                  report?.documents == keys.count && rows.count == keys.count + 1 && rows.first == "key,type,ttl,memory,length"
                      && rows.contains { $0.hasPrefix("puggledb:selftest:transfer:zset,zset,,") }, rows.prefix(3).joined(separator: " | "))
        }
        if let dated = controller.exportKeys(matching: filter, in: connection) {
            dated.destination = .folder
            let report = await finishTransfer(dated.start(toFolder: folder), in: controller)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            let base = RedisExportKeysSheet.baseName(connection.name, database: databases.source)
            check("redis transfer: an export to a folder writes a file named for the connection and database, with the date",
                  report?.documents == keys.count && names.contains { $0.hasPrefix(base + " 20") && $0.hasSuffix(".jsonl") }, names.joined(separator: ", "))
        }
        let selected = Array(keys.prefix(2))
        if let chosen = controller.exportKeys(selected, in: connection, database: databases.source) {
            check("redis transfer: keys chosen in a Browser are what the export takes", chosen.choice.scope == .selected && chosen.filter.keys == selected)
            chosen.closer.close()
        }

        // MARK: Import
        guard let importing = controller.importKeys(from: keyFile, into: connection, database: databases.imported) else {
            check("redis transfer: the Import sheet opens", false)
            return
        }
        let read = await waitFor(10) { !importing.isReading && importing.format != nil }
        check("redis transfer: the Import sheet finds a key file from its first line and lists its first keys",
              read && importing.format == .jsonLines && importing.entries.count == keys.count && importing.entries.first?.line == 1,
              "\(String(describing: importing.format)), \(importing.entries.count) keys")
        check("redis transfer: an import that replaces keys asks first, but not by typing on a connection that isn't production",
              importing.question != nil && importing.question?.typesName == false)
        importing.existing = .skip
        check("redis transfer: one that only adds keys doesn't ask", importing.question == nil)
        importing.existing = .replace
        let imported = await finishTransfer(importing.start(), in: controller)
        check("redis transfer: the key file is imported into another database", imported?.documents == keys.count && imported?.failed == 0,
              "\(imported?.documents ?? -1) keys: \(imported?.issues.first?.message ?? failure(nil))")
        check("redis transfer: every key arrives as it was", await values(in: databases.imported) == original)
        let ttl = try? await session.send(RedisCommand("PTTL", "puggledb:selftest:transfer:string"), database: databases.imported).int
        check("redis transfer: a key that had a time to live gets it again", (ttl ?? -1) > 0, "\(ttl ?? -1)")
        if let again = controller.importKeys(from: keyFile, into: connection, database: databases.imported) {
            _ = await waitFor(10) { !again.isReading && again.format != nil }
            again.existing = .skip
            let skipped = await finishTransfer(again.start(), in: controller)
            check("redis transfer: keys already there are skipped when asked", skipped?.skipped == keys.count && skipped?.documents == 0,
                  "\(skipped?.skipped ?? -1) skipped")
        }
        if let stopping = controller.importKeys(from: keyFile, into: connection, database: databases.imported) {
            _ = await waitFor(10) { !stopping.isReading && stopping.format != nil }
            stopping.existing = .stop
            let stopped = await finishTransfer(stopping.start(), in: controller)
            check("redis transfer: an import told to stop at a key already there stops at the first, naming it",
                  stopped?.wasStopped == true && stopped?.issues.last?.message.contains("already in the database") == true,
                  stopped?.issues.last?.message ?? "")
        }
        let rename = RedisTransferKeyRename(removing: "puggledb:selftest:transfer:", adding: "puggledb:selftest:renamed:")
        if let renaming = controller.importKeys(from: keyFile, into: connection, database: databases.imported) {
            _ = await waitFor(10) { !renaming.isReading && renaming.format != nil }
            renaming.removing = "puggledb:selftest:transfer:"
            renaming.adding = "puggledb:selftest:renamed:"
            let renamed = await finishTransfer(renaming.start(), in: controller)
            let renamedValues = await values(in: databases.imported, renamed: rename)
            check("redis transfer: an import can put another prefix on the keys' names", renamed?.documents == keys.count && renamedValues == original)
        }

        // Several files at once: a key file and a file of commands, side by side.
        let manyCommands = folder.appendingPathComponent("many commands.txt")
        try? Data("SET puggledb:selftest:many:one 1\n".utf8).write(to: manyCommands)
        if let several = controller.importKeys(from: [keyFile, manyCommands], into: connection, database: databases.imported) {
            check("redis transfer: several files open in Import Keys as a list, each read as what it holds",
                  several.isMany && several.fileRows.map(\.target) == ["keys, into db\(databases.imported)", "commands, from db\(databases.imported)"],
                  several.fileRows.map(\.target).joined(separator: ", "))
            check("redis transfer: …and asks first, saying they're imported at the same time",
                  several.question?.message.contains("at the same time") == true, several.question?.message ?? "no question")
            let report = await finishTransfer(several.start(), in: controller)
            let one = try? await session.send(RedisCommand("GET", "puggledb:selftest:many:one"), database: databases.imported).string
            check("redis transfer: an import of several files writes every file's keys", report?.documents == keys.count + 1 && report?.failed == 0 && one == "1"
                  && report?.parts.map(\.name) == ["\(keyFile.lastPathComponent)", "many commands.txt"],
                  "\(report?.documents ?? -1) written, \(report?.parts.map(\.name) ?? [])")
            _ = try? await session.send(RedisCommand("DEL", "puggledb:selftest:many:one"), database: databases.imported)
        } else {
            check("redis transfer: Import Keys opens with several files", false)
        }

        // MARK: Upload
        let commandsFile = folder.appendingPathComponent("commands.txt")
        let upload = """
            # Made by PuggleDB's self-test.
            SET puggledb:selftest:upload:one 1
            HSET puggledb:selftest:upload:hash a 1 b 2
            PUGGLEDBNOSUCHCOMMAND x
            RPUSH puggledb:selftest:upload:list a b c
            SET "puggledb:selftest:upload:unbalanced
            SELECT \(databases.copied)
            SET puggledb:selftest:upload:moved yes
            """
        try? Data(upload.utf8).write(to: commandsFile)
        guard let uploading = controller.uploadCommands(from: commandsFile, into: connection, database: databases.imported) else {
            check("redis transfer: the Upload Commands sheet opens", false)
            return
        }
        check("redis transfer: the Upload Commands sheet shows the file's first lines", await waitFor(5) { uploading.firstLines.hasPrefix("# Made by PuggleDB") })
        check("redis transfer: an upload always asks first", uploading.question != nil && uploading.question?.typesName == connection.isProduction)
        uploading.start()
        let ran = await waitFor(30) { uploading.phase != .running }
        let uploaded = uploading.report
        // In a cluster SELECT is refused too.
        let expected = connection.isCluster ? (ran: 4, failed: 3) : (ran: 5, failed: 2)
        check("redis transfer: the commands run in order, and the lines that fail are kept with their numbers",
              ran && uploading.phase == .finished && uploaded?.documents == expected.ran && uploaded?.failed == expected.failed
                  && uploaded?.issues.first?.location == "line 4" && uploaded?.issues.dropFirst().first?.location == "line 6",
              "\(uploading.phase): \(uploaded?.documents ?? -1) ran, \(uploaded?.failed ?? -1) failed, \(uploaded?.issues.map(\.location) ?? [])")
        if !connection.isCluster {
            let moved = try? await session.send(RedisCommand("GET", "puggledb:selftest:upload:moved"), database: databases.copied).string
            let first = try? await session.send(RedisCommand("GET", "puggledb:selftest:upload:one"), database: databases.imported).string
            check("redis transfer: a SELECT in the file moves the commands after it to another database", moved == "yes" && first == "1")
        }
        uploading.closer.close()
        dismissSheets(of: controller)

        // MARK: Files dropped on the explorer
        let showedAll = connection.showsAllDatabases
        connection.showsAllDatabases = true
        let explorer = controller.explorer
        if await waitFor(5, { explorer.treeItem(for: .database(connection.id, databases.imported)) != nil }),
           let row = explorer.treeItem(for: .database(connection.id, databases.imported)) {
            let commandsDrop = await explorer.dropFile(commandsFile, on: row) as? RedisUploadCommandsState
            let commandsRead = await waitFor(5) { commandsDrop?.firstLines.hasPrefix("# Made by PuggleDB") == true }
            check("redis transfer: a file of commands dropped on a database in the explorer opens Upload Commands for that database",
                  commandsRead && commandsDrop?.connection === connection && commandsDrop?.database == databases.imported,
                  "\(String(describing: commandsDrop?.database))")
            commandsDrop?.closer.close()
            dismissSheets(of: controller)
            let keysDrop = await explorer.dropFile(keyFile, on: row) as? RedisImportKeysState
            let keysRead = await waitFor(10) { keysDrop?.isReading == false && keysDrop?.format != nil }
            check("redis transfer: …and a key file, Import Keys", keysRead && keysDrop?.format == .jsonLines && keysDrop?.database == databases.imported,
                  "\(String(describing: keysDrop?.format)) \(String(describing: keysDrop?.database))")
            keysDrop?.closer.close()
            dismissSheets(of: controller)
        } else {
            check("redis transfer: the explorer has a row for the database files are dropped on", false)
        }
        connection.showsAllDatabases = showedAll

        // MARK: Copy
        guard let copy = controller.copyKeys(Array(keys.suffix(2)), from: connection, database: databases.source) else {
            check("redis transfer: the Copy Keys sheet opens", false)
            return
        }
        check("redis transfer: the Copy Keys sheet starts with the keys chosen, onto the same connection", copy.choice.scope == .selected
              && copy.targetID == connection.id)
        copy.targetDatabase = databases.source
        check("redis transfer: keys can't be copied onto themselves", copy.setupProblem?.hasPrefix("The keys would be copied onto themselves") == true)
        copy.targetDatabase = databases.copied
        let sameServer = await finishTransfer(copy.start(), in: controller)
        let copiedValues = await values(in: databases.copied, of: Array(keys.suffix(2)))
        check("redis transfer: keys are copied to another database of the same server with COPY",
              sameServer?.documents == 2 && sameServer?.parts == [TransferReport.Part(name: "Copied with COPY", documents: 2)]
                  && copiedValues == Array(original.suffix(2)),
              "\(sameServer?.parts.map(\.name) ?? []) \(sameServer?.issues.first?.message ?? "")")

        // A saved connection that isn't open: connected for the copy alone, and closed afterwards.
        guard var otherProfile = connection.saved.redis else { return }
        otherProfile.id = ConnectionProfile.ID(UUID())
        otherProfile.name = "Self-Test Copy Target"
        otherProfile.database = databases.other
        otherProfile.environment = .production
        var readOnlyProfile = otherProfile
        readOnlyProfile.id = ConnectionProfile.ID(UUID())
        readOnlyProfile.name = "Self-Test Read-Only Target"
        readOnlyProfile.isReadOnly = true
        let other = SavedConnection(redis: otherProfile)
        let readOnly = SavedConnection(redis: readOnlyProfile)
        let secrets = (try? await app.library.secrets(for: connection.id)) ?? ConnectionSecrets()
        try? await app.library.save(other, secrets: secrets)
        try? await app.library.save(readOnly, secrets: secrets)
        if let toOther = controller.copyKeys(matching: filter, from: connection) {
            check("redis transfer: Copy Keys To… offers every Redis connection in the library",
                  toOther.targets.contains { $0.id == other.id && !$0.isOpen } && toOther.targets.contains { $0.id == readOnly.id && $0.isReadOnly })
            toOther.chooseTarget(readOnly.id)
            check("redis transfer: a read-only connection can't be chosen as the target", toOther.targetID != readOnly.id)
            toOther.chooseTarget(other.id)
            check("redis transfer: another connection starts in its own database", toOther.targetID == other.id && toOther.targetDatabase == databases.other)
            check("redis transfer: a copy into a production connection asks for its name to be typed", toOther.question?.typesName == true)
            let operation = toOther.start()
            let report = await finishTransfer(operation, in: controller)
            let expectedPart = expectsWholeCopies ? "Copied whole with DUMP and RESTORE" : "Copied by type"
            check("redis transfer: keys are copied to a connection that isn't open, \(expectsWholeCopies ? "whole" : "by type, as the server has no DUMP")",
                  report?.documents == keys.count && report?.failed == 0 && report?.parts == [TransferReport.Part(name: expectedPart, documents: keys.count)]
                      && (expectsWholeCopies || report?.issues.contains { $0.message.hasPrefix("The source doesn’t have DUMP") } == true),
                  "\(report?.parts.map { "\($0.name): \($0.documents)" } ?? [failure(operation)]) \(report?.issues.first?.message ?? "")")
            check("redis transfer: …and every key arrives as it was", await values(in: databases.other) == original)
            check("redis transfer: the connection opened for the copy isn't left open", app.openRedisConnection(other.id) == nil)
        }

        // MARK: Tasks
        let csvFile = folder.appendingPathComponent("task.csv")
        if let location = try? TaskLocation(url: csvFile, isFolder: false, bookmarksFolder: true) {
            let export = TaskDefinition(name: "Self-test Redis keys", job: .redisExport(RedisExportTask(
                connectionID: connection.id, filter: filter, format: .keyList(CSVExportOptions(), includesMemory: false), destination: location)))
            app.tasks.save(export)
            app.tasks.run(export)
            check("redis transfer: a Redis export task runs in Operations", await waitFor(30) { app.tasks.library.lastRun(of: export.id) != nil })
            let run = app.tasks.library.lastRun(of: export.id)
            check("redis transfer: …on the window's open connection, counting keys",
                  run?.outcome == .succeeded && run?.documents == keys.count && FileManager.default.fileExists(atPath: csvFile.path) && export.job.unit == .keys,
                  "\(String(describing: run?.outcome))")
            let tasksState = TasksWindowState(model: app.tasks)
            check("redis transfer: the Tasks window names a Redis task's connection and database",
                  tasksState.summary(export).contains("\(connection.name) db\(databases.source)"), tasksState.summary(export))
            if let editor = RedisTaskEditorState(task: export, model: app.tasks) {
                check("redis transfer: the task editor reads the task", editor.kind == .export && editor.pattern == pattern && editor.format == .keyList)
                editor.pattern = "puggledb:selftest:transfer:s*"
                editor.save()
                var editedPattern = ""
                if case .redisExport(let edited)? = app.tasks.library[export.id]?.job { editedPattern = edited.filter.patternText }
                check("redis transfer: …and saves what was changed in it", editedPattern == "puggledb:selftest:transfer:s*", editedPattern)
            } else {
                check("redis transfer: the task editor reads the task", false)
            }
            app.tasks.edit { $0.remove([export.id]) }
        }
        if let location = try? TaskLocation(url: commandsFile, isFolder: false) {
            let uploadTask = TaskDefinition(name: "Self-test Redis upload", job: .redisUpload(RedisUploadTask(connectionID: other.id, file: location,
                                                                                                                 database: databases.other)))
            app.tasks.save(uploadTask)
            app.tasks.run(uploadTask)
            _ = await waitFor(30) { app.tasks.library.lastRun(of: uploadTask.id) != nil }
            let run = app.tasks.library.lastRun(of: uploadTask.id)
            check("redis transfer: a Redis task on a connection that isn't open connects with its saved settings, and closes after",
                  run?.outcome == .succeeded && run?.failed == expected.failed && app.openRedisConnection(other.id) == nil,
                  "\(String(describing: run?.outcome)), \(run?.documents ?? -1) ran")
            check("redis transfer: an upload task counts commands", uploadTask.job.unit == .commands)
            await app.library.delete([other.id])
            app.tasks.run(uploadTask)
            _ = await waitFor(30) { app.tasks.library.runs(of: uploadTask.id).count >= 2 }
            check("redis transfer: a Redis task whose connection was deleted fails, saying so",
                  app.tasks.library.lastRun(of: uploadTask.id)?.outcome == .failed("Its connection was deleted."),
                  "\(String(describing: app.tasks.library.lastRun(of: uploadTask.id)?.outcome))")
            app.tasks.edit { $0.remove([uploadTask.id]) }
        }
        if let saving = controller.exportKeys(matching: filter, in: connection) {
            saving.saveAsTask(in: folder, named: "Self-test saved Redis export")
            let saved = app.tasks.library.tasks.first { $0.name == "Self-test saved Redis export" }
            var isExport = false
            if case .redisExport(let task)? = saved?.job { isExport = task.connectionID == connection.id && task.filter.patternText == pattern }
            check("redis transfer: Save as Task… keeps the export as a task", isExport)
            if let saved { app.tasks.edit { $0.remove([saved.id]) } }
        }

        // MARK: Cleaning up
        await app.library.delete([other.id, readOnly.id])
        for database in Set(all) { await deleteSelfTestKeys(session, database: database) }
        await connection.refreshKeyspace()
        dismissSheets(of: controller)
        try? FileManager.default.removeItem(at: folder)
        workspace.treeSelection = .connection(connection.id)
    }
}
#endif
