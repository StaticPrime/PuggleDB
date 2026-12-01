import Foundation

/// SQL Server’s maintenance task made into its job, run through `TaskExecution.sqlServerSession`.
extension TaskExecution {
    func sqlServerMaintenance(_ task: SQLServerMaintenanceTask) async throws -> TaskJobResult {
        guard task.checksIntegrity || task.maintainsIndexes || task.updatesStatistics else {
            throw TransferError("The task has nothing to do: choose an integrity check, index maintenance or statistics.")
        }
        let session = try await sqlServerSession(task.connectionID)
        return try await SQLServerMaintenanceRun(task: task, session: session, stop: stop, progress: progress).run()
    }
}

/// One run of a maintenance task, database by database: DBCC CHECKDB, then each fragmented index reorganized or
/// rebuilt under the task’s thresholds, then statistics updated (those of indexes just rebuilt are fresh already and
/// left alone). Each operation is a statement of its own; one that fails is an issue and the run goes on. A stop ends
/// it between two operations. Damage found by an integrity check fails the run, naming the database.
struct SQLServerMaintenanceRun {
    let task: SQLServerMaintenanceTask
    let session: any SQLServerSession
    let stop: TransferStopSignal
    let progress: @Sendable (TransferProgress) -> Void

    typealias Admin = SQLServerServerAdmin

    /// A database to maintain, and whether it can be written (a read-only one is only checked).
    struct Target {
        var name: String
        var isReadOnly: Bool
    }

    /// What the run has done so far.
    struct Tally {
        var operations = 0
        var failed = 0
        var issues: [String] = []
        var output = TaskOutput()
        var damage: [String] = []
        var stopped = false

        mutating func issue(_ text: String) {
            failed += 1
            if issues.count < TaskRun.maxIssues { issues.append(text) }
        }
    }

    /// User databases the login can open (every online one but SQL Server’s own and snapshots), or those the task
    /// names, with whether each is read-only. A named database that isn’t there, or can’t be opened, is an issue.
    static func databasesQuery(named names: [String]) -> String {
        let filter = names.isEmpty
            ? "d.name NOT IN (N'master', N'tempdb', N'model', N'msdb') AND d.source_database_id IS NULL"
            : "d.name IN (" + names.map(Admin.literal).joined(separator: ", ") + ")"
        return """
            SELECT d.name, CONVERT(int, d.is_read_only) AS is_read_only, CONVERT(int, HAS_DBACCESS(d.name)) AS has_access, d.state_desc
            FROM sys.databases AS d
            WHERE \(filter)
            ORDER BY d.name
            """
    }

    func run() async throws -> TaskJobResult {
        if session.isReadOnly && (task.maintainsIndexes || task.updatesStatistics) {
            throw TransferError("This connection is read-only, so its indexes and statistics can’t be maintained. Leave only the integrity check, or use a connection that can write.")
        }
        var tally = Tally()
        let targets = try await databases(&tally)
        for target in targets {
            guard !stop.isStopped else {
                tally.stopped = true
                break
            }
            await maintain(target, &tally)
        }
        if stop.isStopped { tally.stopped = true }
        var result = TaskJobResult()
        result.documents = tally.operations
        result.failed = tally.failed
        result.issues = tally.issues
        result.output = tally.output.text
        if tally.stopped {
            result.outcome = .stopped
        } else if let first = tally.damage.first {
            result.outcome = .failed(tally.damage.count == 1 ? first : first + " " + "Other databases were damaged too; see the issues.")
        } else if tally.operations == 0 && tally.failed > 0 {
            result.outcome = .failed(tally.issues.first ?? "Nothing could be maintained.")
        }
        return result
    }

    /// The databases to maintain, in name order.
    func databases(_ tally: inout Tally) async throws -> [Target] {
        let rows = try await Admin.rows(Self.databasesQuery(named: task.databases), in: Admin.serverDatabase(session), session: session)
        var targets: [Target] = []
        var found: Set<String> = []
        for row in rows {
            guard let name = row.text("name") else { continue }
            found.insert(name)
            let state = row.trimmed("state_desc") ?? "ONLINE"
            if state != "ONLINE" {
                if !task.databases.isEmpty { tally.issue("\(name): The database is \(state.lowercased()), so it wasn’t maintained.") }
                continue
            }
            guard row.flag("has_access", otherwise: true) else {
                tally.issue("\(name): This login can’t open the database, so it wasn’t maintained.")
                continue
            }
            targets.append(Target(name: name, isReadOnly: row.flag("is_read_only")))
        }
        for name in task.databases where !found.contains(name) {
            tally.issue("\(name): The server has no database by this name, or this login can’t see it.")
        }
        return targets
    }

    func report(_ item: String, _ tally: Tally) {
        progress(TransferProgress(documents: tally.operations, item: item))
    }

    /// Runs one statement in a database, as an operation: done, or an issue.
    @discardableResult
    func operation(_ statement: String, in database: String, label: String, _ tally: inout Tally) async -> Bool {
        do {
            try await SQLServerAdminChange(batches: [statement], database: database).apply(session: session)
            tally.operations += 1
            return true
        } catch {
            tally.issue("\(label): \(TaskFailure.reason(error))")
            return false
        }
    }

    func maintain(_ target: Target, _ tally: inout Tally) async {
        let database = target.name
        if task.checksIntegrity {
            report("\(database): checking integrity", tally)
            do {
                let result = try await SQLServerHealth.checkIntegrity(of: database, options: SQLServerIntegrityCheckOptions(physicalOnly: task.physicalOnly),
                                                                      session: session)
                tally.operations += 1
                tally.output.append("\(database): \(result.summary)")
                if result.foundProblems {
                    tally.damage.append(result.summary)
                    tally.issue("\(database): \(result.summary)")
                }
            } catch {
                tally.issue("\(database), integrity check: \(TaskFailure.reason(error))")
            }
        }
        guard !target.isReadOnly else {
            if task.maintainsIndexes || task.updatesStatistics {
                tally.output.append("\(database): read-only, so its indexes and statistics were left as they are.")
            }
            return
        }
        var rebuilt: Set<String> = []
        if task.maintainsIndexes, !stop.isStopped {
            report("\(database): reading index fragmentation", tally)
            do {
                let thresholds = SQLServerIndexThresholds(reorganizeAbove: task.reorganizeAbove, rebuildAbove: task.rebuildAbove,
                                                          minimumPageCount: task.minimumPageCount)
                let indexes = try await SQLServerHealth.indexFragmentation(in: database, thresholds: thresholds, session: session)
                let options = SQLServerIndexMaintenanceOptions(online: task.rebuildsOnline)
                var counts = (rebuilt: 0, reorganized: 0)
                for index in indexes where index.recommendation != .none {
                    guard !stop.isStopped else { break }
                    guard let statement = SQLServerIndexStatements.statement(for: index, action: index.recommendation, options: options, server: session.server) else {
                        continue
                    }
                    let label = "\(database), \(index.table.displayName).\(index.index)"
                    report("\(database): \(index.recommendation == .rebuild ? "rebuilding" : "reorganizing") \(index.table.displayName).\(index.index)", tally)
                    if await operation(statement, in: database, label: label, &tally) {
                        if index.recommendation == .rebuild {
                            counts.rebuilt += 1
                            rebuilt.insert(index.table.displayName + "/" + index.index)
                        } else {
                            counts.reorganized += 1
                        }
                    }
                }
                tally.output.append("\(database): " + Self.indexSummary(rebuilt: counts.rebuilt, reorganized: counts.reorganized))
            } catch {
                tally.issue("\(database), index fragmentation: \(TaskFailure.reason(error))")
            }
        }
        if task.updatesStatistics, !stop.isStopped {
            if task.statisticsFullScan {
                report("\(database): reading statistics", tally)
                do {
                    let statistics = try await SQLServerHealth.statistics(in: database, session: session)
                    var updated = 0
                    for item in statistics where (item.modifications ?? 0) > 0 && !rebuilt.contains(item.table.displayName + "/" + item.name) {
                        guard !stop.isStopped else { break }
                        let statement = SQLServerHealthStatements.updateStatistics(table: item.table, statistics: item.name, sample: .fullScan,
                                                                                   persistSamplePercent: false, noRecompute: false).batches[0]
                        report("\(database): updating statistics \(item.table.displayName).\(item.name)", tally)
                        if await operation(statement, in: database, label: "\(database), \(item.table.displayName).\(item.name)", &tally) { updated += 1 }
                    }
                    tally.output.append("\(database): updated \(updated) statistics object\(updated == 1 ? "" : "s") with a full scan.")
                } catch {
                    tally.issue("\(database), statistics: \(TaskFailure.reason(error))")
                }
            } else {
                report("\(database): updating statistics", tally)
                if await operation("EXEC sys.sp_updatestats", in: database, label: "\(database), statistics", &tally) {
                    tally.output.append("\(database): updated the statistics whose rows changed.")
                }
            }
        }
    }

    /// “rebuilt 2 indexes and reorganized 1.”, “no index needed maintenance.”
    static func indexSummary(rebuilt: Int, reorganized: Int) -> String {
        guard rebuilt + reorganized > 0 else { return "no index needed maintenance." }
        var parts: [String] = []
        if rebuilt > 0 { parts.append("rebuilt \(rebuilt) index\(rebuilt == 1 ? "" : "es")") }
        if reorganized > 0 { parts.append("reorganized \(reorganized) index\(reorganized == 1 ? "" : "es")") }
        return TransferText.list(parts) + "."
    }
}
