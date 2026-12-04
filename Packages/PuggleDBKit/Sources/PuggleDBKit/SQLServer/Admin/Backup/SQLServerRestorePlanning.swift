import Foundation

// MARK: Plans

/// The point a restore brings a database to.
public enum SQLServerRestorePoint: Hashable, Sendable {
    /// The newest point the backups (and a tail-log backup, when there is one) reach.
    case latest
    /// A moment in the log, in the server’s time (STOPAT).
    case time(Date)
}

/// A backup of the tail of the log, taken just before a restore over the same database so the changes since the newest
/// log backup aren’t lost. It leaves the database restoring (NORECOVERY).
public struct SQLServerTailLogBackup: Hashable, Sendable {
    /// Where it goes on the server.
    public var destination: SQLServerBackupDevice
    /// Backs up what it can of a damaged database (NO_TRUNCATE), whose data files may be gone.
    public var noTruncate: Bool

    public init(destination: SQLServerBackupDevice, noTruncate: Bool = false) {
        self.destination = destination
        self.noTruncate = noTruncate
    }
}

/// One step of a restore plan: a backup to restore, and why it’s there.
public struct SQLServerRestoreStep: Hashable, Sendable, Identifiable {
    /// The backup restored; for the tail-log step, a backup set yet to be taken, which has no files’ details.
    public var backup: SQLServerBackupSet
    /// Whether this step is the tail-log backup the plan takes first, then restores last.
    public var isTailLog: Bool
    /// Where the restore stops inside this log backup (STOPAT), on the last step of a point-in-time plan.
    public var stopAt: Date?
    /// Why the backup is in the plan, as a sentence.
    public var reason: String

    /// The backup’s identity.
    public var id: String { backup.id }

    public init(backup: SQLServerBackupSet, isTailLog: Bool = false, stopAt: Date? = nil, reason: String) {
        self.backup = backup
        self.isTailLog = isTailLog
        self.stopAt = stopAt
        self.reason = reason
    }
}

/// The backups a restore needs, in order, built from msdb’s history or from backup files: a full backup, maybe a
/// differential based on it, then the log backups that continue from it, and a tail-log backup when the point needs
/// one.
public struct SQLServerRestorePlan: Hashable, Sendable {
    /// The database the backups are of.
    public var sourceDatabase: String
    /// The point it restores to.
    public var point: SQLServerRestorePoint
    /// The steps, in the order they’re restored. Empty when there’s a `problem`.
    public var steps: [SQLServerRestoreStep]
    /// The tail-log backup to take before restoring; it’s also the last step.
    public var tailLog: SQLServerTailLogBackup?
    /// Things to know that don’t stop the restore: backups left out and why, encryption, forks.
    public var warnings: [String]
    /// Why no restore is possible to the point asked for, as a sentence; nil for a plan that can run.
    public var problem: String?
    /// The span of times the backups can restore to (from the earliest full backup’s end to the newest log backup’s,
    /// or to now with a tail-log backup); nil without a full backup.
    public var restorableRange: ClosedRange<Date>?

    public init(sourceDatabase: String, point: SQLServerRestorePoint, steps: [SQLServerRestoreStep] = [], tailLog: SQLServerTailLogBackup? = nil,
                warnings: [String] = [], problem: String? = nil, restorableRange: ClosedRange<Date>? = nil) {
        self.sourceDatabase = sourceDatabase
        self.point = point
        self.steps = steps
        self.tailLog = tailLog
        self.warnings = warnings
        self.problem = problem
        self.restorableRange = restorableRange
    }

    /// Whether the plan can run.
    public var isRunnable: Bool { problem == nil && !steps.isEmpty }
}

/// Backups on a time line, for choosing a point to restore to: full and differential backups as moments, and the
/// spans the log backups cover without a gap.
public struct SQLServerRestoreTimeline: Hashable, Sendable {
    /// When each full backup finished (where a restore can stop without any log).
    public var fullBackups: [Date]
    /// When each differential backup finished.
    public var differentialBackups: [Date]
    /// Spans of unbroken log backups that start at a full backup’s end: any moment inside one can be restored to.
    public var logCoverage: [ClosedRange<Date>]

    public init(fullBackups: [Date] = [], differentialBackups: [Date] = [], logCoverage: [ClosedRange<Date>] = []) {
        self.fullBackups = fullBackups
        self.differentialBackups = differentialBackups
        self.logCoverage = logCoverage
    }

    /// Whether a restore can stop at `date`: a full or differential backup’s end, or inside the log’s coverage.
    public func canRestore(to date: Date) -> Bool {
        fullBackups.contains(date) || differentialBackups.contains(date) || logCoverage.contains { $0.contains(date) }
    }
}

// MARK: Planning

/// Builds restore plans from backup sets, as SQL Server needs them: the newest full backup that finished before the
/// point, the newest differential based on it, then the log backups whose LSNs continue from there on one recovery
/// fork, up to the one holding the point; and a tail-log backup when the point is past the newest log backup and the
/// database can give one. Each step says why it’s there.
public enum SQLServerRestorePlanner {
    /// A plan to restore `database` (the newest family of that name among `sets`, as `server`’s collation compares
    /// names; nil: the database of the newest full backup) to `point`. `tailLog` is the tail-log backup to take when the
    /// point needs one, which only a restore over the same online database in the full or bulk-logged recovery model
    /// can; without it, a point past the newest log backup is a `problem`. Times in sentences are written in `timeZone`
    /// (the server’s) and `locale`.
    public static func plan(_ sets: [SQLServerBackupSet], database: String? = nil, server: SQLServerServerInfo? = nil, to point: SQLServerRestorePoint,
                            tailLog: SQLServerTailLogBackup? = nil, timeZone: TimeZone = .current, locale: Locale = .current) -> SQLServerRestorePlan {
        let words = { (date: Date) in AdminDataTime.words(date, zone: timeZone, locale: locale) }
        let (candidates, name, familyWarnings) = family(sets, database: database, server: server)
        var warnings = familyWarnings
        var plan = SQLServerRestorePlan(sourceDatabase: name, point: point)
        let usable = candidates.filter { set in
            if set.isDamaged {
                warnings.append("The \(set.type.displayName.lowercased()) backup of \(set.finished.map(words) ?? "unknown date") is marked damaged, so it was left out.")
                return false
            }
            if !set.isRestorable, !set.devices.isEmpty {
                warnings.append("The \(set.type.displayName.lowercased()) backup of \(set.finished.map(words) ?? "unknown date") was striped across "
                                + "\(set.familyCount) files and only \(set.devices.count) are known, so it was left out.")
                return false
            }
            return set.finished != nil && set.lastLSN != nil
        }
        let fulls = usable.filter { $0.type == .full }.sorted { $0.finished! < $1.finished! }
        let logs = usable.filter { $0.type == .log }.sorted { ($0.firstLSN!, $0.finished!) < ($1.firstLSN!, $1.finished!) }
        plan.restorableRange = range(fulls: fulls, logs: logs, sets: usable, tailLog: tailLog)
        if usable.contains(where: { [.partial, .partialDifferential, .file, .fileDifferential].contains($0.type) }) {
            warnings.append("File, filegroup and partial backups were left out: PuggleDB restores whole databases.")
        }
        guard !fulls.isEmpty else {
            plan.problem = name.isEmpty ? "The backups hold no full backup, which every restore starts from."
                : "There’s no full backup of \(name), which every restore starts from."
            plan.warnings = warnings
            return plan
        }
        let target: Date? = if case .time(let date) = point { date } else { nil }
        // The newest full backup that finished by the point.
        guard let base = target.map({ t in fulls.last { $0.finished! <= t } }) ?? fulls.last else {
            plan.problem = "No full backup of \(name) finished by \(words(target!)): the first one finished \(words(fulls[0].finished!))."
            plan.warnings = warnings
            return plan
        }
        var steps = [SQLServerRestoreStep(backup: base, reason: fullReason(base, target: target, words: words))]
        if base.isEncrypted { warnings.append("The backups are encrypted: this server needs the certificate or key they were encrypted with.") }
        // The newest differential of that full backup, by the point.
        let differentials = usable.filter { set in
            set.type == .differential && set.differentialBaseGUID != nil && set.differentialBaseGUID == base.backupSetGUID
                && target.map { set.finished! <= $0 } ?? true
        }
        var dataEnd = base
        if let differential = differentials.max(by: { $0.finished! < $1.finished! }) {
            steps.append(SQLServerRestoreStep(backup: differential, reason: "The newest differential backup of that full backup, taken "
                                              + "\(words(differential.finished!)): it holds every change since the full backup, so the log backups "
                                              + "before it aren’t needed."))
            dataEnd = differential
        }
        // The log backups that continue from the data backup’s end, one recovery fork at a time.
        var chain: [SQLServerBackupSet] = []
        var position = dataEnd.lastLSN!
        var fork = dataEnd.lastRecoveryForkGUID
        var reachedTarget = target.map { dataEnd.finished! >= $0 } ?? false
        var skippedForks = false
        while !reachedTarget {
            let continuing = logs.filter { log in
                let starts = chain.isEmpty ? log.firstLSN! <= position && position < log.lastLSN! : log.firstLSN! == position
                return starts && log.lastLSN! > position
            }
            let onFork = continuing.filter { fork == nil || $0.firstRecoveryForkGUID == nil || $0.firstRecoveryForkGUID == fork }
            if onFork.count < continuing.count { skippedForks = true }
            // Regular log backups carry the chain; a copy-only one is used only where nothing else continues it.
            guard let next = onFork.first(where: { !$0.isCopyOnly }) ?? onFork.first else { break }
            chain.append(next)
            position = next.lastLSN!
            fork = next.lastRecoveryForkGUID ?? fork
            if let target, next.finished! >= target { reachedTarget = true }
        }
        if skippedForks {
            warnings.append("Some log backups belong to another restore of \(name) (a different recovery fork), so they were left out.")
        }
        let skippedCopyOnly = logs.filter { $0.isCopyOnly && !chain.contains($0) && $0.finished! > dataEnd.finished! }
        if !skippedCopyOnly.isEmpty {
            warnings.append("\(AdminDataText.count(skippedCopyOnly.count, "copy-only log backup")) \(skippedCopyOnly.count == 1 ? "isn’t" : "aren’t") "
                            + "needed: the regular log backups hold the same changes.")
        }
        if target == nil, let later = logs.last(where: { !$0.isCopyOnly && $0.finished! > (chain.last ?? dataEnd).finished! && !chain.contains($0) }) {
            warnings.append("The log backup of \(words(later.finished!)) doesn’t continue the chain (a log backup between them is missing), "
                            + "so the restore ends earlier.")
        }
        for (index, log) in chain.enumerated() {
            let isLast = index == chain.count - 1
            var reason = index == 0
                ? "The first log backup after the \(dataEnd.type == .differential ? "differential" : "full") backup: it holds the log from where that backup ended."
                : "Continues the log from the previous backup."
            var stop: Date?
            if isLast, let target, log.finished! >= target {
                if log.hasBulkLoggedData {
                    plan.problem = "The log backup that holds \(words(target)) has bulk-logged changes, so it can only be restored whole: choose a time "
                        + "outside it, or restore to its end (\(words(log.finished!)))."
                }
                stop = target
                reason += " It holds \(words(target)), so the restore stops there (STOPAT)."
            }
            steps.append(SQLServerRestoreStep(backup: log, stopAt: stop, reason: reason))
        }
        let lastEnd = (chain.last ?? dataEnd).finished!
        if let target, !reachedTarget {
            if let tailLog {
                plan.tailLog = tailLog
                steps.append(tailStep(tailLog, database: name, after: chain.last ?? dataEnd, stopAt: target, words: words))
            } else if plan.problem == nil {
                plan.problem = "The newest log backup that continues the chain ends \(words(lastEnd)), so \(name) can’t be restored to \(words(target)): "
                    + "take a log backup first, or restore over \(name) itself with a tail-log backup."
            }
        } else if target == nil, let tailLog {
            plan.tailLog = tailLog
            steps.append(tailStep(tailLog, database: name, after: chain.last ?? dataEnd, stopAt: nil, words: words))
        }
        plan.steps = plan.problem == nil ? steps : []
        plan.warnings = warnings
        return plan
    }

    /// The time line of `database`’s backups (the newest family of that name, as `server`’s collation compares names;
    /// nil: the database of the newest full backup): full and differential backups, and the spans unbroken log backups
    /// cover from each full backup’s end.
    public static func timeline(_ sets: [SQLServerBackupSet], database: String? = nil, server: SQLServerServerInfo? = nil) -> SQLServerRestoreTimeline {
        let usable = family(sets, database: database, server: server).sets.filter { !$0.isDamaged && $0.finished != nil && $0.lastLSN != nil }
        let fulls = usable.filter { $0.type == .full }.sorted { $0.finished! < $1.finished! }
        let logs = usable.filter { $0.type == .log && !$0.isCopyOnly }.sorted { $0.firstLSN! < $1.firstLSN! }
        var coverage: [ClosedRange<Date>] = []
        for full in fulls {
            var position = full.lastLSN!
            var end = full.finished!
            var first = true
            while let next = logs.first(where: { first ? $0.firstLSN! <= position && position < $0.lastLSN! : $0.firstLSN! == position }) {
                position = next.lastLSN!
                end = max(end, next.finished!)
                first = false
            }
            if end > full.finished! { coverage.append(full.finished!...end) }
        }
        return SQLServerRestoreTimeline(fullBackups: fulls.map { $0.finished! },
                                        differentialBackups: usable.filter { $0.type == .differential }.map { $0.finished! }.sorted(),
                                        logCoverage: merged(coverage))
    }

    // MARK: Pieces

    /// The sets of one database family: of `database` (or, without one, of the newest full backup’s database), its
    /// name compared as `server`’s collation compares names (the usual collations’ rule without one), and of those the
    /// family with the newest full backup, with a warning when more than one family has that name.
    static func family(_ sets: [SQLServerBackupSet], database: String?, server: SQLServerServerInfo? = nil)
        -> (sets: [SQLServerBackupSet], name: String, warnings: [String]) {
        let name = database ?? sets.filter { $0.type == .full }.max { ($0.finished ?? .distantPast) < ($1.finished ?? .distantPast) }?.database
            ?? sets.first?.database ?? ""
        let named = sets.filter { RelationalDatabaseNames.areSame($0.database, name, sqlServer: server) }
        let families = Set(named.compactMap(\.familyGUID))
        guard families.count > 1 else { return (named, name, []) }
        let newest = named.filter { $0.type == .full && $0.familyGUID != nil }.max { ($0.finished ?? .distantPast) < ($1.finished ?? .distantPast) }
        let chosen = newest?.familyGUID ?? named.compactMap(\.familyGUID).first
        let warning = "Backups of \(families.count) different databases named \(name) were found (it was dropped and made again, or they came from "
            + "another server); the plan uses the one with the newest full backup."
        return (named.filter { $0.familyGUID == nil || $0.familyGUID == chosen }, name, [warning])
    }

    static func fullReason(_ base: SQLServerBackupSet, target: Date?, words: (Date) -> String) -> String {
        var reason = target.map { "The newest full backup that finished by \(words($0)), taken \(words(base.finished!)): every restore starts from a full backup." }
            ?? "The newest full backup, taken \(words(base.finished!)): every restore starts from a full backup."
        if base.isCopyOnly { reason += " It’s copy-only, which a full backup to restore from may be." }
        return reason
    }

    static func tailStep(_ tailLog: SQLServerTailLogBackup, database: String, after last: SQLServerBackupSet, stopAt: Date?,
                         words: (Date) -> String) -> SQLServerRestoreStep {
        var device = tailLog.destination
        device.familySequence = 1
        let set = SQLServerBackupSet(id: "tail:" + tailLog.destination.path, database: database, type: .log, devices: [device],
                                     firstLSN: last.lastLSN, firstRecoveryForkGUID: last.lastRecoveryForkGUID)
        var reason = "A backup of the log’s tail, taken just before restoring, so the changes since \(words(last.finished!)) aren’t lost. "
            + "Taking it leaves \(database) restoring."
        if let stopAt { reason += " The restore stops at \(words(stopAt)) inside it (STOPAT)." }
        return SQLServerRestoreStep(backup: set, isTailLog: true, stopAt: stopAt, reason: reason)
    }

    static func range(fulls: [SQLServerBackupSet], logs: [SQLServerBackupSet], sets: [SQLServerBackupSet], tailLog: SQLServerTailLogBackup?) -> ClosedRange<Date>? {
        guard let first = fulls.first?.finished else { return nil }
        let lastData = sets.filter { $0.type == .full || $0.type == .differential }.compactMap(\.finished).max() ?? first
        let lastLog = logs.compactMap(\.finished).max() ?? first
        let end = tailLog != nil ? max(Date(), lastData, lastLog) : max(lastData, lastLog)
        return first...max(first, end)
    }

    static func merged(_ ranges: [ClosedRange<Date>]) -> [ClosedRange<Date>] {
        var merged: [ClosedRange<Date>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }
}
