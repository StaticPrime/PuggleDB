import Foundation

/// Whether a table, or one of its global secondary indexes, can be read yet, said in a sentence for the table's tab.
///
/// A table is CREATING for a while after CreateTable, and DynamoDB answers reads and writes of its items with
/// ResourceNotFoundException ("Requested resource not found") until it's ACTIVE, as if it weren't there. A global
/// secondary index added to a table is CREATING, backfilling for part of that time, and a Query or Scan of it is
/// refused with "Cannot read from backfilling global secondary index". The tab shows these as the sentences here and
/// tries again until the table or index is ready.
public enum DynamoDBReadiness {
    /// Why the table, or the index read (when `indexName` names one), can't be read yet; nil when it can. UPDATING
    /// tables and indexes can be read.
    public static func notReady(_ table: DynamoDBTableDescription, indexName: String? = nil) -> String? {
        let name = table.tableName
        switch table.tableStatus {
        case "ACTIVE", "UPDATING", "":
            break
        case "CREATING":
            return "“\(name)” is still being created. Its items can be read and written once it’s active; the tab tries again until then."
        case "DELETING":
            return "“\(name)” is being deleted."
        case "INACCESSIBLE_ENCRYPTION_CREDENTIALS":
            return "“\(name)” can’t be read: DynamoDB can’t reach its AWS KMS key (INACCESSIBLE_ENCRYPTION_CREDENTIALS)."
        default:
            return "“\(name)” can’t be read while it’s \(table.tableStatus)."
        }
        guard let indexName, let index = table.globalSecondaryIndexes.first(where: { $0.indexName == indexName }) else { return nil }
        switch index.indexStatus {
        case "CREATING":
            return indexBeingBuilt(indexName)
        case "DELETING":
            return "The index “\(indexName)” is being deleted."
        default:
            return index.isBackfilling ? indexBeingBuilt(indexName) : nil
        }
    }

    /// "The index “status-index” is still being built…".
    public static func indexBeingBuilt(_ indexName: String) -> String {
        "The index “\(indexName)” is still being built. It can be read once it’s active; the tab tries again until then."
    }

    /// The sentence an error says by itself: a Query or Scan of a global secondary index that's still being built.
    /// Nil for any other error.
    public static func sentence(for error: any Error) -> String? {
        guard let error = error as? DynamoDBError, error.code == "ValidationException" else { return nil }
        let prefix = "Cannot read from backfilling global secondary index"
        guard error.message.hasPrefix(prefix) else { return nil }
        let name = error.message.dropFirst(prefix.count).drop { $0 == ":" || $0 == " " }
        return indexBeingBuilt(String(name))
    }

    /// Whether an error may mean the table isn't ready rather than gone: ResourceNotFoundException, which a table
    /// that's still being created answers with too. Describing the table tells which (`notReady`).
    public static func mayBeNotReady(_ error: any Error) -> Bool {
        (error as? DynamoDBError)?.code == "ResourceNotFoundException"
    }
}
