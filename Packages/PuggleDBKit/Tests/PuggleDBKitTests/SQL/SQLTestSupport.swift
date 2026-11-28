import Foundation
import Testing
@testable import PuggleDBKit

/// Helpers for the SQL tests: translations written out in shell syntax, one stage to a line, so an expected pipeline
/// reads as Query Code shows it and every type is exact (`1` is an Int32, `1.0` a Double, `NumberLong(1)` an Int64).
enum SQLTest {
    struct Find: Equatable {
        var filter: String
        var projection: String?
        var sort: String?
        var skip = 0
        var limit: Int?
    }

    /// The statement's find, written out. Fails the test when it's an aggregation.
    static func find(_ sql: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> Find? {
        let translation = try SQLQuery.translate(sql)
        guard case .find(let spec) = translation.query else {
            Issue.record("Expected a find for \(sql), got an aggregation", sourceLocation: sourceLocation)
            return nil
        }
        return Find(filter: ShellSyntax.format(.document(spec.filter)), projection: spec.projection.map { ShellSyntax.format(.document($0)) },
                    sort: spec.sort.map { ShellSyntax.format(.document($0)) }, skip: spec.skip, limit: spec.limit)
    }

    /// Just the find's filter.
    static func filter(_ sql: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> String? {
        try find(sql, sourceLocation: sourceLocation)?.filter
    }

    /// The statement's aggregation, one stage to a line. Fails the test when it's a find.
    static func pipeline(_ sql: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> [String] {
        let translation = try SQLQuery.translate(sql)
        guard case .aggregate(let pipeline, let options) = translation.query else {
            Issue.record("Expected an aggregation for \(sql), got a find", sourceLocation: sourceLocation)
            return []
        }
        #expect(options.isDefault, sourceLocation: sourceLocation)
        return pipeline.map { ShellSyntax.format(.document($0)) }
    }

    /// The error the statement gives, or nil when it translates.
    static func error(_ sql: String) -> SQLError? {
        do {
            _ = try SQLQuery.translate(sql)
            return nil
        } catch {
            return error
        }
    }

    /// The text an error's range covers in the statement.
    static func marked(_ error: SQLError?, in sql: String) -> String? {
        guard let error else { return nil }
        return (sql as NSString).substring(with: error.range)
    }
}
