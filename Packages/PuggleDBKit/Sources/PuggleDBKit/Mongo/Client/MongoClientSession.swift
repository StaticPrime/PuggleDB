import Foundation

/// A live connection to a deployment, made by `MongoClientConnector`.
///
/// Reads follow the profile's read preference and are retried once, after finding the
/// deployment again, when the connection fails or the server says it isn't the primary any more.
/// Writes and other commands go to the primary and are never retried: a write sent and then
/// interrupted has an unknown outcome (`DatabaseError.writeOutcomeUnknown`).
final class MongoClientSession: MongoSession {
    /// How long a disconnect waits for the cursors it kills.
    static let disconnectCursorLimit = Duration.seconds(3)

    let profile: ConnectionProfile
    let cluster: Cluster
    let cursors: CursorRegistry
    /// The SSH tunnel the session's connections go through, closed last when the session disconnects.
    let tunnel: SSHTunnel?
    private let disconnected = LockedValue(false)

    init(profile: ConnectionProfile, cluster: Cluster, tunnel: SSHTunnel? = nil) {
        self.profile = profile
        self.cluster = cluster
        self.tunnel = tunnel
        cursors = CursorRegistry(opener: cluster.opener)
    }

    var server: ServerSummary { cluster.summary }

    var isDisconnected: Bool { disconnected.value }

    // MARK: Browsing

    func databases() async throws -> [DatabaseInfo] {
        if let listed = try await listDatabases(), !listed.isEmpty { return listed }
        return profile.defaultDatabase.map { [DatabaseInfo(name: $0)] } ?? []
    }

    /// The databases as the server lists them, or nil when the user may not list them.
    func listDatabases() async throws -> [DatabaseInfo]? {
        do {
            return try await read { connection, selection in
                let reply: BSONDocument
                do {
                    reply = try await connection.run(CommandBuilder.listDatabases(), database: "admin", readPreference: selection.readPreference).checked()
                } catch let refusal as ServerError where refusal.code == DatabaseError.unauthorizedCode {
                    // Sizes can need more privilege than names.
                    reply = try await connection.run(
                        CommandBuilder.listDatabases(nameOnly: true), database: "admin", readPreference: selection.readPreference
                    ).checked()
                }
                return try CommandReplies.databaseInfos(reply)
            }
        } catch let error as DatabaseError where error.serverCode == DatabaseError.unauthorizedCode {
            return nil
        }
    }

    func collections(in database: String) async throws -> [CollectionInfo] {
        let documents = try await read { connection, selection in
            do {
                return try await self.drain(CommandBuilder.listCollections(), database: database, on: connection, readPreference: selection.readPreference)
            } catch let refusal as ServerError where refusal.code == DatabaseError.unauthorizedCode {
                // Names alone are listed for any collection the user may use.
                return try await self.drain(CommandBuilder.listCollections(nameOnly: true), database: database, on: connection, readPreference: selection.readPreference)
            }
        }
        return try Self.mapped { () throws(InvalidReplyError) in try CommandReplies.collectionInfos(documents) }
    }

    func indexes(of namespace: CollectionNamespace) async throws -> [IndexInfo] {
        do {
            let documents = try await read { connection, selection in
                try await self.drain(
                    CommandBuilder.listIndexes(namespace.collection), database: namespace.database, on: connection, readPreference: selection.readPreference
                )
            }
            return try Self.mapped { () throws(InvalidReplyError) in try CommandReplies.indexInfos(documents) }
        } catch let error as DatabaseError where error.serverCode == ErrorMapping.namespaceNotFoundCode {
            return []
        }
    }

    /// The server's version, from `buildInfo`, such as "8.0.4".
    func serverVersion() async throws -> String {
        try await read { connection, selection in
            let reply = try await connection.run(CommandBuilder.buildInfo(), database: "admin", readPreference: selection.readPreference).checked()
            return try Self.mapped { () throws(InvalidReplyError) in try CommandReplies.serverVersion(reply) }
        }
    }

    // MARK: Reading

    func page(of namespace: CollectionNamespace, spec: QuerySpec, window: PageWindow) async throws -> DocumentPage {
        guard let find = CommandBuilder.find(namespace.collection, spec: spec, window: window) else {
            return DocumentPage(documents: [], window: window, duration: .zero)
        }
        let maxTimeMS = spec.maxTimeMS ?? CommandBuilder.defaultFindMaxTimeMS
        return try await read { connection, selection in
            try await self.readPage(find, namespace: namespace, window: window, maxTimeMS: maxTimeMS, on: connection, readPreference: selection.readPreference)
        }
    }

    func count(of namespace: CollectionNamespace, spec: QuerySpec) async throws -> Int {
        let command = CommandBuilder.count(namespace.collection, spec: spec)
        return try await read { connection, selection in
            let reply = try await connection.run(command, database: namespace.database, readPreference: selection.readPreference).checked()
            return try CommandReplies.count(reply)
        }
    }

    func explain(_ namespace: CollectionNamespace, spec: QuerySpec, verbosity: ExplainVerbosity) async throws -> BSONDocument {
        let command = CommandBuilder.explain(namespace.collection, spec: spec, verbosity: verbosity)
        let maxTimeMS = spec.maxTimeMS ?? CommandBuilder.defaultFindMaxTimeMS
        return try await read { connection, selection in
            try await connection.run(
                command,
                database: namespace.database,
                readPreference: selection.readPreference,
                timeout: connection.replyTimeout(maxTimeMS: maxTimeMS)
            ).checked()
        }
    }

    /// A pipeline that ends in `$out` or `$merge` writes, so it goes to the primary, is refused on
    /// a read-only connection, and isn't retried. A `limit` of 0 or less returns nothing.
    func aggregate(_ namespace: CollectionNamespace, pipeline: [BSONDocument], limit: Int) async throws -> [BSONDocument] {
        let command = CommandBuilder.aggregate(namespace.collection, pipeline: pipeline)
        if CommandBuilder.pipelineWrites(pipeline) {
            try refuseIfReadOnly()
            return try await write { connection, sent in
                sent.mark()
                return try await self.collect(command, namespace: namespace, limit: max(limit, 0), on: connection, readPreference: nil)
            }
        }
        guard limit > 0 else { return [] }
        return try await read { connection, selection in
            try await self.collect(command, namespace: namespace, limit: limit, on: connection, readPreference: selection.readPreference)
        }
    }

    func aggregatePage(_ namespace: CollectionNamespace, pipeline: [BSONDocument], options: AggregateOptions, window: PageWindow) async throws -> DocumentPage {
        if CommandBuilder.pipelineWrites(pipeline) {
            let clock = ContinuousClock()
            let start = clock.now
            _ = try await aggregateWrite(namespace, pipeline: pipeline, options: options)
            return DocumentPage(documents: [], window: window, duration: start.duration(to: clock.now))
        }
        guard !window.isEmpty else { return DocumentPage(documents: [], window: window, duration: .zero) }
        // One more than the page, as for a find: when the page fills, the server knows to close the cursor.
        let command = CommandBuilder.aggregate(namespace.collection, pipeline: CommandBuilder.pagedPipeline(pipeline, window: window),
                                               options: options, batchSize: window.limit + 1)
        let maxTimeMS = options.maxTimeMS ?? CommandBuilder.defaultFindMaxTimeMS
        return try await read { connection, selection in
            try await self.readPage(command, namespace: namespace, window: window, maxTimeMS: maxTimeMS, on: connection, readPreference: selection.readPreference)
        }
    }

    func aggregateCount(_ namespace: CollectionNamespace, pipeline: [BSONDocument], options: AggregateOptions) async throws -> Int {
        guard !CommandBuilder.pipelineWrites(pipeline) else { return 0 }
        let command = CommandBuilder.aggregate(namespace.collection, pipeline: CommandBuilder.countingPipeline(pipeline), options: options)
        let documents = try await read { connection, selection in
            try await self.collect(command, namespace: namespace, limit: 1, on: connection, readPreference: selection.readPreference)
        }
        return documents.first?["count"]?.exactInteger ?? 0
    }

    func explainAggregate(_ namespace: CollectionNamespace, pipeline: [BSONDocument], options: AggregateOptions, verbosity: ExplainVerbosity) async throws -> BSONDocument {
        let command = CommandBuilder.explainAggregate(namespace.collection, pipeline: pipeline, options: options, verbosity: verbosity)
        let maxTimeMS = options.maxTimeMS ?? CommandBuilder.defaultFindMaxTimeMS
        return try await read { connection, selection in
            try await connection.run(
                command,
                database: namespace.database,
                readPreference: selection.readPreference,
                timeout: connection.replyTimeout(maxTimeMS: maxTimeMS)
            ).checked()
        }
    }

    /// Runs a pipeline that writes (`$out`, `$merge`) on the primary, once: it isn't retried.
    private func aggregateWrite(_ namespace: CollectionNamespace, pipeline: [BSONDocument], options: AggregateOptions) async throws -> [BSONDocument] {
        try refuseIfReadOnly()
        let command = CommandBuilder.aggregate(namespace.collection, pipeline: pipeline, options: options)
        return try await write { connection, sent in
            sent.mark()
            return try await self.collect(command, namespace: namespace, limit: 0, on: connection, readPreference: nil)
        }
    }

    // MARK: Writing documents

    func insert(_ documents: RawDocumentBatch, into namespace: CollectionNamespace, options: WriteOptions) async throws -> WriteResult {
        try refuseIfReadOnly()
        let statements = Array(documents)
        return try await send(
            statements,
            documentSizes: statements.map(\.count),
            body: CommandBuilder.insert(namespace.collection, options: options),
            field: "documents",
            kind: .insert,
            database: namespace.database,
            options: options
        )
    }

    func update(_ statements: [UpdateStatement], in namespace: CollectionNamespace, options: WriteOptions) async throws -> WriteResult {
        try refuseIfReadOnly()
        let encoded = try statements.map(CommandBuilder.updateStatement)
        let replacementSizes = statements.map { statement -> Int in
            if case .replacement(let document) = statement.update { document.count } else { 0 }
        }
        return try await send(
            encoded,
            documentSizes: replacementSizes,
            body: CommandBuilder.update(namespace.collection, options: options),
            field: "updates",
            kind: .update,
            database: namespace.database,
            options: options
        )
    }

    func delete(_ statements: [DeleteStatement], in namespace: CollectionNamespace, options: WriteOptions) async throws -> WriteResult {
        try refuseIfReadOnly()
        let encoded = try statements.map(CommandBuilder.deleteStatement)
        return try await send(
            encoded,
            documentSizes: [],
            body: CommandBuilder.delete(namespace.collection, options: options),
            field: "deletes",
            kind: .delete,
            database: namespace.database,
            options: options
        )
    }

    /// Sends a statement command split by the server's limits, on one connection to the primary.
    private func send(
        _ statements: [EncodedDocument],
        documentSizes: [Int],
        body: BSONDocument,
        field: String,
        kind: CommandReplies.WriteKind,
        database: String,
        options: WriteOptions
    ) async throws -> WriteResult {
        guard !statements.isEmpty else { return WriteResult() }
        return try await write { connection, sent in
            let batches = try WriteBatching.plan(
                statementSizes: statements.map(\.count),
                documentSizes: documentSizes,
                fixedSize: try CommandBuilder.statementMessageFixedSize(body, field: field, database: database),
                limits: connection.limits.writeLimits
            )
            let timeout = connection.replyTimeout(maxTimeMS: options.maxTimeMS)
            return try await WriteBatching.send(batches, ordered: options.ordered) { range in
                // Only the first part can get here cancelled: `send` checks between parts.
                try Task.checkCancellation()
                sent.mark()
                do {
                    let reply = try await connection.runStatements(body, field: field, statements: statements[range], database: database, timeout: timeout)
                    return try CommandReplies.writeResult(try reply.checked(), kind: kind)
                } catch {
                    // Each part's failure reads as what it was, so a later part's isn't taken for a
                    // lost connection.
                    throw ErrorMapping.databaseError(error)
                }
            }
        }
    }

    // MARK: Writing collections, databases and indexes

    func createCollection(_ namespace: CollectionNamespace, options: BSONDocument) async throws {
        try refuseIfReadOnly()
        let command = CommandBuilder.createCollection(namespace.collection, options: options, write: WriteOptions())
        try CommandBuilder.checkEncodable(command)
        try await runWriteCommand(command, database: namespace.database)
    }

    func dropCollection(_ namespace: CollectionNamespace) async throws {
        try refuseIfReadOnly()
        do {
            try await runWriteCommand(CommandBuilder.dropCollection(namespace.collection, options: WriteOptions()), database: namespace.database)
        } catch let error as DatabaseError where error.serverCode == ErrorMapping.namespaceNotFoundCode {
            // Already gone, as servers since 7.0 say by succeeding.
        }
    }

    func renameCollection(_ namespace: CollectionNamespace, to newName: String, dropTarget: Bool) async throws {
        try refuseIfReadOnly()
        let command = CommandBuilder.renameCollection(namespace, to: newName, dropTarget: dropTarget, options: WriteOptions())
        try await runWriteCommand(command, database: "admin")
    }

    func dropDatabase(_ database: String) async throws {
        try refuseIfReadOnly()
        try await runWriteCommand(CommandBuilder.dropDatabase(options: WriteOptions()), database: database)
    }

    func createIndexes(_ indexes: [BSONDocument], on namespace: CollectionNamespace) async throws {
        try refuseIfReadOnly()
        guard !indexes.isEmpty else { return }
        let command = CommandBuilder.createIndexes(namespace.collection, indexes: indexes, options: WriteOptions())
        try CommandBuilder.checkEncodable(command)
        try await runWriteCommand(command, database: namespace.database)
    }

    func dropIndexes(_ names: [String], on namespace: CollectionNamespace) async throws {
        try refuseIfReadOnly()
        guard !names.isEmpty else { return }
        // Servers before 4.2 drop one index per command.
        if names.count > 1, server.maxWireVersion < ServerDescription.multipleIndexDropWireVersion {
            for name in names { try await dropIndexes([name], on: namespace) }
            return
        }
        do {
            try await runWriteCommand(CommandBuilder.dropIndexes(namespace.collection, names: names, options: WriteOptions()), database: namespace.database)
        } catch let error as DatabaseError where error.serverCode == ErrorMapping.indexNotFoundCode {
            // Already gone, as servers since 9.0 say by succeeding. Before 9.0 one missing name
            // fails the whole command and drops none, so the rest are dropped one at a time.
            guard names.count > 1 else { return }
            for name in names {
                do {
                    try await runWriteCommand(CommandBuilder.dropIndexes(namespace.collection, names: [name], options: WriteOptions()), database: namespace.database)
                } catch let error as DatabaseError where error.serverCode == ErrorMapping.indexNotFoundCode {
                    continue
                }
            }
        }
    }

    /// Sends one namespace command to the primary. A write-concern error means the change was
    /// made but not confirmed as asked, which is reported rather than taken for success.
    private func runWriteCommand(_ command: BSONDocument, database: String) async throws {
        try await write { connection, sent in
            sent.mark()
            let reply = try await connection.run(command, database: database).checked()
            if let concern = reply["writeConcernError"]?.documentValue {
                let refusal = ServerError(reply: concern)
                throw ServerError(
                    code: refusal.code,
                    codeName: refusal.codeName,
                    message: "The change was made, but the server couldn’t confirm it as the write concern asks: \(refusal.message)",
                    errorLabels: refusal.errorLabels
                )
            }
        }
    }

    // MARK: Anything else

    func runCommand(_ command: BSONDocument, on database: String) async throws -> BSONDocument {
        try ensureConnected()
        if profile.isReadOnly, ReadOnlyCommands.writes(command) { throw DatabaseError.readOnly }
        return try await withConnection(.command, retriesOnce: false) { connection, selection in
            try await connection.run(command, database: database, readPreference: selection.readPreference, keepsComment: true).checked()
        }
    }

    func disconnect() async {
        let isFirst = disconnected.withLock { isDisconnected in
            defer { isDisconnected = true }
            return !isDisconnected
        }
        guard isFirst else { return }
        // Connections close first, so operations still running end now; then the cursors they
        // held are killed on connections of their own, through the SSH tunnel when there is one, which
        // closes last.
        await cluster.close()
        await cursors.close(within: Self.disconnectCursorLimit)
        await tunnel?.close()
    }

    // MARK: Cursors

    /// One page: the find and any `getMore`s, on one connection. A cursor the page leaves open is
    /// killed: on the same connection when the page is full, in the background when the page
    /// fails or is cancelled part-way.
    private func readPage(
        _ find: BSONDocument,
        namespace: CollectionNamespace,
        window: PageWindow,
        maxTimeMS: Int,
        on connection: WireConnection,
        readPreference: BSONDocument?
    ) async throws -> DocumentPage {
        let clock = ContinuousClock()
        let start = clock.now
        // getMore carries no maxTimeMS, so the find's bounds the wait for each batch.
        let timeout = connection.replyTimeout(maxTimeMS: maxTimeMS)
        var open: CursorRegistry.Cursor?
        var documents: [BSONDocument] = []
        var replaced: Set<Int> = []
        var truncated: [Int: [[String]]] = [:]
        do {
            var batch = try await cursorBatch(find, database: namespace.database, on: connection, readPreference: readPreference, timeout: timeout)
            open = track(batch, namespace: namespace, server: connection.address, readPreference: readPreference, replacing: nil)
            documents = batch.documents
            replaced = batch.documentsWithReplacedText
            truncated = batch.truncatedNesting
            // A 16 MiB batch can hold fewer documents than a page.
            while !batch.isExhausted, documents.count < window.limit {
                try Task.checkCancellation()
                let remaining = window.limit - documents.count
                let getMore = CommandBuilder.getMore(cursorID: batch.cursorID, collection: namespace.collection, batchSize: remaining + 1)
                batch = try await cursorBatch(getMore, database: namespace.database, on: connection, readPreference: readPreference, timeout: timeout)
                open = track(batch, namespace: namespace, server: connection.address, readPreference: readPreference, replacing: open)
                // An immutable copy for the closures below.
                let offset = documents.count
                replaced.formUnion(batch.documentsWithReplacedText.map { $0 + offset })
                for (index, paths) in batch.truncatedNesting {
                    truncated[index + offset] = paths
                }
                documents += batch.documents
            }
        } catch {
            if let open { cursors.abandon(open) }
            throw error
        }
        if let open {
            await kill(open, on: connection)
        }
        let limit = window.limit
        return DocumentPage(
            documents: Array(documents.prefix(limit)),
            window: window,
            duration: start.duration(to: clock.now),
            documentsWithReplacedText: replaced.filter { $0 < limit },
            truncatedNesting: truncated.filter { $0.key < limit }
        )
    }

    /// Up to `limit` documents of a cursor command's results (an aggregation), then kills the
    /// cursor if it's still open.
    private func collect(
        _ command: BSONDocument,
        namespace: CollectionNamespace,
        limit: Int,
        on connection: WireConnection,
        readPreference: BSONDocument?
    ) async throws -> [BSONDocument] {
        let timeout = connection.replyTimeout(maxTimeMS: command["maxTimeMS"]?.exactInteger)
        var open: CursorRegistry.Cursor?
        var documents: [BSONDocument] = []
        do {
            var batch = try await cursorBatch(command, database: namespace.database, on: connection, readPreference: readPreference, timeout: timeout)
            open = track(batch, namespace: namespace, server: connection.address, readPreference: readPreference, replacing: nil)
            documents = batch.documents
            while !batch.isExhausted, documents.count < limit {
                try Task.checkCancellation()
                let remaining = min(limit - documents.count, Int(Int32.max))
                let getMore = CommandBuilder.getMore(cursorID: batch.cursorID, collection: namespace.collection, batchSize: remaining)
                batch = try await cursorBatch(getMore, database: namespace.database, on: connection, readPreference: readPreference, timeout: timeout)
                open = track(batch, namespace: namespace, server: connection.address, readPreference: readPreference, replacing: open)
                documents += batch.documents
            }
        } catch {
            if let open { cursors.abandon(open) }
            throw error
        }
        if let open {
            await kill(open, on: connection)
        }
        return Array(documents.prefix(limit))
    }

    /// Every document of a listing cursor (`listCollections`, `listIndexes`).
    private func drain(_ command: BSONDocument, database: String, on connection: WireConnection, readPreference: BSONDocument?) async throws -> [BSONDocument] {
        let first = try await connection.run(command, database: database, readPreference: readPreference).checked()
        var batch = try Self.mapped { () throws(InvalidReplyError) in try CommandReplies.cursorBatch(first) }
        // A listing's cursor lives in `<database>.$cmd.list…`; getMore names what follows the database.
        let collection = Self.cursorCollection(in: first, database: database) ?? "$cmd.listCollections"
        let namespace = CollectionNamespace(database: database, collection: collection)
        var open = track(batch, namespace: namespace, server: connection.address, readPreference: readPreference, replacing: nil)
        var documents = batch.documents
        do {
            while !batch.isExhausted {
                try Task.checkCancellation()
                let getMore = CommandBuilder.getMore(cursorID: batch.cursorID, collection: collection, batchSize: 1_000)
                let reply = try await connection.run(getMore, database: database, readPreference: readPreference, timeout: connection.replyTimeout(maxTimeMS: CommandBuilder.metadataMaxTimeMS)).checked()
                batch = try Self.mapped { () throws(InvalidReplyError) in try CommandReplies.cursorBatch(reply) }
                open = track(batch, namespace: namespace, server: connection.address, readPreference: readPreference, replacing: open)
                documents += batch.documents
            }
        } catch {
            if let open { cursors.abandon(open) }
            throw error
        }
        return documents
    }

    func cursorBatch(
        _ command: BSONDocument,
        database: String,
        on connection: WireConnection,
        readPreference: BSONDocument?,
        timeout: Duration?
    ) async throws -> CommandReplies.CursorBatch {
        let reply = try await connection.run(command, database: database, readPreference: readPreference, timeout: timeout)
        let document = try reply.checked()
        return try Self.mapped { () throws(InvalidReplyError) in
            try CommandReplies.cursorBatch(document, replacedPaths: reply.read.replacedPaths, truncatedPaths: reply.read.truncatedPaths)
        }
    }

    /// Keeps the registry in step with the server: the cursor is held while it's open.
    func track(
        _ batch: CommandReplies.CursorBatch,
        namespace: CollectionNamespace,
        server: ServerAddress,
        readPreference: BSONDocument?,
        replacing previous: CursorRegistry.Cursor?
    ) -> CursorRegistry.Cursor? {
        if let previous, previous.id != batch.cursorID || batch.isExhausted { cursors.release(previous) }
        guard !batch.isExhausted else { return nil }
        let cursor = CursorRegistry.Cursor(id: batch.cursorID, namespace: namespace, server: server, readPreference: readPreference)
        cursors.hold(cursor)
        return cursor
    }

    /// Kills a cursor the operation no longer needs, on its own connection; if that fails (a
    /// cancel closed the connection), in the background.
    func kill(_ cursor: CursorRegistry.Cursor, on connection: WireConnection) async {
        do {
            let command = CommandBuilder.killCursors(cursor.namespace.collection, cursorIDs: [cursor.id])
            _ = try await connection.run(command, database: cursor.namespace.database, readPreference: cursor.readPreference).checked()
            cursors.release(cursor)
        } catch {
            cursors.abandon(cursor)
        }
    }

    static func cursorCollection(in reply: BSONDocument, database: String) -> String? {
        guard let namespace = reply["cursor"]?.documentValue?["ns"]?.stringValue, namespace.hasPrefix(database + ".") else { return nil }
        return String(namespace.dropFirst(database.count + 1))
    }

    // MARK: Running operations

    /// A read on a server the read preference allows, retried once after a network or "not
    /// primary" error.
    func read<T: Sendable>(_ body: (WireConnection, Selection) async throws -> T) async throws -> T {
        try await withConnection(.read(profile.readPreference), retriesOnce: true, body)
    }

    private func withConnection<T: Sendable>(
        _ need: SelectionNeed,
        retriesOnce: Bool,
        _ body: (WireConnection, Selection) async throws -> T
    ) async throws -> T {
        try ensureConnected()
        var attempt = 0
        while true {
            attempt += 1
            var server: ServerAddress?
            do {
                let (selection, pool) = try await cluster.select(need)
                server = selection.server.address
                let connection = try await pool.checkOut()
                let result: T
                do {
                    result = try await body(connection, selection)
                } catch {
                    await pool.checkIn(connection)
                    throw error
                }
                await pool.checkIn(connection)
                // A call cancelled by the time its work returns reports the cancel, not a result.
                try Task.checkCancellation()
                try ensureConnected()
                return result
            } catch {
                if isDisconnected || Task.isCancelled || error is CancellationError { throw CancellationError() }
                let isNetwork = ErrorMapping.isNetworkFailure(error)
                let isNotPrimary = ErrorMapping.isNotPrimary(error)
                if isNetwork, let server { await cluster.noteNetworkFailure(at: server) }
                guard isNetwork || isNotPrimary else { throw ErrorMapping.databaseError(error) }
                guard retriesOnce, attempt == 1 else {
                    refreshTopologyInBackground()
                    throw ErrorMapping.databaseError(error)
                }
                do {
                    try await cluster.rediscover()
                } catch {
                    if isDisconnected || Task.isCancelled || error is CancellationError { throw CancellationError() }
                    // With one server there's nowhere else to try; with more, selection keeps
                    // looking until its timeout.
                    if await cluster.topology.kind == .single { throw ErrorMapping.databaseError(error) }
                }
            }
        }
    }

    /// Runs a write on a connection to the primary. A reply that's in is returned even if the
    /// task was cancelled meanwhile: a write's known outcome is never thrown away.
    func write<T: Sendable>(_ body: (WireConnection, SentMark) async throws -> T) async throws -> T {
        try ensureConnected()
        let sent = SentMark()
        let selection: Selection
        let pool: ConnectionPool
        let connection: WireConnection
        do {
            (selection, pool) = try await cluster.select(.write)
            connection = try await pool.checkOut()
        } catch {
            if isDisconnected || Task.isCancelled || error is CancellationError { throw CancellationError() }
            refreshTopologyInBackground()
            throw ErrorMapping.databaseError(error)
        }
        do {
            let result = try await body(connection, sent)
            await pool.checkIn(connection)
            return result
        } catch {
            await pool.checkIn(connection)
            if ErrorMapping.isNetworkFailure(error) { await cluster.noteNetworkFailure(at: selection.server.address) }
            let mapped = ErrorMapping.writeError(error, host: selection.server.address, sent: sent.isSent, disconnected: isDisconnected)
            if ErrorMapping.isNotPrimary(error) || (mapped as? DatabaseError)?.isConnectionFailure == true {
                refreshTopologyInBackground()
            }
            throw mapped
        }
    }

    private func refreshTopologyInBackground() {
        let cluster = cluster
        Task { try? await cluster.rediscover() }
    }

    func ensureConnected() throws {
        if isDisconnected { throw CancellationError() }
    }

    func refuseIfReadOnly() throws {
        try ensureConnected()
        if profile.isReadOnly { throw DatabaseError.readOnly }
    }

    /// Runs a reply reader, reporting its error as a `DatabaseError`.
    static func mapped<T>(_ body: () throws(InvalidReplyError) -> T) throws -> T {
        do {
            return try body()
        } catch {
            throw DatabaseError.invalidReply(error)
        }
    }
}
