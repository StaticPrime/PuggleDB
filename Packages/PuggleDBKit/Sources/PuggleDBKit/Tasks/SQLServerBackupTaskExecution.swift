import Foundation

/// SQL Server’s backup and restore tasks made into their jobs, run through `TaskExecution.sqlServerSession`.
extension TaskExecution {
    func sqlServerBackup(_ task: SQLServerBackupTask) async throws -> TaskJobResult {
        throw TransferError("Backing up a SQL Server database as a task isn’t built yet.")
    }

    func sqlServerRestore(_ task: SQLServerRestoreTask) async throws -> TaskJobResult {
        throw TransferError("Restoring a SQL Server database as a task isn’t built yet.")
    }
}
