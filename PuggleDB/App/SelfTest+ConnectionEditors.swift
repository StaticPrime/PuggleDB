#if DEBUG
import AppKit
import PuggleDBKit
import SwiftUI

/// The main self-test's checks of the MongoDB, PostgreSQL, Redis, SQL Server, Snowflake, Amazon Redshift and Amazon
/// DynamoDB connection editors against what MySQL's does (`checkConnectionEditors`, in every run; Redshift's and
/// DynamoDB's when they're checked), with no
/// server: a connection saved without a name, the fields' names for VoiceOver, the sheet's height, a failed Test
/// Connection, and a certificate authority's file that isn't PEM. The editors are drawn in windows that never show. Check
/// names start with "editors: ".
extension SelfTest {
    static func checkConnectionEditors(app: AppModel) async {
        // SwiftUI makes its accessibility elements once an assistive app asks for them: in this app only, until the
        // checks end, as MySQL's editor check does.
        func assistive(_ on: Bool) {
            _ = NSApp.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: NSNumber(value: on), with: "AXEnhancedUserInterface" as NSString)
        }
        assistive(true)
        defer { assistive(false) }
        await checkEditorsSaveWithoutName(app: app)
        await checkEditorsAccessibility(app: app)
        await checkEditorsHeight(app: app)
        await checkEditorsTestFailure(app: app)
        checkEditorsCertificateAuthority(app: app)
        await checkEditorsAttributedNames(app: app)
        await checkSheetsOnSmallestWindow(app: app)
        if checks(.snowflake) { await checkSnowflakeEditors(app: app) }
        if checks(.redshift) {
            await checkRedshiftEditors(app: app)
            await checkRedshiftChooserSheet()
        }
        if checks(.dynamoDB) { await checkDynamoDBEditors(app: app) }
    }

    // MARK: A connection without a name

    /// Each editor saves a connection without a name under its server's, which no other connection has, and shows that
    /// name in the empty field, as MySQL's does: Save isn't dimmed for want of a name.
    private static func checkEditorsSaveWithoutName(app: AppModel) async {
        typealias Made = (canSave: Bool, view: AnyView, save: () async -> SavedConnection?)
        var kinds: [(kind: String, name: String, make: () -> Made)] = [
            ("MongoDB", "db.pugshop.example:27017", {
                let editor = ConnectionEditorState(app: app, draft: ConnectionDraft(library: app.library), isNew: true)
                editor.draft.hosts = [HostRow(host: "db.pugshop.example", port: "")]
                return (editor.canSave, AnyView(ConnectionEditorView(editor: editor) { _, _ in }), { await editor.save() })
            }),
            ("PostgreSQL", "db.pugshop.example/postgres", {
                let editor = PostgresConnectionEditorState(app: app, draft: PostgresConnectionDraft(), isNew: true)
                editor.draft.hosts = [HostRow(host: "db.pugshop.example", port: "")]
                editor.draft.profile.username = "pug"
                return (editor.canSave, AnyView(PostgresConnectionEditorView(editor: editor) { _, _ in }), { await editor.save() })
            }),
            ("Redis", "db.pugshop.example:6379", {
                let editor = RedisConnectionEditorState(app: app, draft: RedisConnectionDraft(), isNew: true)
                editor.draft.hosts = [HostRow(host: "db.pugshop.example", port: "")]
                return (editor.canSave, AnyView(RedisConnectionEditorView(editor: editor) { _, _ in }), { await editor.save() })
            }),
            ("SQL Server", "db.pugshop.example/pugshop", {
                let editor = SQLServerConnectionEditorState(app: app, draft: SQLServerConnectionDraft(kind: .sqlServer), isNew: true)
                editor.draft.profile.host = "db.pugshop.example"
                editor.draft.profile.database = "pugshop"
                editor.draft.user = "pug"
                return (editor.canSave, AnyView(SQLServerConnectionEditorView(editor: editor) { _, _ in }), { await editor.save() })
            }),
            ("Snowflake", "pugshop-main/SHOP", {
                let editor = SnowflakeConnectionEditorState(app: app, draft: SnowflakeConnectionDraft(), isNew: true, connector: SampleSnowflake.connector)
                editor.draft.profile.account = "pugshop-main"
                editor.draft.profile.user = "PUG"
                editor.draft.profile.database = "SHOP"
                return (editor.canSave, AnyView(SnowflakeConnectionEditorView(editor: editor) { _, _ in }), { await editor.save() })
            }),
        ]
        if checks(.redshift) {
            // A cluster's endpoint names the cluster.
            kinds.append(("Amazon Redshift", "examplecluster", {
                let editor = RedshiftConnectionEditorState(app: app, draft: RedshiftConnectionDraft(), isNew: true, environment: [:])
                editor.draft.profile.host = "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com"
                editor.draft.profile.user = "pug"
                return (editor.canSave, AnyView(RedshiftConnectionEditorView(editor: editor) { _, _ in }), { await editor.save() })
            }))
        }
        if checks(.dynamoDB) {
            // A region names the connection.
            kinds.append(("Amazon DynamoDB", "DynamoDB us-west-2", {
                let editor = dynamoDBEditor(app: app)
                editor.draft.profile.region = "us-west-2"
                editor.draft.accessKeyID = "AKIAPUGGLEDBEDITOR01"
                return (editor.canSave, AnyView(DynamoDBConnectionEditorView(editor: editor) { _, _ in }), { await editor.save() })
            }))
        }
        for kind in kinds {
            let first = kind.make(), second = kind.make()
            let screen = SelfTestOffScreen(first.view)
            await screen.settle()
            let shown = screen.read { host in
                editorElements(under: host).first { editorName(of: $0) == "Connection name" }.flatMap { attribute("AXPlaceholderValue", of: $0) as? String }
            }
            screen.close()
            let saved = await first.save(), another = await second.save()
            check("editors: \(kind.kind.hasPrefix("A") ? "an" : "a") \(kind.kind) connection can be saved without a name, and gets its server’s, shown in the empty field, "
                  + "which no other connection has",
                  first.canSave && shown == kind.name && saved?.name == kind.name && another?.name == kind.name + " 2",
                  "can save: \(first.canSave), shown: \(shown ?? "nothing"), saved: \(saved?.name ?? "nothing"), then \(another?.name ?? "nothing")")
            await app.library.delete([saved, another].compactMap { $0?.id })
        }
    }

    // MARK: Accessible names

    /// One way an editor can be set up, and how to show each of its tabs.
    private struct EditorScene {
        let name: String
        let view: AnyView
        let tabs: [(name: String, show: () -> Void)]
    }

    /// Every field, choice and button of the four editors' tabs, in each way of reaching the servers and signing in, has a
    /// name of its own for VoiceOver, SwiftUI's own checkboxes, menus, groups of choices, buttons and links as well as
    /// AppKit's fields, and no two on a tab share one, as in MySQL's editor; an icon menu (Suggested tags) has its name as
    /// its label as well as its title, not what its icon shows. The header's color swatches, shown again on SQL Server's
    /// Advanced tab, are the one setting twice, under the same names.
    private static func checkEditorsAccessibility(app: AppModel) async {
        var kinds = [("MongoDB", mongoScenes(app: app)), ("PostgreSQL", postgresScenes(app: app)), ("Redis", redisScenes(app: app)),
                     ("SQL Server", sqlServerScenes(app: app)), ("Snowflake", snowflakeScenes(app: app))]
        if checks(.redshift) { kinds.append(("Amazon Redshift", redshiftScenes(app: app))) }
        if checks(.dynamoDB) { kinds.append(("Amazon DynamoDB", dynamoDBScenes(app: app))) }
        let swatches = Set(ConnectionColor.allCases.map(\.displayName))
        // What shows the check reaches SwiftUI's own controls, not only AppKit's fields. Snowflake's editor has no link
        // buttons (it has no list to add a server or keyword to).
        let controls: Set<String> = ["AXTextField", "AXPopUpButton", "AXCheckBox", "AXRadioGroup", "AXButton", "AXLink"]
        for (kind, scenes) in kinds {
            let expected = kind == "Snowflake" ? controls.subtracting(["AXLink"]) : controls
            var unnamed: [String] = [], repeated: [String] = [], misnamed: [String] = [], shown = 0, roles: Set<String> = []
            for scene in scenes {
                let screen = SelfTestOffScreen(scene.view)
                for tab in scene.tabs {
                    tab.show()
                    await screen.settle()
                    screen.read { host in
                        let fields = editorControls(under: host)
                        shown += fields.count
                        roles.formUnion(fields.compactMap { role(of: $0) })
                        unnamed += fields.filter { editorName(of: $0) == nil }.map { field -> String in
                            let hint = accessibilityText("accessibilityPlaceholderValue", of: field) ?? accessibilityText("accessibilityHelp", of: field) ?? ""
                            return "\(scene.name) \(tab.name) \(role(of: field) ?? "") “\(hint)”"
                        }
                        repeated += Dictionary(grouping: fields.compactMap { editorName(of: $0) }, by: \.self)
                            .filter { $0.value.count > (swatches.contains($0.key) ? 2 : 1) }
                            .map { "\(scene.name) \(tab.name): \($0.key)" }
                        misnamed += fields.compactMap { menuNameProblem($0) }.map { "\(scene.name) \(tab.name): \($0)" }
                    }
                }
                screen.close()
            }
            check("editors: every field, choice and button of the \(kind) editor has a name of its own for VoiceOver",
                  shown > 40 && expected.isSubset(of: roles) && unnamed.isEmpty && repeated.isEmpty && misnamed.isEmpty,
                  "\(shown) controls; not reached: \(expected.subtracting(roles).sorted().joined(separator: ", ")); unnamed: \(unnamed.joined(separator: ", ")); "
                    + "repeated: \(repeated.joined(separator: ", ")); menus: \(misnamed.joined(separator: ", "))")
        }
    }

    private static func mongoScenes(app: AppModel) -> [EditorScene] {
        func scene(_ name: String, _ setUp: (ConnectionEditorState) -> Void) -> EditorScene {
            let editor = ConnectionEditorState(app: app, draft: ConnectionDraft(library: app.library), isNew: true)
            setUp(editor)
            return EditorScene(name: name, view: AnyView(ConnectionEditorView(editor: editor) { _, _ in }),
                               tabs: ConnectionEditorState.Tab.allCases.map { tab in (tab.rawValue, { editor.tab = tab }) })
        }
        let members = [HostRow(host: "a.pugshop.example", port: ""), HostRow(host: "b.pugshop.example", port: "27018")]
        return [
            scene("standalone, password") { editor in
                editor.draft.profile.auth.mechanism = .automatic
                editor.draft.profile.tls.isEnabled = true
                editor.draft.profile.tls.caCertificate = CACertificate(fileName: "ca.pem", pem: "")
                editor.draft.clientCertificate = Data("certificate".utf8)
                editor.draft.clientCertificateName = "pug.p12"
                editor.draft.profile.transport = .ssh
                editor.draft.profile.ssh = SSHSettings()
                editor.draft.profile.proxy = ProxySettings()
            },
            scene("replica set, Kerberos") { editor in
                editor.draft.serverType = .replicaSet
                editor.draft.hosts = members
                editor.draft.profile.auth.mechanism = .gssapi
            },
            scene("sharded, AWS") { editor in
                editor.draft.serverType = .sharded
                editor.draft.hosts = members
                editor.draft.profile.auth.mechanism = .aws
            },
            scene("seed list, OIDC") { editor in
                editor.draft.serverType = .srv
                editor.draft.profile.auth.mechanism = .oidc
            },
            scene("X.509") { $0.draft.profile.auth.mechanism = .x509 },
            scene("LDAP") { $0.draft.profile.auth.mechanism = .plain },
        ]
    }

    private static func postgresScenes(app: AppModel) -> [EditorScene] {
        func scene(_ name: String, _ setUp: (PostgresConnectionEditorState) -> Void) -> EditorScene {
            let editor = PostgresConnectionEditorState(app: app, draft: PostgresConnectionDraft(), isNew: true)
            setUp(editor)
            return EditorScene(name: name, view: AnyView(PostgresConnectionEditorView(editor: editor) { _, _ in }),
                               tabs: PostgresConnectionEditorState.Tab.allCases.map { tab in (tab.rawValue, { editor.tab = tab }) })
        }
        return [
            scene("one server, password") { editor in
                editor.draft.profile.sslMode = .verifyFull
                editor.draft.profile.tls.caCertificate = CACertificate(fileName: "ca.pem", pem: "")
                editor.draft.clientCertificate = Data("certificate".utf8)
                editor.draft.clientCertificateName = "pug.p12"
                editor.draft.profile.transport = .ssh
                editor.draft.profile.ssh = SSHSettings()
                editor.draft.profile.proxy = ProxySettings()
                editor.draft.parameters = [ParameterRow(key: "keepalives", value: "1"), ParameterRow(key: "sslrootcert", value: "/etc/ca.pem")]
            },
            scene("two servers, Kerberos") { editor in
                editor.draft.hosts = [HostRow(host: "a.pugshop.example", port: ""), HostRow(host: "b.pugshop.example", port: "5433")]
                editor.draft.profile.auth = .kerberos
            },
            scene("AWS IAM") { $0.draft.profile.auth = .awsIAM },
            scene("client certificate") { $0.draft.profile.auth = .clientCertificate },
        ]
    }

    private static func redisScenes(app: AppModel) -> [EditorScene] {
        func scene(_ name: String, _ deployment: RedisDeployment, _ setUp: (RedisConnectionEditorState) -> Void) -> EditorScene {
            let editor = RedisConnectionEditorState(app: app, draft: RedisConnectionDraft(), isNew: true)
            editor.setDeployment(deployment)
            setUp(editor)
            return EditorScene(name: name, view: AnyView(RedisConnectionEditorView(editor: editor) { _, _ in }),
                               tabs: RedisConnectionEditorState.Tab.allCases.map { tab in (tab.rawValue, { editor.tab = tab }) })
        }
        let nodes = [HostRow(host: "a.pugshop.example", port: ""), HostRow(host: "b.pugshop.example", port: "")]
        return [
            scene("standalone, TLS", .standalone) { editor in
                editor.draft.profile.tls.isEnabled = true
                editor.draft.profile.tls.caCertificate = CACertificate(fileName: "ca.pem", pem: "")
                editor.draft.clientCertificate = Data("certificate".utf8)
                editor.draft.clientCertificateName = "pug.p12"
                editor.draft.profile.transport = .ssh
                editor.draft.profile.ssh = SSHSettings()
                editor.draft.profile.proxy = ProxySettings()
            },
            scene("automatic", .automatic) { _ in },
            scene("cluster", .cluster) { $0.draft.hosts = nodes },
            scene("sentinel", .sentinel) { $0.draft.hosts = nodes },
        ]
    }

    private static func sqlServerScenes(app: AppModel) -> [EditorScene] {
        func scene(_ kind: DatabaseKind, _ signIn: SQLServerSignInMethod, _ setUp: (SQLServerConnectionEditorState) -> Void = { _ in }) -> EditorScene {
            let editor = SQLServerConnectionEditorState(app: app, draft: SQLServerConnectionDraft(kind: kind), isNew: true)
            editor.draft.signIn = signIn
            setUp(editor)
            return EditorScene(name: "\(kind.rawValue) \(signIn.rawValue)", view: AnyView(SQLServerConnectionEditorView(editor: editor) { _, _ in }),
                               tabs: SQLServerConnectionEditorState.Tab.allCases.map { tab in (tab.rawValue, { editor.tab = tab }) })
        }
        let first = scene(.sqlServer, .sqlLogin) { editor in
            editor.draft.profile.tls.caCertificate = CACertificate(fileName: "ca.pem", pem: "")
            editor.draft.profile.transport = .ssh
            editor.draft.profile.ssh = SSHSettings()
            editor.draft.profile.proxy = ProxySettings()
            editor.draft.parameters = [ParameterRow(key: "Workstation ID", value: "pug"), ParameterRow(key: "Pooling", value: "true")]
        }
        let pinned = scene(.sqlServer, .windows) { editor in
            editor.draft.profile.serverCertificate = CACertificate(fileName: "server.cer", pem: "")
        }
        return [first, pinned] + SQLServerSignInMethod.allCases.filter { $0 != .sqlLogin && $0 != .windows }.map { scene(.sqlServer, $0) }
            + SQLServerSignInMethod.allCases.map { scene(.azureSQL, $0) }
    }

    /// Each way of signing in to Snowflake, the first through SSH and a proxy, the key pair's with a key chosen.
    private static func snowflakeScenes(app: AppModel) -> [EditorScene] {
        func scene(_ signIn: SnowflakeSignInMethod, _ setUp: (SnowflakeConnectionEditorState) -> Void = { _ in }) -> EditorScene {
            let editor = SnowflakeConnectionEditorState(app: app, draft: SnowflakeConnectionDraft(), isNew: true, connector: SampleSnowflake.connector)
            editor.draft.signIn = signIn
            setUp(editor)
            return EditorScene(name: signIn.rawValue, view: AnyView(SnowflakeConnectionEditorView(editor: editor) { _, _ in }),
                               tabs: SnowflakeConnectionEditorState.Tab.allCases.map { tab in (tab.rawValue, { editor.tab = tab }) })
        }
        let first = scene(.password) { editor in
            editor.draft.profile.transport = .ssh
            editor.draft.profile.ssh = SSHSettings()
            editor.draft.profile.proxy = ProxySettings()
        }
        let keyPair = scene(.keyPair) { editor in
            editor.draft.privateKey = Data("key".utf8)
            editor.draft.keyFileName = "rsa_key.p8"
        }
        return [first, keyPair] + SnowflakeSignInMethod.allCases.filter { $0 != .password && $0 != .keyPair }.map { scene($0) }
    }

    /// Each way of signing in to Amazon Redshift, each kind of single sign-on and each source of a token; the first
    /// through SSH and a proxy with a certificate authority and other settings; each source of AWS keys; a Serverless
    /// workgroup.
    private static func redshiftScenes(app: AppModel) -> [EditorScene] {
        // The environment's AWS keys, made up, so the AWS tab offers them; a folder of its own, never given.
        let environment = ["AWS_ACCESS_KEY_ID": "AKIAPUGGLEDBEDITOR01", "AWS_SECRET_ACCESS_KEY": "PuggleDBEditorTestSecretAccessKey000001"]
        let folder = RedshiftConnectionAWSFolder(defaults: DebugLaunchOptions.sampleDefaults)
        func scene(_ name: String, _ setUp: (RedshiftConnectionEditorState) -> Void) -> EditorScene {
            let editor = RedshiftConnectionEditorState(app: app, draft: RedshiftConnectionDraft(), isNew: true, environment: environment, awsFolder: folder)
            setUp(editor)
            return EditorScene(name: name, view: AnyView(RedshiftConnectionEditorView(editor: editor) { _, _ in }),
                               tabs: RedshiftConnectionEditorState.Tab.allCases.map { tab in (tab.rawValue, { editor.tab = tab }) })
        }
        return [
            scene("password, an access key") { editor in
                editor.draft.profile.tls.caCertificate = CACertificate(fileName: "ca.pem", pem: "")
                editor.draft.profile.transport = .ssh
                editor.draft.profile.ssh = SSHSettings()
                editor.draft.profile.proxy = ProxySettings()
                editor.draft.parameters = [ParameterRow(key: "datestyle", value: "ISO"), ParameterRow(key: "search_path", value: "sales")]
                editor.draft.awsKeys = .accessKey
            },
            scene("AWS Secrets Manager, the environment's keys") { editor in
                editor.draft.signIn = .secretsManager
                editor.draft.awsKeys = .environment
            },
            scene("IAM, an AWS profile") { editor in
                editor.draft.signIn = .iam
                editor.draft.awsKeys = .profile
            },
            scene("SAML") { editor in
                editor.draft.signIn = .browserSSO
                editor.draft.sso.kind = .saml
            },
            scene("OpenID Connect") { editor in
                editor.draft.signIn = .browserSSO
                editor.draft.sso.kind = .oidc
            },
            scene("IAM Identity Center") { editor in
                editor.draft.signIn = .browserSSO
                editor.draft.sso.kind = .identityCenter
            },
            scene("Microsoft Entra ID") { editor in
                editor.draft.signIn = .identityProviderToken
                editor.draft.token.source = .browser
            },
            scene("a pasted token, Serverless") { editor in
                editor.draft.signIn = .identityProviderToken
                editor.draft.token.source = .pasted
                editor.draft.profile.deployment = .serverless
            },
        ]
    }

    /// Each place Amazon DynamoDB's requests go and each source of AWS keys; the first through SSH and a proxy with a
    /// certificate authority, an IAM role and other settings.
    private static func dynamoDBScenes(app: AppModel) -> [EditorScene] {
        func scene(_ name: String, _ setUp: (DynamoDBConnectionEditorState) -> Void) -> EditorScene {
            let editor = dynamoDBEditor(app: app)
            setUp(editor)
            return EditorScene(name: name, view: AnyView(DynamoDBConnectionEditorView(editor: editor) { _, _ in }),
                               tabs: DynamoDBConnectionEditorState.Tab.allCases.map { tab in (tab.rawValue, { editor.tab = tab }) })
        }
        return [
            scene("a Region, an access key, a role") { editor in
                editor.draft.profile.region = "us-west-2"
                editor.draft.profile.tls.caCertificate = CACertificate(fileName: "ca.pem", pem: "")
                editor.draft.profile.transport = .ssh
                editor.draft.profile.ssh = SSHSettings()
                editor.draft.profile.proxy = ProxySettings()
                editor.draft.parameters = [ParameterRow(key: "retry_mode", value: "adaptive"), ParameterRow(key: "user_agent", value: "pug")]
                editor.draft.takesRole = true
            },
            scene("DynamoDB local, the placeholder key") { editor in editor.deployment.wrappedValue = .local },
            scene("a custom endpoint, the environment's keys") { editor in
                editor.draft.profile.deployment = .customEndpoint
                editor.draft.keys = .environment
            },
            scene("a DAX cluster, an AWS profile") { editor in
                editor.draft.profile.deployment = .dax
                editor.draft.keys = .profile
            },
            scene("IAM Identity Center") { $0.draft.keys = .identityCenter },
            scene("SAML") { $0.draft.keys = .saml },
            scene("OpenID Connect") { $0.draft.keys = .webIdentity },
        ]
    }

    // MARK: The sheet's height

    /// No editor's sheet is taller than MySQL's at its tallest: a long tab scrolls instead, so Save and Test Connection
    /// stay on a small display.
    private static func checkEditorsHeight(app: AppModel) async {
        let rows = (1...16).map { ParameterRow(key: "setting\($0)", value: "\($0)") }
        func tallest(_ view: AnyView, tabs: [() -> Void]) async -> CGFloat {
            let screen = SelfTestOffScreen(view)
            var heights: [CGFloat] = []
            for show in tabs {
                show()
                await screen.settle()
                heights.append(screen.read { $0.fittingSize.height })
            }
            screen.close()
            return heights.max() ?? 0
        }
        let mySQL = MySQLConnectionEditorState(app: app, draft: MySQLConnectionDraft(kind: .mySQL), isNew: true, environment: [:])
        mySQL.draft.parameters = rows
        let reference = await tallest(AnyView(MySQLConnectionEditorView(editor: mySQL) { _, _ in }), tabs: mySQL.tabs.map { tab in { mySQL.tab = tab } })

        let mongo = ConnectionEditorState(app: app, draft: ConnectionDraft(library: app.library), isNew: true)
        mongo.draft.serverType = .replicaSet
        mongo.draft.hosts = (1...16).map { HostRow(host: "member\($0).pugshop.example", port: "") }
        let postgres = PostgresConnectionEditorState(app: app, draft: PostgresConnectionDraft(), isNew: true)
        postgres.draft.parameters = rows
        let redis = RedisConnectionEditorState(app: app, draft: RedisConnectionDraft(), isNew: true)
        redis.setDeployment(.cluster)
        redis.draft.hosts = (1...16).map { HostRow(host: "node\($0).pugshop.example", port: "") }
        let sqlServer = SQLServerConnectionEditorState(app: app, draft: SQLServerConnectionDraft(kind: .sqlServer), isNew: true)
        sqlServer.draft.parameters = rows
        let snowflake = SnowflakeConnectionEditorState(app: app, draft: SnowflakeConnectionDraft(), isNew: true, connector: SampleSnowflake.connector)
        snowflake.draft.signIn = .externalOAuth
        snowflake.draft.profile.transport = .ssh
        snowflake.draft.profile.ssh = SSHSettings()
        snowflake.draft.profile.proxy = ProxySettings()
        var heights: [(String, CGFloat)] = [
            ("MongoDB", await tallest(AnyView(ConnectionEditorView(editor: mongo) { _, _ in }), tabs: ConnectionEditorState.Tab.allCases.map { tab in { mongo.tab = tab } })),
            ("PostgreSQL", await tallest(AnyView(PostgresConnectionEditorView(editor: postgres) { _, _ in }),
                                         tabs: PostgresConnectionEditorState.Tab.allCases.map { tab in { postgres.tab = tab } })),
            ("Redis", await tallest(AnyView(RedisConnectionEditorView(editor: redis) { _, _ in }), tabs: RedisConnectionEditorState.Tab.allCases.map { tab in { redis.tab = tab } })),
            ("SQL Server", await tallest(AnyView(SQLServerConnectionEditorView(editor: sqlServer) { _, _ in }),
                                         tabs: SQLServerConnectionEditorState.Tab.allCases.map { tab in { sqlServer.tab = tab } })),
            ("Snowflake", await tallest(AnyView(SnowflakeConnectionEditorView(editor: snowflake) { _, _ in }),
                                        tabs: SnowflakeConnectionEditorState.Tab.allCases.map { tab in { snowflake.tab = tab } })),
        ]
        if checks(.redshift) {
            // OpenID Connect's fields, the longest sign-in, through SSH and a proxy, with many other settings.
            let redshift = RedshiftConnectionEditorState(app: app, draft: RedshiftConnectionDraft(), isNew: true, environment: [:])
            redshift.draft.signIn = .browserSSO
            redshift.draft.sso.kind = .oidc
            redshift.draft.awsKeys = .accessKey
            redshift.draft.profile.transport = .ssh
            redshift.draft.profile.ssh = SSHSettings()
            redshift.draft.profile.proxy = ProxySettings()
            redshift.draft.parameters = rows
            heights.append(("Amazon Redshift", await tallest(AnyView(RedshiftConnectionEditorView(editor: redshift) { _, _ in }),
                                                             tabs: RedshiftConnectionEditorState.Tab.allCases.map { tab in { redshift.tab = tab } })))
        }
        if checks(.dynamoDB) {
            // OpenID Connect's fields, the longest source, with a role, through SSH and a proxy, with many other settings.
            let dynamoDB = dynamoDBEditor(app: app)
            dynamoDB.draft.keys = .webIdentity
            dynamoDB.draft.takesRole = true
            dynamoDB.draft.profile.transport = .ssh
            dynamoDB.draft.profile.ssh = SSHSettings()
            dynamoDB.draft.profile.proxy = ProxySettings()
            dynamoDB.draft.parameters = rows
            heights.append(("Amazon DynamoDB", await tallest(AnyView(DynamoDBConnectionEditorView(editor: dynamoDB) { _, _ in }),
                                                             tabs: DynamoDBConnectionEditorState.Tab.allCases.map { tab in { dynamoDB.tab = tab } })))
        }
        for (kind, height) in heights {
            // Within two points: a sheet's height can come out a point apart from one run to the next.
            check("editors: the \(kind) editor’s long tabs scroll within a sheet no taller than MySQL’s", reference > 500 && height <= reference + 2,
                  "\(kind) \(height) pt, MySQL \(reference) pt")
        }
    }

    // MARK: Test Connection

    /// A failed Test Connection says its sentence once, under the steps, and when nothing took the connection at the
    /// server's port, what to check; another failure gets no such advice.
    private static func checkEditorsTestFailure(app: AppModel) async {
        func said(_ view: AnyView) async -> [String] {
            let screen = SelfTestOffScreen(view)
            await screen.settle()
            defer { screen.close() }
            return screen.read { host in
                editorElements(under: host).filter { role(of: $0) == "AXStaticText" }
                    .compactMap { (attribute("AXValue", of: $0) as? String) ?? editorName(of: $0) }
            }
        }
        func failed(_ failure: String) -> [ConnectionTestStep] {
            [ConnectionTestStep(kind: .tunneling, outcome: .skipped, detail: "Not needed."), ConnectionTestStep(kind: .connecting, outcome: .failed, detail: failure)]
        }
        let place = "db.pugshop.example"
        let kinds: [(kind: String, port: Int, texts: (String) async -> [String])] = [
            ("MongoDB", 27017, { failure in
                let editor = ConnectionEditorState(app: app, draft: ConnectionDraft(library: app.library), isNew: true)
                editor.draft.hosts = [HostRow(host: place, port: "")]
                (editor.testSteps, editor.testFailure) = (failed(failure), failure)
                return await said(AnyView(TestConnectionView(editor: editor)))
            }),
            ("PostgreSQL", 5432, { failure in
                let editor = PostgresConnectionEditorState(app: app, draft: PostgresConnectionDraft(), isNew: true)
                editor.draft.hosts = [HostRow(host: place, port: "")]
                (editor.testSteps, editor.testFailure) = (failed(failure), failure)
                return await said(AnyView(PostgresTestConnectionView(editor: editor)))
            }),
            ("Redis", 6379, { failure in
                let editor = RedisConnectionEditorState(app: app, draft: RedisConnectionDraft(), isNew: true)
                editor.draft.hosts = [HostRow(host: place, port: "")]
                (editor.testSteps, editor.testFailure) = (failed(failure), failure)
                return await said(AnyView(RedisTestConnectionView(editor: editor)))
            }),
            ("SQL Server", 1433, { failure in
                let editor = SQLServerConnectionEditorState(app: app, draft: SQLServerConnectionDraft(kind: .sqlServer), isNew: true)
                editor.draft.profile.host = place
                (editor.testSteps, editor.testFailure) = (failed(failure), failure)
                return await said(AnyView(SQLServerTestConnectionView(editor: editor)))
            }),
        ]
        for kind in kinds {
            let refused = "Couldn’t reach \(place):\(kind.port): connection refused."
            let timedOut = "Couldn’t reach \(place):\(kind.port): the connection timed out."
            let texts = await kind.texts(refused), other = await kind.texts(timedOut)
            let advice = texts.filter { $0.hasPrefix("Nothing takes connections there.") }
            check("editors: a \(kind.kind) Test Connection that failed says so once, and what to check when nothing took the connection",
                  texts.filter { $0 == refused }.count == 1 && advice.count == 1 && other.filter { $0 == timedOut }.count == 1
                      && !other.contains { $0.hasPrefix("Nothing takes connections there.") },
                  texts.joined(separator: " | ") + " || " + other.joined(separator: " | "))
        }
        // Snowflake's: a host of its own (a private link's, a local stand-in's) is the only place a connection is refused.
        let snowflake = SnowflakeConnectionEditorState(app: app, draft: SnowflakeConnectionDraft(), isNew: true, connector: SampleSnowflake.connector)
        snowflake.draft.profile.account = "pugshop-main"
        snowflake.draft.profile.host = place
        let refused = "Couldn’t reach \(place):443: connection refused."
        (snowflake.testSteps, snowflake.testFailure) = (failed(refused), refused)
        let texts = await said(AnyView(SnowflakeTestConnectionView(editor: snowflake)))
        check("editors: a Snowflake Test Connection that failed says so once, under its steps, and what to check when nothing took the connection",
              texts.filter { $0 == refused }.count == 1 && texts.filter { $0.hasPrefix("Nothing takes connections there.") }.count == 1,
              texts.joined(separator: " | "))
        // Amazon Redshift's: refused at the endpoint, or nothing answering there, in its connector's words, which go on
        // with what can keep a cluster from connections.
        if checks(.redshift) {
            let redshift = RedshiftConnectionEditorState(app: app, draft: RedshiftConnectionDraft(), isNew: true, environment: [:])
            redshift.draft.profile.host = place
            let paused = "A paused cluster takes no connections until it’s resumed, and one that takes connections only from its VPC needs an SSH tunnel or a VPN."
            let refusedThere = "Couldn’t reach \(place):5439: connection refused. " + paused
            let timedOut = "Couldn’t reach \(place):5439 within 30 seconds: the server didn’t answer. " + paused
            (redshift.testSteps, redshift.testFailure) = (failed(refusedThere), refusedThere)
            let refusedTexts = await said(AnyView(RedshiftTestConnectionView(editor: redshift)))
            (redshift.testSteps, redshift.testFailure) = (failed(timedOut), timedOut)
            let timedOutTexts = await said(AnyView(RedshiftTestConnectionView(editor: redshift)))
            check("editors: an Amazon Redshift Test Connection that failed says so once, under its steps, and what to check when nothing took the connection or answered",
                  refusedTexts.filter { $0 == refusedThere }.count == 1 && refusedTexts.filter { $0.hasPrefix("Nothing takes connections there.") }.count == 1
                      && timedOutTexts.filter { $0 == timedOut }.count == 1 && timedOutTexts.filter { $0.hasPrefix("Nothing answered there.") }.count == 1,
                  refusedTexts.joined(separator: " | ") + " || " + timedOutTexts.joined(separator: " | "))
        }
        // Amazon DynamoDB's: DynamoDB local out of reach, in its connector's words, with what to check, said once.
        if checks(.dynamoDB) {
            let dynamoDB = dynamoDBEditor(app: app)
            dynamoDB.deployment.wrappedValue = .local
            let unreachable = "PuggleDB couldn’t reach Amazon DynamoDB at localhost:8000: Could not connect to the server."
            (dynamoDB.testSteps, dynamoDB.testFailure) = (failed(unreachable), unreachable)
            let texts = await said(AnyView(DynamoDBTestConnectionView(editor: dynamoDB)))
            check("editors: an Amazon DynamoDB Test Connection that failed to reach DynamoDB local says so once, under its steps, and what to check",
                  texts.filter { $0 == unreachable }.count == 1 && texts.filter { $0.hasPrefix("Check that DynamoDB local is running") }.count == 1,
                  texts.joined(separator: " | "))
            dynamoDB.close()
        }
    }

    // MARK: Amazon Redshift's Choose Cluster…

    /// Amazon Redshift's Choose Cluster… sheet, drawn on made-up lists (`SampleRedshiftChooser`) whose workgroups AWS
    /// refused, with the paused cluster chosen: both lists' headings, the refusal naming the action to allow, the paused
    /// cluster's state, and a name for each button.
    private static func checkRedshiftChooserSheet() async {
        let region = SampleRedshiftChooser.region
        let refused = AWSServiceError(code: "AccessDeniedException", message: "User: arn:aws:iam::123456789012:user/pug is not authorized to perform: "
                                          + "\(RedshiftAWSDirectory.workgroupsAction) on resource: *",
                                      status: 400, action: RedshiftAWSDirectory.workgroupsAction, region: region)
        let context = RedshiftSignInContext(profile: RedshiftProfile(name: "Self-Test Choose Cluster", region: region), secrets: ConnectionSecrets())
        let model = RedshiftConnectionClusterChooserModel(context: context) { _ in
            RedshiftAWSDirectory(region: region, clusters: SampleRedshiftChooser.clusters, workgroupsFailure: refused)
        }
        model.load()
        _ = await waitFor(5) { model.state != .loading }
        model.selectedClusterID = "pugshop-archive"
        let screen = SelfTestOffScreen(AnyView(RedshiftConnectionClusterChooserView(model: model) { _ in }))
        await screen.settle()
        // SwiftUI's own texts as well as AppKit's: the headings and notes are SwiftUI's, the refusal (selectable) AppKit's.
        let (texts, buttons) = screen.read { host in
            (accessibleElements(under: host).filter { role(of: $0) == "AXStaticText" }.compactMap { element in
                ["accessibilityValue", "accessibilityLabel", "accessibilityTitle"].lazy.compactMap { accessibilityText($0, of: element) }.first { !$0.isEmpty }
             },
             editorControls(under: host).filter { role(of: $0) == "AXButton" }.map { editorName(of: $0) ?? "" })
        }
        screen.close()
        model.stop()
        check("editors: the Amazon Redshift Choose Cluster… sheet shows both lists, the workgroups AWS refused with the action to allow, a paused cluster’s state, "
                  + "and names each button",
              texts.contains("Provisioned clusters") && texts.contains("Serverless workgroups") && texts.contains("Not listed.")
                  && texts.contains { $0.contains("allowed to call redshift-serverless:ListWorkgroups") } && texts.contains { $0.contains("“pugshop-archive” is paused") }
                  && ["Refresh", "Cancel", "Use This Cluster"].allSatisfy(buttons.contains) && !buttons.contains(""),
              texts.joined(separator: " | ") + " || " + buttons.joined(separator: ", "))
    }

    // MARK: A certificate authority that isn't PEM

    /// Choosing a certificate authority's file that isn't PEM (with the TLS tab's Choose…) says why nothing was chosen,
    /// as MySQL's editor does, and a PEM file chosen next takes its place and clears that.
    private static func checkEditorsCertificateAuthority(app: AppModel) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("puggledb-editors-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            CertificateChooser.selfTestFile = nil
            try? FileManager.default.removeItem(at: folder)
        }
        let der = folder.appendingPathComponent("ca.der"), pem = folder.appendingPathComponent("ca.pem")
        try? Data([0x30, 0x82, 0x01, 0x0A, 0xFF]).write(to: der)
        try? Data("-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n".utf8).write(to: pem)
        let earlier = CACertificate(fileName: "earlier.pem", pem: "-----BEGIN CERTIFICATE-----\n")
        let mongo = ConnectionEditorState(app: app, draft: ConnectionDraft(library: app.library), isNew: true)
        mongo.draft.profile.tls.isEnabled = true
        mongo.draft.profile.tls.caCertificate = earlier
        let postgres = PostgresConnectionEditorState(app: app, draft: PostgresConnectionDraft(), isNew: true)
        postgres.draft.profile.sslMode = .verifyFull
        postgres.draft.profile.tls.caCertificate = earlier
        let redis = RedisConnectionEditorState(app: app, draft: RedisConnectionDraft(), isNew: true)
        redis.draft.profile.tls.isEnabled = true
        redis.draft.profile.tls.caCertificate = earlier
        let sqlServer = SQLServerConnectionEditorState(app: app, draft: SQLServerConnectionDraft(kind: .sqlServer), isNew: true)
        sqlServer.draft.profile.tls.caCertificate = earlier
        // What the TLS tab's Choose… does, with the open panel's choice made beforehand.
        var kinds: [(kind: String, choose: () -> Void, read: () -> (problem: String?, ca: String?))] = [
            ("MongoDB", { TLSTab(editor: mongo).chooseCA() }, { (mongo.problem, mongo.draft.profile.tls.caCertificate?.fileName) }),
            ("PostgreSQL", { PostgresTLSTab(editor: postgres).chooseCA() }, { (postgres.problem, postgres.draft.profile.tls.caCertificate?.fileName) }),
            ("Redis", { RedisTLSTab(editor: redis).chooseCA() }, { (redis.problem, redis.draft.profile.tls.caCertificate?.fileName) }),
            ("SQL Server", { SQLServerEncryptionTab(editor: sqlServer).chooseAuthority() },
             { (sqlServer.problem, sqlServer.draft.profile.tls.caCertificate?.fileName) }),
        ]
        if checks(.redshift) {
            let redshift = RedshiftConnectionEditorState(app: app, draft: RedshiftConnectionDraft(), isNew: true, environment: [:])
            redshift.draft.profile.tls.caCertificate = earlier
            kinds.append(("Amazon Redshift", { RedshiftTLSTab(editor: redshift).chooseCA() },
                          { (redshift.problem, redshift.draft.profile.tls.caCertificate?.fileName) }))
        }
        for kind in kinds {
            CertificateChooser.selfTestFile = der
            kind.choose()
            let refused = kind.read()
            CertificateChooser.selfTestFile = pem
            kind.choose()
            let taken = kind.read()
            check("editors: the \(kind.kind) editor refuses a certificate authority’s file that isn’t PEM, saying so, and takes a PEM one",
                  refused.problem == CertificateChooser.notACertificateAuthority(der) && refused.ca == "earlier.pem" && taken.problem == nil && taken.ca == "ca.pem",
                  "\(refused.problem ?? "nothing said") (\(refused.ca ?? "none")), then \(taken.problem ?? "nothing said") (\(taken.ca ?? "none"))")
        }
    }

    // MARK: The smallest window

    /// One of the editors on the Connection Manager, with how to show each of its tabs and the sheets it opens.
    private struct ShownEditor {
        let kind: String
        let page: ConnectionManagerState.Page
        let tabs: [(name: String, show: () -> Void)]
        /// Shows or hides Test Connection's sheet, with its steps.
        let test: (Bool) -> Void
        /// Shows or hides the connection string sheet, for the editors that keep it in their state.
        var string: ((Bool) -> Void)?
    }

    /// On a database window at its smallest, the Connection Manager and all it shows keep to the window with the margins
    /// beside and under them, their buttons in the sheet above its bottom padding: the list (its toolbar too), New
    /// Connection's kinds and each kind's paste page, every kind's editor on each of its tabs, and the sheets that open
    /// over them (Test Connection, with what it adds under its steps and SQL Server's and MySQL's Change Password and
    /// Microsoft Entra ID's sign-in sheets over it, the connection string, Aurora's cluster chooser). It follows the
    /// window as the window is made smaller (the Change Password sheets too, opened on the window as it was), and keeps
    /// to a window that's small when it opens. On the way, what VoiceOver finds on the list (with both of the library's
    /// warnings, their icons hidden) and on the Change Password sheets: each control named, the sheets' windows titled;
    /// and the titles of Microsoft Entra ID's sign-in sheets. Shown over a second MongoDB window, closed after.
    private static func checkSheetsOnSmallestWindow(app: AppModel) async {
        ConnectionManager.closeIfOpen()
        _ = await waitFor { NSApp.windows.allSatisfy { $0.attachedSheet == nil } }
        let source = app.frontmostWindow
        guard let window = app.openWindow(.mongoDB, from: source?.window).window else {
            check("editors: a window opens to show the Connection Manager over", false)
            return
        }
        /// What's wrong with where `sheet` sits once it has settled: its bottom under the window's margin, a side past the
        /// window's margin beside it, or one of the controls named (by its name, title or a field's placeholder)
        /// missing, outside it, or nearer its bottom than `padding`; nil when nothing is.
        func misfit(_ sheet: NSWindow?, _ buttons: [String], padding: CGFloat) async -> String? {
            guard let sheet else { return "no sheet" }
            // A sheet takes its new height a moment after what it shows changes: wait until it has kept one for 200 ms.
            try? await Task.sleep(for: .milliseconds(150))
            var last = sheet.frame, still = 0, polls = 0
            while still < 8 && polls < 120 {
                try? await Task.sleep(for: .milliseconds(25))
                sheet.contentView?.layoutSubtreeIfNeeded()
                still = sheet.frame == last ? still + 1 : 0
                last = sheet.frame
                polls += 1
            }
            let frame = sheet.frame, margin = window.frame.minY + ConnectionManager.marginBelow
            var problems = frame.minY < margin - 1 ? ["its bottom at \(Int(frame.minY)), under \(Int(margin))"] : []
            let left = window.frame.minX + ConnectionManager.marginBeside, right = window.frame.maxX - ConnectionManager.marginBeside
            if frame.minX < left - 1 || frame.maxX > right + 1 {
                problems.append("its sides at \(Int(frame.minX))–\(Int(frame.maxX)), past \(Int(left))–\(Int(right))")
            }
            let elements = sheet.contentView.map { accessibleElements(under: $0) } ?? []
            for name in buttons {
                let button = elements.first { element in
                    ["AXButton", "AXMenuButton", "AXCheckBox", "AXTextField"].contains(accessibilityText("accessibilityRole", of: element) ?? "")
                        && ["accessibilityLabel", "accessibilityTitle", "accessibilityPlaceholderValue"].map { accessibilityText($0, of: element) }.contains(name)
                }
                guard let place = (button.flatMap({ accessibilityAttribute("accessibilityFrame", of: $0) }) as? NSValue)?.rectValue else {
                    problems.append("no \(name)")
                    continue
                }
                if place.minY < frame.minY + padding - 1.5 || place.maxY > frame.maxY + 1 || place.minX < frame.minX - 1 || place.maxX > frame.maxX + 1 {
                    problems.append("\(name) at \(Int(place.minY))–\(Int(place.maxY)) in \(Int(frame.minY))–\(Int(frame.maxY))")
                }
            }
            return problems.isEmpty ? nil : problems.joined(separator: ", ")
        }
        /// The controls VoiceOver finds on the Connection Manager's list, its connections' rows aside.
        func listControls(_ sheet: NSWindow?) -> [Any] {
            sheet?.contentView.map { editorControls(under: $0, skipping: ["AXOutline", "AXTable", "AXList"]) } ?? []
        }
        /// What VoiceOver reads for each image on the Connection Manager's list, its connections' rows aside.
        func listImages(_ sheet: NSWindow?) -> [String] {
            func images(under element: Any) -> [String] {
                let kind = role(of: element)
                guard !["AXOutline", "AXTable", "AXList", "AXScrollBar"].contains(kind ?? "") else { return [] }
                let children = (accessibilityAttribute("accessibilityChildren", of: element) as? [Any]) ?? []
                return (kind == "AXImage" ? [editorName(of: element) ?? "no name"] : []) + children.flatMap { images(under: $0) }
            }
            return sheet?.contentView.map { images(under: $0) } ?? []
        }
        /// What VoiceOver would find wrong on the Connection Manager's list, its connections' rows aside, with both of the
        /// library's warnings showing: a control without a name of its own (a field's placeholder isn't one) or two alike
        /// (the warnings' OKs), or an icon menu without its name as both its label and its title.
        func listNameProblems(_ sheet: NSWindow?) -> [String] {
            guard sheet?.contentView != nil else { return ["no Connection Manager"] }
            let controls = listControls(sheet)
            let names = controls.compactMap { editorName(of: $0) }
            var problems = controls.filter { editorName(of: $0) == nil }.map { control -> String in
                let placeholder = accessibilityText("accessibilityPlaceholderValue", of: control).map { ", only its placeholder “\($0)”" } ?? ""
                return "a \(role(of: control) ?? "control") without a name\(placeholder)"
            }
            problems += Dictionary(grouping: names, by: \.self).filter { $0.value.count > 1 }.map { "two called \($0.key)" }
            problems += controls.compactMap { menuNameProblem($0) }
            problems += ["Filter connections", "Filter by tag", "Import or export Redis connections", "Close the warning about reading your connections",
                         "Close the warning about saving your connections"].filter { !names.contains($0) }.map { "nothing called \($0)" }
            return problems
        }
        /// What VoiceOver would find wrong with a Change Password sheet: its window not titled New Password, a control
        /// without a name of its own or two alike, or no field called by the new password's names.
        func passwordSheetProblems(_ sheet: NSWindow?) -> [String] {
            guard let sheet, let view = sheet.contentView else { return ["no sheet"] }
            let controls = editorControls(under: view)
            let names = controls.compactMap { editorName(of: $0) }
            var problems = sheet.title == "New Password" ? [] : ["its window titled “\(sheet.title)”"]
            problems += controls.filter { editorName(of: $0) == nil }.map { "a \(role(of: $0) ?? "control") without a name" }
            problems += Dictionary(grouping: names, by: \.self).filter { $0.value.count > 1 }.map { "two called \($0.key)" }
            problems += ["New password", "Confirm the new password"].filter { !names.contains($0) }.map { "no field called \($0)" }
            return problems
        }

        let rows = (1...16).map { ParameterRow(key: "setting\($0)", value: "\($0)") }
        let hosts = (1...16).map { HostRow(host: "member\($0).pugshop.example", port: "") }
        let sentence = "That isn’t a setting PuggleDB knows. Remove it on the Advanced tab, or check how it’s spelled, then try again."
        let failure = "Couldn’t reach db.pugshop.example:5432: connection refused."
        let kinds: [ConnectionTestStep.Kind] = [.tunneling, .resolving, .connecting, .authenticating, .discovering, .serverVersion, .listingDatabases,
                                                .awsCredentials, .awsSecret, .iamToken]
        let steps = kinds.map { kind in
            ConnectionTestStep(kind: kind, outcome: kind == .iamToken ? .failed : .succeeded,
                               detail: kind == .iamToken ? failure : "Done through bastion.pugshop.example, by way of the proxy at proxy.pugshop.example:1080, with TLS 1.3.")
        }
        var editors: [ShownEditor] = []
        let mongo = ConnectionEditorState(app: app, draft: ConnectionDraft(library: app.library), isNew: true)
        mongo.draft.serverType = .replicaSet
        mongo.draft.hosts = hosts
        mongo.problem = sentence
        editors.append(ShownEditor(kind: "MongoDB", page: .editor(mongo), tabs: ConnectionEditorState.Tab.allCases.map { tab in (tab.rawValue, { mongo.tab = tab }) },
                                   test: { (mongo.testSteps, mongo.testFailure, mongo.showsTest) = (steps, failure, $0) }))
        let postgres = PostgresConnectionEditorState(app: app, draft: PostgresConnectionDraft(), isNew: true)
        postgres.draft.parameters = rows
        postgres.problem = sentence
        editors.append(ShownEditor(kind: "PostgreSQL", page: .postgresEditor(postgres),
                                   tabs: PostgresConnectionEditorState.Tab.allCases.map { tab in (tab.rawValue, { postgres.tab = tab }) },
                                   test: { (postgres.testSteps, postgres.testFailure, postgres.showsTest) = (steps, failure, $0) }))
        let redis = RedisConnectionEditorState(app: app, draft: RedisConnectionDraft(), isNew: true)
        redis.setDeployment(.cluster)
        redis.draft.hosts = hosts
        redis.problem = sentence
        editors.append(ShownEditor(kind: "Redis", page: .redisEditor(redis), tabs: RedisConnectionEditorState.Tab.allCases.map { tab in (tab.rawValue, { redis.tab = tab }) },
                                   test: { (redis.testSteps, redis.testFailure, redis.showsTest) = (steps, failure, $0) }))
        var sqlServer: SQLServerConnectionEditorState?
        for (kind, name) in [(DatabaseKind.sqlServer, "SQL Server"), (.azureSQL, "Azure SQL Database")] {
            let editor = SQLServerConnectionEditorState(app: app, draft: SQLServerConnectionDraft(kind: kind), isNew: true)
            editor.draft.parameters = rows
            editor.problem = sentence
            if kind == .sqlServer { sqlServer = editor }
            editors.append(ShownEditor(kind: name, page: .sqlServerEditor(editor),
                                       tabs: SQLServerConnectionEditorState.Tab.allCases.map { tab in (tab.rawValue, { editor.tab = tab }) },
                                       test: { (editor.testSteps, editor.testFailure, editor.showsTest) = (steps, failure, $0) },
                                       string: { editor.showsConnectionString = $0 }))
        }
        var mySQL: MySQLConnectionEditorState?, aurora: MySQLConnectionEditorState?
        for (kind, name) in [(DatabaseKind.mySQL, "MySQL"), (.auroraMySQL, "Aurora MySQL")] {
            let editor = MySQLConnectionEditorState(app: app, draft: MySQLConnectionDraft(kind: kind), isNew: true, environment: [:])
            editor.draft.parameters = rows
            editor.problem = sentence
            if kind == .mySQL { mySQL = editor } else { aurora = editor }
            editors.append(ShownEditor(kind: name, page: .mySQLEditor(editor), tabs: editor.tabs.map { tab in (tab.rawValue, { editor.tab = tab }) },
                                       test: { (editor.testSteps, editor.testFailure, editor.showsTest) = (steps, failure, $0) },
                                       string: { editor.showsConnectionString = $0 }))
        }

        let snowflake = SnowflakeConnectionEditorState(app: app, draft: SnowflakeConnectionDraft(), isNew: true, connector: SampleSnowflake.connector)
        snowflake.draft.signIn = .externalOAuth
        snowflake.draft.profile.transport = .ssh
        snowflake.draft.profile.ssh = SSHSettings()
        snowflake.draft.profile.proxy = ProxySettings()
        snowflake.problem = sentence
        editors.append(ShownEditor(kind: "Snowflake", page: .snowflakeEditor(snowflake),
                                   tabs: SnowflakeConnectionEditorState.Tab.allCases.map { tab in (tab.rawValue, { snowflake.tab = tab }) },
                                   test: { (snowflake.testSteps, snowflake.testFailure, snowflake.showsTest) = (steps, failure, $0) },
                                   string: { snowflake.showsConnectionString = $0 }))
        if checks(.redshift) {
            let redshift = RedshiftConnectionEditorState(app: app, draft: RedshiftConnectionDraft(), isNew: true, environment: [:])
            redshift.draft.signIn = .browserSSO
            redshift.draft.sso.kind = .oidc
            redshift.draft.awsKeys = .accessKey
            redshift.draft.profile.transport = .ssh
            redshift.draft.profile.ssh = SSHSettings()
            redshift.draft.profile.proxy = ProxySettings()
            redshift.draft.parameters = rows
            redshift.problem = sentence
            editors.append(ShownEditor(kind: "Amazon Redshift", page: .redshiftEditor(redshift),
                                       tabs: RedshiftConnectionEditorState.Tab.allCases.map { tab in (tab.rawValue, { redshift.tab = tab }) },
                                       test: { (redshift.testSteps, redshift.testFailure, redshift.showsTest) = (steps, failure, $0) },
                                       string: { redshift.showsConnectionString = $0 }))
        }

        var pages: [String] = [], over: [String] = [], listNames: [String] = [], passwordNames: [String] = [], signInTitles: [String] = []
        ConnectionManager.show(app: app, over: window)
        _ = await waitFor { window.attachedSheet != nil }
        // Made smaller with the Connection Manager on it.
        let roomy = window.frame
        window.setFrame(NSRect(origin: window.frame.origin, size: window.minSize), display: true)
        let smallest = window.frame
        if window.frame.size != window.minSize { pages.append("the window is \(window.frame.size), not \(window.minSize)") }
        if let state = ConnectionManager.shownState {
            // The toolbar's first button and its filter field, the footer's first checkbox and last button: the four corners.
            if let problem = await misfit(window.attachedSheet, ["New Connection", "Filter connections", "Show on Launch", "Close", "Connect"], padding: 10) {
                pages.append("list: \(problem)")
            }
            // Its toolbar showing only icons, on the small window, and both of the library's warnings, made up here.
            let warnings = (state.library.loadProblem, state.library.saveProblem), listed = listControls(window.attachedSheet).count
            let images = listImages(window.attachedSheet)
            state.library.loadProblem = "Your saved connections couldn’t be read. The file was kept as “Connections.unreadable-2026-12-03-101500.json” in PuggleDB’s folder, and PuggleDB starts with no saved connections."
            state.library.saveProblem = "Your connections couldn’t be saved: the disk is full."
            _ = await waitFor(2) { listControls(window.attachedSheet).count >= listed + 2 }
            listNames = listNameProblems(window.attachedSheet)
            // The warnings' icons, which VoiceOver skips as on other warning bars: the text says what's wrong.
            var warningImages = listImages(window.attachedSheet)
            for image in images { if let index = warningImages.firstIndex(of: image) { warningImages.remove(at: index) } }
            listNames += warningImages.map { "a warning’s icon VoiceOver reads as “\($0)”" }
            (state.library.loadProblem, state.library.saveProblem) = warnings
            state.page = .chooseKind
            if let problem = await misfit(window.attachedSheet, ["Cancel"], padding: 24) { pages.append("kinds: \(problem)") }
            let pasted = (1...6).map { "Server=node\($0).pugshop.example;Database=pugshop;User Id=pug;" }.joined(separator: "\n")
            for kind in [DatabaseKind.mongoDB, .postgreSQL, .redis, .sqlServer, .azureSQL, .mySQL, .auroraMySQL, .snowflake] + (checks(.redshift) ? [.redshift] : []) {
                state.choosePasteOrManual(kind)
                // Filled in before the page shows, so it never reads the clipboard.
                state.pastedString = pasted
                state.pasteProblem = sentence
                if let problem = await misfit(window.attachedSheet, ["Back", "Cancel", "Next"], padding: 22) { pages.append("\(kind.displayName) paste: \(problem)") }
            }

            for editor in editors {
                state.page = editor.page
                var problems: [String] = []
                for tab in editor.tabs {
                    tab.show()
                    if let problem = await misfit(window.attachedSheet, ["Test Connection", "Cancel", "Save", "Save & Connect"], padding: 10) {
                        problems.append("\(tab.name): \(problem)")
                    }
                }
                check("editors: on a window at its smallest, the \(editor.kind) editor keeps within the window’s margins on each tab, Test Connection and Save in sight",
                      problems.isEmpty, problems.joined(separator: "; "))
                let panel = window.attachedSheet
                editor.test(true)
                _ = await waitFor { panel?.attachedSheet != nil }
                if let problem = await misfit(panel?.attachedSheet, ["Hide Details", "OK"], padding: 20) { over.append("\(editor.kind) Test Connection: \(problem)") }
                editor.test(false)
                _ = await waitFor { panel?.attachedSheet == nil }
                if let string = editor.string {
                    string(true)
                    _ = await waitFor { panel?.attachedSheet != nil }
                    if let problem = await misfit(panel?.attachedSheet, ["Copy", "Cancel", "Use This String"], padding: 20) { over.append("\(editor.kind) connection string: \(problem)") }
                    string(false)
                    _ = await waitFor { panel?.attachedSheet == nil }
                }
            }

            // What Test Connection adds under its steps: here a sentinel's many groups, offered to connect to.
            state.page = .redisEditor(redis)
            let groups = (1...8).map { RedisSentinelGroup(name: "group\($0)", primary: RedisNode(host: "10.0.0.\($0)", port: 6379), replicaCount: 2, sentinelCount: 3) }
            redis.testSteps = steps.map { ConnectionTestStep(kind: $0.kind, outcome: .succeeded, detail: $0.detail) }
            redis.testFailure = nil
            redis.testResult = RedisTestResult(server: RedisServerInfo(version: RedisVersion(7, 2, 4), mode: .sentinel),
                                               topology: .standalone(RedisNode(host: "sentinel.pugshop.example", port: 26379)), sentinelGroups: groups)
            let sentinel = window.attachedSheet
            redis.showsTest = true
            _ = await waitFor { sentinel?.attachedSheet != nil }
            if let problem = await misfit(sentinel?.attachedSheet, ["Hide Details", "OK"], padding: 20) { over.append("Redis Test Connection with a sentinel’s groups: \(problem)") }
            redis.showsTest = false
            _ = await waitFor { sentinel?.attachedSheet == nil }

            // Change Password…, over Test Connection: SQL Server's for a connection with a long name, MySQL's offering the
            // new password to many of the account's other connections, with the caution for a connection without TLS.
            // Each opens on the window as it was, which is then made its smallest with the sheet up.
            let replicas = (1...24).map { "Reporting replica \($0) of the PugShop orders database" }
            if let sqlServer {
                state.page = .sqlServerEditor(sqlServer)
                let panel = window.attachedSheet
                (sqlServer.testSteps, sqlServer.testFailure, sqlServer.showsTest) = (steps, failure, true)
                _ = await waitFor { panel?.attachedSheet != nil }
                let test = panel?.attachedSheet
                let required = SQLServerPasswordChangeRequired(user: "pug", server: "db.pugshop.example:1433", hasExpired: true)
                window.setFrame(roomy, display: true)
                let asking = Task { await SQLServerPasswordChange.ask(required, connectionName: replicas.joined(separator: ", "), over: test) }
                _ = await waitFor { test?.attachedSheet != nil }
                window.setFrame(smallest, display: true)
                if let problem = await misfit(test?.attachedSheet, ["Cancel", "Change Password"], padding: 20) { over.append("SQL Server’s Change Password: \(problem)") }
                passwordNames += passwordSheetProblems(test?.attachedSheet).map { "SQL Server’s: \($0)" }
                SQLServerPasswordChange.question?.finish(nil)
                _ = await asking.value
                // Microsoft Entra ID's sign-in sheets over Test Connection on the smallest window, as a sign-in shows them,
                // with made-up content: nothing opens in the browser, and the code's sheet doesn't close itself meanwhile.
                let (openURL, isSigningIn) = (SQLServerSignInScreens.openURL, SQLServerSignInScreens.isSigningIn)
                SQLServerSignInScreens.openURL = { _ in false }
                SQLServerSignInScreens.isSigningIn = { true }
                _ = await waitFor { test?.attachedSheet == nil }
                let deciding = Task { await SQLServerSignInScreens.askToOpen(SQLServerConnectSamples.signInPage, over: test) }
                _ = await waitFor { SQLServerSignInScreens.question != nil && test?.attachedSheet != nil }
                signInTitles.append(test?.attachedSheet?.title ?? "no sheet")
                if let problem = await misfit(test?.attachedSheet, ["Cancel", "Open Browser"], padding: 20) { over.append("Microsoft Entra ID’s sign-in question: \(problem)") }
                SQLServerSignInScreens.question?.decide(false)
                _ = await deciding.value
                _ = await waitFor { test?.attachedSheet == nil }
                SQLServerSignInScreens.showDeviceCode(message: SQLServerConnectSamples.deviceCodeMessage, url: SQLServerConnectSamples.deviceCodePage,
                                                      code: SQLServerConnectSamples.deviceCode, over: test)
                _ = await waitFor { test?.attachedSheet != nil }
                signInTitles.append(test?.attachedSheet?.title ?? "no sheet")
                if let problem = await misfit(test?.attachedSheet, ["Copy Code", "Open Page", "Close"], padding: 20) { over.append("Microsoft Entra ID’s device code: \(problem)") }
                SQLServerSignInScreens.closeDeviceCode()
                _ = await waitFor { test?.attachedSheet == nil }
                (SQLServerSignInScreens.openURL, SQLServerSignInScreens.isSigningIn) = (openURL, isSigningIn)
                sqlServer.showsTest = false
                _ = await waitFor { panel?.attachedSheet == nil }
            }
            if let mySQL {
                state.page = .mySQLEditor(mySQL)
                let panel = window.attachedSheet
                (mySQL.testSteps, mySQL.testFailure, mySQL.showsTest) = (steps, failure, true)
                _ = await waitFor { panel?.attachedSheet != nil }
                let test = panel?.attachedSheet
                let host = "db.pugshop.example"
                let question = MySQLExpiredPasswordModel(expired: MySQLPasswordExpired(user: "pug", server: host + ":3306", usedTLS: false),
                                                         profile: MySQLProfile(kind: .mySQL, host: host, authentication: .password(user: "pug")),
                                                         connectionName: "Pug Shop", isSaved: true, expiredPassword: "pug-old") { _ in }
                question.otherConnections = replicas.map { name in
                    SavedConnection(mySQL: MySQLProfile(id: MySQLProfile.ID(UUID()), name: name, color: .red, kind: .mySQL, host: host, authentication: .password(user: "pug")))
                }
                window.setFrame(roomy, display: true)
                let asking = Task { await MySQLExpiredPassword.ask(question, app: app, over: { test }) }
                _ = await waitFor { test?.attachedSheet != nil }
                window.setFrame(smallest, display: true)
                if let problem = await misfit(test?.attachedSheet, ["Cancel", "Change Password"], padding: 20) { over.append("MySQL’s Change Password: \(problem)") }
                passwordNames += passwordSheetProblems(test?.attachedSheet).map { "MySQL’s: \($0)" }
                question.cancel()
                _ = await asking.value
                mySQL.showsTest = false
                _ = await waitFor { panel?.attachedSheet == nil }
            }

            if let aurora {
                state.page = .mySQLEditor(aurora)
                aurora.draft.accessKeyID = SampleAurora.accessKeyID
                aurora.draft.awsSecretAccessKey = SampleAurora.secretAccessKey
                aurora.clusterLoader = SampleAurora.loader
                aurora.chooseCluster()
                let panel = window.attachedSheet
                _ = await waitFor { panel?.attachedSheet != nil && aurora.clusterChooser?.state == .loaded }
                if let problem = await misfit(panel?.attachedSheet, ["Refresh", "Cancel", "Use This Endpoint"], padding: 20) { over.append("Aurora’s cluster chooser: \(problem)") }
                aurora.finishChoosingCluster(nil)
                _ = await waitFor { panel?.attachedSheet == nil }
            }
        } else {
            pages.append("no Connection Manager")
        }
        ConnectionManager.closeIfOpen()
        _ = await waitFor { window.attachedSheet == nil }
        // Opened on a window that's small already.
        ConnectionManager.show(app: app, over: window, startingWith: .newConnection)
        _ = await waitFor { window.attachedSheet != nil }
        if let problem = await misfit(window.attachedSheet, ["Cancel"], padding: 24) { pages.append("kinds, opened on the small window: \(problem)") }
        ConnectionManager.closeIfOpen()
        _ = await waitFor { window.attachedSheet == nil }
        window.close()
        source?.bringForward()
        check("editors: on a window at its smallest, the Connection Manager’s list, New Connection’s kinds and each kind’s paste page keep within the window’s margins, their buttons in sight",
              pages.isEmpty, pages.joined(separator: "; "))
        check("editors: on a window at its smallest, Test Connection and the Change Password sheets over it (the window made smallest with them up) and Microsoft Entra ID’s sign-in sheets, the connection string and Aurora’s cluster chooser keep within the window’s margins over the Connection Manager, their buttons in sight",
              over.isEmpty, over.joined(separator: "; "))
        check("editors: each control of the Connection Manager’s list has a name of its own for VoiceOver, with both of the library’s warnings showing: its filter field’s beside its placeholder, its tag filter’s and Redis menu’s as their labels and titles, each warning’s OK saying which it closes, and the warnings’ icons hidden, as other warning bars’ are",
              listNames.isEmpty, listNames.joined(separator: "; "))
        check("editors: SQL Server’s and MySQL’s Change Password sheets are titled New Password, and each of their fields and buttons has a name of its own for VoiceOver",
              passwordNames.isEmpty, passwordNames.joined(separator: "; "))
        check("editors: Microsoft Entra ID’s sign-in sheets over Test Connection are titled for what each asks, Sign In with Microsoft Entra ID before the browser and Sign In with a Code for a device code",
              signInTitles == ["Sign In with Microsoft Entra ID", "Sign In with a Code"], signInTitles.isEmpty ? "not shown" : signInTitles.joined(separator: ", "))
    }

    // MARK: Names in attributed text

    /// The self-test's accessibility reader (`accessibilityText`) reads a name given as attributed text as its words,
    /// where the protocol's typed getter raises and `as? String` finds nothing: the editors' Suggested tags menu (an icon)
    /// answers the title it's given so, and so does a menu with a title.
    private static func checkEditorsAttributedNames(app: AppModel) async {
        struct Menus: View {
            let editor: MySQLConnectionEditorState

            var body: some View {
                VStack {
                    MySQLConnectionEditorView(editor: editor) { _, _ in }
                    Menu("Folder") { Button("Work") {} }.fixedSize()
                }
            }
        }
        let editor = MySQLConnectionEditorState(app: app, draft: MySQLConnectionDraft(kind: .mySQL), isNew: true, environment: [:])
        let screen = SelfTestOffScreen(AnyView(Menus(editor: editor)))
        await screen.settle()
        let menus = screen.read { host in
            accessibleElements(under: host).filter { accessibilityText("accessibilityRole", of: $0) == "AXMenuButton" }.map { menu in
                (label: accessibilityText("accessibilityLabel", of: menu), title: accessibilityText("accessibilityTitle", of: menu),
                 attributed: (menu as? NSObject).map { $0.responds(to: NSSelectorFromString("accessibilityTitle")) && $0.value(forKey: "accessibilityTitle") is NSAttributedString } == true)
            }
        }
        screen.close()
        let tags = menus.first { $0.title == "Suggested tags" }, folder = menus.first { $0.title == "Folder" }
        check("editors: the self-test reads a name VoiceOver is given as attributed text, the editors’ Suggested tags menu’s and a menu’s title, as its words",
              tags?.attributed == true && folder?.attributed == true,
              menus.map { "\($0.label ?? "no label") / \($0.title ?? "no title")\($0.attributed ? " (attributed)" : "")" }.joined(separator: " | "))
    }

    // MARK: Drawing and reading

    /// One of an element's accessibility attributes, by the name assistive apps ask for ("AXRole"), read with the
    /// NSAccessibility protocol's getter as the self-test reads them (`accessibilityAttribute`: attributed text as its
    /// string, never bridged as the protocol declares it); nil for an element that doesn't take the protocol or answer.
    private static func attribute(_ name: String, of element: Any) -> Any? {
        let getters = ["AXRole": "accessibilityRole", "AXDescription": "accessibilityLabel", "AXTitle": "accessibilityTitle",
                       "AXValue": "accessibilityValue", "AXPlaceholderValue": "accessibilityPlaceholderValue", "AXChildren": "accessibilityChildren"]
        guard element is any NSAccessibilityProtocol, let getter = getters[name] else { return nil }
        return accessibilityAttribute(getter, of: element)
    }

    /// An element's role ("AXButton"), SwiftUI's own elements' too.
    private static func role(of element: Any) -> String? {
        accessibilityText("accessibilityRole", of: element)
    }

    /// Every element under an element, depth first, SwiftUI's own (which don't take the protocol) and theirs too.
    private static func accessibleElements(under element: Any) -> [Any] {
        [element] + ((accessibilityAttribute("accessibilityChildren", of: element) as? [Any]) ?? []).flatMap { accessibleElements(under: $0) }
    }

    /// Every element VoiceOver finds under an element, depth first.
    private static func editorElements(under element: Any) -> [Any] {
        [element] + ((attribute("AXChildren", of: element) as? [Any]) ?? []).flatMap { editorElements(under: $0) }
    }

    /// The text fields, text boxes, menus, checkboxes, groups of choices, buttons and links VoiceOver finds under an
    /// element, SwiftUI's own (which don't take the protocol) and AppKit's: all but a scroll bar's arrows and pages, which
    /// AppKit leaves unnamed for VoiceOver to call by their roles, and what's in an element whose role is `skipped`.
    private static func editorControls(under element: Any, skipping skipped: Set<String> = []) -> [Any] {
        let roles = ["AXTextField", "AXTextArea", "AXPopUpButton", "AXMenuButton", "AXCheckBox", "AXRadioGroup", "AXButton", "AXLink"]
        let kind = role(of: element)
        guard kind != "AXScrollBar", !skipped.contains(kind ?? "") else { return [] }
        let children = (accessibilityAttribute("accessibilityChildren", of: element) as? [Any]) ?? []
        return (kind.map(roles.contains) == true ? [element] : []) + children.flatMap { editorControls(under: $0, skipping: skipped) }
    }

    /// What VoiceOver calls an element, its label or else its title, SwiftUI's own elements' too; nil for one without a
    /// name.
    private static func editorName(of element: Any) -> String? {
        ["accessibilityLabel", "accessibilityTitle"].compactMap { accessibilityText($0, of: element) }.first { !$0.isEmpty }
    }
}

/// A view drawn in a window that never shows, for what VoiceOver finds in it. A check waits for SwiftUI to draw as a task
/// waits, never by running the run loop itself, and what reading leaves to be released goes before the check goes on.
private final class SelfTestOffScreen {
    private let window: NSWindow
    private let host: NSHostingView<AnyView>

    init(_ view: AnyView) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        host = NSHostingView(rootView: view)
        window.contentView = host
    }

    /// Waits for SwiftUI to draw what changed.
    func settle() async {
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
    }

    func read<Result>(_ read: (NSHostingView<AnyView>) -> Result) -> Result {
        autoreleasepool { read(host) }
    }

    func close() {
        autoreleasepool { window.contentView = nil }
    }
}
#endif
