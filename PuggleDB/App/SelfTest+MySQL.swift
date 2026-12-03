#if DEBUG
import AppKit
import PuggleDBKit

/// The MySQL self-test and the Aurora workflow self-test, against live servers (the main self-test checks the MySQL
/// window without one: SelfTest+MySQLWindow.swift).
///
/// `-DBSelfTestMySQL YES`: the MySQL window's areas against a MySQL server of its own, reached straight (no AWS), with
/// PuggleDB's MySQL client: the sample library's connection, "Pug Shop (Aurora MySQL)", or with `-DBMySQLKind mysql` the
/// MySQL connection "Pug Shop (MySQL)", at 127.0.0.1:`-DBMySQLPort` (13380 unless given), signing in as `-DBMySQLUser`
/// (admin) with `-DBMySQLPassword`, over TLS (verifying the server against `-DBMySQLCA`, base64 of its PEM, when it's
/// given). `-DBSelfTestMySQLAreas explorer,console` runs only those areas' checks (explorer, console, table, structure,
/// changes, plans, transfer, admin, aurora, expired); the window's own always run. On a fresh install, `-DBMySQLLimitedUser
/// puggledb_limited` has the admin area's checks sign in as that ordinary account too, with the same password
/// (SelfTest+MySQLOrdinaryAccount.swift). The server is a test server, as README.md (Tests) sets them up:
///
///     PuggleDB -DBSelfTestMySQL YES -DBMySQLKind mysql -DBMySQLPort 13394 -DBMySQLPassword "$PUGGLEDB_LIVE_MYSQL_PASSWORD" \
///         -DBMySQLLimitedUser puggledb_limited -ApplePersistenceIgnoreState YES
///
/// `-DBSelfTestAurora YES`: the Amazon Aurora workflow end to end through the Aurora stand-in (a fake Aurora in front of
/// the MySQL server, and a fake AWS endpoint), with `-DBAuroraStandIn <base64 of the line it prints>` (or `-DBHostMap`,
/// `-DBAWSEndpoint`, `-DBAuroraAccessKey`, `-DBAuroraSecretKey` and `-DBAuroraCA`): see SelfTest+AuroraWorkflow.swift.
///
/// Checks make only objects named `puggledb_t_…`, and remove them. Both print `SELFTEST PASS/FAIL` lines and
/// `SELFTEST DONE`, like the main self-test. Each area's checks are in a file of its own (SelfTest+MySQL<Area>.swift,
/// `checkMySQL<Area>`). Check names start "mysql <area>: ", "mysql window: " or "aurora workflow: ".
extension SelfTest {
    /// The areas `-DBSelfTestMySQLAreas` names ("explorer,console"), or nil for every area.
    static let mySQLAreas: Set<String>? = UserDefaults.standard.string(forKey: "DBSelfTestMySQLAreas").map { list in
        Set(list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty })
    }

    /// Whether this run checks an area ("explorer", "admin", "aurora"…): always, unless `-DBSelfTestMySQLAreas` leaves it
    /// out.
    static func checksMySQLArea(_ area: String) -> Bool { mySQLAreas?.contains(area) ?? true }

    static func runMySQLIfRequested(_ delegate: AppDelegate) {
        guard UserDefaults.standard.bool(forKey: "DBSelfTestMySQL") else { return }
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "PuggleDB MySQL self-test")
        Task { @MainActor in
            await runMySQL(delegate)
            ProcessInfo.processInfo.endActivity(activity)
            print("SELFTEST DONE \(passed) passed, \(failed) failed")
            fflush(stdout)
            exit(failed == 0 ? 0 : 1)
        }
    }

    static func runAuroraIfRequested(_ delegate: AppDelegate) {
        guard UserDefaults.standard.bool(forKey: "DBSelfTestAurora") else { return }
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "PuggleDB Aurora self-test")
        Task { @MainActor in
            if let app = delegate.app {
                await checkAuroraWorkflow(app: app)
            } else {
                check("aurora workflow: PuggleDB opens", false)
            }
            ProcessInfo.processInfo.endActivity(activity)
            print("SELFTEST DONE \(passed) passed, \(failed) failed")
            fflush(stdout)
            exit(failed == 0 ? 0 : 1)
        }
    }

    private static func runMySQL(_ delegate: AppDelegate) async {
        guard let app = delegate.app, let saved = app.library.connections.first(where: { $0.kind.windowKind == .mySQL }) else {
            check("mysql window: the sample MySQL connection is there", false)
            return
        }
        guard let password = DebugLaunchOptions.rawArgument("DBMySQLPassword") else {
            check("mysql window: the MySQL self-test is given the server’s password (-DBMySQLPassword)", false)
            return
        }
        try? await app.library.save(saved, secrets: ConnectionSecrets(password: password))
        if let areas = mySQLAreas { print("SELFTEST AREAS \(areas.sorted().joined(separator: ","))") }
        guard let controller = app.connect(saved, from: nil, inNewWindow: true) as? MySQLWindowController,
              let connection = controller.workspace.connection(saved.id) else {
            check("mysql window: the sample connection opens in a MySQL window", false)
            return
        }
        let connected = await waitFor(90) { connection.session != nil && connection.databases != nil }
        check("mysql window: the sample connection connects to the real server and lists its databases", connected,
              connection.databasesError ?? "\(connection.state)")
        guard connected else { return }
        await checkMySQLWindow(app: app, controller: controller, connection: connection)
        if checksMySQLArea("explorer") { await checkMySQLExplorer(app: app, controller: controller, connection: connection) }
        if checksMySQLArea("console") { await checkMySQLConsole(app: app, controller: controller, connection: connection) }
        if checksMySQLArea("table") { await checkMySQLTable(app: app, controller: controller, connection: connection) }
        if checksMySQLArea("structure") { await checkMySQLStructure(app: app, controller: controller, connection: connection) }
        if checksMySQLArea("changes") { await checkMySQLChanges(app: app, controller: controller, connection: connection) }
        if checksMySQLArea("plans") { await checkMySQLPlans(app: app, controller: controller, connection: connection) }
        if checksMySQLArea("transfer") { await checkMySQLTransfer(app: app, controller: controller, connection: connection) }
        if checksMySQLArea("admin") { await checkMySQLServerAdmin(app: app, controller: controller, connection: connection) }
        if checksMySQLArea("aurora") { await checkMySQLAurora(app: app, controller: controller, connection: connection) }
        if checksMySQLArea("expired") { await checkMySQLExpired(app: app, controller: controller, connection: connection) }
    }
}
#endif
