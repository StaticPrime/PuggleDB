import Foundation

/// Cursors that stay open between calls (`MongoSession.openCursor(_:on:)`), for the shell. Each batch after the first
/// is a `getMore` on the server that opened the cursor, carrying the read preference it was opened with. Behind a load
/// balancer the cursor keeps the connection it was opened on, since another connection may reach another router; on any
/// other deployment each batch borrows a connection to that server from its pool.
///
/// While a cursor is open the registry holds it, so a disconnect kills it. A batch that fails part-way leaves the
/// cursor to be killed in the background, as a cancelled page does.
extension MongoClientSession {
    func openCursor(_ command: BSONDocument, on database: String) async throws -> MongoCursor {
        let writes = ReadOnlyCommands.writes(command)
        if writes { try refuseIfReadOnly() } else { try ensureConnected() }
        if await cluster.topology.kind == .loadBalanced {
            return try await openPinnedCursor(command, on: database, writes: writes)
        }
        let opened: OpenedCursor
        if writes {
            opened = try await write { connection, sent in
                sent.mark()
                return try await self.firstBatch(command, database: database, on: connection, readPreference: nil)
            }
        } else {
            opened = try await read { connection, selection in
                try await self.firstBatch(command, database: database, on: connection, readPreference: selection.readPreference)
            }
        }
        return makeCursor(opened, route: .server(opened.server))
    }

    /// What the first batch said, and how to reach the cursor again.
    struct OpenedCursor: Sendable {
        var batch: CommandReplies.CursorBatch
        var namespace: CollectionNamespace
        var server: ServerAddress
        var readPreference: BSONDocument?
        /// Bounds each batch's wait, since a `getMore` can't carry the command's `maxTimeMS`.
        var maxTimeMS: Int?
        /// The command's own comment, which each `getMore` repeats.
        var comment: BSONValue?
        var held: CursorRegistry.Cursor?
    }

    /// Where a cursor's later batches go.
    enum CursorRoute: Sendable {
        /// Any connection to this server.
        case server(ServerAddress)
        /// This connection, lent from `pool` until the cursor is exhausted or closed.
        case pinned(WireConnection, ConnectionPool)
    }

    private func firstBatch(
        _ command: BSONDocument,
        database: String,
        on connection: WireConnection,
        readPreference: BSONDocument?
    ) async throws -> OpenedCursor {
        let maxTimeMS = command["maxTimeMS"]?.exactInteger
        let reply = try await connection.run(
            command, database: database, readPreference: readPreference, keepsComment: true, timeout: connection.replyTimeout(maxTimeMS: maxTimeMS)
        )
        let document = try reply.checked()
        let batch = try Self.mapped { () throws(InvalidReplyError) in
            try CommandReplies.cursorBatch(document, replacedPaths: reply.read.replacedPaths, truncatedPaths: reply.read.truncatedPaths)
        }
        let collection = Self.cursorCollection(in: document, database: database) ?? command.first?.value.stringValue ?? "$cmd.aggregate"
        let namespace = CollectionNamespace(database: database, collection: collection)
        let held = track(batch, namespace: namespace, server: connection.address, readPreference: readPreference, replacing: nil)
        return OpenedCursor(
            batch: batch, namespace: namespace, server: connection.address, readPreference: readPreference, maxTimeMS: maxTimeMS,
            comment: command["comment"], held: held
        )
    }

    /// Opens a cursor on a connection it keeps, for a load-balanced deployment.
    private func openPinnedCursor(_ command: BSONDocument, on database: String, writes: Bool) async throws -> MongoCursor {
        let (selection, pool) = try await select(writes ? .write : .read(profile.readPreference))
        let connection: WireConnection
        do {
            connection = try await pool.checkOut()
        } catch {
            if isDisconnected || Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw ErrorMapping.databaseError(error)
        }
        let opened: OpenedCursor
        do {
            opened = try await firstBatch(command, database: database, on: connection, readPreference: selection.readPreference)
        } catch {
            await pool.checkIn(connection)
            if isDisconnected || Task.isCancelled || error is CancellationError {
                throw writes ? ErrorMapping.writeError(error, host: connection.address, sent: true, disconnected: isDisconnected) : CancellationError()
            }
            throw writes ? ErrorMapping.writeError(error, host: connection.address, sent: true, disconnected: false) : ErrorMapping.databaseError(error)
        }
        if opened.batch.isExhausted { await pool.checkIn(connection) }
        return makeCursor(opened, route: .pinned(connection, pool))
    }

    private func select(_ need: SelectionNeed) async throws -> (Selection, ConnectionPool) {
        do {
            return try await cluster.select(need)
        } catch {
            if isDisconnected || Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw ErrorMapping.databaseError(error)
        }
    }

    private func makeCursor(_ opened: OpenedCursor, route: CursorRoute) -> MongoCursor {
        let held = LockedValue(opened.held)
        return MongoCursor(
            namespace: opened.namespace,
            id: opened.batch.cursorID,
            firstBatch: opened.batch.documents,
            fetch: { [weak self] id, size in
                guard let self else { throw CancellationError() }
                return try await self.nextBatch(of: id, opened: opened, route: route, size: size, held: held)
            },
            kill: { [weak self] id in
                await self?.killCursor(opened: opened, route: route, held: held)
            }
        )
    }

    /// One `getMore`. The registry follows the cursor: released when the server exhausts it or refuses the batch (it
    /// closes a cursor whose batch failed), handed over to be killed in the background when the connection fails or
    /// the call is cancelled, since the server may still hold it then.
    private func nextBatch(
        of id: Int64,
        opened: OpenedCursor,
        route: CursorRoute,
        size: Int?,
        held: LockedValue<CursorRegistry.Cursor?>
    ) async throws -> (documents: [BSONDocument], id: Int64) {
        try ensureConnected()
        var getMore = CommandBuilder.getMore(cursorID: id, collection: opened.namespace.collection, batchSize: size ?? 0)
        if size == nil { getMore["batchSize"] = nil }
        if let comment = opened.comment { getMore["comment"] = comment }
        do {
            let batch: CommandReplies.CursorBatch
            switch route {
            case .server(let address):
                let pool = await cluster.pool(for: address)
                let connection = try await pool.checkOut()
                do {
                    batch = try await cursorBatch(
                        getMore, database: opened.namespace.database, on: connection, readPreference: opened.readPreference,
                        timeout: connection.replyTimeout(maxTimeMS: opened.maxTimeMS)
                    )
                } catch {
                    await pool.checkIn(connection)
                    throw error
                }
                await pool.checkIn(connection)
            case .pinned(let connection, let pool):
                do {
                    batch = try await cursorBatch(
                        getMore, database: opened.namespace.database, on: connection, readPreference: opened.readPreference,
                        timeout: connection.replyTimeout(maxTimeMS: opened.maxTimeMS)
                    )
                } catch {
                    await pool.checkIn(connection)
                    throw error
                }
                if batch.isExhausted { await pool.checkIn(connection) }
            }
            let previous = held.value
            held.set(track(batch, namespace: opened.namespace, server: opened.server, readPreference: opened.readPreference, replacing: previous))
            try Task.checkCancellation()
            return (batch.documents, batch.cursorID)
        } catch {
            let cursor = held.value
            held.set(nil)
            if let cursor {
                if ErrorMapping.serverRefusal(error) != nil { cursors.release(cursor) } else { cursors.abandon(cursor) }
            }
            if isDisconnected || Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw ErrorMapping.databaseError(error)
        }
    }

    /// `killCursors` on the cursor's own connection or server; in the background if that fails.
    private func killCursor(opened: OpenedCursor, route: CursorRoute, held: LockedValue<CursorRegistry.Cursor?>) async {
        guard let cursor = held.value else { return }
        held.set(nil)
        switch route {
        case .server(let address):
            guard !isDisconnected else { return }
            let pool = await cluster.pool(for: address)
            guard let connection = try? await pool.checkOut() else {
                cursors.abandon(cursor)
                return
            }
            await kill(cursor, on: connection)
            await pool.checkIn(connection)
        case .pinned(let connection, let pool):
            await kill(cursor, on: connection)
            await pool.checkIn(connection)
        }
    }
}
