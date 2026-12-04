#if DEBUG
import AppKit
import PuggleDBKit
import os

/// The self-test's checks of choosing a new password when MySQL says an account's has expired. Without a server
/// (`checkMySQLExpiredOffline`): Test Connection's offer and a window's question, against a made-up server whose account's
/// password has expired (`SelfTestExpiredMySQLConnector`). Against a real server (`checkMySQLExpired`, the "expired"
/// area): an account made for it, whose password the administrator expires. Check names start with "mysql expired: ".
extension SelfTest {
    // MARK: Without a server

    static func checkMySQLExpiredOffline(app: AppModel, controller: MySQLWindowController) async {
        checkMySQLExpiredWords()
        await checkMySQLExpiredEditor(app: app)
        await checkMySQLExpiredEditorOffer(app: app)
        await checkMySQLExpiredOverTest(app: app, controller: controller)
        await checkMySQLExpiredWindow(app: app, controller: controller)
        await checkMySQLExpiredSameAccount(app: app, controller: controller)
        await checkMySQLExpiredFromManager(app: app, controller: controller)
        await checkMySQLExpiredStops(app: app, controller: controller)
    }

    private static func expiredConnection(_ name: String, host: String = "db.pugshop.example", user: String = "jane") -> SavedConnection {
        SavedConnection(mySQL: MySQLProfile(id: MySQLProfile.ID(UUID()), name: name, color: .red, kind: .mySQL, host: host, authentication: .password(user: user)))
    }

    /// What the question says, by connection: whether it's saved, whether it's encrypted, which kind it is.
    private static func checkMySQLExpiredWords() {
        func model(_ host: String, usedTLS: Bool, kind: DatabaseKind = .mySQL, isSaved: Bool = true) -> MySQLExpiredPasswordModel {
            MySQLExpiredPasswordModel(expired: MySQLPasswordExpired(user: "jane", server: host + ":3306", usedTLS: usedTLS),
                                      profile: MySQLProfile(kind: kind, host: host, authentication: .password(user: "jane")), connectionName: "Pug Shop",
                                      isSaved: isSaved, expiredPassword: "pug-old") { _ in }
        }
        let saved = model("db.pugshop.example", usedTLS: true)
        let unsaved = model("db.pugshop.example", usedTLS: true, kind: .auroraMySQL, isSaved: false)
        check("mysql expired: the question says who asks, for which account and connection, and where the password is kept",
              saved.explanation == "MySQL asks for a new password for jane on db.pugshop.example:3306 before “Pug Shop” can connect. PuggleDB has the server change it, then keeps it in your keychain."
                  && unsaved.explanation == "Amazon Aurora MySQL asks for a new password for jane on db.pugshop.example:3306 before “Pug Shop” can connect. PuggleDB has the server change it, then fills it in, to be kept in your keychain when you save the connection.",
              saved.explanation + " | " + unsaved.explanation)
        let cautions = [("db.pugshop.example", true), ("db.pugshop.example", false), ("127.0.0.1", false), ("localhost", false), ("[::1]", false)]
            .map { model($0.0, usedTLS: $0.1).caution != nil }
        check("mysql expired: the question cautions about a new password sent without TLS, except to this Mac", cautions == [false, true, false, false, false], "\(cautions)")
        saved.newPassword = "Pug-New-Pass-2"
        let halfTyped = (saved.problem, saved.canChange)
        saved.confirmation = "Pug-New-Pass-3"
        let mismatch = (saved.problem, saved.canChange)
        saved.confirmation = "Pug-New-Pass-2"
        let match = (saved.problem, saved.canChange)
        saved.newPassword = "pug-old"
        saved.confirmation = "pug-old"
        check("mysql expired: the question takes a password typed the same twice, and remarks on the expired one without stopping it",
              halfTyped == (nil, false) && mismatch == ("The two passwords aren’t the same.", false) && match == (nil, true)
                  && saved.remark?.hasPrefix("That’s the password that expired.") == true && saved.canChange,
              "\(halfTyped) \(mismatch) \(match) \(saved.remark ?? "no remark")")
    }

    /// Test Connection's Change Password…, for a saved connection, one whose form was made another account's, a new
    /// one, and accounts whose password isn't the connection's to change.
    private static func checkMySQLExpiredEditor(app: AppModel) async {
        let connector = SelfTestExpiredMySQLConnector()
        let saved = expiredConnection("Self-Test Expired")
        try? await app.library.save(saved, secrets: ConnectionSecrets(password: "pug-old", sshPassword: "pug-ssh"))
        let editor = MySQLConnectionEditorState(app: app, draft: MySQLConnectionDraft(saved: saved), isNew: false, connector: connector, environment: [:])
        _ = await waitFor { editor.draft.password == "pug-old" }
        editor.test()
        _ = await waitFor(10) { !editor.isTesting }
        check("mysql expired: Test Connection says when the account's password has expired, and offers to choose a new one",
              editor.testFailure == "The password for jane on db.pugshop.example:3306 has expired. Choose a new one to sign in." && editor.offersNewPassword,
              editor.testFailure ?? "no failure")

        editor.askForNewPassword()
        let asked = await waitFor { MySQLExpiredPassword.question != nil }
        let question = MySQLExpiredPassword.question
        question?.newPassword = "short"
        question?.confirmation = "short"
        question?.apply()
        let refused = await waitFor { question?.refusal != nil }
        check("mysql expired: a new password the server refuses keeps the question open, saying why, and nothing is kept",
              asked && refused && question?.refusal == SelfTestExpiredMySQLConnector.policyRefusal && MySQLExpiredPassword.question === question
                  && question?.isChanging == false && editor.draft.password == "pug-old", question?.refusal ?? "no refusal")
        question?.newPassword = "Pug-New-Pass-2"
        let forgotten = question?.refusal == nil
        question?.confirmation = "Pug-New-Pass-2"
        question?.apply()
        let tested = await waitFor(10) { editor.testResult != nil }
        let kept = try? await app.library.secrets(for: saved.id)
        check("mysql expired: typing another password takes the refusal away; one the server takes closes the question, is in the form and at once in the keychain (the other secrets as they were), and tests again",
              forgotten && tested && MySQLExpiredPassword.question == nil && connector.taken == ["Pug-New-Pass-2"] && editor.draft.password == "Pug-New-Pass-2"
                  && kept?.password == "Pug-New-Pass-2" && kept?.sshPassword == "pug-ssh" && !editor.hasChanges && editor.expiredPassword == nil,
              editor.testFailure ?? "\(connector.taken)")
        editor.close()

        // The form was made another account's: the saved one's password stays what it was.
        let other = SelfTestExpiredMySQLConnector()
        let changed = MySQLConnectionEditorState(app: app, draft: MySQLConnectionDraft(saved: saved), isNew: false, connector: other, environment: [:])
        _ = await waitFor { changed.draft.password == "Pug-New-Pass-2" }
        changed.draft.user = "ann"
        changed.draft.password = "ann-old"
        await answerExpiredQuestion(changed, with: "Ann-New-Pass-3")
        let untouched = try? await app.library.secrets(for: saved.id)
        check("mysql expired: a new password for another account than the saved one stays in the form until it's saved",
              other.taken == ["Ann-New-Pass-3"] && changed.draft.password == "Ann-New-Pass-3" && untouched?.password == "Pug-New-Pass-2" && changed.hasChanges,
              "\(other.taken) \(changed.draft.password == "Ann-New-Pass-3")")
        changed.close()
        await app.library.delete([saved.id])

        let fresh = SelfTestExpiredMySQLConnector()
        let new = MySQLConnectionEditorState(app: app, draft: MySQLConnectionDraft(saved: expiredConnection("Self-Test Expired New")), isNew: true, connector: fresh,
                                             environment: [:])
        new.draft.password = "pug-old"
        let newID = new.draft.profile.id
        await answerExpiredQuestion(new, with: "Pug-New-Pass-4")
        let unsaved = try? await app.library.secrets(for: newID)
        check("mysql expired: a connection that isn't saved yet has the new password in its form, for its keychain item once it is",
              fresh.taken == ["Pug-New-Pass-4"] && new.draft.password == "Pug-New-Pass-4" && new.testResult != nil && unsaved?.password == nil && app.library[newID] == nil)
        new.close()

        // AWS Secrets Manager's password, and Aurora's own accounts.
        let obstacle = SelfTestExpiredMySQLConnector(obstacle: "It comes from AWS Secrets Manager, so set a new one there.")
        let managed = MySQLConnectionEditorState(app: app, draft: MySQLConnectionDraft(saved: expiredConnection("Self-Test Expired Managed")), isNew: true,
                                                 connector: obstacle, environment: [:])
        managed.test()
        _ = await waitFor(10) { !managed.isTesting }
        check("mysql expired: a password that isn't the connection's to change isn't offered a new one, and the failure says what to do",
              !managed.offersNewPassword && managed.testFailure?.hasSuffix("has expired. It comes from AWS Secrets Manager, so set a new one there.") == true,
              managed.testFailure ?? "no failure")
        managed.close()
        let plain = MySQLConnectionEditorState(app: app, draft: MySQLConnectionDraft(saved: expiredConnection("Self-Test Expired Reach")), isNew: true,
                                               connector: MadeUpMySQLConnector(behavior: .unreachable), environment: [:])
        plain.test()
        _ = await waitFor(10) { !plain.isTesting }
        check("mysql expired: any other failure offers no new password", !plain.offersNewPassword && plain.testFailure?.contains("can’t be reached") == true)
        plain.close()

        // A keychain that can't take it: the server has the new password all the same.
        let locked = LibraryModel(store: nil, secrets: SelfTestLockedSecretStore(), initial: ConnectionLibrary(connections: [saved]))
        let problem = await MySQLExpiredPassword.keep("Pug-New-Pass-7", for: saved, in: locked)
        check("mysql expired: when the keychain can't take the new password, it says so and to type it in the connection's settings",
              problem == "The server has the new password, but PuggleDB couldn’t keep it, so type it in the connection’s settings. The made-up keychain is locked.",
              problem ?? "no problem")
    }

    /// Test Connection's Change Password… offers the new password to the account's other saved connections, as a window's
    /// question does, and keeps it for them, not for another account's; the form keeps what was typed in it, the new
    /// password aside.
    private static func checkMySQLExpiredEditorOffer(app: AppModel) async {
        let saved = expiredConnection("Self-Test Expired Editor")
        let copy = expiredConnection("Self-Test Expired Editor Copy")
        let other = expiredConnection("Self-Test Expired Editor Other", user: "ann")
        for each in [saved, copy, other] { try? await app.library.save(each, secrets: ConnectionSecrets(password: "pug-old")) }
        let editor = MySQLConnectionEditorState(app: app, draft: MySQLConnectionDraft(saved: saved), isNew: false, connector: SelfTestExpiredMySQLConnector(),
                                                environment: [:])
        _ = await waitFor { editor.draft.password == "pug-old" }
        // A change not saved yet, which the new password mustn't undo.
        editor.draft.profile.database = "pugshop"
        let typed = editor.draft.makeProfile()
        editor.test()
        _ = await waitFor(10) { !editor.isTesting && editor.offersNewPassword }
        editor.askForNewPassword()
        _ = await waitFor { MySQLExpiredPassword.question != nil }
        let question = MySQLExpiredPassword.question
        let offered = question?.otherConnections.map(\.id) ?? []
        let onAtFirst = question?.keepsForOthers == true
        question?.newPassword = "Pug-New-Pass-11"
        question?.confirmation = "Pug-New-Pass-11"
        question?.apply()
        // The others get it once the form has it, before Test Connection runs again.
        _ = await waitFor(10) { editor.expiredPassword == nil && !editor.isTesting && editor.testResult != nil }
        var copied: String?
        for _ in 0..<40 where copied != "Pug-New-Pass-11" {
            copied = (try? await app.library.secrets(for: copy.id))?.password
            try? await Task.sleep(for: .milliseconds(25))
        }
        let untouched = (try? await app.library.secrets(for: other.id))?.password
        let own = (try? await app.library.secrets(for: saved.id))?.password
        check("mysql expired: Test Connection’s Change Password… offers the new password to the account’s other saved connections and keeps it for them, the form keeping what was typed",
              offered == [copy.id] && onAtFirst && copied == "Pug-New-Pass-11" && untouched == "pug-old" && own == "Pug-New-Pass-11"
                  && editor.draft.password == "Pug-New-Pass-11" && editor.draft.makeProfile() == typed && editor.hasChanges,
              "offered \(offered.count); copy \(copied ?? "none"), other account \(untouched ?? "none"), own \(own ?? "none"); form’s database “\(editor.draft.profile.database)”")
        editor.close()
        await app.library.delete([saved.id, copy.id, other.id])
    }

    /// Change Password… in the Connection Manager: the question shows over Test Connection's sheet, which stays, and says
    /// what the second test found.
    private static func checkMySQLExpiredOverTest(app: AppModel, controller: MySQLWindowController) async {
        guard let window = controller.window else { return }
        ConnectionManager.show(app: app, over: window, startingWith: .newConnection)
        _ = await waitFor { window.attachedSheet != nil }
        let editor = MySQLConnectionEditorState(app: app, draft: MySQLConnectionDraft(saved: expiredConnection("Self-Test Expired Sheets")), isNew: true,
                                                connector: SelfTestExpiredMySQLConnector(), environment: [:])
        editor.draft.password = "pug-old"
        ConnectionManager.shownState?.page = .mySQLEditor(editor)
        editor.test()
        let shown = await waitFor(10) { !editor.isTesting && window.attachedSheet?.attachedSheet != nil }
        let testSheet = window.attachedSheet?.attachedSheet
        editor.askForNewPassword()
        _ = await waitFor { MySQLExpiredPassword.sheet != nil }
        let overTest = MySQLExpiredPassword.sheet?.isVisible == true && MySQLExpiredPassword.sheet?.sheetParent === testSheet
        MySQLExpiredPassword.question?.newPassword = "Pug-New-Pass-8"
        MySQLExpiredPassword.question?.confirmation = "Pug-New-Pass-8"
        MySQLExpiredPassword.question?.apply()
        let tested = await waitFor(10) { editor.testResult != nil }
        let back = await waitFor { testSheet?.attachedSheet == nil && window.attachedSheet?.attachedSheet === testSheet }
        check("mysql expired: in the Connection Manager the question shows over Test Connection's sheet, which stays and says what the next test found",
              shown && overTest && tested && back, "shown \(shown), over the test \(overTest), tested \(tested), back \(back)")
        editor.showsTest = false
        ConnectionManager.closeIfOpen()
        _ = await waitFor { window.attachedSheet == nil }
    }

    /// Tests an editor whose account's password has expired, and answers the question Change Password… asks.
    private static func answerExpiredQuestion(_ editor: MySQLConnectionEditorState, with password: String) async {
        editor.test()
        _ = await waitFor(10) { !editor.isTesting && editor.offersNewPassword }
        editor.askForNewPassword()
        _ = await waitFor { MySQLExpiredPassword.question != nil }
        let question = MySQLExpiredPassword.question
        question?.newPassword = password
        question?.confirmation = password
        question?.apply()
        // Test Connection runs again once the password is changed, and forgets that it had expired as it starts.
        _ = await waitFor(10) { editor.expiredPassword == nil && !editor.isTesting }
    }

    /// A window's connection asks over its window: cancelled, it failed with the sentence; asked again, the password is
    /// changed, kept, and connected with. Nobody is asked about a connection no window is connecting.
    private static func checkMySQLExpiredWindow(app: AppModel, controller: MySQLWindowController) async {
        let connector = SelfTestExpiredMySQLConnector()
        let saved = expiredConnection("Self-Test Expired Window")
        try? await app.library.save(saved, secrets: ConnectionSecrets(password: "pug-old"))
        let workspace = controller.workspace
        let before = workspace.treeSelection
        let open = workspace.connect(saved, using: connector)
        let asked = await waitFor { MySQLExpiredPassword.question != nil }
        var connecting = false
        if case .connecting = open.state { connecting = true }
        let overWindow = controller.window?.attachedSheet != nil
        check("mysql expired: connecting from a window asks for a new password over it, the connection connecting meanwhile",
              asked && connecting && overWindow && MySQLExpiredPassword.question?.connectionName == "Self-Test Expired Window", "\(open.state)")
        MySQLExpiredPassword.question?.cancel()
        let failed = await waitFor { if case .failed = open.state { true } else { false } }
        var sentence = ""
        if case .failed(let message) = open.state { sentence = message }
        let closed = await waitFor { controller.window?.attachedSheet == nil }
        let untouched = try? await app.library.secrets(for: saved.id)
        check("mysql expired: cancelling fails the connection with the sentence, with nothing sent and nothing kept",
              failed && closed && sentence == "The password for jane on db.pugshop.example:3306 has expired. Choose a new one to sign in."
                  && connector.tried.isEmpty && untouched?.password == "pug-old", sentence)
        open.start()
        _ = await waitFor { MySQLExpiredPassword.question != nil }
        MySQLExpiredPassword.question?.newPassword = "Pug-New-Pass-5"
        MySQLExpiredPassword.question?.confirmation = "Pug-New-Pass-5"
        MySQLExpiredPassword.question?.apply()
        let reached = await waitFor(10) { if case .failed(let message) = open.state { message == SelfTestExpiredMySQLConnector.reached } else { false } }
        let kept = try? await app.library.secrets(for: saved.id)
        check("mysql expired: Retry asks again, and the new password is changed, kept in the keychain and connected with",
              reached && connector.taken == ["Pug-New-Pass-5"] && connector.signIns.last == "Pug-New-Pass-5" && kept?.password == "Pug-New-Pass-5"
                  && MySQLExpiredPassword.question == nil, "\(open.state)")
        workspace.disconnect(saved.id)

        // A task's connection: nobody is there to ask.
        let task = SelfTestExpiredMySQLConnector()
        var refusal: MySQLPasswordExpired?
        do {
            _ = try await task.connect(saved, secrets: ConnectionSecrets(password: "pug-old"))
        } catch {
            refusal = error as? MySQLPasswordExpired
        }
        check("mysql expired: a connection no window is connecting (a task's) isn't asked about: it fails with the sentence",
              refusal?.user == "jane" && MySQLExpiredPassword.question == nil && task.tried.isEmpty)
        workspace.treeSelection = before
        await app.library.delete([saved.id])
    }

    /// The same account's other saved connections (a copy of the connection, say) keep the expired password unless they
    /// get the new one too: the question offers it to them, on at first, but not to another account's connection to the
    /// same server; turned off, they keep what they have.
    private static func checkMySQLExpiredSameAccount(app: AppModel, controller: MySQLWindowController) async {
        let saved = expiredConnection("Self-Test Expired Account")
        let copy = expiredConnection("Self-Test Expired Account Copy")
        let other = expiredConnection("Self-Test Expired Other Account", user: "ann")
        for each in [saved, copy, other] { try? await app.library.save(each, secrets: ConnectionSecrets(password: "pug-old")) }
        let workspace = controller.workspace
        let before = workspace.treeSelection
        /// Connects `saved`, whose password has expired, and answers with `password`, keeping it for the others or not;
        /// what the question offered, and the copy's and the other account's passwords after.
        func renew(to password: String, forOthers: Bool) async -> (offered: [ConnectionProfile.ID], onAtFirst: Bool, offer: String?, copy: String?, other: String?) {
            let open = workspace.connect(saved, using: SelfTestExpiredMySQLConnector())
            _ = await waitFor { MySQLExpiredPassword.question != nil }
            let question = MySQLExpiredPassword.question
            let offered = (question?.otherConnections.map(\.id) ?? [], question?.keepsForOthers == true, question?.othersOffer)
            question?.keepsForOthers = forOthers
            question?.newPassword = password
            question?.confirmation = password
            question?.apply()
            // What's kept is in the keychain before the connection tries the new password.
            _ = await waitFor(10) { if case .failed(let message) = open.state { message == SelfTestExpiredMySQLConnector.reached } else { false } }
            let copied = (try? await app.library.secrets(for: copy.id))?.password
            workspace.disconnect(saved.id)
            return (offered.0, offered.1, offered.2, copied, (try? await app.library.secrets(for: other.id))?.password)
        }
        let kept = await renew(to: "Pug-New-Pass-9", forOthers: true)
        check("mysql expired: a new password is kept for the same account’s other saved connections too, and not for another account’s",
              kept.offered == [copy.id] && kept.onAtFirst && kept.offer?.contains("“Self-Test Expired Account Copy”") == true
                  && kept.copy == "Pug-New-Pass-9" && kept.other == "pug-old",
              "offered \(kept.offer ?? "nothing"); copy \(kept.copy ?? "none"), other account \(kept.other ?? "none")")
        let declined = await renew(to: "Pug-New-Pass-10", forOthers: false)
        let own = (try? await app.library.secrets(for: saved.id))?.password
        check("mysql expired: …and, with that turned off, only the connection that connected keeps it",
              own == "Pug-New-Pass-10" && declined.copy == "Pug-New-Pass-9" && declined.other == "pug-old",
              "own \(own ?? "none"), copy \(declined.copy ?? "none"), other account \(declined.other ?? "none")")
        workspace.treeSelection = before
        await app.library.delete([saved.id, copy.id, other.id])
    }

    /// Connecting from the Connection Manager, whose sheet is closing as the server answers: the question shows over the
    /// window, and stays until it's answered.
    private static func checkMySQLExpiredFromManager(app: AppModel, controller: MySQLWindowController) async {
        guard let window = controller.window else { return }
        let connector = SelfTestExpiredMySQLConnector()
        let saved = expiredConnection("Self-Test Expired Manager")
        try? await app.library.save(saved, secrets: ConnectionSecrets(password: "pug-old"))
        let before = controller.workspace.treeSelection
        ConnectionManager.show(app: app, over: window, startingWith: .edit(saved.id))
        _ = await waitFor { window.attachedSheet != nil }
        try? await Task.sleep(for: .milliseconds(500))
        let manager = window.attachedSheet
        ConnectionManager.closeIfOpen()
        let stillAttached = window.attachedSheet === manager
        controller.workspace.connect(saved, using: connector)
        let asked = await waitFor { MySQLExpiredPassword.sheet != nil }
        let parentAtOnce = MySQLExpiredPassword.sheet?.sheetParent
        try? await Task.sleep(for: .milliseconds(900))
        let stays = MySQLExpiredPassword.sheet?.isVisible == true && MySQLExpiredPassword.sheet?.sheetParent === window && window.attachedSheet === MySQLExpiredPassword.sheet
        check("mysql expired: connecting from the Connection Manager, whose sheet is still closing, asks over the window",
              asked && stays, "asked \(asked), manager still attached \(stillAttached), parent at once \(parentAtOnce === window ? "window" : parentAtOnce === manager ? "manager" : "none"), visible \(MySQLExpiredPassword.sheet?.isVisible == true), attached \(window.attachedSheet === MySQLExpiredPassword.sheet)")
        MySQLExpiredPassword.question?.cancel()
        _ = await waitFor { window.attachedSheet == nil }
        controller.workspace.disconnect(saved.id)
        controller.workspace.treeSelection = before
        await app.library.delete([saved.id])
    }

    /// Stopping while the question shows: disconnecting closes it; a password the server takes all the same is kept; and
    /// two connections' questions come one after the other.
    private static func checkMySQLExpiredStops(app: AppModel, controller: MySQLWindowController) async {
        let workspace = controller.workspace
        let before = workspace.treeSelection
        let first = expiredConnection("Self-Test Expired First")
        let second = expiredConnection("Self-Test Expired Second", user: "ann")
        for saved in [first, second] { try? await app.library.save(saved, secrets: ConnectionSecrets(password: "pug-old")) }
        let connector = SelfTestExpiredMySQLConnector()
        workspace.connect(first, using: connector)
        _ = await waitFor { MySQLExpiredPassword.question?.connectionName == "Self-Test Expired First" }
        workspace.connect(second, using: connector)
        try? await Task.sleep(for: .milliseconds(150))
        let oneAtATime = MySQLExpiredPassword.question?.connectionName == "Self-Test Expired First"
        workspace.disconnect(first.id)
        let next = await waitFor { MySQLExpiredPassword.question?.connectionName == "Self-Test Expired Second" }
        check("mysql expired: disconnecting closes the question, and another connection's, which waited, shows",
              oneAtATime && next && connector.tried.isEmpty, MySQLExpiredPassword.question?.connectionName ?? "no question")
        workspace.disconnect(second.id)
        let gone = await waitFor { MySQLExpiredPassword.question == nil && controller.window?.attachedSheet == nil }
        check("mysql expired: the last question closes with its connection", gone)

        // The server takes the password while the connection is being disconnected: it's the account's, so it's kept.
        let slow = SelfTestExpiredMySQLConnector(delay: .milliseconds(400))
        workspace.connect(first, using: slow)
        _ = await waitFor { MySQLExpiredPassword.question != nil }
        let question = MySQLExpiredPassword.question
        question?.newPassword = "Pug-New-Pass-6"
        question?.confirmation = "Pug-New-Pass-6"
        question?.apply()
        let changing = question?.isChanging == true
        workspace.disconnect(first.id)
        _ = await waitFor(10) { MySQLExpiredPassword.question == nil }
        var kept: String?
        for _ in 0..<40 where kept != "Pug-New-Pass-6" {
            kept = (try? await app.library.secrets(for: first.id))?.password
            try? await Task.sleep(for: .milliseconds(25))
        }
        check("mysql expired: a password the server takes while the connection is disconnected is kept, and nothing connects with it",
              changing && slow.taken == ["Pug-New-Pass-6"] && kept == "Pug-New-Pass-6" && slow.signIns.count == 1, "\(slow.taken) \(slow.signIns.count)")
        workspace.treeSelection = before
        await app.library.delete([first.id, second.id])
    }

    // MARK: Against a real server

    /// An account of its own, `puggledb_t_expired_…`, made by the sample connection's administrator with a password that
    /// has expired (and a history, so it can't be used again): Test Connection's question with the server's own refusal and
    /// then a password it takes; then, expired again, a read-only connection in the window; then, expired once more, the
    /// account's other saved connection, whose new password the open one's next connections sign in with. The account is
    /// dropped after.
    static func checkMySQLExpired(app: AppModel, controller: MySQLWindowController, connection: RelationalOpenConnection) async {
        guard let admin = connection.mySQLSession, var profile = connection.mySQLProfile else {
            check("mysql expired: the sample connection is connected", false)
            return
        }
        let user = "puggledb_t_expired_" + String(format: "%08x", UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince1970)))
        let passwords = (0..<4).map { _ in MySQLAccounts.generatePassword(length: 20) + "a1-B" }
        profile.id = MySQLProfile.ID(UUID())
        profile.name = "Pug Shop (expired)"
        profile.authentication = .password(user: user)
        profile.database = ""
        var saved = SavedConnection(mySQL: profile)
        try? await app.library.save(saved, secrets: ConnectionSecrets(password: passwords[0]))
        let workspace = controller.workspace
        /// The account's other saved connection.
        var twin: SavedConnection?
        do {
            _ = try await admin.execute("CREATE USER '\(user)'@'%' IDENTIFIED BY '\(passwords[0])' PASSWORD EXPIRE PASSWORD HISTORY 5", in: "")
            _ = try await admin.execute("GRANT SELECT ON pugshop.* TO '\(user)'@'%'", in: "")

            let editor = MySQLConnectionEditorState(app: app, draft: MySQLConnectionDraft(saved: saved), isNew: false, environment: [:])
            _ = await waitFor { editor.draft.password == passwords[0] }
            editor.test()
            _ = await waitFor(30) { !editor.isTesting }
            let signingIn = editor.testSteps.first { $0.kind == .authenticating }
            check("mysql expired: Test Connection to a real server fails on signing in, saying the password has expired, and offers to choose a new one",
                  signingIn?.outcome == .failed && editor.testFailure == signingIn?.detail && editor.testFailure?.hasPrefix("The password for \(user) on ") == true
                      && editor.offersNewPassword, editor.testFailure ?? "no failure")
            editor.askForNewPassword()
            _ = await waitFor { MySQLExpiredPassword.question != nil }
            let question = MySQLExpiredPassword.question
            let advised = await waitFor(10) { question.map { $0.advice != MySQLPasswordPolicy.usualAdvice } ?? false }
            let policy = try await MySQLPasswordPolicy.read(session: admin)
            check("mysql expired: the question's advice is the server's password policy, read on the other connection to it that's open",
                  advised && question?.advice == policy?.summary ?? "The server doesn’t check how strong a new password is.", question?.advice ?? "no question")
            question?.newPassword = passwords[0]
            question?.confirmation = passwords[0]
            let remarks = question?.remark != nil
            question?.apply()
            _ = await waitFor(30) { question?.refusal != nil || MySQLExpiredPassword.question == nil }
            check("mysql expired: the expired password is remarked on, and the server's refusal of it (its history) keeps the question open, in PuggleDB's words and without the password",
                  remarks && question?.refusal?.contains("has had it before") == true && question?.refusal?.contains(passwords[0]) == false
                      && MySQLExpiredPassword.question === question, question?.refusal ?? "no refusal")
            question?.newPassword = passwords[1]
            question?.confirmation = passwords[1]
            question?.apply()
            let tested = await waitFor(60) { editor.expiredPassword == nil && !editor.isTesting }
            let kept = try await app.library.secrets(for: saved.id)
            check("mysql expired: a new password the server takes is kept in the keychain, and Test Connection then signs in with it",
                  tested && editor.testResult != nil && kept.password == passwords[1] && !editor.hasChanges, editor.testFailure ?? "")
            editor.close()

            _ = try await admin.execute("ALTER USER '\(user)'@'%' PASSWORD EXPIRE", in: "")
            profile.isReadOnly = true
            saved.settings = .mySQL(profile)
            try await app.library.save(saved, secrets: nil)
            let open = workspace.connect(saved)
            let asked = await waitFor(30) { MySQLExpiredPassword.question != nil }
            let overWindow = controller.window?.attachedSheet != nil
            MySQLExpiredPassword.question?.newPassword = passwords[2]
            MySQLExpiredPassword.question?.confirmation = passwords[2]
            MySQLExpiredPassword.question?.apply()
            let connected = await waitFor(60) { open.session != nil || { if case .failed = open.state { true } else { false } }() }
            let keptAgain = try await app.library.secrets(for: saved.id)
            let signedIn = try? await open.mySQLSession?.query("SELECT CURRENT_USER()", in: "").rows.first?.first ?? nil
            check("mysql expired: connecting from a window (a read-only connection) asks over it, changes the password on the server, keeps it and connects with it",
                  asked && overWindow && connected && open.session != nil && signedIn == user + "@%" && keptAgain.password == passwords[2] && open.isReadOnly
                      && MySQLExpiredPassword.question == nil, "\(open.state)")

            // The account's other saved connection, its password expired once more: the new one chosen from it is the open
            // connection's too, so a connection it opens next (a console's) signs in with it, not the one the server dropped.
            var other = profile
            other.id = MySQLProfile.ID(UUID())
            other.name = "Pug Shop (expired, again)"
            other.isReadOnly = false
            let second = SavedConnection(mySQL: other)
            twin = second
            try await app.library.save(second, secrets: ConnectionSecrets(password: passwords[2]))
            _ = try await admin.execute("ALTER USER '\(user)'@'%' PASSWORD EXPIRE", in: "")
            let secondOpen = workspace.connect(second)
            _ = await waitFor(30) { MySQLExpiredPassword.question != nil }
            let offered = MySQLExpiredPassword.question?.otherConnections.map(\.id) ?? []
            MySQLExpiredPassword.question?.newPassword = passwords[3]
            MySQLExpiredPassword.question?.confirmation = passwords[3]
            MySQLExpiredPassword.question?.apply()
            let secondConnected = await waitFor(60) { secondOpen.session != nil || { if case .failed = secondOpen.state { true } else { false } }() }
            var signedInAgain: String?
            var refused = "the first connection isn’t connected"
            if let session = open.mySQLSession {
                do {
                    let next = try await session.openConnection(database: "")
                    signedInAgain = try await next.query("SELECT CURRENT_USER()").rows.first?.first ?? nil
                    await next.close()
                } catch {
                    refused = OpenConnection.message(error)
                }
            }
            check("mysql expired: a new password chosen from the account’s other saved connection is the open connection’s too: its next connection signs in with it",
                  offered.contains(saved.id) && secondConnected && secondOpen.session != nil && signedInAgain == user + "@%",
                  signedInAgain.map { "signed in as \($0)" } ?? refused + " (\(secondOpen.state))")
        } catch {
            check("mysql expired: the account is made and expired", false, OpenConnection.message(error))
        }
        MySQLExpiredPassword.question?.cancel()
        workspace.disconnect(saved.id)
        if let twin { workspace.disconnect(twin.id) }
        await app.library.delete([saved.id] + (twin.map { [$0.id] } ?? []))
        do {
            _ = try await admin.execute("DROP USER IF EXISTS '\(user)'@'%'", in: "")
        } catch {
            check("mysql expired: the account is dropped again", false, OpenConnection.message(error))
        }
        workspace.treeSelection = .connection(connection.id)
    }
}

/// A keychain that's locked: nothing can be read or saved.
nonisolated struct SelfTestLockedSecretStore: SecretStore {
    static let locked = DatabaseError.configuration(message: "The made-up keychain is locked.")

    func secret(_ kind: SecretKind, for connection: ConnectionProfile.ID) async throws -> Data? { throw Self.locked }
    func setSecret(_ secret: Data?, _ kind: SecretKind, for connection: ConnectionProfile.ID) async throws { throw Self.locked }
    func deleteSecrets(for connection: ConnectionProfile.ID) async throws { throw Self.locked }
}

/// A made-up MySQL server whose account's password has expired: signing in throws `MySQLPasswordExpired` until the
/// password is changed, and then takes only the new one. It refuses short passwords, as a password policy does. Test
/// Connection then works; connecting says it was reached (`reached`), and goes no further.
nonisolated private final class SelfTestExpiredMySQLConnector: RelationalConnecting, MySQLPasswordChanging {
    static let reached = "The made-up server was reached with the new password."
    static let policyRefusal = "The made-up server refused the new password: it doesn’t meet the server’s password policy."

    private struct State {
        var tried: [String] = []
        var taken: [String] = []
        var signIns: [String?] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    /// Why the password can't be changed here, if it can't.
    private let obstacle: String?
    /// How long the server takes with a new password; stopping doesn't interrupt it, as it doesn't a statement that's sent.
    private let delay: Duration

    init(obstacle: String? = nil, delay: Duration = .zero) {
        self.obstacle = obstacle
        self.delay = delay
    }

    /// The new passwords the server was given, and those it took.
    var tried: [String] { state.withLock { $0.tried } }
    var taken: [String] { state.withLock { $0.taken } }
    /// The passwords sign-ins came with.
    var signIns: [String?] { state.withLock { $0.signIns } }

    func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        try signIn(saved, secrets: secrets)
        return RelationalTestResult(serverDescription: "MySQL 8.4.13", tlsVersion: "TLS 1.3", databases: ["pugshop"])
    }

    func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        try await MySQLExpiredPassword.connecting(saved, secrets: secrets, changer: self) { secrets in
            try self.signIn(saved, secrets: secrets)
            throw DatabaseError.connection(message: Self.reached)
        }
    }

    func changeExpiredPassword(of saved: SavedConnection, secrets: ConnectionSecrets, to newPassword: String) async throws {
        state.withLock { $0.tried.append(newPassword) }
        if delay > .zero {
            let delay = delay
            await Task.detached { try? await Task.sleep(for: delay) }.value
        }
        guard newPassword.count >= 8 else { throw DatabaseError.configuration(message: Self.policyRefusal) }
        state.withLock { $0.taken.append(newPassword) }
    }

    private func signIn(_ saved: SavedConnection, secrets: ConnectionSecrets) throws {
        let current = state.withLock { state in
            state.signIns.append(secrets.password)
            return state.taken.last
        }
        guard let current, secrets.password == current else {
            throw MySQLPasswordExpired(user: saved.mySQL?.authentication.userName ?? "", server: (saved.mySQL?.host ?? "") + ":3306", usedTLS: true, obstacle: obstacle)
        }
    }
}
#endif
