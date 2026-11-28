import Foundation
@testable import PuggleDBKit

/// Helpers shared by the schema analysis, data compare and profiler tests.
enum AnalysisTest {
    static let namespace = CollectionNamespace(database: "shop", collection: "orders")

    /// Documents written in shell syntax.
    static func documents(_ texts: [String]) throws -> [BSONDocument] {
        try texts.map(SampleTest.document)
    }

    /// A server whose `shop.orders` holds `documents`.
    static func server(_ documents: [BSONDocument], indexes: [BSONDocument] = []) -> InMemoryMongoServer {
        TransferTest.server("shop", [SampleCollection(name: "orders", documents: documents, indexes: indexes)])
    }

    /// The field at a path, searched depth first.
    static func field(_ path: String, in analysis: SchemaAnalysis) -> FieldSummary? {
        analysis.allFields.first { $0.path == path }
    }

    /// A field's type, by type.
    static func type(_ type: BSONType, of path: String, in analysis: SchemaAnalysis) -> TypeSummary? {
        field(path, in: analysis)?.types.first { $0.type == type }
    }

    /// How many documents of `shop.orders` a filter matches.
    static func count(_ filter: BSONDocument, on session: any MongoSession) async throws -> Int {
        try await session.count(of: namespace, spec: QuerySpec(filter: filter))
    }

    /// A date from ISO 8601 text.
    static func date(_ text: String) -> Date {
        BSONDate(iso8601: text)?.date ?? .distantPast
    }
}
