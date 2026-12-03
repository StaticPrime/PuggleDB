#if DEBUG
import AppKit
import PuggleDBKit

/// The Aurora area's launch options in a MySQL window (`-DBWindowKind mysql -DBConnect 1`), for screenshots:
/// `-DBMySQLAurora cluster|nokeys|failover|reboot|notice|waking|iam`.
/// - `cluster`: the Aurora cluster view; `nokeys` the same without AWS keys;
/// - `failover`, `reboot`: the cluster view with the Fail Over… or Reboot Instance… sheet over it;
/// - `notice`: the cluster view under the notice a followed failover leaves; `waking` under a wake-up's;
/// - `iam`: the Set Up IAM Sign-In… sheet (with `-DBMySQLAuroraUser name`).
///
/// On a connection that reached Aurora (the stand-in's, through `-DBAuroraStandIn`) they show the real cluster; on the
/// made-up sample (`-DBMySQLSample unreachable` or `waking`) they show the stand-in's clusters as made-up values, so
/// nothing is read. With `-DBMySQLKind mysql` the sample is a MySQL connection: `nokeys` and `iam` then say so and offer
/// Make It an Aurora Connection….
extension DebugLaunchOptions {
    /// Sets up what the Aurora area's launch options ask for, once the sample connection has connected (or failed) and
    /// the shared options are done; `database` is the one selected.
    static func applyMySQLAuroraOptions(in controller: MySQLWindowController, connection: RelationalOpenConnection, database: String) async {
        guard let option = defaults.string(forKey: "DBMySQLAurora")?.lowercased() else { return }
        let live = connection.mySQLSession != nil && connection.isAurora
        let workspace = controller.workspace
        if option == "iam" {
            let model = AuroraIAMSetupModel(connection: connection, userName: defaults.string(forKey: "DBMySQLAuroraUser") ?? "jane_iam")
            if !live, let cluster = SampleAurora.clusters.first {
                model.showSample(server: MySQLServerInfo(versionString: "8.0.42", flavor: .auroraMySQL(auroraVersion: "3.10.2"), currentUser: "admin@%"),
                                 cluster: cluster)
                if model.database.isEmpty { model.database = "pugshop" }
            }
            controller.presentAuroraIAMSetup(model)
            return
        }
        let model: AuroraClusterModel?
        if live {
            workspace.treeSelection = .connection(connection.id)
            model = controller.openAuroraCluster()
        } else {
            let made = workspace.openTool(MySQLToolKind.auroraCluster.identity(), in: connection) {
                AuroraClusterModel(connection: connection, window: controller)
            }
            let missing = connection.isSavedAsMySQL ? AuroraConnectionSettings.noKeysSentence(connection.name)
                : "“\(connection.name)” has no AWS access key ID. Add it in the connection’s settings."
            made.showSample(instance: sampleAuroraInstance, cluster: option == "nokeys" ? nil : SampleAurora.clusters.first,
                            missingKeys: option == "nokeys" ? missing : nil)
            model = made
        }
        guard let model else { return }
        switch option {
        case "failover":
            await controller.presentAuroraAction(.failover, model: model)
        case "reboot":
            await controller.presentAuroraAction(.reboot, model: model)
        case "notice":
            workspace.notices[connection.id] = RelationalConnectionNotice(
                text: "Aurora failed over: puggledb-test-instance-2 is the cluster’s writer now (it was puggledb-test-instance-1), and PuggleDB "
                    + "reconnected to it. A console’s open transaction was rolled back.",
                style: .warning)
        case "waking":
            workspace.notices[connection.id] = RelationalConnectionNotice(
                text: "Aurora is waking the database up for “\(connection.name)”: waking the database up (12 seconds so far)… A paused serverless "
                    + "instance takes about 15 seconds, and 30 or more after a day asleep.",
                style: .progress)
        default:
            break
        }
    }

    /// The made-up instance the cluster view shows without a server: the stand-in's puggledb-test, its writer reached.
    static var sampleAuroraInstance: AuroraInstanceInfo {
        let now = Date()
        return AuroraInstanceInfo(auroraVersion: "3.10.2", serverID: "puggledb-test-instance-1", isWriter: true, topology: [
            AuroraReplicaStatus(serverID: "puggledb-test-instance-1", sessionID: AuroraReplicaStatus.writerSessionID, replicaLagMs: 0, cpuPercent: 4.2,
                                lastUpdate: now.addingTimeInterval(-1)),
            AuroraReplicaStatus(serverID: "puggledb-test-instance-2", sessionID: "b7e3a1c2-4d5f-4e6a-9b8c-0d1e2f3a4b5c", replicaLagMs: 12.5,
                                cpuPercent: 1.8, lastUpdate: now.addingTimeInterval(-2)),
        ], readAt: now)
    }
}
#endif
