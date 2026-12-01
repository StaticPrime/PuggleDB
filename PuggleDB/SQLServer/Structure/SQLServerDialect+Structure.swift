import Foundation
import PuggleDBKit

/// SQL Server’s structure area (`RelationalStructureDialect`), read from the server through the scripting and catalog
/// layers: change plans that read what a table’s details lack first (`SQLServerScripting.changePlan`), so a rebuild makes
/// everything again exactly; changes run one batch each on a connection of their own, in one transaction with
/// `SET XACT_ABORT ON`; SQL Server’s facts and settings for the Storage and Options sections; statistics with their
/// histograms; index settings; and diagrams read at once (`SQLServerERDiagram`). What it writes is
/// `SQLServerStructure`’s.
nonisolated extension SQLServerDialect: RelationalStructureDialect {
    func structurePlan(_ edits: [RelationalTableEdit], for table: RelationalTableDetails, session: any RelationalSession) async throws
        -> RelationalChangePlan {
        try await SQLServerScripting.changePlan(edits, for: table, server: server, session: session)
    }

    func structureChange(_ statements: [String], together: Bool, database: String) -> RelationalChange {
        SQLServerStructure.change(statements, together: together, database: database, dialect: self)
    }

    func structureSettings(of table: RelationalTableDetails, session: any RelationalSession) async throws -> RelationalStructureSettings {
        let facts = try await SQLServerCatalogReader(server: server).sqlServerDetails(of: table.object.ref, session: session)
        return SQLServerStructure.settings(from: facts, server: server)
    }

    var structureHasStatistics: Bool { true }

    func structureStatistics(of table: RelationalObjectRef, session: any RelationalSession) async throws -> [RelationalStatisticInfo] {
        try await SQLServerStatistics.list(on: table, session: session).map(SQLServerStructure.statistic)
    }

    func structureStatistic(_ name: String, of table: RelationalObjectRef, session: any RelationalSession) async throws -> RelationalStatisticDetails {
        SQLServerStructure.details(try await SQLServerStatistics.details(of: name, on: table, session: session))
    }

    func structureStatisticsStatements(_ action: RelationalStatisticsAction, on table: RelationalObjectRef) -> [String] {
        SQLServerStructure.statisticsStatements(action, on: table)
    }

    func structureIndexSettings(_ index: RelationalIndex, of table: RelationalTableDetails, session: any RelationalSession) async throws
        -> RelationalStructureSettings {
        let facts = try await SQLServerCatalogReader(server: server).sqlServerDetails(of: table.object.ref, session: session)
        let statistic = try? await SQLServerStatistics.list(on: table.object.ref, session: session).first { $0.name == index.name && $0.origin == .index }
        return SQLServerStructure.indexSettings(index, facts: facts.indexes.first { $0.name == index.name }, table: facts, server: server,
                                                statisticKeptAsItIs: statistic?.noRecompute)
    }

    func structureTriggerStatements(_ trigger: String, of table: RelationalObjectRef, enable: Bool) -> [String]? {
        SQLServerStructure.triggerStatements(trigger, of: table, enable: enable)
    }

    var structureNewObjectKinds: Set<String> { SQLServerStructure.newObjectKinds }

    func structureNewObjectStatements(_ draft: RelationalNewObjectDraft) throws -> [String] {
        try SQLServerStructure.newObjectStatements(draft)
    }

    func structureTemplate(_ kind: String, schema: String, table: RelationalObjectRef?) -> String? {
        SQLServerStructure.template(kind, schema: schema, table: table, server: server)
    }

    var structureScriptTargets: [RelationalScriptTarget] { SQLServerStructure.scriptTargets(server: server) }

    func structureDiagram(database: String, schema: String?, session: any RelationalSession) async throws -> RelationalDiagramData {
        let scope: SQLServerERDiagram.Scope = schema.map { .schema($0) } ?? .database
        return SQLServerStructure.diagram(try await SQLServerERDiagram.read(scope, in: database, session: session), schema: schema)
    }
}
