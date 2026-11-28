import Foundation

/// The types every PostgreSQL server has, by their fixed OIDs (below 10000: a type keeps its OID in every version with it):
/// `format_type`'s name for each, PuggleDB's category, and each array type's element. Made from the servers' own
/// `pg_type`; a type newer than this table is looked up in the catalog like a user type.
enum PGBuiltinTypes {
    /// Every built-in type that isn't an array: its name without a type modifier, and its category.
    static let scalars: [UInt32: (name: String, category: PGTypeCategory)] = [
        16: ("boolean", .boolean),
        17: ("bytea", .binary),
        18: ("\"char\"", .text),
        19: ("name", .text),
        20: ("bigint", .integer),
        21: ("smallint", .integer),
        22: ("int2vector", .other),
        23: ("integer", .integer),
        24: ("regproc", .other),
        25: ("text", .text),
        26: ("oid", .integer),
        27: ("tid", .other),
        28: ("xid", .integer),
        29: ("cid", .integer),
        30: ("oidvector", .other),
        32: ("pg_ddl_command", .other),
        71: ("pg_type", .composite),
        75: ("pg_attribute", .composite),
        81: ("pg_proc", .composite),
        83: ("pg_class", .composite),
        114: ("json", .json),
        142: ("xml", .xml),
        194: ("pg_node_tree", .other),
        269: ("table_am_handler", .other),
        325: ("index_am_handler", .other),
        600: ("point", .geometric),
        601: ("lseg", .geometric),
        602: ("path", .geometric),
        603: ("box", .geometric),
        604: ("polygon", .geometric),
        628: ("line", .geometric),
        650: ("cidr", .network),
        700: ("real", .floatingPoint),
        701: ("double precision", .floatingPoint),
        705: ("unknown", .text),
        718: ("circle", .geometric),
        774: ("macaddr8", .network),
        790: ("money", .money),
        829: ("macaddr", .network),
        869: ("inet", .network),
        1033: ("aclitem", .other),
        1042: ("character", .text),
        1043: ("character varying", .text),
        1082: ("date", .date),
        1083: ("time without time zone", .time),
        1114: ("timestamp without time zone", .timestamp),
        1184: ("timestamp with time zone", .timestamp),
        1186: ("interval", .interval),
        1248: ("pg_database", .composite),
        1266: ("time with time zone", .time),
        1560: ("bit", .bitString),
        1562: ("bit varying", .bitString),
        1700: ("numeric", .decimal),
        1790: ("refcursor", .text),
        2202: ("regprocedure", .other),
        2203: ("regoper", .other),
        2204: ("regoperator", .other),
        2205: ("regclass", .other),
        2206: ("regtype", .other),
        2249: ("record", .composite),
        2275: ("cstring", .other),
        2276: ("\"any\"", .other),
        2277: ("anyarray", .other),
        2278: ("void", .other),
        2279: ("trigger", .other),
        2280: ("language_handler", .other),
        2281: ("internal", .other),
        2282: ("opaque", .other),
        2283: ("anyelement", .other),
        2776: ("anynonarray", .other),
        2842: ("pg_authid", .composite),
        2843: ("pg_auth_members", .composite),
        2950: ("uuid", .uuid),
        2970: ("txid_snapshot", .other),
        3115: ("fdw_handler", .other),
        3220: ("pg_lsn", .other),
        3310: ("tsm_handler", .other),
        3361: ("pg_ndistinct", .other),
        3402: ("pg_dependencies", .other),
        3500: ("anyenum", .other),
        3614: ("tsvector", .textSearch),
        3615: ("tsquery", .textSearch),
        3642: ("gtsvector", .textSearch),
        3734: ("regconfig", .other),
        3769: ("regdictionary", .other),
        3802: ("jsonb", .json),
        3831: ("anyrange", .other),
        3838: ("event_trigger", .other),
        3904: ("int4range", .range),
        3906: ("numrange", .range),
        3908: ("tsrange", .range),
        3910: ("tstzrange", .range),
        3912: ("daterange", .range),
        3926: ("int8range", .range),
        4066: ("pg_shseclabel", .composite),
        4072: ("jsonpath", .other),
        4089: ("regnamespace", .other),
        4096: ("regrole", .other),
        4191: ("regcollation", .other),
        4451: ("int4multirange", .range),
        4532: ("nummultirange", .range),
        4533: ("tsmultirange", .range),
        4534: ("tstzmultirange", .range),
        4535: ("datemultirange", .range),
        4536: ("int8multirange", .range),
        4537: ("anymultirange", .other),
        4538: ("anycompatiblemultirange", .other),
        4600: ("pg_brin_bloom_summary", .other),
        4601: ("pg_brin_minmax_multi_summary", .other),
        5017: ("pg_mcv_list", .other),
        5038: ("pg_snapshot", .other),
        5069: ("xid8", .integer),
        5077: ("anycompatible", .other),
        5078: ("anycompatiblearray", .other),
        5079: ("anycompatiblenonarray", .other),
        5080: ("anycompatiblerange", .other),
        6101: ("pg_subscription", .composite),
    ]

    /// Every built-in array type, by its element type.
    static let arrayElements: [UInt32: UInt32] = [
        143: 142, 199: 114, 210: 71, 270: 75, 271: 5069, 272: 81, 273: 83, 629: 628, 651: 650, 719: 718,
        775: 774, 791: 790, 1000: 16, 1001: 17, 1002: 18, 1003: 19, 1005: 21, 1006: 22, 1007: 23, 1008: 24,
        1009: 25, 1010: 27, 1011: 28, 1012: 29, 1013: 30, 1014: 1042, 1015: 1043, 1016: 20, 1017: 600, 1018: 601,
        1019: 602, 1020: 603, 1021: 700, 1022: 701, 1027: 604, 1028: 26, 1034: 1033, 1040: 829, 1041: 869, 1115: 1114,
        1182: 1082, 1183: 1083, 1185: 1184, 1187: 1186, 1231: 1700, 1263: 2275, 1270: 1266, 1561: 1560, 1563: 1562, 2201: 1790,
        2207: 2202, 2208: 2203, 2209: 2204, 2210: 2205, 2211: 2206, 2287: 2249, 2949: 2970, 2951: 2950, 3221: 3220, 3643: 3614,
        3644: 3642, 3645: 3615, 3735: 3734, 3770: 3769, 3807: 3802, 3905: 3904, 3907: 3906, 3909: 3908, 3911: 3910, 3913: 3912,
        3927: 3926, 4073: 4072, 4090: 4089, 4097: 4096, 4192: 4191, 5039: 5038, 6150: 4451, 6151: 4532, 6152: 4533, 6153: 4534,
        6155: 4535, 6157: 4536,
    ]

    /// The OID PostgreSQL gives the first object a database makes: every OID below it is built in.
    static let firstUserOID: UInt32 = 16384

    /// `box[]` separates its elements with semicolons (boxes hold commas); every other built-in array uses commas.
    static func arrayDelimiter(forElement oid: UInt32) -> Character {
        oid == 603 ? ";" : ","
    }
}

extension PGType {
    /// A built-in type as `format_type(oid, NULL)` names it ("integer", "character varying", "text[]"), with its
    /// category and, for an array, its element; nil for a user type or one PuggleDB doesn't know.
    public static func builtin(_ oid: UInt32) -> PGType? {
        if let scalar = PGBuiltinTypes.scalars[oid] {
            return PGType(oid: oid, name: scalar.name, category: scalar.category)
        }
        if let element = PGBuiltinTypes.arrayElements[oid], let scalar = PGBuiltinTypes.scalars[element] {
            return PGType(oid: oid, name: scalar.name + "[]", category: .array, elementOID: element)
        }
        return nil
    }
}

extension PGTypeCategory {
    /// The category for a type the catalog describes (`pg_type.typtype` and `typcategory`), for user types and
    /// extensions' types: enums, composites, ranges and arrays by their kind, base types by their category letter.
    init(typtype: String, typcategory: String) {
        switch typtype {
        case "e": self = .enumeration
        case "c": self = .composite
        case "r", "m": self = .range
        default:
            switch typcategory {
            case "A": self = .array
            case "B": self = .boolean
            case "N": self = .decimal
            case "S", "X": self = .text
            case "D": self = .timestamp
            case "T": self = .interval
            case "G": self = .geometric
            case "I": self = .network
            case "V": self = .bitString
            case "R": self = .range
            case "C": self = .composite
            case "E": self = .enumeration
            default: self = .other
            }
        }
    }
}
