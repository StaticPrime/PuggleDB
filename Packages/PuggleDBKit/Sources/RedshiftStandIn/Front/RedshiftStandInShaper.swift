import Foundation

/// Redshift's own type OIDs, which the fronts report in place of the PostgreSQL types that play them.
enum RedshiftStandInTypeOID {
    static let superType: UInt32 = 4000
    static let varbyte: UInt32 = 6551
    static let geometry: UInt32 = 3000
    static let geometryHex: UInt32 = 3999
    static let geography: UInt32 = 3001
    static let hllsketch: UInt32 = 2935
    static let interval: UInt32 = 1186
    static let intervalYearToMonth: UInt32 = 1188
    static let intervalDayToSecond: UInt32 = 1190

    /// Redshift's OID for each of the stand-in's PostgreSQL types, by the type's name.
    static let byTypeName: [String: UInt32] = [
        "super": superType, "varbyte": varbyte, "geometry": geometry, "geometryhex": geometryHex, "geography": geography,
        "hllsketch": hllsketch,
    ]
}

/// How type OIDs change between the PostgreSQL server and Redshift's wire, for one database.
struct RedshiftStandInTypeMap: Sendable, Hashable {
    /// The server's OID of each type that plays one of Redshift's, to Redshift's OID.
    private(set) var toRedshift: [UInt32: UInt32] = [:]
    /// Back again, for the parameter types a client names in Parse.
    private(set) var toBackend: [UInt32: UInt32] = [:]
    /// The server's OIDs of VARBYTE, whose text form PostgreSQL starts with `\x` and Redshift doesn't.
    private(set) var hexPrefixed: Set<UInt32> = []

    init() {}

    /// The map for a server whose types named in `RedshiftStandInTypeOID.byTypeName` have these OIDs.
    init(backendOIDs: [String: UInt32]) {
        for (name, oid) in backendOIDs {
            guard let redshift = RedshiftStandInTypeOID.byTypeName[name] else { continue }
            toRedshift[oid] = redshift
            toBackend[redshift] = oid
            if redshift == RedshiftStandInTypeOID.varbyte { hexPrefixed.insert(oid) }
        }
        toBackend[RedshiftStandInTypeOID.intervalYearToMonth] = RedshiftStandInTypeOID.interval
        toBackend[RedshiftStandInTypeOID.intervalDayToSecond] = RedshiftStandInTypeOID.interval
    }

    /// The OID Redshift reports for a column of the server's type `oid` with `typeModifier`: an interval limited to years
    /// and months is INTERVAL YEAR TO MONTH (1188), one limited to days through seconds INTERVAL DAY TO SECOND (1190).
    func redshiftOID(_ oid: UInt32, typeModifier: Int32 = -1) -> UInt32 {
        if oid == RedshiftStandInTypeOID.interval, typeModifier >= 0 {
            // PostgreSQL keeps an interval's fields in the modifier's upper half: MONTH is bit 1, YEAR 2, DAY 3, HOUR 10,
            // MINUTE 11 and SECOND 12; all of them (0x7FFF) is a plain interval.
            let range = (typeModifier >> 16) & 0x7FFF
            let yearToMonth: Int32 = 1 << 1 | 1 << 2
            let dayToSecond: Int32 = 1 << 3 | 1 << 10 | 1 << 11 | 1 << 12
            if range != 0, range != 0x7FFF {
                if range & ~yearToMonth == 0 { return RedshiftStandInTypeOID.intervalYearToMonth }
                if range & ~dayToSecond == 0 { return RedshiftStandInTypeOID.intervalDayToSecond }
            }
            return oid
        }
        return toRedshift[oid] ?? oid
    }

    /// The server's OID for a type a client names by Redshift's OID.
    func backendOID(_ oid: UInt32) -> UInt32 {
        toBackend[oid] ?? oid
    }
}

/// A table column, as a RowDescription names it: the table's OID and the column's number.
struct RedshiftStandInColumnKey: Sendable, Hashable {
    var table: UInt32
    var column: Int16
}

/// What the extended RowDescription says about a table column, read from the server's catalogs.
struct RedshiftStandInColumnFacts: Sendable, Hashable {
    var schema: String
    var table: String
    var column: String
    var isNotNull: Bool
    /// IDENTITY, or a default from a sequence.
    var isAutoIncrement: Bool
    /// A character column with a deterministic collation (not CASE_INSENSITIVE).
    var isCaseSensitive: Bool
}

/// Reshapes what the PostgreSQL server sends one session into what Redshift sends: type OIDs, the extended
/// RowDescription at protocol level 1 and above, VARBYTE's text form, command tags without row counts for SELECT, FETCH
/// and COPY, error and notice fields PostgreSQL 8.0 had, and the ParameterStatus messages of the profile.
final class RedshiftStandInShaper: Sendable {
    /// The protocol level agreed with the client (0 to 3).
    let level: Int
    let profile: RedshiftStandInConfiguration.ParameterStatusProfile
    /// The session's database: the catalog name in the extended RowDescription.
    let database: String
    let types: RedshiftStandInTypeMap
    private let lookUp: @Sendable ([RedshiftStandInColumnKey]) async -> [RedshiftStandInColumnKey: RedshiftStandInColumnFacts]
    private let known = RedshiftStandInLocked<[RedshiftStandInColumnKey: RedshiftStandInColumnFacts]>([:])

    /// The error and notice fields PostgreSQL 8.0 sent; later ones (V, s, t, c, d, n) are dropped.
    static let keptNoticeFields: Set<UInt8> = Set("SCMDHPpqWFLR".utf8)

    /// The first words of command tags after which the column facts the session knows still hold.
    static let tagsKeepingColumns: Set<String> = [
        "SELECT", "INSERT", "UPDATE", "DELETE", "MERGE", "FETCH", "MOVE", "COPY", "BEGIN", "START TRANSACTION", "COMMIT", "SHOW", "SET", "RESET",
        "EXPLAIN", "DECLARE CURSOR", "CLOSE CURSOR", "PREPARE", "EXECUTE", "DEALLOCATE", "LOCK TABLE", "CALL",
    ]

    init(level: Int, profile: RedshiftStandInConfiguration.ParameterStatusProfile, database: String, types: RedshiftStandInTypeMap,
         lookUp: @escaping @Sendable ([RedshiftStandInColumnKey]) async -> [RedshiftStandInColumnKey: RedshiftStandInColumnFacts]) {
        self.level = level
        self.profile = profile
        self.database = database
        self.types = types
        self.lookUp = lookUp
    }

    /// A reshaped RowDescription, and for each column whether its text values lose a leading `\x`.
    struct Columns: Sendable {
        var message: RedshiftStandInWireMessage
        var stripsHexPrefix: [Bool]

        static let none = Columns(message: RedshiftStandInWire.noData, stripsHexPrefix: [])
    }

    // MARK: Results

    func rowDescription(_ body: [UInt8]) async throws -> Columns {
        var fields = try RedshiftStandInWire.rowDescription(body: body)
        let strips = fields.map { types.hexPrefixed.contains($0.typeOID) && $0.format == 0 }
        if level >= 1 {
            let facts = await columnFacts(for: fields.compactMap { $0.tableOID == 0 ? nil : RedshiftStandInColumnKey(table: $0.tableOID, column: $0.columnNumber) })
            for index in fields.indices {
                var flags = RedshiftStandInFieldDescription.Flag.searchable
                if fields[index].tableOID != 0, let fact = facts[RedshiftStandInColumnKey(table: fields[index].tableOID, column: fields[index].columnNumber)] {
                    fields[index].schemaName = fact.schema
                    fields[index].tableName = fact.table
                    fields[index].columnName = fact.column
                    fields[index].catalogName = database
                    if fact.isNotNull { flags |= RedshiftStandInFieldDescription.Flag.notNull }
                    if fact.isAutoIncrement { flags |= RedshiftStandInFieldDescription.Flag.autoIncrement }
                    if fact.isCaseSensitive { flags |= RedshiftStandInFieldDescription.Flag.caseSensitive }
                }
                fields[index].flags = flags
            }
        }
        for index in fields.indices {
            fields[index].typeOID = types.redshiftOID(fields[index].typeOID, typeModifier: fields[index].typeModifier)
        }
        return Columns(message: RedshiftStandInWire.rowDescription(fields, level: level), stripsHexPrefix: strips)
    }

    /// The columns of a RowDescription the client never sees (the relay's own Describe after a Bind): only which ones lose
    /// a leading `\x`, without asking the server's catalogs.
    func columnsWithoutMetadata(_ body: [UInt8]) -> Columns {
        let fields = (try? RedshiftStandInWire.rowDescription(body: body)) ?? []
        return Columns(message: RedshiftStandInWire.noData, stripsHexPrefix: fields.map { types.hexPrefixed.contains($0.typeOID) && $0.format == 0 })
    }

    /// The facts of `keys`, from what the session knows or else the server's catalogs. A table made in the session's
    /// open transaction isn't in the catalogs other connections see, so its columns go without.
    private func columnFacts(for keys: [RedshiftStandInColumnKey]) async -> [RedshiftStandInColumnKey: RedshiftStandInColumnFacts] {
        guard !keys.isEmpty else { return [:] }
        let have = known.value
        let missing = Array(Set(keys.filter { have[$0] == nil }))
        guard !missing.isEmpty else { return have }
        let found = await lookUp(missing)
        return known.withLock { known in
            known.merge(found) { _, new in new }
            return known
        }
    }

    /// A DataRow, its VARBYTE text values without their leading `\x`.
    func dataRow(_ message: RedshiftStandInWireMessage, columns: [Bool]) -> RedshiftStandInWireMessage {
        guard columns.contains(true), var values = try? RedshiftStandInWire.dataRow(body: message.body) else { return message }
        var changed = false
        for index in values.indices where index < columns.count && columns[index] {
            if let value = values[index], value.count >= 2, value[0] == UInt8(ascii: "\\"), value[1] == UInt8(ascii: "x") {
                values[index] = Array(value.dropFirst(2))
                changed = true
            }
        }
        return changed ? RedshiftStandInWire.dataRow(values) : message
    }

    /// ParameterDescription, with Redshift's OIDs.
    func parameterDescription(_ message: RedshiftStandInWireMessage) -> RedshiftStandInWireMessage {
        var reader = RedshiftStandInWireReader(message.body)
        guard let count = try? reader.int16() else { return message }
        var types: [UInt32] = []
        for _ in 0..<max(Int(count), 0) {
            guard let oid = try? reader.uint32() else { return message }
            types.append(self.types.redshiftOID(oid))
        }
        return RedshiftStandInWire.parameterDescription(types)
    }

    /// CommandComplete without the row count of SELECT, FETCH and COPY, and whether the column facts still hold after it.
    func commandComplete(_ message: RedshiftStandInWireMessage) -> (message: RedshiftStandInWireMessage, keepsColumns: Bool) {
        let tag = RedshiftStandInWire.string(body: message.body)
        let command = Self.command(of: tag)
        let keeps = Self.tagsKeepingColumns.contains(command)
        guard ["SELECT", "FETCH", "COPY"].contains(command), command != tag else { return (message, keeps) }
        return (RedshiftStandInWire.commandComplete(command), keeps)
    }

    /// A tag's words without the counts at its end: "INSERT" for "INSERT 0 3", "CREATE TABLE" for itself.
    static func command(of tag: String) -> String {
        var words = tag.split(separator: " ")
        while let last = words.last, last.allSatisfy(\.isNumber) {
            words.removeLast()
        }
        return words.joined(separator: " ")
    }

    /// Forgets the column facts the session knows, after a statement that may have changed tables.
    func forgetColumns() {
        known.value = [:]
    }

    // MARK: Errors, notices and settings

    /// An ErrorResponse or NoticeResponse with only the fields PostgreSQL 8.0 had.
    static func notice(_ message: RedshiftStandInWireMessage) -> RedshiftStandInWireMessage {
        guard var notice = try? RedshiftStandInWireNotice(body: message.body) else { return message }
        notice.fields.removeAll { !keptNoticeFields.contains($0.code) }
        return RedshiftStandInWireMessage(message.type, notice.body)
    }

    /// A ParameterStatus the server sent during the session, as the profile passes it on; nil to drop it.
    func parameterStatus(_ message: RedshiftStandInWireMessage) -> RedshiftStandInWireMessage? {
        var reader = RedshiftStandInWireReader(message.body)
        guard let name = try? reader.string(), let value = try? reader.string() else { return nil }
        switch (profile, name) {
        case (_, "DateStyle"):
            return message
        case (_, "client_encoding"):
            return RedshiftStandInWire.parameterStatus(name, Self.encodingName(value))
        case (.standard, "TimeZone"), (.standard, "is_superuser"), (.standard, "session_authorization"), (.standard, "integer_datetimes"):
            return message
        case (.standard, "server_encoding"):
            return RedshiftStandInWire.parameterStatus(name, Self.encodingName(value))
        default:
            return nil
        }
    }

    /// PostgreSQL 8.0's name for UTF-8, which Redshift reports.
    static func encodingName(_ value: String) -> String {
        ["UTF8", "UTF-8", "UNICODE"].contains(value.uppercased()) ? "UNICODE" : value
    }

    /// The ParameterStatus messages after a sign-in: the profile's names with Redshift's values, and the server's own for
    /// what the client chose (DateStyle, TimeZone) and who signed in.
    static func greeting(profile: RedshiftStandInConfiguration.ParameterStatusProfile, server: [String: String], user: String,
                         protocolLevel: Int?) -> [RedshiftStandInWireMessage] {
        let dateStyle = server["DateStyle"] ?? "ISO, MDY"
        switch profile {
        case .minimal:
            return [
                RedshiftStandInWire.parameterStatus("server_version", "8.0.2"),
                RedshiftStandInWire.parameterStatus("client_encoding", "UNICODE"),
                RedshiftStandInWire.parameterStatus("DateStyle", dateStyle),
            ]
        case .standard:
            var messages = [
                RedshiftStandInWire.parameterStatus("client_encoding", "UNICODE"),
                RedshiftStandInWire.parameterStatus("DateStyle", dateStyle),
                RedshiftStandInWire.parameterStatus("integer_datetimes", "on"),
                RedshiftStandInWire.parameterStatus("is_superuser", server["is_superuser"] ?? "off"),
                RedshiftStandInWire.parameterStatus("server_encoding", "UNICODE"),
                RedshiftStandInWire.parameterStatus("server_version", "8.0.2"),
                RedshiftStandInWire.parameterStatus("session_authorization", server["session_authorization"] ?? user),
                RedshiftStandInWire.parameterStatus("TimeZone", server["TimeZone"] ?? "UTC"),
            ]
            if let protocolLevel {
                messages.append(RedshiftStandInWire.parameterStatus("server_protocol_version", String(protocolLevel)))
            }
            messages.append(RedshiftStandInWire.parameterStatus("datashare_enabled", "off"))
            messages.append(RedshiftStandInWire.parameterStatus("external_database", "off"))
            return messages
        }
    }

    // MARK: From the client

    /// A Parse message with the server's OIDs for the parameter types the client named by Redshift's.
    func parse(_ message: RedshiftStandInWireMessage) -> RedshiftStandInWireMessage {
        var reader = RedshiftStandInWireReader(message.body)
        guard let name = try? reader.string(), let sql = try? reader.string(), let count = try? reader.int16(), count > 0 else { return message }
        var types: [UInt32] = []
        for _ in 0..<Int(count) {
            guard let oid = try? reader.uint32() else { return message }
            types.append(self.types.backendOID(oid))
        }
        return RedshiftStandInWire.parse(name: name, sql: sql, parameterTypes: types)
    }
}
