#if DEBUG
import AppKit
import PuggleDBKit
import os

/// The Admin area's checks of its tools on made-up MySQL servers (`MadeUpMySQLSession`), with no server and nothing sent:
/// what a live check can't bring about in good time, such as two servers in one window, a tab left while it reads,
/// readings that overtake each other, a refresh that fails, or a connection lost and made anew. Part of the main
/// self-test (`-DBSelfTest YES`, or `-DBSelfTestOnly mysql`); check names start "mysql admin: ".
extension SelfTest {
    static func checkMySQLServerAdminTools(app: AppModel, controller: MySQLWindowController) async {
        let workspace = controller.workspace
        let tabsBefore = Set(workspace.tabs.map(\.id))
        let selectionBefore = workspace.treeSelection
        let shop = MadeUpMySQLServer("Self-Test Shop"), other = MadeUpMySQLServer("Self-Test Other")
        guard let shopConnection = await shop.connect(app: app, in: workspace), let otherConnection = await other.connect(app: app, in: workspace) else {
            check("mysql admin: two made-up MySQL servers connect in one window", false)
            return
        }
        await checkMySQLMaintenanceConnection(controller, shop: (shop, shopConnection), other: (other, otherConnection))
        await checkMySQLToolsLeftMidLoad(controller, server: shop, connection: shopConnection)
        await checkMySQLOverlappingReadings(server: shop, connection: shopConnection)
        await checkMySQLCancelledRefresh(server: shop, connection: shopConnection)
        await checkMySQLNoticesAfterFailedReading(controller, server: shop, connection: shopConnection)
        await checkMySQLRefusalsOfOneObject(server: other, connection: otherConnection)
        await checkMySQLLogTurnedOff(controller, server: shop, connection: shopConnection)
        await checkMySQLChoicesNotApplied(server: shop, connection: shopConnection)
        await checkMySQLOnAmazonRDS(app: app, controller)
        await checkMySQLMaintenanceLosingItsConnection(server: shop, connection: shopConnection)
        await checkMySQLProcessesAfterReconnecting(controller, server: shop, connection: shopConnection)
        workspace.closeTabs { !tabsBefore.contains($0.id) }
        for server in [shop, other] {
            workspace.disconnect(server.saved.id)
            await app.library.delete([server.saved.id])
        }
        workspace.treeSelections = []
        workspace.treeSelection = selectionBefore
    }

    // MARK: Table maintenance

    /// Table ▸ Analyze, Optimize, Check and Checksum Table… run on the connection of the tables they name, whatever the
    /// explorer has selected, and never on tables of two connections at once.
    private static func checkMySQLMaintenanceConnection(_ controller: MySQLWindowController, shop: (server: MadeUpMySQLServer, connection: RelationalOpenConnection),
                                                        other: (server: MadeUpMySQLServer, connection: RelationalOpenConnection)) async {
        typealias M = MySQLWindowController
        let workspace = controller.workspace
        let orders = RelationalObjectRef(database: "shop", schema: "", name: "orders")
        func node(_ name: String) -> RelationalExplorerNode {
            RelationalExplorerNode(id: "databases/database:shop/tables/table:\(name)", kind: "table", title: name, symbol: "tablecells", database: "shop",
                                   object: RelationalObjectRef(database: "shop", schema: "", name: name))
        }
        let commands: [Selector] = [#selector(M.analyzeTables(_:)), #selector(M.optimizeTables(_:)), #selector(M.checkTables(_:)), #selector(M.checksumTables(_:))]

        // The other connection's table in front, this one's row selected in the explorer.
        let tab = workspace.openTable(orders, in: other.connection)
        workspace.treeSelections = []
        workspace.treeSelection = .connection(shop.connection.id)
        shop.server.forgetSent()
        other.server.forgetSent()
        let enabled = commands.allSatisfy(controller.canPerform)
        let sheet = controller.openMaintenance(.check)
        await sheet?.run()
        sheet?.close()
        check("mysql admin: Check Table… on the table in front runs on that table’s connection, whatever connection the explorer has selected",
              enabled && sheet?.connection === other.connection && sheet?.tables == [orders] && other.server.sent.contains("CHECK TABLE `shop`.`orders`")
                  && !shop.server.sent.contains { $0.contains("TABLE `shop`.`orders`") },
              "\(sheet?.connection.name ?? "no sheet") · \(shop.server.name): \(shop.server.sent.filter { $0.hasPrefix("CHECK") }) · "
                  + "\(other.server.name): \(other.server.sent.filter { $0.hasPrefix("CHECK") })")

        // A table in the explorer acts on its own connection, whatever tab is in front.
        controller.window?.makeFirstResponder(nil)
        workspace.treeSelection = .node(shop.connection.id, node("customers"))
        let fromExplorer = controller.openMaintenance(.analyze)
        fromExplorer?.close()
        check("mysql admin: …and on the explorer’s selected table, on its connection",
              fromExplorer?.connection === shop.connection && fromExplorer?.tables.map(\.name) == ["customers"],
              fromExplorer.map { "\($0.connection.name): \($0.tables.map(\.name))" } ?? "no sheet")

        // Tables of two connections selected together: nothing to run on, so the commands are off.
        workspace.treeSelections = [.node(shop.connection.id, node("customers")), .node(other.connection.id, node("orders"))]
        let acrossConnections = controller.openMaintenance(.optimize)
        acrossConnections?.close()
        check("mysql admin: with tables of two connections selected, they’re off: a statement runs on one server",
              acrossConnections == nil && !commands.contains(where: controller.canPerform),
              acrossConnections.map { "\($0.connection.name): \($0.tables.map(\.name))" } ?? "")
        workspace.treeSelections = [.node(other.connection.id, node("orders")), .node(other.connection.id, node("items"))]
        workspace.treeSelection = .node(other.connection.id, node("items"))
        let several = controller.openMaintenance(.optimize)
        several?.close()
        check("mysql admin: …and with several of one connection’s, they act on them all",
              several?.connection === other.connection && several?.tables.map(\.name) == ["orders", "items"],
              several.map { "\($0.connection.name): \($0.tables.map(\.name))" } ?? "no sheet")
        workspace.treeSelections = []
        if let tab = workspace.tab(of: tab) { workspace.removeTab(tab.id) }
    }
}

extension SelfTest {
    // MARK: Tabs left while they read

    /// A tool's tab left while it reads (its view's task is cancelled) counts as not read, so it reads again as it shows
    /// rather than say the server has nothing; one whose connection was lost says that.
    private static func checkMySQLToolsLeftMidLoad(_ controller: MySQLWindowController, server: MadeUpMySQLServer, connection: RelationalOpenConnection) async {
        let workspace = controller.workspace
        /// A tool, whether it counts as read, its problem and its reading.
        typealias Tool = (name: String, isRead: () -> Bool, problem: () -> String?, load: () async -> Void)
        func tools() -> [Tool] {
            let variables = MySQLServerVariablesModel(connection: connection), accounts = MySQLAccountsModel(connection: connection)
            let privileges = MySQLDatabasePrivilegesModel(connection: connection, database: "shop")
            let logs = MySQLServerLogsModel(connection: connection, log: .slow), replication = MySQLReplicationModel(connection: connection)
            let top = MySQLTopQueriesModel(connection: connection), health = MySQLTableHealthModel(connection: connection, database: "shop")
            return [("Server Variables", { variables.hasLoaded }, { variables.problem }, { await variables.load() }),
                    ("Accounts and Roles", { accounts.hasLoaded }, { accounts.problem }, { await accounts.load() }),
                    ("Privileges", { privileges.hasLoaded }, { privileges.problem }, { await privileges.load() }),
                    ("Server Logs", { logs.loaded.contains(.slow) }, { logs.problem }, { await logs.load() }),
                    ("Replication", { replication.hasLoaded }, { replication.problem }, { await replication.load() }),
                    ("Top Queries", { top.hasLoaded }, { top.problem }, { await top.load() }),
                    ("Table Health", { health.loaded.contains(.sizes) }, { health.problem }, { await health.load() })]
        }
        var counted: [String] = [], unread: [String] = []
        for tool in tools() {
            // A cancelled reading throws, or its answer ends early, without an error.
            for throwing in [true, false] {
                server.forgetSent()
                server.respond { _ in
                    do { try await Task.sleep(for: .seconds(60)) } catch { if throwing { throw error } }
                    return []
                }
                let reading = Task { await tool.load() }
                _ = await waitFor(5) { !server.sent.isEmpty }
                reading.cancel()
                await reading.value
                if tool.isRead() || tool.problem() != nil { counted.append(tool.name + (throwing ? "" : " (ended early)") + (tool.problem().map { ": " + $0 } ?? "")) }
            }
            server.respond(nil)
            await tool.load()
            if !tool.isRead() { unread.append(tool.name) }
        }
        check("mysql admin: a tool’s tab left while it reads counts as not read, and reads again", counted.isEmpty && unread.isEmpty,
              "counted as read: \(counted.joined(separator: ", ")) · not read after: \(unread.joined(separator: ", "))")

        // The same in the window: Replication left for another tab, then shown again.
        server.forgetSent()
        server.respond { _ in
            try await Task.sleep(for: .seconds(60))
            return []
        }
        let replication = controller.openReplication(on: connection)
        let started = await waitFor(5) { !server.sent.isEmpty }
        controller.openInnoDBStatus(on: connection)
        let left = await waitFor(5) { replication?.isLoading == false }
        let readWhileLeft = replication?.hasLoaded ?? true
        server.respond(nil)
        controller.openReplication(on: connection)
        let readAgain = await waitFor(5) { replication?.hasLoaded == true }
        check("mysql admin: …as Replication does in the window, once its tab shows again", started && left && !readWhileLeft && readAgain,
              "started \(started), left \(left), counted as read \(readWhileLeft), read again \(readAgain)")

        // The connection lost while a tab reads.
        server.respond { _ in throw DatabaseError.connection(message: "The self-test dropped the connection.") }
        let variables = MySQLServerVariablesModel(connection: connection)
        await variables.load()
        check("mysql admin: a tab whose reading ended with the connection says it isn’t open, and isn’t read yet",
              connection.wasLost && !variables.hasLoaded && variables.problem == mySQLServerNotConnected, variables.problem ?? "no problem")
        server.respond(nil)
        connection.start()
        _ = await waitFor(10) { connection.session != nil && connection.databases != nil }
        workspace.closeTabs { $0.connection === connection }
    }
}

extension SelfTest {
    // MARK: Readings that overtake each other

    /// When a tab reads again while it still reads (another log, order or filter chosen, ⌘R), the newer reading's answer is
    /// the one it keeps, though the older one's arrives last.
    private static func checkMySQLOverlappingReadings(server: MadeUpMySQLServer, connection: RelationalOpenConnection) async {
        let logs = MySQLServerLogsModel(connection: connection, log: .slow), accounts = MySQLAccountsModel(connection: connection)
        let top = MySQLTopQueriesModel(connection: connection), health = MySQLTableHealthModel(connection: connection, database: "shop")
        /// A tool, the statement it reads with, a row of its answer by what it names, its reading, and what it then lists.
        typealias Tool = (name: String, statement: String, columns: [String], row: @Sendable (String) -> RelationalRow, load: () async -> Void, listed: () -> [String])
        let tools: [Tool] = [
            ("Server Logs", "FROM mysql.slow_log", ["sql_text"], { [$0] }, { await logs.load() }, { logs.slowEntries.map(\.sql) }),
            ("Accounts and Roles", "FROM mysql.user", ["user", "host", "plugin"], { [$0, "%", "caching_sha2_password"] }, { await accounts.load() },
             { accounts.accounts.map(\.name.user) }),
            ("Top Queries", "events_statements_summary_by_digest", ["digest", "digest_text", "count"], { [$0, $0, "1"] }, { await top.load() },
             { top.digests.compactMap(\.text) }),
            ("Table Health", "FROM information_schema.TABLES", ["db", "table_name"], { ["shop", $0] }, { await health.load() }, { health.sizes.map(\.table) }),
        ]
        var wrong: [String] = []
        for tool in tools {
            let (statement, columns, row) = (tool.statement, tool.columns, tool.row)
            let readings = OSAllocatedUnfairLock(initialState: 0), answered = OSAllocatedUnfairLock(initialState: false)
            server.respond { sql in
                if sql.contains("@@log_output") { return MadeUpMySQLServer.rows(["log_output", "slow_log"], [["TABLE", "1"]]) }
                guard sql.contains(statement) else { return [] }
                let number = readings.withLock { count in
                    count += 1
                    return count
                }
                // The first reading's answer comes after the second's.
                while number == 1, !answered.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
                return MadeUpMySQLServer.rows(columns, [row(number == 1 ? "older" : "newer")])
            }
            let older = Task { await tool.load() }
            _ = await waitFor(5) { readings.withLock { $0 } == 1 }
            await tool.load()
            let between = tool.listed()
            answered.withLock { $0 = true }
            await older.value
            if between != ["newer"] || tool.listed() != ["newer"] { wrong.append("\(tool.name): \(between), then \(tool.listed())") }
        }
        server.respond(nil)
        check("mysql admin: a tool that reads again while it still reads keeps the newer answer, though the older one’s comes last", wrong.isEmpty,
              wrong.joined(separator: " · "))
    }

    /// A refresh cancelled while another goes on ends at once, rather than turn in place until the other does.
    private static func checkMySQLCancelledRefresh(server: MadeUpMySQLServer, connection: RelationalOpenConnection) async {
        let processes = MySQLProcessesModel(connection: connection), locks = MySQLLocksModel(connection: connection)
        let status = MySQLServerStatusModel(connection: connection)
        let tools: [(name: String, tick: () async -> Void)] = [("Processes", { await processes.tick() }), ("Locks", { await locks.tick() }),
                                                              ("Server Status", { await status.tick() })]
        final class Ending { var hasEnded = false }
        var late: [String] = []
        for tool in tools {
            server.forgetSent()
            server.respond { _ in
                try await Task.sleep(for: .seconds(60))
                return []
            }
            let going = Task { await tool.tick() }
            _ = await waitFor(5) { !server.sent.isEmpty }
            let ending = Ending()
            let cancelled = Task {
                await tool.tick()
                ending.hasEnded = true
            }
            cancelled.cancel()
            if !(await waitFor(1) { ending.hasEnded }) { late.append(tool.name) }
            going.cancel()
            await going.value
            await cancelled.value
        }
        server.respond(nil)
        check("mysql admin: a refresh cancelled while another goes on ends at once", late.isEmpty, late.joined(separator: ", "))
    }
}

extension SelfTest {
    // MARK: Changes whose reading back fails

    /// After a change, a tool says what the server has now only once it read that back; when the reading fails, it says the
    /// server took the change, and the bar says why it couldn't be read, over what was read before.
    private static func checkMySQLNoticesAfterFailedReading(_ controller: MySQLWindowController, server: MadeUpMySQLServer,
                                                            connection: RelationalOpenConnection) async {
        let fails = OSAllocatedUnfairLock(initialState: false)
        let refusal = "The self-test refused the reading."
        server.respond { sql in
            if sql.hasPrefix("SET ") || sql.hasPrefix("ALTER ") { return [] }
            return fails.withLock { $0 } ? MadeUpMySQLServer.refused(refusal, number: 1105) : MadeUpMySQLServer.administration(sql)
        }
        func setFailing(_ failing: Bool) { fails.withLock { $0 = failing } }

        var said: [String] = []
        var wrong: [String] = []
        /// What a tool said once its change was made and the reading back failed.
        func note(_ tool: String, _ notice: (text: String, isError: Bool)?, problem: String?, keepsEarlier: Bool) {
            said.append("\(tool): \(notice?.text ?? "nothing")")
            if notice?.text.hasPrefix("The server took the change") != true || notice?.isError != false || problem != refusal || !keepsEarlier {
                wrong.append("\(tool): \(notice?.text ?? "nothing") (problem \(problem ?? "none"), shows what was read before: \(keepsEarlier))")
            }
        }
        if let variables = controller.openVariables(on: connection) {
            await variables.load()
            variables.selection = "max_connections"
            variables.editSelected()
            let edit = MySQLVariableEditState.shown
            edit?.value = "200"
            setFailing(true)
            _ = await edit?.apply()
            _ = await waitFor(5) { variables.notice != nil }
            note("Server Variables", variables.notice, problem: variables.problem, keepsEarlier: variables.variables.count == 1)
            edit?.close()
            setFailing(false)
        }
        if let logs = controller.openLogs(on: connection, log: .slow) {
            await logs.load()
            logs.turnOff()
            let review = MySQLServerChangeReview.shown
            setFailing(true)
            _ = await review?.run()
            _ = await waitFor(5) { logs.notice != nil }
            note("Server Logs", logs.notice, problem: logs.problem, keepsEarlier: logs.slowEntries.count == 1)
            review?.close()
            setFailing(false)
        }
        if let properties = controller.openDatabaseProperties(of: "shop", on: connection) {
            await properties.load()
            properties.collation = "utf8mb4_bin"
            properties.apply()
            let review = MySQLServerChangeReview.shown
            setFailing(true)
            _ = await review?.run()
            _ = await waitFor(5) { properties.notice != nil }
            note("Database Properties", properties.notice, problem: properties.problem, keepsEarlier: properties.facts != nil)
            review?.close()
            setFailing(false)
        }
        check("mysql admin: after a change whose reading back fails, the tools say the server took it, not the values read before it, and why they couldn’t read",
              said.count == 3 && wrong.isEmpty, wrong.isEmpty ? said.joined(separator: " · ") : wrong.joined(separator: " · "))
        server.respond(nil)
        controller.workspace.closeTabs { $0.connection === connection }
    }
}

extension SelfTest {
    // MARK: Refusals

    /// A change refused for want of a privilege on one database or table, or one that depends on the account or role it's
    /// about, leaves the rest of its area as it was; a privilege on the whole server turns the area read-only.
    private static func checkMySQLRefusalsOfOneObject(server: MadeUpMySQLServer, connection: RelationalOpenConnection) async {
        let access = MySQLServerAccess.of(connection)
        /// Runs a change the server refuses: what the area says after it ("not refused" when it wasn't).
        func refused(_ statement: String, _ number: Int, _ message: String, in area: MySQLServerAccess.Area) async -> String? {
            server.respond { sql in sql == statement ? MadeUpMySQLServer.refused(message, number: number) : [] }
            let review = MySQLServerChangeReview(title: "", message: "", actionTitle: "Apply", connection: connection, area: area,
                                                 change: MySQLServerAdminChange(statements: [statement], privilegeAdvice: "What it needs."))
            _ = await review.run()
            return review.runner.problem?.hasPrefix("What it needs.") == true ? access.refusal(area) : "not refused"
        }
        func denied(_ privilege: String) -> String { "Access denied; you need (at least one of) the \(privilege) privilege(s) for this operation" }
        let one = [await refused("ALTER DATABASE `crm` COLLATE utf8mb4_bin", 1044, "Access denied for user 'app'@'%' to database 'crm'", in: .databases),
                   await refused("ALTER TABLE `crm`.`leads` DROP INDEX `by_name`", 1142, "INDEX command denied to user 'app'@'%' for table 'leads'", in: .maintenance),
                   await refused("ALTER USER `rdsadmin`@`localhost` ACCOUNT LOCK", 1227, denied("SYSTEM_USER"), in: .accounts),
                   await refused("GRANT `ops`@`%` TO `app`@`%`", 1227, denied("WITH ADMIN, ROLE_ADMIN, SUPER"), in: .accounts)]
        check("mysql admin: a change refused about one database, table, account or role leaves the rest of its area as it was", one.allSatisfy { $0 == nil },
              one.map { $0 ?? "as it was" }.joined(separator: " | "))
        let whole = await refused("CREATE USER `new`@`%`", 1227, denied("CREATE USER"), in: .accounts)
        check("mysql admin: …and one refused for want of a privilege on the whole server turns it read-only, saying what’s needed",
              whole?.contains("What it needs.") == true && MySQLAccountsModel(connection: connection).tabRefusal == whole, whole ?? "as it was")
        server.respond(nil)
    }

    // MARK: Logs and properties

    /// A slow query log that's off keeps the rows it wrote to its table, so Empty Log… is offered beside Turn On….
    private static func checkMySQLLogTurnedOff(_ controller: MySQLWindowController, server: MadeUpMySQLServer, connection: RelationalOpenConnection) async {
        server.respond { sql in MadeUpMySQLServer.administration(sql, slowLogIsOn: false) }
        guard let logs = controller.openLogs(on: connection, log: .slow) else {
            check("mysql admin: Server Logs opens on a made-up server", false)
            return
        }
        await logs.load()
        logs.rotate()
        let review = MySQLServerChangeReview.shown
        check("mysql admin: a slow query log that’s off offers Empty Log… beside Turn On…, since its table keeps the rows it wrote",
              logs.unavailableReason != nil && logs.turnOnChange != nil && review?.change.statements == ["TRUNCATE TABLE mysql.slow_log"] && review?.canApply == true,
              logs.rotateRefusal ?? review?.change.statements.joined(separator: "; ") ?? "no review")
        review?.close()
        server.respond(nil)
        controller.workspace.closeTabs { $0.connection === connection }
    }

    /// Reading Database Properties again (⌘R, the tab shown again) keeps what was chosen but not applied.
    private static func checkMySQLChoicesNotApplied(server: MadeUpMySQLServer, connection: RelationalOpenConnection) async {
        server.respond { sql in MadeUpMySQLServer.administration(sql) }
        let properties = MySQLDatabasePropertiesModel(connection: connection, database: "shop")
        await properties.load()
        properties.collation = "utf8mb4_bin"
        properties.readOnly = true
        await properties.load()
        check("mysql admin: reading Database Properties again keeps the collation and Read Only chosen but not applied",
              properties.collation == "utf8mb4_bin" && properties.readOnly && properties.characterSet == "utf8mb4" && properties.facts?.collation == "utf8mb4_0900_ai_ci",
              "\(properties.characterSet), \(properties.collation), read-only \(properties.readOnly)")
        server.respond(nil)
    }

    // MARK: Amazon RDS

    /// On Amazon RDS for MySQL, known by its host's name or by RDS's own account, the tools name the instance's DB parameter
    /// group where nobody may SET GLOBAL, offer no Turn On…, and rotate the logs with RDS's procedures.
    private static func checkMySQLOnAmazonRDS(app: AppModel, _ controller: MySQLWindowController) async {
        let workspace = controller.workspace
        // Behind a tunnel, the server said it's RDS's as PuggleDB signed in (where it keeps its data); an account that can't
        // read accounts is refused mysql.user, which the tools don't ask.
        let named = MadeUpMySQLServer("Self-Test RDS", host: "shop.c0ffee123abc.us-east-1.rds.amazonaws.com")
        let hidden = MadeUpMySQLServer("Self-Test RDS Tunnel", info: MySQLServerInfo(versionString: "8.4.7", currentUser: "admin@%", isAmazonRDS: true))
        for server in [named, hidden] {
            let isHidden = server === hidden
            server.respond { sql in
                if sql.contains("mysql.user") {
                    return MadeUpMySQLServer.refused("SELECT command denied to user 'admin'@'%' for table 'user'", number: 1142)
                }
                if sql.hasPrefix("SET GLOBAL") {
                    return MadeUpMySQLServer.refused("Access denied; you need (at least one of) the SUPER or SYSTEM_VARIABLES_ADMIN privilege(s) for this operation",
                                                     number: 1227)
                }
                return MadeUpMySQLServer.administration(sql, slowLogIsOn: false)
            }
            guard let connection = await server.connect(app: app, in: workspace) else {
                check("mysql admin: a made-up Amazon RDS server connects", false)
                continue
            }
            let logs = MySQLServerLogsModel(connection: connection, log: .slow), variables = MySQLServerVariablesModel(connection: connection)
            await logs.load()
            logs.rotate()
            let rotate = MySQLServerChangeReview.shown?.change.statements ?? []
            MySQLServerChangeReview.shown?.close()
            check("mysql admin: on Amazon RDS (\(isHidden ? "what it said as PuggleDB signed in" : "its host’s name")), a log that’s off names the parameter group and no Turn On…, and Rotate… calls RDS’s procedure, without asking for RDS’s accounts",
                  logs.unavailableReason?.contains("DB parameter group in Amazon RDS") == true && logs.turnOnChange == nil && logs.turnOffChange == nil
                      && rotate == ["CALL mysql.rds_rotate_slow_log"] && !server.sent.contains { $0.contains("mysql.user") },
                  (logs.unavailableReason ?? "readable") + " · " + rotate.joined(separator: "; ") + " · " + server.sent.filter { $0.contains("mysql.user") }.joined(separator: "; "))
            await variables.load()
            variables.selection = "max_connections"
            variables.editSelected()
            let edit = MySQLVariableEditState.shown
            edit?.value = "200"
            _ = await edit?.apply()
            check("mysql admin: …and a refused SET GLOBAL names the parameter group too, not a GRANT nobody on RDS can make",
                  edit?.runner.problem?.contains("max_connections in the instance’s DB parameter group") == true && edit?.runner.problem?.contains("GRANT") == false,
                  edit?.runner.problem ?? "no problem")
            edit?.close()
            workspace.disconnect(server.saved.id)
            await app.library.delete([server.saved.id])
        }
    }

    // MARK: Connections lost

    /// Loses a connection, and makes it anew with another session.
    private static func reconnect(_ connection: RelationalOpenConnection, to server: MadeUpMySQLServer) async {
        server.respond { sql in MadeUpMySQLServer.administration(sql) }
        if connection.session != nil { connection.noteFailure(DatabaseError.connection(message: "The self-test dropped the connection.")) }
        connection.start()
        _ = await waitFor(10) { connection.session != nil && connection.databases != nil }
    }

    /// A connection lost while a table's maintenance runs is said in its sheet, which would go quiet otherwise.
    private static func checkMySQLMaintenanceLosingItsConnection(server: MadeUpMySQLServer, connection: RelationalOpenConnection) async {
        let maintenance = MySQLMaintenanceState(connection: connection, tables: [RelationalObjectRef(database: "shop", schema: "", name: "orders")], operation: .check)
        server.respond { _ in throw DatabaseError.connection(message: "The self-test dropped the connection.") }
        await maintenance.run()
        check("mysql admin: a connection lost while a table’s maintenance runs is said in its sheet", connection.wasLost && maintenance.problem?.contains("lost") == true,
              maintenance.problem ?? "nothing")
        await reconnect(connection, to: server)
        server.respond(nil)
    }

    /// A connection made anew (perhaps to another instance) since Processes listed its connections, paused, stops none of
    /// them: their IDs may be others' there.
    private static func checkMySQLProcessesAfterReconnecting(_ controller: MySQLWindowController, server: MadeUpMySQLServer,
                                                             connection: RelationalOpenConnection) async {
        server.respond { sql in MadeUpMySQLServer.administration(sql) }
        guard let processes = controller.openProcesses(on: connection) else {
            check("mysql admin: Processes opens on a made-up server", false)
            return
        }
        processes.polling.isPaused = true
        await processes.tick()
        processes.selection = [43]
        check("mysql admin: a sleeping connection can be closed, but has no statement to stop",
              processes.killRefusal == nil && processes.killQueryRefusal?.contains("isn’t running a statement") == true
                  && !controller.canPerform(#selector(MySQLWindowController.killMySQLQuery(_:)))
                  && controller.canPerform(#selector(MySQLWindowController.killMySQLConnection(_:))),
              "\(processes.killRefusal ?? "can be closed") · \(processes.killQueryRefusal ?? "can be stopped")")
        processes.selection = [42]
        let before = processes.killRefusal
        processes.killConnection()
        let review = MySQLServerChangeReview.shown
        await reconnect(connection, to: server)
        server.forgetSent()
        let after = processes.killRefusal
        _ = await review?.run()
        let sent = server.sent.filter { $0.hasPrefix("KILL") }
        review?.close()
        check("mysql admin: Processes, paused, stops none of the connections it listed before a reconnect, not even from the sheet open since",
              before == nil && review != nil && after != nil && sent.isEmpty, "\(before ?? "can be stopped") · \(after ?? "can be stopped") · sent \(sent)")
        await processes.tick()
        processes.selection = [42]
        check("mysql admin: …and can again once it has read them anew", processes.killRefusal == nil, processes.killRefusal ?? "")
        server.respond(nil)
        controller.workspace.closeTabs { $0.connection === connection }
    }
}

/// A made-up MySQL server for the checks: a saved MySQL connection and the sessions it's connected with, each a
/// `MadeUpMySQLSession` answering as `respond` says now.
@MainActor
final class MadeUpMySQLServer {
    let name: String
    let saved: SavedConnection
    private let state = MadeUpMySQLState()

    init(_ name: String, kind: DatabaseKind = .mySQL, host: String = "db.pugshop.example", isReadOnly: Bool = false, environment: MySQLEnvironment = .unspecified,
         info: MySQLServerInfo = MySQLServerInfo(versionString: "8.4.7", currentUser: "admin@%")) {
        self.name = name
        saved = SavedConnection(mySQL: MySQLProfile(name: name, kind: kind, host: host, authentication: .password(user: "admin"), environment: environment,
                                                    isReadOnly: isReadOnly))
        state.info = info
    }

    /// Every statement sent since `forgetSent()`, in order.
    var sent: [String] { state.sent }

    func forgetSent() { state.sent = [] }

    /// How the server answers from now on: the events for a statement, after waiting as long as it likes; a throw fails the
    /// statement's stream. Nil answers everything with nothing (no rows, no error).
    func respond(_ responder: MadeUpMySQLState.Responder?) { state.responder = responder }

    /// The password its sessions were told to sign in with from now on (`MySQLSession.usePassword`).
    var newPassword: String? { state.newPassword }

    /// The databases it has from now on.
    func setDatabases(_ databases: [RelationalDatabase]) { state.databases = databases }

    /// Whether its connections say a transaction is open, from now on.
    func setInTransaction(_ isInTransaction: Bool) { state.isInTransaction = isInTransaction }

    /// Whether the connections it opens from now on say the server knows them by the numbers they were given
    /// (`MySQLConnection.keepsConnectionID`): false as behind something that numbers connections its own way.
    func setKeepsConnectionIDs(_ keeps: Bool) { state.keepsConnectionIDs = keeps }

    /// Connects in a window; nil when it doesn't.
    func connect(app: AppModel, in workspace: RelationalWorkspaceModel) async -> RelationalOpenConnection? {
        try? await app.library.save(saved, secrets: ConnectionSecrets(password: "pug"))
        let connection = workspace.connect(saved, using: MadeUpMySQLSessions(state: state))
        return await SelfTest.waitFor(10) { connection.session != nil && connection.databases != nil } ? connection : nil
    }

    /// The events of a result set whose values are all text.
    nonisolated static func rows(_ columns: [String], _ rows: [RelationalRow]) -> [RelationalEvent] {
        [.columns(columns.map { RelationalColumn(name: $0, type: RelationalColumnType(name: "varchar(255)", category: .text)) }),
         .rows(RelationalRowBatch(rows: rows)), .resultEnded(rowCount: rows.count, summary: "")]
    }

    /// The answers the administration tools' readings get: one variable, the slow log on (or off) and written to its table,
    /// with one statement, a database's defaults, and two connections of another program's, 42 running a statement and 43
    /// sleeping. Nothing for anything else.
    nonisolated static func administration(_ sql: String, slowLogIsOn: Bool = true) -> [RelationalEvent] {
        if sql.contains("performance_schema.variables_info") {
            return rows(["name", "global_value", "session_value", "source"], [["max_connections", "151", "151", "COMPILED"]])
        }
        if sql.contains("@@log_output") { return rows(["log_output", "slow_log"], [["TABLE", slowLogIsOn ? "1" : "0"]]) }
        if sql.contains("FROM mysql.slow_log") { return rows(["sql_text"], [["SELECT 1"]]) }
        if sql.contains("information_schema.SCHEMATA s") {
            return rows(["charset", "collation", "encryption", "options", "tables", "views", "routines", "bytes"],
                        [["utf8mb4", "utf8mb4_0900_ai_ci", "NO", "", "2", "0", "0", "32768"]])
        }
        if sql.contains("information_schema.CHARACTER_SETS") {
            return rows(["name", "collation", "description"], [["utf8mb4", "utf8mb4_0900_ai_ci", "UTF-8 Unicode"]])
        }
        if sql.contains("information_schema.COLLATIONS") {
            return rows(["name", "charset"], [["utf8mb4_0900_ai_ci", "utf8mb4"], ["utf8mb4_bin", "utf8mb4"]])
        }
        if sql.contains("performance_schema.processlist") {
            return rows(["id", "user", "host", "db", "command", "seconds", "state", "info", "is_own"],
                        [["42", "app", "10.0.0.9:4711", "shop", "Query", "3", "executing", "SELECT SLEEP(60)", "0"],
                         ["43", "app", "10.0.0.9:4712", "shop", "Sleep", "12", nil, nil, "0"]])
        }
        return []
    }

    /// The events of a statement the server refuses.
    nonisolated static func refused(_ message: String, number: Int) -> [RelationalEvent] {
        [.message(RelationalMessage(severity: .error, code: "HY000", number: number, message: message))]
    }
}

/// What a made-up server's sessions share, on any thread.
nonisolated final class MadeUpMySQLState: @unchecked Sendable {
    // Unchecked: everything is only touched under `lock`.
    typealias Responder = @concurrent @Sendable (_ sql: String) async throws -> [RelationalEvent]

    private let lock = NSLock()
    private var currentInfo = MySQLServerInfo()
    private var currentDatabases = [RelationalDatabase(name: "shop")]
    private var currentResponder: Responder?
    private var currentNewPassword: String?
    private var currentInTransaction = false
    private var currentKeepsConnectionIDs = true
    private var log: [String] = []
    private var connections: UInt32 = 100

    var info: MySQLServerInfo {
        get { lock.withLock { currentInfo } }
        set { lock.withLock { currentInfo = newValue } }
    }

    var databases: [RelationalDatabase] {
        get { lock.withLock { currentDatabases } }
        set { lock.withLock { currentDatabases = newValue } }
    }

    var newPassword: String? {
        get { lock.withLock { currentNewPassword } }
        set { lock.withLock { currentNewPassword = newValue } }
    }

    var isInTransaction: Bool {
        get { lock.withLock { currentInTransaction } }
        set { lock.withLock { currentInTransaction = newValue } }
    }

    var keepsConnectionIDs: Bool {
        get { lock.withLock { currentKeepsConnectionIDs } }
        set { lock.withLock { currentKeepsConnectionIDs = newValue } }
    }

    var responder: Responder? {
        get { lock.withLock { currentResponder } }
        set { lock.withLock { currentResponder = newValue } }
    }

    var sent: [String] {
        get { lock.withLock { log } }
        set { lock.withLock { log = newValue } }
    }

    func note(_ sql: String) { lock.withLock { log.append(sql) } }

    func nextConnectionID() -> UInt32 {
        lock.withLock {
            connections += 1
            return connections
        }
    }
}

/// Connects to a made-up server: a new session each time.
nonisolated struct MadeUpMySQLSessions: RelationalConnecting {
    let state: MadeUpMySQLState

    func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        RelationalTestResult(serverDescription: state.info.serverDescription)
    }

    func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        MadeUpMySQLSession(profile: saved.mySQL ?? MySQLProfile(), state: state)
    }
}

/// A MySQL session with no server behind it: every run goes to its made-up server's responder and is recorded. A run
/// streams as the client's does: its answer is made as the stream is iterated, so a cancelled reading cancels it.
nonisolated final class MadeUpMySQLSession: MySQLSession, @unchecked Sendable {
    // Unchecked: nothing in it changes but `state`, which locks.
    let profile: MySQLProfile
    let server: MySQLServerInfo
    private let state: MadeUpMySQLState

    init(profile: MySQLProfile, state: MadeUpMySQLState) {
        self.profile = profile
        self.state = state
        server = state.info
    }

    var aurora: AuroraInstanceInfo? { get async { nil } }

    func refreshAurora() async throws {}

    var kind: DatabaseKind { profile.kind }
    var dialect: any RelationalDialect { MySQLDialect(server: server) }
    var serverDescription: String { server.serverDescription }
    var serverVersion: String { server.versionString }
    var user: String { "admin" }
    var isReadOnly: Bool { profile.isReadOnly }
    var defaultDatabase: String { profile.database }

    func databases() async throws -> [RelationalDatabase] { state.databases }

    func usePassword(_ password: String) { state.newPassword = password }

    func withConnection<T: Sendable>(to database: String, _ body: @concurrent @Sendable (any RelationalConnection) async throws -> T) async throws -> T {
        try await body(connection(to: database))
    }

    func openConnection(to database: String) async throws -> any RelationalConnection { connection(to: database) }

    func openConnection(database: String?) async throws -> any MySQLConnection { connection(to: database ?? "") }

    func disconnect() async {}

    private func connection(to database: String) -> MadeUpMySQLConnection {
        MadeUpMySQLConnection(database: database, connectionID: state.nextConnectionID(), state: state)
    }
}

/// A connection of a made-up session.
nonisolated final class MadeUpMySQLConnection: MySQLConnection, @unchecked Sendable {
    // Unchecked: nothing in it changes but `state`, which locks.
    let database: String
    let connectionID: UInt32
    let keepsConnectionID: Bool
    private let state: MadeUpMySQLState

    init(database: String, connectionID: UInt32, state: MadeUpMySQLState) {
        self.database = database
        self.connectionID = connectionID
        keepsConnectionID = state.keepsConnectionIDs
        self.state = state
    }

    var transactionStatus: RelationalTransactionStatus { get async { state.isInTransaction ? .inTransaction : .idle } }
    var currentDatabase: String { get async { database } }
    var serverStatus: MySQLServerStatus { get async { [.autocommit] } }
    var fetchesWarnings: Bool { get async { false } }

    func setFetchesWarnings(_ fetches: Bool) async {}
    func setLocalFileProvider(_ provider: (@concurrent @Sendable (String) async throws -> AsyncThrowingStream<Data, any Error>)?) async {}
    func apply(_ options: MySQLSessionOptions) async throws {}
    func reset() async throws {}
    func ping() async throws {}
    func cancel() async {}
    func setMessageHandler(_ handler: (@Sendable (RelationalMessage) -> Void)?) async {}
    func close() async {}

    func run(_ sql: String, parameters: [RelationalParameter], options: RelationalExecuteOptions) -> AsyncThrowingStream<RelationalEvent, any Error> {
        let answer = MadeUpMySQLAnswer(sql: sql, state: state)
        return AsyncThrowingStream(unfolding: { try await answer.next() })
    }
}

/// One run's answer, asked for as its stream is first iterated, then handed over an event at a time.
private actor MadeUpMySQLAnswer {
    private let sql: String
    private let state: MadeUpMySQLState
    private var events: [RelationalEvent]?

    init(sql: String, state: MadeUpMySQLState) {
        self.sql = sql
        self.state = state
    }

    func next() async throws -> RelationalEvent? {
        if events == nil {
            state.note(sql)
            events = try await state.responder?(sql) ?? [.rowsAffected(0, summary: "")]
        }
        return events?.isEmpty == false ? events?.removeFirst() : nil
    }
}
#endif
