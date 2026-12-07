import Foundation

// MARK: Replies

/// Snowflake's reply to every request of the session protocol: `{ "data": …, "code": …, "message": …, "success": … }`.
/// A failed request has `success` false, Snowflake's code ("390100", "002003") and its message; a query still running
/// has code "333333" or "333334".
struct SnowflakeReply<Payload: Decodable & Sendable>: Decodable, Sendable {
    var success: Bool
    var code: String?
    var message: String?
    var data: Payload?

    private enum CodingKeys: String, CodingKey {
        case success, code, message, data
    }

    init(success: Bool, code: String? = nil, message: String? = nil, data: Payload? = nil) {
        self.success = success
        self.code = code
        self.message = message
        self.data = data
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        success = (try? container.decodeIfPresent(Bool.self, forKey: .success)) ?? false
        code = (try? container.decodeIfPresent(SnowflakeScalar.self, forKey: .code))?.text
        message = try? container.decodeIfPresent(String.self, forKey: .message)
        data = try? container.decodeIfPresent(Payload.self, forKey: .data)
    }

    /// Snowflake's code as a number: 390100 for "390100"; nil without one.
    var codeNumber: Int? { code.flatMap { Int($0) } }

    /// The query is still running: poll `getResultUrl`.
    var isInProgress: Bool { code == SnowflakeReplyCode.queryInProgress || code == SnowflakeReplyCode.queryInProgressAsync }
}

/// The codes PuggleDB acts on.
enum SnowflakeReplyCode {
    /// The query is still running.
    static let queryInProgress = "333333"
    /// The query is still running, asynchronously.
    static let queryInProgressAsync = "333334"
    /// The session token expired: renew it with the master token.
    static let sessionExpired = 390112
    /// The master token expired: sign in again.
    static let masterTokenExpired = 390114
    /// The session no longer exists: sign in again.
    static let sessionGone = 390111
    /// Codes that end a session for good, so it has to sign in again: the session gone (390111) or closed (390117), its
    /// token invalid (390104), the master token not found, expired or invalid (390113, 390114, 390115).
    static let sessionEnded: Set<Int> = [390104, 390111, 390113, 390114, 390115, 390117]
}

/// A JSON scalar Snowflake sends as a string, a number or a boolean, read as text.
struct SnowflakeScalar: Decodable, Sendable {
    var text: String?

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            text = nil
        } else if let string = try? container.decode(String.self) {
            text = string
        } else if let bool = try? container.decode(Bool.self) {
            text = bool ? "true" : "false"
        } else if let integer = try? container.decode(Int64.self) {
            text = String(integer)
        } else if let double = try? container.decode(Double.self) {
            text = String(double)
        } else {
            // An object or an array: kept as nothing, since no scalar was expected.
            text = nil
        }
    }
}

/// A parameter in a reply: `{ "name": "TIMEZONE", "value": "America/Los_Angeles" }`.
struct SnowflakeParameter: Decodable, Sendable {
    var name: String
    var value: String?

    private enum CodingKeys: String, CodingKey {
        case name, value
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        value = (try? container.decodeIfPresent(SnowflakeScalar.self, forKey: .value))?.text
    }
}

// MARK: Signing in

/// A sign-in's reply data: the session's tokens and facts, or a failure's details.
struct SnowflakeLoginData: Decodable, Sendable {
    var token: String?
    var masterToken: String?
    var validityInSeconds: Int?
    var masterValidityInSeconds: Int?
    var sessionID: String?
    var serverVersion: String?
    var parameters: [SnowflakeParameter]?
    var sessionInfo: SessionInfo?
    var idToken: String?
    var mfaToken: String?
    /// For a sign-in that goes on in the browser (`/session/authenticator-request`).
    var ssoURL: String?
    var proofKey: String?
    var errorCode: String?
    /// What an MFA sign-in needs next ("EXT_AUTHN_DUO_ALL", "EXT_AUTHN_SUCCESS"), and the context to send back with it.
    var nextAction: String?
    var inFlightContext: JSONValue?

    struct SessionInfo: Decodable, Sendable {
        var databaseName: String?
        var schemaName: String?
        var warehouseName: String?
        var roleName: String?
    }

    private enum CodingKeys: String, CodingKey {
        case token, masterToken, validityInSeconds, masterValidityInSeconds, sessionId, serverVersion, parameters, sessionInfo, idToken, mfaToken
        case ssoUrl, proofKey, errorCode, nextAction, inFlightCtx
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        token = try? container.decodeIfPresent(String.self, forKey: .token)
        masterToken = try? container.decodeIfPresent(String.self, forKey: .masterToken)
        validityInSeconds = (try? container.decodeIfPresent(SnowflakeScalar.self, forKey: .validityInSeconds))?.text.flatMap { Int($0) }
        masterValidityInSeconds = (try? container.decodeIfPresent(SnowflakeScalar.self, forKey: .masterValidityInSeconds))?.text.flatMap { Int($0) }
        sessionID = (try? container.decodeIfPresent(SnowflakeScalar.self, forKey: .sessionId))?.text
        serverVersion = try? container.decodeIfPresent(String.self, forKey: .serverVersion)
        parameters = try? container.decodeIfPresent([SnowflakeParameter].self, forKey: .parameters)
        sessionInfo = try? container.decodeIfPresent(SessionInfo.self, forKey: .sessionInfo)
        idToken = try? container.decodeIfPresent(String.self, forKey: .idToken)
        mfaToken = try? container.decodeIfPresent(String.self, forKey: .mfaToken)
        ssoURL = try? container.decodeIfPresent(String.self, forKey: .ssoUrl)
        proofKey = try? container.decodeIfPresent(String.self, forKey: .proofKey)
        errorCode = (try? container.decodeIfPresent(SnowflakeScalar.self, forKey: .errorCode))?.text
        nextAction = try? container.decodeIfPresent(String.self, forKey: .nextAction)
        inFlightContext = try? container.decodeIfPresent(JSONValue.self, forKey: .inFlightCtx)
    }
}

/// A token renewal's reply data.
struct SnowflakeRenewData: Decodable, Sendable {
    var sessionToken: String?
    var validityInSecondsST: Int?
    var masterToken: String?
    var validityInSecondsMT: Int?

    private enum CodingKeys: String, CodingKey {
        case sessionToken, validityInSecondsST, masterToken, validityInSecondsMT
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sessionToken = try? container.decodeIfPresent(String.self, forKey: .sessionToken)
        validityInSecondsST = (try? container.decodeIfPresent(SnowflakeScalar.self, forKey: .validityInSecondsST))?.text.flatMap { Int($0) }
        masterToken = try? container.decodeIfPresent(String.self, forKey: .masterToken)
        validityInSecondsMT = (try? container.decodeIfPresent(SnowflakeScalar.self, forKey: .validityInSecondsMT))?.text.flatMap { Int($0) }
    }
}

/// Any reply data PuggleDB doesn't read.
struct SnowflakeIgnoredData: Decodable, Sendable {
    init(from decoder: any Decoder) throws {}
}

// MARK: Queries

/// A column of a query's result, as `rowtype` describes it.
struct SnowflakeRowType: Decodable, Sendable, Hashable {
    var name: String
    /// Snowflake's type, in lower case: "fixed", "real", "text", "binary", "boolean", "date", "time", "timestamp_ntz",
    /// "timestamp_ltz", "timestamp_tz", "variant", "object", "array", "map", "geography", "geometry", "vector".
    var type: String
    var precision: Int?
    var scale: Int?
    var length: Int?
    var byteLength: Int?
    var nullable: Bool?
    var database: String?
    var schema: String?
    var table: String?
    /// A structured type's or a vector's element fields.
    var fields: [SnowflakeRowType]?
    var vectorDimension: Int?

    private enum CodingKeys: String, CodingKey {
        case name, type, precision, scale, length, byteLength, nullable, database, schema, table, fields, vectorDimension
    }

    init(name: String, type: String, precision: Int? = nil, scale: Int? = nil, length: Int? = nil, byteLength: Int? = nil, nullable: Bool? = nil,
         database: String? = nil, schema: String? = nil, table: String? = nil, fields: [SnowflakeRowType]? = nil, vectorDimension: Int? = nil) {
        self.name = name
        self.type = type
        self.precision = precision
        self.scale = scale
        self.length = length
        self.byteLength = byteLength
        self.nullable = nullable
        self.database = database
        self.schema = schema
        self.table = table
        self.fields = fields
        self.vectorDimension = vectorDimension
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = (try? container.decodeIfPresent(String.self, forKey: .name)) ?? ""
        type = ((try? container.decodeIfPresent(String.self, forKey: .type)) ?? "").lowercased()
        func number(_ key: CodingKeys) -> Int? {
            (try? container.decodeIfPresent(SnowflakeScalar.self, forKey: key))?.text.flatMap { Int($0) }
        }
        precision = number(.precision)
        scale = number(.scale)
        length = number(.length)
        byteLength = number(.byteLength)
        nullable = try? container.decodeIfPresent(Bool.self, forKey: .nullable)
        database = try? container.decodeIfPresent(String.self, forKey: .database)
        schema = try? container.decodeIfPresent(String.self, forKey: .schema)
        table = try? container.decodeIfPresent(String.self, forKey: .table)
        fields = try? container.decodeIfPresent([SnowflakeRowType].self, forKey: .fields)
        vectorDimension = number(.vectorDimension)
    }
}

/// A part of a big result kept in cloud storage, downloaded separately.
struct SnowflakeChunkInfo: Decodable, Sendable, Hashable {
    var url: String
    var rowCount: Int
    var uncompressedSize: Int
    var compressedSize: Int?

    private enum CodingKeys: String, CodingKey {
        case url, rowCount, uncompressedSize, compressedSize
    }

    init(url: String, rowCount: Int, uncompressedSize: Int, compressedSize: Int? = nil) {
        self.url = url
        self.rowCount = rowCount
        self.uncompressedSize = uncompressedSize
        self.compressedSize = compressedSize
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        url = try container.decode(String.self, forKey: .url)
        func number(_ key: CodingKeys) -> Int? {
            (try? container.decodeIfPresent(SnowflakeScalar.self, forKey: key))?.text.flatMap { Int($0) }
        }
        rowCount = number(.rowCount) ?? 0
        uncompressedSize = number(.uncompressedSize) ?? 0
        compressedSize = number(.compressedSize)
    }
}

/// A query's reply data: its result (columns, the first rows inline, the rest in chunks), what the session works in
/// afterwards, a running query's result address, or a failure's details.
struct SnowflakeQueryData: Decodable, Sendable {
    var parameters: [SnowflakeParameter]?
    var rowtype: [SnowflakeRowType]?
    var rowset: [[String?]]?
    var rowsetBase64: String?
    var total: Int?
    var returned: Int?
    var queryID: String?
    var sqlState: String?
    var errorCode: String?
    var line: Int?
    var position: Int?
    var statementTypeID: Int?
    var finalDatabaseName: String?
    var finalSchemaName: String?
    var finalWarehouseName: String?
    var finalRoleName: String?
    var chunks: [SnowflakeChunkInfo]?
    var qrmk: String?
    var chunkHeaders: [String: String]?
    var getResultURL: String?
    var queryResultFormat: String?
    /// A multi-statement request's statements' query IDs, comma-separated.
    var resultIDs: String?
    /// PUT's and GET's reply: the files the client moves itself (Stage/Files).
    var fileTransfer: SnowflakeFileTransferCommand?

    private enum CodingKeys: String, CodingKey {
        case parameters, rowtype, rowset, rowsetBase64, total, returned, queryId, sqlState, errorCode, line, pos, statementTypeId
        case finalDatabaseName, finalSchemaName, finalWarehouseName, finalRoleName, chunks, qrmk, chunkHeaders, getResultUrl, queryResultFormat, resultIds
    }

    init() {}

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func text(_ key: CodingKeys) -> String? {
            (try? container.decodeIfPresent(SnowflakeScalar.self, forKey: key))?.text
        }
        parameters = try? container.decodeIfPresent([SnowflakeParameter].self, forKey: .parameters)
        rowtype = try? container.decodeIfPresent([SnowflakeRowType].self, forKey: .rowtype)
        rowset = try? container.decodeIfPresent([[SnowflakeScalar]].self, forKey: .rowset)?.map { $0.map(\.text) }
        rowsetBase64 = try? container.decodeIfPresent(String.self, forKey: .rowsetBase64)
        total = text(.total).flatMap { Int($0) }
        returned = text(.returned).flatMap { Int($0) }
        queryID = text(.queryId)
        sqlState = text(.sqlState)
        errorCode = text(.errorCode)
        line = text(.line).flatMap { Int($0) }
        position = text(.pos).flatMap { Int($0) }
        statementTypeID = text(.statementTypeId).flatMap { Int($0) }
        finalDatabaseName = text(.finalDatabaseName)
        finalSchemaName = text(.finalSchemaName)
        finalWarehouseName = text(.finalWarehouseName)
        finalRoleName = text(.finalRoleName)
        chunks = try? container.decodeIfPresent([SnowflakeChunkInfo].self, forKey: .chunks)
        qrmk = text(.qrmk)
        chunkHeaders = try? container.decodeIfPresent([String: String].self, forKey: .chunkHeaders)
        getResultURL = text(.getResultUrl)
        queryResultFormat = text(.queryResultFormat)?.lowercased()
        resultIDs = text(.resultIds)
        fileTransfer = try? SnowflakeFileTransferCommand(from: decoder)
    }
}

/// Snowflake's statement types (`statementTypeId`), by range.
enum SnowflakeStatementType {
    static let select = 0x1000
    static let dmlRange = 0x3000...0x3FFF
    static let commandRange = 0x4000...0x4FFF
    static let show = 0x4400
    static let describe = 0x4500
    static let list = 0x4700...0x47FF
    static let transactionRange = 0x5000...0x5FFF
    static let ddlRange = 0x6000...0x6FFF
    static let stageRange = 0x7000...0x7FFF
    static let multiStatement = 0xA000

    /// Statements whose rows are what they return, not a count or a status.
    static func returnsRows(_ type: Int?) -> Bool {
        guard let type else { return true }
        if type == show || type == describe || list.contains(type) { return true }
        return !(dmlRange.contains(type) || commandRange.contains(type) || transactionRange.contains(type) || ddlRange.contains(type))
    }
}
