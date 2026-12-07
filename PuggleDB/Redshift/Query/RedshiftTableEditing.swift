import Foundation
import PuggleDBKit

extension RelationalTableModel {
    /// What can be changed in a Redshift table, where Redshift's rules narrow the shared ones; nil where they don't
    /// (`editing` asks it for Redshift connections).
    ///
    /// Redshift keeps no row identifier, and never checks its PRIMARY KEY and UNIQUE constraints, so however a row is
    /// found, Submit rolls everything back unless each UPDATE and DELETE changed exactly one row. A table with a key is
    /// found by it, and one without a key by every value a row had, as the shared rules say (`.full` and `.optimistic`),
    /// when each of its columns compares exactly. One without a key that has SUPER, GEOMETRY, GEOGRAPHY, HLLSKETCH,
    /// VARBYTE or floating-point columns can't have a row found by its values (`RedshiftRowFinding`), so it takes new
    /// rows only, and says which columns keep its rows from being found.
    static func redshiftEditing(_ details: RelationalTableDetails) -> RelationalTableEditing? {
        RedshiftRowFinding(details).refusal(table: details.object.ref.name, columns: details.columns).map { .insertOnly($0) }
    }
}
