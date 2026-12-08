import Foundation

/// Incremental exports: what changed between `ExportFromTime` (inclusive) and `ExportToTime` (exclusive), found by
/// comparing the table's point-in-time snapshots, one record per changed item as the export output page shows it.
///
/// An item put in the window has its keys and new image; one changed has both images (or only the new with
/// `NEW_IMAGE`); one deleted has its keys and old image (or only its keys); one put and deleted in the window has
/// nothing. `WriteTimestampMicros` is the time of the snapshot in which the item last changed.
package enum DynamoDBStandInIncrementalExport {
    /// One changed item.
    package struct Change: Sendable, Equatable {
        package var keys: DynamoDBStandInJSON
        package var oldImage: DynamoDBStandInJSON?
        package var newImage: DynamoDBStandInJSON?
        package var written: Date
    }

    /// The changes between the table as it was just before `from` and just before `to`.
    package static func changes(in snapshots: [DynamoDBStandInTableSnapshot], from: Date, to: Date) -> [Change] {
        guard let first = snapshots.first else { return [] }
        let before = snapshots.last { $0.taken < from } ?? first
        let during = snapshots.filter { $0.taken >= from && $0.taken < to && $0.taken > before.taken }
        let keyNames = DynamoDBStandInTableSnapshot.keyNames(of: before.description)
        func key(_ item: DynamoDBStandInJSON) -> DynamoDBStandInJSON {
            .object(Dictionary(uniqueKeysWithValues: keyNames.compactMap { name in item[name].map { (name, $0) } }))
        }
        func byKey(_ snapshot: DynamoDBStandInTableSnapshot) -> [DynamoDBStandInJSON: DynamoDBStandInJSON] {
            Dictionary(snapshot.items.map { (key($0), $0) }, uniquingKeysWith: { _, last in last })
        }
        let old = byKey(before)
        var current = old
        var written: [DynamoDBStandInJSON: Date] = [:]
        for snapshot in during {
            let next = byKey(snapshot)
            for itemKey in Set(current.keys).union(next.keys) where current[itemKey] != next[itemKey] {
                written[itemKey] = snapshot.taken
            }
            current = next
        }
        return written.keys.sorted { $0.text < $1.text }.compactMap { itemKey in
            guard old[itemKey] != current[itemKey], let date = written[itemKey] else { return nil }
            return Change(keys: itemKey, oldImage: old[itemKey], newImage: current[itemKey], written: date)
        }
    }

    /// A change's line in `format`, with the old image only for `NEW_AND_OLD_IMAGES`.
    package static func line(_ change: Change, format: String, view: String) -> String {
        let micros = String(Int64((change.written.timeIntervalSince1970 * 1_000_000).rounded()))
        let oldImage = view == "NEW_AND_OLD_IMAGES" ? change.oldImage : nil
        if format == "ION" {
            var members = ["Keys:" + DynamoDBStandInExportFormats.ion(map: change.keys),
                           "Metadata:{WriteTimestampMicros:" + DynamoDBStandInExportFormats.decimal(micros) + "}"]
            if let oldImage { members.append("OldImage:" + DynamoDBStandInExportFormats.ion(map: oldImage)) }
            if let newImage = change.newImage { members.append("NewImage:" + DynamoDBStandInExportFormats.ion(map: newImage)) }
            return "$ion_1_0 {Record:{" + members.joined(separator: ",") + "}}"
        }
        var record: [String: DynamoDBStandInJSON] = ["Metadata": ["WriteTimestampMicros": ["N": .string(micros)]], "Keys": change.keys]
        record["OldImage"] = oldImage
        record["NewImage"] = change.newImage
        return DynamoDBStandInJSON.object(record).text
    }
}
