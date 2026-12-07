import Foundation

// MARK: Result formats

/// Reads one result format's rows as canonical text (see `SnowflakeWireValues`).
protocol SnowflakeResultDecoding: Sendable {
    /// The rows that came with the reply.
    func firstRows(of data: SnowflakeQueryData, columns: [SnowflakeRowType], timeZone: TimeZone) throws -> [RelationalRow]
    /// A downloaded chunk's rows, its bytes already unzipped.
    func chunkRows(_ body: Data, columns: [SnowflakeRowType], timeZone: TimeZone) throws -> [RelationalRow]
}

/// The result formats PuggleDB reads, by the reply's `queryResultFormat`.
enum SnowflakeResultFormats {
    /// The decoder for a format; nil for one PuggleDB can't read yet.
    static func decoder(for format: String?) -> (any SnowflakeResultDecoding)? {
        switch format ?? "json" {
        case "json": SnowflakeJSONResultDecoder()
        case "arrow": SnowflakeArrowResultDecoder()
        default: nil
        }
    }

    /// Why a result in an unread format can't be shown.
    static func unreadable(_ format: String) -> SnowflakeError {
        SnowflakeError(.unsupported, message: "Snowflake sent the result in its \(format.uppercased()) format, which PuggleDB can’t read yet.")
    }
}

/// JSON results: rows of strings and nulls, inline in `rowset` and in chunks of rows separated by commas.
struct SnowflakeJSONResultDecoder: SnowflakeResultDecoding {
    func firstRows(of data: SnowflakeQueryData, columns: [SnowflakeRowType], timeZone: TimeZone) throws -> [RelationalRow] {
        (data.rowset ?? []).map { Self.canonical($0, columns: columns, timeZone: timeZone) }
    }

    func chunkRows(_ body: Data, columns: [SnowflakeRowType], timeZone: TimeZone) throws -> [RelationalRow] {
        var wrapped = Data(capacity: body.count + 2)
        wrapped.append(UInt8(ascii: "["))
        wrapped.append(body)
        wrapped.append(UInt8(ascii: "]"))
        guard let rows = try? JSONSerialization.jsonObject(with: wrapped) as? [[Any]] else {
            throw SnowflakeError(.invalidReply, message: "A part of the result Snowflake sent couldn’t be read.")
        }
        return rows.map { row in
            Self.canonical(row.map { value -> String? in
                switch value {
                case let text as String: text
                case let number as NSNumber: number.stringValue
                default: nil
                }
            }, columns: columns, timeZone: timeZone)
        }
    }

    static func canonical(_ row: [String?], columns: [SnowflakeRowType], timeZone: TimeZone) -> RelationalRow {
        row.indices.map { index in
            guard let text = row[index] else { return nil }
            return index < columns.count ? SnowflakeWireValues.canonical(text, type: columns[index], timeZone: timeZone) : text
        }
    }
}

// MARK: Reading a result

/// Reads a statement's reply as events: a result set's columns, its rows (those sent with the reply, then the chunks',
/// a few downloaded ahead, in order) and its end; a statement that changed rows as its count; DDL as Snowflake's status
/// line.
struct SnowflakeResultReader: Sendable {
    /// How many chunks are downloaded ahead of the one being read.
    static let chunksAhead = 3
    /// About how many bytes of unzipped chunks may be held at once (one chunk always may).
    static let bytesAhead = 96 << 20
    /// The most rows in one `.rows` event.
    static let batchSize = 2_000

    let http: SnowflakeHTTPClient

    /// Reports a successful reply. `message` delivers a message to the run and the connection's handler.
    func report(_ data: SnowflakeQueryData, options: RelationalExecuteOptions, timeZone: TimeZone, emit: @escaping @Sendable (RelationalEvent) -> Void,
                message: @escaping @Sendable (RelationalMessage) -> Void) async throws {
        let columns = data.rowtype ?? []
        let type = data.statementTypeID
        let decoder = SnowflakeResultFormats.decoder(for: data.queryResultFormat)
        if let type, SnowflakeStatementType.dmlRange.contains(type), let decoder,
           let row = try decoder.firstRows(of: data, columns: columns, timeZone: timeZone).first, let counted = Self.counts(columns: columns, row: row) {
            emit(.rowsAffected(counted.count, summary: counted.summary))
            return
        }
        if !SnowflakeStatementType.returnsRows(type), columns.count == 1, columns[0].name.lowercased() == "status" {
            // DDL says what it did ("Table T successfully created."); USE, ALTER SESSION and transactions only that they ran.
            if let type, SnowflakeStatementType.ddlRange.contains(type), let decoder,
               let status = try decoder.firstRows(of: data, columns: columns, timeZone: timeZone).first?.first ?? nil, !status.isEmpty {
                message(RelationalMessage(severity: .info, message: status))
            }
            return
        }
        guard !columns.isEmpty else { return }
        guard let decoder else {
            throw SnowflakeResultFormats.unreadable(data.queryResultFormat ?? "")
        }
        emit(.columns(columns.map { RelationalColumn(name: $0.name, type: SnowflakeWireValues.columnType($0)) }))
        var output = Output(options: options, categories: columns.map(SnowflakeWireValues.category), emit: emit)
        output.add(try decoder.firstRows(of: data, columns: columns, timeZone: timeZone))
        let chunks = data.chunks ?? []
        if !chunks.isEmpty, !output.isFull {
            let headers = Self.chunkHeaders(data)
            try await readChunks(chunks, headers: headers) { chunk, number, body in
                let rows = try decoder.chunkRows(body, columns: columns, timeZone: timeZone)
                // A part cut short at a row's end would otherwise lose rows without a word.
                guard rows.count == chunk.rowCount else {
                    throw SnowflakeError(.invalidReply, message: "Part \(number) of the result had \(rows.count) rows where Snowflake said \(chunk.rowCount). Run the statement again.")
                }
                output.add(rows)
                return !output.isFull
            }
        }
        output.flush()
        let count = max(data.total ?? 0, output.received)
        emit(.resultEnded(rowCount: count, summary: count == 1 ? "1 row" : "\(count) rows"))
    }

    /// A DML statement's count: the sum of its "number of rows …" columns (rows of other tables an UPDATE or DELETE joined
    /// aren't counted), and the counts in words, "2 rows inserted, 1 row updated". Nil when the reply isn't counts.
    static func counts(columns: [SnowflakeRowType], row: RelationalRow) -> (count: Int, summary: String)? {
        guard !columns.isEmpty, columns.allSatisfy({ $0.name.lowercased().hasPrefix("number of ") }), row.count == columns.count else { return nil }
        var total = 0
        var parts: [String] = []
        for (column, value) in zip(columns, row) {
            let name = column.name.lowercased()
            guard !name.contains("multi-joined") else { continue }
            let count = Int(value ?? "") ?? 0
            total += count
            // "number of rows inserted" → "3 rows inserted"; "number of rows inserted into T1" keeps the table.
            var words = String(column.name.dropFirst("number of ".count))
            if count == 1, words.lowercased().hasPrefix("rows") { words = "row" + words.dropFirst(4) }
            parts.append("\(count) " + words)
        }
        return (total, parts.joined(separator: ", "))
    }

    /// The headers a chunk's download takes: those Snowflake gave, else the result's key for the storage's encryption.
    static func chunkHeaders(_ data: SnowflakeQueryData) -> [(String, String)] {
        if let headers = data.chunkHeaders, !headers.isEmpty { return headers.sorted { $0.key < $1.key }.map { ($0.key, $0.value) } }
        guard let key = data.qrmk, !key.isEmpty else { return [] }
        return [("x-amz-server-side-encryption-customer-algorithm", "AES256"), ("x-amz-server-side-encryption-customer-key", key)]
    }

    // MARK: Chunks

    /// Downloads the chunks in order, a few ahead within `bytesAhead`, and hands each one, its number (from 1) and its
    /// bytes to `body`, which says whether to go on. Downloads still running when it stops are cancelled.
    func readChunks(_ chunks: [SnowflakeChunkInfo], headers: [(String, String)], _ body: (SnowflakeChunkInfo, Int, Data) throws -> Bool) async throws {
        var next = 0
        var running: [(chunk: SnowflakeChunkInfo, number: Int, task: Task<Data, any Error>)] = []
        defer { running.forEach { $0.task.cancel() } }
        while true {
            while next < chunks.count, running.count < Self.chunksAhead,
                  running.isEmpty || running.reduce(chunks[next].uncompressedSize, { $0 + $1.chunk.uncompressedSize }) <= Self.bytesAhead {
                let chunk = chunks[next]
                let number = next + 1
                let headers = headers
                running.append((chunk, number, Task { [http] in try await Self.download(chunk, number: number, headers: headers, http: http) }))
                next += 1
            }
            guard !running.isEmpty else { return }
            let first = running.removeFirst()
            let bytes = try await withTaskCancellationHandler { try await first.task.value } onCancel: { first.task.cancel() }
            guard try body(first.chunk, first.number, bytes) else { return }
        }
    }

    /// One chunk's bytes, unzipped. Chunks live in cloud storage, so they're asked for without the session's token.
    static func download(_ chunk: SnowflakeChunkInfo, number: Int, headers: [(String, String)], http: SnowflakeHTTPClient) async throws -> Data {
        var tries = 0
        while true {
            try Task.checkCancellation()
            let reply: SnowflakeHTTPReply
            do {
                reply = try await http.send(SnowflakeHTTPRequest(method: "GET", path: chunk.url, headers: headers, timeout: 300))
            } catch let error as SnowflakeError where error.reason == .unreachable && tries < 2 {
                tries += 1
                try await Task.sleep(for: .milliseconds(500 * tries))
                continue
            }
            if reply.status >= 500 || reply.status == 429, tries < 2 {
                tries += 1
                try await Task.sleep(for: .milliseconds(500 * tries))
                continue
            }
            guard (200..<300).contains(reply.status) else {
                throw SnowflakeError(.unreachable, message: "Part \(number) of the result couldn’t be downloaded (HTTP \(reply.status)). Run the statement again.")
            }
            return try unzipped(reply.body, expected: chunk.uncompressedSize, number: number)
        }
    }

    /// A chunk's bytes, gunzipped when they're gzip (a download may already be unzipped on the way).
    static func unzipped(_ body: Data, expected: Int, number: Int) throws -> Data {
        guard body.count >= 2, body[body.startIndex] == 0x1F, body[body.startIndex + 1] == 0x8B else { return body }
        do {
            return try RedisDecompressDeflate.gunzip(Array(body), limit: max(expected * 2, 64 << 20))
        } catch {
            throw SnowflakeError(.invalidReply, message: "Part \(number) of the result couldn’t be unzipped: \(error.reason).")
        }
    }

    // MARK: Rows out

    /// Rows on their way out: kept up to `maxRows`, values cut at `maxValueLength`, sent a batch at a time.
    private struct Output {
        let options: RelationalExecuteOptions
        let categories: [RelationalValueCategory]
        let emit: @Sendable (RelationalEvent) -> Void
        /// Rows read, those not kept included.
        private(set) var received = 0
        private var kept = 0
        private var pending: [RelationalRow] = []
        private var truncated: Set<RelationalCellIndex> = []

        init(options: RelationalExecuteOptions, categories: [RelationalValueCategory], emit: @escaping @Sendable (RelationalEvent) -> Void) {
            self.options = options
            self.categories = categories
            self.emit = emit
        }

        /// Whether `maxRows` rows were kept, so no more are needed.
        var isFull: Bool { options.maxRows.map { kept >= $0 } ?? false }

        mutating func add(_ rows: [RelationalRow]) {
            received += rows.count
            for var row in rows {
                if isFull { return }
                if let limit = options.maxValueLength {
                    for column in row.indices {
                        guard let value = row[column] else { continue }
                        let (text, cut) = SnowflakeResultReader.cut(value, category: column < categories.count ? categories[column] : .other, limit: limit)
                        if cut {
                            row[column] = text
                            truncated.insert(RelationalCellIndex(row: pending.count, column: column))
                        }
                    }
                }
                pending.append(row)
                kept += 1
                if pending.count >= SnowflakeResultReader.batchSize { flush() }
            }
        }

        mutating func flush() {
            guard !pending.isEmpty else { return }
            emit(.rows(RelationalRowBatch(rows: pending, truncatedCells: truncated)))
            pending = []
            truncated = []
        }
    }

    /// A value cut at `limit` characters, or bytes for BINARY (two hex digits each). Numbers, dates and times are never
    /// cut.
    static func cut(_ value: String, category: RelationalValueCategory, limit: Int) -> (String, Bool) {
        switch category {
        case .integer, .decimal, .floatingPoint, .boolean, .date, .time, .timestamp, .timestampWithTimeZone:
            return (value, false)
        case .binary:
            let digits = max(limit, 0) * 2
            return value.utf8.count > digits ? (String(value.prefix(digits)), true) : (value, false)
        default:
            guard value.utf8.count > limit, value.count > limit else { return (value, false) }
            return (String(value.prefix(max(limit, 0))), true)
        }
    }
}
