import Foundation
import PuggleDBKit

/// Keeps what the stand-in needs in the MySQL servers behind it: for each cluster a schema of its own,
/// `aurora_standin_<when>_<token>_<cluster>`, with the topology table that stands in for
/// `information_schema.replica_host_status` and the procedures that stand in for `mysql.rds_kill` and its kin. Each
/// stand-in has its own schemas, so stand-ins running at once (parallel test suites) never see each other’s failovers;
/// they’re dropped when the stand-in stops, and ones a crashed run left behind are dropped once they’re six hours old.
/// A schema is made when the stand-in starts, or at the first connection when its server wasn’t reachable then.
actor StandInBackendKeeper {
    private let configuration: AuroraStandInConfiguration
    private var setups: [String: Task<Void, any Error>] = [:]
    /// The schemas made, with the server each is on.
    private var made: [String: AuroraStandInConfiguration.Backend] = [:]

    init(configuration: AuroraStandInConfiguration) {
        self.configuration = configuration
    }

    // MARK: Names

    /// The prefix of every stand-in schema.
    static let prefix = "aurora_standin_"

    /// `aurora_standin_<8 hex: seconds since 1970>_<6 hex: random>_<index>`.
    static func schemaName(madeAt date: Date, token: String, clusterIndex: Int) -> String {
        prefix + String(format: "%08x", UInt32(clamping: Int(date.timeIntervalSince1970))) + "_" + token + "_" + String(clusterIndex)
    }

    /// Six random hex digits, the same for all of a stand-in’s schemas.
    static func randomToken() -> String {
        String(format: "%06x", UInt32.random(in: 0..<0x100_0000))
    }

    /// When a stand-in schema was made, from its name; nil for any other name.
    static func creationDate(of schema: String) -> Date? {
        guard schema.hasPrefix(prefix) else { return nil }
        let parts = schema.dropFirst(prefix.count).split(separator: "_", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 8, parts[1].count == 6, let seconds = UInt32(parts[0], radix: 16), UInt32(parts[1], radix: 16) != nil,
              Int(parts[2]) != nil else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    // MARK: Statements

    /// The session ID a reader shows in the topology table: stable for each instance.
    static func sessionID(of instance: String, in cluster: AuroraStandInConfiguration.Cluster) -> String {
        let index = cluster.instances.firstIndex { $0.identifier == instance } ?? 0
        return String(format: "0c0ffee0-5e55-4d00-8000-%012x", index + 1)
    }

    /// The topology table’s rows for `writer`, as an INSERT-or-REPLACE’s values.
    static func topologyRows(_ cluster: AuroraStandInConfiguration.Cluster, writer: String) -> String {
        cluster.instances.map { instance in
            let isWriter = instance.identifier == writer
            let session = isWriter ? AuroraReplicaStatus.writerSessionID : sessionID(of: instance.identifier, in: cluster)
            return "(\(AuroraQueryRewriter.literal(instance.identifier)), \(AuroraQueryRewriter.literal(session)), \(isWriter ? "4.25" : "2.5"), "
                + "\(isWriter ? "0" : "12.5"), 1)"
        }.joined(separator: ", ")
    }

    /// What makes a cluster’s schema: the topology table and the view that keeps its rows’ timestamps current, the
    /// configuration table, and the procedures.
    static func setUpStatements(schema: String, cluster: AuroraStandInConfiguration.Cluster, writer: String) -> [String] {
        let name = AuroraQueryRewriter.quoted(schema)
        return [
            "CREATE DATABASE \(name) CHARACTER SET utf8mb4",
            """
            CREATE TABLE \(name).`aurora_topology` (SERVER_ID varchar(100) NOT NULL PRIMARY KEY, SESSION_ID varchar(100) NOT NULL, \
            CPU double NOT NULL, REPLICA_LAG_IN_MILLISECONDS double NOT NULL, IS_CURRENT tinyint NOT NULL) \
            COMMENT 'The instances the Aurora stand-in plays for the cluster \(cluster.identifier.replacingOccurrences(of: "'", with: "''"))'
            """,
            "INSERT INTO \(name).`aurora_topology` VALUES \(topologyRows(cluster, writer: writer))",
            """
            CREATE SQL SECURITY DEFINER VIEW \(name).`replica_host_status` AS SELECT SERVER_ID, SESSION_ID, CPU, \
            UTC_TIMESTAMP(6) AS LAST_UPDATE_TIMESTAMP, REPLICA_LAG_IN_MILLISECONDS, IS_CURRENT FROM \(name).`aurora_topology`
            """,
            """
            CREATE TABLE \(name).`rds_configuration` (name varchar(64) NOT NULL PRIMARY KEY, value varchar(64) NULL, \
            description varchar(255) NOT NULL)
            """,
            """
            INSERT INTO \(name).`rds_configuration` VALUES ('binlog retention hours', NULL, \
            'binlog retention hours specifies the duration in hours before binary logs are automatically deleted.')
            """,
            "CREATE PROCEDURE \(name).`rds_kill`(IN thread_id BIGINT UNSIGNED) SQL SECURITY INVOKER KILL CONNECTION thread_id",
            "CREATE PROCEDURE \(name).`rds_kill_query`(IN thread_id BIGINT UNSIGNED) SQL SECURITY INVOKER KILL QUERY thread_id",
            "CREATE PROCEDURE \(name).`rds_show_configuration`() SQL SECURITY DEFINER SELECT name, value, description FROM \(name).`rds_configuration` ORDER BY name",
            """
            CREATE PROCEDURE \(name).`rds_set_configuration`(IN config_name VARCHAR(64), IN config_value INT) SQL SECURITY DEFINER
            BEGIN
              IF config_name <> 'binlog retention hours' THEN
                SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Invalid configuration name';
              END IF;
              IF config_value IS NOT NULL AND (config_value < 1 OR config_value > 2160) THEN
                SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'binlog retention hours must be between 1 and 2160';
              END IF;
              UPDATE \(name).`rds_configuration` SET value = config_value WHERE name = config_name;
            END
            """,
        ]
    }

    // MARK: Work

    /// Makes the cluster’s schema unless it’s made already, waiting for a setup in progress. Throws a sentence when
    /// the cluster’s MySQL server can’t be reached or refuses.
    func ensure(_ cluster: AuroraStandInConfiguration.Cluster, schema: String, writer: @escaping @Sendable () -> String) async throws {
        if made[schema] != nil { return }
        if let setup = setups[schema] {
            try await setup.value
            return
        }
        let backend = configuration.backend(for: cluster)
        let setup = Task {
            let client = try await Self.connect(backend)
            defer { client.close() }
            try await Self.sweep(client)
            for statement in Self.setUpStatements(schema: schema, cluster: cluster, writer: writer()) {
                try await client.run(statement)
            }
        }
        setups[schema] = setup
        do {
            try await setup.value
            made[schema] = backend
            setups[schema] = nil
        } catch {
            setups[schema] = nil
            throw StandInBackendError(message: "The Aurora stand-in couldn’t set up its schema on the MySQL server at \(backend.host):\(backend.port): \(error)")
        }
    }

    /// Writes the cluster’s roles into its topology table, when the schema is made.
    func updateTopology(_ cluster: AuroraStandInConfiguration.Cluster, schema: String, writer: String) async {
        guard let backend = made[schema], let client = try? await Self.connect(backend) else { return }
        try? await client.run("REPLACE INTO \(AuroraQueryRewriter.quoted(schema)).`aurora_topology` VALUES \(Self.topologyRows(cluster, writer: writer))")
        client.close()
    }

    /// Drops every schema this stand-in made.
    func dropAll() async {
        for task in setups.values { _ = try? await task.value }
        for (backend, schemas) in Dictionary(grouping: made.keys, by: { made[$0] ?? configuration.backend }) {
            guard let client = try? await Self.connect(backend) else { continue }
            for schema in schemas {
                try? await client.run("DROP DATABASE IF EXISTS \(AuroraQueryRewriter.quoted(schema))")
                made[schema] = nil
            }
            client.close()
        }
    }

    /// Signs in to a backend as its admin account, over TLS when it offers it.
    static func connect(_ backend: AuroraStandInConfiguration.Backend) async throws -> StandInMySQLClient {
        let client = try await StandInMySQLClient.open(host: backend.host, port: backend.port, tls: StandInFraming.Verification.none, timeout: 10)
        do {
            try await client.signInOrThrow(.init(user: backend.adminUser, password: backend.adminPassword))
            return client
        } catch {
            client.close()
            throw error
        }
    }

    /// Drops stand-in schemas made more than six hours ago, which a crashed run left behind.
    private static func sweep(_ client: StandInMySQLClient) async throws {
        let rows = try await client.query("SELECT SCHEMA_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME LIKE 'aurora\\_standin\\_%'").first?.rows ?? []
        let cutoff = Date().addingTimeInterval(-6 * 3600)
        for row in rows {
            guard let name = row.first ?? nil, let made = creationDate(of: name), made < cutoff else { continue }
            try? await client.run("DROP DATABASE IF EXISTS \(AuroraQueryRewriter.quoted(name))")
        }
    }
}

/// Why the stand-in couldn’t work with one of the MySQL servers behind it, in a sentence.
struct StandInBackendError: Error, LocalizedError, CustomStringConvertible, Sendable {
    var message: String

    var errorDescription: String? { message }
    var description: String { message }
}
