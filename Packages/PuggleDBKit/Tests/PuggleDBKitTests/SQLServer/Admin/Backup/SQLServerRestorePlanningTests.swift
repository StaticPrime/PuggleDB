import Foundation
import Testing
@testable import PuggleDBKit

/// Restore plans: the full backup, differential and log chain SQL Server needs for a point, tail-log backups, and the
/// backups left out and why.
@Suite("SQL Server restore planning", .timeLimit(.minutes(1)))
struct SQLServerRestorePlanningTests {
    /// A day of shop’s backups (local times on Nov 28 in New York): a full at 2:00, logs every hour, a differential at
    /// 3:30, another full at 6:00 and a log at 7:00.
    private static let day: [SQLServerBackupSet] = [
        AdminDataTest.set(.full, "F1", first: 100, last: 200, finished: "2026-11-28T02:00:00"),
        AdminDataTest.set(.log, "L1", first: 80, last: 250, finished: "2026-11-28T03:00:00"),
        AdminDataTest.set(.differential, "D1", first: 270, last: 290, finished: "2026-11-28T03:30:00", base: "F1"),
        AdminDataTest.set(.log, "L2", first: 250, last: 300, finished: "2026-11-28T04:00:00"),
        AdminDataTest.set(.log, "L3", first: 300, last: 400, finished: "2026-11-28T05:00:00"),
        AdminDataTest.set(.full, "F2", first: 380, last: 420, finished: "2026-11-28T06:00:00"),
        AdminDataTest.set(.log, "L4", first: 400, last: 450, finished: "2026-11-28T07:00:00"),
    ]

    private static func plan(_ sets: [SQLServerBackupSet] = day, to point: SQLServerRestorePoint, tailLog: SQLServerTailLogBackup? = nil) -> SQLServerRestorePlan {
        SQLServerRestorePlanner.plan(sets, to: point, tailLog: tailLog, timeZone: AdminDataTest.newYork, locale: AdminDataTest.posix)
    }

    private static func at(_ time: String) -> SQLServerRestorePoint {
        .time(AdminDataTest.local("2026-11-28T" + time))
    }

    private static let tail = SQLServerTailLogBackup(destination: SQLServerBackupDevice(kind: .disk, path: "/b/shop_tail.trn"))

    @Test("The latest point restores the newest full backup and the logs after it: catches an older full backup restored with logs that don’t fit it")
    func latest() {
        let plan = Self.plan(to: .latest)
        #expect(plan.isRunnable && plan.sourceDatabase == "shop" && plan.steps.map(\.id) == ["F2", "L4"] && plan.steps.allSatisfy { $0.stopAt == nil })
        #expect(AdminDataTest.plain(plan.steps[0].reason) == "The newest full backup, taken Nov 28, 2026 at 6:00 AM: every restore starts from a full backup.")
        #expect(plan.steps[1].reason.hasPrefix("The first log backup after the full backup"))
        #expect(plan.restorableRange == AdminDataTest.local("2026-11-28T02:00:00")...AdminDataTest.local("2026-11-28T07:00:00"))
    }

    @Test("A point in time takes the newest full and differential backups before it, then logs to the one that holds it, which stops there: catches a STOPAT on the wrong log")
    func pointInTime() {
        let plan = Self.plan(to: Self.at("04:30:00"))
        #expect(plan.steps.map(\.id) == ["F1", "D1", "L2", "L3"])
        #expect(plan.steps.last?.stopAt == AdminDataTest.local("2026-11-28T04:30:00") && plan.steps.dropLast().allSatisfy { $0.stopAt == nil })
        #expect(plan.steps[1].reason.contains("aren’t needed") && plan.steps[3].reason.contains("so the restore stops there (STOPAT)"))
        let early = Self.plan(to: Self.at("02:30:00"))
        #expect(early.steps.map(\.id) == ["F1", "L1"] && early.steps[1].stopAt == AdminDataTest.local("2026-11-28T02:30:00"))
        let exact = Self.plan(to: Self.at("06:00:00"))
        #expect(exact.steps.map(\.id) == ["F2"] && exact.steps[0].stopAt == nil)
    }

    @Test("A point before the first full backup, or past the newest log without a tail-log backup, is a problem in words: catches a plan that fails halfway on the server")
    func outOfReach() {
        let before = Self.plan(to: Self.at("01:00:00"))
        #expect(!before.isRunnable && before.steps.isEmpty)
        #expect(AdminDataTest.plain(before.problem ?? "") == "No full backup of shop finished by Nov 28, 2026 at 1:00 AM: the first one finished Nov 28, 2026 at 2:00 AM.")
        let after = Self.plan(to: Self.at("08:00:00"))
        #expect(after.problem?.contains("take a log backup first, or restore over shop itself with a tail-log backup") == true)
        #expect(Self.plan([], to: .latest).problem == "The backups hold no full backup, which every restore starts from.")
        #expect(Self.plan([Self.day[1]], to: .latest).problem == "There’s no full backup of shop, which every restore starts from.")
    }

    @Test("A tail-log backup is taken first and restored last, stopping at the point when one is chosen: catches the changes since the last log backup lost")
    func tailLog() {
        let plan = Self.plan(to: Self.at("08:00:00"), tailLog: Self.tail)
        #expect(plan.isRunnable && plan.tailLog == Self.tail && plan.steps.map(\.isTailLog) == [false, false, true])
        #expect(plan.steps[2].stopAt == AdminDataTest.local("2026-11-28T08:00:00") && plan.steps[2].backup.devices.map(\.path) == ["/b/shop_tail.trn"])
        #expect(plan.steps[2].reason.contains("Taking it leaves shop restoring") && plan.steps[2].backup.firstLSN == SQLServerLSN("450"))
        let latest = Self.plan(to: .latest, tailLog: Self.tail)
        #expect(latest.steps.map(\.id) == ["F2", "L4", "tail:/b/shop_tail.trn"] && latest.steps[2].stopAt == nil)
        #expect(Self.plan(to: Self.at("04:30:00"), tailLog: Self.tail).tailLog == nil)
    }

    @Test("A copy-only full backup can start a plan, and copy-only logs are used only where nothing else continues the chain: catches a copy-only log breaking the chain")
    func copyOnly() {
        var sets = Self.day + [AdminDataTest.set(.full, "F3", first: 430, last: 440, finished: "2026-11-28T07:30:00", copyOnly: true)]
        let fromCopy = Self.plan(sets, to: .latest)
        #expect(fromCopy.steps.map(\.id) == ["F3", "L4"] && fromCopy.steps[0].reason.contains("copy-only"))
        sets = Self.day + [AdminDataTest.set(.log, "C1", first: 450, last: 470, finished: "2026-11-28T07:45:00", copyOnly: true)]
        #expect(Self.plan(sets, to: .latest).steps.map(\.id) == ["F2", "L4", "C1"])
        sets.append(AdminDataTest.set(.log, "L5", first: 450, last: 500, finished: "2026-11-28T08:00:00"))
        let regular = Self.plan(sets, to: .latest)
        #expect(regular.steps.map(\.id) == ["F2", "L4", "L5"] && regular.warnings.contains("1 copy-only log backup isn’t needed: the regular log backups hold the same changes."))
    }

    @Test("A gap in the logs ends the latest plan early with a warning, and makes a point past it a problem: catches a restore that stops with error 4305 halfway")
    func gaps() {
        let sets = Self.day.filter { $0.id != "L2" && $0.id != "F2" && $0.id != "L4" }
        let latest = Self.plan(sets, to: .latest)
        #expect(latest.steps.map(\.id) == ["F1", "D1"])
        #expect(latest.warnings.contains { $0.contains("doesn’t continue the chain") })
        #expect(Self.plan(sets, to: Self.at("04:30:00")).problem != nil)
    }

    @Test("A log with bulk-logged changes can’t be stopped inside: catches STOPAT sent where SQL Server refuses it")
    func bulkLogged() {
        let sets = Self.day.map { $0.id == "L3" ? AdminDataTest.set(.log, "L3", first: 300, last: 400, finished: "2026-11-28T05:00:00", bulkLogged: true) : $0 }
        let plan = Self.plan(sets, to: Self.at("04:30:00"))
        #expect(!plan.isRunnable && plan.problem?.contains("bulk-logged changes, so it can only be restored whole") == true)
        #expect(Self.plan(sets, to: .latest).isRunnable)
    }

    @Test("Damaged backups and striped backups missing files are left out with a sentence each: catches a damaged full backup restored")
    func leftOut() {
        let sets = Self.day.map { set in
            switch set.id {
            case "F2": AdminDataTest.set(.full, "F2", first: 380, last: 420, finished: "2026-11-28T06:00:00", damaged: true)
            case "D1": AdminDataTest.set(.differential, "D1", first: 270, last: 290, finished: "2026-11-28T03:30:00", base: "F1", familyCount: 2)
            default: set
            }
        }
        let plan = Self.plan(sets, to: .latest)
        #expect(plan.steps.map(\.id) == ["F1", "L1", "L2", "L3", "L4"])
        #expect(plan.warnings.contains { $0.contains("marked damaged") } && plan.warnings.contains { $0.contains("striped across 2 files and only 1 are known") })
        #expect(!plan.steps.contains { $0.id == "F2" || $0.id == "D1" })
    }

    @Test("Backups of a database made anew under the same name use the family with the newest full backup: catches logs of the old database applied to the new one")
    func families() {
        let other = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let sets = Self.day + [AdminDataTest.set(.full, "N1", first: 10, last: 20, finished: "2026-11-28T09:00:00", family: other),
                               AdminDataTest.set(.log, "NL1", first: 15, last: 30, finished: "2026-11-28T10:00:00", family: other)]
        let plan = Self.plan(sets, to: .latest)
        #expect(plan.steps.map(\.id) == ["N1", "NL1"] && plan.warnings.contains { $0.hasPrefix("Backups of 2 different databases named shop were found") })
        let explicit = SQLServerRestorePlanner.plan(sets + [AdminDataTest.set(.full, "O1", first: 1, last: 2, finished: "2026-11-28T11:00:00", database: "orders")],
                                                    database: "shop", to: .latest, timeZone: AdminDataTest.newYork, locale: AdminDataTest.posix)
        #expect(explicit.sourceDatabase == "shop" && explicit.steps.first?.id == "N1")
    }

    @Test("Under a binary collation the backups of a database whose name differs only in how an accent is written are another database’s, left out of the plan and the time line; under the usual collations both are of one name, as before: catches the other database’s newer backup restored in place of the chosen one’s")
    func binaryCollationTwins() {
        let twins = ["caf\u{E9}", "cafe\u{301}"]
        let other = UUID(uuidString: "22222222-3333-4444-5555-666666666666")!
        let sets = [AdminDataTest.set(.full, "A", first: 100, last: 200, finished: "2026-11-28T02:00:00", database: twins[0]),
                    AdminDataTest.set(.full, "B", first: 10, last: 20, finished: "2026-11-28T03:00:00", database: twins[1], family: other)]
        var binary = AdminDataTest.sql2022
        binary.collation = "Latin1_General_100_BIN2"
        func plan(_ database: String, on server: SQLServerServerInfo) -> SQLServerRestorePlan {
            SQLServerRestorePlanner.plan(sets, database: database, server: server, to: .latest, timeZone: AdminDataTest.newYork, locale: AdminDataTest.posix)
        }
        let chosen = plan(twins[0], on: binary)
        #expect(chosen.steps.map(\.id) == ["A"] && chosen.warnings.isEmpty && ScalarName.same(chosen.sourceDatabase, twins[0]), "\(chosen.warnings)")
        #expect(plan(twins[1], on: binary).steps.map(\.id) == ["B"])
        #expect(SQLServerRestorePlanner.timeline(sets, database: twins[0], server: binary).fullBackups == [AdminDataTest.local("2026-11-28T02:00:00")])
        let usual = plan(twins[0], on: AdminDataTest.sql2022)
        #expect(usual.steps.map(\.id) == ["B"] && usual.warnings.contains { $0.hasPrefix("Backups of 2 different databases named") }, "\(usual.warnings)")
        #expect(plan("CAF\u{C9}", on: AdminDataTest.sql2022).steps.map(\.id) == ["B"])
    }

    @Test("Logs from another recovery fork are left out with a warning: catches logs of an earlier point-in-time restore applied after it")
    func forks() {
        let fork = UUID(uuidString: "99999999-2222-3333-4444-555555555555")!
        let sets = Self.day.map { $0.id == "L2" ? AdminDataTest.set(.log, "L2", first: 250, last: 300, finished: "2026-11-28T04:00:00", fork: fork) : $0 }
        let plan = Self.plan(sets, to: Self.at("04:30:00"))
        #expect(plan.problem != nil && plan.warnings.contains { $0.contains("different recovery fork") })
    }

    @Test("The time line shows full and differential backups and the spans unbroken logs cover from each full backup: catches a point in a gap offered for restoring")
    func timeline() {
        let line = SQLServerRestorePlanner.timeline(Self.day)
        #expect(line.fullBackups == [AdminDataTest.local("2026-11-28T02:00:00"), AdminDataTest.local("2026-11-28T06:00:00")])
        #expect(line.differentialBackups == [AdminDataTest.local("2026-11-28T03:30:00")])
        #expect(line.logCoverage == [AdminDataTest.local("2026-11-28T02:00:00")...AdminDataTest.local("2026-11-28T07:00:00")])
        let gapped = SQLServerRestorePlanner.timeline(Self.day.filter { $0.id != "L2" })
        #expect(gapped.logCoverage == [AdminDataTest.local("2026-11-28T02:00:00")...AdminDataTest.local("2026-11-28T03:00:00"),
                                       AdminDataTest.local("2026-11-28T06:00:00")...AdminDataTest.local("2026-11-28T07:00:00")])
        #expect(gapped.canRestore(to: AdminDataTest.local("2026-11-28T02:30:00")) && !gapped.canRestore(to: AdminDataTest.local("2026-11-28T04:00:00")))
        #expect(gapped.canRestore(to: AdminDataTest.local("2026-11-28T03:30:00")))
    }
}
