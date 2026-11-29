import Foundation

/// Changes made in a table tab and not sent yet: edited cells, new rows, deleted rows. Sent together, in one
/// transaction, as UPDATE, INSERT and DELETE statements that find rows by `RelationalTableDetails.rowIdentity`; the
/// dialect writes them (`RelationalQueryWriting.rowChangeStatements`).
public struct RelationalRowChanges: Hashable, Sendable {
    /// A row as it was read: its identity columns' values, to find it with.
    public struct RowKey: Hashable, Sendable {
        public var values: [String: String?]

        public init(values: [String: String?]) {
            self.values = values
        }
    }

    /// New values by row, each by column name (nil for NULL).
    public var updates: [RowKey: [String: String?]]
    /// New rows, each by column name (nil for NULL).
    public var inserts: [[String: String?]]
    /// Columns of new rows left to their defaults (not written in the INSERT).
    public var insertDefaults: [Set<String>]
    public var deletes: Set<RowKey>

    public init(updates: [RowKey: [String: String?]] = [:], inserts: [[String: String?]] = [], insertDefaults: [Set<String>] = [], deletes: Set<RowKey> = []) {
        self.updates = updates
        self.inserts = inserts
        self.insertDefaults = insertDefaults
        self.deletes = deletes
    }

    /// Nothing is waiting to be sent.
    public var isEmpty: Bool { updates.isEmpty && inserts.isEmpty && deletes.isEmpty }
}
