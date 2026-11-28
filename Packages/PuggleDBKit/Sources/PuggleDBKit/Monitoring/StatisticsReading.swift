import Foundation

/// Puts collection statistics from the `$collStats` stage into the shape `collStats` gives them, for servers that
/// refuse `collStats`.
enum StatisticsReading {
    /// One document from `$collStats`' results: the only one as it is, or for a sharded collection (one document per
    /// shard) their figures added up as `collStats` adds them on a router, with `sharded: true` and each shard's own
    /// document under `shards`.
    static func combined(_ documents: [BSONDocument], namespace: String) -> BSONDocument {
        guard documents.count > 1 else { return documents.first ?? empty(namespace: namespace) }
        var count: Int64 = 0
        var size: Int64 = 0
        var storageSize: Int64 = 0
        var freeStorageSize: Int64 = 0
        var totalIndexSize: Int64 = 0
        var indexSizes: [(name: String, bytes: Int64)] = []
        var capped = false
        var maxSize: Int64?
        var maxDocuments: Int64?
        var shards = BSONDocument()
        for (index, document) in documents.enumerated() {
            let stats = document["storageStats"]?.documentValue ?? document
            count += StatusReading.int64(stats["count"] ?? document["count"]) ?? 0
            size += StatusReading.int64(stats["size"]) ?? 0
            storageSize += StatusReading.int64(stats["storageSize"]) ?? 0
            freeStorageSize += StatusReading.int64(stats["freeStorageSize"]) ?? 0
            totalIndexSize += StatusReading.int64(stats["totalIndexSize"]) ?? 0
            for element in stats["indexSizes"]?.documentValue ?? [:] {
                let bytes = StatusReading.int64(element.value) ?? 0
                if let position = indexSizes.firstIndex(where: { $0.name == element.key }) {
                    indexSizes[position].bytes += bytes
                } else {
                    indexSizes.append((element.key, bytes))
                }
            }
            capped = capped || StatusReading.bool(stats["capped"]) == true
            maxSize = StatusReading.int64(stats["maxSize"]) ?? maxSize
            maxDocuments = StatusReading.int64(stats["max"]) ?? maxDocuments
            shards.append(document["shard"]?.stringValue ?? "shard \(index + 1)", .document(document))
        }
        var combined: BSONDocument = ["ns": .string(namespace), "sharded": .bool(true), "size": .int64(size), "count": .int64(count)]
        if count > 0 { combined.append("avgObjSize", .int64(size / count)) }
        combined.append("storageSize", .int64(storageSize))
        combined.append("freeStorageSize", .int64(freeStorageSize))
        combined.append("capped", .bool(capped))
        if let maxDocuments { combined.append("max", .int64(maxDocuments)) }
        if let maxSize { combined.append("maxSize", .int64(maxSize)) }
        combined.append("totalIndexSize", .int64(totalIndexSize))
        combined.append("indexSizes", .document(BSONDocument(elements: indexSizes.map { BSONElement(key: $0.name, value: .int64($0.bytes)) })))
        combined.append("shards", .document(shards))
        return combined
    }

    /// What `collStats` says of a collection that doesn't exist: nothing in it.
    static func empty(namespace: String) -> BSONDocument {
        [
            "ns": .string(namespace), "size": .int32(0), "count": .int32(0), "storageSize": .int32(0), "totalSize": .int32(0),
            "nindexes": .int32(0), "totalIndexSize": .int32(0), "indexSizes": .document([:]),
        ]
    }
}
