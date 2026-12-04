import Foundation
import os

/// The names `format_type(oid, typmod)` gives result columns' types, per session and database. The built-in types
/// without a modifier are known from the start, in every database; anything else is asked for once in each database,
/// on the connection that met it, right after its result, and remembered for that database alone: an OID names a type
/// only in its own database (a type copied from a template keeps its OID, and either copy can be renamed).
final class PGTypeNames: Sendable {
    struct Key: Hashable, Sendable {
        var oid: UInt32
        var modifier: Int32
    }

    /// The names looked up, by database, scalar by scalar.
    private let names = OSAllocatedUnfairLock<[ScalarName: [Key: String]]>(initialState: [:])

    /// The keys among `columns` without a name yet in `database`, each once.
    func missing(in columns: [PGColumn], database: String) -> [Key] {
        names.withLock { names in
            let known = names[ScalarName(database)] ?? [:]
            var seen = Set<Key>()
            return columns.compactMap { column in
                let key = Key(oid: column.typeOID, modifier: column.typeModifier)
                guard PGTypeNames.builtIns[key] == nil, known[key] == nil, seen.insert(key).inserted else { return nil }
                return key
            }
        }
    }

    /// Names `lookupSQL` read in `database`.
    func store(_ entries: [Key: String], database: String) {
        names.withLock { $0[ScalarName(database), default: [:]].merge(entries) { _, new in new } }
    }

    /// `columns` with every type name known so far in `database`.
    func named(_ columns: [PGColumn], database: String) -> [PGColumn] {
        names.withLock { names in
            let known = names[ScalarName(database)] ?? [:]
            return columns.map { column in
                var named = column
                let key = Key(oid: column.typeOID, modifier: column.typeModifier)
                if named.typeName.isEmpty { named.typeName = PGTypeNames.builtIns[key] ?? known[key] ?? "" }
                return named
            }
        }
    }

    /// The query that names `keys`: every value is a number, written into the statement.
    static func lookupSQL(_ keys: [Key]) -> String {
        let oids = keys.map { String($0.oid) }.joined(separator: ",")
        let modifiers = keys.map { String($0.modifier) }.joined(separator: ",")
        return "SELECT t.o, t.m, pg_catalog.format_type(t.o, t.m) FROM ROWS FROM (pg_catalog.unnest('{\(oids)}'::pg_catalog.oid[]), "
            + "pg_catalog.unnest('{\(modifiers)}'::pg_catalog.int4[])) AS t(o, m)"
    }

    /// Reads `lookupSQL`'s rows.
    static func entries(_ rows: [PGRow]) -> [Key: String] {
        var entries: [Key: String] = [:]
        for row in rows where row.count == 3 {
            guard let oid = row[0].flatMap({ UInt32($0) }), let modifier = row[1].flatMap({ Int32($0) }), let name = row[2] else { continue }
            entries[Key(oid: oid, modifier: modifier)] = name
        }
        return entries
    }

    /// `format_type(oid, -1)` for the built-in types results often hold, as PostgreSQL 12 and later write them.
    static let builtIns: [Key: String] = {
        let names: [UInt32: String] = [
            16: "boolean", 17: "bytea", 18: "\"char\"", 19: "name", 20: "bigint", 21: "smallint", 23: "integer", 24: "regproc",
            25: "text", 26: "oid", 27: "tid", 28: "xid", 29: "cid", 114: "json", 142: "xml", 194: "pg_node_tree", 600: "point",
            601: "lseg", 602: "path", 603: "box", 604: "polygon", 628: "line", 650: "cidr", 700: "real", 701: "double precision",
            705: "unknown", 718: "circle", 774: "macaddr8", 790: "money", 829: "macaddr", 869: "inet", 1033: "aclitem",
            1042: "bpchar", 1043: "character varying", 1082: "date", 1083: "time without time zone",
            1114: "timestamp without time zone", 1184: "timestamp with time zone", 1186: "interval", 1266: "time with time zone",
            1560: "\"bit\"", 1562: "bit varying", 1700: "numeric", 1790: "refcursor", 2202: "regprocedure", 2203: "regoper",
            2204: "regoperator", 2205: "regclass", 2206: "regtype", 2249: "record", 2275: "cstring", 2278: "void", 2950: "uuid",
            3220: "pg_lsn", 3614: "tsvector", 3615: "tsquery", 3734: "regconfig", 3769: "regdictionary", 3802: "jsonb",
            3904: "int4range", 3906: "numrange", 3908: "tsrange", 3910: "tstzrange", 3912: "daterange", 3926: "int8range",
            4072: "jsonpath", 4089: "regnamespace", 4096: "regrole",
            // Arrays
            143: "xml[]", 199: "json[]", 651: "cidr[]", 791: "money[]", 1000: "boolean[]", 1001: "bytea[]", 1002: "\"char\"[]",
            1003: "name[]", 1005: "smallint[]", 1007: "integer[]", 1009: "text[]", 1014: "bpchar[]", 1015: "character varying[]",
            1016: "bigint[]", 1021: "real[]", 1022: "double precision[]", 1028: "oid[]", 1034: "aclitem[]", 1041: "inet[]",
            1115: "timestamp without time zone[]", 1182: "date[]", 1183: "time without time zone[]",
            1185: "timestamp with time zone[]", 1187: "interval[]", 1231: "numeric[]", 1270: "time with time zone[]",
            2951: "uuid[]", 3807: "jsonb[]",
        ]
        return Dictionary(uniqueKeysWithValues: names.map { (Key(oid: $0.key, modifier: -1), $0.value) })
    }()
}
