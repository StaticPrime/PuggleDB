#if DEBUG
import AppKit
import PuggleDBKit

/// The MariaDB self-test, against a live MariaDB test server: `-DBSelfTestMariaDB YES` connects the sample library's
/// "Pug Shop (MariaDB)" (DebugLaunchOptions+MariaDB.swift) in a MySQL window, checks MariaDB's own parts (its sign-ins and
/// TLS, sequences and system-versioned tables in the explorer, UUID, INET4, INET6 and JSON values in a table tab), then
/// runs the MySQL self-test's areas on it (SelfTest+MySQL.swift), each check named "mariadb <area>: …".
/// `-DBSelfTestMariaDBAreas mariadb,explorer` runs only those areas (mariadb, window, explorer, console, table,
/// structure, changes, plans, transfer, admin, multiselect); Aurora's and the expired password's never run here. As
/// the test servers are set up (wt10/maria-run.sh):
///
///     PuggleDB -DBSelfTestMariaDB YES -DBMariaDBPort 13511 -DBMariaDBPassword "$PUGGLEDB_LIVE_MARIADB_PASSWORD" \
///         -DBMariaDBCA "$(base64 < "$PUGGLEDB_LIVE_MARIADB_TLS_CA")" -DBMariaDBLimitedUser puggledb_limited \
///         -DBMariaDBEd25519User puggledb_ed25519 -ApplePersistenceIgnoreState YES
///
/// and for MariaDB 12.3, whose certificate is its own, `-DBMariaDBPort 13523` without `-DBMariaDBCA`, with
/// `-DBMariaDBParsecUser puggledb_parsec` too. Checks make only objects named `puggledb_t_…`, and remove them.
extension SelfTest {
    /// Whether this run is the MariaDB self-test.
    static let runsMariaDB = UserDefaults.standard.bool(forKey: "DBSelfTestMariaDB")

    /// The areas `-DBSelfTestMariaDBAreas` names, or every area.
    static let mariaDBAreas: Set<String> = UserDefaults.standard.string(forKey: "DBSelfTestMariaDBAreas").map { list in
        Set(list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty })
    } ?? ["mariadb", "window", "explorer", "console", "table", "structure", "changes", "plans", "transfer", "admin", "multiselect"]

    /// MariaDB writes integer types with their display widths (`int(11)`), which MySQL no longer does: MySQL's checks
    /// read MariaDB's text without them.
    static func mySQLTypeText(_ text: String) -> String {
        guard runsMariaDB else { return text }
        return text.replacingOccurrences(of: #"\b(tinyint|smallint|mediumint|int|bigint)\(\d+\)"#, with: "$1", options: .regularExpression)
    }

    /// How MySQL's checks expect a log's switch to be changed: SET PERSIST, or on MariaDB (which saves no settings for the
    /// next start) SET GLOBAL.
    static var mySQLSetPersist: String { runsMariaDB ? "SET GLOBAL" : "SET PERSIST" }

    /// The host of MySQL's checks' roles: none on MariaDB, whose roles have none.
    static var mySQLRoleHost: String { runsMariaDB ? "" : "%" }

    /// An account's name as MySQL's checks write it in SQL: on MariaDB a role by its name alone.
    static func mySQLSQLName(_ name: MySQLAccountName) -> String {
        runsMariaDB && name.host.isEmpty ? "`" + name.user.replacingOccurrences(of: "`", with: "``") + "`" : name.sqlName
    }

    /// The privilege MySQL's checks expect a refusal to change global settings to name: SUPER on MariaDB.
    static var mySQLGlobalSettingsPrivilege: String { runsMariaDB ? "SUPER" : "SYSTEM_VARIABLES_ADMIN" }

    static func runMariaDBIfRequested(_ delegate: AppDelegate) {
        guard runsMariaDB else { return }
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "PuggleDB MariaDB self-test")
        Task { @MainActor in
            await runMariaDB(delegate)
            ProcessInfo.processInfo.endActivity(activity)
            print("SELFTEST DONE \(passed) passed, \(failed) failed")
            fflush(stdout)
            exit(failed == 0 ? 0 : 1)
        }
    }

    private static func runMariaDB(_ delegate: AppDelegate) async {
        guard let app = delegate.app, let saved = app.library.connections.first(where: { $0.kind == .mariaDB }) else {
            check("mariadb window: the sample MariaDB connection is there", false)
            return
        }
        guard let password = DebugLaunchOptions.rawArgument("DBMariaDBPassword") else {
            check("mariadb window: the MariaDB self-test is given the server’s password (-DBMariaDBPassword)", false)
            return
        }
        try? await app.library.save(saved, secrets: ConnectionSecrets(password: password))
        print("SELFTEST AREAS \(mariaDBAreas.sorted().joined(separator: ","))")
        guard let controller = app.connect(saved, from: nil, inNewWindow: true) as? MySQLWindowController,
              let connection = controller.workspace.connection(saved.id) else {
            check("mariadb window: the sample connection opens in a MySQL window", false)
            return
        }
        let connected = await waitFor(90) { connection.session != nil && connection.databases != nil }
        check("mariadb window: the sample connection connects to the MariaDB server over TLS checked with Verify Identity, and lists its databases",
              connected && connection.mySQLServerInfo?.tlsVersion != nil, connection.databasesError ?? "\(connection.state)")
        guard connected, let server = connection.mySQLServerInfo else { return }
        check("mariadb window: the server is MariaDB 10.11 or later, and the window says MariaDB",
              server.isMariaDB && server.version >= MySQLVersion(major: 10, minor: 11) && connection.isMariaDB && !connection.isAurora
                  && connection.mySQLServerName == "MariaDB" && connection.database("pugshop") != nil, server.versionString)
        let areas = mariaDBAreas
        if areas.contains("mariadb") { await checkMariaDBLive(app: app, controller: controller, connection: connection, password: password) }
        if areas.contains("window") { await checkMySQLWindow(app: app, controller: controller, connection: connection) }
        if areas.contains("explorer") { await checkMySQLExplorer(app: app, controller: controller, connection: connection) }
        if areas.contains("console") { await checkMySQLConsole(app: app, controller: controller, connection: connection) }
        if areas.contains("table") { await checkMySQLTable(app: app, controller: controller, connection: connection) }
        if areas.contains("structure") { await checkMySQLStructure(app: app, controller: controller, connection: connection) }
        if areas.contains("changes") { await checkMySQLChanges(app: app, controller: controller, connection: connection) }
        if areas.contains("plans") { await checkMySQLPlans(app: app, controller: controller, connection: connection) }
        if areas.contains("transfer") { await checkMySQLTransfer(app: app, controller: controller, connection: connection) }
        if areas.contains("admin") { await checkMySQLServerAdmin(app: app, controller: controller, connection: connection) }
        if areas.contains("multiselect") { await checkMariaDBMultiSelect(controller: controller, connection: connection) }
    }

    // MARK: MariaDB's own

    private static func checkMariaDBLive(app: AppModel, controller: MySQLWindowController, connection: RelationalOpenConnection, password: String) async {
        await checkMariaDBSignIns(app: app, connection: connection, password: password)
        await checkMariaDBExplorerLive(controller: controller, connection: connection)
        await checkMariaDBValuesLive(controller: controller, connection: connection)
        let edit = MySQLVariableEditState(variable: MySQLVariable(name: "max_connections", globalValue: "151"), connection: connection)
        edit.value = "152"
        check("mariadb own: a server variable changes with SET GLOBAL alone, saying the value lasts until a restart",
              edit.modes == [.global] && edit.change.statements.first?.hasPrefix("SET GLOBAL") == true && !edit.change.notes.isEmpty,
              "\(edit.change.statements) \(edit.change.notes)")
    }

    /// The test server's other accounts sign in through the app's connector: ed25519's, and parsec's on MariaDB 11.6 and
    /// later.
    private static func checkMariaDBSignIns(app: AppModel, connection: RelationalOpenConnection, password: String) async {
        guard let profile = connection.mySQLProfile, let connector = app.relationalConnector(for: .mariaDB) else {
            check("mariadb own: MariaDB connections have a connector", false)
            return
        }
        for (option, plugin) in [("DBMariaDBEd25519User", "ed25519"), ("DBMariaDBParsecUser", "parsec")] {
            guard let user = DebugLaunchOptions.mariaDBUser(option) else { continue }
            var other = profile
            other.id = MySQLProfile.ID(UUID())
            other.name = "Self-Test MariaDB \(plugin)"
            other.authentication = .password(user: user)
            let steps = LockedSteps()
            do {
                let result = try await connector.test(SavedConnection(mySQL: other), secrets: ConnectionSecrets(password: password)) { steps.add($0) }
                check("mariadb own: an account that signs in with \(plugin) connects", result.serverDescription.contains("MariaDB"), result.serverDescription)
            } catch {
                check("mariadb own: an account that signs in with \(plugin) connects", false, OpenConnection.message(error))
            }
        }
    }

    /// pugshop's sequence and system-versioned table, as the explorer and its Details show them.
    private static func checkMariaDBExplorerLive(controller: MySQLWindowController, connection: RelationalOpenConnection) async {
        func children(_ node: RelationalExplorerNode?) async -> [RelationalExplorerNode] {
            guard let node else { return [] }
            if connection.explorerChildren[node.id] == nil { await connection.loadChildren(of: node) }
            return connection.explorerChildren[node.id] ?? []
        }
        await connection.loadExplorerRoots()
        let databases = await children(connection.explorerRoots?.first { $0.kind == MySQLExplorerKind.databases.rawValue })
        let pugshop = databases.first { $0.database == "pugshop" }
        let folders = await children(pugshop)
        let sequences = await children(folders.first { $0.kind == MySQLExplorerKind.sequences.rawValue })
        guard let sequence = sequences.first(where: { $0.title == "gift_card_numbers" }) else {
            check("mariadb own: a database's Sequences folder lists its sequences", false, folders.map(\.kind).joined(separator: ", "))
            return
        }
        check("mariadb own: a database's Sequences folder lists its sequences", true)
        let workspace = controller.workspace
        let shared = workspace.areaState("explorer.details") { RelationalDetailsModel() }
        func show(_ node: RelationalExplorerNode) async -> [String: String] {
            let selection = RelationalTreeSelection.node(connection.id, node)
            controller.explorer.select([selection])
            await shared.load(selection, connection: connection, kind: controller, force: true)
            return Dictionary(controller.explorerProperties(for: selection, connection: connection) ?? [], uniquingKeysWith: { first, _ in first })
        }
        let rows = await show(sequence)
        let selection = RelationalTreeSelection.node(connection.id, sequence)
        let code = MySQLExplorerFacts.code(of: sequence, subject: MySQLExplorerDetailsModel.of(workspace).subject(for: selection))
        check("mariadb own: a sequence's Details show its settings and its CREATE SEQUENCE",
              rows["Kind"] == "Sequence" && rows["Increment"] != nil && rows["Next value"] != nil
                  && code?.text.uppercased().hasPrefix("CREATE SEQUENCE") == true, "\(rows) \(String(describing: code))")
        let tables = await children(folders.first { $0.kind == MySQLExplorerKind.tables.rawValue })
        guard let rates = tables.first(where: { $0.title == "shipping_rates" }) else {
            check("mariadb own: pugshop's system-versioned table is listed", false, tables.map(\.title).joined(separator: ", "))
            return
        }
        let rateRows = await show(rates)
        check("mariadb own: a system-versioned table's Details say so", rateRows["Kind"]?.contains("system-versioned") == true && rateRows["History"] != nil,
              "\(rateRows)")
    }

    /// MariaDB's UUID, INET4, INET6 and JSON in a table tab: shown as text, edited, and written back as their own types.
    private static func checkMariaDBValuesLive(controller: MySQLWindowController, connection: RelationalOpenConnection) async {
        let workspace = controller.workspace
        await withMySQLScratch("mariadb", in: controller, on: connection) { database, session in
            func execute(_ sql: String) async throws { _ = try await session.execute(sql, in: database) }
            try await execute("CREATE TABLE puggledb_t_values (id INT PRIMARY KEY, u UUID NOT NULL, a INET4 NULL, b INET6 NULL, j JSON NULL)")
            try await execute("""
                INSERT INTO puggledb_t_values VALUES (1, '0190a3c4-7b2e-7d4f-8a1b-2c3d4e5f6a7b', '192.0.2.1', '2001:db8::1', '{"pugs": 2}')
                """)
            let table = workspace.openTable(RelationalObjectRef(database: database, schema: "", name: "puggledb_t_values"), in: connection)
            table.startIfNeeded()
            let ready = await waitFor(20) { table.details != nil && !table.isRunning && table.grid.rows.count == 1 }
            guard ready, let u = table.grid.columnIndex(named: "u"), let a = table.grid.columnIndex(named: "a"), let b = table.grid.columnIndex(named: "b"),
                  let j = table.grid.columnIndex(named: "j") else {
                check("mariadb own: a table of MariaDB's types opens with its row", false, table.runError ?? "")
                return
            }
            let shown = [u, a, b, j].map { table.grid.value(row: 0, column: $0) ?? "NULL" }
            check("mariadb own: UUID, INET4, INET6 and JSON values show as text",
                  shown == ["0190a3c4-7b2e-7d4f-8a1b-2c3d4e5f6a7b", "192.0.2.1", "2001:db8::1", "{\"pugs\": 2}"], shown.joined(separator: " | "))
            _ = table.grid.setValue("0190a3c4-7b2e-7d4f-8a1b-000000000001", row: 0, column: u)
            _ = table.grid.setValue("198.51.100.7", row: 0, column: a)
            _ = table.grid.setValue("2001:db8::2", row: 0, column: b)
            let submitted = await table.submit()
            let stored = try await session.query("SELECT CAST(u AS CHAR), CAST(a AS CHAR), CAST(b AS CHAR) FROM puggledb_t_values", in: database).rows.first ?? []
            check("mariadb own: edited UUID, INET4 and INET6 values are written back as their own types",
                  submitted && stored == ["0190a3c4-7b2e-7d4f-8a1b-000000000001", "198.51.100.7", "2001:db8::2"],
                  "\(stored) \(table.runError ?? "")")
        }
        workspace.closeTabs { _ in true }
    }
}

/// Test Connection's steps as they're reported, on any thread.
private nonisolated final class LockedSteps: @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [ConnectionTestStep] = []

    func add(_ step: ConnectionTestStep) { lock.withLock { steps.append(step) } }
}
#endif
