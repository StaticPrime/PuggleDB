import Foundation

/// A change the sharing tools are about to make, as their reviews show it: the statements, how they must run, and what
/// each one does, shares, or takes away, and from whom.
public struct RedshiftSharingChange: Hashable, Sendable {
    /// What runs, in order, each without its closing semicolon.
    public var statements: [String]
    /// Each statement runs on its own, outside a transaction block. Redshift refuses CREATE EXTERNAL TABLE, ALTER TABLE
    /// and DROP TABLE on an external table, and CREATE DATABASE inside one (dg/r_CREATE_EXTERNAL_TABLE.html,
    /// dg/r_ALTER_TABLE.html, dg/r_DROP_TABLE.html, dg/r_CREATE_DATABASE.html). When false, they run together in one
    /// transaction.
    public var runsAlone: Bool
    /// What the statements do: what they share and with whom, what they take away, and what to know before they run, a
    /// sentence each.
    public var notes: [String]
    /// It can't be undone: what it drops is gone, or a consumer loses access at once.
    public var isDestructive: Bool

    public init(statements: [String], runsAlone: Bool = false, notes: [String] = [], isDestructive: Bool = false) {
        self.statements = statements
        self.runsAlone = runsAlone
        self.notes = notes
        self.isDestructive = isDestructive
    }

    /// The statements as a script, each ending with a semicolon on a line of its own.
    public var script: String {
        statements.map { $0 + ";" }.joined(separator: "\n\n")
    }
}

/// What a read returned, with the warnings Redshift sent while it ran (`RedshiftSharingWarnings`). A list that comes back
/// short with a warning is what Redshift could read, not everything there is.
public struct RedshiftSharingRead<Value: Sendable>: Sendable {
    public var value: Value
    public var warnings: [String]

    public init(_ value: Value, warnings: [String] = []) {
        self.value = value
        self.warnings = warnings
    }
}

extension RedshiftSharingRead: Equatable where Value: Equatable {}
extension RedshiftSharingRead: Hashable where Value: Hashable {}

/// Running the sharing tools' reads.
enum RedshiftSharingQueries {
    /// Runs one statement on a pooled connection to `database`, and returns its last result with the warnings Redshift
    /// sent. The first error Redshift sent is thrown.
    static func run(_ sql: String, in database: String, on session: any RelationalSession) async throws -> (result: RelationalResult, warnings: [String]) {
        var collector = RelationalResultCollector()
        for try await event in session.run(sql, parameters: [], in: database, options: RelationalExecuteOptions()) {
            collector.add(event)
        }
        if let error = collector.firstError { throw RelationalStatementError(error) }
        try Task.checkCancellation()
        let results = collector.finish()
        return (results.last(where: \.hasResultSet) ?? results.last ?? RelationalResult(), RedshiftSharingWarnings.warnings(in: collector.messages))
    }

    /// A query's rows by column name, with the warnings.
    static func rows(_ sql: String, in database: String, on session: any RelationalSession) async throws -> (rows: [RedshiftSharingRow], warnings: [String]) {
        let (result, warnings) = try await run(sql, in: database, on: session)
        return (RedshiftSharingRow.rows(of: result), warnings)
    }
}
