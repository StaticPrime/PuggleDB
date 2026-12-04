#if DEBUG
import Foundation
import PuggleDBKit

/// A made-up PostgreSQL server for the self-test and PostgreSQL windows' screenshots, answered from memory: a few
/// databases, and in `pugshop` (the sample connection's) schemas with tables (one partitioned), views, a materialized
/// view, functions and sequences. It lists its databases and, through `catalog`, what's in them; it runs no SQL.
nonisolated enum SamplePostgres {
    /// A host the sample server refuses, to see a connection fail.
    static let unreachableHost = "unreachable.example"
    /// A host whose sample server also has `twinDatabases`, for the self-test's checks of names written two ways.
    static let twinsHost = "twins.example"
    /// Two databases whose names differ only in how an accent is written (`é` as one scalar, and `e` with U+0301), which
    /// PostgreSQL keeps apart, with different owners so the two can be told apart.
    static let twinDatabases: [PGDatabase] = [
        PGDatabase(name: "puggledb_t_caf\u{E9}", owner: "pug"),
        PGDatabase(name: "puggledb_t_cafe\u{301}", owner: "ann"),
    ]

    static var connector: any PostgresConnector { SamplePostgresConnector() }

    /// The explorer's reads, from the sample's objects.
    static var catalog: PostgresExplorerCatalog {
        PostgresExplorerCatalog(
            schemas: { database, _ in schemas[database] ?? [] },
            relations: { schema, database, _ in relations[database + "." + schema] ?? [] },
            functions: { schema, database, _ in functions[database + "." + schema] ?? [] }
        )
    }

    /// A sample connection to the made-up server.
    static func connection(_ name: String, database: String = "pugshop", color: ConnectionColor = .blue, showsAllDatabases: Bool = true,
                           host: String = "localhost") -> SavedConnection {
        SavedConnection(postgreSQL: PostgresProfile(name: name, color: color, hosts: [PostgresHost(host: host)], database: database,
                                                    showsAllDatabases: showsAllDatabases, username: "pug"))
    }

    static let databases: [PGDatabase] = [
        PGDatabase(name: "analytics", owner: "pug", size: 9_461_760),
        PGDatabase(name: "postgres", owner: "postgres", size: 7_660_035),
        PGDatabase(name: "pugshop", owner: "pug", size: 48_627_712, comment: "The Pug Shop’s orders and customers"),
        PGDatabase(name: "template0", owner: "postgres", isTemplate: true, allowsConnections: false, size: 7_520_771),
        PGDatabase(name: "template1", owner: "postgres", isTemplate: true, size: 7_725_571),
    ]

    private static let schemas: [String: [PGSchema]] = [
        "pugshop": [
            PGSchema(name: "audit", owner: "pug", comment: "Who changed what"),
            PGSchema(name: "information_schema", owner: "postgres", isSystem: true),
            PGSchema(name: "pg_catalog", owner: "postgres", isSystem: true),
            PGSchema(name: "public", owner: "pg_database_owner", comment: "standard public schema"),
        ],
        "analytics": [PGSchema(name: "public", owner: "pg_database_owner")],
        "postgres": [PGSchema(name: "public", owner: "pg_database_owner")],
    ]

    private static func table(_ name: String, _ kind: PGRelationKind = .table, schema: String = "public", database: String = "pugshop",
                              rows: Int64 = -1, size: Int64? = nil, partitionOf: String? = nil) -> PGRelation {
        PGRelation(ref: PGRelationRef(database: database, schema: schema, name: name), kind: kind, owner: "pug", estimatedRows: rows,
                   totalSize: size, partitionOf: partitionOf)
    }

    private static let relations: [String: [PGRelation]] = [
        "pugshop.public": [
            table("active_customers", .view),
            table("customers", rows: 1_204, size: 352_256),
            table("customers_id_seq", .sequence),
            table("events", .partitionedTable, rows: 0),
            table("events_2025", rows: 18_250, size: 2_383_872, partitionOf: "events"),
            table("events_2026", rows: 9_431, size: 1_245_184, partitionOf: "events"),
            table("monthly_revenue", .materializedView, rows: 24, size: 16_384),
            table("order_lines", rows: 15_872, size: 1_744_896),
            table("orders", rows: 5_418, size: 868_352),
            table("orders_id_seq", .sequence),
            table("products", rows: 86, size: 49_152),
        ],
        "pugshop.audit": [table("changes", schema: "audit", rows: 402, size: 81_920)],
        "analytics.public": [
            table("page_views", database: "analytics", rows: 120_448, size: 8_617_984),
            table("sessions", database: "analytics", rows: 30_112, size: 2_154_496),
        ],
    ]

    private static let functions: [String: [PGFunction]] = [
        "pugshop.public": [
            PGFunction(schema: "public", name: "order_total", oid: 16_501, kind: .function, arguments: "order_id integer", result: "numeric",
                       language: "sql", comment: "The order’s lines, added up"),
            PGFunction(schema: "public", name: "refresh_revenue", oid: 16_502, kind: .procedure, arguments: "", result: "", language: "plpgsql"),
        ],
        "pugshop.audit": [
            PGFunction(schema: "audit", name: "log_change", oid: 16_510, kind: .function, arguments: "", result: "trigger", language: "plpgsql"),
        ],
    ]
}

/// Connects to the sample server (after a moment, as a server would), unless the host is `SamplePostgres.unreachableHost`.
nonisolated private struct SamplePostgresConnector: PostgresConnector {
    func test(_ request: PostgresConnectionRequest, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws -> PostgresTestResult {
        let session = try await connect(request)
        return PostgresTestResult(serverVersion: session.serverVersion, tlsVersion: nil, databases: try await session.databases().map(\.name))
    }

    func connect(_ request: PostgresConnectionRequest) async throws -> any PostgresSession {
        try await Task.sleep(for: .milliseconds(80))
        guard request.profile.hosts.first?.host != SamplePostgres.unreachableHost else {
            throw DatabaseError.connection(message: "The server at \(SamplePostgres.unreachableHost) couldn’t be reached.")
        }
        return SamplePostgresSession(profile: request.profile)
    }
}

/// A session on the sample server: it lists the databases, and refuses SQL.
nonisolated private final class SamplePostgresSession: PostgresSession {
    let profile: PostgresProfile
    let serverVersion = PGServerVersion(number: 170_002, text: "17.2 (PuggleDB sample)")
    var user: String { profile.username }

    init(profile: PostgresProfile) {
        self.profile = profile
    }

    func databases() async throws -> [PGDatabase] {
        profile.hosts.first?.host == SamplePostgres.twinsHost ? SamplePostgres.databases + SamplePostgres.twinDatabases : SamplePostgres.databases
    }

    func execute(_ sql: String, parameters: [String?], in database: String, options: PGExecuteOptions) async throws -> [PGResult] {
        throw Self.noSQL
    }

    func withConnection<T: Sendable>(to database: String, _ body: @concurrent @Sendable (any PostgresConnection) async throws -> T) async throws -> T {
        throw Self.noSQL
    }

    func openConnection(to database: String) async throws -> any PostgresConnection {
        throw Self.noSQL
    }

    func disconnect() async {}

    private static var noSQL: DatabaseError { .configuration(message: "The sample PostgreSQL server runs no SQL.") }
}
#endif
