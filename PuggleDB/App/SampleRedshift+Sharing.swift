#if DEBUG
import Foundation
import os
import PuggleDBKit

/// What the made-up account answers for the Sharing area: external schemas and tables, and datashares on both sides.
///
/// Reads, each a plain SELECT (all columns or some, `column = value` conditions joined by AND, ORDER BY and LIMIT):
/// SVV_EXTERNAL_SCHEMAS, SVV_EXTERNAL_DATABASES, SVV_EXTERNAL_TABLES, SVV_EXTERNAL_COLUMNS and SVV_EXTERNAL_PARTITIONS
/// (whose locations are cut at 128 characters, as Redshift cuts them), SVV_DATASHARES, SVV_DATASHARE_OBJECTS,
/// SVV_DATASHARE_CONSUMERS and pg_user; and `SELECT current_namespace`, SHOW EXTERNAL TABLE (with whole partition
/// locations after PARTITION), SHOW DATASHARES (with LIKE) and DESC DATASHARE. Reading what pricing_share shares sends a
/// WARNING beside the rows, since its producer is paused.
///
/// Changes: CREATE, ALTER and DROP DATASHARE, GRANT and REVOKE USAGE ON DATASHARE, GRANT and REVOKE EXECUTE ON PROCEDURE
/// … DATASHARE, CREATE DATABASE … FROM DATASHARE, CREATE EXTERNAL SCHEMA from every source, DROP SCHEMA of external
/// schemas (with DROP EXTERNAL DATABASE), CREATE EXTERNAL TABLE, and ALTER TABLE and DROP TABLE of external tables. They
/// change one copy of the seed that every session shares (`SharingState`, behind a lock), which `resetSharing()` puts
/// back; a transaction's changes are undone when it rolls back. External tables and schemas, and databases made from
/// datashares, are refused inside a transaction, as Redshift refuses them. A database made from a datashare is kept on
/// its datashare: the session's list of databases stays the seed's.
nonisolated extension SampleRedshiftData {
    // MARK: What a run changes

    /// An external schema as the run has it, in SVV_EXTERNAL_SCHEMAS' words.
    nonisolated struct SharingExternalSchema: Sendable {
        /// The Redshift database it's in.
        let database: String
        let name: String
        let oid: Int
        /// `eskind`: 1 a data catalog, 2 a Hive metastore, 3 PostgreSQL, 4 a Redshift database, 8 MySQL, 9 Kinesis, 10
        /// Amazon MSK or Kafka.
        let kind: Int
        let owner: String
        /// The database in its source (`databasename`).
        let sourceDatabase: String
        /// Its options as `esoptions` keeps them: IAM_ROLE, REGION, URI, PORT, SECRET_ARN…
        let options: [String: String]

        /// Its tables are a data catalog's or a Hive metastore's, which external tables are made in.
        var hasCatalog: Bool { kind == 1 || kind == 2 }
    }

    /// A database in the made-up data catalog (kind 1) or a Hive metastore (kind 2).
    nonisolated struct SharingCatalogDatabase: Sendable {
        let kind: Int
        let name: String
        var location = ""
    }

    /// A column of an external table, with its type as the data catalog keeps it (`varchar(200)`, `int`).
    nonisolated struct SharingExternalColumn: Sendable {
        let name: String
        let type: String
    }

    /// The classes an external table's files are read and written with.
    nonisolated struct SharingFileFormat: Sendable {
        var input: String
        var output: String
        var serde: String

        static let lazySimpleSerDe = "org.apache.hadoop.hive.serde2.lazy.LazySimpleSerDe"
        static let parquet = SharingFileFormat(input: "org.apache.hadoop.hive.ql.io.parquet.MapredParquetInputFormat",
                                               output: "org.apache.hadoop.hive.ql.io.parquet.MapredParquetOutputFormat",
                                               serde: "org.apache.hadoop.hive.ql.io.parquet.serde.ParquetHiveSerDe")

        /// The classes STORED AS's word names, with the SerDe its files are read with when ROW FORMAT names none; nil for a
        /// word it isn't.
        static func named(_ word: String) -> SharingFileFormat? {
            let hive = "org.apache.hadoop.hive.ql.io."
            switch word.uppercased() {
            case "PARQUET": return parquet
            case "ORC": return SharingFileFormat(input: hive + "orc.OrcInputFormat", output: hive + "orc.OrcOutputFormat", serde: hive + "orc.OrcSerde")
            case "TEXTFILE":
                return SharingFileFormat(input: "org.apache.hadoop.mapred.TextInputFormat", output: hive + "HiveIgnoreKeyTextOutputFormat", serde: lazySimpleSerDe)
            case "RCFILE":
                return SharingFileFormat(input: hive + "RCFileInputFormat", output: hive + "RCFileOutputFormat",
                                         serde: "org.apache.hadoop.hive.serde2.columnar.LazyBinaryColumnarSerDe")
            case "SEQUENCEFILE":
                return SharingFileFormat(input: "org.apache.hadoop.mapred.SequenceFileInputFormat", output: hive + "HiveSequenceFileOutputFormat",
                                         serde: lazySimpleSerDe)
            case "AVRO":
                return SharingFileFormat(input: hive + "avro.AvroContainerInputFormat", output: hive + "avro.AvroContainerOutputFormat",
                                         serde: "org.apache.hadoop.hive.serde2.avro.AvroSerDe")
            default: return nil
            }
        }
    }

    /// An external table in a catalog's database: every external schema on that database shows it.
    nonisolated struct SharingExternalTable: Sendable {
        let catalogKind: Int
        let catalogDatabase: String
        let name: String
        var columns: [SharingExternalColumn]
        var partitionKeys: [SharingExternalColumn] = []
        var location: String
        var format: SharingFileFormat
        var serdeParameters: [String: String] = [:]
        /// Its table properties, `EXTERNAL` among them.
        var parameters: [String: String] = ["EXTERNAL": "TRUE"]
        var partitions: [Partition] = []
    }

    /// Something a datashare shares, in SVV_DATASHARE_OBJECTS' words.
    nonisolated struct SharingDatashareObject: Sendable {
        /// "schema", "table", "view", "late binding view", "materialized view", "function" or "procedure".
        let type: String
        /// `schema.name`; a routine's with its arguments' types: `public.with_tax(numeric)`.
        let name: String
        /// A schema's INCLUDENEW: what's made in it from now on is shared too.
        var includesNew = false

        /// The schema it's in, or is.
        var schema: String { type == "schema" ? name : String(name.prefix { $0 != "." }) }
        var isTableLike: Bool { ["table", "view", "late binding view", "materialized view"].contains(type) }
    }

    /// A consumer an outbound datashare is granted to.
    nonisolated struct SharingConsumer: Sendable {
        let account: String
        /// Its namespace; "" for a whole account.
        let namespace: String
        let date: String
    }

    /// A datashare as the run has it.
    nonisolated struct SharingDatashare: Sendable {
        let id: Int
        let name: String
        let isOutbound: Bool
        let owner: String
        /// The database an outbound datashare shares from.
        let sourceDatabase: String
        let producerNamespace: String
        let producerAccount: String
        var objects: [SharingDatashareObject]
        var consumers: [SharingConsumer] = []
        var isPubliclyAccessible = false
        /// The database made here from an inbound datashare.
        var database: String?
        let created: String
    }

    /// The Sharing area's part of the made-up account, as a run has changed it.
    nonisolated struct SharingState: Sendable {
        var schemas: [SharingExternalSchema] = []
        var catalogDatabases: [SharingCatalogDatabase] = []
        var tables: [SharingExternalTable] = []
        var datashares: [SharingDatashare] = []
        /// The last ID handed out, and the minutes since the seed's last change, for what's made next.
        var lastID = 200_000
        var minutes = 0

        /// The seed: SampleRedshiftData's external schemas and tables, and its datashares.
        static var seed: SharingState {
            var state = SharingState()
            for schema in SampleRedshiftData.schemas where schema.type == "external" {
                let oid = state.newID()
                let source = schema.externalDatabase ?? ""
                state.schemas.append(SharingExternalSchema(database: schema.database, name: schema.name, oid: oid, kind: 1, owner: schema.owner,
                                                           sourceDatabase: source, options: schema.iamRole.map { ["IAM_ROLE": $0] } ?? [:]))
                if !state.catalogDatabases.contains(where: { $0.kind == 1 && $0.name == source }) {
                    state.catalogDatabases.append(SharingCatalogDatabase(kind: 1, name: source,
                                                                         location: "s3://" + source.replacingOccurrences(of: "_", with: "-") + "/"))
                }
            }
            for table in SampleRedshiftData.tables where table.kind == .externalTable {
                guard let schema = state.schemas.first(where: { $0.database == table.database && $0.name == table.schema }) else { continue }
                let keys = table.columns.filter { $0.partitionKey > 0 }.sorted { $0.partitionKey < $1.partitionKey }
                state.tables.append(SharingExternalTable(
                    catalogKind: schema.kind, catalogDatabase: schema.sourceDatabase, name: table.name,
                    columns: table.columns.filter { $0.partitionKey == 0 }.map { SharingExternalColumn(name: $0.name, type: SampleRedshiftData.catalogType($0.type)) },
                    partitionKeys: keys.map { SharingExternalColumn(name: $0.name, type: SampleRedshiftData.catalogType($0.type)) },
                    location: table.location ?? "", format: SharingFileFormat.named(table.format ?? "") ?? .parquet, partitions: table.partitions))
            }
            for (index, share) in SampleRedshiftData.datashares.enumerated() {
                let consumers = share.consumers.map { consumer -> SharingConsumer in
                    let words = consumer.split(separator: " ", maxSplits: 1).map(String.init)
                    let value = words.count > 1 ? words[1] : ""
                    return words.first == "account" ? SharingConsumer(account: value, namespace: "", date: "2026-02-10 09:30:00")
                        : SharingConsumer(account: SampleRedshiftData.accountID, namespace: value, date: "2026-02-10 09:30:00")
                }
                let id = state.newID()
                state.datashares.append(SharingDatashare(
                    id: id, name: share.name, isOutbound: share.isOutbound, owner: share.owner, sourceDatabase: share.isOutbound ? "dev" : "",
                    producerNamespace: share.producerNamespace, producerAccount: share.producerAccount,
                    objects: share.objects.map { SharingDatashareObject(type: $0.type, name: $0.name) }, consumers: consumers,
                    isPubliclyAccessible: share.isPubliclyAccessible, database: share.database,
                    created: share.isOutbound ? "2026-02-10 09:00:00" : String(format: "2026-01-%02d 08:00:00", 20 + index)))
            }
            return state
        }

        mutating func newID() -> Int {
            lastID += 1
            return lastID
        }

        /// The time something is made at: a minute after the last thing made.
        mutating func now() -> String {
            minutes += 1
            return String(format: "2026-03-10 %02d:%02d:00", 10 + minutes / 60 % 14, minutes % 60)
        }

        /// The external schema of that name in a Redshift database.
        func externalSchema(_ name: String, in database: String) -> SharingExternalSchema? {
            schemas.first { $0.database == database && $0.name == name }
        }

        /// The tables an external schema shows.
        func tables(of schema: SharingExternalSchema) -> [SharingExternalTable] {
            guard schema.hasCatalog else { return [] }
            return tables.filter { $0.catalogKind == schema.kind && $0.catalogDatabase == schema.sourceDatabase }
        }

        /// Where the table a statement names would be: its external schema and name, with its place in `tables` (nil
        /// when the schema doesn't have it). Nil when the name's schema isn't an external one; a bare name is looked for
        /// in the search path's external schemas.
        func externalTable(_ parts: [String], session: SampleRedshiftSessionState) -> (schema: SharingExternalSchema, name: String, index: Int?)? {
            let candidates: [(schema: String, name: String)]
            switch parts.count {
            case 1: candidates = session.searchPath.map { (schema: $0 == "$user" ? session.user : $0, name: parts[0]) }
            case 2: candidates = [(schema: parts[0], name: parts[1])]
            case 3 where parts[0] == session.database: candidates = [(schema: parts[1], name: parts[2])]
            default: return nil
            }
            for candidate in candidates {
                guard let schema = externalSchema(candidate.schema, in: session.database) else { continue }
                let index = schema.hasCatalog
                    ? tables.firstIndex { $0.catalogKind == schema.kind && $0.catalogDatabase == schema.sourceDatabase && $0.name == candidate.name } : nil
                if index != nil || parts.count > 1 { return (schema, candidate.name, index) }
            }
            return nil
        }

        /// The outbound datashare of that name.
        func outboundIndex(_ name: String) throws -> Int {
            guard let index = datashares.firstIndex(where: { $0.isOutbound && $0.name == name }) else {
                throw SharingFailure(SampleRedshiftData.error("42704", "datashare \"\(name)\" does not exist"))
            }
            return index
        }
    }

    /// Redshift's error for one of the area's statements.
    nonisolated struct SharingFailure: Error {
        let message: RelationalMessage

        init(_ message: RelationalMessage) {
            self.message = message
        }
    }

    /// The sharing state, and what each session's open transaction found before its first change, to put back if it
    /// rolls back.
    private nonisolated struct SharingStore: Sendable {
        var current = SharingState.seed
        var before: [Int32: SharingState] = [:]
    }

    private static let sharingStore = OSAllocatedUnfairLock(initialState: SharingStore())

    /// The Sharing area's part of the account now, for checks.
    static var sharingState: SharingState { sharingStore.withLock { $0.current } }

    /// Puts the seed back, forgetting what earlier checks made, changed and dropped.
    static func resetSharing() {
        sharingStore.withLock { $0 = SharingStore() }
    }

    /// Whether a schema of a database is one of the account's external schemas now. The Sharing area answers DROP SCHEMA
    /// for those, and ALTER TABLE and DROP TABLE for the tables in them, so other areas' answers leave those statements be.
    static func isSharingExternalSchema(_ schema: String, in database: String) -> Bool {
        sharingState.schemas.contains {
            $0.database.caseInsensitiveCompare(database) == .orderedSame && $0.name.caseInsensitiveCompare(schema) == .orderedSame
        }
    }

    /// The inbound datashare whose producer is paused: reading what it shares sends a WARNING beside the rows.
    static let pausedDatashare = "pricing_share"

    /// The WARNING reading `pausedDatashare`'s objects sends.
    static var pausedDatashareWarning: RelationalMessage {
        RelationalMessage(severity: .warning, code: "01000", message: "the producer of datashare \"\(pausedDatashare)\" is paused",
                          detail: "Its objects are listed as they were when it paused.")
    }

    // MARK: Answering

    /// The answer to one of the area's statements; nil for any other. A transaction's end keeps or puts back what it
    /// changed here, and is left to the session's answers.
    static func sharingAnswer(to text: String, upper: String, parameters: [RelationalParameter], state: inout SampleRedshiftSessionState)
        -> [RelationalEvent]? {
        var reader = SharingReader(text)
        guard let first = reader.peekWord() else { return nil }
        do {
            switch first {
            case "COMMIT", "END", "ROLLBACK", "ABORT":
                let keeps = (first == "COMMIT" || first == "END") && state.transactionStatus == .inTransaction
                let processID = state.processID
                sharingStore.withLock { store in
                    if let before = store.before.removeValue(forKey: processID), !keeps { store.current = before }
                }
                return nil
            case "SELECT":
                return try sharingSelect(&reader, parameters: parameters, session: state)
            case "SHOW":
                return try sharingShow(&reader, session: state)
            case "DESC", "DESCRIBE":
                return try describeDatashare(&reader)
            case "CREATE", "ALTER", "DROP", "GRANT", "REVOKE":
                return try sharingChange(&reader, session: state)
            default:
                return nil
            }
        } catch let failure as SharingFailure {
            return [.message(failure.message)]
        } catch {
            return [.message(syntaxError(text))]
        }
    }

    /// Changes the account's sharing state for a statement: the change is made on a copy, kept only when it doesn't
    /// throw, and a transaction's first change keeps what it found, to put back if the transaction rolls back.
    private static func changeSharing(_ session: SampleRedshiftSessionState, _ change: (inout SharingState) throws -> [RelationalEvent]) throws
        -> [RelationalEvent] {
        try sharingStore.withLockUnchecked { store in
            var next = store.current
            let events = try change(&next)
            if session.transactionStatus == .inTransaction, store.before[session.processID] == nil { store.before[session.processID] = store.current }
            store.current = next
            return events
        }
    }

    /// Redshift's error for a statement it runs only outside a transaction block; nil outside one.
    private static func transactionRefusal(_ statement: String, _ session: SampleRedshiftSessionState) -> SharingFailure? {
        session.transactionStatus == .idle ? nil : SharingFailure(error("25001", "\(statement) cannot run inside a transaction block"))
    }

    private static func relationMissing(_ parts: [String]) -> SharingFailure {
        SharingFailure(error("42P01", "relation \"\(parts.joined(separator: "."))\" does not exist"))
    }

    // MARK: Reads

    /// A view's columns and rows, each row by column name; a column a row doesn't have is NULL.
    private nonisolated struct SharingView {
        let columns: [(name: String, type: String)]
        let records: [[String: String]]

        var rows: [RelationalRow] { records.map { record in columns.map { record[$0.name] } } }
    }

    /// `SELECT current_namespace`, or a plain SELECT of one of the area's views; nil for any other.
    private static func sharingSelect(_ reader: inout SharingReader, parameters: [RelationalParameter], session: SampleRedshiftSessionState) throws
        -> [RelationalEvent]? {
        guard reader.take("SELECT") else { return nil }
        if reader.take("CURRENT_NAMESPACE") {
            var label = "current_namespace"
            if reader.take("AS") { label = try reader.expectName() }
            guard reader.atEnd else { return nil }
            return rows([(label, "character varying(64)")], [[namespaceID]])
        }
        var wanted: [String]?
        if !reader.take(symbol: "*") {
            var names: [String] = []
            repeat {
                guard let name = reader.name() else { return nil }
                names.append(name)
            } while reader.take(symbol: ",")
            wanted = names
        }
        guard reader.take("FROM"), var parts = reader.dottedName() else { return nil }
        if parts.count == 2, parts[0] == "pg_catalog" { parts.removeFirst() }
        guard parts.count == 1, let view = sharingView(parts[0], sharing: sharingState, session: session) else { return nil }
        var conditions: [(column: String, value: String?)] = []
        if reader.take("WHERE") {
            repeat {
                guard let column = reader.name() else { return nil }
                if reader.take("IS NULL") {
                    conditions.append((column, nil))
                } else {
                    guard reader.take(symbol: "="), let value = reader.value(parameters) else { return nil }
                    conditions.append((column, value))
                }
            } while reader.take("AND")
        }
        var order: [(column: String, descending: Bool)] = []
        if reader.take("ORDER BY") {
            repeat {
                guard let column = reader.name() else { return nil }
                let descending = reader.take("DESC")
                if !descending { _ = reader.take("ASC") }
                order.append((column, descending))
            } while reader.take(symbol: ",")
        }
        var limit: Int?
        if reader.take("LIMIT") {
            guard let count = reader.word().flatMap({ Int($0) }) else { return nil }
            limit = count
        }
        guard reader.atEnd else { return nil }

        let names = view.columns.map(\.name)
        func position(_ column: String) throws -> Int {
            guard let at = names.firstIndex(of: column) else { throw SharingFailure(error("42703", "column \"\(column)\" does not exist")) }
            return at
        }
        var table = view.rows
        for condition in conditions {
            let at = try position(condition.column)
            table = table.filter { $0[at] == condition.value }
        }
        let keys = try order.map { (at: try position($0.column), descending: $0.descending) }
        if !keys.isEmpty {
            table.sort { lhs, rhs in
                for key in keys {
                    let comparison = compareValues(lhs[key.at], rhs[key.at])
                    if comparison != .orderedSame { return key.descending ? comparison == .orderedDescending : comparison == .orderedAscending }
                }
                return false
            }
        }
        if let limit { table = Array(table.prefix(limit)) }
        let shown = try wanted.map { try $0.map(position) } ?? Array(names.indices)
        var events: [RelationalEvent] = []
        if parts[0] == "svv_datashare_objects", let at = names.firstIndex(of: "share_name"), table.contains(where: { $0[at] == pausedDatashare }) {
            events.append(.message(pausedDatashareWarning))
        }
        return events + rows(shown.map { view.columns[$0] }, table.map { row in shown.map { row[$0] } })
    }

    /// Two values in a sort: numbers as numbers, NULLs last.
    private static func compareValues(_ lhs: String?, _ rhs: String?) -> ComparisonResult {
        guard let lhs else { return rhs == nil ? .orderedSame : .orderedDescending }
        guard let rhs else { return .orderedAscending }
        if let left = Int(lhs), let right = Int(rhs) { return left == right ? .orderedSame : left < right ? .orderedAscending : .orderedDescending }
        return lhs == rhs ? .orderedSame : lhs < rhs ? .orderedAscending : .orderedDescending
    }

    private static let datashareColumns: [(name: String, type: String)] = [
        ("share_name", "character varying(128)"), ("share_id", "integer"), ("share_owner", "integer"), ("source_database", "character varying(128)"),
        ("consumer_database", "character varying(128)"), ("share_type", "character varying(8)"), ("createdate", "timestamp without time zone"),
        ("is_publicaccessible", "boolean"), ("share_acl", "character varying(256)"), ("producer_account", "character varying(16)"),
        ("producer_namespace", "character varying(64)"), ("managed_by", "character varying(64)"),
    ]

    private static let datashareObjectColumns: [(name: String, type: String)] = [
        ("share_type", "character varying(8)"), ("share_name", "character varying(128)"), ("object_type", "character varying(64)"),
        ("object_name", "character varying(512)"), ("producer_account", "character varying(16)"), ("producer_namespace", "character varying(64)"),
        ("include_new", "boolean"),
    ]

    /// One of the area's views as the session would read it; nil for a view that isn't the area's.
    private static func sharingView(_ name: String, sharing: SharingState, session: SampleRedshiftSessionState) -> SharingView? {
        let text = "character varying(128)", long = "character varying(65535)"
        let external = sharing.schemas.filter { $0.database == session.database }
        switch name {
        case "svv_datashares":
            return SharingView(columns: datashareColumns, records: sharing.datashares.map(datashareRecord))
        case "svv_datashare_objects":
            return SharingView(columns: datashareObjectColumns, records: sharing.datashares.flatMap(objectRecords))
        case "svv_datashare_consumers":
            return SharingView(columns: [("share_name", text), ("consumer_account", "character varying(16)"), ("consumer_namespace", "character varying(64)"),
                                         ("share_date", "timestamp without time zone")],
                               records: sharing.datashares.filter(\.isOutbound).flatMap { share in
                                   share.consumers.map { consumer in
                                       var record = ["share_name": share.name, "consumer_account": consumer.account, "share_date": consumer.date]
                                       if !consumer.namespace.isEmpty { record["consumer_namespace"] = consumer.namespace }
                                       return record
                                   }
                               })
        case "pg_user":
            return SharingView(columns: [("usename", "name"), ("usesysid", "integer"), ("usecreatedb", "boolean"), ("usesuper", "boolean"),
                                         ("usecatupd", "boolean"), ("passwd", "character varying(8)"), ("valuntil", "abstime"), ("useconfig", "text[]")],
                               records: users.map { user in
                                   var record = ["usename": user.name, "usesysid": String(user.id), "usecreatedb": user.canCreateDatabases ? "t" : "f",
                                                 "usesuper": user.isSuperuser ? "t" : "f", "usecatupd": "f", "passwd": "********"]
                                   if let expires = user.passwordExpires { record["valuntil"] = expires }
                                   return record
                               })
        case "svv_external_schemas":
            return SharingView(columns: [("esoid", "integer"), ("eskind", "integer"), ("schemaname", text), ("esowner", "integer"),
                                         ("databasename", text), ("esoptions", long)],
                               records: external.map { schema in
                                   var record = ["esoid": String(schema.oid), "eskind": String(schema.kind), "schemaname": schema.name,
                                                 "databasename": schema.sourceDatabase, "esoptions": json(schema.options)]
                                   if let owner = users.first(where: { $0.name == schema.owner }) { record["esowner"] = String(owner.id) }
                                   return record
                               })
        case "svv_external_databases":
            var records: [[String: String]] = []
            for database in sharing.catalogDatabases {
                guard let schema = external.first(where: { $0.kind == database.kind && $0.sourceDatabase == database.name }) else { continue }
                records.append(["eskind": String(database.kind), "esoptions": json(schema.options), "databasename": database.name,
                                "location": database.location, "parameters": "{}"])
            }
            return SharingView(columns: [("eskind", "integer"), ("esoptions", long), ("databasename", text), ("location", long), ("parameters", long)],
                               records: records)
        case "svv_external_tables":
            return SharingView(columns: [("redshift_database_name", text), ("schemaname", text), ("tablename", text), ("tabletype", text),
                                         ("location", long), ("input_format", text), ("output_format", text), ("serialization_lib", text),
                                         ("serde_parameters", text), ("compressed", "integer"), ("parameters", text)],
                               records: external.flatMap { schema in
                                   sharing.tables(of: schema).map { table in
                                       ["redshift_database_name": session.database, "schemaname": schema.name, "tablename": table.name,
                                        "tabletype": "EXTERNAL_TABLE", "location": table.location, "input_format": table.format.input,
                                        "output_format": table.format.output, "serialization_lib": table.format.serde,
                                        "serde_parameters": json(table.serdeParameters), "compressed": "0", "parameters": json(table.parameters)]
                                   }
                               })
        case "svv_external_columns":
            return SharingView(columns: [("redshift_database_name", text), ("schemaname", text), ("tablename", text), ("columnname", text),
                                         ("external_type", text), ("columnnum", "integer"), ("part_key", "integer"), ("is_nullable", text)],
                               records: external.flatMap { schema in
                                   sharing.tables(of: schema).flatMap { table in
                                       let all = table.columns.map { ($0, 0) } + table.partitionKeys.enumerated().map { ($0.element, $0.offset + 1) }
                                       return all.enumerated().map { number, item in
                                           ["redshift_database_name": session.database, "schemaname": schema.name, "tablename": table.name,
                                            "columnname": item.0.name, "external_type": item.0.type, "columnnum": String(number + 1),
                                            "part_key": String(item.1), "is_nullable": "true"]
                                       }
                                   }
                               })
        case "svv_external_partitions":
            return SharingView(columns: [("schemaname", text), ("tablename", text), ("values", text), ("location", text), ("input_format", text),
                                         ("output_format", text), ("serialization_lib", text), ("serde_parameters", text), ("compressed", "integer"),
                                         ("parameters", text)],
                               records: external.flatMap { schema in
                                   sharing.tables(of: schema).flatMap { table in
                                       table.partitions.map { partition in
                                           ["schemaname": schema.name, "tablename": table.name, "values": jsonList(partition.values),
                                            "location": String(partition.location.prefix(RedshiftExternalTables.partitionLocationLimit)),
                                            "input_format": table.format.input, "output_format": table.format.output,
                                            "serialization_lib": table.format.serde, "serde_parameters": json(table.serdeParameters), "compressed": "0",
                                            "parameters": "{}"]
                                       }
                                   }
                               })
        default:
            return nil
        }
    }

    /// A datashare's row in SVV_DATASHARES and SHOW DATASHARES.
    private static func datashareRecord(_ share: SharingDatashare) -> [String: String] {
        var record = ["share_name": share.name, "share_id": String(share.id), "share_type": share.isOutbound ? "OUTBOUND" : "INBOUND",
                      "createdate": share.created, "is_publicaccessible": share.isPubliclyAccessible ? "t" : "f",
                      "producer_account": share.producerAccount, "producer_namespace": share.producerNamespace]
        if share.isOutbound {
            record["share_owner"] = users.first { $0.name == share.owner }.map { String($0.id) }
            record["source_database"] = share.sourceDatabase
        } else {
            record["consumer_database"] = share.database
        }
        return record
    }

    /// A datashare's rows in SVV_DATASHARE_OBJECTS and DESC DATASHARE.
    private static func objectRecords(_ share: SharingDatashare) -> [[String: String]] {
        share.objects.map { object in
            var record = ["share_type": share.isOutbound ? "OUTBOUND" : "INBOUND", "share_name": share.name, "object_type": object.type,
                          "object_name": object.name, "producer_account": share.producerAccount, "producer_namespace": share.producerNamespace]
            if share.isOutbound, object.type == "schema" { record["include_new"] = object.includesNew ? "t" : "f" }
            return record
        }
    }

    /// SHOW DATASHARES (LIKE …) and SHOW EXTERNAL TABLE (… PARTITION); nil for other SHOW statements.
    private static func sharingShow(_ reader: inout SharingReader, session: SampleRedshiftSessionState) throws -> [RelationalEvent]? {
        guard reader.take("SHOW") else { return nil }
        if reader.take("DATASHARES") {
            var pattern: String?
            if reader.take("LIKE") { pattern = try reader.expectLiteral() }
            try reader.expectEnd()
            let columns = datashareColumns.filter { $0.name != "share_id" }
            let shares = sharingState.datashares.filter { share in pattern.map { like(share.name, $0) } ?? true }.sorted { $0.name < $1.name }
            return rows(columns, shares.map { share in
                let record = datashareRecord(share)
                return columns.map { record[$0.name] }
            })
        }
        if reader.take("EXTERNAL TABLE") {
            guard let parts = reader.dottedName() else { throw reader.syntaxError() }
            let withPartitions = reader.take("PARTITION")
            try reader.expectEnd()
            let sharing = sharingState
            guard let found = sharing.externalTable(parts, session: session), let index = found.index else { throw relationMissing(parts) }
            return rows([("Show External Table DDL statement", "character varying(65535)")],
                        [[externalTableDefinition(sharing.tables[index], schema: found.schema.name, withPartitions: withPartitions)]])
        }
        return nil
    }

    /// DESC DATASHARE: an outbound datashare by its name, an inbound one with its producer's namespace (and account).
    private static func describeDatashare(_ reader: inout SharingReader) throws -> [RelationalEvent]? {
        guard reader.take("DESC DATASHARE") || reader.take("DESCRIBE DATASHARE") else { return nil }
        let name = try reader.expectName()
        var account: String?, namespace: String?
        if reader.take("OF") {
            if reader.take("ACCOUNT") { account = try reader.expectLiteral() }
            try reader.expect("NAMESPACE")
            namespace = try reader.expectLiteral()
        }
        try reader.expectEnd()
        let share = sharingState.datashares.first { candidate in
            guard candidate.name == name else { return false }
            guard let namespace else { return candidate.isOutbound }
            return !candidate.isOutbound && sameID(candidate.producerNamespace, namespace) && account.map { $0 == candidate.producerAccount } ?? true
        }
        guard let share else { throw SharingFailure(error("42704", "datashare \"\(name)\" does not exist")) }
        let columns: [(name: String, type: String)] = ["producer_account", "producer_namespace", "share_type", "share_name", "object_type", "object_name",
                                                       "include_new"].compactMap { name in datashareObjectColumns.first { $0.name == name } }
        let warning: [RelationalEvent] = !share.isOutbound && share.name == pausedDatashare ? [.message(pausedDatashareWarning)] : []
        return warning + rows(columns, objectRecords(share).map { record in columns.map { record[$0.name] } })
    }

    /// SHOW EXTERNAL TABLE's text: the table's CREATE EXTERNAL TABLE, then with `withPartitions` an ALTER TABLE … ADD
    /// PARTITION for each partition, with its whole location.
    private static func externalTableDefinition(_ table: SharingExternalTable, schema: String, withPartitions: Bool) -> String {
        let dialect = RedshiftDialect(), literal = RedshiftLiterals.string
        let name = dialect.quoteIdentifier(schema) + "." + dialect.quoteIdentifier(table.name)
        var lines = ["CREATE EXTERNAL TABLE " + name + " ("]
        lines += table.columns.enumerated().map { "\t" + dialect.quoteIdentifier($0.element.name) + " " + $0.element.type + ($0.offset == table.columns.count - 1 ? "" : ",") }
        lines.append(")")
        if !table.partitionKeys.isEmpty {
            lines.append("PARTITIONED BY (" + table.partitionKeys.map { dialect.quoteIdentifier($0.name) + " " + $0.type }.joined(separator: ", ") + ")")
        }
        lines.append("ROW FORMAT SERDE " + literal(table.format.serde))
        if !table.serdeParameters.isEmpty {
            lines.append("WITH SERDEPROPERTIES (" + table.serdeParameters.keys.sorted().map { literal($0) + "=" + literal(table.serdeParameters[$0] ?? "") }.joined(separator: ", ") + ")")
        }
        lines.append("STORED AS INPUTFORMAT " + literal(table.format.input))
        lines.append("OUTPUTFORMAT " + literal(table.format.output))
        lines.append("LOCATION " + literal(table.location))
        let properties = table.parameters.keys.filter { $0 != "EXTERNAL" }.sorted()
        if !properties.isEmpty {
            lines.append("TABLE PROPERTIES (" + properties.map { literal($0) + "=" + literal(table.parameters[$0] ?? "") }.joined(separator: ", ") + ")")
        }
        lines[lines.count - 1] += ";"
        if withPartitions {
            for partition in table.partitions {
                let values = zip(table.partitionKeys, partition.values).map { dialect.quoteIdentifier($0.0.name) + "=" + literal($0.1) }
                lines.append("ALTER TABLE " + name + " ADD IF NOT EXISTS PARTITION (" + values.joined(separator: ", ") + ") LOCATION "
                             + literal(partition.location) + ";")
            }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Changes

    /// One of the area's changes; nil for a statement that isn't the area's (DROP TABLE of a local table, GRANT to a user).
    private static func sharingChange(_ reader: inout SharingReader, session: SampleRedshiftSessionState) throws -> [RelationalEvent]? {
        if reader.take("CREATE DATASHARE") { return try createDatashare(&reader, session: session) }
        if reader.take("ALTER DATASHARE") { return try alterDatashare(&reader, session: session) }
        if reader.take("DROP DATASHARE") { return try dropDatashare(&reader, session: session) }
        if reader.take("GRANT USAGE ON DATASHARE") { return try grantDatashare(&reader, granting: true, session: session) }
        if reader.take("REVOKE USAGE ON DATASHARE") { return try grantDatashare(&reader, granting: false, session: session) }
        if reader.take("GRANT EXECUTE ON PROCEDURE") { return try datashareProcedure(&reader, granting: true, session: session) }
        if reader.take("REVOKE EXECUTE ON PROCEDURE") { return try datashareProcedure(&reader, granting: false, session: session) }
        if reader.take("CREATE DATABASE") { return try createDatabaseFromDatashare(&reader, session: session) }
        if reader.take("CREATE EXTERNAL SCHEMA") { return try createExternalSchema(&reader, session: session) }
        if reader.take("DROP SCHEMA") { return try dropExternalSchemas(&reader, session: session) }
        if reader.take("CREATE EXTERNAL TABLE") { return try createExternalTable(&reader, session: session) }
        if reader.take("ALTER TABLE") { return try alterExternalTable(&reader, session: session) }
        if reader.take("DROP TABLE") { return try dropExternalTables(&reader, session: session) }
        return nil
    }

    // MARK: Datashares

    /// CREATE DATASHARE name [[SET] PUBLICACCESSIBLE [=] TRUE | FALSE] [[SET] MANAGEDBY ADX].
    private static func createDatashare(_ reader: inout SharingReader, session: SampleRedshiftSessionState) throws -> [RelationalEvent] {
        let name = try reader.expectName()
        var publiclyAccessible = false
        while !reader.atEnd {
            _ = reader.take("SET")
            if reader.take("PUBLICACCESSIBLE") {
                _ = reader.take(symbol: "=")
                publiclyAccessible = try reader.expectBoolean()
            } else if reader.take("MANAGEDBY") {
                try reader.expect("ADX")
            } else {
                throw reader.syntaxError()
            }
        }
        return try changeSharing(session) { sharing in
            guard !sharing.datashares.contains(where: { $0.isOutbound && $0.name == name }) else {
                throw SharingFailure(error("42710", "datashare \"\(name)\" already exists"))
            }
            let id = sharing.newID(), created = sharing.now()
            sharing.datashares.append(SharingDatashare(id: id, name: name, isOutbound: true, owner: session.user, sourceDatabase: session.database,
                                                       producerNamespace: namespaceID, producerAccount: accountID, objects: [],
                                                       isPubliclyAccessible: publiclyAccessible, created: created))
            return [done("CREATE DATASHARE")]
        }
    }

    /// What ALTER DATASHARE … ADD or REMOVE names.
    private nonisolated enum SharingItems {
        case schemas([String])
        case tables([[String]])
        case functions([(parts: [String], arguments: [String])])
        case allTables([String])
        case allFunctions([String])
    }

    /// ALTER DATASHARE name ADD | REMOVE what, SET PUBLICACCESSIBLE, or SET INCLUDENEW … FOR SCHEMA.
    private static func alterDatashare(_ reader: inout SharingReader, session: SampleRedshiftSessionState) throws -> [RelationalEvent] {
        let name = try reader.expectName()
        if reader.take("SET") {
            if reader.take("PUBLICACCESSIBLE") {
                _ = reader.take(symbol: "=")
                let isOn = try reader.expectBoolean()
                try reader.expectEnd()
                return try changeSharing(session) { sharing in
                    let index = try sharing.outboundIndex(name)
                    sharing.datashares[index].isPubliclyAccessible = isOn
                    return [done("ALTER DATASHARE")]
                }
            }
            try reader.expect("INCLUDENEW")
            _ = reader.take(symbol: "=")
            let isOn = try reader.expectBoolean()
            try reader.expect("FOR SCHEMA")
            let schema = try reader.expectName()
            try reader.expectEnd()
            return try changeSharing(session) { sharing in
                let index = try sharing.outboundIndex(name)
                guard let at = sharing.datashares[index].objects.firstIndex(where: { $0.type == "schema" && $0.name == schema }) else {
                    throw SharingFailure(error("42704", "schema \"\(schema)\" is not in datashare \"\(name)\""))
                }
                sharing.datashares[index].objects[at].includesNew = isOn
                return [done("ALTER DATASHARE")]
            }
        }
        let adding = reader.take("ADD")
        if !adding { try reader.expect("REMOVE") }
        let items = try datashareItems(&reader)
        try reader.expectEnd()
        return try changeSharing(session) { sharing in
            let index = try sharing.outboundIndex(name)
            let share = sharing.datashares[index]
            guard share.sourceDatabase == session.database else {
                throw SharingFailure(error("0A000", "datashare \"\(name)\" shares from database \"\(share.sourceDatabase)\": connect to it to change what it shares"))
            }
            var objects = share.objects
            for object in try sharedObjects(items, in: session) {
                if adding {
                    guard object.type == "schema" || objects.contains(where: { $0.type == "schema" && $0.name == object.schema }) else {
                        throw SharingFailure(error("42704", "schema \"\(object.schema)\" is not in datashare \"\(name)\""))
                    }
                    if !objects.contains(where: { $0.type == object.type && $0.name == object.name }) { objects.append(object) }
                } else {
                    objects.removeAll { $0.name == object.name && ($0.type == object.type || $0.isTableLike && object.isTableLike) }
                    if object.type == "schema" { objects.removeAll { $0.schema == object.name } }
                }
            }
            sharing.datashares[index].objects = objects
            return [done("ALTER DATASHARE")]
        }
    }

    /// The kind's words after ADD or REMOVE, then the names, separated by commas.
    private static func datashareItems(_ reader: inout SharingReader) throws -> SharingItems {
        func names() throws -> [String] {
            var names: [String] = []
            repeat { names.append(try reader.expectName()) } while reader.take(symbol: ",")
            return names
        }
        if reader.take("SCHEMA") { return .schemas(try names()) }
        if reader.take("ALL TABLES IN SCHEMA") { return .allTables(try names()) }
        if reader.take("ALL FUNCTIONS IN SCHEMA") { return .allFunctions(try names()) }
        if reader.take("TABLE") {
            var tables: [[String]] = []
            repeat {
                guard let parts = reader.dottedName() else { throw reader.syntaxError() }
                tables.append(parts)
            } while reader.take(symbol: ",")
            return .tables(tables)
        }
        try reader.expect("FUNCTION")
        var functions: [(parts: [String], arguments: [String])] = []
        repeat {
            guard let parts = reader.dottedName() else { throw reader.syntaxError() }
            try reader.expect(symbol: "(")
            functions.append((parts, try reader.argumentTypes()))
        } while reader.take(symbol: ",")
        return .functions(functions)
    }

    /// What the items name in the session's database, as a datashare lists it.
    private static func sharedObjects(_ items: SharingItems, in session: SampleRedshiftSessionState) throws -> [SharingDatashareObject] {
        let local = schemas(in: session.database).filter { !$0.isSystem }
        func schema(_ name: String) throws -> String {
            guard local.contains(where: { $0.name == name }) else { throw SharingFailure(error("3F000", "schema \"\(name)\" does not exist")) }
            return name
        }
        func tableObject(_ table: Table) -> SharingDatashareObject {
            let type = switch table.kind {
            case .view: "view"
            case .lateBindingView: "late binding view"
            case .materializedView: "materialized view"
            case .table, .externalTable: "table"
            }
            return SharingDatashareObject(type: type, name: table.schema + "." + table.name)
        }
        let sharable = tables.filter { $0.database == session.database && $0.kind != .externalTable }
        switch items {
        case .schemas(let names):
            return try names.map { SharingDatashareObject(type: "schema", name: try schema($0)) }
        case .tables(let names):
            return try names.map { parts in
                let path = parts.count == 1 ? session.searchPath.map { $0 == "$user" ? session.user : $0 } : [parts[parts.count - 2]]
                guard parts.count <= 2 || parts[0] == session.database,
                      let table = path.lazy.compactMap({ schemaName in sharable.first { $0.schema == schemaName && $0.name == parts[parts.count - 1] } }).first else {
                    throw relationMissing(parts)
                }
                return tableObject(table)
            }
        case .functions(let functions):
            return try functions.map { function in
                let schemaName = function.parts.count >= 2 ? function.parts[function.parts.count - 2] : currentSchema(session) ?? "public"
                let name = function.parts[function.parts.count - 1]
                guard let routine = routines.first(where: { $0.database == session.database && !$0.isProcedure && $0.schema == schemaName
                    && $0.name == name && routineTypes($0) == function.arguments }) else {
                    throw SharingFailure(error("42883", "function \(schemaName).\(name)(\(function.arguments.joined(separator: ", "))) does not exist"))
                }
                return SharingDatashareObject(type: "function", name: routine.schema + "." + routine.name + "(" + routineTypes(routine).joined(separator: ", ") + ")")
            }
        case .allTables(let names):
            return try names.flatMap { name in
                let schemaName = try schema(name)
                return sharable.filter { $0.schema == schemaName }.map(tableObject)
            }
        case .allFunctions(let names):
            return try names.flatMap { name in
                let schemaName = try schema(name)
                return routines.filter { $0.database == session.database && !$0.isProcedure && $0.schema == schemaName }.map {
                    SharingDatashareObject(type: "function", name: $0.schema + "." + $0.name + "(" + routineTypes($0).joined(separator: ", ") + ")")
                }
            }
        }
    }

    /// A routine's arguments' types, without their names, as the made-up account compares them.
    private static func routineTypes(_ routine: Routine) -> [String] {
        routine.arguments.split(separator: ",").map { part in
            let type = argumentType(String(part))
            let multiWord = ["character varying", "double precision", "timestamp without time zone", "timestamp with time zone",
                             "time without time zone", "time with time zone"]
            guard type.contains(" "), !multiWord.contains(type) else { return type }
            return argumentType(type.split(separator: " ").dropFirst().joined(separator: " "))
        }.filter { !$0.isEmpty }
    }

    /// An argument's type as the made-up account compares it: in lower case, single-spaced, without its size, and with
    /// Redshift's own name for a synonym (`int` is `integer`).
    static func argumentType(_ text: String) -> String {
        let base = text.lowercased().prefix { $0 != "(" }.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let synonyms = ["int": "integer", "int4": "integer", "int8": "bigint", "int2": "smallint", "varchar": "character varying",
                        "bool": "boolean", "float8": "double precision", "float": "double precision", "float4": "real", "decimal": "numeric",
                        "char": "character", "bpchar": "character", "timestamp": "timestamp without time zone"]
        return synonyms[base] ?? base
    }

    /// GRANT USAGE ON DATASHARE name TO NAMESPACE '…' | ACCOUNT '…' [VIA DATA CATALOG], and REVOKE … FROM.
    private static func grantDatashare(_ reader: inout SharingReader, granting: Bool, session: SampleRedshiftSessionState) throws -> [RelationalEvent] {
        let name = try reader.expectName()
        try reader.expect(granting ? "TO" : "FROM")
        var account = "", namespace = ""
        if reader.take("NAMESPACE") {
            namespace = try reader.expectLiteral()
        } else {
            try reader.expect("ACCOUNT")
            account = try reader.expectLiteral()
            if granting { _ = reader.take("VIA DATA CATALOG") }
        }
        try reader.expectEnd()
        return try changeSharing(session) { sharing in
            let index = try sharing.outboundIndex(name)
            let consumerAccount = account.isEmpty ? accountID : account
            let matches = { (consumer: SharingConsumer) in consumer.account == consumerAccount && sameID(consumer.namespace, namespace) }
            if granting {
                if !sharing.datashares[index].consumers.contains(where: matches) {
                    let date = sharing.now()
                    sharing.datashares[index].consumers.append(SharingConsumer(account: consumerAccount, namespace: namespace, date: date))
                }
            } else {
                sharing.datashares[index].consumers.removeAll(where: matches)
            }
            return [done(granting ? "GRANT" : "REVOKE")]
        }
    }

    /// GRANT EXECUTE ON PROCEDURE … TO DATASHARE, and REVOKE … FROM DATASHARE; nil for a grant to users or roles.
    private static func datashareProcedure(_ reader: inout SharingReader, granting: Bool, session: SampleRedshiftSessionState) throws -> [RelationalEvent]? {
        guard let parts = reader.dottedName() else { throw reader.syntaxError() }
        try reader.expect(symbol: "(")
        let arguments = try reader.argumentTypes()
        guard reader.take(granting ? "TO DATASHARE" : "FROM DATASHARE") else { return nil }
        let name = try reader.expectName()
        try reader.expectEnd()
        let schemaName = parts.count >= 2 ? parts[parts.count - 2] : currentSchema(session) ?? "public"
        let procedureName = parts[parts.count - 1]
        guard let routine = routines.first(where: { $0.database == session.database && $0.isProcedure && $0.schema == schemaName && $0.name == procedureName
            && routineTypes($0) == arguments }) else {
            throw SharingFailure(error("42883", "procedure \(schemaName).\(procedureName)(\(arguments.joined(separator: ", "))) does not exist"))
        }
        let object = SharingDatashareObject(type: "procedure", name: routine.schema + "." + routine.name + "(" + routineTypes(routine).joined(separator: ", ") + ")")
        return try changeSharing(session) { sharing in
            let index = try sharing.outboundIndex(name)
            if granting {
                guard sharing.datashares[index].objects.contains(where: { $0.type == "schema" && $0.name == routine.schema }) else {
                    throw SharingFailure(error("42704", "schema \"\(routine.schema)\" is not in datashare \"\(name)\""))
                }
                if !sharing.datashares[index].objects.contains(where: { $0.type == "procedure" && $0.name == object.name }) {
                    sharing.datashares[index].objects.append(object)
                }
            } else {
                sharing.datashares[index].objects.removeAll { $0.type == "procedure" && $0.name == object.name }
            }
            return [done(granting ? "GRANT" : "REVOKE")]
        }
    }

    /// DROP DATASHARE [IF EXISTS] name.
    private static func dropDatashare(_ reader: inout SharingReader, session: SampleRedshiftSessionState) throws -> [RelationalEvent] {
        let ifExists = reader.take("IF EXISTS")
        let name = try reader.expectName()
        try reader.expectEnd()
        return try changeSharing(session) { sharing in
            guard let index = sharing.datashares.firstIndex(where: { $0.isOutbound && $0.name == name }) else {
                guard ifExists else { throw SharingFailure(error("42704", "datashare \"\(name)\" does not exist")) }
                return [.message(RelationalMessage(severity: .notice, message: "datashare \"\(name)\" does not exist, skipping")), done("DROP DATASHARE")]
            }
            sharing.datashares.remove(at: index)
            return [done("DROP DATASHARE")]
        }
    }

    /// CREATE DATABASE name [WITH PERMISSIONS] FROM DATASHARE share OF [ACCOUNT '…'] NAMESPACE '…'; nil for another
    /// CREATE DATABASE. A datashare from another account is named with its account.
    private static func createDatabaseFromDatashare(_ reader: inout SharingReader, session: SampleRedshiftSessionState) throws -> [RelationalEvent]? {
        let name = try reader.expectName()
        _ = reader.take("WITH PERMISSIONS")
        guard reader.take("FROM DATASHARE") else { return nil }
        let shareName = try reader.expectName()
        try reader.expect("OF")
        var account: String?
        if reader.take("ACCOUNT") { account = try reader.expectLiteral() }
        try reader.expect("NAMESPACE")
        let namespace = try reader.expectLiteral()
        try reader.expectEnd()
        if let refusal = transactionRefusal("CREATE DATABASE", session) { throw refusal }
        return try changeSharing(session) { sharing in
            guard database(name) == nil, !sharing.datashares.contains(where: { $0.database == name }) else {
                throw SharingFailure(error("42P04", "database \"\(name)\" already exists"))
            }
            guard let index = sharing.datashares.firstIndex(where: { share in
                !share.isOutbound && share.name == shareName && sameID(share.producerNamespace, namespace)
                    && (account ?? accountID) == share.producerAccount
            }) else {
                throw SharingFailure(error("42704", "datashare \"\(shareName)\" of namespace \"\(namespace)\" does not exist"))
            }
            if let made = sharing.datashares[index].database {
                throw SharingFailure(error("42710", "database \"\(made)\" is made from datashare \"\(shareName)\" already"))
            }
            sharing.datashares[index].database = name
            return [done("CREATE DATABASE")]
        }
    }

    // MARK: External schemas

    /// CREATE EXTERNAL SCHEMA's clauses that take a literal after their one word.
    private static let schemaClauses: [String] = ["REGION", "SECRET_ARN", "AUTHENTICATION_ARN", "CLUSTER_ARN", "CATALOG_ID"]

    /// CREATE EXTERNAL SCHEMA [IF NOT EXISTS] name FROM source, then its clauses in any order.
    private static func createExternalSchema(_ reader: inout SharingReader, session: SampleRedshiftSessionState) throws -> [RelationalEvent] {
        let ifNotExists = reader.take("IF NOT EXISTS")
        let name = try reader.expectName()
        try reader.expect("FROM")
        let sources: [(words: String, kind: Int)] = [("DATA CATALOG", 1), ("HIVE METASTORE", 2), ("POSTGRES", 3), ("REDSHIFT", 4), ("MYSQL", 8),
                                                     ("KINESIS", 9), ("MSK", 10), ("KAFKA", 10)]
        guard let kind = sources.first(where: { reader.take($0.words) })?.kind else { throw reader.syntaxError() }
        var options: [String: String] = [:]
        var sourceDatabase = ""
        var createsDatabase = false
        while !reader.atEnd {
            if reader.take("DATABASE") {
                sourceDatabase = try reader.expectLiteral()
                if reader.take("SCHEMA") { options["SCHEMA"] = try reader.expectLiteral() }
            } else if reader.take("CREATE EXTERNAL DATABASE IF NOT EXISTS") {
                createsDatabase = true
            } else if reader.take("IAM_ROLE") {
                if reader.take("DEFAULT") { options["IAM_ROLE"] = "default" } else { options["IAM_ROLE"] = try reader.expectLiteral() }
            } else if reader.take("CATALOG_ROLE") {
                if reader.take("DEFAULT") { options["CATALOG_ROLE"] = "default" } else { options["CATALOG_ROLE"] = try reader.expectLiteral() }
            } else if reader.take("URI") {
                options["URI"] = try reader.expectLiteral()
                if reader.take("PORT") { options["PORT"] = try reader.expectWord() }
            } else if reader.take("AUTHENTICATION") {
                options["AUTHENTICATION"] = try reader.expectWord().lowercased()
            } else if let clause = Self.schemaClauses.first(where: { reader.peekWord() == $0 }) {
                reader.index += 1
                options[clause] = try reader.expectLiteral()
            } else {
                throw reader.syntaxError()
            }
        }
        // What each source can't do without, as Redshift's grammar asks for it.
        if [1, 2, 3, 4, 8].contains(kind), sourceDatabase.isEmpty { throw reader.syntaxError() }
        if [2, 3, 8].contains(kind), options["URI"] == nil { throw reader.syntaxError() }
        if [3, 8].contains(kind), options["SECRET_ARN"] == nil { throw reader.syntaxError() }
        if kind == 1 { sourceDatabase = sourceDatabase.lowercased() }
        // CREATE EXTERNAL SCHEMA runs in a transaction like other DDL (`RedshiftDDLTransactions`).
        return try changeSharing(session) { sharing in
            let taken = schemas(in: session.database).contains { $0.name == name && $0.type != "external" }
                || sharing.externalSchema(name, in: session.database) != nil
            if taken {
                guard ifNotExists else { throw SharingFailure(error("42P06", "schema \"\(name)\" already exists")) }
                return [.message(RelationalMessage(severity: .notice, code: "42P06", message: "schema \"\(name)\" already exists, skipping")),
                        done("CREATE EXTERNAL SCHEMA")]
            }
            var events: [RelationalEvent] = []
            if kind == 1 || kind == 2 {
                if sharing.catalogDatabases.contains(where: { $0.kind == kind && $0.name == sourceDatabase }) {
                    if createsDatabase {
                        events.append(.message(RelationalMessage(severity: .notice, message: "external database \"\(sourceDatabase)\" already exists")))
                    }
                } else if createsDatabase || kind == 2 {
                    sharing.catalogDatabases.append(SharingCatalogDatabase(kind: kind, name: sourceDatabase))
                }
            }
            let oid = sharing.newID()
            sharing.schemas.append(SharingExternalSchema(database: session.database, name: name, oid: oid, kind: kind, owner: session.user,
                                                         sourceDatabase: sourceDatabase, options: options))
            return events + [done("CREATE EXTERNAL SCHEMA")]
        }
    }

    /// DROP SCHEMA [IF EXISTS] names [DROP EXTERNAL DATABASE] [CASCADE | RESTRICT] when every name is an external schema;
    /// nil otherwise. A data catalog's database with tables is dropped only with CASCADE, and a Hive metastore's never.
    private static func dropExternalSchemas(_ reader: inout SharingReader, session: SampleRedshiftSessionState) throws -> [RelationalEvent]? {
        _ = reader.take("IF EXISTS")
        var names: [String] = []
        repeat { names.append(try reader.expectName()) } while reader.take(symbol: ",")
        let dropsDatabase = reader.take("DROP EXTERNAL DATABASE")
        let cascade = reader.take("CASCADE")
        if !cascade { _ = reader.take("RESTRICT") }
        try reader.expectEnd()
        let current = sharingState
        guard names.allSatisfy({ current.externalSchema($0, in: session.database) != nil }) else { return nil }
        return try changeSharing(session) { sharing in
            let dropped = names.compactMap { sharing.externalSchema($0, in: session.database) }
            var events: [RelationalEvent] = []
            if dropsDatabase {
                var databases: Set<String> = []
                for schema in dropped {
                    if schema.kind == 2 {
                        throw SharingFailure(error("0A000", "DROP EXTERNAL DATABASE isn't supported for a Hive metastore's database"))
                    }
                    guard schema.kind == 1, sharing.catalogDatabases.contains(where: { $0.kind == 1 && $0.name == schema.sourceDatabase }) else {
                        events.append(.message(RelationalMessage(severity: .notice,
                                                                 message: "schema \"\(schema.name)\" has no external database to drop")))
                        continue
                    }
                    if !cascade, sharing.tables.contains(where: { $0.catalogKind == 1 && $0.catalogDatabase == schema.sourceDatabase }) {
                        throw SharingFailure(error("2BP01", "cannot drop external database \"\(schema.sourceDatabase)\" because other objects depend on it",
                                                   hint: "Use CASCADE to drop its tables too."))
                    }
                    databases.insert(schema.sourceDatabase)
                }
                sharing.catalogDatabases.removeAll { $0.kind == 1 && databases.contains($0.name) }
                sharing.tables.removeAll { $0.catalogKind == 1 && databases.contains($0.catalogDatabase) }
            }
            sharing.schemas.removeAll { $0.database == session.database && names.contains($0.name) }
            return events + [done("DROP SCHEMA")]
        }
    }

    // MARK: External tables

    /// CREATE EXTERNAL TABLE name (columns) [PARTITIONED BY (columns)] [ROW FORMAT …] STORED AS … LOCATION '…'
    /// [TABLE PROPERTIES (…)], in an external schema of a data catalog or a Hive metastore.
    private static func createExternalTable(_ reader: inout SharingReader, session: SampleRedshiftSessionState) throws -> [RelationalEvent] {
        let ifNotExists = reader.take("IF NOT EXISTS")
        guard let parts = reader.dottedName() else { throw reader.syntaxError() }
        try reader.expect(symbol: "(")
        let columns = try reader.columns()
        var keys: [SharingExternalColumn] = []
        if reader.take("PARTITIONED BY") {
            try reader.expect(symbol: "(")
            keys = try reader.columns()
        }
        var serde: String?
        var serdeParameters: [String: String] = [:]
        if reader.take("ROW FORMAT") {
            if reader.take("DELIMITED") {
                let delimiters = [("FIELDS TERMINATED BY", "field.delim"), ("ESCAPED BY", "escape.delim"), ("COLLECTION ITEMS TERMINATED BY", "collection.delim"),
                                  ("MAP KEYS TERMINATED BY", "mapkey.delim"), ("LINES TERMINATED BY", "line.delim"),
                                  ("NULL DEFINED AS", "serialization.null.format")]
                while let delimiter = delimiters.first(where: { reader.take($0.0) }) {
                    serdeParameters[delimiter.1] = try reader.expectLiteral()
                }
                if let fields = serdeParameters["field.delim"] { serdeParameters["serialization.format"] = fields }
            } else {
                try reader.expect("SERDE")
                serde = try reader.expectLiteral()
                if reader.take("WITH SERDEPROPERTIES") {
                    try reader.expect(symbol: "(")
                    serdeParameters = try reader.properties()
                }
            }
        }
        try reader.expect("STORED AS")
        var format: SharingFileFormat
        if reader.take("INPUTFORMAT") {
            let input = try reader.expectLiteral()
            try reader.expect("OUTPUTFORMAT")
            format = SharingFileFormat(input: input, output: try reader.expectLiteral(), serde: SharingFileFormat.lazySimpleSerDe)
        } else {
            guard let word = reader.peekWord(), let named = SharingFileFormat.named(word) else { throw reader.syntaxError() }
            reader.index += 1
            format = named
        }
        if let serde { format.serde = serde }
        try reader.expect("LOCATION")
        let location = try reader.expectLiteral()
        var parameters = ["EXTERNAL": "TRUE"]
        if reader.take("TABLE PROPERTIES") {
            try reader.expect(symbol: "(")
            parameters.merge(try reader.properties()) { $1 }
        }
        try reader.expectEnd()
        if let refusal = transactionRefusal("CREATE EXTERNAL TABLE", session) { throw refusal }
        return try changeSharing(session) { sharing in
            let names: (schema: String, table: String)
            switch parts.count {
            case 1: names = (currentSchema(session) ?? "public", parts[0])
            case 2: names = (parts[0], parts[1])
            case 3 where parts[0] == session.database: names = (parts[1], parts[2])
            default: throw SharingFailure(error("0A000", "cross-database reference to database \"\(parts[0])\" is not supported"))
            }
            guard let schema = sharing.externalSchema(names.schema, in: session.database) else {
                if schemas(in: session.database).contains(where: { $0.name == names.schema && $0.type != "external" }) {
                    throw SharingFailure(error("0A000", "schema \"\(names.schema)\" is not an external schema"))
                }
                throw SharingFailure(error("3F000", "schema \"\(names.schema)\" does not exist"))
            }
            guard schema.hasCatalog else {
                throw SharingFailure(error("0A000", "external tables are made in a data catalog's or a Hive metastore's external schema"))
            }
            if sharing.tables(of: schema).contains(where: { $0.name == names.table }) {
                guard ifNotExists else { throw SharingFailure(error("42P07", "relation \"\(names.table)\" already exists")) }
                return [.message(RelationalMessage(severity: .notice, code: "42P07", message: "relation \"\(names.table)\" already exists, skipping")),
                        done("CREATE EXTERNAL TABLE")]
            }
            guard location.hasPrefix("s3://") else { throw SharingFailure(error("22023", "\"\(location)\" isn't an Amazon S3 location")) }
            if !sharing.catalogDatabases.contains(where: { $0.kind == schema.kind && $0.name == schema.sourceDatabase }) {
                sharing.catalogDatabases.append(SharingCatalogDatabase(kind: schema.kind, name: schema.sourceDatabase))
            }
            sharing.tables.append(SharingExternalTable(catalogKind: schema.kind, catalogDatabase: schema.sourceDatabase, name: names.table, columns: columns,
                                                       partitionKeys: keys, location: location, format: format, serdeParameters: serdeParameters,
                                                       parameters: parameters))
            return [done("CREATE EXTERNAL TABLE")]
        }
    }

    /// What ALTER TABLE does to an external table.
    private nonisolated enum SharingAlteration {
        case addPartitions(ifNotExists: Bool, [(values: [(column: String, value: String)], location: String)])
        case dropPartition([(column: String, value: String)])
        case setPartitionLocation([(column: String, value: String)], String)
        case setLocation(String)
        case setProperties([String: String])
        case setFileFormat(SharingFileFormat)
    }

    /// ALTER TABLE … ADD [IF NOT EXISTS] PARTITION (…) LOCATION '…' …, DROP PARTITION (…), PARTITION (…) SET LOCATION,
    /// SET LOCATION, SET TABLE PROPERTIES and SET FILE FORMAT of an external table; nil for a table that isn't external.
    private static func alterExternalTable(_ reader: inout SharingReader, session: SampleRedshiftSessionState) throws -> [RelationalEvent]? {
        guard let parts = reader.dottedName(), sharingState.externalTable(parts, session: session) != nil else { return nil }
        let alteration: SharingAlteration
        if reader.take("ADD") {
            let ifNotExists = reader.take("IF NOT EXISTS")
            var partitions: [(values: [(column: String, value: String)], location: String)] = []
            while reader.take("PARTITION") {
                try reader.expect(symbol: "(")
                let values = try reader.partitionValues()
                try reader.expect("LOCATION")
                partitions.append((values, try reader.expectLiteral()))
                _ = reader.take(symbol: ",")
            }
            if partitions.isEmpty { throw reader.syntaxError() }
            alteration = .addPartitions(ifNotExists: ifNotExists, partitions)
        } else if reader.take("DROP PARTITION") {
            try reader.expect(symbol: "(")
            alteration = .dropPartition(try reader.partitionValues())
        } else if reader.take("PARTITION") {
            try reader.expect(symbol: "(")
            let values = try reader.partitionValues()
            try reader.expect("SET LOCATION")
            alteration = .setPartitionLocation(values, try reader.expectLiteral())
        } else {
            try reader.expect("SET")
            if reader.take("LOCATION") {
                alteration = .setLocation(try reader.expectLiteral())
            } else if reader.take("TABLE PROPERTIES") {
                try reader.expect(symbol: "(")
                alteration = .setProperties(try reader.properties())
            } else {
                try reader.expect("FILE FORMAT")
                guard let word = reader.peekWord(), let format = SharingFileFormat.named(word) else { throw reader.syntaxError() }
                reader.index += 1
                alteration = .setFileFormat(format)
            }
        }
        try reader.expectEnd()
        if let refusal = transactionRefusal("ALTER EXTERNAL TABLE", session) { throw refusal }
        return try changeSharing(session) { sharing in
            guard let found = sharing.externalTable(parts, session: session), let index = found.index else { throw relationMissing(parts) }
            let table = sharing.tables[index]
            let tableName = found.schema.name + "." + table.name
            /// A partition's values in the table's partition columns' order.
            func values(_ given: [(column: String, value: String)]) throws -> [String] {
                if table.partitionKeys.isEmpty { throw SharingFailure(error("0A000", "table \"\(tableName)\" isn't partitioned")) }
                if let stray = given.first(where: { item in !table.partitionKeys.contains { $0.name == item.column } }) {
                    throw SharingFailure(error("42703", "column \"\(stray.column)\" isn't a partition column of \"\(tableName)\""))
                }
                return try table.partitionKeys.map { key in
                    guard let item = given.first(where: { $0.column == key.name }) else {
                        throw SharingFailure(error("42601", "partition column \"\(key.name)\" needs a value"))
                    }
                    return item.value
                }
            }
            func described(_ values: [String]) -> String {
                zip(table.partitionKeys, values).map { $0.0.name + "=" + RedshiftLiterals.string($0.1) }.joined(separator: ", ")
            }
            switch alteration {
            case .addPartitions(let ifNotExists, let partitions):
                for partition in partitions {
                    let given = try values(partition.values)
                    if sharing.tables[index].partitions.contains(where: { $0.values == given }) {
                        guard ifNotExists else { throw SharingFailure(error("42710", "partition (\(described(given))) already exists")) }
                        continue
                    }
                    sharing.tables[index].partitions.append(Partition(values: given, location: partition.location))
                }
            case .dropPartition(let given):
                let wanted = try values(given)
                guard let at = sharing.tables[index].partitions.firstIndex(where: { $0.values == wanted }) else {
                    throw SharingFailure(error("42704", "partition (\(described(wanted))) does not exist"))
                }
                sharing.tables[index].partitions.remove(at: at)
            case .setPartitionLocation(let given, let location):
                let wanted = try values(given)
                guard let at = sharing.tables[index].partitions.firstIndex(where: { $0.values == wanted }) else {
                    throw SharingFailure(error("42704", "partition (\(described(wanted))) does not exist"))
                }
                sharing.tables[index].partitions[at] = Partition(values: wanted, location: location)
            case .setLocation(let location):
                sharing.tables[index].location = location
            case .setProperties(let properties):
                sharing.tables[index].parameters.merge(properties) { $1 }
            case .setFileFormat(let format):
                sharing.tables[index].format = format
            }
            return [done("ALTER TABLE")]
        }
    }

    /// DROP TABLE [IF EXISTS] names [CASCADE | RESTRICT] when every name is in an external schema; nil otherwise.
    private static func dropExternalTables(_ reader: inout SharingReader, session: SampleRedshiftSessionState) throws -> [RelationalEvent]? {
        let ifExists = reader.take("IF EXISTS")
        var names: [[String]] = []
        repeat {
            guard let parts = reader.dottedName() else { throw reader.syntaxError() }
            names.append(parts)
        } while reader.take(symbol: ",")
        if !reader.take("CASCADE") { _ = reader.take("RESTRICT") }
        try reader.expectEnd()
        let current = sharingState
        guard names.allSatisfy({ current.externalTable($0, session: session) != nil }) else { return nil }
        if let refusal = transactionRefusal("DROP EXTERNAL TABLE", session) { throw refusal }
        return try changeSharing(session) { sharing in
            var events: [RelationalEvent] = []
            for parts in names {
                guard let found = sharing.externalTable(parts, session: session), let index = found.index else {
                    guard ifExists else { throw relationMissing(parts) }
                    events.append(.message(RelationalMessage(severity: .notice, message: "table \"\(parts.last ?? "")\" does not exist, skipping")))
                    continue
                }
                sharing.tables.remove(at: index)
            }
            return events + [done("DROP TABLE")]
        }
    }

    // MARK: Text

    /// A Redshift type as the data catalog keeps it: `varchar(200)` for `character varying(200)`, `int` for `integer`.
    static func catalogType(_ type: String) -> String {
        let text = type.trimmingCharacters(in: .whitespacesAndNewlines)
        let open = text.firstIndex(of: "(") ?? text.endIndex
        let base = text[..<open].lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let size = text[open...].filter { !$0.isWhitespace }
        let names = ["timestamp without time zone": "timestamp", "character varying": "varchar", "double precision": "double", "character": "char",
                     "bpchar": "char", "numeric": "decimal", "integer": "int", "int4": "int", "int8": "bigint", "int2": "smallint", "float8": "double",
                     "float4": "float", "real": "float", "bool": "boolean"]
        return (names[base] ?? (base.contains("<") ? text.lowercased() : base)) + (base.contains("<") ? "" : size)
    }

    /// Text as a JSON string.
    private static func jsonString(_ text: String) -> String {
        var json = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": json += "\\\""
            case "\\": json += "\\\\"
            case "\n": json += "\\n"
            case "\r": json += "\\r"
            case "\t": json += "\\t"
            default:
                if scalar.value < 0x20 { json += String(format: "\\u%04x", scalar.value) } else { json.unicodeScalars.append(scalar) }
            }
        }
        return json + "\""
    }

    /// A JSON object of texts, its keys in order, as Redshift's views keep options and properties.
    private static func json(_ object: [String: String]) -> String {
        "{" + object.keys.sorted().map { jsonString($0) + ":" + jsonString(object[$0] ?? "") }.joined(separator: ",") + "}"
    }

    /// A JSON list of texts: a partition's values.
    private static func jsonList(_ values: [String]) -> String {
        "[" + values.map(jsonString).joined(separator: ",") + "]"
    }

    /// Whether text matches a LIKE pattern: `%` any run of characters, `_` one, `\` taking the next as it is. Case counts.
    private static func like(_ text: String, _ pattern: String) -> Bool {
        var parts: [(character: Character?, anyRun: Bool)] = []
        var escaped = false
        for character in pattern {
            if escaped {
                parts.append((character, false))
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else {
                parts.append(character == "%" ? (nil, true) : character == "_" ? (nil, false) : (character, false))
            }
        }
        let characters = Array(text)
        var reached: Set<Int> = [0]
        for part in parts {
            var next: Set<Int> = []
            for start in reached {
                if part.anyRun {
                    next.formUnion(start...characters.count)
                } else if start < characters.count, part.character == nil || part.character == characters[start] {
                    next.insert(start + 1)
                }
            }
            reached = next
        }
        return reached.contains(characters.count)
    }

    /// Whether two namespace or account IDs are the same: GUIDs are read in any case.
    private static func sameID(_ lhs: String, _ rhs: String) -> Bool {
        lhs.caseInsensitiveCompare(rhs) == .orderedSame
    }

    // MARK: Reading statements

    /// Reads one of the area's statements a token at a time: words, quoted names, '…' literals (their doubled quotes and
    /// backslash escapes read) and symbols, past comments.
    nonisolated struct SharingReader {
        nonisolated enum Kind {
            case word, name, literal, symbol
        }

        nonisolated struct Token {
            let kind: Kind
            /// A word as written; a quoted name or a literal without its quotes; or the symbol.
            let text: String
            let range: Range<String.Index>
        }

        let source: String
        private(set) var tokens: [Token] = []
        var index = 0

        init(_ text: String) {
            source = text
            var position = text.startIndex
            func isWordCharacter(_ character: Character) -> Bool {
                character.isLetter || character.isNumber || character == "_" || character == "$"
            }
            func following(_ index: String.Index) -> Character? {
                let next = text.index(after: index)
                return next < text.endIndex ? text[next] : nil
            }
            while position < text.endIndex {
                let character = text[position]
                let start = position
                if character.isWhitespace {
                    position = text.index(after: position)
                } else if character == "-", following(position) == "-" {
                    while position < text.endIndex, text[position] != "\n" { position = text.index(after: position) }
                } else if character == "/", following(position) == "*" {
                    position = text.range(of: "*/", range: position..<text.endIndex)?.upperBound ?? text.endIndex
                } else if character == "'" || character == "\"" {
                    position = text.index(after: position)
                    var value = ""
                    while position < text.endIndex {
                        let next = text[position]
                        position = text.index(after: position)
                        if next == character {
                            guard position < text.endIndex, text[position] == character else { break }
                            value.append(character)
                            position = text.index(after: position)
                        } else if next == "\\", character == "'", position < text.endIndex {
                            let escaped = text[position]
                            position = text.index(after: position)
                            switch escaped {
                            case "n": value.append("\n")
                            case "t": value.append("\t")
                            case "r": value.append("\r")
                            default: value.append(escaped)
                            }
                        } else {
                            value.append(next)
                        }
                    }
                    tokens.append(Token(kind: character == "'" ? .literal : .name, text: value, range: start..<position))
                } else if isWordCharacter(character) {
                    while position < text.endIndex, isWordCharacter(text[position]) { position = text.index(after: position) }
                    tokens.append(Token(kind: .word, text: String(text[start..<position]), range: start..<position))
                } else {
                    position = text.index(after: position)
                    tokens.append(Token(kind: .symbol, text: String(character), range: start..<position))
                }
            }
        }

        var atEnd: Bool { index >= tokens.count }
        var current: Token? { index < tokens.count ? tokens[index] : nil }

        /// The word `offset` tokens on, in capitals; nil when that token isn't a word.
        func peekWord(_ offset: Int = 0) -> String? {
            let at = index + offset
            guard at < tokens.count, tokens[at].kind == .word else { return nil }
            return tokens[at].text.uppercased()
        }

        /// Moves past a phrase's words ("IF NOT EXISTS") when they're next, in any case; false, without moving, when they
        /// aren't.
        mutating func take(_ phrase: String) -> Bool {
            let words = phrase.split(separator: " ")
            for (offset, word) in words.enumerated() where peekWord(offset) != String(word) { return false }
            index += words.count
            return true
        }

        mutating func take(symbol: Character) -> Bool {
            guard let token = current, token.kind == .symbol, token.text == String(symbol) else { return false }
            index += 1
            return true
        }

        /// A name, bare or quoted, folded as Redshift folds names; nil when none is next.
        mutating func name() -> String? {
            guard let token = current, token.kind == .word || token.kind == .name else { return nil }
            index += 1
            return RedshiftSharingNames.folded(token.text)
        }

        /// A dotted name's parts: `schema.name`.
        mutating func dottedName() -> [String]? {
            guard let first = name() else { return nil }
            var parts = [first]
            while take(symbol: ".") {
                guard let next = name() else { return nil }
                parts.append(next)
            }
            return parts
        }

        mutating func word() -> String? {
            guard let token = current, token.kind == .word else { return nil }
            index += 1
            return token.text
        }

        /// A value in a condition: a literal, a parameter (`$1`) or a number; nil when none is next.
        mutating func value(_ parameters: [RelationalParameter]) -> String? {
            guard let token = current, token.kind == .literal || token.kind == .word else { return nil }
            index += 1
            if token.kind == .word, token.text.hasPrefix("$"), let number = Int(token.text.dropFirst()) {
                return parameters.indices.contains(number - 1) ? parameters[number - 1].value ?? "\u{0}" : nil
            }
            return token.text
        }

        /// Redshift's syntax error at the token at `at` (the next one when nil), or at the end of the statement.
        func syntaxError(at position: Int? = nil) -> SharingFailure {
            let place = position ?? index
            guard place < tokens.count else { return SharingFailure(SampleRedshiftData.error("42601", "syntax error at end of input")) }
            let token = tokens[place]
            return SharingFailure(SampleRedshiftData.error("42601", "syntax error at or near \"\(source[token.range])\"",
                                                           position: source.distance(from: source.startIndex, to: token.range.lowerBound) + 1))
        }

        mutating func expect(_ phrase: String) throws {
            guard take(phrase) else { throw syntaxError() }
        }

        mutating func expect(symbol: Character) throws {
            guard take(symbol: symbol) else { throw syntaxError() }
        }

        mutating func expectName() throws -> String {
            guard let name = name() else { throw syntaxError() }
            return name
        }

        mutating func expectWord() throws -> String {
            guard let word = word() else { throw syntaxError() }
            return word
        }

        mutating func expectLiteral() throws -> String {
            guard let token = current, token.kind == .literal else { throw syntaxError() }
            index += 1
            return token.text
        }

        mutating func expectBoolean() throws -> Bool {
            switch peekWord() {
            case "TRUE", "ON":
                index += 1
                return true
            case "FALSE", "OFF":
                index += 1
                return false
            default:
                throw syntaxError()
            }
        }

        mutating func expectEnd() throws {
            guard atEnd else { throw syntaxError() }
        }

        /// The text of the tokens in `range`, as written.
        func text(_ range: Range<Int>) -> String {
            guard !range.isEmpty else { return "" }
            return String(source[tokens[range.lowerBound].range.lowerBound..<tokens[range.upperBound - 1].range.upperBound])
        }

        /// A parenthesized list's items, after its "(": each as its tokens' range, split at the commas outside brackets,
        /// up to the matching ")".
        mutating func items() throws -> [Range<Int>] {
            var items: [Range<Int>] = []
            var start = index
            var depth = 0
            while let token = current {
                if token.kind == .symbol {
                    switch token.text {
                    case "(", "<":
                        depth += 1
                    case ">":
                        depth -= 1
                    case ")" where depth == 0:
                        if index > start { items.append(start..<index) }
                        index += 1
                        return items
                    case ")":
                        depth -= 1
                    case "," where depth == 0:
                        items.append(start..<index)
                        start = index + 1
                    default:
                        break
                    }
                }
                index += 1
            }
            throw syntaxError()
        }

        /// Column definitions, after their "(": `name type, …)`, each type as the data catalog keeps it.
        mutating func columns() throws -> [SharingExternalColumn] {
            try items().map { item in
                guard item.count >= 2, tokens[item.lowerBound].kind == .word || tokens[item.lowerBound].kind == .name else { throw syntaxError(at: item.lowerBound) }
                return SharingExternalColumn(name: RedshiftSharingNames.folded(tokens[item.lowerBound].text),
                                             type: SampleRedshiftData.catalogType(text(item.lowerBound + 1..<item.upperBound)))
            }
        }

        /// Properties, after their "(": `'key'='value', …)`.
        mutating func properties() throws -> [String: String] {
            var properties: [String: String] = [:]
            for item in try items() {
                guard item.count == 3, tokens[item.lowerBound].kind == .literal, tokens[item.lowerBound + 1].text == "=",
                      tokens[item.lowerBound + 2].kind == .literal else { throw syntaxError(at: item.lowerBound) }
                properties[tokens[item.lowerBound].text] = tokens[item.lowerBound + 2].text
            }
            return properties
        }

        /// A partition's values, after PARTITION's "(": `column='value', …)`.
        mutating func partitionValues() throws -> [(column: String, value: String)] {
            try items().map { item in
                guard item.count == 3, [.word, .name].contains(tokens[item.lowerBound].kind), tokens[item.lowerBound + 1].text == "=",
                      [.literal, .word].contains(tokens[item.lowerBound + 2].kind) else { throw syntaxError(at: item.lowerBound) }
                return (RedshiftSharingNames.folded(tokens[item.lowerBound].text), tokens[item.lowerBound + 2].text)
            }
        }

        /// A routine's arguments' types, after their "(", as the made-up account compares them.
        mutating func argumentTypes() throws -> [String] {
            try items().map { SampleRedshiftData.argumentType(text($0)) }
        }
    }
}
#endif
