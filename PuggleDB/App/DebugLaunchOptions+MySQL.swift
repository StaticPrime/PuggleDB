#if DEBUG
import AppKit
import PuggleDBKit

/// MySQL's launch options (all `-DBMySQL…`, and `-DBAurora…` for Amazon Aurora's), for the MySQL self-test, the MySQL
/// and Aurora workflow self-tests and screenshots. A MySQL window's sample connection reaches a real server (a test
/// server), or with `-DBMySQLSample waking|unreachable|mariadb|expired` a made-up connector that never connects
/// (`MadeUpMySQLConnector`); the made-up servers (`MadeUpMySQLServer`) are the checks' alone.
///
/// - `-DBWindowKind mysql`: PuggleDB opens with a MySQL window. With `-DBConnect 1` it connects the sample connection
///   (see `sampleMySQLConnection` and `connectSampleMySQL`).
/// - `-DBMySQLPort <port>` (13380, the MySQL 8.0 container), `-DBMySQLUser <user>` (admin), `-DBMySQLPassword <pw>`,
///   `-DBMySQLCA <base64 PEM>` (TLS that verifies the server against that authority; else TLS without checking it).
/// - `-DBMySQLKind mysql|aurora` (aurora, or mysql with `-DBManager mysql-edit`): whether the sample connection is a
///   MySQL or an Amazon Aurora MySQL one.
/// - `-DBManager mysql-new|mysql-edit|mysql-paste`: the Connection Manager on the MySQL editor (`-DBEditorTab
///   server|authentication|tls|ssh|proxy|advanced`, `-DBMySQLString 'mysql://…'` fills it in from a connection string,
///   `-DBTest YES` runs Test Connection); `mysql-edit` edits the sample connection, a MySQL one, in any window.
/// - `-DBManager aurora-new|aurora-edit|aurora-paste`: the Connection Manager on the Aurora editor (`-DBEditorTab
///   cluster|authentication|tls|ssh|proxy|advanced`, `-DBAuroraChooser sample` opens Choose Cluster… on made-up
///   clusters, `-DBTest YES` runs Test Connection).
/// - The Aurora stand-in's endpoints, in debug builds only: `-DBHostMap name=127.0.0.1:port,…` (`NetworkHostOverrides`),
///   `-DBAWSEndpoint http://127.0.0.1:port` (`AWSServiceEndpoints.override`), `-DBAuroraAccessKey`,
///   `-DBAuroraSecretKey`, `-DBAuroraCA <base64 PEM>`; or all of them at once as `-DBAuroraStandIn <base64 JSON>`, the
///   line the stand-in prints (`auroraStandIn`). `-DBAuroraCluster <identifier>` picks the cluster the Aurora workflow
///   connects to (the stand-in's first unless given).
extension DebugLaunchOptions {
    // MARK: The sample connection

    /// The sample MySQL connection's port: 13380 (the MySQL 8.0 live-test container), or `-DBMySQLPort`.
    static var sampleMySQLPort: Int {
        let port = defaults.integer(forKey: "DBMySQLPort")
        return port > 0 ? port : 13_380
    }

    /// Whether the sample library has the sample MySQL connection: for the MySQL self-test, a MySQL window's screenshots
    /// and the MySQL editor's (`-DBManager mysql-edit`). (The main self-test and the workflows make their own.)
    static var usesSampleMySQL: Bool {
        defaults.bool(forKey: "DBSelfTestMySQL") || windowKind?.windowKind == .mySQL || defaults.string(forKey: "DBManager") == "mysql-edit"
    }

    /// The certificate authority `-DBMySQLCA` gives (base64 of its PEM): the live-test containers' test CA.
    static var mySQLTestCA: CACertificate? {
        decodedPEM(rawArgument("DBMySQLCA")).map { CACertificate(fileName: "PuggleDB Test CA.pem", pem: $0) }
    }

    /// The kind of the sample connection: Amazon Aurora MySQL, or MySQL with `-DBMySQLKind mysql` (and, unless
    /// `-DBMySQLKind` says otherwise, with `-DBManager mysql-edit`).
    static var sampleMySQLKind: DatabaseKind {
        let kind = defaults.string(forKey: "DBMySQLKind")?.lowercased() ?? (defaults.string(forKey: "DBManager") == "mysql-edit" ? "mysql" : "aurora")
        return kind == "mysql" ? .mySQL : .auroraMySQL
    }

    /// The sample connection: "Pug Shop (Aurora MySQL)" at 127.0.0.1:`sampleMySQLPort` (or "Pug Shop (MySQL)" with
    /// `-DBMySQLKind mysql`), signing in as `-DBMySQLUser` (admin) with a password, the host as typed (no AWS keys); TLS
    /// verifying the server against `-DBMySQLCA` when it's given, else TLS without checking the certificate (every test
    /// server takes TLS; the Aurora-like MySQL 8.4's requires it). `-DBMySQLEnvironment production|development` and
    /// `-DBMySQLReadOnly YES` change it.
    static var sampleMySQLConnection: SavedConnection {
        let user = defaults.string(forKey: "DBMySQLUser").flatMap { $0.isEmpty ? nil : $0 } ?? "admin"
        let kind = sampleMySQLKind
        var profile = MySQLProfile(id: MySQLProfile.ID(UUID()), name: kind == .mySQL ? "Pug Shop (MySQL)" : "Pug Shop (Aurora MySQL)", color: .teal,
                                   kind: kind, host: "127.0.0.1", port: sampleMySQLPort, authentication: .password(user: user), tlsMode: .required)
        if let ca = mySQLTestCA {
            profile.tlsMode = .verifyIdentity
            profile.certificateAuthorities = .custom(ca)
        }
        if let environment = defaults.string(forKey: "DBMySQLEnvironment").flatMap({ MySQLEnvironment(rawValue: $0.lowercased()) }) {
            profile.environment = environment
        }
        if defaults.bool(forKey: "DBMySQLReadOnly") { profile.isReadOnly = true }
        return SavedConnection(mySQL: profile)
    }

    /// `-DBMySQLSample waking|unreachable|mariadb|expired`: the sample connection (and the MySQL editor's Test Connection)
    /// goes through a made-up connector instead of PuggleDB's MySQL client, one that waits for a paused serverless
    /// instance forever, can't reach the server, refuses it as MariaDB after its greeting, or is told that the account's
    /// password has expired.
    static var madeUpMySQLConnector: MadeUpMySQLConnector? {
        defaults.string(forKey: "DBMySQLSample").flatMap { MadeUpMySQLConnector.Behavior(rawValue: $0.lowercased()) }.map(MadeUpMySQLConnector.init)
    }

    /// Base64 text decoded as UTF-8 (a PEM, a JSON line); nil when it isn't base64 of text.
    static func decodedPEM(_ base64: String?) -> String? {
        guard let base64, let data = Data(base64Encoded: base64.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: The Aurora stand-in

    /// What the Aurora stand-in printed when it started (its `AuroraStandInEndpoints`, which the app doesn't link): the
    /// endpoint names it plays and their local ports, its fake AWS endpoint, its CA and its test keys.
    nonisolated struct AuroraStandInLine: Decodable {
        var hostMap: [String: Int]
        var awsEndpoint: URL
        var caPEM: String
        var accessKeyID: String
        var secretAccessKey: String
        var clusterIdentifiers: [String]

        private enum CodingKeys: String, CodingKey {
            case hostMap, awsEndpoint, caPEM, accessKeyID, secretAccessKey, clusterIdentifiers
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            hostMap = try container.decode([String: Int].self, forKey: .hostMap)
            awsEndpoint = try container.decode(URL.self, forKey: .awsEndpoint)
            caPEM = try container.decodeIfPresent(String.self, forKey: .caPEM) ?? ""
            accessKeyID = try container.decodeIfPresent(String.self, forKey: .accessKeyID) ?? ""
            secretAccessKey = try container.decodeIfPresent(String.self, forKey: .secretAccessKey) ?? ""
            clusterIdentifiers = try container.decodeIfPresent([String].self, forKey: .clusterIdentifiers) ?? []
        }
    }

    /// `-DBAuroraStandIn`: the stand-in's line, base64-encoded.
    static var auroraStandIn: AuroraStandInLine? {
        decodedPEM(rawArgument("DBAuroraStandIn")).flatMap { try? JSONDecoder().decode(AuroraStandInLine.self, from: Data($0.utf8)) }
    }

    /// The endpoint names to send to local ports: `-DBAuroraStandIn`'s, else `-DBHostMap name=host:port,…`.
    static var auroraHostMap: [String: (host: String, port: Int)]? {
        if let line = auroraStandIn { return line.hostMap.mapValues { ("127.0.0.1", $0) } }
        guard let text = rawArgument("DBHostMap") else { return nil }
        var map: [String: (host: String, port: Int)] = [:]
        for entry in text.split(separator: ",") {
            let parts = entry.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, let colon = parts[1].lastIndex(of: ":"), let port = Int(parts[1][parts[1].index(after: colon)...]) else { continue }
            map[parts[0]] = (String(parts[1][..<colon]), port)
        }
        return map
    }

    /// The fake AWS endpoint: `-DBAuroraStandIn`'s, else `-DBAWSEndpoint`.
    static var auroraAWSEndpoint: URL? {
        auroraStandIn?.awsEndpoint ?? rawArgument("DBAWSEndpoint").flatMap(URL.init(string:))
    }

    /// The stand-in's test keys: `-DBAuroraStandIn`'s, else `-DBAuroraAccessKey` and `-DBAuroraSecretKey`.
    static var auroraTestKeys: (accessKeyID: String, secretAccessKey: String)? {
        if let line = auroraStandIn, !line.accessKeyID.isEmpty { return (line.accessKeyID, line.secretAccessKey) }
        guard let id = rawArgument("DBAuroraAccessKey"), let secret = rawArgument("DBAuroraSecretKey") else { return nil }
        return (id, secret)
    }

    /// The CA that issued the stand-in's certificate: `-DBAuroraStandIn`'s, else `-DBAuroraCA` (base64 of its PEM).
    static var auroraTestCA: CACertificate? {
        let pem = auroraStandIn.map(\.caPEM).flatMap { $0.isEmpty ? nil : $0 } ?? decodedPEM(rawArgument("DBAuroraCA"))
        return pem.map { CACertificate(fileName: "Aurora Stand-In CA.pem", pem: $0) }
    }

    /// The cluster the Aurora workflow self-test connects to: `-DBAuroraCluster`, else the stand-in's first,
    /// else "puggledb-test".
    static var auroraTestCluster: String {
        rawArgument("DBAuroraCluster") ?? auroraStandIn?.clusterIdentifiers.first ?? "puggledb-test"
    }

    /// Sends the stand-in's endpoint names to its local ports and AWS's requests to its fake endpoint, when launch
    /// arguments give them (debug builds only: release builds never set these); the Redshift stand-in's too
    /// (`applyRedshiftStandIn`, DebugLaunchOptions+RedshiftLive.swift).
    static func applyNetworkOverrides() {
        if let map = auroraHostMap { NetworkHostOverrides.set(map) }
        if let endpoint = auroraAWSEndpoint { AWSServiceEndpoints.override = endpoint }
        applyRedshiftStandIn()
    }

    // MARK: A MySQL window's sample connection

    /// `-DBConnect` in a MySQL window (`-DBWindowKind mysql`): the sample connection (`1`, or `all`), to a real server at
    /// 127.0.0.1:`sampleMySQLPort` (or the made-up connector `-DBMySQLSample` names). Then, for screenshots:
    /// - `-DBMySQLDatabase name`: the database selected in the explorer;
    /// - `-DBMySQLObject name`: the table the table, structure and definition tabs show (`customers` unless given);
    /// - `-DBMySQLTab console|table|structure|ddl|diagram|plan` (or `all`), or one of the window's own tools by name
    ///   (`MySQLToolKind.named`: `processes`, `innodbstatus`, `auroracluster`…) once its area builds it;
    /// - `-DBMySQLInspector details` (or another pane's ID, or the last part of it): the inspector, on that pane;
    /// - each area's own options, in its own file (`DebugLaunchOptions+MySQL<Area>.swift`).
    static func connectSampleMySQL(_ connect: String, in controller: MySQLWindowController, app: AppModel) {
        applyMySQLExpiredOptions(in: controller, app: app)
        Task { @MainActor in
            let samples = app.library.connections.filter { $0.kind.windowKind == .mySQL }
            let targets = connect == "all" ? samples : Int(connect).flatMap { samples.indices.contains($0 - 1) ? [samples[$0 - 1]] : nil } ?? []
            guard let first = targets.first else { return }
            let workspace = controller.workspace
            for saved in targets { workspace.connect(saved, using: madeUpMySQLConnector) }
            guard let open = workspace.connection(first.id) else { return }
            // The connection connects and lists its databases, or fails (a made-up waking one stays connecting).
            for _ in 0..<250 {
                if case .connecting = open.state {} else if open.session == nil || open.databases != nil || open.databasesError != nil { break }
                try? await Task.sleep(for: .milliseconds(40))
            }
            let database = defaults.string(forKey: "DBMySQLDatabase") ?? open.initialDatabase
            if open.session != nil, !database.isEmpty, open.database(database) != nil {
                workspace.treeSelection = .node(open.id, controller.databaseNode(named: database, in: open))
            }
            if let tab = defaults.string(forKey: "DBMySQLTab"), open.session != nil {
                openMySQLTab(tab, in: workspace, connection: open, database: database)
            }
            if let pane = defaults.string(forKey: "DBMySQLInspector") {
                let id = workspace.inspector.panes.first { $0.id == pane || $0.id.hasSuffix("." + pane) }?.id
                workspace.inspector.show(id)
            }
            // Each area's own launch options, in its own file (DebugLaunchOptions+MySQL<Area>.swift).
            await applyMySQLExplorerOptions(in: controller, connection: open, database: database)
            await applyMySQLConsoleOptions(in: controller, connection: open, database: database)
            await applyMySQLTableOptions(in: controller, connection: open, database: database)
            await applyMySQLStructureOptions(in: controller, connection: open, database: database)
            await applyMySQLPlansOptions(in: controller, connection: open, database: database)
            await applyMySQLTransferOptions(in: controller, connection: open, database: database)
            await applyMySQLServerAdminOptions(in: controller, connection: open, database: database)
            await applyMySQLAuroraOptions(in: controller, connection: open, database: database)
            // Nothing happens in an automated run to make the toolbar check its buttons again.
            controller.window?.toolbar?.validateVisibleItems()
        }
    }

    /// The table `-DBMySQLObject` names (`customers` unless given), in a database.
    static func sampleMySQLObject(in database: String) -> RelationalObjectRef {
        RelationalObjectRef(database: database, schema: "", name: defaults.string(forKey: "DBMySQLObject") ?? "customers")
    }

    /// `-DBMySQLTab`: one of the shared tabs, open on a connection (and database); the window's own tools are opened by
    /// their areas' options.
    private static func openMySQLTab(_ name: String, in workspace: RelationalWorkspaceModel, connection: RelationalOpenConnection, database: String) {
        let object = sampleMySQLObject(in: database)
        switch name.lowercased() {
        case "console": workspace.openConsole(in: connection, database: database, script: "SELECT *\nFROM \(object.name)\nLIMIT 10;\n")
        case "table": workspace.openTable(object, in: connection)
        case "structure": workspace.openStructure(object, in: connection)
        case "ddl": workspace.openDDL(.object(object, .table), in: connection)
        case "diagram": workspace.openDiagram(database: database, in: connection)
        case "plan":
            let statement = RelationalPlanStatement(id: 1, text: "SELECT * FROM \(object.name)", kind: "SELECT")
            workspace.openPlan(RelationalPlan(statements: [statement]), title: "Sample Plan", in: connection)
        case "all":
            for kind in ["console", "table", "structure", "ddl", "diagram", "plan"] {
                openMySQLTab(kind, in: workspace, connection: connection, database: database)
            }
            workspace.selectedTabID = workspace.tabs.first?.id
        default:
            break
        }
    }

    // MARK: The MySQL and Aurora editor

    /// `-DBManager mysql-…` or `aurora-…`'s editor, set up as the launch arguments say: `-DBMySQLString` (a connection
    /// string, as Paste or Copy… takes one), `-DBEditorTab` (one of the kind's tabs), `-DBAuroraChooser sample` (Aurora's
    /// Choose Cluster… on made-up clusters, with made-up keys), `-DBTest YES`.
    static func setUpMySQLEditor(_ editor: MySQLConnectionEditorState) {
        if let text = rawArgument("DBMySQLString") { try? editor.draft.apply(connectionString: text) }
        if let name = defaults.string(forKey: "DBEditorTab"), let tab = editor.tabs.first(where: { $0.rawValue.lowercased() == name.lowercased() }) {
            editor.tab = tab
        }
        if editor.draft.isAurora, defaults.string(forKey: "DBAuroraChooser") == "sample" {
            editor.draft.accessKeyID = SampleAurora.accessKeyID
            editor.draft.awsSecretAccessKey = SampleAurora.secretAccessKey
            editor.clusterLoader = SampleAurora.loader
            editor.chooseCluster()
        }
        if defaults.bool(forKey: "DBTest") { editor.test() }
    }
}

/// A made-up connector for a MySQL window's sample connection (`-DBMySQLSample`), the MySQL editor's Test Connection
/// when that option is given, and the main self-test: it never reaches a server, so nothing of PuggleDB's MySQL client
/// runs. One waits for a paused serverless instance to wake up, forever (until it's stopped), reporting its wait as the
/// real one does; one can't reach the server; one is a MariaDB server, refused as PuggleDB's MySQL client refuses it; one
/// says the account's password has expired, and refuses every new one.
nonisolated struct MadeUpMySQLConnector: RelationalConnecting, MySQLPasswordChanging {
    enum Behavior: String {
        /// Reports `waitingForServer` and waits until it's cancelled.
        case waking
        /// Fails at once, as an unreachable server does.
        case unreachable
        /// Refuses the server right after its greeting, as PuggleDB's MySQL client refuses MariaDB (and MySQL before
        /// 8.0): Test Connection's Connecting step fails with the sentence, and the sign-in never runs.
        case mariadb
        /// Refuses the sign-in because the account's password has expired, and new passwords as a password policy does.
        case expired
    }

    /// The sentence an unreachable made-up server fails with.
    static let unreachableMessage = "The made-up server can’t be reached: nothing is listening at its address."

    /// The sentence the made-up MariaDB server is refused with: the one PuggleDB's MySQL client says for MariaDB 11.4.2's
    /// greeting.
    static let mariaDBMessage = MySQLServerSupport.refusal(greetingVersion: "5.5.5-11.4.2-MariaDB-log", kind: .mySQL) ?? ""

    /// The sentence a new password is refused with.
    static let policyRefusal = "db.pugshop.example:3306 refused the new password: it doesn’t meet the server’s password policy. Choose a longer or more varied one."

    let behavior: Behavior

    /// Where a connection goes: "db.pugshop.example:3306".
    private static func place(_ saved: SavedConnection) -> String {
        saved.mySQL.map { HostAddress(host: $0.host, port: $0.effectivePort).displayString } ?? "the server"
    }

    private static func passwordExpired(_ saved: SavedConnection) -> MySQLPasswordExpired {
        MySQLPasswordExpired(user: saved.mySQL?.authentication.userName ?? "", server: place(saved), usedTLS: true)
    }

    func changeExpiredPassword(of saved: SavedConnection, secrets: ConnectionSecrets, to newPassword: String) async throws {
        throw DatabaseError.configuration(message: Self.policyRefusal)
    }

    func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        guard behavior == .mariadb || behavior == .expired else { throw DatabaseError.connection(message: Self.unreachableMessage) }
        // The steps the real client reports: no tunnel, no AWS keys for a password, then Connecting, which fails for a
        // server it refuses after the greeting, before anything is sent.
        let place = Self.place(saved)
        progress(ConnectionTestStep(kind: .tunneling, outcome: .skipped, detail: "Not needed: the connection doesn’t use an SSH tunnel."))
        progress(ConnectionTestStep(kind: .connecting, outcome: .running, detail: "Connecting to \(place)…"))
        if behavior == .expired {
            let expired = Self.passwordExpired(saved)
            progress(ConnectionTestStep(kind: .connecting, outcome: .succeeded, detail: "Connected to \(place) with TLS 1.3."))
            progress(ConnectionTestStep(kind: .authenticating, outcome: .running, detail: "Signing in as \(expired.user)…"))
            progress(ConnectionTestStep(kind: .authenticating, outcome: .failed, detail: expired.errorDescription ?? ""))
            throw expired
        }
        progress(ConnectionTestStep(kind: .connecting, outcome: .failed, detail: Self.mariaDBMessage))
        throw DatabaseError.configuration(message: Self.mariaDBMessage)
    }

    func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        switch behavior {
        case .unreachable:
            throw DatabaseError.connection(message: Self.unreachableMessage)
        case .mariadb:
            throw DatabaseError.configuration(message: Self.mariaDBMessage)
        case .expired:
            return try await MySQLExpiredPassword.connecting(saved, secrets: secrets, changer: self) { _ in throw Self.passwordExpired(saved) }
        case .waking:
            let id = saved.id
            let attempt = UUID()
            await MySQLConnectActivity.begin(id, attempt: attempt)
            await MySQLConnectActivity.shared.report(.waitingForServer(elapsed: .seconds(20)), for: id, attempt: attempt)
            do {
                while true { try await Task.sleep(for: .seconds(3600)) }
            } catch {
                await MySQLConnectActivity.finish(id, attempt: attempt)
                throw error
            }
        }
    }
}

/// Made-up Aurora clusters for Choose Cluster… without AWS (screenshots and the main self-test): the Aurora stand-in's
/// two built-in clusters, as AWS would describe them.
nonisolated enum SampleAurora {
    static let accessKeyID = "AKIAPUGGLEDBSAMPLE01"
    static let secretAccessKey = "PuggleDBSampleSecretAccessKey000000000001"
    static let suffix = "c0ffee123abc.us-east-1.rds.amazonaws.com"

    /// Lists the made-up clusters, whatever the region and keys.
    static let loader: AuroraClusterChooserModel.Loader = { _, _ in clusters }

    static let clusters: [AuroraCluster] = [
        AuroraCluster(identifier: "puggledb-test", resourceID: "cluster-PUGGLEDBTEST0001", engineVersion: "8.0.mysql_aurora.3.10.2",
                      endpoint: "puggledb-test.cluster-" + suffix, readerEndpoint: "puggledb-test.cluster-ro-" + suffix, masterUsername: "admin",
                      masterUserSecretARN: "arn:aws:secretsmanager:us-east-1:123456789012:secret:rds!cluster-puggledb-test-0001-PuG0x1",
                      iamAuthenticationEnabled: true, serverless: AuroraServerlessScaling(minCapacity: 0, maxCapacity: 2, secondsUntilAutoPause: 300),
                      members: [AuroraClusterMember(instanceID: "puggledb-test-instance-1", isWriter: true, promotionTier: 0),
                                AuroraClusterMember(instanceID: "puggledb-test-instance-2", isWriter: false, promotionTier: 15)],
                      customEndpoints: [AuroraEndpoint(name: "puggledb-analytics", address: "puggledb-analytics.cluster-custom-" + suffix, type: "READER")],
                      instances: [AuroraInstance(id: "puggledb-test-instance-1", endpoint: "puggledb-test-instance-1." + suffix, port: 3306),
                                  AuroraInstance(id: "puggledb-test-instance-2", endpoint: "puggledb-test-instance-2." + suffix, port: 3306)]),
        AuroraCluster(identifier: "puggledb-test-84", resourceID: "cluster-PUGGLEDBTEST0084", engineVersion: "8.4.mysql_aurora.8.4.12",
                      endpoint: "puggledb-test-84.cluster-" + suffix, readerEndpoint: "puggledb-test-84.cluster-ro-" + suffix, masterUsername: "admin",
                      iamAuthenticationEnabled: true,
                      members: [AuroraClusterMember(instanceID: "puggledb-test-84-instance-1", isWriter: true, promotionTier: 1),
                                AuroraClusterMember(instanceID: "puggledb-test-84-instance-2", isWriter: false, promotionTier: 1)],
                      instances: [AuroraInstance(id: "puggledb-test-84-instance-1", instanceClass: "db.r7g.large",
                                                 endpoint: "puggledb-test-84-instance-1." + suffix, port: 3306),
                                  AuroraInstance(id: "puggledb-test-84-instance-2", instanceClass: "db.r7g.large",
                                                 endpoint: "puggledb-test-84-instance-2." + suffix, port: 3306)]),
    ]
}
#endif
