import Foundation

/// Reads a Query or a Scan a page at a time: each page starts where the last one's `lastEvaluatedKey` left off, and
/// the pages end when a page has none. A page may be empty and still not be the last.
public struct DynamoDBPager: Sendable {
    /// What one page's request is: its read with `exclusiveStartKey` set.
    private let fetch: @Sendable (DynamoDBItem?) async throws -> DynamoDBItemPage
    /// Where the next page starts; nil before the first page and after the last.
    public private(set) var nextStartKey: DynamoDBItem?
    /// Whether every page has been read.
    public private(set) var isFinished = false
    /// How many pages have been read.
    public private(set) var pagesRead = 0

    /// A pager over a Query's pages, starting at the request's own `exclusiveStartKey`.
    public static func query(_ request: DynamoDBQueryRequest, on dataPlane: any DynamoDBDataPlane) -> DynamoDBPager {
        DynamoDBPager(start: request.options.exclusiveStartKey) { start in
            var page = request
            page.options.exclusiveStartKey = start
            return try await dataPlane.query(page)
        }
    }

    /// A pager over a Scan's (or one parallel scan segment's) pages, starting at the request's own `exclusiveStartKey`.
    public static func scan(_ request: DynamoDBScanRequest, on dataPlane: any DynamoDBDataPlane) -> DynamoDBPager {
        DynamoDBPager(start: request.options.exclusiveStartKey) { start in
            var page = request
            page.options.exclusiveStartKey = start
            return try await dataPlane.scan(page)
        }
    }

    private init(start: DynamoDBItem?, fetch: @escaping @Sendable (DynamoDBItem?) async throws -> DynamoDBItemPage) {
        nextStartKey = start
        self.fetch = fetch
    }

    /// The next page; nil once the last has been read.
    public mutating func next() async throws -> DynamoDBItemPage? {
        guard !isFinished else { return nil }
        let page = try await fetch(nextStartKey)
        pagesRead += 1
        nextStartKey = page.lastEvaluatedKey
        isFinished = page.lastEvaluatedKey == nil
        return page
    }

    /// Reads pages until `limit` items have come (or the pages end), and returns them: at most `limit`.
    public mutating func items(upTo limit: Int) async throws -> [DynamoDBItem] {
        var items: [DynamoDBItem] = []
        while items.count < limit, let page = try await next() {
            items += page.items.prefix(limit - items.count)
        }
        return items
    }
}

/// Reads a PartiQL statement's pages: the same statement and parameters each time, with the last page's `nextToken`.
public struct DynamoDBStatementPager: Sendable {
    private let request: DynamoDBExecuteStatementRequest
    private let client: DynamoDBClient
    /// Where the next page starts.
    public private(set) var nextToken: String?
    public private(set) var isFinished = false

    public init(_ request: DynamoDBExecuteStatementRequest, on client: DynamoDBClient) {
        self.request = request
        self.client = client
        nextToken = request.nextToken
    }

    /// The next page; nil once the last has been read.
    public mutating func next() async throws -> DynamoDBExecuteStatementReply? {
        guard !isFinished else { return nil }
        var page = request
        page.nextToken = nextToken
        let reply = try await client.send(page)
        nextToken = reply.nextToken
        isFinished = reply.nextToken == nil
        return reply
    }
}

/// How batches ask again for what DynamoDB didn't get to: full jitter on an exponential wait, and how many rounds in
/// a row may make no progress before the batch gives up.
public struct DynamoDBBatchPolicy: Sendable {
    /// The first wait's base.
    public var base: Duration
    /// The longest one wait may be.
    public var maxDelay: Duration
    /// Rounds in a row that may get nothing done before the batch fails.
    public var maxRoundsWithoutProgress: Int
    /// Waits between rounds; tests skip the waits.
    public var sleep: @Sendable (Duration) async throws -> Void

    public init(base: Duration = .milliseconds(50), maxDelay: Duration = .seconds(20), maxRoundsWithoutProgress: Int = 8,
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.base = base
        self.maxDelay = maxDelay
        self.maxRoundsWithoutProgress = maxRoundsWithoutProgress
        self.sleep = sleep
    }

    /// The wait before round `round + 1`, after `round` rounds (from 1).
    func delay(afterRound round: Int) -> Duration {
        min(base * Double(1 << min(max(round - 1, 0), 20)), maxDelay) * Double.random(in: 0...1)
    }
}

/// BatchGetItem and BatchWriteItem for any number of keys and writes: split into requests DynamoDB takes (100 keys, 25
/// writes), each sent again with what came back unprocessed, after a growing wait, until nothing is left.
public enum DynamoDBBatches {
    /// Reads every key, `keys` table by table, asking again for unprocessed keys. Returns the items found by table
    /// (missing ones left out) and the capacity each request used. Throws `DynamoDBError` (`PuggleDB.Unprocessed`) when
    /// DynamoDB gets nothing done for several rounds in a row.
    public static func getAll(_ keys: [String: DynamoDBKeysAndAttributes], on dataPlane: any DynamoDBDataPlane,
                              returnConsumedCapacity: DynamoDBReturnConsumedCapacity? = nil,
                              policy: DynamoDBBatchPolicy = DynamoDBBatchPolicy()) async throws -> DynamoDBBatchGetItemReply {
        var result = DynamoDBBatchGetItemReply()
        for chunk in chunks(of: keys) {
            var pending = chunk
            var idleRounds = 0
            var round = 0
            while !pending.isEmpty {
                try Task.checkCancellation()
                if round > 0 { try await policy.sleep(policy.delay(afterRound: round)) }
                round += 1
                let reply = try await dataPlane.batchGetItem(DynamoDBBatchGetItemRequest(requestItems: pending, returnConsumedCapacity: returnConsumedCapacity))
                for (table, items) in reply.responses { result.responses[table, default: []] += items }
                result.consumedCapacity += reply.consumedCapacity
                let before = pending.values.reduce(0) { $0 + $1.keys.count }
                pending = reply.unprocessedKeys
                let after = pending.values.reduce(0) { $0 + $1.keys.count }
                idleRounds = after >= before ? idleRounds + 1 : 0
                if !pending.isEmpty, idleRounds >= policy.maxRoundsWithoutProgress {
                    throw unprocessed(after, operation: DynamoDBBatchGetItemRequest.operation, verb: "read")
                }
            }
        }
        return result
    }

    /// Sends every write, `writes` table by table in order, sending unprocessed ones again. Returns the capacity each
    /// request used and the item collection metrics. Throws `DynamoDBError` (`PuggleDB.Unprocessed`) when DynamoDB gets
    /// nothing done for several rounds in a row; what was sent before stays written.
    public static func writeAll(_ writes: [String: [DynamoDBWriteRequest]], on dataPlane: any DynamoDBDataPlane,
                                returnConsumedCapacity: DynamoDBReturnConsumedCapacity? = nil,
                                policy: DynamoDBBatchPolicy = DynamoDBBatchPolicy(),
                                progress: @Sendable (Int) -> Void = { _ in }) async throws -> DynamoDBBatchWriteItemReply {
        var result = DynamoDBBatchWriteItemReply()
        for chunk in chunks(of: writes) {
            var pending = chunk
            var idleRounds = 0
            var round = 0
            while !pending.isEmpty {
                try Task.checkCancellation()
                if round > 0 { try await policy.sleep(policy.delay(afterRound: round)) }
                round += 1
                let reply = try await dataPlane.batchWriteItem(DynamoDBBatchWriteItemRequest(requestItems: pending,
                                                                                             returnConsumedCapacity: returnConsumedCapacity))
                result.consumedCapacity += reply.consumedCapacity
                for (table, metrics) in reply.itemCollectionMetrics { result.itemCollectionMetrics[table, default: []] += metrics }
                let before = pending.values.reduce(0) { $0 + $1.count }
                pending = reply.unprocessedItems
                let after = pending.values.reduce(0) { $0 + $1.count }
                if before > after { progress(before - after) }
                idleRounds = after >= before ? idleRounds + 1 : 0
                if !pending.isEmpty, idleRounds >= policy.maxRoundsWithoutProgress {
                    throw unprocessed(after, operation: DynamoDBBatchWriteItemRequest.operation, verb: "write")
                }
            }
        }
        return result
    }

    /// The keys split into requests of at most 100 keys, keeping each table's settings.
    static func chunks(of keys: [String: DynamoDBKeysAndAttributes]) -> [[String: DynamoDBKeysAndAttributes]] {
        var result: [[String: DynamoDBKeysAndAttributes]] = []
        var current: [String: DynamoDBKeysAndAttributes] = [:]
        var count = 0
        for table in keys.keys.sorted() {
            guard let entry = keys[table] else { continue }
            var remaining = entry.keys[...]
            while !remaining.isEmpty {
                let room = DynamoDBBatchGetItemRequest.maxKeys - count
                let taken = remaining.prefix(room)
                remaining = remaining.dropFirst(taken.count)
                var part = current[table] ?? DynamoDBKeysAndAttributes(keys: [], consistentRead: entry.consistentRead,
                                                                        projectionExpression: entry.projectionExpression,
                                                                        expressionAttributeNames: entry.expressionAttributeNames)
                part.keys += taken
                current[table] = part
                count += taken.count
                if count == DynamoDBBatchGetItemRequest.maxKeys {
                    result.append(current)
                    current = [:]
                    count = 0
                }
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    /// The writes split into requests of at most 25, in order.
    static func chunks(of writes: [String: [DynamoDBWriteRequest]]) -> [[String: [DynamoDBWriteRequest]]] {
        var result: [[String: [DynamoDBWriteRequest]]] = []
        var current: [String: [DynamoDBWriteRequest]] = [:]
        var count = 0
        for table in writes.keys.sorted() {
            for write in writes[table] ?? [] {
                current[table, default: []].append(write)
                count += 1
                if count == DynamoDBBatchWriteItemRequest.maxWrites {
                    result.append(current)
                    current = [:]
                    count = 0
                }
            }
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    private static func unprocessed(_ count: Int, operation: String, verb: String) -> DynamoDBError {
        DynamoDBError(code: DynamoDBError.ownPrefix + "Unprocessed",
                      message: "DynamoDB didn’t get to \(count == 1 ? "1 item" : "\(count) items") to \(verb) after several tries. The table may need "
                        + "more capacity; try again in a little while.",
                      operation: operation)
    }
}
