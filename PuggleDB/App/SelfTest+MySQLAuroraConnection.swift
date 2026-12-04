#if DEBUG
import AppKit
import PuggleDBKit

/// The Aurora area's offline checks of what happens around a connection to Aurora, against made-up servers: Set Up IAM
/// Sign-In…'s Apply on a production connection; a MySQL connection whose server is Aurora, lost; Make It an Aurora
/// Connection… when it can't be done; and the cluster view when the connection's settings are saved elsewhere. Check
/// names start "mysql aurora: ".
extension SelfTest {
    static func checkMySQLAuroraConnectionOffline(app: AppModel, controller: MySQLWindowController) async {
        let selection = controller.workspace.treeSelection
        await checkAuroraIAMApplyOnProduction(app: app, controller: controller)
        await checkLostMySQLConnectionToAurora(app: app, controller: controller)
        await checkMakeAuroraRefusals(app: app, controller: controller)
        await checkClusterViewAfterSaveElsewhere(app: app, controller: controller)
        controller.workspace.treeSelection = selection
    }

    private static let auroraHost = "puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com"

    private static var madeUpAuroraInfo: MySQLServerInfo {
        MySQLServerInfo(versionString: "8.0.42", flavor: .auroraMySQL(auroraVersion: "3.10.2"), currentUser: "admin@%")
    }

    /// The texts of an alert or sheet's text fields.
    private static func auroraTexts(in view: NSView?) -> [String] {
        guard let view else { return [] }
        return ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap { auroraTexts(in: $0) }
    }

    // MARK: Set Up IAM Sign-In… on a production connection

    /// Apply asks again on a production connection, as every change there does: Cancel sends nothing; once confirmed, the
    /// user is made, and the explorer's Users are read again.
    private static func checkAuroraIAMApplyOnProduction(app: AppModel, controller: MySQLWindowController) async {
        guard let window = controller.window else { return }
        let user = "puggledb_t_iam"
        let server = MadeUpMySQLServer("Self-Test Aurora Production IAM", host: auroraHost, environment: .production, info: madeUpAuroraInfo)
        server.respond { sql in MadeUpMySQLAccounts.answer(sql, extra: [[user, "%", "AWSAuthenticationPlugin", "0", "N", "N"]]) }
        guard let connection = await server.connect(app: app, in: controller.workspace) else {
            check("mysql aurora: a made-up production Aurora server connects for Set Up IAM Sign-In…", false)
            return
        }
        let model = AuroraIAMSetupModel(connection: connection, userName: user)
        controller.presentAuroraIAMSetup(model)
        _ = await waitFor { window.attachedSheet != nil }
        /// Applies, answering the question that asks to confirm it; whether it was asked.
        func apply(confirming: Bool) async -> Bool {
            let applying = Task { await model.apply() }
            let asked = await waitFor(5) { window.attachedSheet?.attachedSheet != nil }
            if asked, let host = window.attachedSheet, let question = host.attachedSheet {
                host.endSheet(question, returnCode: confirming ? .alertFirstButtonReturn : .alertSecondButtonReturn)
            }
            await applying.value
            return asked
        }
        let users = RelationalExplorerNode(id: "users", kind: "users", title: "Users", symbol: "person.2")
        await connection.loadChildren(of: users)
        let read = connection.explorerChildren["users"] != nil || connection.explorerErrors["users"] != nil
        server.forgetSent()
        let askedFirst = await apply(confirming: false)
        let sentWhenCancelled = server.sent.filter { !$0.hasPrefix("SELECT") && !$0.hasPrefix("SHOW") }
        check("mysql aurora: on a production connection, Set Up IAM Sign-In…’s Apply asks again first, and Cancel sends nothing",
              askedFirst && sentWhenCancelled.isEmpty && model.applied == nil && model.applyError == nil,
              "asked \(askedFirst), sent \(sentWhenCancelled.joined(separator: " | "))")
        server.forgetSent()
        let askedAgain = await apply(confirming: true)
        let made = server.sent.contains { $0.hasPrefix("CREATE USER `\(user)`@`%` IDENTIFIED WITH AWSAuthenticationPlugin") }
        let refreshed = await waitFor(5) { connection.explorerChildren["users"] == nil && connection.explorerErrors["users"] == nil }
        check("mysql aurora: …once confirmed, it makes the user, says what the server has, and the explorer’s Users are read again",
              askedAgain && made && read && refreshed && model.applied?.contains(user) == true,
              "asked \(askedAgain), made \(made), Users read \(read) and again \(refreshed): \(model.applied ?? model.applyError ?? "nothing said")")
        model.close()
        _ = await waitFor { window.attachedSheet == nil }
        controller.workspace.disconnect(server.saved.id)
        await app.library.delete([server.saved.id])
    }

    // MARK: A lost MySQL connection to Aurora

    /// A MySQL connection whose server is Aurora stays Aurora's while it's lost (it has no session then): the window
    /// follows it as Aurora may be failing over, reconnecting by itself, and Aurora's commands stay in the menu bar.
    private static func checkLostMySQLConnectionToAurora(app: AppModel, controller: MySQLWindowController) async {
        let server = MadeUpMySQLServer("Self-Test MySQL to Aurora Lost", host: auroraHost, info: madeUpAuroraInfo)
        guard let connection = await server.connect(app: app, in: controller.workspace), let first = connection.session else {
            check("mysql aurora: a made-up MySQL connection to Aurora connects", false)
            return
        }
        // What the window does whenever its connections change.
        controller.mySQL.connectionsChanged()
        connection.noteFailure(DatabaseError.connection(message: "Lost connection to MySQL server during query."))
        let stillAurora = connection.wasLost && connection.mySQLSession == nil && connection.isSavedAsMySQL && connection.isAurora
        let reconnected = await waitFor(10) { connection.session != nil && connection.session !== first }
        check("mysql aurora: a MySQL connection whose server is Aurora is still Aurora’s while it’s lost, so the window follows it through a failover and reconnects",
              stillAurora && reconnected, "Aurora while lost \(stillAurora), reconnected \(reconnected): \(connection.state)")
        controller.workspace.disconnect(server.saved.id)
        await app.library.delete([server.saved.id])
    }

    // MARK: Make It an Aurora Connection… when it can't be done

    /// Make It an Aurora Connection… says why when it can't make the connection Aurora's: in the cluster view, and over the
    /// window from Set Up IAM Sign-In…, for a connection that isn't saved any more; and it changes nothing while the
    /// connection's settings are open with changes not saved, whose Save would make it a MySQL connection again. Open
    /// without changes, they show Aurora's settings once it's done.
    private static func checkMakeAuroraRefusals(app: AppModel, controller: MySQLWindowController) async {
        guard let window = controller.window else { return }
        let workspace = controller.workspace
        // Not saved (any more).
        let gone = SavedConnection(mySQL: MySQLProfile(id: MySQLProfile.ID(UUID()), name: "Self-Test Aurora Not Saved", kind: .mySQL, host: auroraHost,
                                                       authentication: .password(user: "admin")))
        let goneOpen = workspace.connect(gone, using: MadeUpMySQLConnector(behavior: .unreachable))
        let goneModel = AuroraClusterModel(connection: goneOpen, window: controller)
        goneModel.makeAuroraConnection()
        let saidInView = await waitFor(5) { goneModel.actionNote != nil }
        check("mysql aurora: Make It an Aurora Connection… on a connection that isn’t saved any more says so in the cluster view",
              saidInView && goneModel.actionFailed && goneModel.actionNote?.contains("isn’t saved") == true && app.library[gone.id] == nil,
              goneModel.actionNote ?? "nothing said")
        controller.makeAuroraConnection(goneOpen)
        let alerted = await waitFor(5) { window.attachedSheet != nil }
        let words = auroraTexts(in: window.attachedSheet?.contentView)
        if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .alertFirstButtonReturn) }
        check("mysql aurora: …and over the window, from Set Up IAM Sign-In…", alerted && words.contains { $0.contains("isn’t saved") },
              words.isEmpty ? "nothing said" : words.joined(separator: " | "))
        _ = await waitFor { window.attachedSheet == nil }
        workspace.disconnect(gone.id)

        // Open in the Connection Manager, with a change not saved.
        let saved = SavedConnection(mySQL: MySQLProfile(id: MySQLProfile.ID(UUID()), name: "Self-Test Aurora Editing", kind: .mySQL, host: auroraHost,
                                                        authentication: .password(user: "admin")))
        try? await app.library.save(saved, secrets: ConnectionSecrets(password: "pug"))
        let open = workspace.connect(saved, using: MadeUpMySQLConnector(behavior: .unreachable))
        ConnectionManager.show(app: app, over: window, startingWith: .edit(saved.id))
        var editor: MySQLConnectionEditorState?
        _ = await waitFor(10) {
            if case .mySQLEditor(let shown)? = ConnectionManager.shownState?.page { editor = shown }
            return editor?.draft.password == "pug"
        }
        editor?.draft.profile.database = "pugshop"
        let model = AuroraClusterModel(connection: open, window: controller)
        model.makeAuroraConnection()
        _ = await waitFor(5) { model.actionNote != nil || window.attachedSheet?.attachedSheet != nil }
        // The Connection Manager's question about the changes, which a switch made behind the editor's back leads to.
        let question = window.attachedSheet?.attachedSheet
        if let question, let manager = window.attachedSheet { manager.endSheet(question, returnCode: .alertSecondButtonReturn) }
        check("mysql aurora: Make It an Aurora Connection… while the connection’s settings are open with changes not saved says so and changes nothing, so their Save can’t undo it",
              question == nil && app.library[saved.id]?.kind == .mySQL && model.actionFailed && model.actionNote?.contains("Connection Manager") == true
                  && editor?.hasChanges == true,
              "\(app.library[saved.id]?.kind.rawValue ?? "gone"), asked \(question != nil): \(model.actionNote ?? "nothing said")")
        editor?.close()
        ConnectionManager.closeIfOpen()
        _ = await waitFor { window.attachedSheet == nil }

        // Open without changes: the settings shown are read again, Aurora's, at the AWS keys.
        ConnectionManager.show(app: app, over: window, startingWith: .edit(saved.id))
        var unchanged: MySQLConnectionEditorState?
        _ = await waitFor(10) {
            if case .mySQLEditor(let shown)? = ConnectionManager.shownState?.page { unchanged = shown }
            return unchanged?.draft.password == "pug"
        }
        model.makeAuroraConnection()
        var updated: MySQLConnectionEditorState?
        _ = await waitFor(10) {
            if case .mySQLEditor(let shown)? = ConnectionManager.shownState?.page { updated = shown }
            return updated !== unchanged && updated?.tab == .cluster
        }
        check("mysql aurora: …and with them open but unchanged, it makes it an Aurora connection, and they show Aurora’s settings at the AWS keys",
              unchanged != nil && app.library[saved.id]?.kind == .auroraMySQL && updated !== unchanged && updated?.draft.isAurora == true
                  && updated?.tab == .cluster && model.actionNote == nil,
              "\(app.library[saved.id]?.kind.rawValue ?? "gone"); editor: \(updated.map { "\($0.draft.profile.kind.rawValue) on \($0.tab.rawValue)" } ?? "none")")
        updated?.close()
        ConnectionManager.closeIfOpen()
        _ = await waitFor { window.attachedSheet == nil }
        workspace.disconnect(saved.id)
        await app.library.delete([saved.id])
    }

    // MARK: Settings saved elsewhere

    /// The cluster view reads Amazon RDS again once the connection's settings are saved, wherever they were saved (the
    /// Connection Manager may be open over another window): here a save straight to the library makes the MySQL
    /// connection an Aurora one, still without keys.
    private static func checkClusterViewAfterSaveElsewhere(app: AppModel, controller: MySQLWindowController) async {
        let workspace = controller.workspace
        let profile = MySQLProfile(id: MySQLProfile.ID(UUID()), name: "Self-Test Aurora Saved Elsewhere", kind: .mySQL, host: auroraHost,
                                   authentication: .password(user: "admin"), tlsMode: .required)
        let saved = SavedConnection(mySQL: profile)
        try? await app.library.save(saved, secrets: ConnectionSecrets(password: "pug"))
        let open = workspace.connect(saved, using: MadeUpMySQLConnector(behavior: .unreachable))
        let model = workspace.openTool(MySQLToolKind.auroraCluster.identity(), in: open) { AuroraClusterModel(connection: open, window: controller) }
        model.appeared()
        _ = await waitFor(5) { model.missingKeys != nil }
        let before = model.missingKeys
        var aurora = saved
        aurora.settings = .mySQL(AuroraConnectionSettings.auroraProfile(from: profile))
        try? await app.library.save(aurora, secrets: nil)
        let reread = await waitFor(5) { model.missingKeys != nil && model.missingKeys != before }
        check("mysql aurora: the cluster view reads Amazon RDS again once the connection’s settings are saved, wherever that was",
              before == AuroraConnectionSettings.noKeysSentence(saved.name) && reread && !model.isMySQLConnection,
              "\(before ?? "nothing") → \(model.missingKeys ?? "nothing")")
        model.disappeared()
        workspace.closeTabs { $0.model === model }
        workspace.disconnect(saved.id)
        await app.library.delete([saved.id])
    }
}
#endif
