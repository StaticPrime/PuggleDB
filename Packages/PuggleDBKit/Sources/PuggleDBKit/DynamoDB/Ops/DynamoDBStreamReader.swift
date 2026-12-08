import Foundation

/// A stream's shards as a family: each closed shard's records go on in its children, so a shard is read after its
/// parent for each item's changes to come in the order they were made. A shard whose parent is no longer listed (its
/// records were trimmed after 24 hours) is a root.
public struct DynamoDBShardTree: Hashable, Sendable {
    /// One row of the tree as the outline shows it.
    public struct Row: Hashable, Sendable, Identifiable {
        public var shard: DynamoDBStreamShard
        public var depth: Int

        public var id: String { shard.id }
    }

    public private(set) var shards: [DynamoDBStreamShard]

    public init(_ shards: [DynamoDBStreamShard] = []) {
        self.shards = []
        add(shards)
    }

    /// Adds shards not in the tree yet, and updates those that are (a shard that closed since).
    public mutating func add(_ more: [DynamoDBStreamShard]) {
        for shard in more {
            if let index = shards.firstIndex(where: { $0.id == shard.id }) { shards[index] = shard } else { shards.append(shard) }
        }
    }

    public func shard(_ id: String) -> DynamoDBStreamShard? {
        shards.first { $0.id == id }
    }

    /// The shards whose parent isn't in the tree, oldest first.
    public var roots: [DynamoDBStreamShard] {
        let ids = Set(shards.map(\.id))
        return shards.filter { $0.parentID.map { !ids.contains($0) } ?? true }.sorted(by: Self.older)
    }

    public func children(of id: String) -> [DynamoDBStreamShard] {
        shards.filter { $0.parentID == id }.sorted(by: Self.older)
    }

    /// Every shard, each right after its parent's line of shards: the order reading the whole stream goes in.
    public var rows: [Row] {
        var rows: [Row] = []
        var seen: Set<String> = []
        func visit(_ shard: DynamoDBStreamShard, depth: Int) {
            guard seen.insert(shard.id).inserted else { return }
            rows.append(Row(shard: shard, depth: depth))
            for child in children(of: shard.id) { visit(child, depth: depth + 1) }
        }
        for root in roots { visit(root, depth: 0) }
        // A loop of parents (which DynamoDB never makes) still lists every shard once.
        for shard in shards where !seen.contains(shard.id) { visit(shard, depth: 0) }
        return rows
    }

    public var openCount: Int { shards.filter(\.isOpen).count }

    private static func older(_ a: DynamoDBStreamShard, _ b: DynamoDBStreamShard) -> Bool {
        switch (a.startingSequenceNumber, b.startingSequenceNumber) {
        case (let x?, let y?) where x != y: DynamoDBSequenceNumber.precedes(x, y)
        default: a.id < b.id
        }
    }
}

/// Reading a stream's records: the whole stream (every shard, each after its parent, finding children as shards
/// close), or one shard, from its oldest record, from now on, or from a sequence number. Each `read` returns what came
/// since the last; calling it again on a timer follows the stream as it's written.
public actor DynamoDBStreamReader {
    /// What's read.
    public enum Scope: Hashable, Sendable {
        /// Every shard, parents before children.
        case wholeStream
        /// One shard alone.
        case shard(String)
    }

    /// What one `read` brought.
    public struct Batch: Sendable {
        public var records: [DynamoDBStreamRecord]
        /// Whether every shard being read has given all it has for now (following goes on later).
        public var isCaughtUp: Bool
        /// Whether there's nothing more to read, ever: every shard read is closed and read to its end.
        public var isFinished: Bool
        /// The shards read to their end in this read.
        public var closedShards: [String]
        /// Things the reader did that the person should know, in plain sentences.
        public var notes: [String]
        public var tree: DynamoDBShardTree
    }

    public let streamARN: String
    public let scope: Scope
    public let start: DynamoDBShardPosition
    public private(set) var tree: DynamoDBShardTree

    private let client: DynamoDBClient
    /// Most records one GetRecords call returns.
    private let pageSize: Int
    /// Most GetRecords calls one `read` makes.
    private let callsPerRead = 25
    private var iterators: [String: String] = [:]
    private var lastSequence: [String: String] = [:]
    /// Shards read to their end.
    private var done: Set<String> = []
    /// Closed shards passed over when reading from now on.
    private var skipped: Set<String> = []
    private var begun = false

    /// A reader of the stream described (with all its shards, from `DynamoDBStreams.describe`).
    public init(client: DynamoDBClient, stream: DynamoDBStreamDescription, scope: Scope = .wholeStream, start: DynamoDBShardPosition = .trimHorizon,
                pageSize: Int = 100) {
        self.client = client
        streamARN = stream.arn
        self.scope = scope
        self.start = start
        self.pageSize = min(max(pageSize, 1), 1000)
        tree = DynamoDBShardTree(stream.shards)
    }

    /// Reads up to `limit` records: from each shard that's ready (its parent read to its end), until there are that
    /// many, every shard has given all it has for now, or 25 calls were made.
    public func read(limit: Int = 200) async throws -> Batch {
        var notes: [String] = []
        if !begun {
            begun = true
            if case .shard(let id) = scope, tree.shard(id) == nil {
                throw DynamoDBError(code: "ResourceNotFoundException", message: "The stream has no shard \(id).", status: 400, service: .streams,
                                    operation: "GetShardIterator")
            }
            // From now on, a closed shard has nothing new: only the open ones (and the children they'll have) are read.
            if start == .latest, scope == .wholeStream {
                skipped = Set(tree.shards.filter { !$0.isOpen }.map(\.id))
                done.formUnion(skipped)
            }
        }
        var records: [DynamoDBStreamRecord] = []
        var closed: [String] = []
        var calls = 0
        var caughtUp = false
        reading: while records.count < limit {
            let ready = readyShards()
            if ready.isEmpty {
                caughtUp = true
                break
            }
            var moved = false
            for shard in ready {
                guard records.count < limit, calls < callsPerRead else { break reading }
                calls += 1
                let page = try await nextPage(of: shard, limit: min(pageSize, limit - records.count), notes: &notes)
                records += page.records
                if !page.records.isEmpty { moved = true }
                if page.isEnd {
                    done.insert(shard.id)
                    closed.append(shard.id)
                    moved = true
                    if scope == .wholeStream { try await findChildren(of: shard.id) }
                } else if !shard.isOpen, page.records.isEmpty {
                    // A closed shard can answer empty pages before its end: keep going.
                    moved = true
                }
            }
            if !moved {
                caughtUp = true
                break
            }
        }
        let scoped = tree.shards.filter(inScope)
        let finished = !scoped.isEmpty && scoped.allSatisfy { done.contains($0.id) }
        return Batch(records: records, isCaughtUp: caughtUp || finished, isFinished: finished, closedShards: closed, notes: notes, tree: tree)
    }

    // MARK: Shards

    private func inScope(_ shard: DynamoDBStreamShard) -> Bool {
        switch scope {
        case .wholeStream: true
        case .shard(let id): shard.id == id
        }
    }

    /// The shards to read now: in scope, not read to their end, and with their parent read to its end (or gone).
    private func readyShards() -> [DynamoDBStreamShard] {
        tree.rows.map(\.shard).filter { shard in
            guard inScope(shard), !done.contains(shard.id) else { return false }
            guard scope == .wholeStream, let parent = shard.parentID, tree.shard(parent) != nil else { return true }
            return done.contains(parent)
        }
    }

    /// Adds a closed shard's children to the tree, by DescribeStream's CHILD_SHARDS filter. A server that doesn't
    /// know the filter is asked for the whole stream again.
    private func findChildren(of id: String) async throws {
        do {
            tree.add(try await client.send(DynamoDBDescribeStreamRequest(streamARN: streamARN, childrenOf: id)).shards)
        } catch let error as DynamoDBError where error.code == "ValidationException" || error.code == "SerializationException" {
            tree.add(try await DynamoDBStreams.describe(streamARN, client: client).shards)
        }
    }

    // MARK: Records

    private struct Page {
        var records: [DynamoDBStreamRecord]
        var isEnd: Bool
    }

    /// Where a shard's reading starts: the reader's start for the shard asked for (or every shard, from the oldest or
    /// from now on), and the oldest record of a child found while reading.
    private func startPosition(of shard: DynamoDBStreamShard) -> DynamoDBShardPosition {
        if let last = lastSequence[shard.id] { return .afterSequenceNumber(last) }
        switch scope {
        case .shard: return start
        case .wholeStream:
            guard start == .latest else { return .trimHorizon }
            // A child of a shard read to its end holds only changes made since reading began.
            if let parent = shard.parentID, done.contains(parent), !skipped.contains(parent) { return .trimHorizon }
            return .latest
        }
    }

    private func nextPage(of shard: DynamoDBStreamShard, limit: Int, notes: inout [String]) async throws -> Page {
        guard let iterator = try await shardIterator(for: shard, notes: &notes) else { return Page(records: [], isEnd: true) }
        do {
            return try await fetch(shard, at: iterator, limit: limit)
        } catch let error as DynamoDBError where error.code == "ExpiredIteratorException" {
            // An iterator lasts 15 minutes: pick up after the last record read.
            iterators[shard.id] = nil
            guard let fresh = try await shardIterator(for: shard, notes: &notes) else { return Page(records: [], isEnd: true) }
            return try await fetch(shard, at: fresh, limit: limit)
        } catch let error as DynamoDBError where error.code == "TrimmedDataAccessException" {
            notes.append("Records of shard \(shard.id) were trimmed while it was read (they're kept for 24 hours): reading goes on from its "
                + "oldest record kept.")
            iterators[shard.id] = nil
            lastSequence[shard.id] = nil
            guard let fresh = try await client.send(DynamoDBGetShardIteratorRequest(streamARN: streamARN, shardID: shard.id, position: .trimHorizon))
            else { return Page(records: [], isEnd: true) }
            return try await fetch(shard, at: fresh, limit: limit)
        }
    }

    private func shardIterator(for shard: DynamoDBStreamShard, notes: inout [String]) async throws -> String? {
        if let iterator = iterators[shard.id] { return iterator }
        let position = startPosition(of: shard)
        do {
            let iterator = try await client.send(DynamoDBGetShardIteratorRequest(streamARN: streamARN, shardID: shard.id, position: position))
            iterators[shard.id] = iterator
            return iterator
        } catch let error as DynamoDBError where error.code == "TrimmedDataAccessException" && position.sequenceNumber != nil {
            notes.append("The record with sequence number \(position.sequenceNumber ?? "") was trimmed (records are kept for 24 hours): reading "
                + "starts at shard \(shard.id)’s oldest record kept.")
            let iterator = try await client.send(DynamoDBGetShardIteratorRequest(streamARN: streamARN, shardID: shard.id, position: .trimHorizon))
            iterators[shard.id] = iterator
            return iterator
        } catch let error as DynamoDBError where error.isNotFound && scope == .wholeStream {
            notes.append("Shard \(shard.id) is gone: its records were trimmed.")
            return nil
        }
    }

    private func fetch(_ shard: DynamoDBStreamShard, at iterator: String, limit: Int) async throws -> Page {
        let reply = try await client.send(DynamoDBGetStreamRecordsRequest(shardIterator: iterator, limit: limit))
        let records = reply.records.map { record in
            var record = record
            record.shardID = shard.id
            return record
        }
        if let last = records.last?.sequenceNumber, !last.isEmpty { lastSequence[shard.id] = last }
        iterators[shard.id] = reply.nextShardIterator
        return Page(records: records, isEnd: reply.nextShardIterator == nil)
    }
}

/// A table's streams and their shards.
public enum DynamoDBStreams {
    /// The table's streams: the current one first, then those turned off in the last 24 hours, newest first.
    public static func streams(of table: String, client: DynamoDBClient) async throws -> [DynamoDBStreamSummary] {
        var streams: [DynamoDBStreamSummary] = []
        var start: String?
        repeat {
            let page = try await client.send(DynamoDBListStreamsRequest(tableName: table, exclusiveStartStreamARN: start))
            streams += page.streams
            start = page.lastEvaluatedStreamARN
        } while start != nil && streams.count < 1000
        return streams.sorted { $0.label > $1.label }
    }

    /// The stream with every shard, a page of 100 at a time.
    public static func describe(_ streamARN: String, client: DynamoDBClient, maxShards: Int = 10_000) async throws -> DynamoDBStreamDescription {
        var description = try await client.send(DynamoDBDescribeStreamRequest(streamARN: streamARN, limit: 100))
        while let next = description.lastEvaluatedShardID, description.shards.count < maxShards {
            let page = try await client.send(DynamoDBDescribeStreamRequest(streamARN: streamARN, exclusiveStartShardID: next, limit: 100))
            description.shards += page.shards
            description.lastEvaluatedShardID = page.lastEvaluatedShardID
            if page.shards.isEmpty { break }
        }
        return description
    }

    /// What the stream's records hold, by its view type.
    public static func viewTypeWords(_ viewType: String) -> String {
        DynamoDBOpsStream.words(viewType)
    }
}
