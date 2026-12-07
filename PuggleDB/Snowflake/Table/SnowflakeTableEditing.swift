import Foundation
import PuggleDBKit

extension RelationalTableModel {
    /// What can be changed in a Snowflake table, where Snowflake's rules narrow the shared ones; nil where they don't.
    /// Rows are found by the table's declared primary key, which Snowflake keeps without enforcing it (every UPDATE and
    /// DELETE a submit sends must change exactly one row, or the whole submit rolls back), so a table without one takes
    /// only new rows. A dynamic table's rows are its query's.
    static func snowflakeEditing(_ details: RelationalTableDetails) -> RelationalTableEditing? {
        let name = details.object.ref.name
        if details.properties["Kind"] == "Dynamic" {
            return .none("“\(name)” is a dynamic table: Snowflake fills it from its query, so its rows can’t be changed here. Change the tables it reads instead.")
        }
        guard !details.constraints.contains(where: { $0.kind == .primaryKey }) else { return nil }
        return .insertOnly("“\(name)” has no primary key, so rows can be added to it here but not changed or deleted: PuggleDB finds the row to change "
            + "by its primary key. Add one in its structure to change rows here.")
    }
}
