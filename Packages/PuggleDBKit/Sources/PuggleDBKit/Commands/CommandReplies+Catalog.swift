import Foundation

/// The connection tree's listings, read from `listDatabases`, `listCollections` and
/// `listIndexes` replies.
extension CommandReplies {
    /// `listDatabases`'s entries in the server's order, with their sizes when it sent them.
    public static func databaseInfos(_ reply: BSONDocument) throws(InvalidReplyError) -> [DatabaseInfo] {
        guard let entries = reply["databases"]?.arrayValue else { throw InvalidReplyError(field: "databases") }
        return try entries.map { entry throws(InvalidReplyError) in
            guard let document = entry.documentValue, let name = document["name"]?.stringValue else {
                throw InvalidReplyError(field: "databases.name")
            }
            return DatabaseInfo(
                name: name,
                sizeOnDisk: document["sizeOnDisk"]?.exactInteger.map(Int64.init),
                isEmpty: document["empty"]?.flag
            )
        }
    }

    /// `listCollections`'s entries, `system.*` included, sorted by name the way people read
    /// names: without regard to case, numbers by value.
    public static func collectionInfos(_ documents: [BSONDocument]) throws(InvalidReplyError) -> [CollectionInfo] {
        var collections: [CollectionInfo] = []
        collections.reserveCapacity(documents.count)
        for document in documents {
            guard let name = document["name"]?.stringValue else { throw InvalidReplyError(field: "name") }
            let kind = CollectionSummary.Kind(serverType: document["type"]?.stringValue)
            let info = document["info"]?.documentValue
            let isReadOnly = kind == .view || info?["readOnly"]?.flag == true
            collections.append(CollectionInfo(name: name, kind: kind, options: document["options"]?.documentValue ?? [:], isReadOnly: isReadOnly))
        }
        return collections.sorted(by: nameOrder)
    }

    /// `listIndexes`'s entries in the server's order (the `_id` index first).
    public static func indexInfos(_ documents: [BSONDocument]) throws(InvalidReplyError) -> [IndexInfo] {
        try documents.map { document throws(InvalidReplyError) in
            guard let name = document["name"]?.stringValue else { throw InvalidReplyError(field: "name") }
            guard let keys = document["key"]?.documentValue else { throw InvalidReplyError(field: "key") }
            return IndexInfo(name: name, keys: keys, document: document)
        }
    }

    private static func nameOrder(_ lhs: CollectionInfo, _ rhs: CollectionInfo) -> Bool {
        switch lhs.name.compare(rhs.name, options: [.caseInsensitive, .numeric]) {
        case .orderedAscending: true
        case .orderedDescending: false
        case .orderedSame: lhs.name.utf8.lexicographicallyPrecedes(rhs.name.utf8)
        }
    }
}
