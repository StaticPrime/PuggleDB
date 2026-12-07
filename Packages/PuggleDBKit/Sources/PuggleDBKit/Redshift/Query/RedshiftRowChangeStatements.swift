import Foundation

/// How a Redshift table tab finds a row it changes or deletes. Redshift keeps no row identifier, and its PRIMARY KEY and
/// UNIQUE constraints are informational (only NOT NULL is enforced), so whichever way a row is found, the table tab runs
/// every UPDATE and DELETE in a transaction that's rolled back unless each changed exactly one row.
public enum RedshiftRowFinding: Hashable, Sendable {
    /// By the declared primary key's columns, or a unique key's whose columns can't be NULL.
    case key([String])
    /// A table without a key whose columns all compare exactly: by every value the row had when it was read.
    case everyValue
    /// A table without a key with columns whose values can't be compared exactly (SUPER, GEOMETRY, GEOGRAPHY, HLLSKETCH,
    /// VARBYTE or floating point), named here: it takes new rows only.
    case newRowsOnly(inexact: [String])

    /// Type names (as `RedshiftLiterals.baseTypeName` gives them) whose values compare exactly with `=`, by their text.
    static let exactTypeNames: Set<String> = [
        "smallint", "int2", "integer", "int", "int4", "bigint", "int8", "numeric", "decimal", "boolean", "bool", "char", "character", "nchar",
        "bpchar", "varchar", "character varying", "nvarchar", "text", "date", "time", "time without time zone", "timetz", "time with time zone",
        "timestamp", "timestamp without time zone", "timestamptz", "timestamp with time zone",
    ]

    /// Type names whose values don't: SUPER, spatial values, sketches, bytes, and floating point (whose text rounds).
    static let inexactTypeNames: Set<String> = [
        "super", "geometry", "geography", "hllsketch", "varbyte", "varbinary", "binary varying", "real", "float4", "double precision", "float8",
        "float",
    ]

    /// Categories that compare exactly, for a type whose name isn't one of the above.
    static let exactCategories: Set<RelationalValueCategory> = [.integer, .decimal, .boolean, .text, .date, .time, .timestamp, .timestampWithTimeZone,
                                                                .interval]

    /// How the table's rows are found.
    public init(_ table: RelationalTableDetails) {
        let identity = table.rowIdentity
        if !identity.isEmpty {
            self = .key(identity)
            return
        }
        let inexact = table.columns.sorted { $0.position < $1.position }.filter { !Self.comparesExactly($0.type) }.map(\.name)
        self = inexact.isEmpty ? .everyValue : .newRowsOnly(inexact: inexact)
    }

    /// Whether a column's values compare exactly with `=`, so a row can be found by them: integers, decimals, booleans,
    /// characters, dates, times, timestamps and intervals.
    public static func comparesExactly(_ type: RelationalColumnType) -> Bool {
        let name = RedshiftLiterals.baseTypeName(type.name)
        if exactTypeNames.contains(name) || name.hasPrefix("interval") { return true }
        if inexactTypeNames.contains(name) { return false }
        return exactCategories.contains(type.category)
    }

    /// Why rows of the table can be added but not changed or deleted, in a sentence; nil when they can be.
    public func refusal(table name: String, columns: [RelationalColumnInfo] = []) -> String? {
        guard case .newRowsOnly(let inexact) = self else { return nil }
        let named = inexact.map { column in
            guard let type = columns.first(where: { ScalarName.same($0.name, column) })?.type.name, !type.isEmpty else { return "“\(column)”" }
            return "“\(column)” (\(type))"
        }
        let list = named.count <= 1 ? named.joined() : named.dropLast().joined(separator: ", ") + " and " + (named.last ?? "")
        return "“\(name)” has no primary key or unique key to find its rows by, and its "
            + (named.count == 1 ? "column " + list + " holds values that can’t" : "columns " + list + " hold values that can’t")
            + " be compared exactly, so a row can’t be found by its values either: rows can be added here, but not changed or deleted."
    }
}

/// A table tab's row changes written in Redshift's SQL, in the order they run (deletes, updates, inserts), each with its
/// `$n` parameters (or literals in their place, for a preview).
///
/// - Rows are found as `RedshiftRowFinding` says: by the declared key, or for a table without one by every value the row
///   had (`a = $1 AND b IS NULL …`). Redshift doesn't enforce keys, so the caller checks that each UPDATE and DELETE
///   changed exactly one row, and rolls back otherwise.
/// - An UPDATE that leaves the key alone is followed by a SELECT that reads the row back by its key; an INSERT that gives
///   every key column a value by one that reads it back by that key, only while just one row has it (Redshift's INSERT
///   returns no rows, and another row may share an unenforced key). The rows read back show defaults and what Redshift
///   made of the values.
/// - Values are sent as text, untyped, so Redshift reads each as its column's type where it's used; no cast is written, as
///   a cast to a shorter type would cut a value short. A SUPER value goes through `JSON_PARSE`, VARBYTE through
///   `FROM_HEX`, GEOMETRY and GEOGRAPHY through their constructors (hex EWKB or text), and HLLSKETCH is cast, as
///   `RedshiftLiterals.typed` writes them.
/// - An INSERT leaves out the columns left to their defaults and identity columns without a value; with nothing left it's
///   `INSERT … DEFAULT VALUES`.
struct RedshiftRowChangeStatements {
    typealias Statement = (sql: String, parameters: [RelationalParameter])

    let changes: RelationalRowChanges
    let table: RelationalTableDetails
    let literals: Bool
    let dialect: RedshiftDialect

    private var name: String { table.object.ref.name }
    private var target: String { dialect.qualifiedName(table.object.ref) }
    private var finding: RedshiftRowFinding { RedshiftRowFinding(table) }

    func statements() throws -> [Statement] {
        guard !changes.isEmpty else { return [] }
        let finding = finding
        var result: [Statement] = []
        for key in changes.deletes.sorted(by: { Self.order($0) < Self.order($1) }) {
            result.append(try delete(key, finding: finding))
        }
        for (key, edits) in changes.updates.sorted(by: { Self.order($0.key) < Self.order($1.key) }) {
            result += try update(key, edits, finding: finding)
        }
        for (index, row) in changes.inserts.enumerated() {
            result += insert(row, defaults: changes.insertDefaults.indices.contains(index) ? changes.insertDefaults[index] : [], finding: finding)
        }
        return result
    }

    // MARK: Statements

    private func delete(_ key: RelationalRowChanges.RowKey, finding: RedshiftRowFinding) throws -> Statement {
        var writer = Writer(literals: literals)
        let found = try values(finding: key, by: finding)
        return ("DELETE FROM " + target + " WHERE " + writer.condition(found, types: columnType, dialect: dialect), writer.parameters)
    }

    private func update(_ key: RelationalRowChanges.RowKey, _ edits: [ScalarName: String?], finding: RedshiftRowFinding) throws -> [Statement] {
        let sets = ordered(edits)
        guard !sets.isEmpty else { return [] }
        let found = try values(finding: key, by: finding)
        var writer = Writer(literals: literals)
        let assignments = sets.map { dialect.quoteIdentifier($0.name) + " = " + writer.value($0.value, type: columnType($0.name)) }.joined(separator: ", ")
        let sql = "UPDATE " + target + " SET " + assignments + " WHERE " + writer.condition(found, types: columnType, dialect: dialect)
        guard case .key(let columns) = finding, !sets.contains(where: { set in columns.contains { ScalarName.same($0, set.name) } }) else {
            return [(sql, writer.parameters)]
        }
        var reading = Writer(literals: literals)
        let readBack = "SELECT * FROM " + target + " WHERE " + reading.condition(found, types: columnType, dialect: dialect)
        return [(sql, writer.parameters), (readBack, reading.parameters)]
    }

    private func insert(_ row: [ScalarName: String?], defaults: Set<ScalarName>, finding: RedshiftRowFinding) -> [Statement] {
        let values = ordered(row.filter { !defaults.contains($0.key) }).filter { value in
            value.value != nil || info(value.name).map { $0.identity == .none } ?? true
        }
        var writer = Writer(literals: literals)
        var sql = "INSERT INTO " + target
        if values.isEmpty {
            sql += " DEFAULT VALUES"
        } else {
            let list = values.map { dialect.quoteIdentifier($0.name) }.joined(separator: ", ")
            let written = values.map { writer.value($0.value, type: columnType($0.name)) }.joined(separator: ", ")
            sql += " (" + list + ") VALUES (" + written + ")"
        }
        guard case .key(let columns) = finding else { return [(sql, writer.parameters)] }
        let keys = columns.compactMap { column in values.first { ScalarName.same($0.name, column) } }
        guard keys.count == columns.count, keys.allSatisfy({ $0.value != nil }) else { return [(sql, writer.parameters)] }
        var reading = Writer(literals: literals)
        let found = reading.condition(keys, types: columnType, dialect: dialect)
        let alone = reading.condition(keys, types: columnType, dialect: dialect)
        let readBack = "SELECT * FROM " + target + " WHERE " + found + " AND (SELECT COUNT(*) FROM " + target + " WHERE " + alone + ") = 1"
        return [(sql, writer.parameters), (readBack, reading.parameters)]
    }

    // MARK: Columns

    private func info(_ name: String) -> RelationalColumnInfo? {
        table.columns.first { ScalarName.same($0.name, name) }
    }

    private func columnType(_ name: String) -> RelationalColumnType? {
        info(name)?.type
    }

    /// The values to write, in the table's column order, then names it doesn't have.
    private func ordered(_ values: [ScalarName: String?]) -> [(name: String, value: String?)] {
        values.map { (name: $0.key.text, value: $0.value) }.sorted { position($0.name) < position($1.name) }
    }

    private func position(_ name: String) -> (Int, String) {
        (info(name)?.position ?? Int.max, name)
    }

    /// The values a row is found by: its key's, or every value it had.
    private func values(finding key: RelationalRowChanges.RowKey, by finding: RedshiftRowFinding) throws -> [(name: String, value: String?)] {
        switch finding {
        case .key(let columns):
            return try columns.map { column in
                guard let value = key.values[ScalarName(column)] else {
                    throw DatabaseError.invalidWrite(message: "The row’s “\(column)” wasn’t read, so the row can’t be found by it. Nothing was changed.")
                }
                return (name: column, value: value)
            }
        case .everyValue:
            let values = ordered(key.values)
            guard !values.isEmpty else {
                throw DatabaseError.invalidWrite(message: "The row’s values were too long to read whole, so it can’t be found by them. Nothing was changed.")
            }
            return values
        case .newRowsOnly:
            throw DatabaseError.invalidWrite(message: finding.refusal(table: name, columns: table.columns) ?? "")
        }
    }

    /// A row key in a fixed order, so statements come out the same each time.
    private static func order(_ key: RelationalRowChanges.RowKey) -> String {
        key.values.map { $0.key.text + "\u{1}" + ($0.value.map { "v" + $0 } ?? "n") }.sorted().joined(separator: "\u{2}")
    }

    // MARK: Writing values

    /// Values written into a statement: `$n` parameters (sent as text, untyped) collected in order, or
    /// `RedshiftLiterals.typed`'s literals in their place, each converted where its type needs it.
    struct Writer {
        let literals: Bool
        var parameters: [RelationalParameter] = []

        /// A value written into a column.
        mutating func value(_ text: String?, type: RelationalColumnType?) -> String {
            guard let text else { return "NULL" }
            if literals { return RedshiftLiterals.typed(text, typeName: type?.name ?? "", category: type?.category ?? .other) }
            parameters.append(RelationalParameter(value: text))
            return Self.converted("$\(parameters.count)", text: text, type: type)
        }

        /// `a = $1 AND b IS NULL …`: values compared with what's stored.
        mutating func condition(_ values: [(name: String, value: String?)], types: (String) -> RelationalColumnType?, dialect: RedshiftDialect) -> String {
            values.map { column in
                let name = dialect.quoteIdentifier(column.name)
                guard column.value != nil else { return name + " IS NULL" }
                return name + " = " + value(column.value, type: types(column.name))
            }.joined(separator: " AND ")
        }

        /// A parameter as its column takes it: `JSON_PARSE($1)` for SUPER, `FROM_HEX($1)` for VARBYTE, a spatial
        /// constructor for GEOMETRY and GEOGRAPHY (by whether the text is hex EWKB), `$1::hllsketch`; the parameter alone
        /// for every other type, which Redshift converts the text into.
        static func converted(_ placeholder: String, text: String, type: RelationalColumnType?) -> String {
            guard let type else { return placeholder }
            switch RedshiftLiterals.baseTypeName(type.name) {
            case "super": return "JSON_PARSE(" + placeholder + ")"
            case "varbyte", "varbinary", "binary varying": return "FROM_HEX(" + placeholder + ")"
            case "geometry": return (RedshiftLiterals.isHex(text) ? "ST_GeomFromEWKB(" : "ST_GeomFromEWKT(") + placeholder + ")"
            case "geography": return (RedshiftLiterals.isHex(text) ? "ST_GeogFromWKB(" : "ST_GeogFromText(") + placeholder + ")"
            case "hllsketch": return placeholder + "::hllsketch"
            default: return placeholder
            }
        }
    }
}
