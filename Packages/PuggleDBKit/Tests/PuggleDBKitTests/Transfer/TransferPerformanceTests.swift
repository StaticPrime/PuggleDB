import Foundation
import Testing
@testable import PuggleDBKit

/// Exports and imports of many documents take time in proportion to them. The limits leave room for a busy Mac (a
/// debug build, every suite running at once); text built with the square of its size takes minutes.
///
/// Imports write in batches of 10,000: the in-memory server checks unique keys against every document it holds on
/// each insert, which with 1,000-document batches would time the sample server rather than the import.
@Suite("Transfer performance")
struct TransferPerformanceTests {
    private static let orders = CollectionNamespace(database: "shop", collection: "orders")

    @Test("50,000 small documents export and import in a few seconds as JSON, CSV and a dump: catches text built with the square of its size",
          arguments: [
              ExportFormat.json(JSONExportOptions()), .json(JSONExportOptions(flavor: .shell, layout: .array, pretty: true)), .csv(CSVExportOptions()), .bsonDump,
          ])
    func fiftyThousandDocuments(format: ExportFormat) async throws {
        let documents = TransferTest.numbered(50_000)
        let session = try await TransferTest.session(TransferTest.server("shop", [SampleCollection(name: "orders", documents: documents)]))
        let folder = try TransferTest.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let clock = ContinuousClock()

        var start = clock.now
        let exported = try await ExportJob(source: .collection(Self.orders), format: format, destination: .folder(folder)).run(session: session)
        let exporting = start.duration(to: clock.now)
        #expect(exported.documents == 50_000)

        let fresh = try await TransferTest.session(TransferTest.server())
        start = clock.now
        let imported: TransferReport
        switch format {
        case .bsonDump:
            let dump = try DumpFolder.read(folder)
            imported = try await DumpImportJob(items: dump.collections.map { DumpImportJob.Item(source: $0, target: Self.orders) }, batchSize: 10_000).run(session: fresh)
        case .json, .csv:
            let file = folder.appendingPathComponent("orders." + format.fileExtension)
            imported = try await ImportJob(input: .file(file), format: ImportFormat.detect(file) ?? .json, target: Self.orders, batchSize: 10_000).run(session: fresh)
        }
        let importing = start.duration(to: clock.now)
        #expect(imported.documents == 50_000 && imported.failed == 0)
        #expect(exporting < .seconds(30), "exporting took \(exporting)")
        #expect(importing < .seconds(40), "importing took \(importing)")
        #expect(try await fresh.count(of: Self.orders, spec: QuerySpec()) == 50_000)
    }
}
