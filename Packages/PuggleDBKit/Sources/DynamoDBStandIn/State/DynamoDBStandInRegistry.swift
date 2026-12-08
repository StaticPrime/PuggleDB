import Foundation
import os

/// What the stand-in keeps about each table that DynamoDB local doesn't: the table's ID, the status changes AWS takes a
/// while over (a table CREATING, UPDATING or DELETING, an index CREATING or DELETING), the description of a table being
/// deleted, and the item count and size as last refreshed. One entry per account, region and table name.
///
/// DynamoDB local makes, changes and drops tables at once and counts items after every write; AWS takes seconds to
/// minutes over each status change and refreshes the counts about every six hours [td]. The front records each change
/// it passes on (`DynamoDBStandInTableStatus`) and plays the status for the configuration's timings
/// (`createSeconds`, `updateSeconds`, `deleteSeconds`, `indexSeconds`, `itemCountRefreshSeconds`); the control
/// endpoint's settle ends every change now, `POST refresh-counts` refreshes every count, and `GET state` shows it all.
/// [td] https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_DescribeTable.html
package final class DynamoDBStandInRegistry: DynamoDBStandInAreaState {
    /// One table of one account in one region.
    package struct Key: Sendable, Hashable {
        package var account: String
        package var region: String
        package var table: String

        package init(account: String, region: String, table: String) {
            self.account = account
            self.region = region
            self.table = table
        }
    }

    /// A status change that takes a while: CREATING, UPDATING or DELETING, from `started` until `until`.
    package struct Change: Sendable, Hashable {
        package var status: String
        package var started: Date
        package var until: Date
        /// Whether it's a global secondary index added to a table that has items, which DynamoDB backfills.
        package var backfills: Bool

        package init(status: String, started: Date, until: Date, backfills: Bool = false) {
            self.status = status
            self.started = started
            self.until = until
            self.backfills = backfills
        }

        /// Whether it's still going at `now`.
        package func isOn(at now: Date) -> Bool { now < until }

        /// Whether a new global secondary index is backfilling at `now`: for the last two thirds of its creation.
        package func isBackfilling(at now: Date) -> Bool {
            backfills && status == DynamoDBStandInRegistry.creating && now >= started.addingTimeInterval(until.timeIntervalSince(started) / 3)
        }
    }

    /// ItemCount and TableSizeBytes (or IndexSizeBytes) as last refreshed.
    package struct Counts: Sendable, Hashable {
        package var items: DynamoDBStandInJSON
        package var bytes: DynamoDBStandInJSON
    }

    /// What the stand-in keeps about one table.
    package struct Entry: Sendable {
        /// `TableId`: a UUID, kept while the table lives; a table made again under the same name gets a new one.
        package var tableID: String
        /// The table's own change in progress, if any.
        package var change: Change?
        /// `CreationDateTime` as DynamoDB local gave it: a description with another is of a table made again since.
        package var creationDateTime: DynamoDBStandInJSON?
        /// Changes to global secondary indexes in progress, by index name.
        package var indexes: [String: Change] = [:]
        /// Each global secondary index as last described, so one being deleted is still described: DynamoDB local drops
        /// it at once.
        package var indexDescriptions: [String: DynamoDBStandInJSON] = [:]
        /// The table as it was described when DeleteTable was asked: DescribeTable shows it DELETING until `change` ends.
        package var deleted: DynamoDBStandInJSON?
        /// The counts last refreshed, when, and each index's.
        package var counts: Counts?
        package var indexCounts: [String: Counts] = [:]
        package var countedAt: Date?

        package init(tableID: String) {
            self.tableID = tableID
        }
    }

    package static let creating = "CREATING"
    package static let updating = "UPDATING"
    package static let deleting = "DELETING"
    package static let active = "ACTIVE"

    private let storage = OSAllocatedUnfairLock<[Key: Entry]>(initialState: [:])
    private let clock = OSAllocatedUnfairLock<@Sendable () -> Date>(initialState: { Date() })

    package init() {}

    /// The registry's clock: the time now, unless a test set another.
    package var now: Date { clock.withLock { $0 }() }

    /// Sets the clock tests use instead of the time now.
    package func setClock(_ now: @escaping @Sendable () -> Date) {
        clock.withLock { $0 = now }
    }

    /// Runs `body` on the entries, under the registry's lock.
    package func withEntries<T>(_ body: (inout [Key: Entry]) throws -> T) rethrows -> T {
        try storage.withLockUnchecked { try body(&$0) }
    }

    /// `key`'s entry, if the registry has one.
    package func entry(_ key: Key) -> Entry? {
        storage.withLock { $0[key] }
    }

    /// The change `key`'s table is in at `now`, if any: CREATING, UPDATING or DELETING.
    package func status(of key: Key, at now: Date) -> String? {
        storage.withLock { $0[key]?.change }.flatMap { $0.isOn(at: now) ? $0.status : nil }
    }

    /// Ends every change of the tables `scope` names (every table's by default) now, so each of them and its indexes
    /// is in its final status.
    package func settle(_ scope: DynamoDBStandInScope = .everything) {
        let date = now
        storage.withLock { entries in
            for key in entries.keys where scope.contains(account: key.account, table: key.table) {
                if let change = entries[key]?.change, change.until > date { entries[key]?.change?.until = date }
                for (name, change) in entries[key]?.indexes ?? [:] where change.until > date {
                    entries[key]?.indexes[name]?.until = date
                }
            }
        }
    }

    /// Forgets the counts of the tables `scope` names (every table's by default), so their next description counts
    /// afresh.
    package func refreshCounts(_ scope: DynamoDBStandInScope = .everything) {
        storage.withLock { entries in
            for key in entries.keys where scope.contains(account: key.account, table: key.table) {
                entries[key]?.counts = nil
                entries[key]?.indexCounts = [:]
                entries[key]?.countedAt = nil
            }
        }
    }

    /// Every entry, for the control endpoint's `GET state`: one object per table, sorted by account, region and name.
    package func state(at now: Date) -> DynamoDBStandInJSON {
        let entries = storage.withLock { $0 }
        let sorted = entries.sorted { ($0.key.account, $0.key.region, $0.key.table) < ($1.key.account, $1.key.region, $1.key.table) }
        return .array(sorted.map { key, entry in
            var object: [String: DynamoDBStandInJSON] = [
                "account": .string(key.account), "region": .string(key.region), "table": .string(key.table), "tableId": .string(entry.tableID),
                "status": .string(entry.change.flatMap { $0.isOn(at: now) ? $0.status : nil } ?? (entry.deleted == nil ? Self.active : "DELETED")),
            ]
            var indexes: [String: DynamoDBStandInJSON] = [:]
            for (name, change) in entry.indexes where change.isOn(at: now) {
                indexes[name] = .string(change.status)
            }
            if !indexes.isEmpty { object["indexes"] = .object(indexes) }
            if let counts = entry.counts {
                object["itemCount"] = counts.items
                object["sizeBytes"] = counts.bytes
            }
            return .object(object)
        })
    }
}
