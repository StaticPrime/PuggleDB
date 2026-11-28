/// The words SQL knows: keywords, functions, shell constructors and the types CAST converts to. Keywords and
/// functions are matched without regard to case; constructors too, then written in their shell spelling.
enum SQLVocabulary {
    /// Words that can't be a bare name or alias, because they start or join clauses. Quote one to use it as a name:
    /// `"order"`.
    static let reserved: Set<String> = [
        "SELECT", "DISTINCT", "ALL", "FROM", "AS", "WHERE", "AND", "OR", "NOT", "IN", "IS", "NULL", "TRUE", "FALSE", "LIKE",
        "BETWEEN", "JOIN", "INNER", "LEFT", "RIGHT", "FULL", "OUTER", "CROSS", "NATURAL", "ON", "USING", "GROUP", "HAVING",
        "ORDER", "LIMIT", "OFFSET", "FETCH", "CASE", "WHEN", "THEN", "ELSE", "END", "UNION", "INTERSECT", "EXCEPT", "WINDOW",
    ]

    /// Words the editor colors as keywords wherever they appear (but not after a dot, where they're field names).
    static let keywords: Set<String> = reserved.union([
        "BY", "ASC", "DESC", "ESCAPE", "WITH", "INSERT", "UPDATE", "DELETE", "INTO", "VALUES", "EXISTS", "OVER",
    ])

    // MARK: Functions

    /// A function SQL statements can call: its name, how many arguments it takes, and how it's written.
    struct Function: Sendable {
        let name: String
        let arguments: ClosedRange<Int>
        /// How it's called, for completions: "SUBSTRING(text, start, length)".
        let detail: String
        let isAggregate: Bool

        init(_ name: String, _ arguments: ClosedRange<Int>, _ detail: String, aggregate: Bool = false) {
            self.name = name
            self.arguments = arguments
            self.detail = detail
            isAggregate = aggregate
        }
    }

    /// In the order completions offer them: aggregates, then text, numbers, missing values and dates.
    static let functions: [Function] = [
        Function("COUNT", 1...1, "COUNT(*), COUNT(value) or COUNT(DISTINCT value)", aggregate: true),
        Function("SUM", 1...1, "SUM(number)", aggregate: true),
        Function("AVG", 1...1, "AVG(number)", aggregate: true),
        Function("MIN", 1...1, "MIN(value)", aggregate: true),
        Function("MAX", 1...1, "MAX(value)", aggregate: true),
        Function("CONCAT", 1...Int.max, "CONCAT(text, …)"),
        Function("UPPER", 1...1, "UPPER(text)"),
        Function("LOWER", 1...1, "LOWER(text)"),
        Function("SUBSTRING", 2...3, "SUBSTRING(text, start, length)"),
        Function("SUBSTR", 2...3, "SUBSTR(text, start, length)"),
        Function("LENGTH", 1...1, "LENGTH(text)"),
        Function("CHAR_LENGTH", 1...1, "CHAR_LENGTH(text)"),
        Function("CHARACTER_LENGTH", 1...1, "CHARACTER_LENGTH(text)"),
        Function("TRIM", 1...1, "TRIM(text)"),
        Function("LTRIM", 1...1, "LTRIM(text)"),
        Function("RTRIM", 1...1, "RTRIM(text)"),
        Function("ABS", 1...1, "ABS(number)"),
        Function("ROUND", 1...2, "ROUND(number, places)"),
        Function("CEIL", 1...1, "CEIL(number)"),
        Function("CEILING", 1...1, "CEILING(number)"),
        Function("FLOOR", 1...1, "FLOOR(number)"),
        Function("COALESCE", 2...Int.max, "COALESCE(value, otherwise, …)"),
        Function("IFNULL", 2...2, "IFNULL(value, otherwise)"),
        Function("NULLIF", 2...2, "NULLIF(value, other)"),
        Function("YEAR", 1...1, "YEAR(date)"),
        Function("MONTH", 1...1, "MONTH(date)"),
        Function("DAY", 1...1, "DAY(date)"),
        Function("HOUR", 1...1, "HOUR(date)"),
        Function("MINUTE", 1...1, "MINUTE(date)"),
        Function("SECOND", 1...1, "SECOND(date)"),
        Function("NOW", 0...0, "NOW()"),
        Function("DATE", 1...1, "date('2024-03-01') or date('2024-03-01 14:05')"),
        Function("CAST", 1...1, "CAST(value AS INT, BIGINT, DOUBLE, DECIMAL, VARCHAR, DATE or BOOLEAN)"),
        Function("EXTRACT", 1...1, "EXTRACT(YEAR FROM date)"),
    ]

    private static let functionsByName: [String: Function] = Dictionary(uniqueKeysWithValues: functions.map { ($0.name, $0) })

    static func function(named name: String) -> Function? {
        functionsByName[name.uppercased()]
    }

    /// The parts of a date EXTRACT takes, and the date function each is.
    static let datePartFunctions: [String: String] = [
        "YEAR": "YEAR", "MONTH": "MONTH", "DAY": "DAY", "HOUR": "HOUR", "MINUTE": "MINUTE", "SECOND": "SECOND",
    ]

    // MARK: Constructors

    /// The shell constructors a statement can write values with, as completions offer them.
    static let constructors: [(name: String, detail: String)] = [
        ("ObjectId", "ObjectId('66f1c0a2e4b0c9a1d2f3e4a5')"), ("ISODate", "ISODate('2026-09-30T12:00:00Z')"),
        ("NumberInt", "NumberInt(42)"), ("NumberLong", "NumberLong(42)"), ("NumberDecimal", "NumberDecimal('9.99')"),
        ("Decimal128", "Decimal128('9.99')"), ("UUID", "UUID('73ffd264-44b3-4c69-90e8-e7d1dfc035d4')"),
        ("Timestamp", "Timestamp(1727712000, 1)"), ("BinData", "BinData(0, 'AQID')"), ("HexData", "HexData(0, '010203')"),
        ("MinKey", "MinKey()"), ("MaxKey", "MaxKey()"),
    ]

    private static let constructorsByUppercasedName: [String: String] =
        Dictionary(uniqueKeysWithValues: constructors.map { ($0.name.uppercased(), $0.name) })

    /// The shell's spelling of a constructor named in any case: `objectid` is `ObjectId`.
    static func constructor(named name: String) -> String? {
        constructorsByUppercasedName[name.uppercased()]
    }

    // MARK: Types

    /// What CAST converts to: `$convert`'s name for each SQL type.
    static let castTypes: [String: String] = [
        "INT": "int", "INTEGER": "int", "BIGINT": "long", "DOUBLE": "double", "FLOAT": "double", "REAL": "double",
        "DECIMAL": "decimal", "NUMERIC": "decimal", "VARCHAR": "string", "TEXT": "string", "DATE": "date", "TIMESTAMP": "date",
        "BOOLEAN": "bool", "BOOL": "bool", "OBJECTID": "objectId",
    ]

    /// The types completions offer after `CAST(value AS`.
    static let castTypeNames = ["INT", "BIGINT", "DOUBLE", "DECIMAL", "VARCHAR", "TEXT", "DATE", "TIMESTAMP", "BOOLEAN", "OBJECTID"]
}
