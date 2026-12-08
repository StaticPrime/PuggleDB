import Foundation

/// Where a table tab's next page starts: each segment's start key (one segment for a Query or a plain Scan), and which
/// segments have no more pages.
public struct DynamoDBReadCursor: Hashable, Sendable {
    /// Each segment's `ExclusiveStartKey`; nil for a segment's first page.
    public var startKeys: [DynamoDBItem?]
    /// Whether each segment's pages have all been read.
    public var finished: [Bool]

    /// The first page of `segments` segments.
    public init(segments: Int = 1) {
        let count = max(1, segments)
        startKeys = Array(repeating: nil, count: count)
        finished = Array(repeating: false, count: count)
    }

    /// Whether every segment has been read to its end.
    public var isFinished: Bool { finished.allSatisfy(\.self) }

    /// Whether this is where the reading starts.
    public var isStart: Bool { startKeys.allSatisfy { $0 == nil } && !finished.contains(true) }

    public var segments: Int { startKeys.count }
}

/// One page as the table tab shows it: the items of every segment read for it, the counts summed, the capacity each
/// request used, and where the next page starts.
public struct DynamoDBReadPage: Hashable, Sendable {
    public var items: [DynamoDBItem]
    /// Items kept (after the filter).
    public var count: Int
    /// Items read (before the filter).
    public var scannedCount: Int
    /// The capacity of each request, when the requests asked.
    public var consumedCapacity: [DynamoDBConsumedCapacity]
    /// How many requests the page took: one per segment read.
    public var requests: Int
    public var next: DynamoDBReadCursor

    public init(items: [DynamoDBItem] = [], count: Int = 0, scannedCount: Int = 0, consumedCapacity: [DynamoDBConsumedCapacity] = [],
                requests: Int = 0, next: DynamoDBReadCursor = DynamoDBReadCursor()) {
        self.items = items
        self.count = count
        self.scannedCount = scannedCount
        self.consumedCapacity = consumedCapacity
        self.requests = requests
        self.next = next
    }

    /// Whether more pages follow.
    public var hasMore: Bool { !next.isFinished }
}

/// Reads a table tab's request a page at a time: a Query, a Scan, or a parallel Scan whose segments are read side by
/// side, one request per unfinished segment for each page.
public enum DynamoDBPageReader {
    /// What the tab asks besides the saved request's own settings.
    public struct Settings: Hashable, Sendable {
        /// Parallel scan segments; 1 for an ordinary read. Queries always read one.
        public var segments: Int
        /// `Select`: `COUNT` to count without items.
        public var select: DynamoDBSelect?
        public var returnConsumedCapacity: DynamoDBReturnConsumedCapacity?

        public init(segments: Int = 1, select: DynamoDBSelect? = nil, returnConsumedCapacity: DynamoDBReturnConsumedCapacity? = nil) {
            self.segments = segments
            self.select = select
            self.returnConsumedCapacity = returnConsumedCapacity
        }
    }

    /// The most segments DynamoDB takes in one parallel Scan.
    public static let maximumSegments = 1_000_000

    /// The requests a page sends from `cursor`: one Query, or one Scan per unfinished segment.
    public static func requests(_ request: DynamoDBSavedRequest, settings: Settings,
                                cursor: DynamoDBReadCursor) throws(DynamoDBValueError) -> [(segment: Int, request: any DynamoDBPagedRead)] {
        var options = try request.readOptions()
        options.select = settings.select
        options.returnConsumedCapacity = settings.returnConsumedCapacity
        if let query = try request.queryRequest() {
            var page = query
            page.options = options
            page.options.exclusiveStartKey = cursor.startKeys.first ?? nil
            return cursor.isFinished ? [] : [(0, page)]
        }
        let segments = cursor.segments
        var result: [(segment: Int, request: any DynamoDBPagedRead)] = []
        for segment in 0..<segments where !cursor.finished[segment] {
            var scan = DynamoDBScanRequest(tableName: request.tableName, segment: segments > 1 ? segment : nil,
                                           totalSegments: segments > 1 ? segments : nil, options: options)
            scan.options.exclusiveStartKey = cursor.startKeys[segment]
            result.append((segment, scan))
        }
        return result
    }

    /// Reads one page from `cursor`. A page may hold no items and still not be the last: DynamoDB stops at `Limit`
    /// items or 1 MB read before the filter.
    public static func page(_ request: DynamoDBSavedRequest, settings: Settings, cursor: DynamoDBReadCursor,
                            on dataPlane: any DynamoDBDataPlane) async throws -> DynamoDBReadPage {
        let planned = try requests(request, settings: settings, cursor: cursor)
        var pages: [Int: DynamoDBItemPage] = [:]
        if planned.count == 1, let only = planned.first {
            pages[only.segment] = try await read(only.request, on: dataPlane)
        } else {
            try await withThrowingTaskGroup(of: (Int, DynamoDBItemPage).self) { group in
                for entry in planned {
                    let segment = entry.segment, pagedRead = entry.request
                    group.addTask { (segment, try await read(pagedRead, on: dataPlane)) }
                }
                for try await (segment, page) in group { pages[segment] = page }
            }
        }
        var result = DynamoDBReadPage(next: cursor)
        result.requests = planned.count
        for segment in pages.keys.sorted() {
            guard let page = pages[segment] else { continue }
            result.items += page.items
            result.count += page.count
            result.scannedCount += page.scannedCount
            if let capacity = page.consumedCapacity { result.consumedCapacity.append(capacity) }
            result.next.startKeys[segment] = page.lastEvaluatedKey
            result.next.finished[segment] = page.lastEvaluatedKey == nil
        }
        return result
    }

    private static func read(_ request: any DynamoDBPagedRead, on dataPlane: any DynamoDBDataPlane) async throws -> DynamoDBItemPage {
        if let query = request as? DynamoDBQueryRequest { return try await dataPlane.query(query) }
        if let scan = request as? DynamoDBScanRequest { return try await dataPlane.scan(scan) }
        throw DynamoDBValueError("The request isn’t a Query or a Scan.")
    }
}

/// Requests as a Preview shows them: the operation, then the body DynamoDB is sent, pretty-printed.
public enum DynamoDBRequestPreview {
    /// "Query" and its body, with two spaces per level.
    public static func text(_ request: some DynamoDBRequest) -> String {
        let body = (try? request.body()) ?? Data()
        return type(of: request).operation + "\n" + pretty(body)
    }

    /// JSON bytes pretty-printed with two spaces per level; as they are when they don't read.
    public static func pretty(_ data: Data) -> String {
        guard let json = try? RelationalJSONParser.parse(Array(data)) else { return String(decoding: data, as: UTF8.self) }
        return String(decoding: RelationalJSONWriter.bytes(json, pretty: true), as: UTF8.self)
    }
}
