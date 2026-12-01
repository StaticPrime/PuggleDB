import Foundation

/// One parameter of a procedure call, ready for the wire: its name, its TYPE_INFO and value as the values layer writes
/// them, the type as `@params` declares it, and its direction.
struct TDSRPCParameter: Sendable {
    /// "@id", or empty for a positional one.
    var name: String
    /// TYPE_INFO, as `TDSTypeInfo.typeInfoBytes(defaultCollation:)` writes it for the type the value is sent as.
    var typeInfo: [UInt8]
    /// The whole TYPE_VARBYTE (length, PLP chunks or NULL marker, then the data), as `SQLServerValueCodec.encode`
    /// writes it.
    var value: [UInt8]
    /// The type as T-SQL declares it: "nvarchar(4000)", "decimal(38,2)".
    var declaration: String
    /// An OUTPUT parameter, whose value comes back in a RETURNVALUE.
    var isOutput: Bool = false

    /// A parameter of `type` (the type the value is sent as) holding `text`, in `collation` when the type has none.
    /// Throws `SQLServerValueError` for text that isn’t a value of the type.
    init(name: String, text: String?, type: TDSTypeInfo, collation: SQLServerCollation?, isOutput: Bool = false) throws {
        var type = type
        if type.type.hasCollation, type.collation == nil || type.collation?.isRaw == true { type.collation = collation }
        if [.bigChar, .bigVarChar, .char, .varChar, .text].contains(type.type), let own = type.collation?.codePage, let database = collation?.codePage,
           own != database {
            // `@params` can't give a variable a collation, so it takes the database's: text in another code page would
            // turn to “?” on its way in. It goes as Unicode instead, which the server converts to the column’s code page.
            let length = type.type == .text || type.isMax ? nil : type.length.map { $0 <= 4_000 ? max($0, 1) : nil } ?? 4_000
            type = .nvarchar(length, collation: collation)
        }
        let wire = type.sendable(for: .parameter)
        self.name = name
        typeInfo = [UInt8](wire.typeInfoBytes(defaultCollation: collation))
        value = [UInt8](try SQLServerValueCodec.encode(text, as: type, for: .parameter))
        declaration = wire.sqlTypeName
        self.isOutput = isOutput
    }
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
            writer.raw(parameter.typeInfo)
            writer.raw(parameter.value)
        }
        return writer.bytes
    }

    /// Which procedure a call runs.
    enum Procedure: Sendable {
        case name(String)
        case id(UInt16)
    }

    /// sp_executesql running `sql` with `parameters`, declared in `@params` as their types.
    static func executeSQL(_ sql: String, parameters: [TDSRPCParameter], collation: SQLServerCollation?, transaction descriptor: UInt64) throws -> [UInt8] {
        let declarations = parameters.map { "\($0.name) \($0.declaration)\($0.isOutput ? " OUTPUT" : "")" }
        let text = try textParameter(sql, collation: collation)
        let params = try textParameter(declarations.joined(separator: ", "), collation: collation)
        return rpc(procedure: .id(executeSQLProcedureID), parameters: [text, params] + parameters, transaction: descriptor)
    }

    /// An nvarchar parameter holding `text`: nvarchar(4000) when it fits, nvarchar(max) otherwise.
    static func textParameter(_ text: String, name: String = "", collation: SQLServerCollation?) throws -> TDSRPCParameter {
        try TDSRPCParameter(name: name, text: text, type: .nvarchar(text.utf16.count <= 4_000 ? 4_000 : nil, collation: collation), collation: collation)
    }

    // MARK: Bulk load

    /// A bulk load’s COLMETADATA token for `columns` of `table`: their names, the TYPE_INFO of the types the rows are
    /// sent as (`typeInfoBytes`), and whether they take NULL.
    static func bulkMetadata(_ columns: [(name: String, type: TDSTypeInfo, typeInfo: [UInt8], isNullable: Bool)], table: String) -> [UInt8] {
        var writer = TDSWriter(capacity: 64 * columns.count)
        writer.uint8(0x81)
        writer.uint16(UInt16(columns.count))
        for column in columns {
            writer.uint32(0)
            // Updatable (read/write), and nullable as the column is.
            writer.uint16((column.isNullable ? 0x0001 : 0) | 0x0008)
            writer.raw(column.typeInfo)
            if [.text, .nText, .image].contains(column.type.type) {
                // A bulk load names text, ntext and image columns' table in one piece, not in parts as results do.
                writer.usVarchar(table)
            }
            writer.bVarchar(column.name)
        }
        return writer.bytes
    }

    /// The DONE that ends a bulk load’s rows.
    static let bulkDone: [UInt8] = [0xFD, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
}
