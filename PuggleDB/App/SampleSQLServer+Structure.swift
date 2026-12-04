#if DEBUG
import Foundation
import PuggleDBKit

/// The Structure area's canned data for the sample SQL Server (see `SampleSQLServerCanned`): what the structure
/// sheets' changes send that the base doesn't answer (`SET XACT_ABORT ON`, the guarded rollback), and a responder that
/// lets changes to objects named `puggledb_s_…` succeed, except those naming `puggledb_s_fail`, which fail as a server
/// error would (for the self-test's failure checks). (The explorer's responder answers `puggledb_t_…` before this one.)
nonisolated extension SampleSQLServerData {
    static var structure: SampleSQLServerCanned {
        var canned = SampleSQLServerCanned()
        canned.runs = [
            "SET XACT_ABORT ON": [],
            "IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION": [.transactionStatus(.idle)],
        ]
        canned.respond = { request in
            let key = request.key
            guard key.contains("puggledb_s_") else { return nil }
            if key.contains("puggledb_s_fail") {
                return [.message(RelationalMessage(severity: .error, code: "547", number: 547, state: 0, level: 16,
                                                   message: "The ALTER TABLE statement conflicted with the CHECK constraint \"puggledb_s_fail\".", line: 1,
                                                   server: request.server.serverName))]
            }
            return []
        }
        return canned
    }

    /// SQL Server's facts about a sample table, from its canned details: its filegroup and compression, lock
    /// escalation, a temporal table's period, its history table's link.
    static func sqlServerFacts(of details: RelationalTableDetails) -> SQLServerTableDetails {
        let properties = details.properties
        let ref = details.object.ref
        let isTemporal = details.object.traits.contains(.temporal)
        let historyOf = details.object.traits.contains(.historyTable)
            ? merged.details.values.first { $0.historyTable.map { $0 == ref } ?? false }?.object.ref : nil
        let facts = details.indexes.map { index in
            SQLServerIndexFacts(name: index.name, type: index.isClustered ? 1 : 2, fillFactor: index.name == "IX_Orders_CustomerID" ? 90 : nil,
                                dataSpace: properties["Filegroup"] ?? "PRIMARY", compression: index.isClustered ? properties["Compression"]?.uppercased() : "NONE")
        }
        return SQLServerTableDetails(details: details, indexes: facts, periodStart: isTemporal ? "ValidFrom" : nil, periodEnd: isTemporal ? "ValidTo" : nil,
                                     historyOf: historyOf, filegroup: properties["Filegroup"] ?? (details.object.kind == .view ? nil : "PRIMARY"),
                                     largeValueFilegroup: details.columns.contains { $0.type.name.contains("max") } ? "PRIMARY" : nil,
                                     compression: (properties["Compression"] ?? "None").uppercased(), lockEscalation: "TABLE",
                                     created: "2026-01-04 09:12:00", modified: "2026-03-30 17:20:00", databaseCollation: "SQL_Latin1_General_CP1_CI_AS")
    }

    /// A sample table's statistics: one for each index, one the server made, and (on dbo.Orders) one made by hand.
    static func statistics(of details: RelationalTableDetails) -> [RelationalStatisticInfo] {
        var list = details.indexes.map { index in
            RelationalStatisticInfo(name: index.name, columns: index.keys.map(\.column), origin: .index, filter: index.predicate,
                                    lastUpdated: "2026-03-30 02:00:14", rows: max(details.object.estimatedRows, 0),
                                    rowsSampled: max(details.object.estimatedRows, 0), steps: 5, modifications: 12)
        }
        if details.object.ref.name == "Orders" {
            list.append(RelationalStatisticInfo(name: "_WA_Sys_00000004_36B12243", columns: ["Status"], origin: .automatic, lastUpdated: "2026-03-29 23:41:02",
                                                rows: 5_418, rowsSampled: 5_418, steps: 4, modifications: 31))
            list.append(RelationalStatisticInfo(name: "ST_Orders_OrderedAt", columns: ["OrderedAt"], origin: .user, lastUpdated: "2026-03-28 10:00:00",
                                                rows: 5_418, rowsSampled: 1_355, steps: 5, modifications: 208))
        }
        return list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

/// The sample server's structure area: SQL Server's own (`SQLServerStructure`), from the canned catalog. Plans come from
/// the table's details alone, since the sample can't answer the scripting layer's catalog reads.
nonisolated extension SampleSQLServerDialect: RelationalStructureDialect {
    func structurePlan(_ edits: [RelationalTableEdit], for table: RelationalTableDetails, session: any RelationalSession) async throws
        -> RelationalChangePlan {
        base.plan(edits, for: table)
    }

    func structureChange(_ statements: [String], together: Bool, database: String) -> RelationalChange {
        SQLServerStructure.change(statements, together: together, database: database, dialect: self)
    }

    func structureSettings(of table: RelationalTableDetails, session: any RelationalSession) async throws -> RelationalStructureSettings {
        SQLServerStructure.settings(from: SampleSQLServerData.sqlServerFacts(of: table), server: base.server)
    }

    var structureHasStatistics: Bool { true }

    func structureStatistics(of table: RelationalObjectRef, session: any RelationalSession) async throws -> [RelationalStatisticInfo] {
        SampleSQLServerData.statistics(of: try SampleSQLServerData.merged.details(of: table, exact: SampleSQLServer.comparesByScalars(base.server)))
    }

    func structureStatistic(_ name: String, of table: RelationalObjectRef, session: any RelationalSession) async throws -> RelationalStatisticDetails {
        let details = try SampleSQLServerData.merged.details(of: table, exact: SampleSQLServer.comparesByScalars(base.server))
        guard let statistic = SampleSQLServerData.statistics(of: details).first(where: { $0.name == name }) else {
            throw RelationalStructureError("The statistics “\(name)” aren’t on \(table.displayName) any more. Refresh its structure and try again.")
        }
        let keys = ["1", "2", "3", "4", "5"]
        let histogram = keys.prefix(statistic.steps ?? 5).enumerated().map { index, key in
            RelationalHistogramStep(rangeHighKey: key, rangeRows: Double(index * 210), equalRows: Double(380 + index * 45), distinctRangeRows: Double(index * 6),
                                    averageRangeRows: index == 0 ? 1 : 35)
        }
        return RelationalStatisticDetails(statistic: statistic, histogram: histogram,
                                          density: [RelationalStatisticDensity(columns: statistic.columns.joined(separator: ", "), density: 0.000184,
                                                                               averageLength: 4)])
    }

    func structureStatisticsStatements(_ action: RelationalStatisticsAction, on table: RelationalObjectRef) -> [String] {
        SQLServerStructure.statisticsStatements(action, on: table)
    }

    func structureIndexSettings(_ index: RelationalIndex, of table: RelationalTableDetails, session: any RelationalSession) async throws
        -> RelationalStructureSettings {
        let facts = SampleSQLServerData.sqlServerFacts(of: table)
        return SQLServerStructure.indexSettings(index, facts: facts.indexes.first { $0.name == index.name }, table: facts, server: base.server,
                                                statisticKeptAsItIs: false)
    }

    func structureTriggerStatements(_ trigger: String, of table: RelationalObjectRef, enable: Bool) -> [String]? {
        SQLServerStructure.triggerStatements(trigger, of: table, enable: enable)
    }

    var structureNewObjectKinds: Set<String> { SQLServerStructure.newObjectKinds }

    func structureNewObjectStatements(_ draft: RelationalNewObjectDraft) throws -> [String] {
        try SQLServerStructure.newObjectStatements(draft)
    }

    func structureTemplate(_ kind: String, schema: String, table: RelationalObjectRef?) -> String? {
        SQLServerStructure.template(kind, schema: schema, table: table, server: base.server)
    }

    var structureScriptTargets: [RelationalScriptTarget] { SQLServerStructure.scriptTargets(server: base.server) }

    func structureDiagram(database: String, schema: String?, session: any RelationalSession) async throws -> RelationalDiagramData {
        // Names compare scalar by scalar on a binary collation (`SampleSQLServer.twinsHost`'s), else without case.
        let exact = SampleSQLServer.comparesByScalars(base.server)
        func same(_ lhs: String, _ rhs: String) -> Bool { exact ? ScalarName.same(lhs, rhs) : lhs.caseInsensitiveCompare(rhs) == .orderedSame }
        let tables = SampleSQLServerData.merged.details.values.filter { details in
            let ref = details.object.ref
            return details.object.kind == .table && same(ref.database, database) && (schema == nil || same(ref.schema, schema ?? ""))
        }
        return RelationalDiagramData.from(tables.sorted { $0.object.ref.displayName < $1.object.ref.displayName }, database: database, schema: schema)
    }
}
#endif
