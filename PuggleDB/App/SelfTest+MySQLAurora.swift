#if DEBUG
import AppKit
import PuggleDBKit

/// The Aurora area's self-test checks in a MySQL window: Aurora's own parts (the cluster view, failover, reboot, IAM
/// sign-in setup, the notices over the tabs), which show only for an Aurora server. Check names start "mysql aurora: ".
/// The workflow through the Aurora stand-in is SelfTest+AuroraWorkflow.swift's (`-DBSelfTestAurora YES`).
extension SelfTest {
    /// The main self-test's checks (`-DBSelfTest YES`, or `-DBSelfTestOnly mysql`), with no server: the area's menu
    /// items, and its view, sheets and words on made-up values (the stand-in's clusters), in a MySQL window whose
    /// connections never connect.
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
    }
}
#endif
