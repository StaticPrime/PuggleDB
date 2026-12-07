import Foundation
import PuggleDBKit

/// The structure tab's Redshift parts that the shared structure area asks for by kind
/// (`RelationalStructureFormWords.words(for:)` and `RelationalStructureModel.sections`).
extension RelationalStructureFormWords {
    /// Redshift's: a NOT NULL column needs a default for the rows already there, IDENTITY numbers rows, and keys are
    /// informational (never checked), so nothing is added unchecked.
    static let redshift = RelationalStructureFormWords(
        type: "VARCHAR(256)", defaultValue: "A value or an expression, such as 0, 'new' or GETDATE()", computed: "Computed from an expression",
        stored: "Store its values", expressionMissing: "Enter the expression the column is computed from.", computedColumn: "computed",
        storedColumn: "computed, stored", numberedColumn: "IDENTITY", computedColumnsHaveTypes: true, needsDefault: true, uncheckedKinds: [],
        unchecked: "", uncheckedKey: "Redshift keeps keys for its planner and never checks them, new rows or old.", setsDefaults: false)
}

extension RelationalStructureModel {
    /// The sections a Redshift table or view has. Redshift has no indexes, triggers or CHECK constraints (a column's
    /// default shows with it); a table's distribution, sort key and encodings are in Storage, as are a materialized
    /// view's distribution, sort key and auto refresh.
    var redshiftSections: [Section] {
        switch kind {
        case .view: [.columns, .definition]
        case .materializedView: [.columns, .storage, .definition]
        case .externalTable, .foreignTable: [.columns, .storage]
        default: [.columns, .keys, .storage]
        }
    }
}
