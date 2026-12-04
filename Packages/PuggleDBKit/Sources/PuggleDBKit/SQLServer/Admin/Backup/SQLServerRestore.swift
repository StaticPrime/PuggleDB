import Foundation

// MARK: Options

/// How a restore plan is carried out: into which database, what happens to it and its files, and in what state it’s
/// left.
public struct SQLServerRestoreOptions: Hashable, Sendable {
    /// The database restored into: the backup’s own, a new one, or another to overwrite with `replaces`.
    public var targetDatabase: String
    /// Overwrites an existing database (WITH REPLACE).
    public var replaces: Bool
    /// The state the last step leaves the database in.
    public var recovery: SQLServerRestoreTask.Recovery
    /// The undo file on the server, for `.standby`.
    public var standbyFile: String?
    /// Where the backup’s files go on this server, by logical name (WITH MOVE); a file not listed keeps its path.
    public var fileMoves: [SQLServerRestoreTask.FileMove]
    /// Closes other connections to the database first (SINGLE_USER WITH ROLLBACK IMMEDIATE, in the same batch as the
    /// first step so no one takes the database in between), and opens it to everyone again afterwards, whatever happens.
    public var closesConnections: Bool
    /// Keeps the database’s replication settings (KEEP_REPLICATION); only with `.recovery`.
    public var keepsReplication: Bool
    /// Leaves the restored database open only to db_owner, dbcreator and sysadmin members (RESTRICTED_USER).
    public var restrictsAccess: Bool
    /// Checks the backups’ checksums as they’re read (CHECKSUM).
    public var checksum: Bool
    /// Goes on past damaged pages (CONTINUE_AFTER_ERROR), for getting what can be got out of a damaged backup.
    public var continuesAfterError: Bool
    /// How often the server reports progress, in percent (STATS).
    public var statsPercent: Int

    public init(targetDatabase: String, replaces: Bool = false, recovery: SQLServerRestoreTask.Recovery = .recovery, standbyFile: String? = nil,
                fileMoves: [SQLServerRestoreTask.FileMove] = [], closesConnections: Bool = true, keepsReplication: Bool = false, restrictsAccess: Bool = false,
                checksum: Bool = false, continuesAfterError: Bool = false, statsPercent: Int = 5) {
        self.targetDatabase = targetDatabase
        self.replaces = replaces
        self.recovery = recovery
        self.standbyFile = standbyFile
        self.fileMoves = fileMoves
        self.closesConnections = closesConnections
        self.keepsReplication = keepsReplication
        self.restrictsAccess = restrictsAccess
        self.checksum = checksum
        self.continuesAfterError = continuesAfterError
        self.statsPercent = statsPercent
    }
}

/// A restore plan as T-SQL: batches that run one after another on one connection in master, and a clean-up batch that
/// runs after them whatever happened.
public struct SQLServerRestoreScript: Hashable, Sendable {
    /// One batch: a tail-log backup or a restore step.
    public struct Batch: Hashable, Sendable {
        /// The batch’s T-SQL.
        public var sql: String
        /// What it does, for progress and for a failure’s sentence: "Restore the full backup of Nov 29, 2026 at 2:00 AM".
        public var description: String
        /// The plan step it restores; nil for taking the tail-log backup.
        public var stepIndex: Int?

        public init(sql: String, description: String, stepIndex: Int?) {
            self.sql = sql
            self.description = description
            self.stepIndex = stepIndex
        }
    }

    /// The database restored into.
    public var database: String
    /// The batches, in order.
    public var batches: [Batch]
    /// Opens the database to everyone again (MULTI_USER) if it was left in single-user mode; run after the batches
    /// even when one fails. Nil when connections aren’t closed.
    public var cleanup: String?

    public init(database: String, batches: [Batch], cleanup: String? = nil) {
        self.database = database
        self.batches = batches
        self.cleanup = cleanup
    }

    /// The whole script as one text for the preview, batches separated by GO.
    public var text: String {
        var parts = batches.map { SQLServerScriptText.comment($0.description) + "\n" + $0.sql }
        if let cleanup { parts.append("-- Always, even when a step fails: open the database to everyone again\n" + cleanup) }
        return parts.joined(separator: "\nGO\n\n") + "\nGO\n"
    }
}

/// How far a restore has got.
public struct SQLServerRestoreProgress: Hashable, Sendable {
    /// The batch running, from 0.
    public var batch: Int
    /// How many batches the restore runs.
    public var batchCount: Int
    /// How much of that batch is done, as the server reports it.
    public var percent: Int
    /// What the batch running does.
    public var description: String

    public init(batch: Int, batchCount: Int, percent: Int, description: String) {
        self.batch = batch
        self.batchCount = batchCount
        self.percent = percent
        self.description = description
    }

    /// The share of the whole restore done, from 0 to 1.
    public var fraction: Double {
        guard batchCount > 0 else { return 1 }
        return min((Double(batch) + Double(min(max(percent, 0), 100)) / 100) / Double(batchCount), 1)
    }
}

/// What a restore did.
public struct SQLServerRestoreResult: Hashable, Sendable {
    /// The database restored into.
    public var database: String
    /// Every message the server sent, in order.
    public var messages: [RelationalMessage]
    /// "Restored shop_copy from 3 backups." with what the server said it processed.
    public var summary: String

    public init(database: String, messages: [RelationalMessage] = [], summary: String = "") {
        self.database = database
        self.messages = messages
        self.summary = summary
    }
}

// MARK: Restoring

/// Restores: plans made into T-SQL with the safe handling SQL Server needs, file moves between servers, and running the
/// script with progress.
public enum SQLServerRestore {
    /// Why a plan can’t be restored with `options` on this server, as sentences; empty when it can. `targetExists` says
    /// whether the target database is on the server already.
    public static func problems(_ plan: SQLServerRestorePlan, options: SQLServerRestoreOptions, server: SQLServerServerInfo, targetExists: Bool) -> [String] {
        if let reason = SQLServerBackup.unavailableReason(server: server) { return [reason] }
        var problems: [String] = []
        if let problem = plan.problem { problems.append(problem) } else if plan.steps.isEmpty { problems.append("The plan has no backups to restore.") }
        let target = options.targetDatabase.trimmingCharacters(in: .whitespaces)
        if target.isEmpty { problems.append("Enter the name of the database to restore into.") }
        if ["master", "tempdb"].contains(target.lowercased()) {
            problems.append("PuggleDB doesn’t restore \(target.lowercased()): master needs the server started in single-user mode, and tempdb is made anew "
                            + "at every start.")
        }
        if targetExists, !options.replaces, plan.tailLog == nil, !RelationalDatabaseNames.areSame(target, plan.sourceDatabase, sqlServer: server) {
            problems.append("\(target) is already on the server: choose to overwrite it (WITH REPLACE), or restore under another name.")
        }
        if options.recovery == .standby, (options.standbyFile ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
            problems.append("Choose the standby file on the server, where SQL Server keeps what it undid.")
        }
        if options.keepsReplication, options.recovery != .recovery {
            problems.append("Replication settings can only be kept when the database is recovered (WITH RECOVERY).")
        }
        if server.isManagedInstance {
            if plan.steps.count > 1 || plan.tailLog != nil {
                problems.append("Managed Instance restores only a full backup from a URL, so differential and log backups can’t be applied here.")
            }
            if plan.steps.contains(where: { $0.backup.devices.contains { $0.kind != .url } }) {
                problems.append("Managed Instance restores only from URLs (Azure Blob Storage), not from files.")
            }
            if targetExists { problems.append("Managed Instance can’t restore over an existing database: drop \(target) first, or restore under another name.") }
        } else {
            let style = SQLServerPathStyle(server: server)
            for move in options.fileMoves {
                if let problem = SQLServerServerPath.problem(move.path, style: style) { problems.append("\(move.logicalName): " + problem) }
            }
            let paths = options.fileMoves.map { $0.path.lowercased() }
            if Set(paths).count < paths.count { problems.append("Two of the backup’s files would go to the same path.") }
        }
        return problems
    }

    /// The plan as T-SQL. Batch 1 closes other connections (when asked) together with the first statement — the
    /// tail-log backup, else the first restore — so nothing can take the database between them; each later step is a
    /// batch of its own (the database is restoring, so no one can connect); the clean-up batch opens the database to
    /// everyone again. Every step but the last is WITH NORECOVERY; the last leaves the database as `options` says.
    /// Managed Instance gets a bare `RESTORE DATABASE … FROM URL`, the only form it takes. BACKUP and RESTORE take only
    /// constants and variables, so a path or name one literal can’t hold is set in a variable at the batch’s start.
    /// Throws the first of `problems` (as if the target weren’t on the server).
    public static func script(_ plan: SQLServerRestorePlan, options: SQLServerRestoreOptions, server: SQLServerServerInfo,
                              clock: SQLServerServerClock) throws -> SQLServerRestoreScript {
        if let problem = problems(plan, options: options, server: server, targetExists: false).first { throw SQLServerToolsError(.invalid, problem) }
        let target = options.targetDatabase.trimmingCharacters(in: .whitespaces)
        let name = AdminDataSQL.name(target)
        let words = { (date: Date) in AdminDataTime.words(date, zone: clock.timeZone, locale: Locale(identifier: "en_US_POSIX")) }
        if server.isManagedInstance {
            let step = plan.steps[0]
            var variables = TSQLVariables()
            let from = step.backup.fromSQL(&variables)
            return SQLServerRestoreScript(database: target, batches: [
                .init(sql: variables.statement("RESTORE DATABASE \(name) \(from);"), description: description(of: step, words: words), stepIndex: 0),
            ])
        }
        let closeConnections = options.closesConnections
            ? "IF DATABASEPROPERTYEX(\(AdminDataSQL.literal(target)), 'Status') = N'ONLINE'\n    ALTER DATABASE \(name) SET SINGLE_USER WITH ROLLBACK IMMEDIATE;\n" : ""
        var batches: [SQLServerRestoreScript.Batch] = []
        if let tailLog = plan.tailLog {
            var variables = TSQLVariables()
            let destination = tailLog.destination.sql(&variables)
            var items = ["NORECOVERY", "INIT", "NAME = " + variables.text(String("\(plan.sourceDatabase) tail-log backup".prefix(128)))]
            if tailLog.noTruncate { items.insert("NO_TRUNCATE", at: 1) }
            items.append("STATS = \(max(min(options.statsPercent, 100), 1))")
            let backup = "BACKUP LOG \(AdminDataSQL.name(plan.sourceDatabase)) TO \(destination)\n    WITH " + items.joined(separator: ", ") + ";"
            batches.append(.init(sql: variables.statement(closeConnections + backup), description: "Back up the tail of \(plan.sourceDatabase)’s log", stepIndex: nil))
        }
        for (index, step) in plan.steps.enumerated() {
            let isFirst = index == 0
            let isLast = index == plan.steps.count - 1
            var variables = TSQLVariables()
            let from = step.isTailLog ? "FROM " + plan.tailLog!.destination.sql(&variables) : step.backup.fromSQL(&variables)
            var items = ["FILE = \(step.isTailLog ? 1 : step.backup.position)"]
            if isFirst {
                for move in options.fileMoves {
                    let logicalName = variables.text(move.logicalName)
                    items.append("MOVE \(logicalName) TO \(variables.text(move.path))")
                }
                if options.replaces { items.append("REPLACE") }
            }
            if isLast {
                switch options.recovery {
                case .recovery: items.append("RECOVERY")
                case .noRecovery: items.append("NORECOVERY")
                case .standby: items.append("STANDBY = " + variables.text(options.standbyFile ?? ""))
                }
            } else {
                items.append("NORECOVERY")
            }
            if let stopAt = step.stopAt { items.append("STOPAT = " + AdminDataSQL.literal(clock.serverTime(stopAt))) }
            if isLast, options.keepsReplication { items.append("KEEP_REPLICATION") }
            if isLast, options.restrictsAccess { items.append("RESTRICTED_USER") }
            if options.checksum, !step.isTailLog { items.append("CHECKSUM") }
            if options.continuesAfterError { items.append("CONTINUE_AFTER_ERROR") }
            items.append("STATS = \(max(min(options.statsPercent, 100), 1))")
            let verb = step.backup.type == .log ? "RESTORE LOG" : "RESTORE DATABASE"
            let restore = "\(verb) \(name) \(from)\n    WITH " + items.joined(separator: ",\n         ") + ";"
            let prefix = isFirst && plan.tailLog == nil ? closeConnections : ""
            batches.append(.init(sql: variables.statement(prefix + restore), description: description(of: step, words: words), stepIndex: index))
        }
        let cleanup = options.closesConnections ? """
            IF DATABASEPROPERTYEX(\(AdminDataSQL.literal(target)), 'Status') = N'ONLINE' AND DATABASEPROPERTYEX(\(AdminDataSQL.literal(target)), 'UserAccess') = N'SINGLE_USER'
                ALTER DATABASE \(name) SET MULTI_USER;
            """ : nil
        return SQLServerRestoreScript(database: target, batches: batches, cleanup: cleanup)
    }

    /// `RESTORE DATABASE [shop] WITH RECOVERY;`: brings a database left restoring (after WITH NORECOVERY) online with
    /// what it has.
    public static func recoverSQL(_ database: String) -> String {
        "RESTORE DATABASE \(AdminDataSQL.name(database)) WITH RECOVERY;"
    }

    /// Where the backup’s files go when restoring `sourceDatabase`’s backup as `targetDatabase` on this server: only the
    /// files that must move are listed. A file keeps its path when it’s written in this server’s style and the database
    /// keeps its name, as `server`’s collation compares names (the usual collations’ rule without one); otherwise (a
    /// Windows backup on Linux, a copy under a new name, or `relocatesAll`) it goes to the default data or log folder,
    /// renamed after the target (`shop.mdf` → `shop_copy.mdf`), without two files on one path.
    public static func fileMoves(for files: [SQLServerBackupFile], sourceDatabase: String, targetDatabase: String, folders: SQLServerServerFolders,
                                 server: SQLServerServerInfo? = nil, relocatesAll: Bool = false) -> [SQLServerRestoreTask.FileMove] {
        let renames = !RelationalDatabaseNames.areSame(sourceDatabase, targetDatabase, sqlServer: server)
        var taken: Set<String> = []
        var moves: [SQLServerRestoreTask.FileMove] = []
        for file in files where file.isPresent {
            let keeps = !relocatesAll && !renames && SQLServerPathStyle.of(file.physicalName) == folders.style
            if keeps {
                taken.insert(file.physicalName.lowercased())
                continue
            }
            var name = SQLServerServerPath.lastComponent(file.physicalName)
            if name.isEmpty { name = file.logicalName }
            if renames { name = renamed(name, from: sourceDatabase, to: targetDatabase) }
            let folder = file.kind == .log ? folders.log : folders.data
            var path = SQLServerServerPath.join(folder, name, style: folders.style)
            var number = 2
            while taken.contains(path.lowercased()) {
                let base = SQLServerServerPath.baseName(name)
                let ext = SQLServerServerPath.pathExtension(name)
                path = SQLServerServerPath.join(folder, base + "_\(number)" + (ext.isEmpty ? "" : "." + ext), style: folders.style)
                number += 1
            }
            taken.insert(path.lowercased())
            moves.append(SQLServerRestoreTask.FileMove(logicalName: file.logicalName, path: path))
        }
        return moves
    }

    /// Runs a restore script on a connection of its own to master (the session’s database on Azure), reporting each
    /// batch’s progress from the server’s “n percent processed.” messages. The batches stop at the first that fails; the
    /// clean-up batch runs anyway (on a new connection when the first one broke), also when the restore is cancelled.
    /// Throws a sentence naming the step that failed and what was done before it.
    public static func run(_ script: SQLServerRestoreScript, session: any SQLServerSession,
                           progress: @escaping @Sendable (SQLServerRestoreProgress) -> Void = { _ in }) async throws -> SQLServerRestoreResult {
        if let reason = SQLServerBackup.unavailableReason(server: session.server) { throw SQLServerToolsError(.unavailable, reason) }
        let database = AdminDataSQL.serverDatabase(session)
        let connection = try await session.openConnection(database: database)
        var messages: [RelationalMessage] = []
        var failure: (index: Int, reason: String, message: RelationalMessage?)?
        var thrown: (any Error)?
        for (index, batch) in script.batches.enumerated() {
            progress(SQLServerRestoreProgress(batch: index, batchCount: script.batches.count, percent: 0, description: batch.description))
            do {
                // A step the server chose as a deadlock’s victim restored nothing (closing connections first is
                // harmless twice), so it runs again.
                let errors = try await AdminDataRunning.run(batch.sql, on: connection, repeatable: true) { message in
                    messages.append(message)
                    if let percent = AdminDataRunning.percent(in: message) {
                        progress(SQLServerRestoreProgress(batch: index, batchCount: script.batches.count, percent: percent, description: batch.description))
                    }
                }
                if !errors.isEmpty {
                    failure = (index, AdminDataFailure.reason(of: errors), errors.first)
                    break
                }
            } catch {
                thrown = error
                failure = (index, (error as? any LocalizedError)?.errorDescription ?? error.localizedDescription, nil)
                break
            }
        }
        if let cleanup = script.cleanup {
            let broken = thrown != nil
            await Task {
                if broken {
                    if let fresh = try? await session.openConnection(database: database) {
                        _ = try? await fresh.execute(cleanup)
                        await fresh.close()
                    }
                } else {
                    _ = try? await connection.execute(cleanup)
                }
            }.value
        }
        await connection.close()
        if let thrown, thrown is CancellationError { throw thrown }
        if let failure {
            let done = script.batches.prefix(failure.index).map { $0.description.lowercasedFirst }
            let before = done.isEmpty ? "Nothing was restored." : "Done before it: " + AdminDataText.list(done) + "."
            let left = failure.index > 0 ? " \(script.database) may be left restoring: restore the rest, or recover it as it is "
                + "(\(recoverSQL(script.database)))." : ""
            throw SQLServerToolsError(.failed, "Restoring \(script.database) stopped at step \(failure.index + 1) of \(script.batches.count) "
                                      + "(\(script.batches[failure.index].description.lowercasedFirst)): \(failure.reason) \(before)\(left)",
                                      serverMessage: failure.message)
        }
        progress(SQLServerRestoreProgress(batch: script.batches.count, batchCount: script.batches.count, percent: 100, description: "Done"))
        let restores = script.batches.filter { $0.stepIndex != nil }.count
        return SQLServerRestoreResult(database: script.database, messages: messages,
                                      summary: "Restored \(script.database) from \(AdminDataText.count(restores, "backup")).")
    }

    // MARK: Pieces

    static func description(of step: SQLServerRestoreStep, words: (Date) -> String) -> String {
        if step.isTailLog { return "Restore the tail-log backup" + (step.stopAt.map { " to " + words($0) } ?? "") }
        let kind = step.backup.type == .log ? "log" : step.backup.type.displayName.lowercased()
        let when = step.backup.finished.map { " of " + words($0) } ?? ""
        return "Restore the \(kind) backup\(when)" + (step.stopAt.map { " to " + words($0) } ?? "")
    }

    /// A file name with the source database’s name replaced by the target’s ("shop_log.ldf" → "shop_copy_log.ldf"), or
    /// the target’s name put in front when the file’s name doesn’t contain the source’s.
    static func renamed(_ name: String, from source: String, to target: String) -> String {
        if let range = name.range(of: source, options: .caseInsensitive) {
            return name.replacingCharacters(in: range, with: target)
        }
        return target + "_" + name
    }
}

// MARK: Running long statements

/// Running backups, restores and other long statements on a connection of their own, with their messages.
enum AdminDataRunning {
    /// Runs `sql` and hands every message to `message` (other messages as they arrive, errors once the run ends);
    /// returns the error messages (a T-SQL batch goes on after some errors, so they don’t end the run). A batch the
    /// server chose as a deadlock’s victim runs again when that can’t do anything twice (`SQLServerDeadlockRetry`), or
    /// when `repeatable` says it can (a backup or restore step the deadlock stopped did nothing); the failed attempt’s
    /// errors are left out.
    static func run(_ sql: String, on connection: any RelationalConnection, options: RelationalExecuteOptions = AdminDataSQL.longRunning,
                    repeatable: Bool = false, message: (RelationalMessage) -> Void) async throws -> [RelationalMessage] {
        var attempt = 1
        while true {
            var errors: [RelationalMessage] = []
            for try await event in connection.run(sql, parameters: [], options: options) {
                guard case .message(let found) = event else { continue }
                if found.isError { errors.append(found) } else { message(found) }
            }
            // Stopped between its events, a run ends without an error, as if it had finished.
            try Task.checkCancellation()
            if attempt < SQLServerDeadlockRetry.attempts, errors.contains(where: SQLServerDeadlockRetry.isVictim),
               repeatable || SQLServerDeadlockRetry.canRepeat(sql) {
                attempt += 1
                try await Task.sleep(for: SQLServerDeadlockRetry.pause(before: attempt))
                continue
            }
            errors.forEach(message)
            return errors
        }
    }

    /// The percentage in SQL Server’s “n percent processed.” message (3211), or nil for any other message.
    static func percent(in message: RelationalMessage) -> Int? {
        guard !message.isError else { return nil }
        let text = message.message.trimmingCharacters(in: .whitespaces)
        guard message.number == 3211 || text.hasSuffix("percent processed.") else { return nil }
        return Int(text.prefix { $0.isNumber })
    }

    /// What SQL Server’s “… successfully processed n pages in s seconds (r MB/sec).” message (3014) says: pages, seconds
    /// and speed; nil for any other message.
    static func processed(in message: RelationalMessage) -> (pages: Int, seconds: Double, megabytesPerSecond: Double)? {
        let text = message.message
        guard let processed = text.range(of: "successfully processed ") else { return nil }
        let rest = text[processed.upperBound...]
        let numbers = rest.split(whereSeparator: { !($0.isNumber || $0 == ".") }).compactMap { Double($0) }
        guard numbers.count >= 3 else { return nil }
        return (Int(numbers[0]), numbers[1], numbers[2])
    }
}

extension String {
    /// The text with its first letter in lower case, to go inside a sentence.
    fileprivate var lowercasedFirst: String {
        prefix(1).lowercased() + dropFirst()
    }
}
