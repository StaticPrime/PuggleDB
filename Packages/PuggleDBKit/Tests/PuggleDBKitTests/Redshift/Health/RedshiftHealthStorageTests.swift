import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Redshift health storage")
struct RedshiftHealthStorageTests {
    typealias Rows = RedshiftHealthTestRows

    @Test("Schemas add up their tables, biggest first, ties by name: catches a schema's tables counted once each across schemas")
    func schemas() {
        let tables = [
            RedshiftHealthTable(database: "dev", schema: "public", name: "sales", tableID: 1, rows: 100, sizeMB: 40, percentUsed: 0.5),
            RedshiftHealthTable(database: "dev", schema: "staging", name: "raw", tableID: 2, rows: 10, sizeMB: 60),
            RedshiftHealthTable(database: "dev", schema: "public", name: "users", tableID: 3, rows: 5, sizeMB: 20, percentUsed: 0.25),
            RedshiftHealthTable(database: "dev", schema: "archive", name: "old", tableID: 4, rows: nil, sizeMB: 60)
        ]
        let schemas = RedshiftHealthStorage.schemas(of: tables)
        #expect(schemas.map(\.schema) == ["archive", "public", "staging"])
        #expect(schemas[1] == RedshiftHealthSchemaUse(schema: "public", sizeMB: 60, tableCount: 2, rows: 105, percentUsed: 0.75))
        #expect(schemas[0].percentUsed == nil && RedshiftHealthStorage.totalMB(of: tables) == 180)
    }

    @Test("Node rows add up to the cluster's use and capacity: catches the share worked out per node instead of for the cluster")
    func nodes() {
        let nodes = RedshiftHealthStorage.nodes(from: Rows.result(["node", "used", "capacity"], [["0", "300", "1000"], ["1", "100", "1000"], [nil, "5", "5"]]))
        #expect(nodes.map(\.node) == [0, 1] && nodes[0].percentUsed == 30)
        let cluster = RedshiftHealthClusterStorage(nodes: nodes)
        #expect(cluster.usedMB == 400 && cluster.capacityMB == 2_000 && cluster.percentUsed == 20)
        #expect(cluster.sentence.hasSuffix("used (20%)"))
        let unknown = RedshiftHealthClusterStorage(nodes: [RedshiftHealthNodeStorage(node: 0, usedMB: 10)])
        #expect(unknown.capacityMB == nil && unknown.percentUsed == nil && unknown.sentence == "10 MB used")
        #expect(RedshiftHealthStorage.nodesSQL.contains("FROM stv_node_storage_capacity"))
    }

    @Test("Serverless days read billed RPU-seconds as RPU-hours, and the latest minute's storage: catches seconds shown as hours")
    func serverless() async throws {
        let session = Rows.session { sql, _, _ in
            if sql == RedshiftHealthStorage.serverlessDaysSQL {
                return Rows.events(["day", "charged_seconds", "compute_seconds", "average_storage", "peak_storage"],
                                   [["2026-12-07 00:00:00", "7200", "6900.5", "1024", "2048"], ["2026-12-06 00:00:00", "0", nil, nil, nil], [nil, "1", "1", "1", "1"]])
            }
            return Rows.events(["end_time", "data_storage"], [["2026-12-07 10:01:00", "1500"]])
        }
        let (days, storage) = try await RedshiftHealthStorage.serverless(in: "dev", on: session)
        #expect(days.count == 2 && days[0].day == Rows.date(2026, 12, 7) && days[0].chargedRPUHours == 2 && days[0].computeSeconds == 6_900.5)
        #expect(days[0].averageStorageMB == 1_024 && days[0].peakStorageMB == 2_048 && days[1].chargedRPUHours == 0)
        #expect(storage == RedshiftHealthServerlessStorage(storageMB: 1_500, asOf: Rows.date(2026, 12, 7, 10, 1)))
        #expect(session.sentSQL == [RedshiftHealthStorage.serverlessDaysSQL, RedshiftHealthStorage.serverlessStorageSQL])
        #expect(RedshiftHealthStorage.latestStorage(from: Rows.result(["end_time", "data_storage"], [])) == nil)
    }
}
