import Foundation

/// One parameter of a procedure call, ready for the wire: its name, type, value bytes and direction.
struct TDSRPCParameter: Sendable {
    /// "@id", or empty for a positional one.
    var name: String
    var type: TDSTypeInfo
    /// The bare value bytes (`TDSValues.encode`), or nil for NULL.
    var value: [UInt8]?
    /// An OUTPUT parameter, whose value comes back in a RETURNVALUE.
    var isOutput: Bool = false
}

/// The requests PuggleDB sends: SQL batches and procedure calls, each starting with ALL_HEADERS.
enum TDSRequests {
    /// sp_executesql’s procedure ID.
    static let executeSQLProcedureID: UInt16 = 10

    /// ALL_HEADERS with the transaction descriptor (0 outside a transaction) and one outstanding request.
    static func allHeaders(transaction descriptor: UInt64) -> [UInt8] {
        var writer = TDSWriter(capacity: 22)
        writer.uint32(22)
        writer.uint32(18)
        writer.uint16(0x0002)
        writer.uint64(descriptor)
        writer.uint32(1)
        return writer.bytes
    }

    /// A SQL batch’s payload: ALL_HEADERS, then the text in UTF-16LE.
    static func sqlBatch(_ sql: String, transaction descriptor: UInt64) -> [UInt8] {
        var writer = TDSWriter(capacity: 22 + sql.utf16.count * 2)
        writer.raw(allHeaders(transaction: descriptor))
        writer.utf16(sql)
        return writer.bytes
    }

    /// A procedure call’s payload: by name (`dbo.usp_orders`) or by ID (sp_executesql), with its parameters.
    static func rpc(procedure: Procedure, parameters: [TDSRPCParameter], transaction descriptor: UInt64) -> [UInt8] {
        var writer = TDSWriter(capacity: 256)
        writer.raw(allHeaders(transaction: descriptor))
        switch procedure {
        case .name(let name):
            writer.usVarchar(name)
        case .id(let id):
            writer.uint16(0xFFFF)
            writer.uint16(id)
        }
        writer.uint16(0)
        for parameter in parameters {
            writer.bVarchar(parameter.name)
            writer.uint8(parameter.isOutput ? 0x01 : 0x00)
            writer.typeInfo(parameter.type, form: .parameter)
            writer.value(parameter.value, as: parameter.type)
        }
        return writer.bytes
    }

    /// Which procedure a call runs.
    enum Procedure: Sendable {
        case name(String)
        case id(UInt16)
    }

    /// sp_executesql running `sql` with `parameters`, declared in `@params` as their types.
    static func executeSQL(_ sql: String, parameters: [TDSRPCParameter], collation: SQLServerCollation?, transaction descriptor: UInt64) -> [UInt8] {
        let text = textParameter(sql, collation: collation)
        let declarations = parameters.map { "\($0.name) \(TDSTypeNames.declaration(for: $0.type))\($0.isOutput ? " OUTPUT" : "")" }
        let params = textParameter(declarations.joined(separator: ", "), collation: collation)
        return rpc(procedure: .id(executeSQLProcedureID), parameters: [text, params] + parameters, transaction: descriptor)
    }

    /// An nvarchar parameter holding `text`: nvarchar(4000) when it fits, nvarchar(max) otherwise.
    static func textParameter(_ text: String, name: String = "", collation: SQLServerCollation?) -> TDSRPCParameter {
        let bytes = TDSText.utf16Bytes(text)
        let type = bytes.count <= 8_000
            ? TDSTypeInfo(type: .nVarChar, length: 8_000, collation: collation)
            : TDSTypeInfo(type: .nVarChar, length: TDSTypeInfo.maxLength, collation: collation, isPLP: true)
        return TDSRPCParameter(name: name, type: type, value: bytes)
    }

    // MARK: Bulk load

    /// A bulk load’s COLMETADATA token for `columns` (their names and the types the rows are sent as) of `table`.
    static func bulkMetadata(_ columns: [(name: String, type: TDSTypeInfo, isNullable: Bool)], table: String) -> [UInt8] {
        var writer = TDSWriter(capacity: 64 * columns.count)
        writer.uint8(0x81)
        writer.uint16(UInt16(columns.count))
        for column in columns {
            writer.uint32(0)
            // Updatable (read/write), and nullable as the column is.
            writer.uint16((column.isNullable ? 0x0001 : 0) | 0x0008)
            writer.typeInfo(column.type, form: .metadata)
            if [.text, .nText, .image].contains(column.type.type) {
                // A bulk load names text, ntext and image columns' table in one piece, not in parts as results do.
                writer.usVarchar(table)
            }
            writer.bVarchar(column.name)
        }
        return writer.bytes
    }

    /// One bulk load ROW token: each value (bare bytes or nil for NULL) as its column’s type writes it.
    static func bulkRow(_ values: [[UInt8]?], types: [TDSTypeInfo], into writer: inout TDSWriter) {
        writer.uint8(0xD1)
        for (value, type) in zip(values, types) {
            writer.value(value, as: type, inBulkLoad: true)
        }
    }

    /// The DONE that ends a bulk load’s rows.
    static let bulkDone: [UInt8] = [0xFD, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
}
