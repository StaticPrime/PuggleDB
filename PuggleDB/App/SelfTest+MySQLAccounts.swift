#if DEBUG
import AppKit
import PuggleDBKit
import SwiftUI
import os

/// The Admin area's checks of Accounts and Roles, the account sheet and the Privileges sheet on a made-up MySQL server
/// (`MadeUpMySQLServer`), with no server and nothing sent. Part of the main self-test (`-DBSelfTest YES`, or
/// `-DBSelfTestOnly mysql`); check names start "mysql admin: ".
extension SelfTest {
    static func checkMySQLAccountsOffline(app: AppModel, controller: MySQLWindowController) async {
        let workspace = controller.workspace
        let selectionBefore = workspace.treeSelection
        let server = MadeUpMySQLServer("Self-Test Accounts")
        guard let connection = await server.connect(app: app, in: workspace) else {
            check("mysql admin: a made-up MySQL server connects for Accounts and Roles", false)
            return
        }
        await checkMySQLAccountWords(server: server, connection: connection)
        await checkMySQLAccountSettings(server: server, connection: connection)
        checkMySQLAccountNames(connection: connection)
        checkMySQLAccountNumbers(connection: connection)
        checkMySQLAccountLayout(connection: connection)
        await checkMySQLGrantDatabases(controller, server: server, connection: connection)
        await checkMySQLAccountsPartlyMade(controller, server: server, connection: connection)
        await checkMySQLPrivilegesPartlyMade(controller, server: server, connection: connection)
        await checkMySQLOwnAccount(app: app, controller, server: server, connection: connection)
        await checkMySQLAccountsNotConfirmed(app: app, controller)
        server.respond(nil)
        workspace.closeTabs { $0.connection === connection }
        workspace.disconnect(server.saved.id)
        await app.library.delete([server.saved.id])
        workspace.treeSelection = selectionBefore
    }

    // MARK: Words

    /// What the tab and its sheets call things: the sign-in new accounts get, rules on reusing passwords, and the buttons.
    private static func checkMySQLAccountWords(server: MadeUpMySQLServer, connection: RelationalOpenConnection) async {
        server.respond { sql in MadeUpMySQLAccounts.answer(sql) }
        let accounts = MySQLAccountsModel(connection: connection)
        await accounts.load()
        check("mysql admin: the status bar of Accounts and Roles names the sign-in new accounts get as the list does",
              accounts.settingsSummary == "New accounts: Caching SHA-2 password · passwords don’t expire", accounts.settingsSummary ?? "nothing")
        let rules = [MySQLAccountOverview.reuseRule(nil, serverDefault: 0, "password"), MySQLAccountOverview.reuseRule(nil, serverDefault: 365, "day"),
                     MySQLAccountOverview.reuseRule(0, serverDefault: 5, "day"), MySQLAccountOverview.reuseRule(5, serverDefault: 0, "password"),
                     MySQLAccountOverview.reuseRule(nil, serverDefault: nil, "day")]
        check("mysql admin: an account that may use any old password again is said to have no limit, not 0 passwords or 0 days",
              rules == ["Server default (no limit)", "Server default (365 days)", "No limit", "5 passwords", "Server default"], rules.joined(separator: ", "))
        func sheet(_ kind: MySQLAccountDraft.Kind, existing: MySQLAccount? = nil) -> MySQLAccountSheetState {
            MySQLAccountSheetState(existing: existing, kind: kind, connection: connection, settings: accounts.settings, roles: [])
        }
        let titles = [sheet(.user), sheet(.role), sheet(.user, existing: accounts.accounts.first)].map(\.actionTitle)
        check("mysql admin: the account sheet’s button says what it makes: Create User, Create Role, or Apply for a change",
              titles == ["Create User", "Create Role", "Apply"], titles.joined(separator: ", "))
    }
}

extension SelfTest {
    // MARK: Account settings

    /// Account settings that can't be read are said in a bar, as New User… then goes by those read before, or MySQL's usual
    /// ones.
    private static func checkMySQLAccountSettings(server: MadeUpMySQLServer, connection: RelationalOpenConnection) async {
        let refusal = "The self-test refused the settings."
        let fails = OSAllocatedUnfairLock(initialState: false)
        server.respond { sql in
            sql.contains("@@default_password_lifetime") && fails.withLock { $0 } ? MadeUpMySQLServer.refused(refusal, number: 1105) : MadeUpMySQLAccounts.answer(sql)
        }
        let accounts = MySQLAccountsModel(connection: connection)
        await accounts.load()
        let before = accounts.settingsProblem
        fails.withLock { $0 = true }
        await accounts.load()
        let kept = accounts.settings, again = accounts.settingsProblem ?? "nothing"
        let never = MySQLAccountsModel(connection: connection)
        await never.load()
        check("mysql admin: account settings that can’t be read are said, with what New User… goes by, the accounts listed all the same",
              before == nil && kept != nil && again == "The server’s account settings couldn’t be read, so New User… goes by those read before. " + refusal
                  && never.settingsProblem == "The server’s account settings couldn’t be read, so New User… goes by MySQL’s usual ones. " + refusal
                  && never.accounts.count == 3 && never.problem == nil, "\(before ?? "nothing") | \(again) | \(never.settingsProblem ?? "nothing")")
        fails.withLock { $0 = false }
        await accounts.load()
        check("mysql admin: …until they’re read", accounts.settingsProblem == nil, accounts.settingsProblem ?? "")
    }

    // MARK: Names and numbers

    /// Every field and stepper of the account sheet's sections and of the Privileges sheet has a name of its own for
    /// VoiceOver, and every column of the list of accounts a title. (SwiftUI draws the sheets' menus and checkboxes itself,
    /// and shows them only to an assistive app.)
    private static func checkMySQLAccountNames(connection: RelationalOpenConnection) {
        var names: [String: [String]] = [:], unnamed: [String] = []
        func look(at place: String, _ view: some View) {
            let controls = mySQLAccountControls(in: view)
            names[place] = controls.map(\.name)
            unnamed += controls.filter { $0.name.isEmpty }.map { "\(place): \($0.role)" }
        }
        let state = mySQLAccountSheet(connection: connection)
        for section in state.sections {
            state.section = section
            look(at: section.rawValue, MySQLAccountSheet(state: state))
        }
        let editor = MySQLGrantEditorState(grantee: MySQLAccountName(user: "app"), isRole: false, connection: connection, original: [], dynamicPrivileges: [],
                                           partialRevokes: false, revoked: [], focus: nil)
        editor.newKind = .database
        editor.newIsPattern = true
        look(at: "Privileges", MySQLGrantEditorSheet(state: editor))
        check("mysql admin: every field and stepper of the account and Privileges sheets has a name for VoiceOver",
              unnamed.isEmpty && names["General"]?.count == 5 && names["Limits"]?.count == 4 && names["TLS"] == ["Issuer", "Subject", "Cipher"]
                  && names["Privileges"] == ["Pattern"], "unnamed: \(unnamed.joined(separator: ", ")); \(names)")
        var titles: [String] = []
        mySQLAccountView(MySQLAccountsView(model: MySQLAccountsModel(connection: connection)), size: NSSize(width: 1000, height: 600)) { host in
            titles = descendants(of: host, NSTableView.self).first?.tableColumns.map(\.title) ?? []
        }
        check("mysql admin: every column of the list of accounts has a title", titles == ["Account", "Host", "Signs In With", "Status"], titles.joined(separator: ", "))
    }

    /// The numbers of a password's rules can be typed as well as stepped, and one the server wouldn't take is said rather
    /// than changed for another.
    private static func checkMySQLAccountNumbers(connection: RelationalOpenConnection) {
        let state = mySQLAccountSheet(connection: connection)
        state.section = .password
        let controls = mySQLAccountControls(in: MySQLAccountSheet(state: state))
        let numbers = ["Days until the password expires", "Passwords that can’t be reused", "Days before a password can be reused",
                       "Failed sign-ins in a row that lock the account", "Days it stays locked"]
        let fields = controls.filter { $0.role == .textField }.map(\.name), steppers = controls.filter { $0.role == .incrementor }.map(\.name)
        check("mysql admin: each number of a password’s rules has a field to type it in beside its arrows, both named for what it is",
              fields == numbers && steppers == numbers, "fields: \(fields); steppers: \(steppers)")
        var typed = 0
        mySQLAccountView(MySQLAccountSheet(state: state), size: NSSize(width: 640, height: 800)) { host in
            guard let field = descendants(of: host, NSTextField.self).first(where: { $0.isEditable && $0.stringValue == "90" }) else { return }
            host.window?.makeFirstResponder(field)
            (field.currentEditor() as? NSTextView)?.selectAll(nil)
            (field.currentEditor() as? NSTextView)?.insertText("365", replacementRange: NSRange(location: NSNotFound, length: 0))
            host.window?.makeFirstResponder(nil)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            typed = state.lifetimeDays
        }
        check("mysql admin: …which takes what’s typed", typed == 365, "\(typed)")
        state.lifetimeDays = 99_999
        check("mysql admin: …and one out of MySQL’s range is said, and keeps Apply off",
              state.problems.contains("A password lifetime is a number of days from 1 to 65,535.") && !state.canApply, state.problems.joined(separator: " "))
    }

    // MARK: Layout

    /// New User's General section shows whole, without scrolling to Locked and Comment.
    private static func checkMySQLAccountLayout(connection: RelationalOpenConnection) {
        let new = MySQLAccountSheetState(existing: nil, kind: .user, connection: connection, settings: nil, roles: [])
        var heights: (content: CGFloat, visible: CGFloat) = (0, 0)
        mySQLAccountView(MySQLAccountSheet(state: new), size: NSSize(width: 640, height: 800)) { host in
            let form = descendants(of: host, NSScrollView.self).first { !descendants(of: $0.documentView ?? $0, NSTextField.self).isEmpty }
            heights = (form?.documentView?.frame.height ?? 0, form?.contentView.bounds.height ?? 0)
        }
        check("mysql admin: New User shows its whole form, Locked and Comment included, without scrolling",
              heights.content > 250 && heights.content <= heights.visible, "\(heights.content) pt in \(heights.visible)")
    }

    // MARK: Privileges

    /// The Privileges sheet's Add a level starts on the database its sheet is about, else the one selected in the window, else
    /// the first that isn't the server's own.
    private static func checkMySQLGrantDatabases(_ controller: MySQLWindowController, server: MadeUpMySQLServer, connection: RelationalOpenConnection) async {
        server.setDatabases(["information_schema", "mysql", "performance_schema", "shop", "sys", "world"].map {
            RelationalDatabase(name: $0, isSystem: !["shop", "world"].contains($0))
        })
        await connection.refreshDatabases()
        func start(focus: MySQLPrivilegeLevel? = nil, selected: String? = nil) -> String {
            MySQLGrantEditorState(grantee: MySQLAccountName(user: "app"), isRole: false, connection: connection, original: [], dynamicPrivileges: [],
                                  partialRevokes: false, revoked: [], focus: focus, database: selected).newDatabase
        }
        let choices = MySQLGrantEditorState.databaseChoices(of: connection)
        let starts = [start(), start(selected: "world"), start(focus: .table(database: "world", table: "city"), selected: "shop"), start(selected: "information_schema")]
        check("mysql admin: the Privileges sheet’s Add a level starts on its own database, else the selected one, else the first that isn’t the server’s own, which come last",
              choices == ["shop", "world", "mysql", "performance_schema", "sys"] && starts == ["shop", "world", "world", "shop"],
              "\(choices.joined(separator: ", ")); starts on \(starts.joined(separator: ", "))")
        // As the window opens it, with a database selected in the explorer.
        let before = controller.workspace.treeSelection
        controller.workspace.treeSelection = .node(connection.id, controller.databaseNode(named: "world", in: connection))
        MySQLGrantEditorState.open(for: MySQLAccountName(user: "app"), isRole: false, focus: nil, connection: connection, over: controller.window,
                                   partlyApplied: {}, done: {})
        _ = await waitFor(5) { MySQLGrantEditorState.shown != nil }
        let opened = MySQLGrantEditorState.shown?.newDatabase
        MySQLGrantEditorState.shown?.close()
        controller.workspace.treeSelection = before
        check("mysql admin: …as it opens from the window, with a database selected in the explorer", opened == "world", opened ?? "no sheet")
        server.setDatabases([RelationalDatabase(name: "shop")])
        await connection.refreshDatabases()
    }

    // MARK: Changes the server takes part of

    /// A change of an account the server refuses part way: the list shows what it took, and the sheet goes on from there,
    /// as Edit… for an account that was made, applying only what's left.
    private static func checkMySQLAccountsPartlyMade(_ controller: MySQLWindowController, server: MadeUpMySQLServer, connection: RelationalOpenConnection) async {
        let refusesGrants = OSAllocatedUnfairLock(initialState: true), extra = OSAllocatedUnfairLock<[RelationalRow]>(initialState: [])
        server.respond { sql in
            if sql.hasPrefix("CREATE USER `app`@") { return MadeUpMySQLServer.refused("Operation CREATE USER failed for 'app'@'%'", number: 1396) }
            if sql.hasPrefix("CREATE USER `weak`@") { return MadeUpMySQLServer.refused("Your password does not satisfy the current policy requirements", number: 1819) }
            if sql.hasPrefix("CREATE USER `jane`@") { extra.withLock { $0 = [["jane", "%", "caching_sha2_password", "1", "N", "N"]] } }
            // Renamed, and locked by another administrator meanwhile.
            if sql.hasPrefix("RENAME USER `jane`@`%` TO `joan`@") { extra.withLock { $0 = [["joan", "%", "caching_sha2_password", "1", "Y", "N"]] } }
            if sql.hasPrefix("GRANT "), refusesGrants.withLock({ $0 }) {
                return MadeUpMySQLServer.refused("Access denied; you need (at least one of) the WITH ADMIN, ROLE_ADMIN, SUPER privilege(s) for this operation", number: 1227)
            }
            return MadeUpMySQLAccounts.answer(sql, extra: extra.withLock { $0 })
        }
        guard let accounts = controller.openAccounts(on: connection) else {
            check("mysql admin: Accounts and Roles opens on a made-up server", false)
            return
        }
        await accounts.load()
        let reader = MySQLAccountName(user: "reader"), jane = MySQLAccountName(user: "jane"), joan = MySQLAccountName(user: "joan")

        // Made, but not given its role.
        accounts.newAccount(role: false)
        let sheet = MySQLAccountSheetState.shown
        sheet?.draft.name = jane
        sheet?.password = "Pug-Pass-1"
        sheet?.showsPassword = true
        sheet?.setRole(reader, true)
        _ = await sheet?.apply()
        let listed = await waitFor(5) { accounts.hasLoaded && !accounts.isLoading && accounts.selected?.name == jane }
        check("mysql admin: a new user made without its role, which the server refused, is listed, and its sheet becomes Edit…, the password not set again",
              listed && sheet?.title == "Edit jane@%" && sheet?.actionTitle == "Apply" && sheet?.password == "" && MySQLAccountSheetState.shown === sheet
                  && sheet?.change.statements == ["GRANT `reader`@`%` TO `jane`@`%`"] && sheet?.runner.problem?.hasSuffix("The first of 2 steps was applied before it.") == true,
              "\(accounts.selected?.name.description ?? "not selected") · \(sheet?.title ?? "no sheet") · \(sheet?.change.redactedStatements ?? []) · \(sheet?.runner.problem ?? "no problem")")
        refusesGrants.withLock { $0 = false }
        server.forgetSent()
        let finished = await sheet?.apply() ?? false
        let sent = server.sent.filter { !$0.hasPrefix("SELECT") && !$0.hasPrefix("SHOW") }
        check("mysql admin: …and applies only what’s left", finished && sent == ["GRANT `reader`@`%` TO `jane`@`%`"],
              sent.map { $0.split(separator: " ").prefix(2).joined(separator: " ") }.joined(separator: "; "))
        MySQLAccountSheetState.shown?.close()

        // Renamed, but not given its role.
        refusesGrants.withLock { $0 = true }
        _ = await waitFor(5) { accounts.hasLoaded && !accounts.isLoading }
        accounts.select(jane)
        accounts.editSelected()
        let edit = MySQLAccountSheetState.shown
        edit?.draft.name = joan
        edit?.draft.limits.queriesPerHour = 100
        edit?.setRole(reader, true)
        _ = await edit?.apply()
        let renamed = await waitFor(5) { accounts.hasLoaded && !accounts.isLoading && accounts.selected?.name == joan }
        let left = edit?.change.statements ?? []
        check("mysql admin: an account renamed but refused the rest is edited under its new name from there, undoing nothing that changed meanwhile",
              renamed && edit?.existing?.name == joan && edit?.draft.isLocked == true
                  && left == ["ALTER USER `joan`@`%` WITH MAX_QUERIES_PER_HOUR 100", "GRANT `reader`@`%` TO `joan`@`%`"], left.joined(separator: "; "))
        MySQLAccountSheetState.shown?.close()

        // Not made: what MySQL doesn't say is said, and the sheet stays New User, never another's Edit….
        func refusal(_ user: String) async -> (title: String, problem: String) {
            accounts.newAccount(role: false)
            let sheet = MySQLAccountSheetState.shown
            sheet?.draft.name = MySQLAccountName(user: user)
            sheet?.password = "Pug-Pass-1"
            sheet?.showsPassword = true
            sheet?.setRole(reader, true)
            _ = await sheet?.apply()
            defer { sheet?.close() }
            return (sheet?.title ?? "", sheet?.runner.problem ?? "")
        }
        let taken = await refusal("app"), weak = await refusal("weak")
        check("mysql admin: a name that’s taken is said to be, rather than that the operation failed, and the sheet stays New User",
              taken.title == "New User" && taken.problem.hasPrefix("The server already has a user or role named app@%."), "\(taken.title): \(taken.problem)")
        check("mysql admin: a password the server’s policy refuses is told with what the policy asks for",
              weak.title == "New User" && weak.problem.contains("password policy. The server asks for at least 8 characters"), "\(weak.title): \(weak.problem)")
        controller.workspace.closeTabs { $0.connection === connection }
    }

    /// A change of privileges the server refuses part way: the sheet goes on from what the account has then.
    private static func checkMySQLPrivilegesPartlyMade(_ controller: MySQLWindowController, server: MadeUpMySQLServer, connection: RelationalOpenConnection) async {
        let inserts = OSAllocatedUnfairLock(initialState: true)
        server.respond { sql in
            if sql.hasPrefix("REVOKE INSERT ON `shop`") { inserts.withLock { $0 = false } }
            if sql.hasPrefix("GRANT ") { return MadeUpMySQLServer.refused("Access denied for user 'admin'@'%' to database 'world'", number: 1044) }
            if sql.contains("FROM mysql.db") {
                // Once INSERT is taken away, another administrator has given DELETE.
                let before = inserts.withLock { $0 }
                return MadeUpMySQLServer.rows(["User", "Host", "Db", "Select_priv", "Insert_priv", "Delete_priv"], [["app", "%", "shop", "Y", before ? "Y" : "N", before ? "N" : "Y"]])
            }
            return MadeUpMySQLAccounts.answer(sql)
        }
        var told = 0
        MySQLGrantEditorState.open(for: MySQLAccountName(user: "app"), isRole: false, focus: .database("shop"), connection: connection, over: controller.window,
                                   partlyApplied: { told += 1 }, done: {})
        _ = await waitFor(5) { MySQLGrantEditorState.shown != nil }
        let editor = MySQLGrantEditorState.shown
        if let editor, let shop = editor.selectedIndex {
            editor.levels[shop].privileges.remove("INSERT")
            editor.levels.append(MySQLGrantEditorState.Level(level: .database("world"), privileges: ["UPDATE"]))
        }
        let before = editor?.change.statements ?? []
        _ = await editor?.apply()
        let after = editor?.change.statements ?? []
        check("mysql admin: privileges taken away before the server refused to give others aren’t taken away again by the sheet’s next try, nor what was given meanwhile",
              before == ["REVOKE INSERT ON `shop`.* FROM `app`@`%`", "GRANT UPDATE ON `world`.* TO `app`@`%`"] && after == ["GRANT UPDATE ON `world`.* TO `app`@`%`"]
                  && told == 1 && MySQLGrantEditorState.shown === editor, "\(before) then \(after), told \(told)")
        editor?.close()
    }

    /// On a production connection, a try that isn't confirmed is no try: it isn't taken for what one before it applied, so a
    /// password typed since isn't taken for the account's.
    private static func checkMySQLAccountsNotConfirmed(app: AppModel, _ controller: MySQLWindowController) async {
        let server = MadeUpMySQLServer("Self-Test Production Accounts", environment: .production)
        server.respond { sql in
            sql.hasPrefix("GRANT ") ? MadeUpMySQLServer.refused("Unknown authorization ID `reader`@`%`", number: 3523) : MadeUpMySQLAccounts.answer(sql)
        }
        guard let connection = await server.connect(app: app, in: controller.workspace), let accounts = controller.openAccounts(on: connection) else {
            check("mysql admin: a made-up production server connects for Accounts and Roles", false)
            return
        }
        await accounts.load()
        accounts.select(MySQLAccountName(user: "admin"))
        accounts.editSelected()
        let sheet = MySQLAccountSheetState.shown
        /// Applies, answering the question that asks to confirm it.
        func apply(confirming: Bool) async -> Bool {
            let applying = Task { await sheet?.apply() ?? false }
            let window = controller.window
            let asked = await waitFor(5) { window?.attachedSheet?.attachedSheet != nil }
            if asked, let host = window?.attachedSheet, let question = host.attachedSheet {
                host.endSheet(question, returnCode: confirming ? .alertFirstButtonReturn : .alertSecondButtonReturn)
            }
            _ = await applying.value
            return asked
        }
        sheet?.draft.limits.queriesPerHour = 100
        sheet?.setRole(MySQLAccountName(user: "reader"), true)
        let askedFirst = await apply(confirming: true)
        let partly = sheet?.runner.applied.count == 1
        sheet?.password = "Pug-New-Pass-1"
        sheet?.showsPassword = true
        server.forgetSent()
        let askedAgain = await apply(confirming: false)
        let kept = (try? await app.library.secrets(for: connection.id))?.password
        // The list is read again meanwhile.
        let sent = server.sent.filter { !$0.hasPrefix("SELECT") && !$0.hasPrefix("SHOW") }
        check("mysql admin: a new password that isn’t confirmed on a production connection isn’t taken for set, though a try before it was applied in part",
              askedFirst && partly && askedAgain && sent.isEmpty && server.newPassword == nil && kept == "pug" && sheet?.password == "Pug-New-Pass-1",
              "asked \(askedFirst) and \(askedAgain), applied in part \(partly), sent \(sent.count) changes, kept as it was \(kept == "pug")")
        sheet?.close()
        controller.workspace.closeTabs { $0.connection === connection }
        controller.workspace.disconnect(server.saved.id)
        await app.library.delete([server.saved.id])
    }

    // MARK: The account signed in

    /// Changes of the account PuggleDB is signed in as (`admin@%`) warn of what they do to the connection, those of another
    /// don't; and a new password for it is used by the window's next connections and kept in the connection, unless that's
    /// turned off.
    private static func checkMySQLOwnAccount(app: AppModel, _ controller: MySQLWindowController, server: MadeUpMySQLServer, connection: RelationalOpenConnection) async {
        let refusesGrants = OSAllocatedUnfairLock(initialState: false)
        server.respond { sql in
            if sql.hasPrefix("GRANT "), refusesGrants.withLock({ $0 }) { return MadeUpMySQLServer.refused("Unknown authorization ID `reader`@`%`", number: 3523) }
            return MadeUpMySQLAccounts.answer(sql)
        }
        guard let accounts = controller.openAccounts(on: connection) else {
            check("mysql admin: Accounts and Roles opens on a made-up server", false)
            return
        }
        await accounts.load()
        let admin = MySQLAccountName(user: "admin"), other = MySQLAccountName(user: "app"), reader = MySQLAccountName(user: "reader")
        func warnings(_ name: MySQLAccountName, _ open: () -> Void) -> [String] {
            accounts.select(name)
            open()
            defer { MySQLServerChangeReview.shown?.close() }
            return MySQLServerChangeReview.shown?.change.warnings ?? ["no review"]
        }
        let reviews: [() -> Void] = [{ accounts.toggleLock() }, { accounts.expirePassword() }, { accounts.dropSelected() }]
        let own = reviews.flatMap { warnings(admin, $0) }, others = reviews.flatMap { warnings(other, $0) }
        check("mysql admin: Lock…, Expire Password… and Drop… warn that the account is the one PuggleDB is signed in as, and what that means, for no other account",
              own.count == 3 && own.allSatisfy { $0.hasPrefix("You’re signed in as admin@%: ") } && others.isEmpty, "\(own.joined(separator: " | ")) / \(others.joined(separator: " | "))")

        // Edit….
        func edit(_ name: MySQLAccountName, _ password: String) -> MySQLAccountSheetState? {
            accounts.select(name)
            accounts.editSelected()
            let sheet = MySQLAccountSheetState.shown
            sheet?.password = password
            sheet?.showsPassword = true
            return sheet
        }
        func kept() async -> String? { (try? await app.library.secrets(for: connection.id))?.password }
        let before = await kept()
        var sheet = edit(other, "Pug-Other-Pass-1")
        let offersForOther = sheet?.offersToKeepPassword ?? true
        sheet?.close()
        sheet = edit(admin, "Pug-New-Pass-1")
        let offers = sheet?.offersToKeepPassword ?? false, warned = sheet?.change.warnings ?? []
        sheet?.keepsPassword = false
        let unkept = sheet?.change.warnings ?? []
        sheet?.draft.retainsCurrentPassword = true
        let retained = sheet?.change.warnings ?? []
        sheet?.draft.retainsCurrentPassword = false
        check("mysql admin: a new password for the account signed in as is offered to be saved in the connection, for no other account; without it, connecting again is said to be refused",
              offers && !offersForOther && warned == ["You’re signed in as admin@%: the change applies to this connection too."] && unkept == warned
                  + ["You’re signed in as admin@%: connecting again is refused until the connection’s settings have the new password."] && retained == warned,
              "offered \(offers), for another \(offersForOther): \(unkept.joined(separator: " | "))")
        _ = await sheet?.apply()
        let notKept = await kept()
        check("mysql admin: …the window’s next connections sign in with it all the same", server.newPassword == "Pug-New-Pass-1" && notKept == before && before != nil)
        _ = await waitFor(5) { accounts.hasLoaded && !accounts.isLoading }
        sheet = edit(admin, "Pug-New-Pass-2")
        _ = await sheet?.apply()
        let saved = await kept()
        check("mysql admin: …and kept, it’s the connection’s password from then on, the tab saying so",
              server.newPassword == "Pug-New-Pass-2" && saved == "Pug-New-Pass-2"
                  && accounts.notice?.text == "admin@% was changed. Its new password is in your keychain for “Self-Test Accounts”.", accounts.notice?.text ?? "no notice")
        // Set, though the rest was refused.
        _ = await waitFor(5) { accounts.hasLoaded && !accounts.isLoading }
        refusesGrants.withLock { $0 = true }
        sheet = edit(admin, "Pug-New-Pass-3")
        sheet?.setRole(reader, true)
        _ = await sheet?.apply()
        let savedPartly = await kept()
        check("mysql admin: …even when the server refuses the rest of the change",
              server.newPassword == "Pug-New-Pass-3" && savedPartly == "Pug-New-Pass-3" && sheet?.password == "" && sheet?.runner.problem != nil,
              sheet?.runner.problem ?? "no problem")
        sheet?.close()
        controller.workspace.closeTabs { $0.connection === connection }
    }

    // MARK: Looking at views

    /// An account's sheet with everything it can show: an account of a server's with a second password, a new password typed,
    /// rules of its own, a certificate, and roles to have.
    private static func mySQLAccountSheet(connection: RelationalOpenConnection) -> MySQLAccountSheetState {
        let roles = ["reader", "writer"].map { MySQLAccount(name: MySQLAccountName(user: $0), isRole: true) }
        let account = MySQLAccount(name: MySQLAccountName(user: "admin"), hasSecondaryPassword: true,
                                   passwordOptions: MySQLPasswordOptions(lifetime: .days(90), history: 5, reuseIntervalDays: 30, failedLoginAttempts: 3, lockTime: .days(2)),
                                   tls: .specified(issuer: "/CN=CA", subject: nil, cipher: nil))
        let state = MySQLAccountSheetState(existing: account, kind: .user, connection: connection, settings: nil, roles: roles)
        state.password = "Pug-Pass-1"
        return state
    }

    /// Shows a view in a window that's never on screen, for `look`.
    private static func mySQLAccountView(_ view: some View, size: NSSize, look: (NSView) -> Void) {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        look(host)
        window.contentView = nil
    }

    /// The text fields and steppers VoiceOver finds in a view, with what it calls each.
    private static func mySQLAccountControls(in view: some View) -> [(role: NSAccessibility.Role, name: String)] {
        func controls(under element: Any) -> [(role: NSAccessibility.Role, name: String)] {
            guard let element = element as? any NSAccessibilityProtocol else { return [] }
            let children = (element.accessibilityChildren() ?? []).flatMap { controls(under: $0) }
            guard let role = accessibilityText("accessibilityRole", of: element).map(NSAccessibility.Role.init(rawValue:)), role == .textField || role == .incrementor else { return children }
            return [(role, [accessibilityText("accessibilityLabel", of: element), accessibilityText("accessibilityTitle", of: element)].compactMap { $0 }.first { !$0.isEmpty } ?? "")] + children
        }
        // SwiftUI makes its accessibility elements once an assistive app asks for them.
        func assistive(_ on: Bool) {
            _ = NSApp.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: NSNumber(value: on), with: "AXEnhancedUserInterface" as NSString)
        }
        assistive(true)
        defer { assistive(false) }
        var found: [(role: NSAccessibility.Role, name: String)] = []
        mySQLAccountView(view, size: NSSize(width: 800, height: 800)) { found = controls(under: $0) }
        return found
    }

    private static func descendants<V: NSView>(of view: NSView, _ type: V.Type) -> [V] {
        view.subviews.flatMap { ($0 as? V).map { [$0] } ?? descendants(of: $0, type) }
    }
}

/// What a made-up MySQL server answers Accounts and Roles with: two users, `admin` (as which PuggleDB is signed in) and
/// `app`, a role, `reader`, and the settings of a new server, with a password policy.
enum MadeUpMySQLAccounts {
    /// `extra`: the rows of other accounts (`user`, `host`, `plugin`, `has_password`, `locked`, `expired`).
    nonisolated static func answer(_ sql: String, extra: [RelationalRow] = []) -> [RelationalEvent] {
        if sql.contains("FROM mysql.user u") {
            return MadeUpMySQLServer.rows(["user", "host", "plugin", "has_password", "locked", "expired"],
                                          [["admin", "%", "caching_sha2_password", "1", "N", "N"], ["app", "%", "caching_sha2_password", "1", "N", "N"],
                                           ["reader", "%", "caching_sha2_password", "0", "Y", "Y"]] + extra)
        }
        if sql.hasPrefix("SHOW GLOBAL VARIABLES LIKE 'validate") {
            return MadeUpMySQLServer.rows(["Variable_name", "Value"], [["validate_password.policy", "MEDIUM"], ["validate_password.length", "8"],
                                                                       ["validate_password.mixed_case_count", "1"], ["validate_password.number_count", "1"],
                                                                       ["validate_password.special_char_count", "1"]])
        }
        if sql.contains("@@default_password_lifetime") {
            return MadeUpMySQLServer.rows(["lifetime", "history", "reuse", "require_current", "mandatory_roles", "all_roles", "partial_revokes", "default_plugin"],
                                          [["0", "0", "0", "0", "", "0", "0", "*,,"]])
        }
        return []
    }
}
#endif
