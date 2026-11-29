import Foundation

/// SQL Server's maintenance task made into its job, run through `TaskExecution.sqlServerSession`.
extension TaskExecution {
    func sqlServerMaintenance(_ task: SQLServerMaintenanceTask) async throws -> TaskJobResult {
        throw TransferError("Maintaining SQL Server databases as a task isn’t built yet.")
    }
}
