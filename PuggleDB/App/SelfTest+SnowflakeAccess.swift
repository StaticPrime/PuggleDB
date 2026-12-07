#if DEBUG
import AppKit
import PuggleDBKit

/// The Snowflake self-test's access-control checks, on the made-up account (`SampleSnowflake+Access`): Users and Roles
/// and Privileges in the menu bar and the explorer's menus; users, roles and grants read with SHOW and DESCRIBE, which
/// wake no warehouse; and each change's SQL shown for review before it runs: a new user's password hidden there and
/// sent as typed, a pasted key's fingerprint as Snowflake shows it, a token's secret shown once with Copy, roles granted,
/// privileges granted and revoked, ownership transferred, future grants, and a refusal for want of a privilege that says
/// which role may do it.
extension SelfTest {
    static func checkSnowflakeAccess(_ controller: SnowflakeWindowController, open: RelationalOpenConnection) async {
        let workspace = controller.workspace
        await checkSnowflakeAccessMenus(controller, open: open)
        if let model = await checkSnowflakeUsersAndRoles(controller, open: open) {
            await checkSnowflakeUserChanges(model)
            await checkSnowflakeRoleChanges(model)
        }
        await checkSnowflakePrivileges(controller, open: open)
        workspace.closeTabs { $0.model is SnowflakeUsersAndRolesModel || $0.model is SnowflakeGrantsModel }
        workspace.treeSelection = nil
    }

    /// What the made-up account was sent since the recorder was cleared, each statement without its semicolon.
    private static var sentAccessSQL: [String] {
        SampleSnowflake.recorder.sentSQL.map { $0.hasSuffix(";") ? String($0.dropLast()) : $0 }
    }

    private static func accessChildren(_ node: RelationalExplorerNode?, in open: RelationalOpenConnection) async -> [RelationalExplorerNode] {
        guard let node else { return [] }
        if open.explorerChildren[node.id] == nil { await open.loadChildren(of: node) }
        return open.explorerChildren[node.id] ?? []
    }

    /// Waits for what a change starts to read again (`SnowflakeUsersAndRolesModel.changed`) to be read.
    private static func settle(_ model: SnowflakeUsersAndRolesModel) async {
        try? await Task.sleep(for: .milliseconds(60))
        _ = await waitFor(10) { !model.isLoading && !model.isLoadingDetail && !model.isLoadingDatabaseRoles }
    }

    /// The form a command just showed, once it's up.
    private static func shownForm<Form: AnyObject>(_ type: Form.Type) async -> (RelationalFormFlow, Form)? {
        _ = await waitFor(5) { RelationalFormFlow.shown?.form is Form }
        guard let flow = RelationalFormFlow.shown, let form = flow.form as? Form else { return nil }
        return (flow, form)
    }

    // MARK: Menus

    private static func checkSnowflakeAccessMenus(_ controller: SnowflakeWindowController, open: RelationalOpenConnection) async {
        typealias F = SnowflakeWindowController
        let workspace = controller.workspace
        func items(in menu: NSMenu) -> [NSMenuItem] {
            menu.items.flatMap { item in [item] + (item.submenu.map { $0 === NSApp.servicesMenu ? [] : items(in: $0) } ?? []) }
        }
        MenuBuilder.follow(.snowflake)
        let connectionMenu = NSApp.mainMenu?.items.first { $0.title == "Connection" }?.submenu
        let commands: [(Selector, String)] = [
            (#selector(F.showSecurity(_:)), "Users and Roles"), (#selector(F.showPrivileges(_:)), "Privileges"), (#selector(F.newSnowflakeUser(_:)), "New User…"),
            (#selector(F.newSnowflakeRole(_:)), "New Role…"), (#selector(F.newSnowflakeDatabaseRole(_:)), "New Database Role…"),
        ]
        let wrong = commands.filter { command in
            guard let item = connectionMenu?.items.first(where: { $0.action == command.0 }) else { return true }
            return item.title != command.1 || item.isHidden
        }.map(\.1)
        let roots = open.explorerRoots ?? []
        workspace.treeSelection = roots.first { $0.kind == SnowflakeExplorerKind.users.rawValue }.map { .node(open.id, $0) }
        let enabled = commands.map(\.0).allSatisfy(controller.canPerform)
        check("snowflake access menus: the Connection menu has Users and Roles, Privileges, New User…, New Role… and New Database Role…, which work with a Snowflake connection selected",
              wrong.isEmpty && enabled, wrong.joined(separator: ", "))
        MenuBuilder.follow(.mongoDB)
        let all = NSApp.mainMenu.map(items) ?? []
        check("snowflake access menus: New User…, New Role… and New Database Role… leave the menu bar in other kinds’ windows",
              [#selector(F.newSnowflakeUser(_:)), #selector(F.newSnowflakeRole(_:)), #selector(F.newSnowflakeDatabaseRole(_:))].allSatisfy { action in
                  all.first { $0.action == action }?.isHidden == true
              })
        MenuBuilder.follow(.snowflake)

        // The explorer's menus.
        let users = await accessChildren(roots.first { $0.kind == SnowflakeExplorerKind.users.rawValue }, in: open)
        let roles = await accessChildren(roots.first { $0.kind == SnowflakeExplorerKind.roles.rawValue }, in: open)
        let databases = await accessChildren(roots.first, in: open)
        let shop = databases.first { $0.title == "SHOP" }
        let schemas = await accessChildren(shop, in: open)
        let folders = await accessChildren(schemas.first { $0.title == "PUBLIC" }, in: open)
        let customers = await accessChildren(folders.first { $0.title == "Tables" }, in: open).first { $0.title == "CUSTOMERS" }
        func titles(_ node: RelationalExplorerNode?) -> [String] {
            guard let node else { return [] }
            let menu = RelationalExplorerMenu(window: controller)
            controller.addExplorerItems(for: .node(open.id, node), connection: open, to: menu)
            return menu.items.map(\.title)
        }
        let usersFolder = titles(roots.first { $0.kind == SnowflakeExplorerKind.users.rawValue })
        let rolesFolder = titles(roots.first { $0.kind == SnowflakeExplorerKind.roles.rawValue })
        let user = titles(users.first { $0.title == "PUGGLE" })
        let role = titles(roles.first { $0.title == "SYSADMIN" })
        let database = titles(shop)
        let table = titles(customers)
        check("snowflake access explorer: the Users and Roles folders, each user and role, a database and each object have the access commands in their menus",
              usersFolder == ["New User…", "Users and Roles"] && rolesFolder == ["New Role…", "Users and Roles"]
                  && ["Edit User…", "Users and Roles"].allSatisfy(user.contains) && ["Grant Role…", "Users and Roles", "Privileges", "Use Role"].allSatisfy(role.contains)
                  && ["New Database Role…", "Privileges", "Use Database"].allSatisfy(database.contains) && table.contains("Privileges"),
              "\(usersFolder) \(rolesFolder) \(user) \(role) \(database) \(table)")
    }

    // MARK: Users and Roles

    private static func checkSnowflakeUsersAndRoles(_ controller: SnowflakeWindowController, open: RelationalOpenConnection) async -> SnowflakeUsersAndRolesModel? {
        let workspace = controller.workspace
        let roots = open.explorerRoots ?? []
        let usersFolder = roots.first { $0.kind == SnowflakeExplorerKind.users.rawValue }
        workspace.treeSelection = usersFolder.map { .node(open.id, $0) }
        SampleSnowflake.recorder.clear()
        controller.showSecurity(nil)
        guard let model = workspace.selectedTab?.model as? SnowflakeUsersAndRolesModel else {
            check("snowflake users and roles: Connection ▸ Users and Roles opens a tab", false, "\(String(describing: workspace.selectedTab?.title))")
            return nil
        }
        _ = await waitFor(10) { model.hasLoaded && !model.isLoading }
        if !model.hasLoaded { await model.load() }
        let loader = model.users.first { $0.name == "LOADER" }, puggle = model.users.first { $0.name == "PUGGLE" }
        check("snowflake users and roles: Connection ▸ Users and Roles lists the account’s users and roles with what SHOW USERS and SHOW ROLES say of them",
              model.pane == .users && model.users.map(\.name) == ["LOADER", "PUGGLE"] && model.roles.map(\.name) == ["ACCOUNTADMIN", "PUBLIC", "SYSADMIN"]
                  && loader?.isService == true && loader?.hasRSAPublicKey == true && puggle?.hasMFA == true && puggle?.defaultNamespace == "SHOP.PUBLIC"
                  && model.roles.first { $0.name == "SYSADMIN" }?.isCurrent == true && model.tabTitle == "Users and Roles",
              "\(model.users.map(\.name)) \(model.roles.map(\.name)) \(model.usersProblem ?? "") \(model.rolesProblem ?? "")")

        model.select(user: "LOADER")
        let read = await waitFor(10) { model.selectedUser?.name == "LOADER" && !model.isLoadingDetail && model.userDescription != nil }
        let key = model.userDescription?.publicKey(.first)
        let pasted = try? SnowflakeUserPublicKey(pasted: SampleSnowflakeData.samplePublicKeyPEM)
        check("snowflake users: a user’s public key shows the fingerprint Snowflake gives it, as PuggleDB works it out from a pasted key",
              read && key?.key == SampleSnowflakeData.sampleKeyBody && key?.fingerprint == SampleSnowflakeData.sampleKeyFingerprint
                  && pasted?.fingerprint == SampleSnowflakeData.sampleKeyFingerprint && pasted?.bits == 2048,
              "\(key?.fingerprint ?? "no key") \(pasted?.fingerprint ?? "unread") \(model.userProblem ?? "")")
        check("snowflake users: a user shows its network policy, its programmatic access tokens and the roles granted to it",
              model.userNetworkPolicy == "OFFICE_ONLY" && model.userTokens.map(\.name) == ["NIGHTLY_LOAD"] && model.userTokens.first?.roleRestriction == "SYSADMIN"
                  && model.userRoles.map(\.role.name) == ["SYSADMIN"] && model.tokensProblem == nil,
              "\(model.userNetworkPolicy ?? "none") \(model.userTokens.map(\.name)) \(model.userRoles.map(\.role.name)) \(model.tokensProblem ?? "")")

        model.select(role: "SYSADMIN")
        let roleRead = await waitFor(10) { model.selectedRole?.name == "SYSADMIN" && !model.isLoadingDetail && !model.roleMembers.isEmpty }
        check("snowflake roles: a role shows who has it (SHOW GRANTS OF ROLE), the roles it has and its privileges (SHOW GRANTS TO ROLE)",
              roleRead && Set(model.roleMembers.map(\.grantee)) == [.role("ACCOUNTADMIN"), .user("PUGGLE"), .user("LOADER")]
                  && model.grantedRoles.compactMap(\.grantedRole) == [.databaseRole("SHOP", "READER")] && model.privileges.count == 4,
              "\(model.roleMembers.map(\.grantee.displayName)) \(model.grantedRoles.map(\.objectName)) \(model.privileges.map(\.privilege)) \(model.roleProblem ?? "")")

        model.pane = .databaseRoles
        let databaseRoles = await waitFor(10) { !model.isLoadingDatabaseRoles && model.databaseRoles.count == 2 }
        check("snowflake roles: Database Roles lists a database’s roles (SHOW DATABASE ROLES IN DATABASE)",
              databaseRoles && model.database == "SHOP" && model.databaseRoles.map(\.name) == ["READER", "WRITER"] && model.databaseRoles.first?.comment == "Reads the shop",
              "\(model.database) \(model.databaseRoles.map(\.name)) \(model.databaseRolesProblem ?? "")")
        let sent = sentAccessSQL
        check("snowflake users and roles: reading users, roles and grants runs SHOW and DESCRIBE only, so it never wakes a warehouse",
              sent.contains("DESCRIBE USER LOADER") && sent.contains("SHOW GRANTS OF ROLE SYSADMIN") && sent.contains("SHOW DATABASE ROLES IN DATABASE SHOP")
                  && sent.allSatisfy { $0.hasPrefix("SHOW ") || $0.hasPrefix("DESCRIBE ") },
              sent.filter { !$0.hasPrefix("SHOW ") && !$0.hasPrefix("DESCRIBE ") }.joined(separator: " | "))

        // Double-clicking a user in the explorer, and Privileges on a role.
        let users = await accessChildren(usersFolder, in: open)
        let roles = await accessChildren(roots.first { $0.kind == SnowflakeExplorerKind.roles.rawValue }, in: open)
        let opened = users.first { $0.title == "PUGGLE" }.map { controller.openExplorerNode($0, connection: open) } ?? false
        let atUser = await waitFor(10) { model.pane == .users && model.selectedUser?.name == "PUGGLE" && !model.isLoadingDetail }
        workspace.treeSelection = roles.first { $0.title == "SYSADMIN" }.map { .node(open.id, $0) }
        controller.showPrivileges(nil)
        let atRole = await waitFor(10) { model.pane == .roles && model.selectedRole?.name == "SYSADMIN" && model.rolePane == .privileges && !model.isLoadingDetail }
        check("snowflake users and roles: double-clicking a user in the explorer shows it in Users and Roles, and Privileges on a role shows what it may do",
              opened && atUser && atRole && workspace.selectedTab?.model === model
                  && workspace.tabs.filter { $0.model is SnowflakeUsersAndRolesModel }.count == 1,
              "\(model.pane) \(model.selectedUser?.name ?? "") \(model.selectedRole?.name ?? "") \(model.rolePane)")
        model.rolePane = .overview
        return model
    }

    private static func checkSnowflakeUserChanges(_ model: SnowflakeUsersAndRolesModel) async {
        // New User…: the password hidden in the review, sent as typed.
        model.newUser()
        if case let (flow, form)? = await shownForm(SnowflakeUserFormState.self) {
            form.draft.name = "JANE"
            form.draft.password = "Correct-Horse-9"
            form.draft.mustChangePassword = true
            form.keyTexts[.first] = SampleSnowflakeData.samplePublicKeyPEM
            let fingerprint: String? = if case .success(let key)? = form.pasted(.first) { key.fingerprint } else { nil }
            flow.showReview()
            let shown = flow.review?.change.statements ?? []
            SampleSnowflake.recorder.clear()
            let made = await flow.review?.run() ?? false
            let created = sentAccessSQL.first { $0.hasPrefix("CREATE USER JANE") }
            check("snowflake users: New User… shows CREATE USER for review with the password as dots, and sends it as typed, the pasted key with it",
                  made && fingerprint == SampleSnowflakeData.sampleKeyFingerprint && shown.count == 1 && shown[0].contains("PASSWORD = '••••••••'")
                      && !shown[0].contains("Correct-Horse-9") && shown[0].contains("RSA_PUBLIC_KEY = '\(SampleSnowflakeData.sampleKeyBody)'")
                      && created?.contains("PASSWORD = 'Correct-Horse-9'") == true && model.notice?.text == "JANE was made.",
                  shown.joined(separator: " | ") + " → " + (created ?? "nothing sent") + " " + (flow.review?.problem ?? ""))
            if !made { flow.close() }
        } else {
            check("snowflake users: New User… shows its sheet", false)
        }
        await settle(model)

        // Add Token…: the secret shown once, with Copy.
        model.select(user: "LOADER")
        _ = await waitFor(10) { model.selectedUser?.name == "LOADER" && !model.isLoadingDetail }
        model.addToken()
        if case let (flow, form)? = await shownForm(SnowflakeUserTokenFormState.self) {
            form.name = "CI_LOAD"
            let unrestricted = form.problem
            form.roleRestriction = "SYSADMIN"
            form.days = "30"
            flow.showReview()
            let statements = flow.review?.change.statements ?? []
            let added = await flow.review?.run() ?? false
            let secretShown = await waitFor(5) { SnowflakeUserTokenSecretState.shown != nil }
            let secret = SnowflakeUserTokenSecretState.shown
            let hidden = secret?.isRevealed == false
            secret?.copy()
            let copied = NSPasteboard.general.string(forType: .string)
            check("snowflake users: Add Token… asks a service user’s token for its role, shows ADD PROGRAMMATIC ACCESS TOKEN for review, then the secret once, hidden until shown, with Copy",
                  added && unrestricted == "A service user’s token is limited to one role: choose it."
                      && statements == ["ALTER USER LOADER ADD PROGRAMMATIC ACCESS TOKEN CI_LOAD ROLE_RESTRICTION = 'SYSADMIN' DAYS_TO_EXPIRY = 30"]
                      && secretShown && secret?.secret == SampleSnowflakeData.sampleTokenSecret && secret?.name == "CI_LOAD" && hidden
                      && copied == SampleSnowflakeData.sampleTokenSecret && secret?.isCopied == true,
                  "\(statements) \(unrestricted ?? "no problem") \(secret?.name ?? "no secret shown") \(flow.review?.problem ?? "")")
            secret?.close()
            if !added { flow.close() }
        } else {
            check("snowflake users: Add Token… shows its sheet", false)
        }
        await settle(model)

        // Grant Role… from a user, and Disable….
        model.select(user: "PUGGLE")
        _ = await waitFor(10) { model.selectedUser?.name == "PUGGLE" && !model.isLoadingDetail }
        model.grantRoleToUser()
        if case let (flow, form)? = await shownForm(SnowflakeRoleGrantFormState.self) {
            let offered = form.roles
            form.roleName = "ACCOUNTADMIN"
            flow.showReview()
            let statements = flow.review?.change.statements ?? []
            check("snowflake users: Grant Role… on a user offers the account’s roles and shows GRANT ROLE … TO USER for review",
                  offered == ["ACCOUNTADMIN", "SYSADMIN"] && statements == ["GRANT ROLE ACCOUNTADMIN TO USER PUGGLE"], "\(offered) \(statements)")
            flow.close()
        } else {
            check("snowflake users: Grant Role… shows its sheet", false)
        }
        model.toggleDisabled()
        let disable = RelationalChangeState.shown
        check("snowflake users: Disable… shows ALTER USER … SET DISABLED = TRUE for review", disable?.change.statements == ["ALTER USER PUGGLE SET DISABLED = TRUE"]
              && disable?.isDestructive == true, "\(disable?.change.statements ?? [])")
        disable?.close()
    }

    private static func checkSnowflakeRoleChanges(_ model: SnowflakeUsersAndRolesModel) async {
        // New Role…, refused for want of a privilege.
        model.newRole()
        if case let (flow, form)? = await shownForm(SnowflakeRoleNameFormState.self) {
            form.name = "AUDITOR"
            form.comment = "Reads the books"
            flow.showReview()
            let statements = flow.review?.change.statements ?? []
            let ran = await flow.review?.run() ?? true
            let problem = flow.review?.problem ?? ""
            check("snowflake roles: New Role… shows CREATE ROLE for review; refused for want of a privilege (003001), the review says which roles may do it",
                  !ran && statements == ["CREATE ROLE AUDITOR COMMENT = 'Reads the books'"] && problem.contains("Insufficient privileges")
                      && problem.contains("USERADMIN") && problem.contains("Role picker"),
                  "\(statements) \(problem)")
            flow.close()
        } else {
            check("snowflake roles: New Role… shows its sheet", false)
        }

        // Grant Role… of a database role: to roles and the database's roles, never to users.
        model.select(.databaseRoles, "READER")
        _ = await waitFor(10) { model.selectedDatabaseRole?.name == "READER" && !model.isLoadingDetail }
        model.grantSelectedRole()
        if case let (flow, form)? = await shownForm(SnowflakeRoleGrantFormState.self) {
            let kinds = form.granteeKinds
            form.granteeKind = .role
            form.granteeName = "SYSADMIN"
            flow.showReview()
            let statements = flow.review?.change.statements ?? []
            check("snowflake roles: Grant Role… of a database role offers roles and the database’s roles, never users, and shows GRANT DATABASE ROLE for review",
                  kinds == [.role, .databaseRole] && form.granteeNames.contains("SYSADMIN") && statements == ["GRANT DATABASE ROLE SHOP.READER TO ROLE SYSADMIN"],
                  "\(kinds) \(statements)")
            flow.close()
        } else {
            check("snowflake roles: Grant Role… of a database role shows its sheet", false)
        }

        // Snowflake's own roles can't be renamed or dropped.
        model.select(role: "SYSADMIN")
        _ = await waitFor(10) { model.selectedRole?.name == "SYSADMIN" && !model.isLoadingDetail }
        let refusal = model.roleRefusal
        model.dropSelectedRole()
        check("snowflake roles: Snowflake’s own roles can’t be renamed or dropped, and say so",
              refusal == "SYSADMIN is one of Snowflake’s own roles: it can’t be renamed or dropped." && RelationalChangeState.shown == nil, refusal ?? "no refusal")
        RelationalChangeState.shown?.close()

        // Revoke… of a role a role has.
        if let grant = model.grantedRoles.first, let role = grant.grantedRole {
            model.revokePrivileges([grant])
            let review = RelationalChangeState.shown
            check("snowflake roles: revoking a role a role has shows REVOKE DATABASE ROLE … FROM ROLE for review",
                  role == .databaseRole("SHOP", "READER") && review?.change.statements == ["REVOKE DATABASE ROLE SHOP.READER FROM ROLE SYSADMIN"],
                  "\(review?.change.statements ?? [])")
            review?.close()
        } else {
            check("snowflake roles: SYSADMIN has a database role to revoke", false)
        }
    }

    // MARK: Privileges

    private static func checkSnowflakePrivileges(_ controller: SnowflakeWindowController, open: RelationalOpenConnection) async {
        let workspace = controller.workspace
        let databases = await accessChildren(open.explorerRoots?.first, in: open)
        let schemas = await accessChildren(databases.first { $0.title == "SHOP" }, in: open)
        let publicSchema = schemas.first { $0.title == "PUBLIC" }
        let folders = await accessChildren(publicSchema, in: open)
        guard let customers = await accessChildren(folders.first { $0.title == "Tables" }, in: open).first(where: { $0.title == "CUSTOMERS" }),
              let publicSchema else {
            check("snowflake privileges: the explorer shows CUSTOMERS", false)
            return
        }

        // A table's privileges.
        workspace.treeSelection = .node(open.id, customers)
        SampleSnowflake.recorder.clear()
        controller.showPrivileges(nil)
        guard let model = workspace.selectedTab?.model as? SnowflakeGrantsModel else {
            check("snowflake privileges: Connection ▸ Privileges opens a tab", false, "\(String(describing: workspace.selectedTab?.title))")
            return
        }
        _ = await waitFor(10) { model.hasLoaded && !model.isLoading }
        if !model.hasLoaded { await model.load() }
        check("snowflake privileges: Connection ▸ Privileges on a table lists who may do what to it (SHOW GRANTS ON TABLE), its owner among them",
              model.object.type == .table && model.tabTitle.hasPrefix("Privileges: ") && model.tabTitle.hasSuffix("CUSTOMERS") && model.owner == .role("SYSADMIN")
                  && model.grants.count == 3 && model.grants.contains { $0.grantee == .databaseRole("SHOP", "READER") && $0.grantOption }
                  && sentAccessSQL == ["SHOW GRANTS ON TABLE SHOP.PUBLIC.CUSTOMERS"],
              "\(model.tabTitle) \(model.grants.map { $0.privilege + " → " + $0.grantee.displayName }) \(sentAccessSQL) \(model.problem ?? "")")

        // Grant….
        model.grant()
        if case let (flow, form)? = await shownForm(SnowflakeGrantFormState.self) {
            form.chosen = ["INSERT", "SELECT"]
            form.grantee.name = "PUBLIC"
            form.withGrantOption = true
            flow.showReview()
            let statements = flow.review?.change.statements ?? []
            SampleSnowflake.recorder.clear()
            let granted = await flow.review?.run() ?? false
            check("snowflake privileges: Grant… shows GRANT … ON TABLE … TO ROLE … WITH GRANT OPTION for review, and runs it",
                  granted && statements == ["GRANT SELECT, INSERT ON TABLE SHOP.PUBLIC.CUSTOMERS TO ROLE PUBLIC WITH GRANT OPTION"]
                      && sentAccessSQL.contains(statements.first ?? "-") && form.grantee.kinds == [.role, .databaseRole],
                  "\(statements) \(flow.review?.problem ?? "")")
            if !granted { flow.close() }
        } else {
            check("snowflake privileges: Grant… shows its sheet", false)
        }
        try? await Task.sleep(for: .milliseconds(60))
        _ = await waitFor(10) { !model.isLoading }

        // Revoke…, and ownership, which is transferred.
        model.selection = Set(model.grants.filter(\.isOwnership).map(\.id))
        let ownershipRefusal = model.revokeRefusal
        model.selection = Set(model.grants.filter { $0.grantee.kind == .databaseRole }.map(\.id))
        model.revokeSelected()
        let review = RelationalChangeState.shown
        let plain = review?.change.statements ?? []
        if let index = review?.options.firstIndex(where: { $0.id == "grantOptionOnly" }) { review?.options[index].isOn = true }
        let optionOnly = review?.change.statements ?? []
        review?.close()
        check("snowflake privileges: Revoke… shows REVOKE for review, with the choice to take back only the grant option; ownership is never revoked",
              plain == ["REVOKE SELECT ON TABLE SHOP.PUBLIC.CUSTOMERS FROM DATABASE ROLE SHOP.READER"]
                  && optionOnly == ["REVOKE GRANT OPTION FOR SELECT ON TABLE SHOP.PUBLIC.CUSTOMERS FROM DATABASE ROLE SHOP.READER"]
                  && ownershipRefusal == "Ownership is transferred, never revoked: use Transfer Ownership….",
              "\(plain) \(optionOnly) \(ownershipRefusal ?? "")")
        model.transferOwnership()
        if case let (flow, form)? = await shownForm(SnowflakeOwnershipFormState.self) {
            form.grantee.name = "SYSADMIN"
            let same = form.problem
            form.grantee.name = "PUBLIC"
            form.currentGrants = .copy
            flow.showReview()
            let statements = flow.review?.change.statements ?? []
            check("snowflake privileges: Transfer Ownership… shows GRANT OWNERSHIP … COPY CURRENT GRANTS for review, and not to the owner",
                  same == "SYSADMIN owns it already." && statements == ["GRANT OWNERSHIP ON TABLE SHOP.PUBLIC.CUSTOMERS TO ROLE PUBLIC COPY CURRENT GRANTS"],
                  "\(same ?? "") \(statements)")
            flow.close()
        } else {
            check("snowflake privileges: Transfer Ownership… shows its sheet", false)
        }

        // A schema's future grants.
        workspace.treeSelection = .node(open.id, publicSchema)
        SampleSnowflake.recorder.clear()
        controller.showPrivileges(nil)
        if let schema = workspace.selectedTab?.model as? SnowflakeGrantsModel, schema.object.type == .schema {
            schema.pane = .future
            _ = await waitFor(10) { schema.hasLoadedFuture && !schema.isLoadingFuture }
            check("snowflake privileges: a schema’s Future Grants lists what objects made in it get (SHOW FUTURE GRANTS IN SCHEMA)",
                  schema.futureGrants.count == 2 && schema.futureGrants.contains { $0.privilege == "SELECT" && $0.objectKind == "TABLE" && $0.grantee == .role("PUBLIC") }
                      && sentAccessSQL.contains("SHOW FUTURE GRANTS IN SCHEMA SHOP.PUBLIC"),
                  "\(schema.futureGrants.map { $0.privilege + " " + $0.objectKind + " → " + $0.grantee.displayName }) \(schema.futureProblem ?? "")")
            schema.grantFuture()
            if case let (flow, form)? = await shownForm(SnowflakeFutureGrantFormState.self) {
                form.type = .view
                form.chosen = ["SELECT"]
                form.grantee.kind = .databaseRole
                form.grantee.name = "READER"
                flow.showReview()
                let statements = flow.review?.change.statements ?? []
                check("snowflake privileges: Grant on future objects shows GRANT … ON FUTURE VIEWS IN SCHEMA … for review",
                      statements == ["GRANT SELECT ON FUTURE VIEWS IN SCHEMA SHOP.PUBLIC TO DATABASE ROLE SHOP.READER"] && !form.kinds.contains(.schema), "\(statements)")
                flow.close()
            } else {
                check("snowflake privileges: Grant on future objects shows its sheet", false)
            }
            schema.revokeFuture(schema.futureGrants.filter { $0.grantee.kind == .role })
            let revoke = RelationalChangeState.shown
            check("snowflake privileges: revoking a future grant shows REVOKE … ON FUTURE TABLES IN SCHEMA … for review",
                  revoke?.change.statements == ["REVOKE SELECT ON FUTURE TABLES IN SCHEMA SHOP.PUBLIC FROM ROLE PUBLIC"], "\(revoke?.change.statements ?? [])")
            revoke?.close()
        } else {
            check("snowflake privileges: Privileges on a schema opens its tab", false, "\(String(describing: workspace.selectedTab?.title))")
        }

        // The account's, with nothing selected in the explorer.
        workspace.treeSelection = nil
        controller.showPrivileges(nil)
        if let account = workspace.selectedTab?.model as? SnowflakeGrantsModel, account.object.type == .account {
            _ = await waitFor(10) { account.hasLoaded && !account.isLoading }
            check("snowflake privileges: with nothing selected, Privileges shows the account’s (SHOW GRANTS ON ACCOUNT), with no owner",
                  account.tabTitle == "Account Privileges" && account.grants.map(\.privilege) == ["CREATE DATABASE", "MANAGE GRANTS"] && account.ownershipRefusal != nil,
                  "\(account.grants.map(\.privilege)) \(account.problem ?? "")")
        } else {
            check("snowflake privileges: Privileges with nothing selected opens the account’s", false, "\(String(describing: workspace.selectedTab?.title))")
        }
    }
}
#endif
