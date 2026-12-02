#if DEBUG
import AppKit
import PuggleDBKit

/// The Amazon Aurora workflow, end to end, through the Aurora stand-in (`-DBSelfTestAurora YES`, see
/// SelfTest+MySQL.swift): the way a person makes and opens an Aurora connection, with PuggleDB's MySQL client and
/// AWS's calls going to the stand-in's fake Aurora endpoints and fake AWS endpoint (`NetworkHostOverrides` and
/// `AWSServiceEndpoints.override`, set from the launch arguments). The steps: New Connection ▸ Amazon Aurora MySQL by
/// hand, the AWS keys and region, Choose Cluster… (the RDS API), the writer endpoint, an IAM sign-in over Verify Identity
/// against the stand-in's CA, Test Connection, Save & Connect, and the MySQL window that opens connected to Aurora's
/// writer. Check names start "aurora workflow: ". The workflow's later steps (the explorer, a console, failover,
/// serverless wake-ups…) are added after these.
extension SelfTest {
    static func checkAuroraWorkflow(app: AppModel) async {
        guard let keys = DebugLaunchOptions.auroraTestKeys, let ca = DebugLaunchOptions.auroraTestCA, NetworkHostOverrides.isActive,
              AWSServiceEndpoints.override != nil else {
            check("aurora workflow: the stand-in’s endpoints, keys and CA are given (-DBAuroraStandIn, or -DBHostMap, -DBAWSEndpoint, "
                  + "-DBAuroraAccessKey, -DBAuroraSecretKey and -DBAuroraCA)", false)
            return
        }
        guard let front = app.frontmostWindow, let window = front.window else {
            check("aurora workflow: PuggleDB opens with a window", false)
            return
        }
        check("aurora workflow: Amazon Aurora MySQL connections open in MySQL windows, through PuggleDB’s MySQL connector",
              DatabaseKind.auroraMySQL.windowKind == .mySQL && app.relationalConnector(for: .auroraMySQL) is MySQLWindowConnector)

        // MARK: The editor, from New Connection
        ConnectionManager.show(app: app, over: window, startingWith: .newConnection)
        _ = await waitFor { window.attachedSheet != nil }
        let state = ConnectionManager.shownState
        state?.choosePasteOrManual(.auroraMySQL)
        state?.usesPastedString = false
        state?.continueFromPaste(.auroraMySQL)
        guard case .mySQLEditor(let editor)? = state?.page else {
            check("aurora workflow: New Connection ▸ Amazon Aurora MySQL ▸ by hand opens the Aurora editor", false)
            return
        }
        check("aurora workflow: New Connection ▸ Amazon Aurora MySQL ▸ by hand opens the Aurora editor, verifying TLS against Amazon RDS’s authorities",
              editor.isNew && editor.draft.profile.kind == .auroraMySQL && editor.draft.profile.tlsMode == .verifyIdentity
                  && editor.draft.profile.certificateAuthorities == .amazonRDS)

        // MARK: The AWS keys, and Choose Cluster…
        editor.draft.accessKeyID = keys.accessKeyID
        editor.draft.awsSecretAccessKey = keys.secretAccessKey
        editor.region.wrappedValue = "us-east-1"
        editor.chooseCluster()
        guard let chooser = editor.clusterChooser else {
            check("aurora workflow: Choose Cluster… opens", false)
            return
        }
        chooser.load()
        _ = await waitFor(60) { chooser.state != .loading }
        var listFailure = ""
        if case .failed(let message) = chooser.state { listFailure = message }
        check("aurora workflow: Choose Cluster… lists the stand-in’s clusters from its AWS endpoint",
              chooser.state == .loaded && chooser.clusters.contains { $0.identifier == "puggledb-test" },
              listFailure.isEmpty ? chooser.clusters.map(\.identifier).joined(separator: ", ") : listFailure)
        guard let cluster = chooser.clusters.first(where: { $0.identifier == "puggledb-test" }) else {
            editor.finishChoosingCluster(nil)
            ConnectionManager.closeIfOpen()
            return
        }
        check("aurora workflow: the cluster is described as AWS describes it: its version, serverless capacity, IAM sign-in, writer and endpoints",
              cluster.auroraVersion != nil && cluster.serverless?.pausesWhenIdle == true && cluster.iamAuthenticationEnabled
                  && cluster.writerInstanceID != nil && cluster.readerEndpoint != nil && !cluster.customEndpoints.isEmpty
                  && AuroraClusterChooserModel.endpoints(of: cluster).count >= 4,
              "\(cluster.engineVersion), \(AuroraClusterChooserModel.capacity(of: cluster))")
        chooser.selectedClusterID = cluster.identifier
        chooser.endpoint = .writer
        editor.finishChoosingCluster((cluster, chooser.endpoint))
        check("aurora workflow: choosing the cluster’s writer endpoint fills in the host, the port, the cluster and its managed secret",
              editor.draft.profile.host == cluster.endpoint && editor.draft.profile.aws?.clusterIdentifier == cluster.identifier
                  && editor.draft.profile.aws?.endpoint == .writer && editor.draft.managedSecretARN == cluster.masterUserSecretARN,
              editor.draft.profile.host)

        // MARK: An IAM sign-in, over TLS that verifies the stand-in
        editor.draft.signIn = .awsIAM
        editor.draft.iamUser = "jane_iam"
        editor.draft.profile.tlsMode = .verifyIdentity
        editor.draft.profile.certificateAuthorities = .custom(ca)
        editor.draft.profile.name = "Self-Test Aurora Workflow"
        check("aurora workflow: an IAM sign-in over Verify Identity, with AWS keys, is all a connection needs",
              editor.validation(connecting: true) == nil, editor.validation(connecting: true)?.message ?? "")

        // MARK: Test Connection
        editor.test()
        let tested = await waitFor(120) { !editor.isTesting }
        check("aurora workflow: Test Connection signs in with an IAM token and reaches Aurora",
              tested && editor.testFailure == nil && editor.testResult?.serverDescription.contains("Aurora") == true,
              editor.testFailure ?? editor.testResult?.serverDescription ?? "still testing")
        let steps = editor.testSteps
        check("aurora workflow: Test Connection shows AWS’s steps: the keys, then the IAM token",
              steps.contains { $0.kind == .awsCredentials && $0.outcome == .succeeded } && steps.contains { $0.kind == .iamToken && $0.outcome == .succeeded }
                  && steps.contains { $0.kind == .authenticating && $0.outcome == .succeeded },
              steps.map { "\($0.kind.rawValue) \($0.outcome)" }.joined(separator: ", "))
        editor.showsTest = false

        // MARK: Save & Connect
        guard let saved = await editor.save(connecting: true) else {
            check("aurora workflow: the connection is saved", false, editor.problem ?? "")
            ConnectionManager.closeIfOpen()
            return
        }
        let secrets = try? await app.library.secrets(for: saved.id)
        check("aurora workflow: the connection is saved with its cluster and IAM user, the secret access key in the keychain and no password",
              saved.kind == .auroraMySQL && saved.mySQL?.authentication == .awsIAM(user: "jane_iam")
                  && saved.mySQL?.aws?.clusterIdentifier == cluster.identifier && saved.mySQL?.aws?.endpoint == .writer
                  && secrets?.awsSecretAccessKey == keys.secretAccessKey && secrets?.password == nil)
        state?.finishEditing(saved, connect: true)
        let opened = await waitFor(10) { app.frontmostWindow is MySQLWindowController && app.isConnected(saved.id) }
        guard opened, let controller = app.frontmostWindow as? MySQLWindowController, let connection = controller.workspace.connection(saved.id) else {
            check("aurora workflow: Save & Connect opens a MySQL window with the connection", false, "\(app.windows.map(\.kind))")
            return
        }
        check("aurora workflow: Save & Connect opens a MySQL window with the connection", true)
        let connected = await waitFor(120) { connection.session != nil && connection.databases != nil }
        check("aurora workflow: the connection connects and lists its databases", connected,
              connection.databasesError ?? "\(connection.state)")
        guard connected else { return }
        check("aurora workflow: the server is Aurora, and the connection’s session says which instance it reached",
              connection.isAurora && connection.mySQLServerInfo?.auroraVersion != nil, connection.serverDescription)
        let badged = await waitFor(30) { controller.mySQL.auroraInstance(of: connection)?.isWriter == true }
        check("aurora workflow: the toolbar’s badge says the connection reached the cluster’s writer", badged,
              controller.mySQL.auroraErrors[connection.id] ?? controller.mySQL.auroraInstance(of: connection).map { "\($0.serverID) writer: \($0.isWriter)" } ?? "unread")
        check("aurora workflow: nothing is left of connecting", MySQLConnectActivity.shared.progress[connection.id] == nil
              && controller.connectingMessage(for: connection) == "Connecting…")

        // The workflow's later steps go here (SelfTest+AuroraWorkflow is the e2e area's to extend).
        await checkAuroraWorkflowConnected(app: app, controller: controller, connection: connection)

        // MARK: Cleaning up
        controller.window?.close()
        await app.library.delete([saved.id])
    }

    /// The workflow's steps once the Aurora connection is open in its MySQL window: the explorer, a console, a table,
    /// failover and serverless wake-ups, as the e2e area adds them. None yet.
    static func checkAuroraWorkflowConnected(app: AppModel, controller: MySQLWindowController, connection: RelationalOpenConnection) async {}
}
#endif
