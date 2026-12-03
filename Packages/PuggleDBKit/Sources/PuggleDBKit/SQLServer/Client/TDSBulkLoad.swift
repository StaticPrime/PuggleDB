import Foundation

// SQL Server's bulk load: an INSERT BULK statement names the columns and the load's options, then a BULKLOAD message
// carries the rows as column metadata, ROW tokens and a DONE. Each pair is one statement, committed by itself outside
// a transaction; `batchSize` rows go in each.

extension TDSClientConnection {
    func bulkLoad(into table: RelationalObjectRef, columns: [SQLServerBulkColumn], rows: AsyncThrowingStream<[RelationalRow], any Error>,
                  options: SQLServerBulkLoadOptions) async throws -> Int {
        if readOnlyRefusal != nil { throw DatabaseError.readOnly }
        guard !columns.isEmpty else { throw DatabaseError.invalidWrite(message: "Choose at least one column to load.") }
        let target = Self.bulkTarget(table)
        let names = columns.map { Self.quote($0.name) }.joined(separator: ", ")
        // The columns' exact types, collations included, from the table itself.
        let described = try await describe("SELECT TOP (0) \(names) FROM \(target)")
        guard described.count == columns.count else {
            throw DatabaseError.invalidWrite(message: "\(table.displayName) didn’t describe the \(columns.count) columns to load.")
        }
        // A listed identity column keeps the values the rows hold; without keepIdentity it's left out, so the server
        // numbers the rows itself.
        let loaded = described.indices.filter { options.keepIdentity || !described[$0].flags.contains(.identity) }
        guard !loaded.isEmpty else {
            throw DatabaseError.invalidWrite(message: "Every column to load is an identity column. Keep identity values to load them.")
        }
        // Character types without a collation of their own take the database's; each value goes as the values layer
        // sends it to a bulk load (xml as nvarchar(max), text as varchar(max)…).
        let types = loaded.map { index -> TDSTypeInfo in
            var type = described[index].type
            if type.type.hasCollation, type.collation == nil || type.collation?.isRaw == true { type.collation = collation }
            return type
        }
        let sent = types.map { $0.sendable(for: .bulkLoad) }
        let declarations = zip(loaded, sent).map { index, type in
            "\(Self.quote(columns[index].name)) \(type.sqlTypeName)" + (columns[index].collation.map { " COLLATE \($0)" } ?? "")
        }
        var hints: [String] = []
        if options.tableLock { hints.append("TABLOCK") }
        if options.checkConstraints { hints.append("CHECK_CONSTRAINTS") }
        if options.fireTriggers { hints.append("FIRE_TRIGGERS") }
        if options.keepNulls { hints.append("KEEP_NULLS") }
        let statement = "INSERT BULK \(target) (\(declarations.joined(separator: ", ")))" + (hints.isEmpty ? "" : " WITH (\(hints.joined(separator: ", ")))")
        let collation = collation
        let metadata = TDSRequests.bulkMetadata(zip(loaded, sent).map {
            (name: columns[$0].name, type: $1, typeInfo: [UInt8]($1.typeInfoBytes(defaultCollation: collation)), isNullable: columns[$0].isNullable)
        }, table: table.displayName)

        try await turns.acquire()
        let number: Int
        do {
            number = try beginOperation()
        } catch {
            turns.release()
            throw error
        }
        var loader = BulkBatch(connection: self, operation: number, statement: statement, metadata: metadata)
        var total = 0
        var rowNumber = 0
        do {
            for try await chunk in rows {
                for row in chunk {
                    rowNumber += 1
                    if Task.isCancelled || isStopping(number) { throw CancellationError() }
                    var writer = TDSWriter(capacity: 64)
                    writer.uint8(0xD1)
                    for (position, index) in loaded.enumerated() {
                        let text = index < row.count ? row[index] : nil
                        do {
                            writer.raw(Self.bulkValue(try SQLServerValueCodec.encode(text, as: types[position], for: .bulkLoad), sentAs: sent[position]))
                        } catch let error as SQLServerValueError {
                            throw DatabaseError.invalidWrite(message: "Row \(rowNumber), column \(columns[index].name): \(error.message)")
                        }
                    }
                    try await loader.add(writer.bytes)
                    if let size = options.batchSize, size > 0, loader.rows >= size {
                        total += try await loader.commit()
                    }
                }
            }
            // Rows read in a cancelled task end without an error, perhaps before the last of them.
            try Task.checkCancellation()
            total += try await loader.commit()
        } catch {
            await loader.abort()
            let outcome = endOperation(number)
            turns.release()
            if let attention = outcome.attention, !(error is DatabaseError) { throw attention.error }
            throw error
        }
        endOperation(number)
        turns.release()
        return total
    }

    /// The table as INSERT BULK names it: `[database].[schema].[name]`, leaving out empty parts.
    static func bulkTarget(_ table: RelationalObjectRef) -> String {
        [table.database, table.schema, table.name].filter { !$0.isEmpty }.map(quote).joined(separator: ".")
    }

    static func quote(_ name: String) -> String {
        "[" + ScalarText.doubling("]", in: name) + "]"
    }

    /// A value as a bulk load’s row carries it: what `SQLServerValueCodec.encode` writes, except that a PLP value (a
    /// `(max)` type’s) says its length is unknown, the only form bulk loads take.
    static func bulkValue(_ encoded: Data, sentAs type: TDSTypeInfo) -> [UInt8] {
        var bytes = [UInt8](encoded)
        guard type.valueClass == .plp, bytes.count >= 8, !bytes[0..<8].allSatisfy({ $0 == 0xFF }) else { return bytes }
        bytes.replaceSubrange(0..<8, with: [0xFE, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
        return bytes
    }

    /// Reads one whole response of operation `number` (and an attention’s acknowledgement after it): its rows count and
    /// errors. Messages go to the handler.
    func readResponse(_ number: Int) async throws -> (rows: Int, errors: [TDSServerMessage]) {
        var errors: [TDSServerMessage] = []
        var count = 0
        while true {
            if reader.isMessageComplete {
                guard awaitsAcknowledgement(number) else { break }
                reader.beginMessage()
                continue
            }
            guard let token = try await reader.nextToken(rows: .skip) else { continue }
            switch token {
            case .message(let message):
                deliver(message.relationalMessage)
                if message.isError, message.level > 10 { errors.append(message) }
            case .environment(let change):
                _ = apply(change)
            case .done(let done):
                if done.status.contains(.attention) { acknowledgeAttention(number) }
                if done.hasCount { count += Int(clamping: done.rowCount) }
            default:
                break
            }
        }
        return (count, errors)
    }

    /// Marks operation `number`’s request as going out, for a request sent packet by packet.
    func markSending(_ number: Int) {
        requestSent(operation: number, phase: .sending)
    }
}

/// The batch of a bulk load being sent: its INSERT BULK has been answered, and its rows go out a packet at a time.
private struct BulkBatch {
    let connection: TDSClientConnection
    let operation: Int
    let statement: String
    let metadata: [UInt8]
    private var packetizer: TDSPacketizer?
    private(set) var rows = 0

    init(connection: TDSClientConnection, operation: Int, statement: String, metadata: [UInt8]) {
        self.connection = connection
        self.operation = operation
        self.statement = statement
        self.metadata = metadata
    }

    /// Adds a row’s bytes, starting the batch (its INSERT BULK) first when none is open.
    mutating func add(_ row: [UInt8]) async throws {
        if packetizer == nil { try await open() }
        packetizer?.append(row)
        rows += 1
        for packet in packetizer?.takeFull() ?? [] {
            try await connection.sendPacket(packet, isLast: false)
        }
    }

    private mutating func open() async throws {
        connection.reader.beginMessage()
        try await connection.sendRequest(.sqlBatch, payload: TDSRequests.sqlBatch(statement, transaction: connection.transactionDescriptor), operation: operation)
        let response = try await connection.readResponse(operation)
        if let error = response.errors.first { throw SQLServerError(error) }
        var packetizer = TDSPacketizer(type: .bulkLoad, size: connection.packetSize)
        packetizer.append(metadata)
        self.packetizer = packetizer
        connection.markSending(operation)
    }

    /// Ends the batch’s rows and returns how many the server took; nothing when no batch is open.
    mutating func commit() async throws -> Int {
        guard var current = packetizer else { return 0 }
        packetizer = nil
        rows = 0
        current.append(TDSRequests.bulkDone)
        connection.reader.beginMessage()
        let packets = current.finish()
        for (index, packet) in packets.enumerated() {
            try await connection.sendPacket(packet, isLast: index == packets.count - 1)
        }
        connection.requestSent(operation: operation)
        let response = try await connection.readResponse(operation)
        if let error = response.errors.first { throw SQLServerError(error) }
        return response.rows
    }

    /// Drops the open batch: its last packet goes out marked IGNORE, so the server keeps none of its rows.
    mutating func abort() async {
        guard var current = packetizer, connection.isUsable else { return }
        packetizer = nil
        rows = 0
        connection.reader.beginMessage()
        let packets = current.finish(extra: .ignore)
        do {
            for (index, packet) in packets.enumerated() {
                try await connection.sendPacket(packet, isLast: index == packets.count - 1)
            }
            connection.requestSent(operation: operation, phase: .aborted)
            _ = try await connection.readResponse(operation)
        } catch {
            connection.fail(TDSClientConnection.readFailure(error, place: connection.place))
        }
    }
}
