import Foundation

/// What PostgreSQL's transfers take from the rest of PuggleDBKit: the catalog's reading, the DDL writer and a table
/// tab's SQL, as functions that default to `PostgresCatalog`, `PostgresDDL` and `PGTableQuery`, so a test can stand in
/// for them.
struct PGTransferServices: Sendable {
    var columns: @Sendable (PGRelationRef, any PostgresSession) async throws -> [PGColumnInfo]
    var details: @Sendable (PGRelationRef, any PostgresSession) async throws -> PGTableDetails
    var definition: @Sendable (PGObjectRef, any PostgresSession) async throws -> String
    var schemas: @Sendable (_ database: String, any PostgresSession) async throws -> [PGSchema]
    var relations: @Sendable (_ schema: String, _ database: String, any PostgresSession) async throws -> [PGRelation]
    var functions: @Sendable (_ schema: String, _ database: String, any PostgresSession) async throws -> [PGFunction]
    var types: @Sendable (_ schema: String, _ database: String, any PostgresSession) async throws -> [PGUserType]
    var extensions: @Sendable (_ database: String, any PostgresSession) async throws -> [PGExtension]
    var selectSQL: @Sendable (PGTableQuery) -> String
    var countSQL: @Sendable (PGTableQuery) -> String

    static let standard = PGTransferServices(
        columns: { try await PostgresCatalog.columns(of: $0, session: $1) },
        details: { try await PostgresCatalog.details(of: $0, session: $1) },
        definition: { try await PostgresDDL.definition(of: $0, session: $1) },
        schemas: { try await PostgresCatalog.schemas(in: $0, session: $1) },
        relations: { try await PostgresCatalog.relations(in: $0, database: $1, session: $2) },
        functions: { try await PostgresCatalog.functions(in: $0, database: $1, session: $2) },
        types: { try await PostgresCatalog.types(in: $0, database: $1, session: $2) },
        extensions: { try await PostgresCatalog.extensions(in: $0, session: $1) },
        selectSQL: { $0.selectSQL },
        countSQL: { $0.countSQL }
    )
}

/// Thrown from inside a stream's or a copy's callback to end it early when the job is asked to stop; caught by the job,
/// which reports the stop.
struct PGTransferStopped: Error {}

/// Names as transfers write them.
enum PGTransferNames {
    /// `schema.name`, each part quoted when it must be.
    static func qualified(_ schema: String, _ name: String) -> String {
        PostgresSQL.quoteIdentifier(schema) + "." + PostgresSQL.quoteIdentifier(name)
    }

    /// "shop.public.orders": a relation with its database, as summaries and reports name it.
    static func withDatabase(_ ref: PGRelationRef) -> String {
        PostgresSQL.quoteIdentifier(ref.database) + "." + ref.qualifiedName
    }

    /// A column list: `(id, "Order Date", total)`.
    static func columnList(_ names: [String]) -> String {
        "(" + names.map(PostgresSQL.quoteIdentifier).joined(separator: ", ") + ")"
    }

    /// File names for relations in a folder, `schema.table` (with the database first for a relation of the same name
    /// in several databases), each made unique as a Mac's disk compares names: `_2`, `_3`… for a clash.
    static func fileNames(_ items: [(ref: PGRelationRef?, name: String)]) -> [String] {
        let plain = items.map { item in item.ref.map { $0.schema + "." + $0.name } ?? item.name }
        var used = Set<String>()
        return items.enumerated().map { index, item in
            let repeated = plain.filter { $0 == plain[index] }.count > 1
            let base = repeated ? item.ref.map { $0.database + "." + $0.schema + "." + $0.name } ?? plain[index] : plain[index]
            let name = TransferFileNames.plainName(base)
            var unique = name
            var suffix = 2
            while !used.insert(TransferFileNames.diskKey(unique)).inserted {
                unique = "\(name)_\(suffix)"
                suffix += 1
            }
            return unique
        }
    }
}

/// What transfers need to know of a type from its OID alone: how a value is written in JSON and in a literal, and
/// the built-in types' names for columns whose name the session didn't look up.
enum PGTypeTraits {
    enum JSONKind {
        /// Written bare when its text is a JSON number (NaN and Infinity are strings).
        case number
        /// `t` and `f` written as true and false.
        case boolean
        /// json and jsonb: the value itself.
        case json
        case text
    }

    static func jsonKind(_ oid: UInt32) -> JSONKind {
        switch oid {
        case PGTypeOID.int2, PGTypeOID.int4, PGTypeOID.int8, PGTypeOID.float4, PGTypeOID.float8, PGTypeOID.numeric, PGTypeOID.oid: .number
        case PGTypeOID.bool: .boolean
        case PGTypeOID.json, PGTypeOID.jsonb: .json
        default: .text
        }
    }

    /// Types whose values are written as plain string literals, with no cast: the target column's type reads them.
    static func isText(_ oid: UInt32) -> Bool {
        [PGTypeOID.text, PGTypeOID.varchar, PGTypeOID.bpchar, PGTypeOID.name, PGTypeOID.char].contains(oid)
    }

    /// `format_type`'s name of a built-in type, nil for one it doesn't know.
    static func builtinName(_ oid: UInt32) -> String? {
        switch oid {
        case PGTypeOID.bool: "boolean"
        case PGTypeOID.bytea: "bytea"
        case PGTypeOID.char: "\"char\""
        case PGTypeOID.name: "name"
        case PGTypeOID.int8: "bigint"
        case PGTypeOID.int2: "smallint"
        case PGTypeOID.int4: "integer"
        case PGTypeOID.text: "text"
        case PGTypeOID.oid: "oid"
        case PGTypeOID.json: "json"
        case PGTypeOID.xml: "xml"
        case PGTypeOID.point: "point"
        case PGTypeOID.float4: "real"
        case PGTypeOID.float8: "double precision"
        case PGTypeOID.money: "money"
        case PGTypeOID.macaddr: "macaddr"
        case PGTypeOID.inet: "inet"
        case PGTypeOID.cidr: "cidr"
        case PGTypeOID.bpchar: "character"
        case PGTypeOID.varchar: "character varying"
        case PGTypeOID.date: "date"
        case PGTypeOID.time: "time without time zone"
        case PGTypeOID.timestamp: "timestamp without time zone"
        case PGTypeOID.timestamptz: "timestamp with time zone"
        case PGTypeOID.interval: "interval"
        case PGTypeOID.timetz: "time with time zone"
        case PGTypeOID.bit: "bit"
        case PGTypeOID.varbit: "bit varying"
        case PGTypeOID.numeric: "numeric"
        case PGTypeOID.uuid: "uuid"
        case PGTypeOID.jsonb: "jsonb"
        case PGTypeOID.tsvector: "tsvector"
        default: nil
        }
    }

    /// Whether `text` is a number as JSON writes one: `-12`, `0.5`, `1e+100`.
    static func isJSONNumber(_ text: String) -> Bool {
        var bytes = text.utf8[...]
        if bytes.first == UInt8(ascii: "-") { bytes = bytes.dropFirst() }
        let whole = bytes.prefix(while: isDigit)
        guard !whole.isEmpty, whole.first != UInt8(ascii: "0") || whole.count == 1 else { return false }
        bytes = bytes.dropFirst(whole.count)
        if bytes.first == UInt8(ascii: ".") {
            let fraction = bytes.dropFirst().prefix(while: isDigit)
            guard !fraction.isEmpty else { return false }
            bytes = bytes.dropFirst(1 + fraction.count)
        }
        if bytes.first == UInt8(ascii: "e") || bytes.first == UInt8(ascii: "E") {
            bytes = bytes.dropFirst()
            if bytes.first == UInt8(ascii: "+") || bytes.first == UInt8(ascii: "-") { bytes = bytes.dropFirst() }
            let exponent = bytes.prefix(while: isDigit)
            guard !exponent.isEmpty else { return false }
            bytes = bytes.dropFirst(exponent.count)
        }
        return bytes.isEmpty
    }

    static func isDigit(_ byte: UInt8) -> Bool { byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9") }
}

/// Values written into SQL statements: what generated INSERTs hold.
enum PGLiterals {
    /// A value for an INSERT: NULL; a number or a boolean bare (`42`, `12.50`, `true`); text as a plain string
    /// literal; anything else as a string literal cast to its type (`'2024-03-01'::date`), so it reads back as the same
    /// value wherever it's run.
    static func value(_ text: String?, oid: UInt32, typeName: String) -> String {
        guard let text else { return "NULL" }
        switch PGTypeTraits.jsonKind(oid) {
        case .number where PGTypeTraits.isJSONNumber(text) && oid != PGTypeOID.oid:
            return text
        case .boolean:
            switch text {
            case "t", "true": return "true"
            case "f", "false": return "false"
            default: break
            }
        default:
            break
        }
        if PGTypeTraits.isText(oid) { return PGValues.literal(text) }
        let name = typeName.isEmpty ? PGTypeTraits.builtinName(oid) ?? "" : typeName
        return PGValues.typedLiteral(text, typeName: name)
    }
}

/// Counts and estimates for progress.
enum PGRowEstimates {
    /// How long a count may take before progress goes without one.
    static let countTimeout = Duration.seconds(2)

    /// The rows a relation holds: the planner's estimate when it's large enough to be worth trusting, otherwise a
    /// count that gives up after `countTimeout`. Nil when neither answers.
    static func rows(of ref: PGRelationRef, session: any PostgresSession) async throws -> Int? {
        do {
            let estimate = try await session.query(
                "SELECT c.reltuples::bigint FROM pg_catalog.pg_class c WHERE c.oid = $1::regclass", parameters: [ref.qualifiedName], in: ref.database
            )
            if let text = estimate.rows.first?.first ?? nil, let value = Int(text), value >= 10_000 { return value }
            return try await count("SELECT count(*) FROM " + ref.qualifiedName, database: ref.database, session: session)
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            return nil
        }
    }

    /// The number a `SELECT count(*)` gives, within `countTimeout`; nil when it fails or takes longer.
    static func count(_ sql: String, database: String, session: any PostgresSession) async throws -> Int? {
        do {
            let result = try await session.execute(sql, parameters: [], in: database, options: PGExecuteOptions(timeout: countTimeout)).last
            return (result?.rows.first?.first ?? nil).flatMap { Int($0) }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            return nil
        }
    }
}

/// Connections of their own for long jobs, closed when the job is done with them.
enum PGConnections {
    static func with<T>(_ session: any PostgresSession, database: String, _ body: (any PostgresConnection) async throws -> T) async throws -> T {
        let connection = try await session.openConnection(to: database)
        do {
            let result = try await body(connection)
            await connection.close()
            return result
        } catch {
            await connection.close()
            throw error
        }
    }

    /// Ends a transaction that's still open after a failure, without letting a second failure hide the first.
    static func rollBack(_ connection: any PostgresConnection) async {
        _ = try? await connection.execute("ROLLBACK", parameters: [])
    }
}

/// Server errors as transfers report them.
enum PGTransferErrors {
    /// The server's message, its detail and hint after it, for an issue.
    static func message(_ error: any Error) -> String {
        if let error = error as? PGError { return error.errorDescription ?? error.message }
        if let error = error as? TransferError { return error.message }
        if let description = (error as? any LocalizedError)?.errorDescription { return description }
        return error.localizedDescription
    }

    /// Whether the job can go on after `error` with its next table or row: the server refused something, which says
    /// nothing of the connection.
    static func isServerRefusal(_ error: any Error) -> Bool {
        error is PGError || error is TransferError
    }

    /// The line a `COPY … FROM STDIN` error names in its context ("COPY orders, line 42, column total: …").
    static func copyLine(_ error: PGError) -> Int? {
        guard let context = error.notice.context, let range = context.range(of: ", line ") else { return nil }
        return Int(context[range.upperBound...].prefix(while: \.isNumber))
    }
}

/// A box for state that a stream's or a copy's callbacks change. The callbacks run one at a time, in order, so the
/// box needs no lock.
final class PGTransferBox<Value>: @unchecked Sendable {
    var value: Value

    init(_ value: Value) {
        self.value = value
    }
}

/// Counts the rows in CSV text as it goes by in chunks, following quotes, so a line break inside a quoted value
/// isn't a row's end.
struct PGCSVRowCounter {
    private var inQuotes = false
    private(set) var rows = 0

    mutating func add(_ data: Data) {
        for byte in data {
            if byte == UInt8(ascii: "\"") {
                inQuotes.toggle()
            } else if byte == UInt8(ascii: "\n"), !inQuotes {
                rows += 1
            }
        }
    }
}
