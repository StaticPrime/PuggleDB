#if DEBUG
import AppKit
import PuggleDBKit
import SwiftUI
import os

/// The main self-test's checks of the MongoDB, PostgreSQL, Redis and SQL Server connection editors' care with a saved
/// connection's secrets when the keychain can't be read, or is slow to answer (MySQL's are in SelfTest+MySQLConnect.swift):
/// saving removes none that wasn't read, what's typed meanwhile stays, and one cleared on purpose goes; and of every
/// kind's editor, MySQL's too, when the keychain refuses part of a save: nothing changes, and the editor says so; and of
/// Redis's Find Groups and Export Redis Connections…, and MySQL's Choose Cluster… and AWS keys for an Aurora cluster's
/// actions, which wait for the keychain too. The keychain and the servers are
/// made up: nothing is read from the real keychain, or written to it. Check names start with "mongodb connect: ",
/// "postgresql connect: ", "redis connect: ", "sqlserver connect: " and "mysql connect: ".
extension SelfTest {
    static func checkConnectionSecrets(app: AppModel) async {
        if checks(.mongoDB) { await checkMongoDBSecrets(app: app) }
        if checks(.postgreSQL) { await checkPostgresSecrets(app: app) }
        if checks(.redis) { await checkRedisSecrets(app: app) }
        if checks(.sqlServer) { await checkSQLServerSecrets(app: app) }
        if checks(.mySQL) { await checkMySQLRefusedSave(app: app) }
    }

    /// An SSH tunnel signed in to with a password, and one with a private key: the keychain has both.
    private static let passwordTunnel = SSHSettings(host: "bastion.pugshop.example", username: "pug")
    private static let keyTunnel = SSHSettings(host: "bastion.pugshop.example", username: "pug", authMethod: .privateKey, privateKeyFileName: "id_ed25519")

    // MARK: Each kind

    private static func checkMongoDBSecrets(app: AppModel) async {
        var profile = ConnectionProfile(id: ConnectionProfile.ID(UUID()), name: "Self-Test Keychain", endpoint: .hosts([HostAddress(host: "db.pugshop.example")]),
                                        auth: Authentication(mechanism: .scramSHA256, username: "pug"),
                                        tls: TLSSettings(isEnabled: true, usesClientCertificate: true), transport: .ssh, ssh: passwordTunnel)
        func edit(_ own: AppModel, _ saved: SavedConnection) -> ConnectionEditorState {
            ConnectionEditorState(app: own, draft: ConnectionDraft(saved: saved), isNew: false)
        }
        await checkSecrets("mongodb", SavedConnection(mongoDB: profile), app: app, edit: edit) { AnyView(ConnectionEditorView(editor: $0) { _, _ in }) }
        await checkRefusedSave("mongodb", SavedConnection(mongoDB: profile), app: app, edit: edit)
        // Signing in with the certificate itself.
        profile.auth = Authentication(mechanism: .x509)
        profile.ssh = keyTunnel
        await checkUnreadKeys("mongodb", SavedConnection(mongoDB: profile), app: app, edit: edit)
    }

    private static func checkPostgresSecrets(app: AppModel) async {
        var profile = PostgresProfile(name: "Self-Test Keychain", hosts: [PostgresHost(host: "db.pugshop.example")], username: "pug", sslMode: .require,
                                      tls: TLSSettings(usesClientCertificate: true), transport: .ssh, ssh: passwordTunnel)
        func edit(_ own: AppModel, _ saved: SavedConnection) -> PostgresConnectionEditorState {
            PostgresConnectionEditorState(app: own, draft: PostgresConnectionDraft(saved: saved), isNew: false)
        }
        await checkSecrets("postgresql", SavedConnection(postgreSQL: profile), app: app, edit: edit) { AnyView(PostgresConnectionEditorView(editor: $0) { _, _ in }) }
        await checkRefusedSave("postgresql", SavedConnection(postgreSQL: profile), app: app, edit: edit)
        profile.auth = .clientCertificate
        profile.ssh = keyTunnel
        await checkUnreadKeys("postgresql", SavedConnection(postgreSQL: profile), app: app, edit: edit)
    }

    private static func checkRedisSecrets(app: AppModel) async {
        var profile = RedisProfile(name: "Self-Test Keychain", hosts: [RedisHost(host: "cache.pugshop.example")], username: "pug",
                                   tls: TLSSettings(isEnabled: true, usesClientCertificate: true), transport: .ssh, ssh: passwordTunnel)
        func edit(_ own: AppModel, _ saved: SavedConnection) -> RedisConnectionEditorState {
            RedisConnectionEditorState(app: own, draft: RedisConnectionDraft(saved: saved), isNew: false)
        }
        await checkSecrets("redis", SavedConnection(redis: profile), app: app, edit: edit) { AnyView(RedisConnectionEditorView(editor: $0) { _, _ in }) }
        await checkRefusedSave("redis", SavedConnection(redis: profile), app: app, edit: edit)
        profile.ssh = keyTunnel
        await checkUnreadKeys("redis", SavedConnection(redis: profile), app: app, edit: edit)
        await checkFindGroupsWaits(app: app)
        await checkExportInStep(app: app)
    }

    /// Export Redis Connections… with passwords, while a slow keychain is read and the connection is saved with another
    /// host and password: the file has the connection's settings with the passwords saved with them, never the old host
    /// with the new password.
    private static func checkExportInStep(app: AppModel) async {
        var profile = RedisProfile(name: "Self-Test Export", hosts: [RedisHost(host: "old.pugshop.example")], username: "pug")
        let saved = SavedConnection(redis: profile)
        let store = SelfTestSecretStore()
        let own = secretsApp(app, saved, store, SelfTestRecordingServer())
        try? await store.setSecrets(ConnectionSecrets(password: "old password"), for: saved.id)
        await store.hold(true)
        let export = Task { try await RedisConnectionTransfer.exportData([saved.id], includingSecrets: true, library: own.library) }
        try? await Task.sleep(for: .milliseconds(150))
        // The save writes the new password at once: it stands in for a save whose own reads were answered first.
        profile.hosts = [RedisHost(host: "new.pugshop.example")]
        try? await own.library.save(SavedConnection(redis: profile)) {
            try await store.setSecret(Data("new password".utf8), .password, for: saved.id)
        }
        await store.hold(false)
        let data: Data
        do {
            data = try await export.value
        } catch {
            check("redis connect: Export Redis Connections… during a save writes each connection’s settings with the passwords saved with them",
                  false, OpenConnection.message(error))
            return
        }
        let item = ((try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]])?.first
        let host = item?["host"] as? String ?? "none"
        let password = item?["password"] as? String
        let inStep = (host == "new.pugshop.example" && password == "new password") || (host == "old.pugshop.example" && password == "old password")
        check("redis connect: Export Redis Connections… during a save writes each connection’s settings with the passwords saved with them",
              inStep, "\(host) with \(password == "new password" ? "the new" : password == "old password" ? "the old" : "no") password")
    }

    /// Find Groups pressed before the keychain answers waits for the sentinels' saved password, and asks with it.
    private static func checkFindGroupsWaits(app: AppModel) async {
        let profile = RedisProfile(name: "Self-Test Sentinels", deployment: .sentinel, hosts: [RedisHost(host: "sentinel.pugshop.example", port: RedisHost.defaultSentinelPort)],
                                   sentinel: RedisSentinelSettings(username: "watcher"), username: "pug")
        let saved = SavedConnection(redis: profile)
        let store = SelfTestSecretStore()
        let server = SelfTestRecordingServer()
        let own = secretsApp(app, saved, store, server)
        let secrets = ConnectionSecrets(password: "saved password", sentinelPassword: "saved sentinels’ password")
        try? await store.setSecrets(secrets, for: saved.id)
        await store.hold(true)
        let editor = RedisConnectionEditorState(app: own, draft: RedisConnectionDraft(saved: saved), isNew: false)
        editor.findSentinelGroups()
        try? await Task.sleep(for: .milliseconds(150))
        let before = server.sentinelPasswords.count
        await store.hold(false)
        _ = await waitFor { !server.sentinelPasswords.isEmpty && !editor.isFindingGroups }
        let asked = server.sentinelPasswords
        check("redis connect: Find Groups pressed before the keychain answers waits for the sentinels’ saved password, and asks with it",
              before == 0 && asked == [secrets.sentinelPassword ?? ""],
              "\(before) lookups before the keychain answered; then \(asked.count), \(asked.first == secrets.sentinelPassword ? "with" : "without") the saved password")
        editor.close()
    }

    private static func checkSQLServerSecrets(app: AppModel) async {
        var profile = SQLServerProfile(name: "Self-Test Keychain", host: "db.pugshop.example", authentication: .sqlLogin(user: "pug"), transport: .ssh,
                                       ssh: passwordTunnel)
        func edit(_ own: AppModel, _ saved: SavedConnection) -> SQLServerConnectionEditorState {
            SQLServerConnectionEditorState(app: own, draft: SQLServerConnectionDraft(saved: saved), isNew: false)
        }
        await checkSecrets("sqlserver", SavedConnection(sqlServer: profile), app: app, edit: edit) { AnyView(SQLServerConnectionEditorView(editor: $0) { _, _ in }) }
        await checkRefusedSave("sqlserver", SavedConnection(sqlServer: profile), app: app, edit: edit)
        profile.ssh = keyTunnel
        await checkUnreadKeys("sqlserver", SavedConnection(sqlServer: profile), app: app, edit: edit)

        // A new password, taken by the server for one that had expired.
        let store = SelfTestSecretStore()
        let saved = SavedConnection(sqlServer: profile)
        let own = secretsApp(app, saved, store, SelfTestRecordingServer())
        var all = await storeEverySecret(in: store, for: saved)
        await store.refuse(true)
        _ = await SQLServerPasswordChange.keep("changed", for: profile, in: own.library)
        let kept = await store.held(for: saved.id)
        all.password = "changed"
        check("sqlserver connect: a changed password is kept while the keychain can’t be read, and the connection’s other saved passwords and keys stay",
              kept == all, "not as they were: \(changes(from: all, to: kept))")
    }

    private static func checkMySQLRefusedSave(app: AppModel) async {
        var profile = MySQLProfile(name: "Self-Test Keychain", kind: .mySQL, host: "db.pugshop.example", authentication: .password(user: "pug"), transport: .ssh,
                                   ssh: passwordTunnel)
        profile.tls.usesClientCertificate = true
        await checkRefusedSave("mysql", SavedConnection(mySQL: profile), app: app) { own, saved in
            MySQLConnectionEditorState(app: own, draft: MySQLConnectionDraft(saved: saved), isNew: false, environment: [:])
        }
        await checkAWSKeysInStep(app: app)
        await checkChooseClusterWaits(app: app)
    }

    /// An Amazon Aurora MySQL connection's AWS keys for its cluster's actions, asked for while a slow keychain is read and
    /// the connection is saved with other keys: the access key ID comes with the secret access key saved with it, never
    /// the old ID with the new secret.
    private static func checkAWSKeysInStep(app: AppModel) async {
        var profile = MySQLProfile(name: "Self-Test AWS Keys", kind: .auroraMySQL, host: "puggledb-test.cluster-c0ffee123abc.eu-west-1.rds.amazonaws.com",
                                   authentication: .password(user: "pug"))
        profile.aws = MySQLAWSSettings(region: "eu-west-1", credentials: .accessKey(accessKeyID: "AKIAOLDKEY"), clusterIdentifier: "puggledb-test")
        let saved = SavedConnection(mySQL: profile)
        let store = SelfTestSecretStore()
        let own = secretsApp(app, saved, store, SelfTestRecordingServer())
        var old = ConnectionSecrets()
        old.awsSecretAccessKey = "old secret"
        try? await store.setSecrets(old, for: saved.id)
        let workspace = RelationalWorkspaceModel(app: own, kind: .mySQL)
        let open = workspace.connect(saved, using: MadeUpMySQLConnector(behavior: .unreachable))
        await store.hold(true)
        let keys = Task { try await open.awsCredentials() }
        try? await Task.sleep(for: .milliseconds(150))
        // The save writes the new secret at once: it stands in for a save whose own reads were answered first.
        profile.aws?.credentials = .accessKey(accessKeyID: "AKIANEWKEY")
        try? await own.library.save(SavedConnection(mySQL: profile)) {
            try await store.setSecret(Data("new secret".utf8), .awsSecretAccessKey, for: saved.id)
        }
        await store.hold(false)
        let read = try? await keys.value
        let id = read?.credentials.accessKeyID ?? "no key", secret = read?.credentials.secretAccessKey
        let inStep = (id == "AKIANEWKEY" && secret == "new secret") || (id == "AKIAOLDKEY" && secret == "old secret")
        check("mysql connect: an Aurora connection’s AWS keys asked for during a save are an access key ID and the secret access key saved with it",
              inStep, "\(id) with \(secret == "new secret" ? "the new" : secret == "old secret" ? "the old" : "no") secret")
        workspace.disconnect(saved.id)
    }

    /// Choose Cluster… pressed before the keychain answers waits for the saved secret access key, and lists the region's
    /// clusters with it.
    private static func checkChooseClusterWaits(app: AppModel) async {
        var profile = MySQLProfile(name: "Self-Test Choose Cluster", kind: .auroraMySQL, host: "", authentication: .password(user: "pug"))
        profile.aws = MySQLAWSSettings(region: "eu-west-1", credentials: .accessKey(accessKeyID: "AKIASAVEDKEY"))
        let saved = SavedConnection(mySQL: profile)
        let store = SelfTestSecretStore()
        let own = secretsApp(app, saved, store, SelfTestRecordingServer())
        var secrets = ConnectionSecrets()
        secrets.awsSecretAccessKey = "saved secret"
        try? await store.setSecrets(secrets, for: saved.id)
        await store.hold(true)
        let editor = MySQLConnectionEditorState(app: own, draft: MySQLConnectionDraft(saved: saved), isNew: false, environment: [:])
        let asked = OSAllocatedUnfairLock(initialState: [String]())
        editor.clusterLoader = { _, credentials in
            asked.withLock { $0.append(credentials.secretAccessKey) }
            return []
        }
        editor.chooseCluster()
        try? await Task.sleep(for: .milliseconds(150))
        let before = editor.clusterChooser != nil
        await store.hold(false)
        _ = await waitFor { editor.clusterChooser != nil }
        editor.clusterChooser?.load()
        _ = await waitFor { editor.clusterChooser.map { $0.state != .loading } ?? true }
        let state = editor.clusterChooser.map { "\($0.state)" } ?? "no Choose Cluster… sheet"
        let secretsAsked = asked.withLock { $0 }
        check("mysql connect: Choose Cluster… pressed before the keychain answers waits for the saved secret access key, and lists the clusters with it",
              !before && secretsAsked == ["saved secret"] && editor.clusterChooser?.state == .loaded,
              "\(before ? "shown" : "not shown") before the keychain answered; \(state); asked \(secretsAsked.count) times")
        editor.finishChoosingCluster(nil)
        editor.close()
    }

    /// A save the keychain refuses part of: the editor's password cleared and its SSH password typed anew, and the keychain
    /// refusing to save the SSH password. Nothing changes (the password stays, though it was to go), the editor says so,
    /// and saving again once the keychain lets it goes through.
    private static func checkRefusedSave<Editor: SecretsEditor>(_ kind: String, _ saved: SavedConnection, app: AppModel,
                                                                edit: (AppModel, SavedConnection) -> Editor) async {
        let store = SelfTestRefusingSecretStore()
        let own = secretsApp(app, saved, store, SelfTestRecordingServer())
        let all = await storeEverySecret(in: store, for: saved)
        let editor = edit(own, saved)
        _ = await waitFor { !editor.sshPassword.isEmpty }
        editor.password = ""
        editor.sshPassword = "typed SSH password"
        editor.color = .purple
        await store.refuse([.sshPassword])
        let refused = await editor.saved()
        let afterRefusal = await store.held(for: saved.id)
        let said = editor.problem ?? ""
        check("\(kind) connect: a save the keychain refuses part of changes none of the connection’s saved passwords and keys, nor its settings, and says so",
              refused == nil && afterRefusal == all && own.library[saved.id] == saved
                  && said == "Couldn’t save the connection’s SSH password in the keychain: The self-test’s keychain said no. "
                      + "Nothing was saved: the connection keeps the passwords and keys it had.",
              "\(refused == nil ? "not saved" : "saved") | not as they were: \(changes(from: all, to: afterRefusal)) | \(said)")
        await store.refuse([])
        let retried = await editor.saved()
        let afterRetry = await store.held(for: saved.id)
        check("\(kind) connect: …and saving again once the keychain lets it changes them as the form says",
              retried?.color == .purple && afterRetry.password == nil && afterRetry.sshPassword == "typed SSH password"
                  && afterRetry.clientCertificate == (editor.hasClientCertificate ? all.clientCertificate : nil),
              editor.problem ?? "not as they should be: \(changes(from: all, to: afterRetry))")
        editor.close()
    }

    // MARK: Every kind

    /// What every kind's editor does with a saved connection that has a password, a client certificate (SQL Server's has
    /// none) and an SSH tunnel's password in the keychain.
    private static func checkSecrets<Editor: SecretsEditor>(_ kind: String, _ saved: SavedConnection, app: AppModel, edit: (AppModel, SavedConnection) -> Editor,
                                                            view: (Editor) -> AnyView) async {
        let store = SelfTestSecretStore()
        let server = SelfTestRecordingServer()
        let own = secretsApp(app, saved, store, server)
        let all = await storeEverySecret(in: store, for: saved)

        // A keychain that can't be read.
        await store.refuse(true)
        let editor = edit(own, saved)
        _ = await waitFor { editor.secretsProblem != nil }
        let said = editor.secretsProblem ?? ""
        let shown = await texts(shownBy: view(editor))
        editor.color = .purple
        let resaved = await editor.saved()
        var recolored = saved
        recolored.color = .purple
        let untouched = await store.held(for: saved.id)
        check("\(kind) connect: saving a connection whose keychain couldn’t be read removes none of its saved passwords and keys, nor the settings that use them",
              resaved == recolored && own.library[saved.id] == recolored && untouched == all,
              "\(editor.problem ?? (resaved == recolored ? "the settings kept" : "the settings changed")) | not as they were: \(changes(from: all, to: untouched))")
        check("\(kind) connect: …and its editor says so, with Try Again",
              said == "The self-test’s keychain can’t be read. Saving keeps the passwords and keys stored there, except any typed here."
                  && shown.contains(said) && shown.contains("Try Again"), said.isEmpty ? "nothing said" : "\(shown.count) texts shown")
        editor.password = "typed"
        _ = await editor.saved()
        var retyped = all
        retyped.password = "typed"
        let afterTyping = await store.held(for: saved.id)
        check("\(kind) connect: …and a password typed meanwhile replaces its own, the others staying", afterTyping == retyped,
              "not as they should be: \(changes(from: retyped, to: afterTyping))")
        await store.refuse(false)
        editor.readSecrets()
        _ = await waitFor { !editor.sshPassword.isEmpty }
        check("\(kind) connect: Try Again reads the saved passwords and keys once the keychain gives them, and keeps what was typed",
              editor.secretsProblem == nil && editor.password == "typed" && editor.sshPassword == all.sshPassword, editor.secretsProblem ?? "")
        editor.close()

        // Read, then cleared on purpose.
        _ = await storeEverySecret(in: store, for: saved)
        let clearing = edit(own, saved)
        _ = await waitFor { !clearing.sshPassword.isEmpty }
        clearing.clear()
        let cleared = await clearing.saved()
        let afterClearing = await store.held(for: saved.id)
        check("\(kind) connect: a password and a certificate cleared on purpose are removed, and the SSH password stays",
              cleared != nil && afterClearing == ConnectionSecrets(sshPassword: all.sshPassword),
              clearing.problem ?? "not as they were: \(changes(from: all, to: afterClearing))")
        clearing.close()

        // A slow keychain: what's typed meanwhile stays, and Save and Test Connection wait for it.
        _ = await storeEverySecret(in: store, for: saved)
        await store.hold(true)
        let slow = edit(own, saved)
        slow.password = "typed meanwhile"
        slow.chooseKeys()
        await store.hold(false)
        _ = await waitFor { !slow.sshPassword.isEmpty }
        check("\(kind) connect: a password typed while the saved ones are read isn’t overwritten, and the others are filled in",
              slow.password == "typed meanwhile" && slow.sshPassword == all.sshPassword && slow.hasChanges)
        slow.password = ""
        slow.removeKeys()
        let erased = await slow.saved()
        let afterErasing = await store.held(for: saved.id)
        var kept = ConnectionSecrets(password: all.password, sshPassword: all.sshPassword, sshPrivateKey: all.sshPrivateKey,
                                     sshPrivateKeyPassphrase: all.sshPrivateKeyPassphrase)
        if slow.hasClientCertificate {
            kept.clientCertificate = all.clientCertificate
            kept.clientCertificatePassword = all.clientCertificatePassword
        }
        check("\(kind) connect: …and erasing it, with a certificate and a key chosen meanwhile, leaves the saved ones, which the form never showed",
              erased == saved && afterErasing == kept, slow.problem ?? "not as they should be: \(changes(from: kept, to: afterErasing))")
        slow.close()

        _ = await storeEverySecret(in: store, for: saved)
        await store.hold(true)
        let early = edit(own, saved)
        early.color = .green
        let saving = Task { await early.saved() }
        try? await Task.sleep(for: .milliseconds(100))
        await store.hold(false)
        let savedEarly = await saving.value
        let afterEarly = await store.held(for: saved.id)
        var used = ConnectionSecrets(password: all.password, sshPassword: all.sshPassword)
        if early.hasClientCertificate {
            used.clientCertificate = all.clientCertificate
            used.clientCertificatePassword = all.clientCertificatePassword
        }
        check("\(kind) connect: Save pressed before the keychain answers removes nothing the settings use", savedEarly?.color == .green && afterEarly == used,
              early.problem ?? "not as they were: \(changes(from: used, to: afterEarly))")
        early.close()

        _ = await storeEverySecret(in: store, for: saved)
        await store.hold(true)
        await store.refuse(true)
        let refused = edit(own, saved)
        refused.color = .orange
        let savingRefused = Task { await refused.saved() }
        try? await Task.sleep(for: .milliseconds(100))
        await store.hold(false)
        let savedRefused = await savingRefused.value
        let afterRefusal = await store.held(for: saved.id)
        await store.refuse(false)
        check("\(kind) connect: …and none at all when the keychain then can’t be read", savedRefused?.color == .orange && afterRefusal == all,
              refused.problem ?? "not as they were: \(changes(from: all, to: afterRefusal))")
        refused.close()

        _ = await storeEverySecret(in: store, for: saved)
        await store.hold(true)
        let waiting = edit(own, saved)
        waiting.test()
        try? await Task.sleep(for: .milliseconds(150))
        let before = server.passwords.count
        await store.hold(false)
        _ = await waitFor { !server.passwords.isEmpty && !waiting.isTesting }
        check("\(kind) connect: Test Connection pressed before the keychain answers waits for the saved password, and tests once with it",
              before == 0 && server.passwords == [all.password ?? ""], "\(before) tests before, \(server.passwords.count) after")
        waiting.close()

        await store.hold(true)
        let cancelled = edit(own, saved)
        cancelled.color = .red
        cancelled.test()
        let cancelling = Task { await cancelled.saved() }
        try? await Task.sleep(for: .milliseconds(100))
        cancelled.close()
        await store.hold(false)
        let afterCancel = await cancelling.value
        try? await Task.sleep(for: .milliseconds(100))
        check("\(kind) connect: Cancel pressed while Save and Test Connection wait for the keychain saves and tests nothing",
              afterCancel == nil && own.library[saved.id]?.color == .orange && server.passwords.count == 1, "\(server.passwords.count) tests")
    }

    /// A connection that signs in with its client certificate, or goes through an SSH tunnel with a private key, can be
    /// saved while the keychain can't be read: they're there.
    private static func checkUnreadKeys<Editor: SecretsEditor>(_ kind: String, _ saved: SavedConnection, app: AppModel,
                                                               edit: (AppModel, SavedConnection) -> Editor) async {
        let store = SelfTestSecretStore()
        let own = secretsApp(app, saved, store, SelfTestRecordingServer())
        let all = await storeEverySecret(in: store, for: saved)
        await store.refuse(true)
        let editor = edit(own, saved)
        _ = await waitFor { editor.secretsProblem != nil }
        editor.color = .purple
        let resaved = await editor.saved()
        var recolored = saved
        recolored.color = .purple
        let untouched = await store.held(for: saved.id)
        check("\(kind) connect: a connection whose SSH key or client certificate the keychain won’t give can be saved, and still uses it",
              resaved == recolored && untouched == all, editor.problem ?? "not as they were: \(changes(from: all, to: untouched))")
        editor.close()
    }

    /// An app of the check's own, with one saved connection, the made-up keychain and the made-up server.
    private static func secretsApp(_ app: AppModel, _ saved: SavedConnection, _ store: any SecretStore, _ server: SelfTestRecordingServer) -> AppModel {
        AppModel(store: nil, secrets: store, connector: server, defaults: DebugLaunchOptions.sampleDefaults,
                 initialLibrary: ConnectionLibrary(connections: [saved]), postgresConnector: server, redisConnector: server,
                 relationalConnectors: [.sqlServer: server, .mySQL: server])
    }

    /// Gives a connection every kind of secret, those its settings don't use too.
    private static func storeEverySecret(in store: any SecretStore, for saved: SavedConnection) async -> ConnectionSecrets {
        var all = ConnectionSecrets()
        for kind in SecretKind.allCases { all[kind] = Data("saved \(kind.rawValue)".utf8) }
        try? await store.setSecrets(all, for: saved.id)
        return all
    }

    /// The kinds of secret that aren't as they were, by name (never what they are).
    private static func changes(from before: ConnectionSecrets, to after: ConnectionSecrets) -> String {
        let changed = SecretKind.allCases.filter { before[$0] != after[$0] }.map { after[$0] == nil ? "\($0.rawValue) (gone)" : $0.rawValue }
        return changed.isEmpty ? "none" : changed.joined(separator: ", ")
    }

    /// The texts and buttons VoiceOver finds in a view.
    private static func texts(shownBy view: AnyView) async -> [String] {
        // SwiftUI makes its accessibility elements once an assistive app asks for them.
        func assistive(_ on: Bool) {
            _ = NSApp.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: NSNumber(value: on), with: "AXEnhancedUserInterface" as NSString)
        }
        assistive(true)
        defer { assistive(false) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))
        let texts = texts(under: host)
        window.contentView = nil
        return texts
    }

    private static func texts(under element: Any) -> [String] {
        guard let element = element as? NSObject else { return [] }
        // By name: SwiftUI's own elements don't adopt `NSAccessibilityProtocol`, and give some texts as attributed ones.
        func read(_ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
        }
        let own = ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"].compactMap { name -> String? in
            let value = read(name)
            return (value as? NSAttributedString)?.string ?? value as? String
        }
        return own + (read("accessibilityChildren") as? [Any] ?? []).flatMap { texts(under: $0) }
    }
}

/// A connection editor, as these checks drive it.
@MainActor
private protocol SecretsEditor: AnyObject {
    var password: String { get set }
    var sshPassword: String { get set }
    var color: ConnectionColor { get set }
    /// Whether its kind of connection has a client certificate.
    var hasClientCertificate: Bool { get }
    var secretsProblem: String? { get }
    var problem: String? { get }
    var hasChanges: Bool { get }
    var isTesting: Bool { get }
    /// Clears the password, and removes the client certificate, as the form does.
    func clear()
    /// Chooses a client certificate and an SSH private key, and removes them, as the form does.
    func chooseKeys()
    func removeKeys()
    func readSecrets()
    func saved() async -> SavedConnection?
    func test()
    func close()
}

extension ConnectionEditorState: SecretsEditor {
    fileprivate var password: String {
        get { draft.password }
        set { draft.password = newValue }
    }
    fileprivate var sshPassword: String {
        get { draft.sshPassword }
        set { draft.sshPassword = newValue }
    }
    fileprivate var color: ConnectionColor {
        get { draft.profile.color }
        set { draft.profile.color = newValue }
    }
    fileprivate var hasClientCertificate: Bool { true }
    fileprivate func clear() {
        draft.password = ""
        draft.clientCertificate = nil
        draft.clientCertificateName = nil
        draft.clientCertificatePassword = ""
    }
    fileprivate func chooseKeys() {
        draft.clientCertificate = Data("chosen certificate".utf8)
        draft.clientCertificateName = "chosen.p12"
        draft.sshPrivateKey = Data("chosen key".utf8)
    }
    fileprivate func removeKeys() {
        draft.clientCertificate = nil
        draft.clientCertificateName = nil
        draft.clientCertificatePassword = ""
        draft.sshPrivateKey = nil
        draft.sshPrivateKeyPassphrase = ""
    }
    fileprivate func saved() async -> SavedConnection? { await save() }
}

extension PostgresConnectionEditorState: SecretsEditor {
    fileprivate var password: String {
        get { draft.password }
        set { draft.password = newValue }
    }
    fileprivate var sshPassword: String {
        get { draft.sshPassword }
        set { draft.sshPassword = newValue }
    }
    fileprivate var color: ConnectionColor {
        get { draft.profile.color }
        set { draft.profile.color = newValue }
    }
    fileprivate var hasClientCertificate: Bool { true }
    fileprivate func clear() {
        draft.password = ""
        draft.clientCertificate = nil
        draft.clientCertificateName = nil
        draft.clientCertificatePassword = ""
    }
    fileprivate func chooseKeys() {
        draft.clientCertificate = Data("chosen certificate".utf8)
        draft.clientCertificateName = "chosen.p12"
        draft.sshPrivateKey = Data("chosen key".utf8)
    }
    fileprivate func removeKeys() {
        draft.clientCertificate = nil
        draft.clientCertificateName = nil
        draft.clientCertificatePassword = ""
        draft.sshPrivateKey = nil
        draft.sshPrivateKeyPassphrase = ""
    }
    fileprivate func saved() async -> SavedConnection? { await save() }
}

extension RedisConnectionEditorState: SecretsEditor {
    fileprivate var password: String {
        get { draft.password }
        set { draft.password = newValue }
    }
    fileprivate var sshPassword: String {
        get { draft.sshPassword }
        set { draft.sshPassword = newValue }
    }
    fileprivate var color: ConnectionColor {
        get { draft.profile.color }
        set { draft.profile.color = newValue }
    }
    fileprivate var hasClientCertificate: Bool { true }
    fileprivate func clear() {
        draft.password = ""
        draft.clientCertificate = nil
        draft.clientCertificateName = nil
        draft.clientCertificatePassword = ""
    }
    fileprivate func chooseKeys() {
        draft.clientCertificate = Data("chosen certificate".utf8)
        draft.clientCertificateName = "chosen.p12"
        draft.sshPrivateKey = Data("chosen key".utf8)
    }
    fileprivate func removeKeys() {
        draft.clientCertificate = nil
        draft.clientCertificateName = nil
        draft.clientCertificatePassword = ""
        draft.sshPrivateKey = nil
        draft.sshPrivateKeyPassphrase = ""
    }
    fileprivate func saved() async -> SavedConnection? { await save() }
}

extension SQLServerConnectionEditorState: SecretsEditor {
    fileprivate var password: String {
        get { draft.password }
        set { draft.password = newValue }
    }
    fileprivate var sshPassword: String {
        get { draft.sshPassword }
        set { draft.sshPassword = newValue }
    }
    fileprivate var color: ConnectionColor {
        get { draft.profile.color }
        set { draft.profile.color = newValue }
    }
    fileprivate var hasClientCertificate: Bool { false }
    fileprivate func clear() { draft.password = "" }
    fileprivate func chooseKeys() { draft.sshPrivateKey = Data("chosen key".utf8) }
    fileprivate func removeKeys() {
        draft.sshPrivateKey = nil
        draft.sshPrivateKeyPassphrase = ""
    }
    fileprivate func saved() async -> SavedConnection? { await save() }
}

extension MySQLConnectionEditorState: SecretsEditor {
    fileprivate var password: String {
        get { draft.password }
        set { draft.password = newValue }
    }
    fileprivate var sshPassword: String {
        get { draft.sshPassword }
        set { draft.sshPassword = newValue }
    }
    fileprivate var color: ConnectionColor {
        get { draft.profile.color }
        set { draft.profile.color = newValue }
    }
    fileprivate var hasClientCertificate: Bool { true }
    fileprivate func clear() {
        draft.password = ""
        draft.clientCertificate = nil
        draft.clientCertificateName = nil
        draft.clientCertificatePassword = ""
    }
    fileprivate func chooseKeys() {
        draft.clientCertificate = Data("chosen certificate".utf8)
        draft.clientCertificateName = "chosen.p12"
        draft.sshPrivateKey = Data("chosen key".utf8)
    }
    fileprivate func removeKeys() {
        draft.clientCertificate = nil
        draft.clientCertificateName = nil
        draft.clientCertificatePassword = ""
        draft.sshPrivateKey = nil
        draft.sshPrivateKeyPassphrase = ""
    }
    fileprivate func saved() async -> SavedConnection? { await save() }
}

/// A made-up keychain that refuses to save or remove the kinds of secret it's told to, as a keychain whose owner says
/// no to one of its questions does; it holds the rest in memory, and reads everything.
private actor SelfTestRefusingSecretStore: SecretStore {
    private let items = MemorySecretStore()
    private var refused: Set<SecretKind> = []

    func refuse(_ kinds: Set<SecretKind>) { refused = kinds }

    /// What it holds for a connection.
    func held(for connection: ConnectionProfile.ID) async -> ConnectionSecrets {
        (try? await items.secrets(for: connection)) ?? ConnectionSecrets()
    }

    func secret(_ kind: SecretKind, for connection: ConnectionProfile.ID) async throws -> Data? {
        await items.secret(kind, for: connection)
    }

    func setSecret(_ secret: Data?, _ kind: SecretKind, for connection: ConnectionProfile.ID) async throws {
        if refused.contains(kind) { throw DatabaseError.configuration(message: "The self-test’s keychain said no.") }
        await items.setSecret(secret, kind, for: connection)
    }

    func deleteSecrets(for connection: ConnectionProfile.ID) async throws {
        await items.deleteSecrets(for: connection)
    }
}

/// A made-up server of any kind that can't be reached, and remembers the password each test was given, and the
/// sentinels' password each lookup of a sentinel's groups was.
private nonisolated final class SelfTestRecordingServer: MongoConnector, PostgresConnector, RedisConnector, RelationalConnecting {
    private let given = OSAllocatedUnfairLock<[String]>(initialState: [])
    private let givenToSentinels = OSAllocatedUnfairLock<[String]>(initialState: [])

    var passwords: [String] { given.withLock { $0 } }
    var sentinelPasswords: [String] { givenToSentinels.withLock { $0 } }

    private func test(with secrets: ConnectionSecrets) -> any Error {
        given.withLock { $0.append(secrets.password ?? "") }
        return unreachable
    }

    private var unreachable: any Error { DatabaseError.connection(message: "The self-test’s server can’t be reached.") }

    func test(_ request: ConnectionRequest, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws -> ConnectionTestResult {
        throw test(with: request.secrets)
    }

    func connect(_ request: ConnectionRequest) async throws -> any MongoSession { throw unreachable }

    func test(_ request: PostgresConnectionRequest, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws -> PostgresTestResult {
        throw test(with: request.secrets)
    }

    func connect(_ request: PostgresConnectionRequest) async throws -> any PostgresSession { throw unreachable }

    func test(_ request: RedisConnectionRequest, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws -> RedisTestResult {
        throw test(with: request.secrets)
    }

    func connect(_ request: RedisConnectionRequest) async throws -> any RedisSession { throw unreachable }

    func sentinelGroups(_ request: RedisConnectionRequest) async throws -> [RedisSentinelGroup] {
        givenToSentinels.withLock { $0.append(request.secrets.sentinelPassword ?? "") }
        throw unreachable
    }

    func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        throw test(with: secrets)
    }

    func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession { throw unreachable }
}
#endif
