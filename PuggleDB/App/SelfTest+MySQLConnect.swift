#if DEBUG
import AppKit
import PuggleDBKit
import SwiftUI
import os

/// The main self-test's checks of the MySQL and Amazon Aurora MySQL connection editor's care with what it's given
/// (`checkMySQLConnect`, also with `-DBSelfTestOnly mysql`), with no server: what a connection string or a link may not do
/// unseen, which Aurora cluster a host is, the saved secrets a keychain won't give, the other settings, the Host field, the
/// tiles' strings, the name a connection gets, and the fields' names for VoiceOver. Check names start with
/// "mysql connect: ".
extension SelfTest {
    static func checkMySQLConnect(app: AppModel, over window: NSWindow) async {
        await checkMySQLConnectLink(app: app)
        checkMySQLConnectReview(app: app)
        checkMySQLConnectCluster()
        await checkMySQLConnectOpenCluster(app: app)
        await checkMySQLConnectSecrets(app: app)
        checkMySQLConnectOtherSettings(app: app)
        checkMySQLConnectHost(app: app)
        await checkMySQLConnectTiles(app: app, over: window)
        await checkMySQLConnectName(app: app)
        checkMySQLConnectAccessibility(app: app)
    }

    // MARK: What a string sets

    /// A `mysql://` link from another app whose `init-command` would drop a database: the editor opens on the tab that
    /// shows it, and nothing is tested, saved or connected with it until it's kept or removed.
    private static func checkMySQLConnectLink(app: AppModel) async {
        let link = "mysql://root@db.pugshop.example/pugshop?init-command=DROP%20DATABASE%20pugshop&ssl-mode=DISABLED"
        guard let url = URL(string: link), let delegate = NSApp.delegate as? AppDelegate else { return }
        let saved = app.library.connections.count
        delegate.application(NSApp, open: [url])
        var shown: MySQLConnectionEditorState?
        _ = await waitFor {
            if case .mySQLEditor(let editor)? = ConnectionManager.shownState?.page { shown = editor }
            return shown != nil
        }
        guard let editor = shown else {
            check("mysql connect: a mysql:// link with init-command opens the MySQL editor", false)
            return
        }
        let cautions = editor.draft.stringCautions
        check("mysql connect: a mysql:// link’s SQL and its turning TLS off are shown on the tab the editor opens on, in full",
              editor.tab == .server && cautions == [.statements, .tls(insteadOf: .preferred)]
                  && MySQLStringCaution.visible(editor.draft.profile.initStatements) == "DROP DATABASE pugshop"
                  && cautions.last?.sentence(in: editor.draft.profile).hasPrefix("It turns TLS off") == true,
              cautions.map { $0.sentence(in: editor.draft.profile) }.joined(separator: " | "))
        editor.tab = .advanced
        editor.test()
        let tested = editor.showsTest || editor.isTesting || !editor.testSteps.isEmpty
        let problem = editor.problem ?? ""
        let backOnServer = editor.tab == .server
        let kept = await editor.save()
        let connected = await editor.save(connecting: true)
        check("mysql connect: until the link’s SQL is kept or removed, Test Connection, Save and Save & Connect go back to it and do nothing",
              !tested && backOnServer && problem == "Look at what the connection string sets, on the Server tab, and keep it or remove it first."
                  && kept == nil && connected == nil && app.library.connections.count == saved, problem)
        editor.removeStringSettings()
        check("mysql connect: Remove Them leaves the link’s SQL and TLS mode out, and keeps its address and account",
              editor.draft.stringCautions.isEmpty && editor.draft.profile.initStatements.isEmpty && editor.draft.profile.tlsMode == .preferred
                  && editor.draft.profile.host == "db.pugshop.example" && editor.draft.user == "root" && editor.validate() == nil && editor.problem == nil,
              editor.validate() ?? "")
        ConnectionManager.closeIfOpen()
        _ = await waitFor { NSApp.windows.allSatisfy { $0.attachedSheet == nil } }
    }

    /// Paste or Copy… and New Connection: what a string sets that must be looked at, against what the form (or the kind)
    /// had; Keep These Settings and Remove Them.
    private static func checkMySQLConnectReview(app: AppModel) {
        func form() -> MySQLConnectionDraft {
            var draft = MySQLConnectionDraft(kind: .mySQL)
            draft.profile.tlsMode = .verifyIdentity
            draft.profile.allowsLocalFiles = false
            draft.user = "pug"
            return draft
        }
        var pasted = form()
        try? pasted.apply(connectionString: "mysql://db.pugshop.example/pugshop?init-command=SET%20%40pug%20%3D%201&sql-mode=ANSI&ssl-mode=REQUIRED&local-infile=1&allowPublicKeyRetrieval=true")
        let all: [MySQLStringCaution] = [.statements, .sqlMode, .tls(insteadOf: .verifyIdentity), .localFiles, .publicKey]
        let editor = MySQLConnectionEditorState(app: app, draft: pasted, isNew: true, environment: [:])
        let asks = editor.validation(connecting: false)
        // Another string on top: what wasn't looked at yet still is.
        var twice = pasted
        try? twice.apply(connectionString: "mysql://db2.pugshop.example/pugshop?connect-timeout=5")
        var removed = twice
        removed.removeStringSettings()
        editor.keepStringSettings()
        check("mysql connect: a pasted string’s SQL, sql_mode, weaker TLS and local files are to be looked at before anything else, and stay so when another string is pasted",
              pasted.stringCautions == all && asks?.tab == .server && asks?.message.hasPrefix("Look at what the connection string sets") == true && twice.stringCautions == all,
              pasted.stringCautions.map { "\($0)" }.joined(separator: ", ") + " | " + (asks?.message ?? "nothing asked"))
        check("mysql connect: Remove Them puts back what the form had, whatever was pasted since, and Keep These Settings keeps what the string set",
              removed.profile.initStatements.isEmpty && removed.profile.sqlMode == nil && removed.profile.tlsMode == .verifyIdentity
                  && !removed.profile.allowsLocalFiles && removed.profile.allowsPublicKeyRetrieval == nil && removed.profile.host == "db2.pugshop.example" && removed.profile.connectTimeoutSeconds == 5
                  && editor.draft.stringCautions.isEmpty && editor.draft.profile.initStatements == "SET @pug = 1" && editor.draft.profile.tlsMode == .required
                  && editor.draft.profile.allowsLocalFiles && editor.draft.profile.sqlMode == "ANSI" && editor.validate() == nil, editor.validate() ?? "")
        var plain = form()
        try? plain.apply(connectionString: "mysql://db.pugshop.example/pugshop?ssl-mode=VERIFY_IDENTITY&local-infile=0&connect-timeout=5&time-zone=UTC&application-name=Pug")
        let fresh = try? MySQLConnectionDraft(parsing: "mysql://db.pugshop.example/pugshop?ssl-mode=VERIFY_CA&local-infile=1", kind: .mySQL, library: app.library)
        let aurora = try? MySQLConnectionDraft(parsing: "mysql://puggledb-test.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com/shop?ssl-mode=REQUIRED", kind: .auroraMySQL,
                                               library: app.library)
        check("mysql connect: a string that asks for nothing riskier than the form or a new connection has isn’t asked about, and Aurora’s Verify Identity isn’t given up unseen",
              plain.stringCautions.isEmpty && fresh?.stringCautions.isEmpty == true && aurora?.stringCautions == [.tls(insteadOf: .verifyIdentity)],
              [plain, fresh, aurora].map { $0.map { "\($0.stringCautions)" } ?? "not read" }.joined(separator: " | "))
        let hidden = MySQLStringCaution.visible("SET NAMES utf8mb4;\n\n \t\n\u{202E}DROP\u{200B} DATABASE pugshop\u{0}")
        check("mysql connect: SQL to look at is shown without blank lines, and characters that don’t show by their codes",
              hidden == "SET NAMES utf8mb4;\n⟨U+202E⟩DROP⟨U+200B⟩ DATABASE pugshop⟨U+0000⟩", hidden)
    }

    // MARK: The cluster a host is

    /// An Aurora connection made from a cluster, with another host typed or pasted over its own: another cluster's keeps
    /// nothing of the first one, so Fail Over…, Reboot Instance… and its managed secret never go to it.
    private static func checkMySQLConnectCluster() {
        let suffix = SampleAurora.suffix, secret = "arn:aws:secretsmanager:us-east-1:123456789012:secret:rds!cluster-puggledb-test"
        let reader = "puggledb-test.cluster-ro-" + suffix
        var profile = MySQLProfile(name: "Self-Test Cluster", kind: .auroraMySQL, host: reader, authentication: .password(user: "admin"))
        profile.aws = MySQLAWSSettings(region: "us-east-1", clusterIdentifier: "puggledb-test", clusterResourceID: "cluster-PUGGLEDBTEST0001",
                                       endpoint: .reader, managedSecretARN: secret)
        let saved = SavedConnection(mySQL: profile)
        func described(_ draft: MySQLConnectionDraft) -> String {
            let aws = draft.makeProfile().aws
            return [aws?.clusterIdentifier ?? "no cluster", aws?.clusterResourceID ?? "no resource", aws.map { $0.endpoint.displayName } ?? "no AWS",
                    aws?.region ?? "", draft.managedSecretARN == secret ? "its secret" : draft.managedSecretARN ?? "no secret"].joined(separator: ", ")
        }
        func typed(_ host: String) -> String {
            var draft = MySQLConnectionDraft(saved: saved)
            draft.typeHost(host)
            return described(draft)
        }
        var pasted = MySQLConnectionDraft(saved: saved)
        try? pasted.apply(connectionString: "mysql://admin@billing.cluster-c0ffee123abc.eu-west-1.rds.amazonaws.com/shop")
        var chosen = MySQLConnectionDraft(kind: .auroraMySQL)
        chosen.adopt(cluster: SampleAurora.clusters[0], endpoint: .writer)
        chosen.typeHost("billing.cluster-" + suffix)
        let others = [typed("billing.cluster-" + suffix), typed("billing-instance-1." + suffix), typed("puggledb-test.cluster-0ther123abc.us-east-1.rds.amazonaws.com"),
                      described(pasted), described(chosen)]
        check("mysql connect: another cluster’s host typed or pasted over a chosen one’s keeps none of its cluster, resource, endpoint and secret",
              others == ["no cluster, no resource, Host as typed, us-east-1, no secret", "no cluster, no resource, Host as typed, us-east-1, no secret",
                         "no cluster, no resource, Host as typed, us-east-1, no secret", "no cluster, no resource, Host as typed, eu-west-1, no secret",
                         "no cluster, no resource, Host as typed, us-east-1, no secret"] && chosen.currentCluster == nil,
              others.joined(separator: " | "))
        // Typed a letter at a time, and back again.
        var back = MySQLConnectionDraft(saved: saved)
        for host in ["", "billing.cluster-" + suffix, ""] { back.typeHost(host) }
        for character in reader { back.typeHost(back.profile.host + String(character)) }
        let kept = [typed(reader), described(back), typed("puggledb-test.cluster-" + suffix), typed("db.pugshop.example")]
        check("mysql connect: the cluster’s own endpoints keep it, its own host typed back too, and so does a name of your own, as the host typed",
              kept == ["puggledb-test, cluster-PUGGLEDBTEST0001, Reader endpoint, us-east-1, its secret", "puggledb-test, cluster-PUGGLEDBTEST0001, Reader endpoint, us-east-1, its secret",
                       "puggledb-test, cluster-PUGGLEDBTEST0001, Writer (cluster endpoint), us-east-1, its secret",
                       "puggledb-test, cluster-PUGGLEDBTEST0001, Host as typed, us-east-1, its secret"],
              kept.joined(separator: " | "))
    }

    /// An open Aurora connection whose settings are changed to another cluster: its cluster view, Fail Over… and Reboot
    /// Instance… stay with the cluster it's connected to, with the AWS keys as saved now.
    private static func checkMySQLConnectOpenCluster(app: AppModel) async {
        guard let open = app.mySQLWindows.first?.workspace.connections.first, let before = app.library[open.id], var profile = before.mySQL else {
            check("mysql connect: an open Aurora connection is there to change", false)
            return
        }
        let connected = open.awsSettings
        profile.aws?.credentials = .accessKey(accessKeyID: SampleAurora.accessKeyID)
        var keysAdded = before
        keysAdded.settings = .mySQL(profile)
        try? await app.library.save(keysAdded, secrets: nil)
        let withKeys = open.awsSettings
        profile.host = "billing.cluster-c0ffee123abc.eu-west-1.rds.amazonaws.com"
        profile.aws = MySQLAWSSettings(region: "eu-west-1", credentials: .accessKey(accessKeyID: "AKIAOTHER"), clusterIdentifier: "billing", endpoint: .writer)
        var changed = before
        changed.settings = .mySQL(profile)
        try? await app.library.save(changed, secrets: nil)
        let afterChange = open.awsSettings
        try? await app.library.save(before, secrets: nil)
        check("mysql connect: changing an open connection’s settings to another cluster leaves its window’s Aurora actions on the one it’s connected to, with the keys saved now",
              withKeys?.credentials == .accessKey(accessKeyID: SampleAurora.accessKeyID) && withKeys?.region == connected?.region
                  && afterChange?.region == connected?.region && afterChange?.clusterIdentifier == connected?.clusterIdentifier
                  && afterChange?.credentials == .accessKey(accessKeyID: "AKIAOTHER") && connected != nil,
              "\(connected?.region ?? "no AWS") \(connected?.clusterIdentifier ?? "no cluster") → \(afterChange?.region ?? "no AWS") \(afterChange?.clusterIdentifier ?? "no cluster")")
    }

    // MARK: The saved secrets

    /// Editing a saved connection whose keychain can't be read, then is slow to answer: saving removes nothing that wasn't
    /// read, what's typed is kept, and Test Connection waits for the saved password.
    private static func checkMySQLConnectSecrets(app: AppModel) async {
        let store = SelfTestSecretStore()
        let connector = SelfTestRecordingMySQLConnector()
        // It shows a client certificate, and goes through an SSH tunnel with a private key: both in the keychain.
        var profile = MySQLProfile(name: "Self-Test Keychain", kind: .auroraMySQL, host: "db.pugshop.example", authentication: .password(user: "pug"), transport: .ssh,
                                   ssh: SSHSettings(host: "bastion.pugshop.example", username: "pug", authMethod: .privateKey, privateKeyFileName: "id_ed25519"))
        profile.tls.usesClientCertificate = true
        let saved = SavedConnection(mySQL: profile)
        let isolated = AppModel(store: nil, secrets: store, connector: app.connector, defaults: DebugLaunchOptions.sampleDefaults,
                                initialLibrary: ConnectionLibrary(connections: [saved]), relationalConnectors: [.mySQL: connector])
        // Every secret a connection may have, those its settings don't use too.
        var all = ConnectionSecrets()
        for kind in SecretKind.allCases { all[kind] = Data("saved \(kind.rawValue)".utf8) }
        try? await store.setSecrets(all, for: saved.id)
        func edit() -> MySQLConnectionEditorState {
            MySQLConnectionEditorState(app: isolated, draft: MySQLConnectionDraft(saved: saved), isNew: false, environment: [:])
        }

        await store.refuse(true)
        let editor = edit()
        _ = await waitFor { editor.secretsProblem != nil }
        let said = editor.secretsProblem ?? ""
        editor.draft.profile.color = .purple
        let resaved = await editor.save()
        let untouched = await store.held(for: saved.id)
        check("mysql connect: saving a connection whose keychain couldn’t be read says so, and removes none of its saved secrets, nor the settings that use them",
              said == "The self-test’s keychain can’t be read. Saving keeps the passwords and keys stored there, except any typed here." && resaved?.color == .purple
                  && isolated.library[saved.id]?.color == .purple && untouched == all && resaved?.mySQL?.tls.usesClientCertificate == true
                  && resaved?.mySQL?.ssh == profile.ssh, "\(said) | \(untouched == all ? "all kept" : "secrets changed") | \(editor.problem ?? "")")
        editor.draft.password = "typed"
        let retyped = await editor.save()
        var expected = all
        expected.password = "typed"
        let afterTyping = await store.held(for: saved.id)
        check("mysql connect: …and one typed replaces its own, the others staying", retyped != nil && afterTyping == expected)
        await store.refuse(false)
        editor.readSecrets()
        _ = await waitFor { !editor.isReadingSecrets }
        check("mysql connect: Try Again reads the saved secrets once the keychain gives them",
              editor.secretsProblem == nil && editor.draft.password == "typed" && editor.draft.awsSecretAccessKey == "saved awsSecretAccessKey" && !editor.hasChanges,
              editor.secretsProblem ?? "\(editor.draft.password.isEmpty ? "no password" : "a password")")
        editor.close()

        // A slow keychain: a password typed meanwhile stays, and Test Connection waits.
        await store.hold(true)
        let slow = edit()
        slow.draft.profile.host = "db.pugshop.example"
        slow.draft.user = "pug"
        slow.draft.password = "typed meanwhile"
        slow.draft.awsSessionToken = ""
        slow.draft.clientCertificate = Data("chosen certificate".utf8)
        slow.draft.clientCertificateName = "chosen.p12"
        slow.draft.sshPrivateKey = Data("chosen key".utf8)
        await store.hold(false)
        _ = await waitFor { !slow.isReadingSecrets }
        check("mysql connect: a password typed while the saved one is read isn’t overwritten, and the other secrets are filled in",
              slow.draft.password == "typed meanwhile" && slow.draft.awsSecretAccessKey == "saved awsSecretAccessKey" && slow.hasChanges, slow.secretsProblem ?? "")
        slow.draft.profile.color = .purple
        slow.draft.password = ""
        slow.draft.clientCertificate = nil
        slow.draft.clientCertificateName = nil
        slow.draft.clientCertificatePassword = ""
        slow.draft.sshPrivateKey = nil
        slow.draft.sshPrivateKeyPassphrase = ""
        let erased = await slow.save()
        let afterErasing = await store.held(for: saved.id)
        // The settings use these secrets alone: every other one (an SSH password, a proxy's, another kind's, including
        // kinds added later) goes, as before.
        let used: Set<SecretKind> = [.password, .clientCertificate, .clientCertificatePassword, .sshPrivateKey, .sshPrivateKeyPassphrase,
                                     .awsSessionToken, .awsSecretAccessKey]
        var kept = expected
        for kind in SecretKind.allCases where !used.contains(kind) { kept[kind] = nil }
        check("mysql connect: …and erasing it, with a certificate and a key chosen meanwhile, leaves the saved ones, which the form never showed",
              afterErasing == kept && erased?.mySQL?.tls.usesClientCertificate == true,
              slow.problem ?? SecretKind.allCases.filter { afterErasing[$0] != kept[$0] }.map(\.rawValue).joined(separator: ", "))
        slow.close()
        await store.hold(true)
        let waiting = edit()
        waiting.test()
        try? await Task.sleep(for: .milliseconds(150))
        let before = connector.tested.count
        await store.hold(false)
        _ = await waitFor { !connector.tested.isEmpty && !waiting.isTesting }
        check("mysql connect: Test Connection pressed before the keychain answers waits for the saved password, and tests once with it",
              before == 0 && connector.tested == ["typed"], "\(before) before, \(connector.tested.count) after")
        waiting.close()
        // Cancelled while the keychain keeps Save waiting.
        await store.hold(true)
        let cancelled = edit()
        cancelled.draft.profile.color = .red
        let saving = Task { await cancelled.save() }
        try? await Task.sleep(for: .milliseconds(50))
        cancelled.close()
        await store.hold(false)
        let afterCancel = await saving.value
        check("mysql connect: Cancel pressed while Save waits for the keychain saves nothing", afterCancel == nil && isolated.library[saved.id]?.color == .purple)
    }
}

extension SelfTest {
    // MARK: Other settings

    /// The other settings' names: what a string brings saves, and what PuggleDB can't keep, or has a field for, is said.
    private static func checkMySQLConnectOtherSettings(app: AppModel) {
        let spaced = try? MySQLConnectionDraft(parsing: "Server=db.pugshop.example;Port=3306;Uid=pug;Allow User Variables=true;TLS Version=TLS 1.2", kind: .mySQL,
                                               library: app.library)
        let spacedEditor = spaced.map { MySQLConnectionEditorState(app: app, draft: $0, isNew: true, environment: [:]) }
        let copied = spaced?.connectionString ?? ""
        let readBack = (try? MySQLConnectionString.parse(copied).profile.extraParameters) ?? [:]
        check("mysql connect: a string’s settings with spaces in their names can be saved, and are copied so that they read back",
              spacedEditor != nil && spacedEditor?.validate() == nil && readBack == ["Allow User Variables": "true", "TLS Version": "TLS 1.2"],
              (spacedEditor?.validate() ?? copied))
        let secrets = ["password1", "clientCertificateKeyStorePassword", "client_secret", "access token"].map { mySQLOtherSettingProblem($0, app: app)?.message ?? "saved" }
        let password = ["pass", "passwd", "Pwd"].map { mySQLOtherSettingProblem($0, app: app)?.message ?? "saved" }
        check("mysql connect: other settings that may hold a secret, and the password, are turned down, since other settings aren’t kept in the keychain",
              secrets.allSatisfy { $0.hasSuffix(": it may hold a secret, and PuggleDB keeps secrets only in your keychain.") }
                  && password.allSatisfy { $0.hasPrefix("Type the password on the Authentication tab") }, (secrets + password).joined(separator: " | "))
        // Every spelling a connection string could read as one of the editor's own fields.
        let fields: [(String, String)] = [
            ("hostname", "Server"), ("dbname", "Server"), ("login", "Authentication"), ("ssl", "TLS"), ("useSSL", "TLS"), ("verify_server_certificate", "TLS"), ("tls", "TLS"),
            ("ssl-crl", "TLS"), ("timezone", "Advanced"), ("sqlMode", "Advanced"), ("initCommand", "Advanced"), ("default-command-timeout", "Advanced"),
            ("application-name", "Advanced"), ("Connection Timeout", "Advanced"),
        ]
        let taken = fields.filter { mySQLOtherSettingProblem($0.0, app: app)?.message != "\($0.0) has a setting of its own, on the \($0.1) tab: set it there instead." }
        let onAurora = mySQLOtherSettingProblem("hostname", kind: .auroraMySQL, app: app)?.message
        let socket = mySQLOtherSettingProblem("socket", app: app)?.message
        let others = ["charset", "pooling", "tlsVersion"].compactMap { mySQLOtherSettingProblem($0, app: app)?.message }
        check("mysql connect: other settings can’t be ones with a field of their own, however they’re spelled, and a copied string would never read them as those",
              taken.isEmpty && onAurora == "hostname has a setting of its own, on the Cluster tab: set it there instead."
                  && socket?.hasPrefix("PuggleDB connects over TCP") == true && others.isEmpty,
              (taken.map { "\($0.0): \(mySQLOtherSettingProblem($0.0, app: app)?.message ?? "saved")" } + [onAurora ?? "saved", socket ?? "saved"] + others).joined(separator: " | "))
    }

    // MARK: The Host field

    /// The Host field takes a host with its port, an IPv6 address in brackets and a connection string, and refuses what
    /// can't be one host.
    private static func checkMySQLConnectHost(app: AppModel) {
        func editor(_ text: String, pasted: Bool = true, kind: DatabaseKind = .mySQL) -> MySQLConnectionEditorState {
            let editor = MySQLConnectionEditorState(app: app, draft: MySQLConnectionDraft(kind: kind), isNew: true, environment: [:])
            editor.draft.profile.name = "Self-Test Host"
            editor.draft.user = "pug"
            editor.draft.profile.host = ""
            if pasted {
                editor.host.wrappedValue = text
            } else {
                for character in text { editor.host.wrappedValue = editor.draft.profile.host + String(character) }
            }
            return editor
        }
        let taken: [(String, String)] = [
            ("localhost:3307", "localhost 3307"), ("[::1]", "::1 "), ("[::1]:3307", "::1 3307"), ("2001:db8::1", "2001:db8::1 "), (" db.pugshop.example:13306 ", "db.pugshop.example 13306"),
            ("fe80::1%en0", "fe80::1%en0 "), ("db_1.pugshop.example.", "db_1.pugshop.example. "),
        ]
        let wrong = taken.flatMap { text, parts in
            [true, false].compactMap { pasted -> String? in
                let editor = editor(text, pasted: pasted)
                let problem = editor.validation(connecting: false)?.message
                let made = editor.draft.makeProfile()
                let found = made.host + " " + (made.port.map(String.init) ?? "")
                return problem == nil && found == parts ? nil : "\(text) \(pasted ? "pasted" : "typed"): \(found) \(problem ?? "")"
            }
        }
        check("mysql connect: the Host field takes a host with its port, pasted or typed, and an IPv6 address in brackets or without", wrong.isEmpty, wrong.joined(separator: " | "))
        let refused = ["db.pugshop.example,3306", "db1,db2", "db.pugshop.example:", "db:abc", "[::1", "server\\instance", "(local)", "a..b", "db:3306:1"]
            .filter { editor($0).validation(connecting: false)?.tab != .server || editor($0, pasted: false).validation(connecting: false) == nil }
        let comma = editor("db1,db2").validation(connecting: false)?.message ?? ""
        let colon = editor("db.pugshop.example:").validation(connecting: false)?.message ?? ""
        check("mysql connect: the Host field refuses what can’t be one host, on its tab, saying what to type",
              refused.isEmpty && comma.hasPrefix("“db1,db2” is more than one host") && colon.hasPrefix("“db.pugshop.example:” isn’t a host name or an IP address."),
              (refused + [comma, colon]).joined(separator: " | "))
        let string = editor("mysql://root:s3cret@db.pugshop.example:3307/pugshop?init-command=SET%20%40pug%20%3D%201")
        let typed = editor("mysql://root@db.pugshop.example", pasted: false)
        let aurora = editor("puggledb-test.cluster-\(SampleAurora.suffix):3307", kind: .auroraMySQL)
        check("mysql connect: a connection string pasted in the Host field fills in the form (its SQL to be looked at), one typed is pointed to Paste or Copy…, and an endpoint with its port fills in both",
              string.draft.profile.host == "db.pugshop.example" && string.draft.port == "3307" && string.draft.profile.database == "pugshop" && string.draft.user == "root"
                  && string.draft.password == "s3cret" && string.draft.stringCautions == [.statements]
                  && typed.draft.profile.host == "mysql://root@db.pugshop.example" && typed.validate()?.contains("use Paste or Copy… on the Server tab") == true
                  && aurora.draft.profile.host == "puggledb-test.cluster-\(SampleAurora.suffix)" && aurora.draft.port == "3307",
              "\(string.draft.profile.host):\(string.draft.port) | \(typed.draft.profile.host) \(typed.validate() ?? "") | \(aurora.draft.profile.host):\(aurora.draft.port)")
    }

    // MARK: The tiles

    /// The MySQL tiles take `Server=…` settings without a port, the commonest MySQL string, which could be SQL Server's
    /// too; SQL Server's own keywords, instances and port still say it's SQL Server's.
    private static func checkMySQLConnectTiles(app: AppModel, over window: NSWindow) async {
        ConnectionManager.show(app: app, over: window, startingWith: .newConnection)
        _ = await waitFor { window.attachedSheet != nil }
        func pasted(_ text: String, on kind: DatabaseKind) -> String {
            guard let state = ConnectionManager.shownState else { return "no Connection Manager" }
            state.choosePasteOrManual(kind)
            state.usesPastedString = true
            state.pastedString = text
            state.continueFromPaste(kind)
            switch state.page {
            case .mySQLEditor(let editor): return "\(editor.draft.profile.kind.rawValue) \(editor.draft.profile.host) \(editor.draft.profile.database) \(editor.draft.user) \(editor.draft.password)"
            case .sqlServerEditor: return "SQL Server’s editor"
            default: return state.pasteProblem ?? "nothing"
            }
        }
        let settings = "Server=db.pugshop.example;Database=pugshop;Uid=root;Pwd=secret;"
        let taken = [pasted(settings, on: .mySQL), pasted(settings, on: .auroraMySQL), pasted("Data Source=db.pugshop.example;User Id=root;Password=secret", on: .mySQL)]
        check("mysql connect: the MySQL tiles take Server=…;Uid=…;Pwd=… settings without a port",
              taken == ["mysql db.pugshop.example pugshop root secret", "auroramysql db.pugshop.example pugshop root secret", "mysql db.pugshop.example  root secret"],
              taken.joined(separator: " | "))
        let notMySQLs = "That’s a Microsoft SQL Server connection string. To use it, go Back and choose Microsoft SQL Server."
        let sqlServers = ["Server=tcp:db.pugshop.example,1433;Database=pugshop;User Id=sa", "Server=db.pugshop.example\\SQLEXPRESS;Database=pugshop;User Id=sa",
                          "Server=db.pugshop.example;Database=pugshop;User Id=sa;Encrypt=True", "Server=db.pugshop.example;Database=pugshop;TrustServerCertificate=True"]
            .map { pasted($0, on: .mySQL) }
        let routed = ConnectionManagerState.kind(ofConnectionString: settings)
        check("mysql connect: …but not SQL Server’s own, and a string without a tile still goes to SQL Server",
              sqlServers.allSatisfy { $0 == notMySQLs } && routed == .sqlServer && pasted(settings, on: .sqlServer) == "SQL Server’s editor",
              (sqlServers + [routed.map(\.rawValue) ?? "nothing"]).joined(separator: " | "))
        // One that can't be read stays on the page, to be put right there.
        let unreadable = pasted("jdbc:mysql://db.pugshop.example/pugshop?trustCertificateKeyStorePassword=s3cret", on: .mySQL)
        let stillThere = ConnectionManager.shownState?.pastedString.hasPrefix("jdbc:mysql://") == true
        check("mysql connect: a pasted MySQL string that can’t be read stays on the paste page, which says why without its secret",
              unreadable == "trustCertificateKeyStorePassword isn’t supported. Remove it; PuggleDB keeps secrets only in the keychain." && stillThere, unreadable)
        ConnectionManager.closeIfOpen()
        _ = await waitFor { window.attachedSheet == nil }
        ConnectionManager.show(app: app, over: window, startingWith: .connectionString("mysql:db.pugshop.example"))
        _ = await waitFor { window.attachedSheet != nil }
        var opened = "no editor"
        if case .mySQLEditor(let editor)? = ConnectionManager.shownState?.page { opened = editor.problem ?? "no problem" }
        check("mysql connect: a mysql: link that isn’t one opens the MySQL editor, saying why it can’t be read", opened.hasPrefix("That connection string couldn’t be read. "), opened)
        ConnectionManager.closeIfOpen()
        _ = await waitFor { window.attachedSheet == nil }
    }

    // MARK: The name

    /// A connection saved without a name is named for its server, as one made from a string is.
    private static func checkMySQLConnectName(app: AppModel) async {
        let editor = MySQLConnectionEditorState(app: app, draft: MySQLConnectionDraft(kind: .mySQL), isNew: true, environment: [:])
        editor.draft.profile.host = "db.pugshop.example"
        editor.draft.port = "3307"
        editor.draft.profile.database = "pugshop"
        editor.draft.user = "pug"
        let canSave = editor.canSave, suggested = editor.suggestedName
        let first = await editor.save()
        let second = MySQLConnectionEditorState(app: app, draft: MySQLConnectionDraft(kind: .mySQL), isNew: true, environment: [:])
        second.draft.profile.host = "db.pugshop.example:3307"
        second.draft.profile.database = "pugshop"
        second.draft.user = "pug"
        let another = await second.save()
        check("mysql connect: a connection can be saved without a name, and gets its server’s, which no other connection has",
              canSave && suggested == "db.pugshop.example:3307/pugshop" && first?.name == suggested && another?.name == "db.pugshop.example:3307/pugshop 2",
              "\(suggested ?? "none") | \(first?.name ?? editor.problem ?? "not saved") | \(another?.name ?? second.problem ?? "not saved")")
        await app.library.delete([first, another].compactMap { $0?.id })
    }

    // MARK: Accessible names

    /// Every field, choice and button of the MySQL and Aurora editors' tabs (SSH's and the proxy's too) has a name of its
    /// own for VoiceOver, SwiftUI's own checkboxes, menus, groups of choices and buttons as well as AppKit's fields, and no
    /// two of a tab share one; an icon menu (Suggested tags) has its name as its label as well as its title, not what its
    /// icon shows. The header's color swatches, shown again on the Advanced tab, are the one setting twice, under the same
    /// names.
    private static func checkMySQLConnectAccessibility(app: AppModel) {
        // SwiftUI makes its accessibility elements once an assistive app asks for them.
        func assistive(_ on: Bool) {
            _ = NSApp.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: NSNumber(value: on), with: "AXEnhancedUserInterface" as NSString)
        }
        assistive(true)
        defer { assistive(false) }
        var unnamed: [String] = [], repeated: [String] = [], misnamed: [String] = [], shown = 0, roles: Set<String> = []
        let swatches = Set(ConnectionColor.allCases.map(\.displayName))
        // What shows the check reaches SwiftUI's own controls, not only AppKit's fields.
        let expected: Set<String> = ["AXTextField", "AXPopUpButton", "AXCheckBox", "AXRadioGroup", "AXButton"]
        for kind in [DatabaseKind.mySQL, .auroraMySQL] {
            let editor = MySQLConnectionEditorState(app: app, draft: MySQLConnectionDraft(kind: kind), isNew: true, environment: [:])
            editor.draft.profile.tlsMode = .verifyIdentity
            editor.draft.clientCertificate = Data("certificate".utf8)
            editor.draft.clientCertificateName = "pug.p12"
            editor.draft.profile.transport = .ssh
            editor.draft.profile.ssh = SSHSettings()
            editor.draft.profile.proxy = ProxySettings()
            editor.draft.parameters = [ParameterRow(key: "charset", value: "utf8mb4"), ParameterRow(key: "pooling", value: "true")]
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: MySQLConnectionEditorView(editor: editor) { _, _ in })
            window.contentView = host
            for tab in editor.tabs {
                editor.tab = tab
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                let fields = accessibleControls(under: host)
                let names = fields.compactMap { name(of: $0) }
                shown += fields.count
                roles.formUnion(fields.compactMap { accessibilityText("accessibilityRole", of: $0) })
                unnamed += fields.filter { name(of: $0) == nil }.map { field -> String in
                    let hint = accessibilityText("accessibilityPlaceholderValue", of: field) ?? accessibilityText("accessibilityHelp", of: field) ?? ""
                    return "\(kind.rawValue) \(tab.rawValue) \(accessibilityText("accessibilityRole", of: field) ?? "") “\(hint)”"
                }
                repeated += Dictionary(grouping: names, by: \.self).filter { $0.value.count > (swatches.contains($0.key) ? 2 : 1) }
                    .map { "\(tab.rawValue): \($0.key)" }
                misnamed += fields.compactMap { menuNameProblem($0) }.map { "\(kind.rawValue) \(tab.rawValue): \($0)" }
            }
            window.contentView = nil
        }
        check("mysql connect: every field, choice and button of the editors has a name of its own for VoiceOver",
              shown > 60 && expected.isSubset(of: roles) && unnamed.isEmpty && repeated.isEmpty && misnamed.isEmpty,
              "\(shown) controls; not reached: \(expected.subtracting(roles).sorted().joined(separator: ", ")); unnamed: \(unnamed.joined(separator: ", ")); "
                + "repeated: \(repeated.joined(separator: ", ")); menus: \(misnamed.joined(separator: ", "))")
    }

    /// The text fields, text boxes, menus, checkboxes, groups of choices, buttons and links VoiceOver finds under an
    /// element, SwiftUI's own (which don't take the protocol) and AppKit's: all but a scroll bar's arrows and pages, which
    /// AppKit leaves unnamed for VoiceOver to call by their roles.
    private static func accessibleControls(under element: Any) -> [Any] {
        let roles: [NSAccessibility.Role] = [.textField, .textArea, .popUpButton, .menuButton, .checkBox, .radioGroup, .button, .link]
        let role = accessibilityText("accessibilityRole", of: element).map(NSAccessibility.Role.init(rawValue:))
        guard role != .scrollBar else { return [] }
        let children = (accessibilityAttribute("accessibilityChildren", of: element) as? [Any]) ?? []
        return (role.map(roles.contains) == true ? [element] : []) + children.flatMap { accessibleControls(under: $0) }
    }

    /// What VoiceOver calls an element, its label or else its title, SwiftUI's own elements' too; nil for one without a
    /// name.
    private static func name(of element: Any) -> String? {
        [accessibilityText("accessibilityLabel", of: element), accessibilityText("accessibilityTitle", of: element)].compactMap { $0 }.first { !$0.isEmpty }
    }

    /// What a MySQL editor says of one other setting, with everything else as it should be; nil when it can be saved.
    private static func mySQLOtherSettingProblem(_ key: String, _ value: String = "x", kind: DatabaseKind = .mySQL, app: AppModel)
        -> (message: String, tab: MySQLConnectionEditorState.Tab)? {
        let editor = MySQLConnectionEditorState(app: app, draft: MySQLConnectionDraft(kind: kind), isNew: true, environment: [:])
        editor.draft.profile.name = "Self-Test Other Settings"
        editor.draft.profile.host = "db.pugshop.example"
        editor.draft.user = "pug"
        editor.draft.parameters = [ParameterRow(key: key, value: value)]
        return editor.validation(connecting: false)
    }
}

/// A secret store that can refuse to be read, as a locked keychain does, or keep a read waiting; what's in it stays.
actor SelfTestSecretStore: SecretStore {
    private let items = MemorySecretStore()
    private var refuses = false
    private var isHolding = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func refuse(_ on: Bool) { refuses = on }

    /// Keeps reads waiting, or lets them go.
    func hold(_ on: Bool) {
        isHolding = on
        guard !on else { return }
        for continuation in waiting { continuation.resume() }
        waiting = []
    }

    /// What it holds for a connection, whether or not it can be read.
    func held(for connection: ConnectionProfile.ID) async -> ConnectionSecrets {
        (try? await items.secrets(for: connection)) ?? ConnectionSecrets()
    }

    func secret(_ kind: SecretKind, for connection: ConnectionProfile.ID) async throws -> Data? {
        if isHolding { await withCheckedContinuation { waiting.append($0) } }
        if refuses { throw DatabaseError.configuration(message: "The self-test’s keychain can’t be read.") }
        return await items.secret(kind, for: connection)
    }

    func setSecret(_ secret: Data?, _ kind: SecretKind, for connection: ConnectionProfile.ID) async throws {
        await items.setSecret(secret, kind, for: connection)
    }

    func deleteSecrets(for connection: ConnectionProfile.ID) async throws {
        await items.deleteSecrets(for: connection)
    }
}

/// A made-up connector that reaches no server and remembers the password each test was given.
private nonisolated final class SelfTestRecordingMySQLConnector: RelationalConnecting {
    private let passwords = OSAllocatedUnfairLock<[String]>(initialState: [])

    var tested: [String] { passwords.withLock { $0 } }

    func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        passwords.withLock { $0.append(secrets.password ?? "") }
        throw DatabaseError.connection(message: "The self-test’s server can’t be reached.")
    }

    func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        throw DatabaseError.connection(message: "The self-test’s server can’t be reached.")
    }
}
#endif
