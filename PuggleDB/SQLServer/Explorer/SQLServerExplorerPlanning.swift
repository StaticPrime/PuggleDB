import Foundation
import PuggleDBKit

/// SQL Server's own plans for the explorer (`RelationalExplorerPlanning`), from its scripting and catalog layers: renames
/// that make views, routines and triggers again under the new name (so their stored text names them right), drops that
/// put what depends on something first and can take other tables' foreign keys with them, Select Top Rows with every
/// column named, and the catalog stamps that tell the explorer a database changed. Changes run the way the scripting
/// layer asks: one batch each, in order, on a connection of their own, in one transaction with `SET XACT_ABORT ON` when
/// they run together. Server-wide statements run in `master`, which Azure SQL Database requires for CREATE and DROP
/// DATABASE.
nonisolated extension SQLServerDialect: RelationalExplorerPlanning {
    var explorerServerDatabase: String { "master" }

    func explorerRenamePlan(_ target: RelationalDefinitionTarget, to name: String, session: any RelationalSession) async throws -> RelationalChangePlan {
        try await SQLServerScripting.renamePlan(target, to: name, server: server, session: session)
    }

    func explorerDropPlan(_ targets: [RelationalDefinitionTarget], options: RelationalExplorerDropOptions, session: any RelationalSession) async throws
        -> RelationalExplorerDropPlan {
        let drop = SQLServerDropOptions(dropsReferencingForeignKeys: options.dropsReferencingForeignKeys,
                                        closesConnections: options.closesConnections && server?.isAzureSQLDatabase != true)
        let plan = try await SQLServerScripting.dropPlan(targets, options: drop, server: server, session: session)
        return RelationalExplorerDropPlan(statements: plan.statements, notes: plan.notes, dependents: plan.dependents,
                                          referencingForeignKeys: plan.referencingForeignKeys, runsInTransaction: plan.runsInTransaction)
    }

    func explorerStamps(of databases: [String], session: any RelationalSession) async throws -> [ScalarName: String] {
        try await SQLServerExplorerTree(server: server).catalogStamps(of: databases, session: session).mapValues { String(describing: $0) }
    }

    func explorerIdentityInsert(for table: RelationalObjectRef) -> (enable: [String], disable: [String]) {
        let name = qualifiedName(table)
        return (["SET IDENTITY_INSERT \(name) ON"], ["SET IDENTITY_INSERT \(name) OFF"])
    }

    func explorerSelectTopSQL(_ object: RelationalObjectRef, isView: Bool, rows: Int?, session: any RelationalSession) async throws -> String {
        try await SQLServerScripting.selectTopSQL(object, isView: isView, rows: rows, server: server, session: session)
    }

    func explorerRun(_ change: RelationalChange, session: any RelationalSession) async throws {
        let connection = try await session.openConnection(to: change.database)
        let together = change.mode == .together && change.statements.count > 1
        do {
            if together {
                _ = try await connection.execute("SET XACT_ABORT ON;")
                _ = try await connection.execute(change.begin + ";")
            }
            for (index, statement) in change.statements.enumerated() {
                do {
                    _ = try await connection.execute(statement + ";")
                } catch {
                    if together { _ = try? await connection.execute(change.rollback + ";") }
                    throw RelationalExplorerChangeFailure(error, statement: index, of: change.statements.count, together: together)
                }
            }
            if together { _ = try await connection.execute(change.commit + ";") }
        } catch {
            await connection.close()
            throw error
        }
        await connection.close()
    }
}
