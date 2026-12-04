#if DEBUG
import AppKit
import PuggleDBKit

/// The Admin area's checks for an ordinary account (`-DBMySQLLimitedUser puggledb_limited`), on a connection of its own
/// made like the sample one and signing in with the same password (the test servers give their accounts one): every
/// MySQL tool opens and shows what the account may read, or says what it would need; a global setting it may not change
/// is refused with the Kit's sentence for 1227, in Server Variables, Server Logs' Turn On… and a console; and with the
/// binary log on, a function or trigger made from the console's templates is refused with the Kit's sentence for 1419.
/// A full administrator ends one of the account's sessions with KILL; the account, trying the same on the
/// administrator's, is told what it would need. Check names start "mysql admin: ordinary account: ". The account makes
/// its own scratch database
/// (`puggledb_t_limited_…`, which its grants allow) and drops it after; the connection is disconnected and deleted.
extension SelfTest {
    static func checkMySQLOrdinaryAccount(app: AppModel, controller: MySQLWindowController, like connection: RelationalOpenConnection) async {
        guard let user = DebugLaunchOptions.mySQLLimitedUser else { return }
        guard var profile = connection.mySQLProfile, let password = DebugLaunchOptions.rawArgument("DBMySQLPassword"), let window = controller.window else {
            check("mysql admin: ordinary account: the sample connection’s settings are there to copy", false)
            return
        }
        profile.id = MySQLProfile.ID(UUID())
        profile.name = "Pug Shop (\(user))"
        profile.authentication = .password(user: user)
        profile.database = ""
        profile.isReadOnly = false
        let saved = SavedConnection(mySQL: profile)
        try? await app.library.save(saved, secrets: ConnectionSecrets(password: password))
        let workspace = controller.workspace
        let tabsBefore = Set(workspace.tabs.map(\.id))
        let limited = workspace.connect(saved)
        let connected = await waitFor(60) { limited.session != nil && limited.databases != nil }
        let names = Set((limited.databases ?? []).map(\.name))
        check("mysql admin: ordinary account: \(user) connects beside the sample connection and sees only the databases it may use",
              connected && names.contains("pugshop") && !names.contains("mysql") && !names.contains("sys"),
              limited.databasesError ?? names.sorted().joined(separator: ", "))
        if connected, let session = limited.mySQLSession {
            let scratch = "puggledb_t_limited_" + String(format: "%08x", UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince1970)))
            do {
                _ = try await session.execute("CREATE DATABASE `\(scratch)`", in: "")
                _ = try await session.execute("CREATE TABLE items (id INT PRIMARY KEY, name VARCHAR(20), updated_at DATETIME(6))", in: scratch)
                await limited.refreshDatabases()
                let facts = await MySQLServerAdminFacts.read(session)
                let nobody = MySQLAccountName(user: "puggledb_t_nobody")
                let context = MySQLServerAdminTestContext(controller: controller, connection: limited, session: session, window: window, database: scratch,
                                                          user: nobody, role: nobody, facts: facts)
                if facts.isFullAdministrator {
                    check("mysql admin: ordinary account: \(user) can’t change global settings", false, "SHOW GRANTS lists SYSTEM_VARIABLES_ADMIN")
                } else {
                    await checkOrdinaryAccountTools(context)
                    await checkOrdinaryAccountSettings(context)
                    await checkOrdinaryAccountStoredPrograms(context)
                    await checkOrdinaryAccountSessions(context, administrator: connection, user: user)
                }
            } catch {
                check("mysql admin: ordinary account: its scratch database is made", false, OpenConnection.message(error))
            }
            MySQLServerChangeReview.shown?.close()
            MySQLVariableEditState.shown?.close()
            workspace.closeTabs { !tabsBefore.contains($0.id) }
            _ = try? await session.execute("DROP DATABASE IF EXISTS `\(scratch)`", in: "")
        }
        workspace.disconnect(limited.id)
        await app.library.delete([saved.id])
        workspace.treeSelection = .connection(connection.id)
    }

    /// Every tool opens for the account, and shows what it may read or a sentence saying what it would need; none of it
    /// speaks of Amazon Aurora on a server that isn't.
    private static func checkOrdinaryAccountTools(_ context: MySQLServerAdminTestContext) async {
        typealias M = MySQLWindowController
        var outcomes: [String] = []
        var silent: [String] = []
        func note(_ tool: String, read: Bool, problem: String?) {
            if read {
                outcomes.append("\(tool): read")
            } else if let problem, !problem.isEmpty {
                outcomes.append("\(tool): \(problem)")
            } else {
                silent.append(tool)
            }
        }
        context.selectConnection()
        context.send(#selector(M.showServerStatus(_:)))
        if let status = context.front(MySQLServerStatusModel.self) {
            status.start()
            _ = await waitFor(10) { status.readings >= 1 || status.problem != nil }
            note("Server Status", read: status.readings >= 1 && status.problem == nil, problem: status.problem)
        } else {
            silent.append("Server Status (no tab)")
        }
        context.send(#selector(M.showServerActivity(_:)))
        if let processes = context.front(MySQLProcessesModel.self) {
            processes.start()
            _ = await waitFor(10) { processes.hasLoaded }
            note("Processes", read: processes.problem == nil && processes.processes.contains(where: \.isOwnConnection), problem: processes.problem)
            // Its own connections, with the Kit's sentence for what it can't see, and the same for one connection's details.
            let own = processes.processes.first(where: \.isOwnConnection)
            processes.selection = own.map { [$0.id] } ?? []
            _ = await waitFor(10) { processes.details != nil || processes.detailsProblem != nil }
            let limitations = processes.details?.limitations ?? []
            check("mysql admin: ordinary account: Processes lists its own connections and says what it can’t see, naming PROCESS, as a connection’s details do",
                  own != nil && processes.processes.allSatisfy { $0.user == context.connection.mySQLProfile?.authentication.userName }
                      && processes.limitation?.contains("PROCESS") == true && !limitations.isEmpty && processes.detailsProblem == nil
                      && !([processes.limitation ?? ""] + limitations).contains { $0.contains("Aurora") },
                  ([processes.limitation ?? "no sentence", processes.detailsProblem ?? ""] + limitations).joined(separator: " | ")
                      + " · users: " + Set(processes.processes.map(\.user)).sorted().joined(separator: ", "))
            processes.selection = []
        } else {
            silent.append("Processes (no tab)")
        }
        context.send(#selector(M.showServerLocks(_:)))
        if let locks = context.front(MySQLLocksModel.self) {
            locks.start()
            _ = await waitFor(10) { !locks.loaded.isEmpty || locks.problem != nil }
            note("Locks", read: !locks.loaded.isEmpty && locks.problem == nil, problem: locks.problem)
        } else {
            silent.append("Locks (no tab)")
        }
        context.send(#selector(M.showServerSettings(_:)))
        if let variables = context.front(MySQLServerVariablesModel.self) {
            await variables.load()
            note("Server Variables", read: !variables.variables.isEmpty, problem: variables.problem)
        } else {
            silent.append("Server Variables (no tab)")
        }
        context.send(#selector(M.showInnoDBStatus(_:)))
        if let innoDB = context.front(MySQLInnoDBStatusModel.self) {
            await innoDB.load()
            note("InnoDB Status", read: innoDB.status != nil, problem: innoDB.problem)
        } else {
            silent.append("InnoDB Status (no tab)")
        }
        context.send(#selector(M.showTopQueries(_:)))
        if let top = context.front(MySQLTopQueriesModel.self) {
            await top.load()
            note("Top Queries", read: top.problem == nil && top.unavailableReason == nil, problem: top.problem ?? top.unavailableReason)
        } else {
            silent.append("Top Queries (no tab)")
        }
        context.send(#selector(M.showErrorLogs(_:)))
        if let logs = context.front(MySQLServerLogsModel.self) {
            await logs.load()
            note("Server Logs", read: logs.problem == nil && logs.unavailableReason == nil, problem: logs.problem ?? logs.unavailableReason)
        } else {
            silent.append("Server Logs (no tab)")
        }
        context.send(#selector(M.showSecurity(_:)))
        if let accounts = context.front(MySQLAccountsModel.self) {
            await accounts.load()
            note("Accounts and Roles", read: accounts.problem == nil && !accounts.accounts.isEmpty, problem: accounts.problem)
        } else {
            silent.append("Accounts and Roles (no tab)")
        }
        context.send(#selector(M.showReplication(_:)))
        if let replication = context.front(MySQLReplicationModel.self) {
            await replication.load()
            note("Replication", read: replication.problem == nil, problem: replication.problem)
        } else {
            silent.append("Replication (no tab)")
        }
        context.selectDatabase()
        context.send(#selector(M.showDatabaseProperties(_:)))
        if let properties = context.front(MySQLDatabasePropertiesModel.self) {
            await properties.load()
            note("Database Properties", read: properties.facts != nil && properties.problem == nil, problem: properties.problem)
        } else {
            silent.append("Database Properties (no tab)")
        }
        context.send(#selector(M.showPrivileges(_:)))
        if let privileges = context.front(MySQLDatabasePrivilegesModel.self) {
            await privileges.load()
            note("Privileges", read: privileges.hasLoaded && privileges.problem == nil, problem: privileges.problem)
        } else {
            silent.append("Privileges (no tab)")
        }
        context.send(#selector(M.showTableHealth(_:)))
        if let health = context.front(MySQLTableHealthModel.self) {
            await health.load()
            note("Table Health", read: !health.loaded.isEmpty && health.problem == nil, problem: health.problem)
        } else {
            silent.append("Table Health (no tab)")
        }
        context.selectConnection()
        print("SELFTEST NOTE ordinary account’s tools: " + outcomes.joined(separator: " | "))
        check("mysql admin: ordinary account: every tool opens, showing what the account may read or saying what it would need",
              silent.isEmpty && outcomes.count == 12, silent.isEmpty ? "\(outcomes.count) tools" : "said nothing: " + silent.joined(separator: ", "))
        let raw = outcomes.filter { $0.contains("denied to user") || $0.contains("Access denied") }
        check("mysql admin: ordinary account: …each in PuggleDB’s sentence for what it needs, not the server’s refusal", raw.isEmpty, raw.joined(separator: " | "))
        let aurora = outcomes.filter { $0.contains("Aurora") }
        check("mysql admin: ordinary account: …and none of it speaks of Amazon Aurora on a MySQL server", aurora.isEmpty, aurora.joined(separator: " | "))
    }

    /// A global setting the account may not change: Server Variables' SET GLOBAL (when it can list them) and Server
    /// Logs' Turn On… are refused with the Kit's sentence, and the tools turn read-only, saying so; a console's SET
    /// GLOBAL shows the server's 1227 with the Kit's advice under it. Nothing changes: the server refuses before it does.
    private static func checkOrdinaryAccountSettings(_ context: MySQLServerAdminTestContext) async {
        typealias M = MySQLWindowController
        let name = MySQLServerAdminFacts.harmlessSetting
        context.selectConnection()
        context.send(#selector(M.showServerSettings(_:)))
        if let variables = context.front(MySQLServerVariablesModel.self), !variables.variables.isEmpty {
            variables.selection = name
            variables.editSelected()
            if let edit = MySQLVariableEditState.shown, let current = Int(edit.variable.globalValue ?? "") {
                edit.value = String(current + 1)
                let applied = await edit.apply()
                check("mysql admin: ordinary account: SET GLOBAL from Server Variables is refused with the Kit’s sentence, and the tab turns read-only",
                      !applied && edit.runner.problem?.contains(mySQLGlobalSettingsPrivilege) == true && variables.tabRefusal != nil && variables.selectedRefusal != nil,
                      edit.runner.problem ?? "applied")
                edit.close()
            } else {
                check("mysql admin: ordinary account: SET GLOBAL from Server Variables is refused with the Kit’s sentence, and the tab turns read-only", false,
                      "no sheet for \(name)")
            }
        } else {
            print("SELFTEST NOTE ordinary account: Server Variables lists nothing, so Turn On… meets the refusal first")
        }
        context.send(#selector(M.showErrorLogs(_:)))
        if let logs = context.front(MySQLServerLogsModel.self) {
            logs.log = .slow
            await logs.load()
            if logs.unavailableReason != nil, logs.turnOnChange != nil, logs.turnOnRefusal == nil {
                // Server Variables couldn't try: Turn On… meets the refusal itself.
                logs.turnOn()
                if let review = MySQLServerChangeReview.shown {
                    let applied = await review.run()
                    check("mysql admin: ordinary account: Turn On… is refused with the Kit’s sentence", !applied && review.runner.problem?.contains(mySQLGlobalSettingsPrivilege) == true,
                          review.runner.problem ?? "applied")
                    review.close()
                }
            }
            check("mysql admin: ordinary account: Server Logs then says why in place of Turn On…",
                  logs.unavailableReason == nil || (logs.turnOnRefusal?.contains(mySQLGlobalSettingsPrivilege) == true), logs.turnOnRefusal ?? "no refusal")
        }
        // A console's SET GLOBAL (to the value it has: the server refuses before it looks).
        let console = context.controller.workspace.openConsole(in: context.connection, database: context.database)
        quietMySQLConsole(console)
        guard await waitFor(15, { console.connectionState == .ready }) else {
            check("mysql admin: ordinary account: a console opens", false, console.problem ?? "")
            return
        }
        await setMySQLScript(console, "SET GLOBAL \(name) = @@GLOBAL.\(name);")
        await runMySQLConsole(console) { $0.runAll() }
        let refusal = console.messages.first { $0.header?.hasPrefix("Error 1227") == true }
        let lines = refusal?.text.split(separator: "\n") ?? []
        check("mysql admin: ordinary account: a console’s SET GLOBAL shows the server’s 1227 with PuggleDB’s advice under it, in MySQL’s words",
              lines.count >= 2 && !(refusal?.text.contains("Aurora") ?? true), mySQLConsoleTexts(console).joined(separator: " | "))
    }

    /// Ending sessions: the administrator's Kill Connection… shows KILL for one of the ordinary account's connections and
    /// ends it; the ordinary account's Kill Query… on one of the administrator's is refused with the Kit's sentence.
    private static func checkOrdinaryAccountSessions(_ context: MySQLServerAdminTestContext, administrator: RelationalOpenConnection, user: String) async {
        guard let adminSession = administrator.mySQLSession,
              let theirs = try? await ownConnection(context.session), let mine = try? await ownConnection(adminSession) else {
            check("mysql admin: ordinary account: connections to stop are opened", false)
            return
        }
        MySQLProcessKill.review(MySQLProcess(id: theirs.id, user: user, host: "%"), query: false, connection: administrator, over: context.window) { _ in }
        if let review = MySQLServerChangeReview.shown {
            let statements = review.change.statements
            let ended = await review.run()
            let gone = (try? await theirs.connection.execute("SELECT 1")) == nil
            check("mysql admin: ordinary account: a full administrator’s Kill Connection… shows KILL for another account’s session, and ends it",
                  statements == ["KILL \(theirs.id)"] && ended && gone, review.runner.problem ?? "\(statements) · still open: \(!gone)")
        } else {
            check("mysql admin: ordinary account: a full administrator’s Kill Connection… shows KILL for another account’s session, and ends it", false, "no review")
        }
        MySQLServerChangeReview.shown?.close()
        MySQLProcessKill.review(MySQLProcess(id: mine.id, user: "admin", host: "%", command: "Query"), query: true, connection: context.connection,
                                over: context.window) { _ in }
        if let review = MySQLServerChangeReview.shown {
            let stopped = await review.run()
            check("mysql admin: ordinary account: …and the ordinary account’s Kill Query… on the administrator’s is refused, saying it needs CONNECTION_ADMIN",
                  !stopped && review.runner.problem?.contains(runsMariaDB ? "CONNECTION ADMIN" : "CONNECTION_ADMIN") == true
                      && review.runner.problem?.contains("Aurora") == false,
                  review.runner.problem ?? "stopped")
        } else {
            check("mysql admin: ordinary account: …and the ordinary account’s Kill Query… on the administrator’s is refused, saying it needs CONNECTION_ADMIN",
                  false, "no review")
        }
        MySQLServerChangeReview.shown?.close()
        await theirs.connection.close()
        await mine.connection.close()
    }

    /// With the binary log on (and log_bin_trust_function_creators off, as MySQL installs it), a function made from the
    /// console's Create Function template is refused with the server's 1419 and the Kit's sentence under it; a trigger
    /// from Create Trigger is refused the same way where the server asks for it, and made where it doesn't.
    private static func checkOrdinaryAccountStoredPrograms(_ context: MySQLServerAdminTestContext) async {
        let trusts = await mySQLValue("SELECT @@log_bin_trust_function_creators", session: context.session)
        guard context.facts.logBin, trusts == "0" else {
            print("SELFTEST NOTE ordinary account: the binary log is off or trusts function creators, so functions aren’t refused (1419)")
            return
        }
        let console = context.controller.workspace.openConsole(in: context.connection, database: context.database)
        quietMySQLConsole(console)
        guard await waitFor(15, { console.connectionState == .ready }), let support = console.support else {
            check("mysql admin: ordinary account: a console opens for the templates", false, console.problem ?? "")
            return
        }
        /// A template's text with its parameters' defaults, and the values given.
        func filled(_ id: String, _ values: [String: String]) -> String? {
            guard let template = MySQLConsoleTemplates.all.first(where: { $0.id == id }) else { return nil }
            var all = Dictionary(support.templateParameters(in: template.text).map { ($0.name, $0.defaultValue) }, uniquingKeysWith: { first, _ in first })
            all.merge(values) { _, given in given }
            return support.fillingTemplate(template.text, values: all)
        }
        /// The 1419 a run gave, with the advice under the server's message.
        func refusal() -> RelationalConsoleMessage? { console.messages.first { $0.header?.hasPrefix("Error 1419") == true } }
        func advised(_ message: RelationalConsoleMessage?) -> Bool { (message?.text.split(separator: "\n").count ?? 0) >= 2 }

        guard let function = filled("create-function", ["function_name": "puggledb_t_function"]),
              let trigger = filled("create-trigger", ["trigger_name": "puggledb_t_trigger", "table_name": "items", "column_name": "updated_at"]) else {
            check("mysql admin: ordinary account: the console has Create Function and Create Trigger templates", false)
            return
        }
        await setMySQLScript(console, function)
        await runMySQLConsole(console) { $0.runAll() }
        let functionRefusal = refusal()
        check("mysql admin: ordinary account: with the binary log on, Create Function from the templates is refused (1419) with the Kit’s sentence under the server’s",
              advised(functionRefusal) && !(functionRefusal?.text.contains("Aurora") ?? true), mySQLConsoleTexts(console).joined(separator: " | "))

        await setMySQLScript(console, trigger)
        await runMySQLConsole(console) { $0.runAll() }
        let triggerRefusal = refusal()
        let triggers = await mySQLValue("SELECT COUNT(*) FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA = '\(context.database)'", session: context.session)
        check("mysql admin: ordinary account: …and Create Trigger is refused the same way where the server asks for it, or made where it doesn’t",
              triggerRefusal.map { advised($0) && !$0.text.contains("Aurora") } ?? (triggers == "1"),
              mySQLConsoleTexts(console).joined(separator: " | ") + " · triggers: \(triggers ?? "?")")
    }
}
#endif
