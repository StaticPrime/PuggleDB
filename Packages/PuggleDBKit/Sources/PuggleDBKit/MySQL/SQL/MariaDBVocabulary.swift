import Foundation

/// MariaDB’s words beyond MySQL’s, which completions offer and coloring shows on MariaDB sessions: sequences, system
/// versioning, RETURNING, its types and its functions.
enum MariaDBVocabulary {
    /// Its keywords MySQL doesn’t have, in lower case.
    static let keywords: Set<String> = [
        "returning", "sequence", "sequences", "versioning", "system_time", "period", "portion", "overlaps", "history", "nocache", "nocycle",
        "nominvalue", "nomaxvalue", "minvalue", "maxvalue", "increment", "restart", "persistent", "ignored", "notfound", "package",
    ]

    /// What completions offer after CREATE, ALTER and DROP besides MySQL’s, as written.
    static let createKinds: [String] = ["SEQUENCE", "OR REPLACE TABLE", "OR REPLACE SEQUENCE", "OR REPLACE PROCEDURE", "OR REPLACE FUNCTION",
                                        "OR REPLACE TRIGGER", "VECTOR INDEX"]
    static let alterKinds: [String] = ["SEQUENCE"]
    static let dropKinds: [String] = ["SEQUENCE"]

    /// The keywords completions offer inside a statement besides MySQL’s, as written.
    static let expressionKeywords: [String] = [
        "RETURNING", "FOR SYSTEM_TIME AS OF", "FOR SYSTEM_TIME BETWEEN", "FOR SYSTEM_TIME FROM", "FOR SYSTEM_TIME ALL", "FOR PORTION OF",
        "WITH SYSTEM VERSIONING", "WITHOUT SYSTEM VERSIONING", "PERIOD FOR SYSTEM_TIME", "NEXT VALUE FOR", "PREVIOUS VALUE FOR",
    ]

    /// Its types MySQL doesn’t have.
    static let types: [MySQLVocabulary.TypeName] = [
        MySQLVocabulary.TypeName(name: "UUID", detail: "a 128-bit UUID, shown as text"),
        MySQLVocabulary.TypeName(name: "INET4", detail: "an IPv4 address"), MySQLVocabulary.TypeName(name: "INET6", detail: "an IPv6 or IPv4 address"),
        MySQLVocabulary.TypeName(name: "VECTOR", detail: "VECTOR(n): n 4-byte floats (MariaDB 11.7 and later)"),
    ]

    /// Its type names, in lower case.
    static let typeNames: Set<String> = Set(types.map { $0.name.lowercased() })

    /// Its functions MySQL doesn’t have.
    static let functions: [MySQLVocabulary.Function] = [
        .init(name: "NEXTVAL", detail: "NEXTVAL(sequence)"), .init(name: "LASTVAL", detail: "LASTVAL(sequence)"),
        .init(name: "SETVAL", detail: "SETVAL(sequence, value [, is_used [, round]])"),
        .init(name: "VEC_FromText", detail: "VEC_FromText('[1, 2.5]')"), .init(name: "VEC_ToText", detail: "VEC_ToText(vector)"),
        .init(name: "VEC_DISTANCE", detail: "VEC_DISTANCE(v1, v2)"), .init(name: "VEC_DISTANCE_EUCLIDEAN", detail: "VEC_DISTANCE_EUCLIDEAN(v1, v2)"),
        .init(name: "VEC_DISTANCE_COSINE", detail: "VEC_DISTANCE_COSINE(v1, v2)"),
        .init(name: "JSON_EQUALS", detail: "JSON_EQUALS(doc1, doc2)"), .init(name: "JSON_NORMALIZE", detail: "JSON_NORMALIZE(doc)"),
        .init(name: "JSON_COMPACT", detail: "JSON_COMPACT(doc)"), .init(name: "JSON_DETAILED", detail: "JSON_DETAILED(doc [, tab_size])"),
        .init(name: "JSON_LOOSE", detail: "JSON_LOOSE(doc)"), .init(name: "JSON_EXISTS", detail: "JSON_EXISTS(doc, path)"),
        .init(name: "JSON_QUERY", detail: "JSON_QUERY(doc, path)"), .init(name: "SYS_GUID", detail: "SYS_GUID()"),
        .init(name: "NATURAL_SORT_KEY", detail: "NATURAL_SORT_KEY(str)"), .init(name: "SFORMAT", detail: "SFORMAT(format, value, …)"),
        .init(name: "TO_CHAR", detail: "TO_CHAR(expr [, format])"), .init(name: "ADD_MONTHS", detail: "ADD_MONTHS(date, months)"),
        .init(name: "CHR", detail: "CHR(code)"), .init(name: "COLUMN_CREATE", detail: "COLUMN_CREATE(name, value, …)"),
        .init(name: "COLUMN_GET", detail: "COLUMN_GET(blob, name AS type)"), .init(name: "COLUMN_JSON", detail: "COLUMN_JSON(blob)"),
    ]

    /// The functions by name in lower case.
    static let functionsByName: [String: MySQLVocabulary.Function] = Dictionary(functions.map { ($0.name.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
}
