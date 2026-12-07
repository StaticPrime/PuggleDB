#if DEBUG
import AppKit
import PuggleDBKit

/// The Access area's checks, on the made-up account (`SampleRedshift+Access`): Users, Groups and Roles, Privileges,
/// Default Privileges, New User…, New Group… and New Role… in the menu bar, and Privileges and Default Privileges in the
/// explorer's menus; users, groups and roles read from the catalog, and what each holds; each change's SQL shown for
/// review before it runs, a new user's password hidden there and sent only as its hash, a change to a user run one
/// statement at a time; Redshift's refusals to drop a user or role that still has something, with what to do about it;
/// a loop of roles refused before it's sent; a table's Privileges grid; SHOW GRANTS ON and SHOW COLUMN GRANTS in AWS's
/// columns, read back as a table's rebuild reads them, and only the grants a user may see; default privileges; and who
/// may use which IAM role.
extension SelfTest {
    /// Checks the area in a Redshift window signed in to the made-up account (`SampleRedshift`), as part of
    /// `-DBSelfTestOnly redshift` (SelfTest+Redshift.swift). Check names start "redshift access".
    static func checkRedshiftAccess(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        let workspace = controller.workspace
        let nodes = RedshiftAccessCheckNodes()
        checkRedshiftAccessMenus(controller, open: open, nodes: nodes)
        if let model = await checkRedshiftAccessLists(controller, open: open) {
            await checkRedshiftAccessUsers(model)
            await checkRedshiftAccessRoles(model)
            await checkRedshiftAccessHeld(model, controller: controller)
            await checkRedshiftAccessIAMRoles(model)
        }
        await checkRedshiftAccessPrivileges(controller, open: open, nodes: nodes)
        await checkRedshiftAccessShowGrants(controller, open: open)
        await checkRedshiftAccessDefaults(controller, open: open, nodes: nodes)
        workspace.closeTabs { $0.model is RedshiftAccessModel || $0.model is RedshiftAccessPrivilegesModel || $0.model is RedshiftAccessDefaultsModel }
        workspace.treeSelection = nil
    }

    /// Checks the area in a Redshift window signed in to the local Redshift stand-in, as part of `-DBSelfTestRedshift YES`
    /// when `-DBSelfTestRedshiftAreas` names "access" or isn't given (SelfTest+RedshiftLive.swift). Check names start
    /// "redshift live access". The window signs in as puggle, which isn't a superuser: Users, Groups and Roles shows what
    /// such a user sees; Privileges grants and revokes on a table of its own through the grid; and New User… shows
    /// Redshift's refusal in its words. The table it makes, it drops. Reading back the grant to puggle's own group counts
    /// on SHOW GRANTS ON showing a user its groups' grants, as the stand-in does; AWS's list of what a user sees leaves
    /// them out, which a real account has yet to settle.
    static func checkRedshiftLiveAccess(_ run: RedshiftLiveRun) async {
        let controller = run.controller, open = run.open, workspace = controller.workspace
        let tabsBefore = Set(workspace.tabs.map(\.id))
        let database = run.saved.redshift?.effectiveDatabase ?? "dev"
        let me = run.session.user
        let group = "puggle_readers"

        // Users, Groups and Roles: every user from PG_USER, the signed-in user's own details, its groups.
        let model = controller.openRedshiftUsersGroupsAndRoles(on: open)
        _ = await waitFor(30) { model.hasLoaded && !model.isLoading }
        let principals = model.principals
        check("redshift live access: Users, Groups and Roles lists every user, and the signed-in user with its groups, as a user who isn’t a superuser sees them",
              model.problem == nil && principals.user(named: me)?.groups.contains(group) == true
                  && ["puggle_admin", "rdsdb"].allSatisfy { principals.user(named: $0) != nil },
              model.problem ?? "\(principals.users.map(\.name)) \(principals.groups.map { "\($0.name): \($0.members)" }) "
                  + principals.unread.map { "\($0.list): \($0.message)" }.joined(separator: " | "))

        // New User…: refused to a user who isn't a superuser, in Redshift's words, and nothing is made.
        model.pane = .users
        if case let (flow, form)? = await accessForm(RedshiftAccessUserForm.self, model.newUser) {
            form.draft.name = "puggledb_live_refused"
            form.password = "Puggle-Live-1"
            form.confirmation = "Puggle-Live-1"
            flow.showReview()
            let review = flow.review
            let made = await review?.run() ?? false
            check("redshift live access: New User… by a user who isn’t a superuser shows Redshift’s refusal, and makes nothing",
                  !made && review?.problem?.isEmpty == false, review?.problem ?? "no review")
            review?.close()
            if review == nil { flow.close() }
        } else {
            check("redshift live access: New User… shows its sheet", false)
        }

        // Privileges on a table of its own: SELECT to its group from the grid, read back with SHOW GRANTS, then revoked.
        let table = "puggledb_live_access_\(UInt16.random(in: 1...UInt16.max))"
        let ref = RelationalObjectRef(database: database, schema: "public", name: table)
        var notMade: String?
        do {
            _ = try await run.session.execute("CREATE TABLE public.\(table) (id INTEGER, note VARCHAR(20));", in: database)
        } catch {
            notMade = "CREATE TABLE: \(error)"
        }
        let made = notMade == nil
        let privileges = controller.openRedshiftPrivileges(of: .table(ref), on: open)
        _ = await waitFor(30) { privileges.hasLoaded && !privileges.isLoading }
        let holds = { privileges.original.contains { $0.grantee == .group(group) && $0.privilege == "SELECT" && $0.column == nil } }
        privileges.addGrantee(.group(group))
        privileges.set(.group(group), "SELECT", to: .granted)
        let grant = await accessReview(privileges.reviewChanges)
        let granting = grant?.change.statements ?? []
        let granted = await grant?.run() ?? false
        if !granted { grant?.close() }
        let shown = await waitFor(30) { !privileges.isLoading && holds() }
        check("redshift live access: Privileges on a table grants SELECT to a group from the grid, and reads it back with SHOW GRANTS",
              made && granted && shown && granting == ["GRANT SELECT ON TABLE public.\(table) TO GROUP \(group)"],
              "\(granting) \(notMade ?? grant?.problem ?? privileges.problem ?? "") \(privileges.original.map { "\($0.privilege) \($0.grantee.id)" })")
        privileges.set(.group(group), "SELECT", to: .none)
        let revoke = await accessReview(privileges.reviewChanges)
        let revoking = revoke?.change.statements ?? []
        let revoked = await revoke?.run() ?? false
        if !revoked { revoke?.close() }
        let gone = await waitFor(30) { !privileges.isLoading && !holds() }
        check("redshift live access: …and revokes it, never with CASCADE, and it’s gone when read again",
              revoked && gone && revoking == ["REVOKE SELECT ON TABLE public.\(table) FROM GROUP \(group)"],
              "\(revoking) \(revoke?.problem ?? privileges.problem ?? "")")
        _ = try? await run.session.execute("DROP TABLE public.\(table);", in: database)

        for tab in workspace.tabs where !tabsBefore.contains(tab.id) { workspace.removeTab(tab.id) }
    }

    /// What the made-up account was sent since the recorder was cleared, each statement without its semicolon.
    private static var sentAccessSQL: [String] {
        SampleRedshift.recorder.sentSQL.map { $0.hasSuffix(";") ? String($0.dropLast()) : $0 }
    }

    /// The form `command` shows, once it's up.
    private static func accessForm<Form: AnyObject>(_ type: Form.Type, _ command: () -> Void) async -> (RelationalFormFlow, Form)? {
        RelationalFormFlow.shown = nil
        command()
        _ = await waitFor(5) { RelationalFormFlow.shown?.form is Form }
        guard let flow = RelationalFormFlow.shown, let form = flow.form as? Form else { return nil }
        return (flow, form)
    }

    /// The review `command` shows, once it's up; nil when it shows none.
    private static func accessReview(_ command: () -> Void) async -> RelationalChangeState? {
        RelationalChangeState.shown = nil
        command()
        _ = await waitFor(2) { RelationalChangeState.shown != nil }
        return RelationalChangeState.shown
    }

    /// Waits for what a change starts to read again (`RedshiftAccessModel.changed`) to be read.
    private static func settle(_ model: RedshiftAccessModel) async {
        try? await Task.sleep(for: .milliseconds(60))
        _ = await waitFor(10) { !model.isLoading && !model.isLoadingHeld }
    }

    // MARK: Menus

    private static func checkRedshiftAccessMenus(_ controller: RedshiftWindowController, open: RelationalOpenConnection, nodes: RedshiftAccessCheckNodes) {
        typealias R = RedshiftWindowController
        let workspace = controller.workspace
        func items(in menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { item in [item] + (item.submenu.map { $0 === NSApp.servicesMenu ? [] : items(in: $0) } ?? []) }
        }
        MenuBuilder.follow(.redshift)
        let connectionMenu = NSApp.mainMenu?.items.first { $0.title == "Connection" }?.submenu
        let commands: [(Selector, String)] = [
            (#selector(R.showSecurity(_:)), "Users, Groups and Roles"), (#selector(R.showPrivileges(_:)), "Privileges"),
            (#selector(R.showRedshiftDefaultPrivileges(_:)), "Default Privileges"), (#selector(R.newRedshiftUser(_:)), "New User…"),
            (#selector(R.newRedshiftGroup(_:)), "New Group…"), (#selector(R.newRedshiftRole(_:)), "New Role…"),
        ]
        let wrong = commands.filter { command in
            guard let item = connectionMenu?.items.first(where: { $0.action == command.0 }) else { return true }
            return item.title != command.1 || item.isHidden
        }.map(\.1)
        workspace.treeSelection = .node(open.id, nodes.table)
        let enabled = commands.map(\.0).allSatisfy(controller.canPerform)
        workspace.treeSelection = .node(open.id, nodes.external)
        let externalPrivileges = controller.canPerform(#selector(R.showPrivileges(_:)))
        workspace.treeSelection = nil
        check("redshift access menus: the Connection menu has Users, Groups and Roles, Privileges, Default Privileges, New User…, New Group… and New Role…, which work with a Redshift object selected; Privileges doesn’t for an external table",
              wrong.isEmpty && enabled && !externalPrivileges, wrong.joined(separator: ", "))
        MenuBuilder.follow(.mongoDB)
        let all = NSApp.mainMenu.map(items) ?? []
        check("redshift access menus: Default Privileges, New User…, New Group… and New Role… leave the menu bar in other kinds’ windows",
              [#selector(R.showRedshiftDefaultPrivileges(_:)), #selector(R.newRedshiftUser(_:)), #selector(R.newRedshiftGroup(_:)),
               #selector(R.newRedshiftRole(_:))].allSatisfy { action in all.first { $0.action == action }?.isHidden == true })
        MenuBuilder.follow(.redshift)

        func titles(_ node: RelationalExplorerNode) -> [String] {
            let menu = RelationalExplorerMenu(window: controller)
            controller.addRedshiftAccessItems(for: node, connection: open, to: menu)
            return menu.items.map(\.title)
        }
        let both = ["Privileges", "Default Privileges"]
        let database = titles(nodes.database), schema = titles(nodes.schema), table = titles(nodes.table), column = titles(nodes.column)
        let procedure = titles(nodes.procedure), external = titles(nodes.external), folder = titles(nodes.folder)
        check("redshift access explorer: a database and a schema have Privileges and Default Privileges in their menus; a table, a column and a procedure have Privileges; an external table and a folder have neither",
              database == both && schema == both && table == ["Privileges"] && column == ["Privileges"] && procedure == ["Privileges"] && external.isEmpty
                  && folder.isEmpty,
              "\(database) \(schema) \(table) \(column) \(procedure) \(external) \(folder)")
        let objects = [nodes.database, nodes.schema, nodes.table, nodes.column, nodes.procedure, nodes.folder].map { R.privilegeObject(of: $0, connection: open) }
        check("redshift access explorer: Privileges shows a node’s object: the database, the schema, the table (for its column too), the procedure by its argument types, and a folder’s schema",
              objects == [.database("dev"), .schema(database: "dev", name: "public"), .table(nodes.customers), .table(nodes.customers),
                          .routine(.procedure, RelationalObjectRef(database: "dev", schema: "public", name: "close_old_orders"), argumentTypes: "integer"),
                          .schema(database: "dev", name: "public")]
                  && R.privilegeObject(of: nodes.external, connection: open) == nil && R.privilegeObject(of: nil, connection: open) == .database("dev"),
              objects.map { $0?.fullSQLName ?? "nil" }.joined(separator: ", "))
    }

    // MARK: Users, groups and roles

    private static func checkRedshiftAccessLists(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async -> RedshiftAccessModel? {
        let workspace = controller.workspace
        workspace.treeSelection = nil
        await waitForRedshiftQuiet(controller, "redshift access", "before Users, Groups and Roles opens")
        SampleRedshift.recorder.clear()
        controller.showSecurity(nil)
        guard let model = workspace.selectedTab?.model as? RedshiftAccessModel else {
            check("redshift access: Connection ▸ Users, Groups and Roles opens a tab", false, "\(String(describing: workspace.selectedTab?.title))")
            return nil
        }
        _ = await waitFor(10) { model.hasLoaded && !model.isLoading }
        if !model.hasLoaded { await model.load() }
        let principals = model.principals
        let analyst = principals.user(named: "analyst"), loader = principals.user(named: "loader")
        check("redshift access: Users, Groups and Roles lists the users with their limits, password expiry, groups and roles",
              model.tabTitle == "Users, Groups and Roles" && Set(principals.users.map(\.name)) == ["IAM:jane", "analyst", "loader", "puggle", "rdsdb"]
                  && analyst?.connectionLimit == 10 && analyst?.validUntil == "2027-01-01 00:00:00" && analyst?.groups == ["readers"]
                  && loader?.sessionTimeout == 3600 && principals.user(named: "puggle")?.isSuperuser == true
                  && principals.user(named: "rdsdb")?.isRedshiftInternal == true && model.problem == nil && model.unreadNote == nil,
              "\(principals.users.map(\.name)) \(model.problem ?? "") \(model.unreadNote ?? "")")
        let readers = principals.groups.first { $0.name == "readers" }
        check("redshift access: groups list their members, and roles who has them, the roles they have and their system privileges",
              Set(readers?.members ?? []) == ["analyst", "IAM:jane"] && principals.groups.first { $0.name == "etl" }?.members == ["loader"]
                  && principals.roles.first { $0.name == "sys:dba" }?.isSystem == true && principals.memberships(of: .user("analyst")).map(\.role) == ["reporting"]
                  && principals.memberships(of: .role("reporting")).map(\.role) == ["auditing"]
                  && principals.holders(of: "reporting").map(\.grantee) == [.user("analyst")]
                  && principals.systemPrivileges(of: "auditing") == ["ACCESS SYSTEM TABLE"],
              "\(principals.groups.map { "\($0.name): \($0.members)" }) \(principals.roleGrants.map { "\($0.role)→\($0.grantee.name)" })")
        let sent = sentAccessSQL
        check("redshift access: reading users, groups and roles sends seven SELECTs and nothing else",
              sent.count == 7 && sent.allSatisfy { $0.hasPrefix("SELECT ") }, sent.joined(separator: " | "))
        return model
    }

    private static func checkRedshiftAccessUsers(_ model: RedshiftAccessModel) async {
        // New User…: the password hidden in the review and sent only as its hash.
        model.pane = .users
        if case let (flow, form)? = await accessForm(RedshiftAccessUserForm.self, model.newUser) {
            form.draft.name = "Jane"
            form.password = "Correct9Horse"
            form.confirmation = "Correct9Horse"
            form.toggleGroup("readers", on: true)
            form.toggleRole("reporting", on: true)
            flow.showReview()
            let review = flow.review
            let shown = review?.change.statements ?? []
            SampleRedshift.recorder.clear()
            let made = await review?.run() ?? false
            let sent = sentAccessSQL
            let created = sent.first { $0.hasPrefix("CREATE USER jane") } ?? ""
            check("redshift access users: New User… shows CREATE USER for review with the password as dots, and sends only its SHA-256 hash, never the password",
                  made && shown == ["CREATE USER jane\n  PASSWORD '••••••••'\n  IN GROUP readers", "GRANT ROLE reporting TO jane"]
                      && created.contains("PASSWORD 'sha256|") && !sent.contains { $0.contains("Correct9Horse") }
                      && !(review?.change.note ?? "").contains("Correct9Horse") && model.notice?.text == "jane was made."
                      && sent.contains("BEGIN") && sent.contains("COMMIT"),
                  shown.joined(separator: " | ") + " → " + sent.joined(separator: " | ") + " " + (review?.problem ?? ""))
            if !made { flow.close() }
        } else {
            check("redshift access users: New User… shows its sheet", false)
        }
        await settle(model)

        // Edit…: renaming needs a new password; changes to a user run one statement at a time.
        model.select(.users, "analyst")
        if case let (flow, form)? = await accessForm(RedshiftAccessUserForm.self, model.editUser) {
            form.draft.name = "analyst2"
            let renaming = form.problem
            form.draft.name = "analyst"
            form.limitText = "20"
            form.timesOut = true
            form.timeoutText = "600"
            flow.showReview()
            let change = flow.review?.change
            check("redshift access users: renaming a user asks for a new password, and a change to a user runs one statement at a time, outside a transaction, saying why",
                  renaming == "Renaming a user clears its password: type a new one, or choose No password."
                      && change?.statements == ["ALTER USER analyst CONNECTION LIMIT 20", "ALTER USER analyst SESSION TIMEOUT 600"]
                      && change?.mode == .eachOnItsOwn && change?.note.contains("federated user") == true,
                  "\(renaming ?? "no problem") \(change?.statements ?? []) \(change?.note ?? "")")
            flow.close()
        } else {
            check("redshift access users: Edit… shows its sheet", false)
        }

        // Set Password… and Lock…
        model.select(.users, "loader")
        if case let (flow, form)? = await accessForm(RedshiftAccessPasswordForm.self, { model.setPassword() }) {
            form.password = "Another9Pass"
            form.confirmation = "Another9Pass"
            flow.showReview()
            let statements = flow.review?.change.statements ?? []
            check("redshift access users: Set Password… shows ALTER USER … PASSWORD for review with the password as dots",
                  statements == ["ALTER USER loader PASSWORD '••••••••'"], "\(statements)")
            flow.close()
        } else {
            check("redshift access users: Set Password… shows its sheet", false)
        }
        let lock = await accessReview(model.lockUser)
        check("redshift access users: Lock… shows ALTER USER … NOLOGIN for review", lock?.change.statements == ["ALTER USER loader NOLOGIN"] && lock?.isDestructive == true,
              "\(lock?.change.statements ?? [])")
        lock?.close()

        // Drop…: refused while the user holds a privilege, with what to do; never the signed-in user.
        model.select(.users, "analyst")
        if let drop = await accessReview(model.dropUser) {
            let statements = drop.change.statements
            let dropped = await drop.run()
            let problem = drop.problem ?? ""
            check("redshift access users: Drop… shows DROP USER for review; Redshift’s refusal says why, in its words, and what to do",
                  !dropped && statements == ["DROP USER analyst"] && problem.contains("has a privilege on some object") && problem.contains("Revoke them, then drop analyst."),
                  "\(statements) \(problem)")
            drop.close()
        } else {
            check("redshift access users: Drop… shows its review", false)
        }
        model.select(.users, "puggle")
        let dropSelf = await accessReview(model.dropUser)
        check("redshift access users: the user you’re signed in as can’t be dropped", dropSelf == nil
              && model.notice?.text == "You can’t drop the user you’re signed in as.", model.notice?.text ?? "")
        model.select(.users, "rdsdb")
        check("redshift access users: rdsdb, Redshift’s own user, can’t be changed", model.userRefusal?.contains("rdsdb") == true, model.userRefusal ?? "")
    }

    private static func checkRedshiftAccessRoles(_ model: RedshiftAccessModel) async {
        // Redshift's own roles.
        model.select(.roles, "sys:dba")
        let refusal = model.roleRefusal
        let dropOwn = await accessReview(model.dropRole)
        check("redshift access roles: Redshift’s own roles can be granted, but not changed or dropped, and say so",
              refusal == "sys:dba is one of Redshift’s own roles: it can be granted, but not changed or dropped." && dropOwn == nil,
              refusal ?? "no refusal")
        dropOwn?.close()

        // Grant Role…: a role to a role that already has it would make a loop.
        model.select(.roles, "reporting")
        if case let (flow, form)? = await accessForm(RedshiftAccessRoleGrantForm.self, model.grantRole) {
            form.granteeKind = .role
            form.granteeName = "auditing"
            let loop = form.problem
            form.granteeKind = .user
            form.granteeName = "loader"
            form.adminOption = true
            flow.showReview()
            let statements = flow.review?.change.statements ?? []
            check("redshift access roles: Grant Role… refuses a loop of roles before it’s sent, and shows GRANT ROLE … WITH ADMIN OPTION for review",
                  loop?.contains("auditing") == true && statements == ["GRANT ROLE reporting TO loader WITH ADMIN OPTION"], "\(loop ?? "no problem") \(statements)")
            flow.close()
        } else {
            check("redshift access roles: Grant Role… shows its sheet", false)
        }

        // Drop…: with FORCE when it's granted; without it, Redshift's refusal and what to do.
        if let drop = await accessReview(model.dropRole) {
            let forced = drop.change.statements
            if let index = drop.options.firstIndex(where: { $0.id == "force" }) { drop.options[index].isOn = false }
            let plain = drop.change.statements
            let dropped = await drop.run()
            let problem = drop.problem ?? ""
            check("redshift access roles: Drop… of a role that’s granted takes it from its holders first (FORCE); without FORCE, Redshift refuses and the review says to use it",
                  forced == ["DROP ROLE reporting FORCE"] && plain == ["DROP ROLE reporting"] && !dropped && problem.contains("has been granted on a user")
                      && problem.contains("Drop it with FORCE"),
                  "\(forced) \(plain) \(problem)")
            drop.close()
        } else {
            check("redshift access roles: Drop… shows its review", false)
        }

        // System Privileges….
        model.select(.roles, "auditing")
        if case let (flow, form)? = await accessForm(RedshiftAccessSystemPrivilegesForm.self, model.editSystemPrivileges) {
            form.chosen.remove("ACCESS SYSTEM TABLE")
            form.chosen.insert("CREATE USER")
            flow.showReview()
            let statements = flow.review?.change.statements ?? []
            check("redshift access roles: System Privileges… grants and revokes system privileges, to roles only",
                  form.original == ["ACCESS SYSTEM TABLE"] && statements.count == 2 && statements.contains("GRANT CREATE USER TO ROLE auditing")
                      && statements.contains("REVOKE ACCESS SYSTEM TABLE FROM ROLE auditing"), "\(statements)")
            flow.close()
        } else {
            check("redshift access roles: System Privileges… shows its sheet", false)
        }
    }

    // MARK: What each holds

    private static func checkRedshiftAccessHeld(_ model: RedshiftAccessModel, controller: RedshiftWindowController) async {
        model.select(.users, "analyst")
        model.detailPane = .privileges
        _ = await waitFor(10) { model.held?.grantee == .user("analyst") && !model.isLoadingHeld }
        let held = model.held
        check("redshift access held: a user’s Privileges lists what it holds in the database (SHOW GRANTS FOR), itself and through PUBLIC, its groups and its roles",
              held?.grants.count == 8 && held?.own.map(\.privilege) == ["USAGE"] && held?.grants.contains { $0.grantee == .group("readers") } == true
                  && held?.grants.contains { $0.grantee == .role("reporting") && $0.scope == .tables } == true
                  && held?.grants.contains { $0.grantee == .everyone && $0.object == .database("dev") } == true && model.heldProblem == nil,
              "\(held?.grants.map { "\($0.privilege) \($0.object.displayName) \($0.grantee.name)" } ?? []) \(model.heldProblem ?? "")")
        let revoke = await accessReview(model.revokeAllHeld)
        check("redshift access held: Revoke All… revokes only what the user holds itself, never with CASCADE",
              revoke?.change.statements == ["REVOKE USAGE ON SCHEMA sales FROM analyst"], "\(revoke?.change.statements ?? [])")
        revoke?.close()

        await waitForRedshiftQuiet(controller, "redshift access", "before a group’s Privileges is read")
        SampleRedshift.recorder.clear()
        model.select(.groups, "readers")
        _ = await waitFor(10) { model.held?.grantee == .group("readers") && !model.isLoadingHeld }
        let group = model.held
        let views = sentAccessSQL.filter { $0.contains(" FROM svv_") }
        check("redshift access held: a group’s Privileges comes from the SVV privilege views, one for each kind of object",
              group?.grants.count == 3 && group?.unread.isEmpty == true && views.count == 8
                  && views.allSatisfy { $0.hasSuffix("WHERE identity_type = 'group' AND identity_name = 'readers'") },
              "\(group?.grants.map { "\($0.privilege) \($0.object.displayName)" } ?? []) \(group?.unread.map(\.list) ?? []) \(views.count)")
        model.detailPane = .overview
    }

    private static func checkRedshiftAccessIAMRoles(_ model: RedshiftAccessModel) async {
        model.pane = .iamRoles
        _ = await waitFor(10) { model.hasLoadedAssumeRoles && !model.isLoadingAssumeRoles }
        let grants = model.assumeRoleGrants
        check("redshift access IAM roles: IAM Roles lists who may use which IAM role for what (SVV_IAM_PRIVILEGES)",
              grants.count == 2 && grants.contains { $0.role == "arn:aws:iam::123456789012:role/pugshop-loader" && $0.command == .copy && $0.grantee == .user("loader") }
                  && grants.contains { $0.role == "default" && $0.command == .unload && $0.grantee == .role("reporting") },
              "\(grants.map { "\($0.role) \($0.command.rawValue) \($0.grantee.name)" }) \(model.assumeRoleProblem ?? "")")
        if case let (flow, form)? = await accessForm(RedshiftAccessAssumeRoleForm.self, model.grantAssumeRole) {
            form.arns = "arn:aws:iam::123456789012:role/pugshop-unloader"
            form.granteeKind = .user
            form.granteeName = "analyst"
            form.commands = [.unload]
            flow.showReview()
            let statements = flow.review?.change.statements ?? []
            check("redshift access IAM roles: Grant… shows GRANT ASSUMEROLE for review",
                  statements == ["GRANT ASSUMEROLE ON 'arn:aws:iam::123456789012:role/pugshop-unloader' TO analyst FOR UNLOAD"], "\(statements)")
            flow.close()
        } else {
            check("redshift access IAM roles: Grant… shows its sheet", false)
        }
        model.pane = .users
    }

    // MARK: Privileges and default privileges

    private static func checkRedshiftAccessPrivileges(_ controller: RedshiftWindowController, open: RelationalOpenConnection, nodes: RedshiftAccessCheckNodes) async {
        let workspace = controller.workspace
        workspace.treeSelection = .node(open.id, nodes.table)
        SampleRedshift.recorder.clear()
        controller.showPrivileges(nil)
        guard let model = workspace.selectedTab?.model as? RedshiftAccessPrivilegesModel else {
            check("redshift access privileges: Connection ▸ Privileges opens a tab", false, "\(String(describing: workspace.selectedTab?.title))")
            return
        }
        _ = await waitFor(10) { model.hasLoaded && !model.isLoading }
        if !model.hasLoaded { await model.load() }
        let sent = sentAccessSQL
        check("redshift access privileges: a table’s Privileges reads SHOW GRANTS and SHOW COLUMN GRANTS: who holds what on it and on its columns",
              model.object == .table(nodes.customers) && model.cell(.group("readers"), "SELECT") == .granted && model.cell(.group("readers"), "INSERT") == .none
                  && model.columnGrants.map { "\($0.column ?? "") \($0.privilege) \($0.grantee.name)" } == ["email SELECT loader"]
                  && sent.contains("SHOW GRANTS ON TABLE dev.public.customers") && sent.contains("SHOW COLUMN GRANTS ON TABLE dev.public.customers"),
              "\(model.original.map { "\($0.privilege) \($0.grantee.name)" }) \(sent) \(model.problem ?? "")")

        model.addGrantee(.user("analyst"))
        model.set(.user("analyst"), "SELECT", to: .grantable)
        model.set(.group("readers"), "SELECT", to: .none)
        let statements = model.statements
        let review = await accessReview(model.reviewChanges)
        check("redshift access privileges: changes in the grid are reviewed as GRANT and REVOKE, in one transaction, never with CASCADE",
              statements == ["GRANT SELECT ON TABLE public.customers TO analyst WITH GRANT OPTION", "REVOKE SELECT ON TABLE public.customers FROM GROUP readers"]
                  && review?.change.statements == statements && review?.change.mode == .together && !statements.contains { $0.contains("CASCADE") },
              "\(statements)")
        review?.close()
        model.revert()
        check("redshift access privileges: Revert puts the grid back as Redshift has it", model.statements.isEmpty && model.cell(.group("readers"), "SELECT") == .granted)

        // A procedure's: from SVV_FUNCTION_PRIVILEGES, which SHOW GRANTS doesn't cover, for its own argument types.
        workspace.treeSelection = .node(open.id, nodes.procedure)
        SampleRedshift.recorder.clear()
        controller.showPrivileges(nil)
        if let procedure = workspace.selectedTab?.model as? RedshiftAccessPrivilegesModel, procedure !== model {
            _ = await waitFor(10) { procedure.hasLoaded && !procedure.isLoading }
            let read = sentAccessSQL.first { $0.contains("svv_function_privileges") } ?? ""
            check("redshift access privileges: a procedure’s Privileges reads SVV_FUNCTION_PRIVILEGES for its schema and name, and names it by its argument types",
                  procedure.tabTitle.contains("close_old_orders(integer)") && read.hasSuffix("WHERE namespace_name = 'public' AND function_name = 'close_old_orders'")
                      && procedure.problem == nil,
                  "\(procedure.tabTitle) \(read) \(procedure.problem ?? "")")
        } else {
            check("redshift access privileges: Privileges on a procedure opens a tab of its own", false)
        }
        workspace.treeSelection = nil
    }

    /// SHOW GRANTS ON and SHOW COLUMN GRANTS as the made-up account answers them: in AWS's columns, with the made-up
    /// grants, read back by `RedshiftGrantCatalog` as the Privileges tab and a table's rebuild read them, and showing a user
    /// who isn't a superuser only the grants AWS says it sees.
    private static func checkRedshiftAccessShowGrants(_ controller: RedshiftWindowController, open: RelationalOpenConnection) async {
        func answer(_ sql: String, as user: String = SampleRedshift.user) -> (columns: [String], rows: [RelationalRow]) {
            var state = SampleRedshiftSessionState(database: "dev", user: user, deployment: .provisioned, processID: 1_073_911_201)
            var columns: [String] = []
            var rows: [RelationalRow] = []
            for event in SampleRedshiftData.answer(to: sql, state: &state) {
                if case .columns(let shown) = event { columns = shown.map(\.name) }
                if case .rows(let batch) = event { rows += batch.rows }
            }
            return (columns, rows)
        }
        let onTable = answer("SHOW GRANTS ON TABLE dev.public.customers")
        let onColumns = answer("SHOW COLUMN GRANTS ON TABLE dev.public.customers")
        let onView = answer("SHOW GRANTS ON TABLE public.open_orders")
        check("redshift access SHOW GRANTS: SHOW GRANTS ON TABLE and SHOW COLUMN GRANTS answer in AWS’s columns with the made-up grants, a view’s as a TABLE’s",
              onTable.columns == ["schema_name", "object_name", "object_type", "privilege_type", "identity_id", "identity_name", "identity_type", "admin_option",
                                  "privilege_scope", "database_name", "grantor_name"]
                  && onTable.rows == [["public", "customers", "TABLE", "SELECT", "100", "readers", "group", "f", "TABLE", "dev", "puggle"]]
                  && onColumns.columns == ["database_name", "schema_name", "table_name", "column_name", "object_type", "privilege_type", "identity_id",
                                           "identity_name", "identity_type", "admin_option", "privilege_scope", "grantor_name"]
                  && onColumns.rows == [["dev", "public", "customers", "email", "COLUMN", "SELECT", "102", "loader", "user", "f", "COLUMN", "puggle"]]
                  && onView.rows.map { [$0[1], $0[2], $0[5], $0[8]] } == [["open_orders", "TABLE", "reporting", "TABLE"]],
              "\(onTable) \(onColumns) \(onView)")

        // analyst isn't a superuser: it's in the group readers and has the role reporting, which has auditing; loader was
        // granted a column.
        let analystTable = answer("SHOW GRANTS ON TABLE dev.public.customers", as: "analyst")
        let analystView = answer("SHOW GRANTS ON TABLE dev.public.open_orders", as: "analyst")
        let analystSchema = answer("SHOW GRANTS ON SCHEMA dev.sales", as: "analyst")
        let analystDatabase = answer("SHOW GRANTS ON DATABASE dev", as: "analyst")
        let analystColumns = answer("SHOW COLUMN GRANTS ON TABLE dev.public.customers", as: "analyst")
        let loaderColumns = answer("SHOW COLUMN GRANTS ON TABLE dev.public.customers", as: "loader")
        check("redshift access SHOW GRANTS: a user who isn’t a superuser sees the grants to itself and to roles it has, and not those to PUBLIC or its groups",
              analystTable.rows.isEmpty && analystTable.columns.count == 11 && analystView.rows.map { $0[5] } == ["reporting"]
                  && analystSchema.rows.map { [$0[3], $0[5], $0[8]] } == [["USAGE", "analyst", "SCHEMA"], ["SELECT", "reporting", "TABLES"]]
                  && analystDatabase.rows.isEmpty && analystColumns.rows.isEmpty && loaderColumns.rows.map { [$0[3], $0[7]] } == [["email", "loader"]],
              "\(analystTable.rows) \(analystView.rows) \(analystSchema.rows) \(analystDatabase.rows) \(analystColumns.rows) \(loaderColumns.rows)")

        guard let session = open.session else {
            check("redshift access SHOW GRANTS: the window is signed in", false)
            return
        }
        func read(_ object: RedshiftGrantObject) async -> [String] {
            do {
                return try await RedshiftGrantCatalog.grants(on: object, session: session).map { grant in
                    [grant.privilege, grant.column ?? "", grant.scope?.rawValue ?? "", grant.grantee.id, grant.grantOption ? "grantable" : "", grant.grantor]
                        .filter { !$0.isEmpty }.joined(separator: " ")
                }
            } catch {
                return ["\(error)"]
            }
        }
        await waitForRedshiftQuiet(controller, "redshift access", "before a table’s grants are read back")
        SampleRedshift.recorder.clear()
        let table = await read(.table(RelationalObjectRef(database: "dev", schema: "public", name: "customers")))
        let reads = sentAccessSQL.filter { $0.uppercased().contains(" GRANTS ") || $0.lowercased().contains("_privileges") }
        check("redshift access SHOW GRANTS: a table’s grants and its columns’ read back from SHOW GRANTS ON TABLE and SHOW COLUMN GRANTS, as a rebuild reads them to give them back",
              table == ["SELECT email user:loader puggle", "SELECT group:readers puggle"]
                  && reads == ["SHOW GRANTS ON TABLE dev.public.customers", "SHOW COLUMN GRANTS ON TABLE dev.public.customers"],
              "\(table) \(reads)")
        let view = await read(.relation(.view, RelationalObjectRef(database: "dev", schema: "public", name: "open_orders")))
        let schema = await read(.schema(database: "dev", name: "sales"))
        let database = await read(.database("dev"))
        let function = await read(.routine(.function, RelationalObjectRef(database: "dev", schema: "public", name: "with_tax"), argumentTypes: "numeric"))
        check("redshift access SHOW GRANTS: …and a view’s, a schema’s with its grants on every table in it, a database’s and a function’s",
              view == ["SELECT role:reporting puggle"] && schema == ["USAGE user:analyst grantable puggle", "SELECT TABLES role:reporting puggle"]
                  && database == ["TEMP public:PUBLIC rdsdb"] && function == ["EXECUTE public:PUBLIC puggle"],
              "\(view) \(schema) \(database) \(function)")
    }

    private static func checkRedshiftAccessDefaults(_ controller: RedshiftWindowController, open: RelationalOpenConnection, nodes: RedshiftAccessCheckNodes) async {
        let workspace = controller.workspace
        workspace.treeSelection = .node(open.id, nodes.database)
        controller.showRedshiftDefaultPrivileges(nil)
        guard let model = workspace.selectedTab?.model as? RedshiftAccessDefaultsModel else {
            check("redshift access default privileges: Connection ▸ Default Privileges opens a tab", false, "\(String(describing: workspace.selectedTab?.title))")
            return
        }
        _ = await waitFor(10) { model.hasLoaded && !model.isLoading }
        if !model.hasLoaded { await model.load() }
        let rows = model.rows
        let sales = rows.first { $0.schema == "sales" }
        check("redshift access default privileges: Default Privileges lists what later objects get, by owner, schema, kind and grantee",
              model.database == "dev" && rows.count == 2 && sales?.owner == "puggle" && sales?.kind == .tables && sales?.grantee == .group("readers")
                  && rows.contains { $0.schema.isEmpty && $0.kind == .functions && $0.grantee == .role("reporting") } && model.problem == nil,
              "\(rows.map { "\($0.owner) \($0.schema) \($0.kind.rawValue) \($0.grantee.name)" }) \(model.problem ?? "")")
        if let sales {
            let review = await accessReview { model.remove([sales.id]) }
            check("redshift access default privileges: Remove… shows ALTER DEFAULT PRIVILEGES … REVOKE for review, REVOKE ALL when the grantee keeps none",
                  review?.change.statements == ["ALTER DEFAULT PRIVILEGES FOR USER puggle IN SCHEMA sales REVOKE ALL ON TABLES FROM GROUP readers"],
                  "\(review?.change.statements ?? [])")
            review?.close()
        }
        workspace.treeSelection = nil
    }
}

/// Explorer nodes as Redshift's explorer tree makes them for the made-up `dev` database, for the Access area's checks.
private struct RedshiftAccessCheckNodes {
    let customers = RelationalObjectRef(database: "dev", schema: "public", name: "customers")
    let database: RelationalExplorerNode
    let schema: RelationalExplorerNode
    let folder: RelationalExplorerNode
    let table: RelationalExplorerNode
    let column: RelationalExplorerNode
    let procedure: RelationalExplorerNode
    let external: RelationalExplorerNode

    init() {
        let local = ["schema": "public", "schemaOrigin": "local"]
        database = RelationalExplorerNode(id: "databases/database:dev", kind: "database", title: "dev", symbol: "cylinder", isExpandable: true, database: "dev",
                                          target: .other(kind: "database", database: "dev", schema: nil, name: "dev", parent: nil), values: ["name": "dev"])
        schema = RelationalExplorerNode(id: database.id + "/schema:public", kind: "schema", title: "public", symbol: "square.stack.3d.up", isExpandable: true,
                                        database: "dev", target: .schema(database: "dev", name: "public"), values: local.merging(["name": "public"]) { _, new in new })
        folder = RelationalExplorerNode(id: schema.id + "/tables", kind: "tables", title: "Tables", symbol: "folder", isExpandable: true, database: "dev",
                                        values: local)
        table = RelationalExplorerNode(id: folder.id + "/table:customers", kind: "table", title: "customers", symbol: "tablecells", isExpandable: true,
                                       database: "dev", object: customers, target: .object(customers, .table),
                                       values: local.merging(["name": "customers", "redshiftKind": "table"]) { _, new in new })
        column = RelationalExplorerNode(id: table.id + "/columns/column:email", kind: "column", title: "email", symbol: "circle.dashed", database: "dev",
                                        object: customers, target: .other(kind: "column", database: "dev", schema: "public", name: "email", parent: customers),
                                        values: local.merging(["name": "email"]) { _, new in new })
        let routine = RelationalRoutine(database: "dev", schema: "public", name: "close_old_orders", kind: .procedure, arguments: "days integer")
        procedure = RelationalExplorerNode(id: schema.id + "/procedures/procedure:close_old_orders(days integer)", kind: "procedure",
                                           title: "close_old_orders(days integer)", symbol: "gearshape", database: "dev", target: .routine(routine),
                                           values: local.merging(["name": "close_old_orders", "arguments": "days integer"]) { _, new in new })
        let clicks = RelationalObjectRef(database: "dev", schema: "spectrum", name: "clicks")
        external = RelationalExplorerNode(id: database.id + "/schema:spectrum/tables/table:clicks", kind: "table", title: "clicks", symbol: "tablecells",
                                          isExpandable: true, database: "dev", object: clicks, target: .object(clicks, .externalTable),
                                          values: ["schema": "spectrum", "schemaOrigin": "external", "name": "clicks", "redshiftKind": "externalTable"])
    }
}
#endif
