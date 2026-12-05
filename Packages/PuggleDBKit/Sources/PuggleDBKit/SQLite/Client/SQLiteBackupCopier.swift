import Foundation
internal import CSQLite

/// Copies one database of a handle (`main`, `temp` or an attached one) into a new file with SQLite's online backup API
/// (`sqlite3_backup_*`), a batch of pages at a time, on the handle's executor. The new file is written without a
/// journal (nothing beside it is made), so it's whole only once the copy ends: callers write it somewhere of their own
/// and move it into place afterwards.
struct SQLiteBackupCopier {
    let source: OpaquePointer
    let file: SQLiteFileFacts

    /// Pages copied in each step: big enough that a writer on another connection seldom comes between two steps (which
    /// starts the copy again), small enough to report progress and see a stop often.
    static let pagesPerStep: Int32 = 1024

    /// Copies `schema` into a new database file at `path` (which mustn't exist), reporting pages copied and the
    /// database's pages after each step. Waits for another connection's lock up to `busyTimeoutMilliseconds`; throws
    /// `CancellationError` when `signal` is cancelled, else what SQLite said.
    func copy(_ schema: String, toPath path: String, busyTimeoutMilliseconds: Int, signal: SQLiteRunSignal,
              progress: (_ copied: Int, _ total: Int) -> Void) throws {
        let target = SQLiteFileFacts(fileName: URL(fileURLWithPath: path).lastPathComponent, folderToAskFor: nil)
        var destination: OpaquePointer?
        let opened = sqlite3_open_v2(path, &destination, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_EXRESCODE, nil)
        guard opened == SQLITE_OK, let destination else {
            let error = SQLiteErrors.error(destination, code: opened, file: target)
            sqlite3_close_v2(destination)
            throw error
        }
        defer { sqlite3_close_v2(destination) }
        // A copy that stops halfway is thrown away, so the new file needs no journal of its own.
        _ = sqlite3_exec(destination, "PRAGMA journal_mode = OFF", nil, nil, nil)
        guard let backup = sqlite3_backup_init(destination, "main", source, schema) else {
            throw SQLiteErrors.error(destination, code: sqlite3_errcode(destination), file: target)
        }
        var finished = false
        defer { if !finished { sqlite3_backup_finish(backup) } }
        let clock = ContinuousClock()
        var waitingSince: ContinuousClock.Instant?
        while true {
            if signal.isCancelled { throw CancellationError() }
            let code = sqlite3_backup_step(backup, Self.pagesPerStep)
            let total = Int(sqlite3_backup_pagecount(backup))
            progress(max(total - Int(sqlite3_backup_remaining(backup)), 0), total)
            if code == SQLITE_DONE { break }
            if code == SQLITE_OK {
                waitingSince = nil
                continue
            }
            let primary = code & 0xFF
            guard primary == SQLITE_BUSY || primary == SQLITE_LOCKED else {
                finished = true
                sqlite3_backup_finish(backup)
                throw SQLiteErrors.error(destination, code: code, file: target)
            }
            // Another connection holds a lock: wait for it, a little at a time, up to the busy timeout.
            let since = waitingSince ?? clock.now
            waitingSince = since
            guard clock.now - since < .milliseconds(busyTimeoutMilliseconds) else {
                finished = true
                sqlite3_backup_finish(backup)
                throw SQLiteErrors.error(code: code, message: "database is locked", fileName: file.fileName)
            }
            usleep(20_000)
        }
        finished = true
        let code = sqlite3_backup_finish(backup)
        guard code == SQLITE_OK else { throw SQLiteErrors.error(destination, code: code, file: target) }
    }
}
