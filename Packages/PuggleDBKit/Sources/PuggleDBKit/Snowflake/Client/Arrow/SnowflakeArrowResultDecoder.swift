import Foundation

/// Arrow results: the reply's first rows as an Arrow IPC stream in `rowsetBase64` (base64), and each chunk's bytes as
/// another stream, each with its own schema and record batches. They read as the same canonical text JSON results do
/// (see `SnowflakeWireValues`), so neither the app nor the value semantics can tell the formats apart.
struct SnowflakeArrowResultDecoder: SnowflakeResultDecoding {
    func firstRows(of data: SnowflakeQueryData, columns: [SnowflakeRowType], timeZone: TimeZone) throws -> [RelationalRow] {
        guard let encoded = data.rowsetBase64, !encoded.isEmpty else {
            // No Arrow data (an empty result): any rows came as JSON.
            return try SnowflakeJSONResultDecoder().firstRows(of: data, columns: columns, timeZone: timeZone)
        }
        guard let bytes = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters) else {
            throw Self.unreadable(SnowflakeArrowError("its Arrow data isn’t base64"))
        }
        return try Self.rows(bytes, columns: columns, timeZone: timeZone)
    }

    func chunkRows(_ body: Data, columns: [SnowflakeRowType], timeZone: TimeZone) throws -> [RelationalRow] {
        try Self.rows(body, columns: columns, timeZone: timeZone)
    }

    /// A stream's rows, in canonical text.
    static func rows(_ data: Data, columns: [SnowflakeRowType], timeZone: TimeZone) throws -> [RelationalRow] {
        do {
            return try data.withUnsafeBytes { raw in
                try read(SnowflakeArrowBytes(raw: raw), columns: columns, timeZone: timeZone)
            }
        } catch let error as SnowflakeArrowError {
            throw unreadable(error)
        }
    }

    private static func unreadable(_ error: SnowflakeArrowError) -> SnowflakeError {
        SnowflakeError(.invalidReply, message: "The result Snowflake sent couldn’t be read: \(error.reason).")
    }

    private static func read(_ bytes: SnowflakeArrowBytes, columns: [SnowflakeRowType], timeZone: TimeZone) throws -> [RelationalRow] {
        var stream = SnowflakeArrowStream(bytes: bytes)
        var rows: [RelationalRow] = []
        var text = SnowflakeArrowText(capacity: 128)
        while let batch = try stream.nextBatch() {
            guard columns.isEmpty || batch.columns.count == columns.count else {
                throw SnowflakeArrowError("it has \(batch.columns.count) columns where Snowflake described \(columns.count)")
            }
            guard batch.rows > 0 else { continue }
            var readers: [SnowflakeArrowColumn] = []
            readers.reserveCapacity(batch.columns.count)
            for (index, array) in batch.columns.enumerated() {
                readers.append(try SnowflakeArrowColumn(array, rowType: index < columns.count ? columns[index] : nil))
            }
            // Rows start as nulls sharing one array; each row gets its own when its first value is written. Columns are
            // read one at a time, each value at its row's place.
            let first = rows.count
            rows.append(contentsOf: repeatElement(RelationalRow(repeating: nil, count: readers.count), count: batch.rows))
            for (column, reader) in readers.enumerated() {
                for row in 0..<batch.rows {
                    if let value = try reader.value(row, in: bytes, text: &text, timeZone: timeZone) {
                        rows[first + row][column] = value
                    }
                }
            }
        }
        // Even a result without rows starts with its schema.
        guard stream.columns != nil else { throw SnowflakeArrowError("its Arrow data is empty") }
        return rows
    }
}
