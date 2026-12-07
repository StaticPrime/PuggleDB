import Foundation
import PuggleDBKit

/// Statements Redshift won't run in one transaction (`RedshiftDDLTransactions`): a review of several that holds one,
/// such as two tables' TRUNCATEs, runs each on its own, and says why. So does a drop with an external table among the
/// objects, since Redshift drops one only outside a transaction block and its DROP TABLE doesn't say it's external.
nonisolated extension RedshiftDialect: RelationalStatementIsolation {
    func oneAtATimeNote(for statements: [String]) -> String? {
        RedshiftDDLTransactions.oneAtATimeNote(for: statements)
    }

    func dropsOneAtATime(_ targets: [RelationalDefinitionTarget]) -> Bool {
        targets.contains { target in
            if case .object(_, let kind) = target { RedshiftDDLTransactions.runsAlone(kind) } else { false }
        }
    }

    func dropOneAtATimeNote(_ targets: [RelationalDefinitionTarget], statementCount: Int) -> String? {
        guard dropsOneAtATime(targets) else { return nil }
        return statementCount > 1
            ? "Redshift drops an external table only outside a transaction, so each statement runs on its own: if one fails, the ones before it stay done."
            : "Redshift drops an external table only outside a transaction, so it runs on its own."
    }
}

/// Redshift keeps foreign keys for its planner and never checks them, so nothing stops a TRUNCATE: tables pointed at
/// from each other are emptied as they are, and the review says when rows in tables left alone go on pointing at rows
/// that are gone.
nonisolated extension RedshiftDialect: RelationalLinkedTruncating {
    func truncateLinked(_ tables: [RelationalObjectRef], options: Set<String>, pointedAtFromElsewhere: Bool) -> (statements: [String], note: String?)? {
        (truncate(tables, options: options), nil)
    }

    func truncateStoppedSentence(listing keys: String, one: Bool) -> String? {
        "Foreign keys point at \(one ? "it" : "them") from \(keys). Redshift doesn’t check them, so the rows there go on pointing at rows that are gone."
    }
}

/// Redshift's tables have no indexes or triggers (dg/c_unsupported-postgresql-features.html), so the Drop and Truncate
/// reviews and the Dump sheet don't speak of them. A dump writes each table as SHOW TABLE does: its keys, distribution
/// style, sort key and encodings, and its foreign keys, those to tables left out among them. Redshift has no USE: a
/// script runs in the database its session connected to, so a dump doesn't offer to start with one.
nonisolated extension RedshiftDialect: RelationalSheetFacts {
    var tablesHaveIndexesAndTriggers: Bool { false }

    var dumpedTablesNote: String {
        "Their keys, distribution style, sort keys and encodings come with them. So do foreign keys to tables left out: those tables must "
            + "be there where the script runs."
    }

    var dumpsStartWithUse: Bool { false }
}
