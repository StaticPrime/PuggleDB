import Foundation

/// The relational tasks made into their jobs, run through the sessions `TaskRunner.relationalSessions` gives.
extension TaskExecution {
    func relationalScript(_ task: RelationalScriptTask) async throws -> TaskJobResult {
        throw TransferError("Running a SQL script as a task isn’t built yet.")
    }

    func relationalExport(_ task: RelationalExportTask) async throws -> TaskJobResult {
        throw TransferError("Exporting SQL rows as a task isn’t built yet.")
    }

    func relationalImport(_ task: RelationalImportTask) async throws -> TaskJobResult {
        throw TransferError("Importing SQL rows as a task isn’t built yet.")
    }

    func relationalCopy(_ task: RelationalCopyTask) async throws -> TaskJobResult {
        throw TransferError("Copying SQL tables as a task isn’t built yet.")
    }

    func relationalDump(_ task: RelationalDumpTask) async throws -> TaskJobResult {
        throw TransferError("Scripting a SQL database as a task isn’t built yet.")
    }
}
