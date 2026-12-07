import Foundation

/// Amazon Redshift's types as a result's columns name them, by OID and type modifier (RowDescription): the type as SQL
/// writes it ("character varying(256)", "numeric(18,2)", "super") and how its values behave. Redshift has no types of
/// its own making, so a fixed list covers every column: Redshift's own types first, then the PostgreSQL types its
/// leader node's catalog returns.
///
/// [Data types](https://docs.aws.amazon.com/redshift/latest/dg/c_Supported_data_types.html) lists Redshift's types.
public enum RedshiftTypes {
    /// `SUPER`: semi-structured data, which the server sends as JSON text.
    public static let superOID: UInt32 = 4000
    /// `GEOMETRY`, sent as the hex of its extended well-known binary (EWKB).
    public static let geometryOID: UInt32 = 3000
    /// `GEOGRAPHY`, sent as GEOMETRY is.
    public static let geographyOID: UInt32 = 3001
    /// GEOMETRY as some functions return it: the same hex text.
    public static let geometryHexOID: UInt32 = 3999
    /// `VARBYTE` (`VARBINARY`, `BINARY VARYING`), sent as lower-case hex.
    public static let varbyteOID: UInt32 = 6551
    /// `HLLSKETCH`: a HyperLogLog sketch, sent as JSON text (sparse) or Base64 (dense).
    public static let hllSketchOID: UInt32 = 2935
    /// `INTERVAL YEAR TO MONTH`.
    public static let intervalYearToMonthOID: UInt32 = 1188
    /// `INTERVAL DAY TO SECOND`.
    public static let intervalDayToSecondOID: UInt32 = 1190
    /// `TIMETZ`: a time of day with its offset.
    public static let timeWithTimeZoneOID: UInt32 = 1266

    /// Redshift's own types, and the PostgreSQL ones whose name or category it gives differently.
    private static let own: [UInt32: (name: String, category: RelationalValueCategory)] = [
        superOID: ("super", .json),
        geometryOID: ("geometry", .spatial),
        geographyOID: ("geography", .spatial),
        geometryHexOID: ("geometry", .spatial),
        varbyteOID: ("varbyte", .binary),
        hllSketchOID: ("hllsketch", .other),
        intervalYearToMonthOID: ("interval year to month", .interval),
        intervalDayToSecondOID: ("interval day to second", .interval),
        timeWithTimeZoneOID: ("time with time zone", .time),
        1184: ("timestamp with time zone", .timestampWithTimeZone),
        702: ("abstime", .timestamp),
        703: ("reltime", .interval),
        704: ("tinterval", .other),
        705: ("unknown", .text),
        210: ("smgr", .other),
        4600: ("useritem", .other),
        4602: ("roleitem", .other),
        17329: ("cardinal_number", .integer),
        17331: ("character_data", .text),
        17332: ("sql_identifier", .text),
        17336: ("time_stamp", .timestamp),
    ]

    /// The type of a result column with this OID and type modifier. `nativeID` is the OID as text.
    public static func columnType(oid: UInt32, modifier: Int32 = -1) -> RelationalColumnType {
        if let known = own[oid] {
            return RelationalColumnType(name: named(known.name, oid: oid, modifier: modifier), category: known.category, nativeID: String(oid))
        }
        if let builtin = PGType.builtin(oid) {
            return RelationalColumnType(name: named(builtin.name, oid: oid, modifier: modifier), category: RelationalValueCategory(builtin.category),
                                        elementName: builtin.elementOID.flatMap { PGType.builtin($0)?.name }, nativeID: String(oid))
        }
        return RelationalColumnType(name: "unknown", category: .other, nativeID: String(oid))
    }

    /// A result column as the shared layer describes it.
    static func column(_ column: PGColumn) -> RelationalColumn {
        RelationalColumn(name: column.name, type: columnType(oid: column.typeOID, modifier: column.typeModifier))
    }

    /// The name with its modifier, as SQL writes it: a length for CHAR, VARCHAR and VARBYTE (the modifier less 4), a
    /// precision and scale for NUMERIC. Other types' modifiers aren't written.
    static func named(_ name: String, oid: UInt32, modifier: Int32) -> String {
        guard modifier >= 4 else { return name }
        let value = Int(modifier) - 4
        switch oid {
        case PGTypeOID.bpchar, PGTypeOID.varchar, varbyteOID:
            return "\(name)(\(value))"
        case PGTypeOID.numeric:
            return "\(name)(\((value >> 16) & 0xFFFF),\(value & 0xFFFF))"
        default:
            return name
        }
    }
}
