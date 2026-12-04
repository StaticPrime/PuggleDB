#if DEBUG
import AppKit
import PuggleDBKit
import SwiftUI

/// The Aurora area's self-test checks in a MySQL window: Aurora's own parts (the cluster view, failover, reboot, IAM
/// sign-in setup, the notices over the tabs), which show only for an Aurora server. Check names start "mysql aurora: ".
/// The workflow through the Aurora stand-in is SelfTest+AuroraWorkflow.swift's (`-DBSelfTestAurora YES`).
extension SelfTest {
    /// The main self-test's checks (`-DBSelfTest YES`, or `-DBSelfTestOnly mysql`), with no server: the area's menu
    /// items, and its view, sheets and words on made-up values (the stand-in's clusters), in a MySQL window whose
    /// connections never connect; then what a MySQL connection whose server is Aurora is offered.
    static func checkMySQLAuroraOffline(app: AppModel, controller: MySQLWindowController) async {
        let workspace = controller.workspace
        guard let connection = workspace.frontConnection ?? workspace.connections.first, let sample = SampleAurora.clusters.first else {
            check("mysql aurora: the window has a made-up Aurora connection", false)
            return
        }
        let actions = [#selector(MySQLWindowController.showAuroraCluster(_:)), #selector(MySQLWindowController.failOverAuroraCluster(_:)),
                       #selector(MySQLWindowController.rebootAuroraInstance(_:)), #selector(MySQLWindowController.setUpAuroraIAMSignIn(_:))]
        let enabled = actions.filter { controller.validateMenuItem(NSMenuItem(title: "", action: $0, keyEquivalent: "")) }
        let connectionMenu = NSApp.mainMenu?.items.first { $0.submenu?.title == "Connection" }?.submenu
        check("mysql aurora: Aurora Cluster, Fail Over…, Reboot Instance… and Set Up IAM Sign-In… are in the Connection menu, off until an Aurora server is connected",
              enabled.isEmpty && actions.allSatisfy { action in connectionMenu?.items.contains { $0.action == action } == true },
              "on: \(enabled)")
        // A window with an Aurora connection keeps them in the menu bar; one without hides them.
        func hidden(_ action: Selector) -> Bool { connectionMenu?.items.first { $0.action == action }?.isHidden ?? false }
        let keeps = controller.hiddenMenuCommands.isEmpty && controller.showsAuroraCommands
        MenuBuilder.follow(.mySQL, hiding: MySQLWindowController.auroraCommands)
        let hides = actions.allSatisfy(hidden)
        MenuBuilder.follow(.mySQL, hiding: controller.hiddenMenuCommands)
        check("mysql aurora: a MySQL window with an Aurora connection keeps Aurora’s commands in the menu bar, and one without hides them",
              keeps && hides && !actions.contains(where: hidden) && Set(actions) == MySQLWindowController.auroraCommands,
              "keeps \(keeps), hides \(hides)")

        // The toolbar measures the badge's item whether or not there's a badge, and warns about a view of no size.
        if let toolbar = controller.window?.toolbar {
            let badge = controller.toolbar(toolbar, itemForItemIdentifier: MySQLWindowController.MySQLToolbarItem.aurora, willBeInsertedIntoToolbar: false)
            let size = badge?.view?.fittingSize ?? .zero
            check("mysql aurora: the toolbar’s badge keeps a size of its own while it has nothing to say", !controller.showsAuroraBadge && size.width > 0 && size.height > 0,
                  "\(size)")
        }

        // MARK: The cluster view on made-up values
        let model = workspace.openTool(MySQLToolKind.auroraCluster.identity(), in: connection) { AuroraClusterModel(connection: connection, window: controller) }
        model.showSample(instance: DebugLaunchOptions.sampleAuroraInstance, cluster: sample)
        check("mysql aurora: the cluster view offers the reader to fail over to (with its tier) and every instance to reboot (the writer marked)",
              model.failoverTargets.map(\.id) == ["puggledb-test-instance-2"] && model.failoverTargets.first?.detail.contains("promotion tier 15") == true
                  && model.rebootTargets.map(\.id) == ["puggledb-test-instance-1", "puggledb-test-instance-2"]
                  && model.rebootTargets.map(\.isWriter) == [true, false] && model.clusterID == "puggledb-test" && model.actionUnavailableReason == nil,
              "\(model.failoverTargets) \(model.actionUnavailableReason ?? "")")
        let failover = AuroraActionRequest(kind: .failover, clusterID: "puggledb-test", region: "us-east-1", choices: model.failoverTargets)
        let aurorasPick = failover.requestText
        failover.target = "puggledb-test-instance-2"
        check("mysql aurora: Fail Over… sends FailoverDBCluster, naming the reader only when one is chosen, and is confirmed by the cluster’s identifier",
              aurorasPick == "Action=FailoverDBCluster\nDBClusterIdentifier=puggledb-test"
                  && failover.requestText == aurorasPick + "\nTargetDBInstanceIdentifier=puggledb-test-instance-2" && failover.nameToType == "puggledb-test",
              failover.requestText)
        let reboot = AuroraActionRequest(kind: .reboot, clusterID: "puggledb-test", region: "us-east-1", choices: model.rebootTargets)
        let reader = (reboot.target, reboot.forcesFailover, reboot.requestText)
        reboot.target = "puggledb-test-instance-1"
        let writerWithFailover = reboot.requestText
        reboot.withFailover = false
        check("mysql aurora: Reboot Instance… starts on a reader, and fails the writer over first unless told not to",
              reader.0 == "puggledb-test-instance-2" && !reader.1 && reader.2 == "Action=RebootDBInstance\nDBInstanceIdentifier=puggledb-test-instance-2"
                  && writerWithFailover == "Action=RebootDBInstance\nDBInstanceIdentifier=puggledb-test-instance-1\nForceFailover=true"
                  && reboot.requestText == "Action=RebootDBInstance\nDBInstanceIdentifier=puggledb-test-instance-1" && reboot.nameToType == "puggledb-test-instance-1",
              writerWithFailover)
        model.showSample(instance: DebugLaunchOptions.sampleAuroraInstance, cluster: nil, missingKeys: "“\(connection.name)” has no AWS access key ID.")
        check("mysql aurora: without AWS keys, failing over and rebooting say they need the connection’s AWS keys",
              model.actionUnavailableReason?.contains("needs the connection’s AWS keys") == true && model.failoverTargets.map(\.id) == ["puggledb-test-instance-2"],
              model.actionUnavailableReason ?? "")
        workspace.closeTabs { $0.model === model }

        // MARK: Set Up IAM Sign-In… on made-up values
        let iam = AuroraIAMSetupModel(connection: connection, userName: "jane_iam")
        iam.showSample(server: MySQLServerInfo(versionString: "8.0.42", flavor: .auroraMySQL(auroraVersion: "3.10.2")), cluster: sample)
        iam.database = "pugshop"
        iam.access = .readOnly
        check("mysql aurora: Set Up IAM Sign-In… writes the IAM user and its grants, and a policy for rds-db:connect on the cluster’s resource ID",
              iam.sql.contains("CREATE USER `jane_iam`@`%` IDENTIFIED WITH AWSAuthenticationPlugin AS 'RDS' REQUIRE SSL")
                  && iam.sql.contains("GRANT SELECT, SHOW VIEW ON `pugshop`.* TO `jane_iam`@`%`") && iam.problems.isEmpty
                  && iam.resourceARN == "arn:aws:rds-db:us-east-1:123456789012:dbuser:cluster-PUGGLEDBTEST0001/jane_iam" && iam.policyNote == nil,
              iam.problems.first ?? iam.resourceARN)
        iam.showSample(server: MySQLServerInfo(versionString: "8.4.7"), cluster: sample)
        check("mysql aurora: a server that isn’t Aurora can’t have an IAM user, and says why",
              iam.problems.contains { $0.contains("AWSAuthenticationPlugin") }, iam.problems.joined(separator: " | "))
        check("mysql aurora: a server without IAM sign-in refusing the user says to turn on IAM database authentication",
              AuroraIAMSetupModel.words(DatabaseError.configuration(message: "Plugin 'AWSAuthenticationPlugin' is not loaded"))
                  .contains("Turn on IAM database authentication for the cluster in Amazon RDS"))

        // MARK: Words and the notices over the tabs
        let suffix = SampleAurora.suffix
        check("mysql aurora: a cluster is found from its writer or reader endpoint, never from a custom endpoint, an instance’s or another host",
              AuroraText.clusterIdentifier(inEndpoint: "puggledb-test.cluster-" + suffix) == "puggledb-test"
                  && AuroraText.clusterIdentifier(inEndpoint: "puggledb-test.cluster-ro-" + suffix) == "puggledb-test"
                  && AuroraText.clusterIdentifier(inEndpoint: "puggledb-analytics.cluster-custom-" + suffix) == nil
                  && AuroraText.clusterIdentifier(inEndpoint: "puggledb-test-instance-1." + suffix) == nil
                  && AuroraText.clusterIdentifier(inEndpoint: "db.example.com") == nil)
        check("mysql aurora: the replica lag, CPU and Amazon RDS’s statuses read plainly",
              AuroraText.lag(12.5) == "12.5 ms" && AuroraText.lag(1_500) == "1.5 s" && AuroraText.lag(nil) == "—" && AuroraText.cpu(3.26) == "3.3%"
                  && AuroraText.status("failing-over") == "Failing over")
        workspace.notices[connection.id] = RelationalConnectionNotice(text: "Aurora is waking the database up…", style: .progress)
        let progress = workspace.notices[connection.id]?.isDismissible
        workspace.notices[connection.id] = RelationalConnectionNotice(text: "Aurora failed over…")
        check("mysql aurora: a notice over the tabs can be dismissed once it’s done, not while it’s still going on",
              progress == false && workspace.notices[connection.id]?.isDismissible == true)
        workspace.notices[connection.id] = nil

        await checkMySQLConnectionToAuroraOffline(app: app, controller: controller)
        await checkMySQLAuroraConnectionOffline(app: app, controller: controller)
        await checkMySQLAuroraBadgeClick(app: app, controller: controller)
        workspace.treeSelection = .connection(connection.id)
    }

    /// The toolbar's Aurora badge speaks of the connection in front (the front tab's), so a click on it opens that
    /// connection's cluster, whichever connection the explorer has selected.
    private static func checkMySQLAuroraBadgeClick(app: AppModel, controller: MySQLWindowController) async {
        let workspace = controller.workspace
        let tabsBefore = Set(workspace.tabs.map(\.id)), selectionBefore = workspace.treeSelection
        let info = MySQLServerInfo(versionString: "8.0.42", flavor: .auroraMySQL(auroraVersion: "3.10.2"), currentUser: "admin@%")
        let front = MadeUpMySQLServer("Self-Test Aurora in Front", info: info), selected = MadeUpMySQLServer("Self-Test Aurora Selected", info: info)
        if let frontConnection = await front.connect(app: app, in: workspace), let selectedConnection = await selected.connect(app: app, in: workspace),
           let toolbar = controller.window?.toolbar {
            _ = workspace.openConsole(in: frontConnection)
            workspace.treeSelection = .connection(selectedConnection.id)
            let item = controller.toolbar(toolbar, itemForItemIdentifier: MySQLWindowController.MySQLToolbarItem.aurora, willBeInsertedIntoToolbar: false)
            (item?.view as? NSHostingView<MySQLAuroraBadge>)?.rootView.open()
            let opened = workspace.selectedTab?.model as? AuroraClusterModel
            check("mysql aurora: a click on the toolbar’s badge opens the cluster of the connection in front, not the explorer’s selection",
                  workspace.frontConnection === opened?.connection && opened?.connection === frontConnection,
                  "opened on \(opened?.connection.name ?? "nothing"), in front: \(frontConnection.name), selected: \(selectedConnection.name)")
        } else {
            check("mysql aurora: two made-up Aurora servers connect in one window", false)
        }
        workspace.closeTabs { !tabsBefore.contains($0.id) }
        for server in [front, selected] {
            workspace.disconnect(server.saved.id)
            await app.library.delete([server.saved.id])
        }
        workspace.treeSelections = []
        workspace.treeSelection = selectionBefore
    }

    /// A MySQL connection whose server turns out to be Aurora (made up here: it never connects): what needs AWS keys or
    /// Aurora's sign-ins says it's a MySQL connection, which has no AWS keys, and offers Make It an Aurora Connection…,
    /// which switches its saved kind (AWS settings in its host's region, its password kept) and opens Aurora's editor at
    /// the AWS keys; the MySQL editor never draws the Cluster tab.
    private static func checkMySQLConnectionToAuroraOffline(app: AppModel, controller: MySQLWindowController) async {
        let workspace = controller.workspace
        guard let window = controller.window else { return }
        let host = "puggledb-test.cluster-c0ffee123abc.eu-west-1.rds.amazonaws.com"
        let profile = MySQLProfile(id: MySQLProfile.ID(UUID()), name: "Self-Test MySQL to Aurora", kind: .mySQL, host: host,
                                   authentication: .password(user: "admin"), tlsMode: .required)
        let saved = SavedConnection(mySQL: profile)
        try? await app.library.save(saved, secrets: ConnectionSecrets(password: "pug"))
        let open = workspace.connect(saved, using: MadeUpMySQLConnector(behavior: .unreachable))
        var keysRefusal = ""
        do {
            _ = try await open.awsCredentials()
        } catch {
            keysRefusal = OpenConnection.message(error)
        }
        let made = AuroraConnectionSettings.auroraProfile(from: profile)
        check("mysql aurora: a MySQL connection has no AWS keys, and asking for them says it’s a MySQL connection, to be made an Amazon Aurora MySQL one",
              open.isSavedAsMySQL && open.awsSettings == nil && keysRefusal == AuroraConnectionSettings.noKeysSentence(saved.name)
                  && made.kind == .auroraMySQL && made.aws?.region == "eu-west-1" && made.host == host && made.tlsMode == .required
                  && made.authentication == .password(user: "admin"),
              keysRefusal)
        let model = workspace.openTool(MySQLToolKind.auroraCluster.identity(), in: open) { AuroraClusterModel(connection: open, window: controller) }
        model.showSample(instance: DebugLaunchOptions.sampleAuroraInstance, cluster: nil, missingKeys: keysRefusal)
        let iam = AuroraIAMSetupModel(connection: open, userName: "jane_iam")
        check("mysql aurora: on a MySQL connection, Fail Over…, Reboot Instance… and Set Up IAM Sign-In… say it’s a MySQL connection, and offer to make it an Aurora one",
              model.isMySQLConnection && model.actionUnavailableReason?.hasSuffix(AuroraConnectionSettings.noKeysSentence(saved.name)) == true
                  && iam.mySQLConnectionNote == AuroraConnectionSettings.noIAMSentence(saved.name),
              (model.actionUnavailableReason ?? "no reason") + " · " + (iam.mySQLConnectionNote ?? "no note"))

        // Make It an Aurora Connection…: the saved kind switches, and Aurora's editor opens at the AWS keys.
        model.makeAuroraConnection()
        var editor: MySQLConnectionEditorState?
        _ = await waitFor(10) {
            if case .mySQLEditor(let shown)? = ConnectionManager.shownState?.page { editor = shown }
            return editor?.tab == .cluster && editor?.draft.password == "pug"
        }
        let switched = app.library[saved.id]
        let secrets = try? await app.library.secrets(for: saved.id)
        check("mysql aurora: Make It an Aurora Connection… makes the saved connection Amazon Aurora MySQL’s, with AWS settings in its host’s region and its password, and opens Aurora’s editor at the AWS keys",
              switched?.kind == .auroraMySQL && switched?.mySQL?.aws?.region == "eu-west-1" && switched?.mySQL?.host == host
                  && switched?.mySQL?.tlsMode == .required && secrets?.password == "pug" && editor?.draft.isAurora == true && editor?.tab == .cluster
                  && editor?.tabs.first == .cluster && !open.isSavedAsMySQL,
              "\(switched?.kind.rawValue ?? "gone"); editor: \(editor.map { "\($0.draft.profile.kind.rawValue) on \($0.tab.rawValue)" } ?? "none")")
        ConnectionManager.closeIfOpen()
        _ = await waitFor { window.attachedSheet == nil }

        // The MySQL editor has no Cluster tab, and never draws it.
        let mySQLEditor = MySQLConnectionEditorState(app: app, draft: MySQLConnectionDraft(kind: .mySQL), isNew: true, environment: [:])
        mySQLEditor.tab = .cluster
        check("mysql aurora: a MySQL connection’s editor never shows Aurora’s Cluster tab, whatever asks for it",
              mySQLEditor.tab == .server && !mySQLEditor.tabs.contains(.cluster), mySQLEditor.tab.rawValue)
        workspace.closeTabs { $0.model === model }
        workspace.disconnect(saved.id)
        await app.library.delete([saved.id])
    }

    /// The MySQL self-test's checks (`-DBSelfTestMySQL YES`), against a real server, on the window's connected
    /// connection (`-DBSelfTestMySQLAreas aurora` runs only this area's): the server is plain MySQL, so the Aurora
    /// commands stay off and the badge says nothing.
    static func checkMySQLAurora(app: AppModel, controller: MySQLWindowController, connection: RelationalOpenConnection) async {
        guard connection.mySQLServerInfo?.isAurora == false else { return }
        controller.workspace.treeSelection = .connection(connection.id)
        let actions = [#selector(MySQLWindowController.showAuroraCluster(_:)), #selector(MySQLWindowController.failOverAuroraCluster(_:)),
                       #selector(MySQLWindowController.rebootAuroraInstance(_:)), #selector(MySQLWindowController.setUpAuroraIAMSignIn(_:))]
        check("mysql aurora: on a MySQL server that isn’t Aurora, the Aurora commands stay off and the badge says nothing",
              !actions.contains { controller.validateMenuItem(NSMenuItem(title: "", action: $0, keyEquivalent: "")) } && !controller.showsAuroraBadge
                  && !connection.isAurora)
        if !controller.workspace.connections.contains(where: \.isAurora) {
            // What the window does as it comes in front, then the menu bar's own items.
            controller.windowDidBecomeMain(Notification(name: NSWindow.didBecomeMainNotification, object: controller.window))
            let connectionMenu = NSApp.mainMenu?.items.first { $0.submenu?.title == "Connection" }?.submenu
            let shown = actions.filter { action in connectionMenu?.items.first { $0.action == action }?.isHidden != true }
            check("mysql aurora: …and, with no Aurora connection in the window, they’re out of the menu bar",
                  shown.isEmpty && !controller.showsAuroraCommands, "in the menu bar: \(shown.map { NSStringFromSelector($0) })")
        }
    }
}
#endif
