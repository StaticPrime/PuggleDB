#if DEBUG
import AppKit
import PuggleDBKit

/// The Aurora workflow's steps once its connection is open in a MySQL window (see SelfTest+AuroraWorkflow.swift), through
/// the Aurora stand-in: the explorer; the Aurora view with the writer and the reader; a console query; AWS refusing the
/// connection's keys, and Edit AWS Keys… to put them right; a table edit saved; Fail Over… from the view, after which the
/// window reconnects to the new writer by itself and a console's open transaction says it was rolled back; a pause and its
/// wake-ups (Test Connection, connecting, a console's first run);
/// Set Up IAM Sign-In…; a second connection to the reader endpoint (by the managed secret when the cluster has one),
/// which refuses a write with the read-only sentence; a MySQL connection to the writer endpoint, made an Amazon Aurora
/// MySQL one from its cluster view; and a `mysql://` link pasted on Aurora's tile, which keeps Aurora's TLS and passes
/// Test Connection.
///
/// Wake-ups need the stand-in's serverless cluster (puggledb-test) with a short auto-pause and a wake-up of 4 seconds
/// or more, and pooled connections that close soon (`-DBMySQLPoolIdleSeconds`), as README.md (Tests) runs them. Objects
/// are named `puggledb_t_…` and dropped.
extension SelfTest {
    static func checkAuroraWorkflowConnected(app: AppModel, controller: MySQLWindowController, connection: RelationalOpenConnection,
                                             cluster: AuroraCluster) async {
        guard let window = controller.window else { return }
        let workspace = controller.workspace
        let stamp = String(UInt32(Date().timeIntervalSince1970), radix: 16)
        let table = "puggledb_t_aurora_" + stamp
        await checkAuroraExplorer(controller: controller, connection: connection)
        guard let model = await checkAuroraView(controller: controller, connection: connection, cluster: cluster, window: window) else { return }
        await checkAuroraConsoleQuery(workspace: workspace, connection: connection)
        await checkAuroraRefusedKeys(app: app, controller: controller, connection: connection, model: model, window: window)
        let made = await checkAuroraTableEdit(workspace: workspace, connection: connection, cluster: cluster, table: table)
        await checkAuroraFailover(controller: controller, connection: connection, model: model, window: window)
        await checkAuroraIAMSetup(controller: controller, connection: connection, window: window, user: "puggledb_t_iam_" + stamp)
        // What the IAM user may not do (drop the table, a user) is done as the master user, on the new writer.
        if let master = await masterSession(for: cluster) {
            if made { _ = try? await master.withConnection(to: "pugshop") { try await $0.execute("DROP TABLE IF EXISTS `\(table)`") } }
            _ = try? await master.withConnection(to: "") { try await $0.execute("DROP USER IF EXISTS `puggledb_t_iam_\(stamp)`@`%`") }
            await master.disconnect()
        }
        await checkAuroraWakeUps(app: app, controller: controller, connection: connection, cluster: cluster, window: window)
        await checkAuroraReader(app: app, window: window, cluster: cluster, stamp: stamp)
        await checkAuroraFromMySQLConnection(app: app, window: window, cluster: cluster)
        await checkAuroraConnectionString(app: app, window: window, cluster: cluster)
    }

    // MARK: A MySQL connection whose server is Aurora

    /// A MySQL connection (the MySQL tile's kind) to the cluster's writer endpoint, signing in with a password over TLS
    /// verified against the stand-in's CA: its server says it's Aurora, so the window shows the badge and the topology,
    /// but the cluster view says it's a MySQL connection, with no AWS keys to ask Amazon RDS with. Make It an Aurora
    /// Connection… makes it an Amazon Aurora MySQL one (AWS settings in its host's region) and opens Aurora's editor at
    /// the keys; once they're saved and the settings close, the view reads the cluster from Amazon RDS.
    private static func checkAuroraFromMySQLConnection(app: AppModel, window: NSWindow, cluster: AuroraCluster) async {
        guard let keys = DebugLaunchOptions.auroraTestKeys, let ca = DebugLaunchOptions.auroraTestCA,
              let password = DebugLaunchOptions.rawArgument("DBMySQLPassword") else {
            check("aurora workflow: the run gives the stand-in’s AWS keys, its CA and the password, for a MySQL connection to the writer endpoint", false)
            return
        }
        let profile = MySQLProfile(id: MySQLProfile.ID(UUID()), name: "Self-Test MySQL to Aurora", kind: .mySQL, host: cluster.endpoint,
                                   authentication: .password(user: cluster.masterUsername), tlsMode: .verifyIdentity, certificateAuthorities: .custom(ca))
        let saved = SavedConnection(mySQL: profile)
        try? await app.library.save(saved, secrets: ConnectionSecrets(password: password))
        guard let controller = app.connect(saved, from: window, inNewWindow: true) as? MySQLWindowController,
              let connection = controller.workspace.connection(saved.id) else {
            check("aurora workflow: a MySQL connection to the writer endpoint opens in a MySQL window", false)
            await app.library.delete([saved.id])
            return
        }
        let connected = await waitFor(90) { connection.session != nil }
        _ = await waitFor(20) { controller.mySQL.auroraInstance(of: connection) != nil }
        check("aurora workflow: a MySQL connection to the writer endpoint finds its server is Aurora, and shows the badge and the topology",
              connected && connection.isAurora && connection.isSavedAsMySQL && controller.mySQL.auroraInstance(of: connection)?.isWriter == true,
              connection.databasesError ?? "\(connection.state)")
        controller.workspace.treeSelection = .connection(connection.id)
        guard connected, let model = controller.openAuroraCluster() else {
            check("aurora workflow: …and its cluster view opens", false)
            controller.window?.close()
            await app.library.delete([saved.id])
            return
        }
        await model.readAWSAndWait()
        check("aurora workflow: its cluster view says it’s a MySQL connection, with no AWS keys, and offers to make it an Aurora one",
              model.isMySQLConnection && model.missingKeys == AuroraConnectionSettings.noKeysSentence(saved.name) && model.cluster == nil
                  && model.actionUnavailableReason?.contains("is a MySQL connection") == true,
              model.missingKeys ?? model.awsProblem ?? "no sentence")
        model.makeAuroraConnection()
        var shown: MySQLConnectionEditorState?
        _ = await waitFor(10) {
            if case .mySQLEditor(let editor)? = ConnectionManager.shownState?.page { shown = editor }
            return shown?.tab == .cluster && shown?.draft.password == password
        }
        let switched = app.library[saved.id]?.mySQL
        check("aurora workflow: Make It an Aurora Connection… makes it Amazon Aurora MySQL’s, with AWS settings in its host’s region, and opens Aurora’s editor at the AWS keys",
              switched?.kind == .auroraMySQL && switched?.aws?.region == "us-east-1" && shown?.draft.isAurora == true && shown?.tab == .cluster,
              "\(switched?.kind.rawValue ?? "gone") \(switched?.aws?.region ?? "no AWS"); editor: \(shown.map { "\($0.draft.profile.kind.rawValue) on \($0.tab.rawValue)" } ?? "none")")
        var resaved: SavedConnection?
        if let editor = shown {
            editor.draft.accessKeyID = keys.accessKeyID
            editor.draft.awsSecretAccessKey = keys.secretAccessKey
            resaved = await editor.save()
            editor.close()
            ConnectionManager.shownState?.finishEditing(resaved, connect: false)
        }
        ConnectionManager.closeIfOpen()
        _ = await waitFor { controller.window?.attachedSheet == nil }
        let described = await waitFor(30) { model.cluster != nil }
        check("aurora workflow: once its AWS keys are saved and its settings close, the cluster view reads the cluster from Amazon RDS",
              resaved != nil && described && model.missingKeys == nil && model.cluster?.identifier == cluster.identifier && !model.isMySQLConnection,
              model.missingKeys ?? model.awsProblem ?? (shown?.problem ?? "not read"))
        controller.window?.close()
        await app.library.delete([saved.id])
    }

    // MARK: A connection string

    /// The old README's example, a `mysql://` link to the writer endpoint with `ssl-mode=VERIFY_IDENTITY`, pasted on
    /// Aurora's tile: it keeps Aurora's TLS, Verify Identity against Amazon RDS's authorities (which, in a debug build
    /// talking to the stand-in, trust its CA beside Amazon RDS's roots), and Test Connection reaches the writer with
    /// nothing changed but the password.
    private static func checkAuroraConnectionString(app: AppModel, window: NSWindow, cluster: AuroraCluster) async {
        guard let password = DebugLaunchOptions.rawArgument("DBMySQLPassword") else {
            check("aurora workflow: the run gives the password, for a pasted mysql:// link", false)
            return
        }
        ConnectionManager.show(app: app, over: window, startingWith: .newConnection)
        _ = await waitFor { window.attachedSheet != nil }
        let state = ConnectionManager.shownState
        state?.choosePasteOrManual(.auroraMySQL)
        state?.usesPastedString = true
        state?.pastedString = "mysql://\(cluster.masterUsername)@\(cluster.endpoint)/pugshop?ssl-mode=VERIFY_IDENTITY"
        state?.continueFromPaste(.auroraMySQL)
        guard case .mySQLEditor(let editor)? = state?.page else {
            check("aurora workflow: a mysql:// link pasted on Aurora’s tile opens the Aurora editor", false, state?.pasteProblem ?? "")
            ConnectionManager.closeIfOpen()
            return
        }
        let profile = editor.draft.profile
        check("aurora workflow: a mysql:// link pasted on Aurora’s tile keeps Aurora’s TLS: Verify Identity against Amazon RDS’s authorities",
              profile.kind == .auroraMySQL && profile.host == cluster.endpoint && profile.tlsMode == .verifyIdentity && profile.certificateAuthorities == .amazonRDS,
              "\(profile.kind.rawValue) \(profile.host) \(profile.tlsMode.sslModeName) \(profile.certificateAuthorities.displayName)")
        editor.draft.password = password
        editor.test()
        _ = await waitFor(90) { !editor.isTesting }
        check("aurora workflow: …and Test Connection reaches the writer with nothing changed but the password",
              editor.testFailure == nil && editor.testResult?.serverDescription.contains("Aurora") == true,
              editor.testFailure ?? editor.testResult?.serverDescription ?? "still testing")
        editor.showsTest = false
        editor.close()
        ConnectionManager.closeIfOpen()
        _ = await waitFor { window.attachedSheet == nil }
    }

    // MARK: The explorer

    private static func checkAuroraExplorer(controller: MySQLWindowController, connection: RelationalOpenConnection) async {
        guard let session = connection.session else {
            check("aurora workflow: the explorer’s checks start on a connected connection", false, "\(connection.state)")
            return
        }
        await connection.loadExplorerRoots()
        let roots = connection.explorerRoots ?? []
        let found = (try? await connection.explorerTree(for: session).search("customers", session: session, limit: 20)) ?? []
        check("aurora workflow: the explorer shows pugshop, its tables (read through Aurora) and the cluster",
              connection.database("pugshop") != nil && found.contains { $0.object?.name == "customers" && $0.object?.database == "pugshop" }
                  && roots.contains { $0.kind == "cluster" },
              "roots: \(roots.map(\.title)), found: \(found.map(\.title))")
    }

    // MARK: The Aurora view

    private static func checkAuroraView(controller: MySQLWindowController, connection: RelationalOpenConnection, cluster: AuroraCluster,
                                        window: NSWindow) async -> AuroraClusterModel? {
        let workspace = controller.workspace
        workspace.treeSelection = .connection(connection.id)
        let item = NSMenuItem(title: "", action: #selector(MySQLWindowController.showAuroraCluster(_:)), keyEquivalent: "")
        check("aurora workflow: Connection ▸ Aurora Cluster and Set Up IAM Sign-In… are on for the Aurora connection",
              controller.validateMenuItem(item) && controller.validateMenuItem(NSMenuItem(title: "", action: #selector(MySQLWindowController.setUpAuroraIAMSignIn(_:)),
                                                                                         keyEquivalent: "")))
        _ = (window.firstResponder ?? window).tryToPerform(#selector(MySQLWindowController.showAuroraCluster(_:)), with: nil)
        guard let model = controller.auroraClusterModel(of: connection) else {
            check("aurora workflow: Connection ▸ Aurora Cluster opens the cluster view", false)
            return nil
        }
        let read = await waitFor(45) { model.instance != nil && (model.cluster != nil || model.awsProblem != nil) }
        let instance = model.instance
        check("aurora workflow: the Aurora view shows, from the server, the writer this connection reached and the reader in the topology",
              read && instance?.isWriter == true && instance?.writer?.serverID == cluster.writerInstanceID && (instance?.readers.count ?? 0) >= 1
                  && instance?.readers.allSatisfy { $0.replicaLagMs != nil } == true,
              model.sqlProblem ?? instance.map { "\($0.serverID) writer \($0.isWriter), topology \($0.topology.map(\.serverID))" } ?? "unread")
        let described = model.cluster
        check("aurora workflow: the Aurora view shows, from Amazon RDS, the cluster available with its writer, reader, endpoints and instances",
              described?.status == "available" && described?.writerInstanceID == cluster.writerInstanceID
                  && described?.members.count == cluster.members.count && described?.instances.count == cluster.instances.count
                  && AuroraClusterChooserModel.endpoints(of: described ?? cluster).count >= 4 && model.missingKeys == nil,
              model.awsProblem ?? described.map { "\($0.status), \($0.members.map(\.instanceID))" } ?? "unread")
        check("aurora workflow: the badge’s click and the view agree on the writer, and Fail Over… can go to the reader",
              controller.mySQL.auroraInstance(of: connection)?.serverID == instance?.serverID && model.actionUnavailableReason == nil
                  && model.failoverTargets.map(\.id) == cluster.members.filter { !$0.isWriter }.map(\.instanceID),
              model.actionUnavailableReason ?? "\(model.failoverTargets.map(\.id))")
        return model
    }

    // MARK: A console query

    private static func checkAuroraConsoleQuery(workspace: RelationalWorkspaceModel, connection: RelationalOpenConnection) async {
        let console = workspace.openConsole(in: connection, database: "pugshop", script: "SELECT COUNT(*) AS customers FROM customers;")
        defer { workspace.closeTabs { $0.console === console } }
        if connection.consoleSupport != nil {
            console.runAll()
            let ran = await waitFor(30) { !console.isBusy && console.lastRun != nil }
            let count = console.results.first?.rows.first?.first ?? nil
            check("aurora workflow: a console query runs on Aurora’s writer", ran && console.lastRun?.outcome == .succeeded && Int(count ?? "") ?? 0 > 0,
                  console.messages.map(\.text).joined(separator: " | "))
        } else {
            // The console's MySQL support is the console area's: until it's in this build, the query goes over the
            // console's own connection, which the console opens as it would to run.
            let opened = await console.readyConnection()
            let result = try? await opened?.query("SELECT COUNT(*) AS customers FROM customers")
            let count = result?.rows.first?.first ?? nil
            check("aurora workflow: a console query runs on Aurora’s writer (over the console’s own connection: the console’s MySQL support isn’t in this build)",
                  console.connectionState == .ready && Int(count ?? "") ?? 0 > 0, "\(console.connectionState)")
        }
    }

    // MARK: Refused AWS keys

    /// AWS refusing the connection's keys, through the stand-in's AWS endpoint, which checks every request as AWS does.
    /// With a wrong secret access key saved, the cluster view says in AWS's sentence that the signature was refused; its
    /// Edit AWS Keys… opens the connection's settings on the Cluster tab with that sentence, and once the right key is
    /// saved there and the settings close, the view reads the cluster again. A failover started with an access key ID
    /// AWS doesn't know is refused the same way: the bar over the view says so and has Edit AWS Keys…, and nothing fails
    /// over. The right keys are saved again at the end.
    private static func checkAuroraRefusedKeys(app: AppModel, controller: MySQLWindowController, connection: RelationalOpenConnection,
                                               model: AuroraClusterModel, window: NSWindow) async {
        guard let keys = DebugLaunchOptions.auroraTestKeys, let saved = app.library[connection.id], let profile = saved.mySQL,
              let secrets = try? await app.library.secrets(for: connection.id), let target = model.failoverTargets.first?.id else {
            check("aurora workflow: the connection has AWS keys and a reader, to see what happens when AWS refuses the keys", false)
            return
        }

        // A wrong secret access key, saved: the cluster view.
        var wrong = secrets
        wrong.awsSecretAccessKey = "PuggleDBWrongSecretAccessKey000000000001"
        try? await app.library.save(saved, secrets: wrong)
        await model.readAWSAndWait()
        let refusal = model.awsProblem ?? ""
        check("aurora workflow: with a wrong secret access key, the cluster view says AWS refused the signature, and that the keys are why",
              model.awsProblemIsKeys && model.missingKeys == nil && refusal.contains("the secret access key doesn’t belong to the access key ID"),
              refusal.isEmpty ? "no refusal" : refusal)
        let opened = await openAuroraKeys(of: connection, model: model, saying: refusal) { $0.awsSecretAccessKey == wrong.awsSecretAccessKey }
        check("aurora workflow: …Edit AWS Keys… opens the connection’s settings on the Cluster tab, with what AWS said by the key fields",
              opened?.tab == .cluster && opened?.awsKeyProblem == refusal && opened?.draft.accessKeyID == keys.accessKeyID,
              "\(opened.map { "\($0.tab.rawValue), \($0.awsKeyProblem ?? "no sentence")" } ?? "no editor")")
        let fixed = await saveAuroraKeys(in: opened, over: window) { $0.awsSecretAccessKey = keys.secretAccessKey }
        let readAgain = await waitFor(30) { model.awsProblem == nil && !model.isReadingAWS && model.cluster != nil }
        check("aurora workflow: …and once the right key is saved and the settings close, the view reads the cluster again", fixed && readAgain
              && !model.awsProblemIsKeys, model.awsProblem ?? "not saved")

        // An access key ID AWS doesn't know: a failover that's refused.
        var unknown = saved
        var changed = profile
        changed.aws?.credentials = .accessKey(accessKeyID: "AKIAPUGGLEDBUNKNOWN1")
        unknown.settings = .mySQL(changed)
        try? await app.library.save(unknown, secrets: secrets)
        let writer = model.instance?.serverID
        await model.startFailover(to: target)
        let note = model.actionNote ?? ""
        check("aurora workflow: a failover with an access key ID AWS doesn’t know is refused, saying so, and nothing is under way",
              model.action == nil && model.actionFailed && model.actionProblemIsKeys && note.contains("AWS doesn’t recognize the access key ID"),
              note.isEmpty ? "no note" : note)
        let reopened = await openAuroraKeys(of: connection, model: model, saying: note) { $0.accessKeyID == "AKIAPUGGLEDBUNKNOWN1" }
        check("aurora workflow: …its Edit AWS Keys… opens the settings at the keys too", reopened?.tab == .cluster && reopened?.awsKeyProblem == note,
              "\(reopened.map { "\($0.tab.rawValue), \($0.awsKeyProblem ?? "no sentence")" } ?? "no editor")")
        let refixed = await saveAuroraKeys(in: reopened, over: window) { $0.accessKeyID = keys.accessKeyID }
        model.dismissActionNote()
        _ = await waitFor(30) { model.awsProblem == nil && !model.isReadingAWS }
        await model.readSQL()
        check("aurora workflow: …and with the right one saved again, the cluster is as it was: the same writer, nothing failed over",
              refixed && model.actionNote == nil && model.awsProblem == nil && model.instance?.serverID == writer && model.instance?.isWriter == true
                  && model.cluster?.writerInstanceID == writer && !controller.mySQL.follower.isFollowing(connection),
              model.awsProblem ?? model.actionNote ?? "\(model.instance?.serverID ?? "unread"), was \(writer ?? "unread")")
        // However it went, the next steps have the keys they began with.
        let left = try? await app.library.secrets(for: connection.id)
        if left != secrets || app.library[connection.id]?.mySQL?.aws != profile.aws { try? await app.library.save(saved, secrets: secrets) }
    }

    /// The view's Edit AWS Keys…, after AWS said `problem` about the keys: the connection's editor, once it shows that
    /// sentence and has read the keys from the keychain (`isRead`); nil when it doesn't open.
    private static func openAuroraKeys(of connection: RelationalOpenConnection, model: AuroraClusterModel, saying problem: String,
                                       isRead: @escaping (MySQLConnectionDraft) -> Bool) async -> MySQLConnectionEditorState? {
        model.editAWSKeys(problem: problem)
        var shown: MySQLConnectionEditorState?
        _ = await waitFor(10) {
            if case .mySQLEditor(let editor)? = ConnectionManager.shownState?.page, editor.draft.profile.id == connection.id { shown = editor }
            return shown.map { $0.awsKeyProblem == problem && isRead($0.draft) } ?? false
        }
        return shown
    }

    /// Changes the keys in the editor, saves it, and closes the settings; true once they're saved and the sheet is gone.
    private static func saveAuroraKeys(in editor: MySQLConnectionEditorState?, over window: NSWindow,
                                       change: (inout MySQLConnectionDraft) -> Void) async -> Bool {
        var resaved: SavedConnection?
        if let editor {
            change(&editor.draft)
            resaved = await editor.save()
            editor.close()
            ConnectionManager.shownState?.finishEditing(resaved, connect: false)
        }
        ConnectionManager.closeIfOpen()
        let closed = await waitFor { window.attachedSheet == nil }
        return resaved != nil && closed
    }

    // MARK: A table edit

    /// Makes a scratch table, edits a row in its table tab and saves it; true when the table was made (to drop it).
    private static func checkAuroraTableEdit(workspace: RelationalWorkspaceModel, connection: RelationalOpenConnection, cluster: AuroraCluster,
                                             table: String) async -> Bool {
        guard let session = connection.session else { return false }
        // The IAM user may change rows but not make tables: the master user makes it.
        guard let master = await masterSession(for: cluster) else {
            check("aurora workflow: the master user signs in to make a scratch table (-DBMySQLPassword)", false)
            return false
        }
        do {
            _ = try await master.withConnection(to: "pugshop") { connection in
                _ = try await connection.execute("CREATE TABLE `\(table)` (id INT PRIMARY KEY, name VARCHAR(40) NOT NULL)")
                return try await connection.execute("INSERT INTO `\(table)` VALUES (1, 'Biscuit'), (2, 'Waffles')")
            }
            await master.disconnect()
        } catch {
            await master.disconnect()
            check("aurora workflow: a scratch table is made on Aurora’s writer", false, OpenConnection.message(error))
            return false
        }
        let model = workspace.openTable(RelationalObjectRef(database: "pugshop", schema: "", name: table), in: connection)
        defer {
            model.revert()
            workspace.closeTabs { $0.table === model }
        }
        let loaded = await waitFor(30) { model.grid.rows.count == 2 }
        guard loaded, let name = model.grid.columns.firstIndex(where: { $0.name == "name" }),
              let row = model.grid.rows.firstIndex(where: { $0.values.first == "1" }) else {
            check("aurora workflow: the table tab shows the scratch table’s rows", false, model.runError ?? "\(model.grid.rows.count) rows")
            return true
        }
        _ = model.grid.setValue("Biscuit the Pug", row: row, column: name)
        let submitted = await model.submit()
        let stored = try? await session.withConnection(to: "pugshop") { try await $0.query("SELECT name FROM `\(table)` WHERE id = 1") }
        check("aurora workflow: a table edit is saved on Aurora’s writer, and read back from the server",
              submitted && !model.hasChanges && (stored?.rows.first?.first ?? nil) == "Biscuit the Pug",
              model.notice?.text ?? model.runError ?? "not saved")
        return true
    }

    // MARK: Fail Over…

    private static func checkAuroraFailover(controller: MySQLWindowController, connection: RelationalOpenConnection, model: AuroraClusterModel,
                                            window: NSWindow) async {
        let workspace = controller.workspace
        guard let before = model.instance.map(AuroraFailoverFollower.writer(in:)), let target = model.failoverTargets.first?.id,
              let clusterID = model.clusterID else {
            check("aurora workflow: the cluster has a writer and a reader to fail over to", false)
            return
        }
        // A console with a transaction open, which the failover rolls back.
        let console = workspace.openConsole(in: connection, database: "pugshop", script: "START TRANSACTION;\nSELECT COUNT(*) FROM customers;\n")
        if connection.consoleSupport != nil {
            console.runAll()
            _ = await waitFor(20) { !console.isBusy && console.lastRun != nil }
        } else if let opened = await console.readyConnection() {
            _ = try? await opened.execute("START TRANSACTION")
            _ = try? await opened.execute("SELECT COUNT(*) FROM customers")
            console.transactionStatus = await opened.transactionStatus
        }
        let hadTransaction = console.transactionStatus == .inTransaction
        // The view in front, then Connection ▸ Fail Over… from its window.
        if let tab = controller.mySQL.toolTab(.auroraCluster, in: connection) { workspace.selectedTabID = tab.id }
        workspace.treeSelection = .connection(connection.id)
        _ = (window.firstResponder ?? window).tryToPerform(#selector(MySQLWindowController.failOverAuroraCluster(_:)), with: nil)
        guard await waitFor(20, { AuroraActionRequest.shown != nil }), let request = AuroraActionRequest.shown else {
            check("aurora workflow: Fail Over… shows its sheet", false, model.actionNote ?? model.actionUnavailableReason ?? "")
            return
        }
        request.target = target
        check("aurora workflow: Fail Over… offers the reader, and shows the request it sends to Amazon RDS",
              request.choices.map(\.id) == [target] && request.requestText == "Action=FailoverDBCluster\nDBClusterIdentifier=\(clusterID)\nTargetDBInstanceIdentifier=\(target)",
              request.requestText)
        request.go()
        let typed = await answerTypedConfirmation(on: window, typing: clusterID)
        check("aurora workflow: the failover is confirmed by typing the cluster’s identifier", typed)
        guard typed else { return }
        let started = await waitFor(15) { model.action != nil || model.actionFailed }
        check("aurora workflow: Amazon RDS takes the failover", started && !model.actionFailed, model.actionNote ?? "")
        // The window follows: it reconnects, through the writer endpoint, to the new writer.
        let followed = await waitFor(100) {
            controller.mySQL.follower.lastFollowed[connection.id]?.writer == target && connection.session != nil
                && controller.mySQL.auroraInstance(of: connection)?.serverID == target && !controller.mySQL.follower.isFollowing(connection)
        }
        let notice = workspace.notices[connection.id]
        check("aurora workflow: the window reconnects by itself to the new writer, and the badge says so", followed
              && controller.mySQL.auroraInstance(of: connection)?.isWriter == true,
              notice?.text ?? controller.mySQL.auroraInstance(of: connection).map { "\($0.serverID) writer: \($0.isWriter)" } ?? "\(connection.state)")
        check("aurora workflow: a notice says Aurora failed over to the new writer and that PuggleDB reconnected to it",
              notice?.text.hasPrefix("Aurora failed over: \(target) is the cluster’s writer now (it was \(before)), and PuggleDB reconnected to it.") == true
                  && notice?.style != .progress,
              notice?.text ?? "no notice")
        check("aurora workflow: the console whose transaction was open says it was rolled back, and connects again",
              hadTransaction && console.problem?.contains("open transaction was rolled back") == true && console.transactionStatus == .idle
                  && notice?.text.contains("A console’s open transaction was rolled back.") == true,
              "had \(hadTransaction), \(console.problem ?? "no problem"), \(console.transactionStatus)")
        _ = await waitFor(15) { console.connectionState == .ready }
        let reopened = await console.readyConnection()
        let onWriter = try? await reopened?.query("SELECT @@aurora_server_id, @@innodb_read_only")
        check("aurora workflow: the console’s next run goes to the new writer",
              (onWriter?.rows.first?.first ?? nil) == target && (onWriter?.rows.first?.last ?? nil).map { $0 == "0" || $0 == "OFF" } == true,
              "\(onWriter?.rows.first ?? [])")
        workspace.closeTabs { $0.console === console }
        // The view shows the new writer, from the server and from Amazon RDS.
        let shown = await waitFor(40) { model.instance?.serverID == target && model.action == nil && model.cluster?.writerInstanceID == target }
        check("aurora workflow: the Aurora view refreshes to the new writer, and Amazon RDS’s description finishes the failover",
              shown && model.instance?.writer?.serverID == target && model.actionFailed == false,
              model.actionNote ?? "\(model.instance?.serverID ?? "unread") / \(model.cluster?.writerInstanceID ?? "unread")")
        workspace.notices[connection.id] = nil
    }

    // MARK: Set Up IAM Sign-In…

    private static func checkAuroraIAMSetup(controller: MySQLWindowController, connection: RelationalOpenConnection, window: NSWindow,
                                            user: String) async {
        controller.workspace.treeSelection = .connection(connection.id)
        _ = (window.firstResponder ?? window).tryToPerform(#selector(MySQLWindowController.setUpAuroraIAMSignIn(_:)), with: nil)
        guard await waitFor(5, { AuroraIAMSetupModel.shown != nil }), let model = AuroraIAMSetupModel.shown else {
            check("aurora workflow: Set Up IAM Sign-In… shows its sheet", false)
            return
        }
        defer { model.close() }
        model.userName = user
        model.database = "pugshop"
        model.access = .readOnly
        _ = await waitFor(20) { model.cluster != nil || model.clusterProblem != nil }
        let sql = model.sql
        check("aurora workflow: Set Up IAM Sign-In… writes the IAM user’s SQL with its grants, and knows IAM sign-in is on for the cluster",
              sql.contains("CREATE USER `\(user)`@`%` IDENTIFIED WITH AWSAuthenticationPlugin AS 'RDS' REQUIRE SSL")
                  && sql.contains("GRANT SELECT, SHOW VIEW ON `pugshop`.* TO `\(user)`@`%`") && model.problems.isEmpty
                  && model.cluster?.iamAuthenticationEnabled == true,
              model.problems.first ?? model.clusterProblem ?? sql)
        let resource = model.cluster.map { "dbuser:\($0.resourceID)/\(user)" } ?? "unread"
        let account = model.cluster?.masterUserSecretARN == nil ? "*" : "123456789012"
        check("aurora workflow: the IAM policy allows rds-db:connect for that user on the cluster’s resource ID",
              model.policyJSON.contains("\"Action\": \"rds-db:connect\"")
                  && model.policyJSON.contains("\"Resource\": \"arn:aws:rds-db:us-east-1:\(account):\(resource)\""),
              model.policyJSON)
        // The stand-in's server is MySQL itself, which has no IAM plug-in: Apply is refused, in a sentence.
        await model.apply()
        check("aurora workflow: applying where the server has no IAM sign-in says to turn on IAM database authentication",
              model.applyError?.contains("Turn on IAM database authentication") == true && model.applied == nil,
              model.applyError ?? model.applied ?? "nothing")
    }

    // MARK: Pauses and wake-ups

    private static func checkAuroraWakeUps(app: AppModel, controller: MySQLWindowController, connection: RelationalOpenConnection, cluster: AuroraCluster,
                                           window: NSWindow) async {
        let workspace = controller.workspace
        guard cluster.serverless?.pausesWhenIdle == true, DebugLaunchOptions.rawArgument("DBMySQLPoolIdleSeconds") != nil else {
            check("aurora workflow: a provisioned cluster never pauses, so nothing waits to wake it", cluster.serverless?.pausesWhenIdle != true,
                  "a serverless cluster needs -DBMySQLPoolIdleSeconds and the stand-in’s short auto-pause")
            return
        }
        let pause: Double = 7
        // Nothing open on the cluster: the window's connection disconnected, its tabs closed.
        workspace.closeTabs { $0.connection === connection }
        connection.disconnect()
        try? await Task.sleep(for: .seconds(pause))

        // Test Connection while it's paused: the connecting step says it's waking the database up.
        ConnectionManager.show(app: app, over: window, startingWith: .edit(connection.id))
        var editor: MySQLConnectionEditorState?
        _ = await waitFor(10) {
            if case .mySQLEditor(let shown)? = ConnectionManager.shownState?.page { editor = shown }
            return editor != nil
        }
        var testWaking = ""
        if let editor {
            // The secret access key comes from the keychain a moment after the editor opens.
            _ = await waitFor(10) { !editor.draft.awsSecretAccessKey.isEmpty }
            editor.test()
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(60)
            while editor.isTesting || editor.testSteps.isEmpty, clock.now < deadline {
                if let step = editor.testSteps.first(where: { $0.kind == .connecting }), step.detail.hasPrefix("Waking the database up") { testWaking = step.detail }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        check("aurora workflow: Test Connection while the cluster is paused says it’s waking the database up, then connects",
              testWaking.hasPrefix("Waking the database up (") && editor?.testFailure == nil && editor?.testResult != nil,
              editor?.testFailure ?? (testWaking.isEmpty ? "no waking step" : testWaking))
        editor?.showsTest = false
        ConnectionManager.closeIfOpen()
        _ = await waitFor(5) { window.attachedSheet == nil }
        try? await Task.sleep(for: .seconds(pause))

        // Connecting while it's paused: the explorer's row and the badge say it's waking up.
        connection.start()
        var row = ""
        var badge = false
        let connectDeadline = ContinuousClock.now + .seconds(60)
        while connection.session == nil, ContinuousClock.now < connectDeadline {
            if controller.connectingMessage(for: connection).hasPrefix("Waking up (") { row = controller.connectingMessage(for: connection) }
            if controller.mySQL.isWakingUp(connection), controller.showsAuroraBadge { badge = true }
            if case .failed = connection.state { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        _ = await waitFor(30) { connection.databases != nil }
        check("aurora workflow: connecting while the cluster is paused shows the wake-up in the explorer and the badge, then connects",
              row.hasPrefix("Waking up (") && badge && connection.session != nil, row.isEmpty ? "\(connection.state)" : row)

        // A console's first run while it's paused again (the window's pooled connections close after 2 seconds idle).
        // Something else in the window may wake it first (the explorer reading as it shows): then it's tried once more.
        _ = await waitFor(20) { controller.mySQL.auroraInstance(of: connection) != nil }
        var noticed = ""
        var badged = false
        var heardWait = false
        var took = Duration.zero
        var console: RelationalConsoleModel?
        for _ in 1...2 where noticed.isEmpty {
            if let earlier = console { workspace.closeTabs { $0.console === earlier } }
            try? await Task.sleep(for: .seconds(pause + 3))
            let opened = workspace.openConsole(in: connection, database: "pugshop", script: "SELECT 1;")
            console = opened
            let started = ContinuousClock.now
            let opening = Task { await opened.readyConnection() }
            while opened.connectionState == .connecting, started.duration(to: .now) < .seconds(60) {
                if let notice = workspace.notices[connection.id], notice.style == .progress, notice.text.hasPrefix("Aurora is waking the database up") {
                    noticed = notice.text
                }
                if controller.mySQL.isWakingUp(connection), controller.showsAuroraBadge { badged = true }
                if controller.mySQL.follower.isWakingUp(connection) { heardWait = true }
                try? await Task.sleep(for: .milliseconds(100))
            }
            _ = await opening.value
            took = started.duration(to: .now)
        }
        check("aurora workflow: a console’s first run while the cluster is paused shows the wake-up over the tabs and in the badge",
              !noticed.isEmpty && badged && console?.connectionState == .ready,
              "\(String(describing: console?.connectionState)); notice: \(noticed.isEmpty ? "none" : noticed); badge: \(badged); heard a wait: \(heardWait); "
                  + "the connection took \(took)")
        check("aurora workflow: the wake-up’s notice goes once the console is connected", workspace.notices[connection.id] == nil,
              workspace.notices[connection.id]?.text ?? "")
        if let console { workspace.closeTabs { $0.console === console } }
    }

    // MARK: The reader endpoint

    /// A second connection, to the cluster's reader endpoint (by its managed secret when it has one, else the master
    /// user's password), which refuses a write with the read-only sentence.
    private static func checkAuroraReader(app: AppModel, window: NSWindow, cluster: AuroraCluster, stamp: String) async {
        guard let keys = DebugLaunchOptions.auroraTestKeys, let ca = DebugLaunchOptions.auroraTestCA else { return }
        ConnectionManager.show(app: app, over: window, startingWith: .newConnection)
        _ = await waitFor { window.attachedSheet != nil }
        let state = ConnectionManager.shownState
        state?.choosePasteOrManual(.auroraMySQL)
        state?.usesPastedString = false
        state?.continueFromPaste(.auroraMySQL)
        guard case .mySQLEditor(let editor)? = state?.page else {
            check("aurora workflow: a second Aurora connection’s editor opens", false)
            ConnectionManager.closeIfOpen()
            return
        }
        editor.draft.accessKeyID = keys.accessKeyID
        editor.draft.awsSecretAccessKey = keys.secretAccessKey
        editor.region.wrappedValue = cluster.endpoint.contains(".us-east-1.") ? "us-east-1" : MySQLAWSSettings.defaultRegion
        editor.draft.adopt(cluster: cluster, endpoint: .reader)
        let bySecret = cluster.masterUserSecretARN != nil
        if bySecret {
            editor.useManagedSecret()
        } else {
            editor.draft.signIn = .password
            editor.draft.user = cluster.masterUsername
            editor.draft.password = DebugLaunchOptions.rawArgument("DBMySQLPassword") ?? ""
        }
        editor.draft.profile.tlsMode = .verifyIdentity
        editor.draft.profile.certificateAuthorities = .custom(ca)
        editor.draft.profile.name = "Self-Test Aurora Reader"
        check("aurora workflow: the second connection goes to the reader endpoint" + (bySecret ? ", signing in by the cluster’s managed secret" : ""),
              editor.draft.profile.host == cluster.readerEndpoint && editor.draft.profile.aws?.endpoint == .reader
                  && (!bySecret || editor.draft.authentication == .secretsManager(secretID: cluster.masterUserSecretARN ?? "")),
              "\(editor.draft.profile.host) \(editor.draft.authentication)")
        editor.test()
        _ = await waitFor(90) { !editor.isTesting }
        let steps = editor.testSteps
        check("aurora workflow: Test Connection reaches a reader" + (bySecret ? ", after reading the secret from AWS Secrets Manager" : ""),
              editor.testFailure == nil && editor.testResult != nil
                  && (!bySecret || steps.contains { $0.kind == .awsSecret && $0.outcome == .succeeded }),
              editor.testFailure ?? steps.map { "\($0.kind.rawValue) \($0.outcome)" }.joined(separator: ", "))
        editor.showsTest = false
        guard let saved = await editor.save(connecting: true) else {
            check("aurora workflow: the reader connection is saved", false, editor.problem ?? "")
            ConnectionManager.closeIfOpen()
            return
        }
        state?.finishEditing(saved, connect: true)
        var found: (MySQLWindowController, RelationalOpenConnection)?
        _ = await waitFor(60) {
            for case let controller as MySQLWindowController in app.windows {
                if let open = controller.workspace.connection(saved.id), open.session != nil { found = (controller, open) }
            }
            return found != nil
        }
        guard let (controller, reader) = found, let session = reader.session else {
            check("aurora workflow: the reader connection connects", false)
            await app.library.delete([saved.id])
            return
        }
        _ = await waitFor(20) { controller.mySQL.auroraInstance(of: reader) != nil }
        check("aurora workflow: the reader connection reaches a reader, and the badge says so",
              controller.mySQL.auroraInstance(of: reader)?.isWriter == false && reader.mySQLServerInfo?.currentUser.hasPrefix(cluster.masterUsername) == true,
              controller.mySQL.auroraInstance(of: reader).map { "\($0.serverID) writer: \($0.isWriter)" } ?? "unread")
        // A write through the reader endpoint: refused, with the read-only sentence, and not taken for a failover.
        var refusal: RelationalMessage?
        do {
            _ = try await session.withConnection(to: "pugshop") { try await $0.execute("CREATE TABLE `puggledb_t_reader_\(stamp)` (id INT)") }
        } catch let error as RelationalStatementError {
            refusal = error.serverMessage
        } catch {
            refusal = RelationalMessage(severity: .error, message: OpenConnection.message(error))
        }
        try? await Task.sleep(for: .seconds(1))
        check("aurora workflow: the reader endpoint refuses a write with the read-only sentence",
              refusal?.number == 1290 && refusal?.hint == MySQLServerError.readOnlyAdvice,
              refusal.map { "\($0.number.map(String.init) ?? "-") \($0.message) | \($0.hint ?? "no hint")" } ?? "the write wasn’t refused")
        check("aurora workflow: a refused write through the reader endpoint isn’t taken for a failover",
              !controller.mySQL.follower.isFollowing(reader) && controller.workspace.notices[reader.id] == nil && reader.session === session)
        controller.workspace.disconnect(reader.id)
        if controller.workspace.connections.isEmpty, controller.window !== window { controller.window?.close() }
        await app.library.delete([saved.id])
    }

    // MARK: Helpers

    /// A session as the cluster's master user (the stand-in's writer endpoint, with `-DBMySQLPassword`), for what the
    /// workflow's IAM user may not do: making and dropping its scratch table.
    private static func masterSession(for cluster: AuroraCluster) async -> (any MySQLSession)? {
        guard let password = DebugLaunchOptions.rawArgument("DBMySQLPassword"), let ca = DebugLaunchOptions.auroraTestCA else { return nil }
        let profile = MySQLProfile(name: "Self-Test Aurora Master", kind: .auroraMySQL, host: cluster.endpoint,
                                   authentication: .password(user: cluster.masterUsername), tlsMode: .verifyIdentity, certificateAuthorities: .custom(ca),
                                   aws: MySQLAWSSettings(region: "us-east-1", clusterIdentifier: cluster.identifier, endpoint: .writer))
        return try? await AppModel.liveMySQLConnector().connect(profile, secrets: ConnectionSecrets(password: password))
    }

    /// Answers a confirm-by-typing alert over the window: types `name` into its field and clicks its action button.
    static func answerTypedConfirmation(on window: NSWindow, typing name: String) async -> Bool {
        var field: NSTextField?
        _ = await waitFor(10) {
            field = editableField(in: window.attachedSheet?.contentView)
            return field != nil && AuroraActionRequest.shown == nil
        }
        guard let field, let sheet = window.attachedSheet else { return false }
        field.stringValue = name
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        _ = await waitFor(3) { window.attachedSheet == nil }
        return true
    }

    private static func editableField(in view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        if let field = view as? NSTextField, field.isEditable { return field }
        for subview in view.subviews {
            if let field = editableField(in: subview) { return field }
        }
        return nil
    }
}
#endif
