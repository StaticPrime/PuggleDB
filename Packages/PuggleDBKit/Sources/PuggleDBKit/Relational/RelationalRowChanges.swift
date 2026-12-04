import Foundation

/// Changes made in a table tab and not sent yet: edited cells, new rows, deleted rows. Sent together, in one
/// transaction, as UPDATE, INSERT and DELETE statements that find rows by `RelationalTableDetails.rowIdentity`; the
/// dialect writes them (`RelationalQueryWriting.rowChangeStatements`).
///
/// Columns are keyed by `ScalarName`: their names are the grid's, the server's own, and two that differ only in how an
/// accent is written (`é`, and `e` followed by U+0301), which `String` takes for one, are two columns on every server
/// that lets both exist, so editing both in one row keeps both edits.
public struct RelationalRowChanges: Hashable, Sendable {
    /// A row as it was read: its identity columns' values, to find it with. Two keys are one only when their names and
    /// values are the same scalar by scalar: rows keyed `é` and `e` followed by U+0301 were read as two rows.
    public struct RowKey: Hashable, Sendable {
        public var values: [ScalarName: String?]

        public init(values: [ScalarName: String?]) {
            self.values = values
        }

        public static func == (lhs: RowKey, rhs: RowKey) -> Bool {
            lhs.values.count == rhs.values.count && lhs.values.allSatisfy { name, value in
                switch (value, rhs.values[name]) {
                case (.none, .some(.none)): true
                case let (.some(value), .some(.some(other))): ScalarName.same(value, other)
                default: false
                }
            }
        }

        /// Each name and value by its scalars, in no order, as `==` compares them.
        public func hash(into hasher: inout Hasher) {
            var entries = 0
            for (name, value) in values {
                var entry = hasher
                entry.combine(name)
                entry.combine(value != nil)
                if let value { ScalarName.hash(value, into: &entry) }
                entries ^= entry.finalize()
            }
            hasher.combine(entries)
        }
    }

    /// New values by row, each by column name (nil for NULL).
    public var updates: [RowKey: [ScalarName: String?]]
    /// New rows, each by column name (nil for NULL).
    public var inserts: [[ScalarName: String?]]
    /// Columns of new rows left to their defaults (not written in the INSERT).
    public var insertDefaults: [Set<ScalarName>]
    public var deletes: Set<RowKey>

    public init(updates: [RowKey: [ScalarName: String?]] = [:], inserts: [[ScalarName: String?]] = [], insertDefaults: [Set<ScalarName>] = [],
                deletes: Set<RowKey> = []) {
        self.updates = updates
        self.inserts = inserts
        self.insertDefaults = insertDefaults
        self.deletes = deletes
    }

    /// Nothing is waiting to be sent.
    public var isEmpty: Bool { updates.isEmpty && inserts.isEmpty && deletes.isEmpty }
}
