#if DEBUG
import AppKit
import os
import PuggleDBKit
import SwiftUI

/// Amazon Redshift's part of the editor checks (SelfTest+ConnectionEditors.swift), with no server, no AWS and a keychain
/// of the self-test's own: the New Connection tile and its logo; which strings a paste or a link takes to Redshift's
/// editor and which stay PostgreSQL's or another kind's; the paste page, the Host field and the connection string sheet
/// filling in each form; each way of signing in saving its own secrets, read back when edited; what the editor asks for,
/// and on which tab; the AWS folder's access kept as a bookmark to a folder of the self-test's own (never the open
/// panel); links, and a link handed to the copy an update opens; Duplicate; Choose Cluster… on made-up clusters and
/// workgroups (`SampleRedshiftChooser`); and Test Connection, with a made-up connector that reports Amazon Redshift's
/// connector's steps and sentences (the steps that apply, in Redshift's words, single sign-on's order without a host,
/// what else to check when nothing took the connection or answered, and a sign-in's Cancel stopping it), and with the
/// connector itself to a port of this Mac nothing listens on. Check names start with "editors: redshift". Choose
/// Cluster…'s live checks, against the local Redshift stand-in's fake AWS endpoint, are the live self-test's "connect"
/// area (`checkRedshiftLiveConnect`, "redshift live connect").
extension SelfTest {
    static func checkRedshiftEditors(app: AppModel) async {
        checkRedshiftEditorTile(app: app)
        checkRedshiftEditorStringKinds()
        checkRedshiftEditorPastePage(app: app)
        await checkRedshiftEditorSecrets(app: app)
        checkRedshiftEditorValidation(app: app)
        checkRedshiftEditorTLS(app: app)
        checkRedshiftEditorBrowserNote()
        checkRedshiftEditorHostField(app: app)
        checkRedshiftEditorConnectionStringSheet()
        await checkRedshiftEditorAWSFolder(app: app)
        await checkRedshiftEditorLinks(app: app)
        await checkRedshiftEditorDuplicate(app: app)
        await checkRedshiftEditorClusterChooser(app: app)
        await checkRedshiftEditorTest(app: app)
    }

    /// A cluster's endpoint and a Serverless workgroup's, as the Amazon Redshift console shows them.
    private static let redshiftCluster = "examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com"
    private static let redshiftWorkgroup = "default-workgroup.123456789012.us-east-1.redshift-serverless.amazonaws.com"

    // MARK: The tile and the strings

    private static func checkRedshiftEditorTile(app: AppModel) {
        let state = ConnectionManagerState(app: app)
        state.choose(.redshift)
        let pastePage = if case .pasteOrManual(.redshift) = state.page { true } else { false }
        let offered = DatabaseKind.offered
        let logo = NSImage(named: DatabaseKind.redshift.logoName)?.size ?? .zero
        check("editors: redshift: New Connection offers Amazon Redshift after Amazon Aurora MySQL, with its logo, and its tile opens the page to paste a connection string or set one up by hand",
              DatabaseKind.redshift.isSupported && offered.firstIndex(of: .redshift) == offered.firstIndex(of: .auroraMySQL).map { $0 + 1 } && logo.width > 0
                  && logo.width == logo.height && pastePage,
              "\(offered.map(\.displayName)) logo \(logo)")
    }

    /// Which editor a pasted string or a link goes to: Redshift's for its own forms and for PostgreSQL's to an endpoint,
    /// PostgreSQL's for PostgreSQL's to any other host, as before, and the other kinds' as before.
    private static func checkRedshiftEditorStringKinds() {
        let cluster = redshiftCluster, workgroup = redshiftWorkgroup
        let expected: [(text: String, kind: DatabaseKind?)] = [
            ("jdbc:redshift://\(cluster):5439/dev", .redshift),
            ("jdbc:redshift:iam://examplecluster:us-west-2/dev?DbUser=pug", .redshift),
            ("Driver={Amazon Redshift (x64)}; Server=\(cluster); Port=5439; Database=dev; UID=awsuser", .redshift),
            ("Server=redshift.pugshop.example;Database=dev;ClusterID=examplecluster;Region=us-west-2", .redshift),
            ("postgresql://awsuser@\(cluster):5439/dev", .redshift),
            ("postgres://awsuser@\(workgroup):5439/dev", .redshift),
            ("host=\(cluster) port=5439 dbname=dev user=awsuser", .redshift),
            ("redshift://awsuser@\(cluster)/dev", .redshift),
            ("\(cluster):5439/dev", .redshift),
            (workgroup, .redshift),
            ("postgresql://pug@db.pugshop.example:5432/shop", .postgreSQL),
            ("postgresql://awsuser@redshift.pugshop.example:5439/dev", .postgreSQL),
            ("host=db.pugshop.example port=5432 dbname=shop user=pug", .postgreSQL),
            ("Server=db.pugshop.example;Database=pugshop;User Id=pug;", .sqlServer),
            ("mysql://pug@db.pugshop.example:3306/shop", .mySQL),
            ("puggledb.cluster-c0ffee123abc.us-east-1.rds.amazonaws.com", .auroraMySQL),
            ("snowflake://jane@myorg-myaccount/SALES", .snowflake),
            ("mongodb://db.pugshop.example:27017", .mongoDB),
        ]
        let wrong = expected.compactMap { item -> String? in
            let kind = ConnectionManagerState.kind(ofConnectionString: item.text)
            return kind == item.kind ? nil : "\(item.text) → \(kind?.rawValue ?? "none")"
        }
        check("editors: redshift: Redshift’s strings go to its editor (JDBC, IAM, ODBC, postgresql:// and settings to an endpoint, redshift://, an endpoint), PostgreSQL’s to other hosts stay PostgreSQL’s",
              wrong.isEmpty, wrong.joined(separator: "; "))
    }

    /// The Redshift tile's paste page: each form filled in, PostgreSQL's to a host of its own (a custom domain) too; another
    /// kind's string named; and a connection set up by hand.
    private static func checkRedshiftEditorPastePage(app: AppModel) {
        let state = ConnectionManagerState(app: app)
        let cluster = redshiftCluster, workgroup = redshiftWorkgroup
        let forms: [(text: String, filled: (RedshiftConnectionDraft) -> Bool)] = [
            ("jdbc:redshift://\(cluster):5439/shop?user=awsuser", { draft in
                draft.profile.host == cluster && draft.profile.database == "shop" && draft.profile.user == "awsuser" && draft.signIn == .password
            }),
            ("jdbc:redshift:iam://examplecluster:us-west-2/dev?DbUser=pug&AutoCreate=true", { draft in
                draft.profile.host.isEmpty && draft.profile.clusterIdentifier == "examplecluster" && draft.profile.region == "us-west-2" && draft.signIn == .iam
                    && draft.profile.user == "pug" && draft.iam.autoCreate && draft.awsKeys == .accessKey
            }),
            ("Driver={Amazon Redshift (x64)}; Server=\(cluster); Port=5440; Database=dev; UID=awsuser", { draft in
                draft.profile.host == cluster && draft.port == "5440" && draft.profile.user == "awsuser"
            }),
            ("postgresql://awsuser@redshift.pugshop.example:5439/dev", { draft in
                draft.profile.host == "redshift.pugshop.example" && draft.profile.user == "awsuser" && draft.profile.deployment == .provisioned
            }),
            ("redshift://awsuser@\(workgroup)/dev", { draft in
                draft.profile.deployment == .serverless && draft.profile.host == workgroup && draft.profile.user == "awsuser"
            }),
            ("\(cluster):5439/shop", { draft in
                draft.profile.host == cluster && draft.port.isEmpty && draft.profile.database == "shop"
            }),
        ]
        var wrong: [String] = []
        for form in forms {
            state.choose(.redshift)
            state.usesPastedString = true
            state.pastedString = form.text
            state.continueFromPaste(.redshift)
            if case .redshiftEditor(let editor) = state.page {
                if !editor.isNew || !form.filled(editor.draft) { wrong.append("\(form.text): \(editor.draft.connectionString)") }
                editor.close()
            } else {
                wrong.append("\(form.text): \(state.pasteProblem ?? "no editor")")
            }
        }
        check("editors: redshift: the paste page fills in Redshift’s editor from each form, a postgresql:// URI to a custom domain too", wrong.isEmpty,
              wrong.joined(separator: "; "))

        state.choose(.redshift)
        state.pastedString = "mongodb://db.pugshop.example:27017"
        state.continueFromPaste(.redshift)
        let other = state.pasteProblem ?? ""
        let stayed = if case .pasteOrManual(.redshift) = state.page { true } else { false }
        state.usesPastedString = false
        state.continueFromPaste(.redshift)
        var blank = false
        if case .redshiftEditor(let editor) = state.page {
            blank = editor.isNew && editor.draft.profile.host.isEmpty && editor.draft.profile.database.isEmpty && editor.draft.signIn == .password
                && editor.draft.awsKeys == .none && editor.problem == nil
            editor.close()
        }
        check("editors: redshift: the paste page names another kind’s string, and By Hand opens a blank editor",
              stayed && other == "That’s a MongoDB connection string. To use it, go Back and choose MongoDB." && blank, other)
    }

    // MARK: Secrets

    /// An editor of a saved connection in an app of its own, whose keychain is `store`.
    private static func redshiftEditor(_ saved: SavedConnection, store: SelfTestSecretStore, app: AppModel) -> (app: AppModel, editor: RedshiftConnectionEditorState) {
        let own = AppModel(store: nil, secrets: store, connector: app.connector, defaults: DebugLaunchOptions.sampleDefaults,
                           initialLibrary: ConnectionLibrary(connections: [saved]))
        return (own, RedshiftConnectionEditorState(app: own, draft: RedshiftConnectionDraft(saved: saved), isNew: false, environment: [:]))
    }

    private static func checkRedshiftEditorSecrets(app: AppModel) async {
        let tunnel = SSHSettings(host: "bastion.pugshop.example", username: "pug")
        let proxy = ProxySettings(host: "proxy.pugshop.example", port: 3128, username: "pug")
        let keys = RedshiftAWSSettings(credentials: .accessKey(accessKeyID: "AKIAPUGGLEDBEDITOR01"))
        func profile(_ authentication: RedshiftAuthentication, aws: RedshiftAWSSettings? = nil) -> RedshiftProfile {
            RedshiftProfile(name: "Self-Test Redshift Keychain", host: redshiftCluster, database: "shop", user: "pug", authentication: authentication,
                            transport: .ssh, ssh: tunnel, proxy: proxy, aws: aws)
        }
        let oidc = RedshiftSSOSettings(kind: .oidc, issuerURL: "https://login.pugshop.example", clientID: "puggle", scope: "openid",
                                       roleARN: "arn:aws:iam::123456789012:role/RedshiftUsers")
        let saml = RedshiftSSOSettings(kind: .saml, loginURL: "https://login.pugshop.example/app/aws/sso/saml")
        let entra = RedshiftTokenSettings(source: .browser, providerName: "puggle_entra", tenantID: "pugshop-tenant", clientID: "puggle",
                                          scope: "api://puggle/jdbc_login")

        // Each sign-in's settings and secrets, saved and read back with SSH's and the proxy's.
        let methods: [(String, RedshiftAuthentication, RedshiftAWSSettings?, (inout RedshiftConnectionDraft) -> Void, ConnectionSecrets)] = [
            ("password", .password, nil, { $0.password = "pw-s3cret" }, ConnectionSecrets(password: "pw-s3cret")),
            ("AWS Secrets Manager", .secretsManager(RedshiftSecretsManagerSettings(secretID: "redshift/pug")), keys, { draft in
                draft.awsSecretAccessKey = "aws-s3cret"
                draft.awsSessionToken = "session-s3cret"
            }, ConnectionSecrets(awsSessionToken: "session-s3cret", awsSecretAccessKey: "aws-s3cret")),
            ("IAM", .iam(RedshiftIAMSettings(databaseUser: "pug", autoCreate: true, databaseGroups: ["analysts"])), keys, { $0.awsSecretAccessKey = "aws-s3cret" },
             ConnectionSecrets(awsSecretAccessKey: "aws-s3cret")),
            ("OpenID Connect", .browserSSO(oidc), nil, { $0.clientSecret = "client-s3cret" }, ConnectionSecrets(clientSecret: "client-s3cret")),
            ("SAML", .browserSSO(saml), nil, { _ in }, ConnectionSecrets()),
            ("Microsoft Entra ID", .identityProviderToken(entra), nil, { $0.clientSecret = "client-s3cret" }, ConnectionSecrets(clientSecret: "client-s3cret")),
        ]
        var wrong: [String] = []
        for (method, authentication, aws, fill, own) in methods {
            let saved = SavedConnection(redshift: profile(authentication, aws: aws))
            let store = SelfTestSecretStore()
            let (_, editor) = redshiftEditor(saved, store: store, app: app)
            _ = await waitFor(5) { !editor.isReadingSecrets }
            fill(&editor.draft)
            editor.draft.sshPassword = "ssh-s3cret"
            editor.draft.proxyPassword = "proxy-s3cret"
            let resaved = await editor.save()
            var expected = own
            expected.sshPassword = "ssh-s3cret"
            expected.proxyPassword = "proxy-s3cret"
            let held = await store.held(for: saved.id)
            let problem = editor.problem
            editor.close()
            let (_, reopened) = redshiftEditor(saved, store: store, app: app)
            _ = await waitFor(5) { !reopened.isReadingSecrets }
            let back = reopened.draft.secrets
            reopened.close()
            if resaved == nil || resaved?.redshift != saved.redshift || held != expected || back != expected || reopened.hasChanges {
                wrong.append("\(method): saved \(resaved != nil) \(problem ?? ""), same settings \(resaved?.redshift == saved.redshift), kept \(redshiftSecretKinds(held)), "
                    + "read back \(redshiftSecretKinds(back)), changed \(reopened.hasChanges)")
            }
        }
        check("editors: redshift: each way of signing in saves its settings and its own secrets with SSH’s and the proxy’s in the keychain, and reads them back when edited",
              wrong.isEmpty, wrong.joined(separator: "; "))

        // A pasted token is kept in memory for this run, never in the keychain.
        let pasted = SavedConnection(redshift: profile(.identityProviderToken(RedshiftTokenSettings(source: .pasted, providerName: "puggle_idp"))))
        let pastedStore = SelfTestSecretStore()
        let (_, pasting) = redshiftEditor(pasted, store: pastedStore, app: app)
        _ = await waitFor(5) { !pasting.isReadingSecrets }
        pasting.draft.pastedToken = "token-s3cret"
        let pastedSaved = await pasting.save()
        let pastedHeld = await pastedStore.held(for: pasted.id)
        let inMemory = RedshiftPastedTokens.hasPastedToken(for: pasted.id) && pasting.hasPastedToken
        pasting.close()
        RedshiftPastedTokens.forget(pasted.id)
        check("editors: redshift: a pasted token is kept in memory for this run, never in the keychain",
              pastedSaved != nil && inMemory && pastedHeld == ConnectionSecrets(), redshiftSecretKinds(pastedHeld))

        // A keychain that can't be read: saving keeps what's stored, the sentence says so, and Try Again reads it.
        let locked = SavedConnection(redshift: profile(.iam(RedshiftIAMSettings(databaseUser: "pug")), aws: keys))
        let store = SelfTestSecretStore()
        let all = ConnectionSecrets(sshPassword: "ssh-s3cret", proxyPassword: "proxy-s3cret", awsSecretAccessKey: "aws-s3cret")
        try? await store.setSecrets(all, for: locked.id)
        await store.refuse(true)
        let (own, editor) = redshiftEditor(locked, store: store, app: app)
        _ = await waitFor(5) { editor.secretsProblem != nil }
        let said = editor.secretsProblem ?? ""
        editor.draft.profile.color = .purple
        let recolored = await editor.save()
        let untouched = await store.held(for: locked.id)
        check("editors: redshift: saving while the keychain can’t be read keeps the saved keys and passwords, and the editor says so",
              said == "The self-test’s keychain can’t be read. Saving keeps the passwords, keys and tokens stored there, except any typed here."
                  && recolored?.color == .purple && own.library[locked.id]?.color == .purple && untouched == all,
              said.isEmpty ? "nothing said" : said + " | kept \(redshiftSecretKinds(untouched))")
        await store.refuse(false)
        editor.readSecrets()
        _ = await waitFor(5) { !editor.isReadingSecrets && !editor.draft.awsSecretAccessKey.isEmpty }
        check("editors: redshift: …and Try Again reads them once the keychain gives them",
              editor.secretsProblem == nil && editor.draft.awsSecretAccessKey == "aws-s3cret" && editor.draft.sshPassword == "ssh-s3cret", editor.secretsProblem ?? "")
        // Another way of signing in, without AWS keys: the AWS secret goes, the password and SSH's and the proxy's stay.
        editor.draft.signIn = .password
        editor.draft.awsKeys = .none
        editor.draft.password = "pw-s3cret"
        _ = await editor.save()
        let switched = await store.held(for: locked.id)
        editor.close()
        check("editors: redshift: signing in another way saves that way’s secret and removes the old one’s, SSH’s and the proxy’s staying",
              switched == ConnectionSecrets(password: "pw-s3cret", sshPassword: "ssh-s3cret", proxyPassword: "proxy-s3cret"), redshiftSecretKinds(switched))

        // The refresh token an identity provider gave stays while the sign-in does, and goes with another client.
        let federated = SavedConnection(redshift: profile(.browserSSO(oidc)))
        let tokens = SelfTestSecretStore()
        try? await tokens.setSecrets(ConnectionSecrets(clientSecret: "client-s3cret", oauthRefreshToken: "refresh-token"), for: federated.id)
        let (_, recoloring) = redshiftEditor(federated, store: tokens, app: app)
        _ = await waitFor(5) { !recoloring.isReadingSecrets }
        recoloring.draft.profile.color = .green
        _ = await recoloring.save()
        let afterColor = await tokens.held(for: federated.id)
        recoloring.close()
        let (_, reclienting) = redshiftEditor(federated, store: tokens, app: app)
        _ = await waitFor(5) { !reclienting.isReadingSecrets }
        reclienting.draft.sso.clientID = "biscuit"
        _ = await reclienting.save()
        let afterClient = await tokens.held(for: federated.id)
        reclienting.close()
        check("editors: redshift: the refresh token an identity provider gave is kept while the sign-in stays, and dropped for another client",
              afterColor.oauthRefreshToken == "refresh-token" && afterColor.clientSecret == "client-s3cret" && afterClient.oauthRefreshToken == nil
                  && afterClient.clientSecret == "client-s3cret",
              "\(redshiftSecretKinds(afterColor)) then \(redshiftSecretKinds(afterClient))")
    }

    /// The kinds of secret held, by name (never what they are).
    private static func redshiftSecretKinds(_ secrets: ConnectionSecrets) -> String {
        let kinds = SecretKind.allCases.filter { secrets[$0] != nil }.map(\.rawValue)
        return kinds.isEmpty ? "none" : kinds.joined(separator: ", ")
    }

    // MARK: What the editor asks for

    /// What the editor asks for before saving or signing in, and the tab it shows for it.
    private static func checkRedshiftEditorValidation(app: AppModel) {
        let suite = "PuggleDB.SelfTest.RedshiftValidation.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }
        // A folder never given: a named AWS profile can't be read.
        let folder = RedshiftConnectionAWSFolder(defaults: defaults)
        typealias Tab = RedshiftConnectionEditorState.Tab
        func iam(_ draft: inout RedshiftConnectionDraft) {
            draft.signIn = .iam
            draft.awsKeys = .accessKey
            draft.accessKeyID = "AKIAPUGGLEDBEDITOR01"
        }
        let cases: [(name: String, connecting: Bool, setUp: (inout RedshiftConnectionDraft) -> Void, expected: (message: String, tab: Tab)?)] = [
            ("no host", false, { $0.profile.host = "" },
             ("Type the cluster’s endpoint, such as examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com.", .connection)),
            ("IAM by cluster and Region", false, { draft in
                iam(&draft)
                draft.profile.host = ""
                draft.profile.clusterIdentifier = "examplecluster"
                draft.profile.region = "us-west-2"
            }, nil),
            ("IAM by cluster without a Region", false, { draft in
                iam(&draft)
                draft.profile.host = ""
                draft.profile.clusterIdentifier = "examplecluster"
            }, ("Type the cluster’s endpoint, such as examplecluster.abc123xyz789.us-west-2.redshift.amazonaws.com, or the cluster’s identifier and its AWS Region.",
                .connection)),
            ("IAM without TLS", false, { draft in
                iam(&draft)
                draft.profile.sslMode = .disable
            }, ("PuggleDB sends IAM’s temporary password only over TLS, unless Redshift is on this Mac. Choose the SSL mode require, verify-ca or "
                + "verify-full in the connection’s TLS settings.", .tls)),
            ("IAM without TLS to this Mac", false, { draft in
                iam(&draft)
                draft.profile.host = "127.0.0.1"
                draft.profile.clusterIdentifier = "puggledb-test"
                draft.profile.region = "us-east-1"
                draft.profile.sslMode = .disable
            }, nil),
            ("IAM to a custom domain without a Region", false, { draft in
                iam(&draft)
                draft.profile.host = "redshift.pugshop.example"
                draft.profile.clusterIdentifier = "examplecluster"
            }, ("Choose the cluster’s AWS Region to sign in with IAM credentials: the host doesn’t say.", .connection)),
            ("IAM to a custom domain, the Region from an AWS profile", false, { draft in
                iam(&draft)
                draft.awsKeys = .profile
                draft.profile.host = "redshift.pugshop.example"
                draft.profile.clusterIdentifier = "examplecluster"
            }, nil),
            ("IAM signing in without AWS keys", true, { draft in
                iam(&draft)
                draft.awsKeys = .none
            }, ("Choose where the AWS keys come from: IAM Credentials signs its requests to AWS with them.", .aws)),
            ("IAM signing in with an AWS profile PuggleDB may not read", true, { draft in
                iam(&draft)
                draft.awsKeys = .profile
                draft.awsProfileName = "analytics"
            }, ("To use the AWS profile “analytics”, allow PuggleDB to read the AWS folder: choose Allow Access to the AWS Folder… in the connection’s AWS settings.",
                .aws)),
            ("signing in without the password", true, { _ in }, ("Type the password.", .authentication)),
            ("a password among the other settings", false, { $0.parameters = [ParameterRow(key: "password", value: "pw")] },
             ("Remove password from the other settings: it may hold a secret, and PuggleDB keeps secrets only in your keychain.", .advanced)),
            ("TLS among the other settings", false, { $0.parameters = [ParameterRow(key: "sslmode", value: "disable")] },
             ("sslmode has a setting of its own, on the TLS tab: set it there instead.", .advanced)),
            ("a workgroup", false, { draft in
                draft.profile.host = redshiftWorkgroup
                draft.profile.deployment = .serverless
            }, nil),
        ]
        var wrong: [String] = []
        for item in cases {
            var draft = RedshiftConnectionDraft()
            draft.profile.host = redshiftCluster
            draft.profile.user = "pug"
            item.setUp(&draft)
            let editor = RedshiftConnectionEditorState(app: app, draft: draft, isNew: true, environment: [:], awsFolder: folder)
            let found = editor.validation(connecting: item.connecting)
            if found?.message != item.expected?.message || found?.tab != item.expected?.tab {
                wrong.append("\(item.name): \(found.map { "\($0.message) (\($0.tab.rawValue))" } ?? "nothing")")
            }
            editor.close()
        }
        check("editors: redshift: the editor asks for what each way of signing in needs, on its tab, and lets IAM find a cluster by its identifier and Region",
              wrong.isEmpty, wrong.joined(separator: "; "))
    }

    /// The editor refuses a sign-in without TLS as Redshift's connector refuses it when connecting, in the same words, on
    /// the TLS tab: IAM's and single sign-on's temporary passwords to a host that isn't this Mac (a proxy elsewhere makes
    /// this Mac one that isn't); an identity provider's token there, and to this Mac with disable or allow, where prefer
    /// goes over TLS; never a password.
    private static func checkRedshiftEditorTLS(app: AppModel) {
        let choose = "Choose the SSL mode require, verify-ca or verify-full"
        let iamSentence = "PuggleDB sends IAM’s temporary password only over TLS, unless Redshift is on this Mac. \(choose) in the connection’s TLS settings."
        let ssoSentence = "PuggleDB sends the temporary password single sign-on gets from IAM only over TLS, unless Redshift is on this Mac. \(choose) in the "
            + "connection’s TLS settings."
        let tokenSentence = "An identity provider’s token works like a password, so PuggleDB sends it only over TLS. \(choose)."
        let saml = RedshiftSSOSettings(kind: .saml, loginURL: "https://idp.example.com/app/amazon_aws/sso/saml")
        let oidc = RedshiftSSOSettings(kind: .oidc, issuerURL: "https://login.example.com", clientID: "puggledb",
                                       roleARN: "arn:aws:iam::123456789012:role/RedshiftUsers")
        let identityCenter = RedshiftSSOSettings(kind: .identityCenter, issuerURL: "https://identitycenter.amazonaws.com/ssoins-0123456789abcdef")
        let entra = RedshiftTokenSettings(source: .browser, providerName: "pugshop_entra", tenantID: "pugshop", clientID: "puggledb",
                                          scope: "api://puggledb/jwt_token")
        let pasted = RedshiftTokenSettings(source: .pasted, pastedKind: .identityProviderJWT, providerName: "pugshop_entra")
        let pastedIdentityCenter = RedshiftTokenSettings(source: .pasted, pastedKind: .identityCenterAccessToken)
        func signingIn(_ settings: RedshiftSSOSettings) -> (inout RedshiftConnectionDraft) -> Void {
            { draft in
                draft.signIn = .browserSSO
                draft.sso = settings
            }
        }
        func signingIn(_ settings: RedshiftTokenSettings) -> (inout RedshiftConnectionDraft) -> Void {
            { draft in
                draft.signIn = .identityProviderToken
                draft.token = settings
            }
        }
        func iamCredentials(_ draft: inout RedshiftConnectionDraft) {
            draft.signIn = .iam
            draft.awsKeys = .accessKey
            draft.accessKeyID = "AKIAPUGGLEDBEDITOR01"
        }
        let cases: [(name: String, host: String, sslMode: PostgresSSLMode, setUp: (inout RedshiftConnectionDraft) -> Void, expected: String?)] = [
            ("IAM credentials to a cluster with prefer", redshiftCluster, .prefer, iamCredentials, iamSentence),
            ("IAM credentials to this Mac through a proxy elsewhere", "127.0.0.1", .disable, { draft in
                iamCredentials(&draft)
                draft.profile.proxy = ProxySettings(host: "proxy.example.com")
            }, iamSentence),
            ("IAM credentials to this Mac", "127.0.0.1", .disable, iamCredentials, nil),
            ("SAML to a cluster with allow", redshiftCluster, .allow, signingIn(saml), ssoSentence),
            ("SAML to this Mac", "localhost", .disable, signingIn(saml), nil),
            ("OpenID Connect to a cluster", redshiftCluster, .disable, signingIn(oidc), ssoSentence),
            ("IAM Identity Center to this Mac with allow", "localhost", .allow, signingIn(identityCenter), tokenSentence),
            ("IAM Identity Center to this Mac with prefer", "localhost", .prefer, signingIn(identityCenter), nil),
            ("Microsoft Entra ID to this Mac", "127.0.0.1", .disable, signingIn(entra), tokenSentence),
            ("Microsoft Entra ID to a cluster with prefer", redshiftCluster, .prefer, signingIn(entra), tokenSentence),
            ("a pasted token to ::1 with allow", "::1", .allow, signingIn(pasted), tokenSentence),
            ("a pasted IAM Identity Center token to this Mac with prefer", "127.0.0.1", .prefer, signingIn(pastedIdentityCenter), nil),
            ("a pasted token to a cluster with require", redshiftCluster, .require, signingIn(pasted), nil),
            ("a password to a cluster", redshiftCluster, .disable, { _ in }, nil),
        ]
        var wrong: [String] = []
        for item in cases {
            var draft = RedshiftConnectionDraft()
            draft.profile.host = item.host
            draft.profile.user = "pug"
            if RedshiftConnectionDraft.isLoopback(item.host) {
                draft.profile.clusterIdentifier = "puggledb-test"
                draft.profile.region = "us-east-1"
            }
            draft.profile.sslMode = item.sslMode
            item.setUp(&draft)
            let editor = RedshiftConnectionEditorState(app: app, draft: draft, isNew: true, environment: [:])
            let found = editor.validation(connecting: false)
            let expected = item.expected.map { (message: $0, tab: RedshiftConnectionEditorState.Tab.tls) }
            if found?.message != expected?.message || found?.tab != expected?.tab {
                wrong.append("\(item.name): \(found.map { "\($0.message) (\($0.tab.rawValue))" } ?? "nothing")")
            }
            editor.close()
        }
        check("editors: redshift: without TLS, the editor refuses on the TLS tab, in Redshift's connector's own words, IAM's and single sign-on's temporary passwords to a host that isn't this Mac, and an identity provider's token there and to this Mac with disable or allow; this Mac takes IAM's, a token with prefer, and a password always",
              wrong.isEmpty, wrong.joined(separator: "; "))
    }

    /// Where the browser comes back to after signing in, and who registers it: the person, with their identity provider,
    /// for SAML, OpenID Connect and Microsoft Entra ID; PuggleDB itself for IAM Identity Center (RegisterClient).
    private static func checkRedshiftEditorBrowserNote() {
        var draft = RedshiftConnectionDraft()
        draft.listenPort = "7891"
        var notes: [String] = []
        for kind in [RedshiftSSOSettings.Kind.saml, .oidc, .identityCenter] {
            draft.signIn = .browserSSO
            draft.sso.kind = kind
            notes.append(draft.browserNote)
        }
        draft.signIn = .identityProviderToken
        draft.token.source = .browser
        notes.append(draft.browserNote)
        let toRegister = "After you sign in, your browser comes back to http://localhost:7891/redshift/ on this Mac: register that address with your identity provider."
        check("editors: redshift: single sign-on and Microsoft Entra ID say to register http://localhost:<port>/redshift/ with the identity provider; IAM Identity Center says PuggleDB registers http://127.0.0.1:<port> itself",
              notes[0].hasPrefix(toRegister) && notes[1].hasPrefix(toRegister) && notes[3].hasPrefix(toRegister)
                  && notes[2].hasPrefix("After you sign in, your browser comes back to http://127.0.0.1:7891 on this Mac, which PuggleDB registers with IAM Identity Center itself.")
                  && !notes[2].contains("register that address"),
              notes.joined(separator: " | "))
    }

    // MARK: The Host field and the connection string sheet

    /// A string pasted in the Host field fills in what it names; an endpoint pasted with its port and database fills in
    /// those; typing a character at a time splits nothing.
    private static func checkRedshiftEditorHostField(app: AppModel) {
        let editor = RedshiftConnectionEditorState(app: app, draft: RedshiftConnectionDraft(), isNew: true, environment: [:])
        defer { editor.close() }
        editor.host.wrappedValue = "\(redshiftCluster):5440/shop"
        let split = editor.draft
        editor.host.wrappedValue = ""
        editor.host.wrappedValue = "jdbc:redshift:iam://examplecluster:us-west-2/dev?DbUser=pug"
        let iam = editor.draft
        editor.draft.signIn = .password
        editor.host.wrappedValue = ""
        let port = editor.draft.port, database = editor.draft.profile.database
        var typed = ""
        for character in "db.pugshop.example:5439/dev" {
            typed.append(character)
            editor.host.wrappedValue = typed
        }
        check("editors: redshift: an endpoint pasted in the Host field with its port and database fills in those, and a JDBC IAM string what it names",
              split.profile.host == redshiftCluster && split.port == "5440" && split.profile.database == "shop" && split.profile.deployment == .provisioned
                  && iam.profile.host.isEmpty && iam.profile.clusterIdentifier == "examplecluster" && iam.profile.region == "us-west-2" && iam.signIn == .iam
                  && iam.profile.user == "pug" && iam.awsKeys == .accessKey,
              "\(split.profile.host) \(split.port) \(split.profile.database) | \(iam.connectionString)")
        check("editors: redshift: a host typed a character at a time is left as typed",
              editor.draft.profile.host == typed && editor.draft.port == port && editor.draft.profile.database == database, editor.draft.profile.host)
    }

    /// The connection string sheet takes a link to a host of its own without TLS, keeps its password in the field, and
    /// the link it gives back reads the same, never with a secret.
    private static func checkRedshiftEditorConnectionStringSheet() {
        var sheet = RedshiftConnectionDraft()
        let used = (try? sheet.apply(connectionString: "redshift://puggle:pw-s3cret@127.0.0.1:15439/shop?sslmode=disable&ClusterID=puggledb-test&Region=us-east-1")) != nil
        let link = sheet.connectionString
        let made = sheet.makeProfile()
        let round = (try? RedshiftConnectionString.parse(link))?.profile
        check("editors: redshift: the connection string sheet takes a link to a host of its own without TLS, and the link it gives back reads the same, never with a secret",
              used && made.host == "127.0.0.1" && made.port == 15439 && made.database == "shop" && made.sslMode == .disable && made.user == "puggle"
                  && made.clusterIdentifier == "puggledb-test" && made.region == "us-east-1" && sheet.password == "pw-s3cret" && !link.contains("pw-s3cret")
                  && round?.host == made.host && round?.port == made.port && round?.database == made.database && round?.sslMode == made.sslMode
                  && round?.clusterIdentifier == made.clusterIdentifier && round?.region == made.region && round?.user == made.user,
              link)
    }

    // MARK: The AWS folder

    /// Allow Access to the AWS Folder…, with a folder of the self-test's own in the place of the open panel and its own
    /// defaults: a folder without AWS files refused, saying why; the access kept as a bookmark that a new run finds, the
    /// folder's profiles offered and read through it; a profile PuggleDB can't use, or that isn't there, said so without
    /// asking AWS; Cancel changing nothing; and the folder removed, the access lost, with what to do said by the editor
    /// and by the files.
    private static func checkRedshiftEditorAWSFolder(app: AppModel) async {
        let suite = "PuggleDB.SelfTest.RedshiftAWSFolder.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("puggledb-redshift-aws-\(UUID().uuidString)", isDirectory: true)
        let aws = base.appendingPathComponent(".aws", isDirectory: true), empty = base.appendingPathComponent("empty", isDirectory: true)
        defer {
            RedshiftConnectionAWSFolder.testAnswer = nil
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: base)
        }
        try? FileManager.default.createDirectory(at: aws, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try? Data(("[default]\nregion = us-west-2\n\n[profile analytics]\nrole_arn = arn:aws:iam::123456789012:role/Analyst\nsource_profile = default\n\n"
                   + "[profile tool]\ncredential_process = /usr/local/bin/puggle-keys\n").utf8)
            .write(to: aws.appendingPathComponent("config"))
        try? Data("[default]\naws_access_key_id = AKIAPUGGLEDBEDITOR01\naws_secret_access_key = PuggleDBEditorTestSecretAccessKey000001\n".utf8)
            .write(to: aws.appendingPathComponent("credentials"))
        func path(_ access: RedshiftConnectionAWSFolder.Access) -> String? {
            if case .given(let url) = access { url.resolvingSymlinksInPath().path } else { nil }
        }
        let expectedPath = aws.resolvingSymlinksInPath().path

        let folder = RedshiftConnectionAWSFolder(defaults: defaults)
        var draft = RedshiftConnectionDraft()
        draft.profile.host = redshiftCluster
        draft.profile.user = "pug"
        draft.signIn = .iam
        draft.awsKeys = .profile
        draft.awsProfileName = "analytics"
        let editor = RedshiftConnectionEditorState(app: app, draft: draft, isNew: true, environment: [:], awsFolder: folder)
        defer { editor.close() }
        editor.refreshAWSFolderAccess()
        let before = editor.awsFolderAccess

        RedshiftConnectionAWSFolder.testAnswer = { empty }
        editor.allowAWSFolderAccess()
        let refused = editor.awsFolderProblem
        let stillNone = folder.access
        check("editors: redshift: Allow Access to the AWS Folder… refuses a folder without AWS files, saying why, and gives no access",
              before == .notGiven && stillNone == .notGiven
                  && refused == "“empty” holds no AWS config or credentials file. Choose the .aws folder in your home folder.", refused ?? "nothing said")

        RedshiftConnectionAWSFolder.testAnswer = { aws }
        editor.allowAWSFolderAccess()
        await editor.awsFolderRead()
        let given = editor.awsFolderAccess, names = editor.awsProfileNames
        let allowed = editor.validation(connecting: true)
        let config = try? folder.configFile()
        let read = (try? await RedshiftAWSSettings.profileNames(in: folder)) ?? []
        let nextRun = RedshiftConnectionAWSFolder(defaults: defaults).access
        check("editors: redshift: the AWS folder chosen is kept as a bookmark that a new run finds, its profiles offered and its files read through it",
              path(given) == expectedPath && path(nextRun) == expectedPath && editor.awsFolderProblem == nil && names == ["default", "analytics", "tool"]
                  && read == names && config.map { String(decoding: $0, as: UTF8.self).contains("[profile analytics]") } == true && allowed == nil
                  && editor.awsProfileChoices == names && editor.awsProfileProblem == nil,
              "\(path(given) ?? "no access") \(names) \(allowed?.message ?? "") \(editor.awsProfileProblem ?? "")")

        RedshiftConnectionAWSFolder.testAnswer = { nil }
        editor.allowAWSFolderAccess()
        await editor.awsFolderRead()
        check("editors: redshift: cancelling the open panel changes nothing", path(editor.awsFolderAccess) == expectedPath && editor.awsFolderProblem == nil)

        // A profile PuggleDB can't use, and one the folder doesn't have, said so as a sign-in would, without asking AWS.
        editor.draft.awsProfileName = "tool"
        editor.checkAWSProfile()
        await editor.awsFolderRead()
        let unusable = editor.awsProfileProblem ?? ""
        editor.draft.awsProfileName = "billing"
        editor.checkAWSProfile()
        await editor.awsFolderRead()
        let absent = editor.awsProfileProblem ?? ""
        let offered = editor.awsProfileChoices
        editor.draft.awsProfileName = "analytics"
        editor.checkAWSProfile()
        await editor.awsFolderRead()
        check("editors: redshift: the AWS tab says why a profile can’t be used, or isn’t in the AWS folder, as a sign-in would, and nothing for one that may work",
              unusable.hasPrefix("PuggleDB can’t use the AWS profile “tool”: it gets its keys by running a program (credential_process)")
                  && absent == "The AWS folder’s config and credentials files have no AWS profile “billing”. Check the profile’s name in the connection’s AWS settings."
                  && offered == ["default", "analytics", "tool", "billing"] && editor.awsProfileProblem == nil,
              "\(unusable) | \(absent) | \(offered)")

        try? FileManager.default.removeItem(at: aws)
        editor.refreshAWSFolderAccess()
        await editor.awsFolderRead()
        let lost = editor.awsFolderAccess
        let lostProblem = editor.validation(connecting: true)
        var lostRead = ""
        do {
            _ = try folder.configFile()
        } catch {
            lostRead = OpenConnection.message(error)
        }
        check("editors: redshift: once the AWS folder is gone, its access is lost, and the editor and the files say to allow access again",
              lost == .lost && editor.awsProfileNames.isEmpty && editor.awsProfileProblem == nil
                  && lostProblem?.message == "PuggleDB’s access to the AWS folder no longer works. To use the AWS profile “analytics”, choose Allow Access to the AWS Folder… again."
                  && lostProblem?.tab == .aws
                  && lostRead == "PuggleDB’s access to the AWS folder no longer works. To use an AWS profile, choose Allow Access to the AWS Folder… again in the connection’s AWS settings.",
              "\(lost) | \(lostProblem?.message ?? "nothing asked") | \(lostRead)")
    }

    // MARK: Links and Duplicate

    private static func checkRedshiftEditorLinks(app: AppModel) async {
        let types = (Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]]) ?? []
        let schemes = types.flatMap { ($0["CFBundleURLSchemes"] as? [String]) ?? [] }
        check("editors: redshift: PuggleDB opens redshift:// links", schemes.contains("redshift") && AppDelegate.connectionSchemes.contains("redshift"),
              schemes.joined(separator: ", "))

        // What the copy an update opens is handed keeps no password.
        func handed(_ text: String) -> String {
            let kept = LaunchHandoff.connectionString(text).forNewCopy.flatMap(LaunchHandoff.init)
            return if case let .connectionString(text)? = kept { text } else { "" }
        }
        let link = handed("redshift://awsuser:pw-s3cret@\(redshiftCluster)/shop?sslmode=verify-full")
        let uri = handed("postgresql://awsuser:pw-s3cret@\(redshiftCluster):5439/shop")
        check("editors: redshift: a redshift:// link, or a postgresql:// URI to an endpoint, handed to the copy an update opens keeps all but its password",
              !link.isEmpty && !link.contains("pw-s3cret") && ConnectionManagerState.kind(ofConnectionString: link) == .redshift
                  && !uri.isEmpty && !uri.contains("pw-s3cret") && ConnectionManagerState.kind(ofConnectionString: uri) == .redshift,
              link + " | " + uri)

        guard let front = app.frontmostWindow, let window = front.window else {
            check("editors: redshift: a window is in front to open a handed-over link over", false)
            return
        }
        ConnectionManager.closeIfOpen()
        _ = await waitFor { window.attachedSheet == nil }
        front.newConnection(fromConnectionString: uri)
        _ = await waitFor { window.attachedSheet != nil && ConnectionManager.shownState != nil }
        var shown = "no Redshift editor"
        var filled = false
        if case .redshiftEditor(let editor)? = ConnectionManager.shownState?.page {
            let profile = editor.draft.makeProfile()
            shown = RedshiftConnectionString.format(profile)
            filled = editor.isNew && profile.host == redshiftCluster && profile.user == "awsuser" && profile.database == "shop" && editor.draft.password.isEmpty
        }
        ConnectionManager.closeIfOpen()
        _ = await waitFor { window.attachedSheet == nil }
        check("editors: redshift: a postgresql:// link to an endpoint, handed to the copy an update opens, opens Redshift’s editor there, filled in, without its password",
              filled, uri + " → " + shown)
    }

    /// Duplicate copies the settings and the secrets, under a new name, never connected.
    private static func checkRedshiftEditorDuplicate(app: AppModel) async {
        let store = SelfTestSecretStore()
        let original = SavedConnection(redshift: RedshiftProfile(name: "Self-Test Redshift Duplicate", host: redshiftCluster, user: "pug",
                                                                 authentication: .iam(RedshiftIAMSettings(databaseUser: "pug")),
                                                                 aws: RedshiftAWSSettings(credentials: .accessKey(accessKeyID: "AKIAPUGGLEDBEDITOR01")),
                                                                 lastConnectedAt: Date()))
        try? await store.setSecrets(ConnectionSecrets(awsSecretAccessKey: "aws-s3cret"), for: original.id)
        let own = AppModel(store: nil, secrets: store, connector: app.connector, defaults: DebugLaunchOptions.sampleDefaults,
                           initialLibrary: ConnectionLibrary(connections: [original]))
        let copy = try? await own.library.duplicate(original.id)
        var copied = ConnectionSecrets()
        if let copy { copied = await store.held(for: copy.id) }
        let settings = copy?.redshift
        check("editors: redshift: Duplicate copies the settings and the secrets, under a new name, never connected",
              copy != nil && copy?.id != original.id && copy?.name == "Self-Test Redshift Duplicate copy" && settings?.host == redshiftCluster
                  && settings?.authentication == original.redshift?.authentication && settings?.aws == original.redshift?.aws && settings?.lastConnectedAt == nil
                  && copied == ConnectionSecrets(awsSecretAccessKey: "aws-s3cret"),
              "\(copy?.name ?? "no copy"), \(redshiftSecretKinds(copied))")
    }

    // MARK: Choose Cluster…

    /// Choose Cluster… on made-up clusters and workgroups (`SampleRedshiftChooser`), never AWS: the lists and what's
    /// chosen first; what picking a cluster or a workgroup fills in, with IAM's names and without; one with no endpoint
    /// yet, a paused cluster and a workgroup being changed; what it says without AWS keys, a Region or a secret access key
    /// (asking AWS nothing); a list AWS refused, both refused and AWS out of reach; and the keychain's secret access key
    /// waited for when it's pressed before the keychain answers.
    private static func checkRedshiftEditorClusterChooser(app: AppModel) async {
        func editor(_ setUp: (inout RedshiftConnectionDraft) -> Void = { _ in }) -> RedshiftConnectionEditorState {
            var draft = RedshiftConnectionDraft()
            draft.profile.user = "pug"
            draft.awsKeys = .accessKey
            draft.accessKeyID = SampleRedshiftChooser.accessKeyID
            draft.awsSecretAccessKey = SampleRedshiftChooser.secretAccessKey
            draft.profile.region = SampleRedshiftChooser.region
            setUp(&draft)
            return RedshiftConnectionEditorState(app: app, draft: draft, isNew: true, environment: [:])
        }
        func choose(in editor: RedshiftConnectionEditorState, with loader: RedshiftConnectionClusterChooserModel.Loader? = SampleRedshiftChooser.loader) async
            -> RedshiftConnectionClusterChooserModel? {
            editor.clusterLoader = loader
            editor.chooseCluster()
            guard let chooser = editor.clusterChooser else { return nil }
            chooser.load()
            _ = await waitFor(5) { chooser.state != .loading }
            return chooser
        }
        /// What's chosen in a chooser's lists: "cluster pugshop", "workgroup pugshop".
        func chosen(_ chooser: RedshiftConnectionClusterChooserModel?) -> String? {
            chooser?.selection.map { if case .cluster = $0 { "cluster " + $0.name } else { "workgroup " + $0.name } }
        }

        // IAM, with no host yet: the lists in name order, the first cluster chosen, and a paused one filling in everything.
        let iam = editor { draft in
            draft.signIn = .iam
            draft.profile.host = ""
        }
        guard let chooser = await choose(in: iam) else {
            check("editors: redshift: Choose Cluster… opens its sheet", false)
            return
        }
        let clusters = chooser.directory.clusters.map { "\($0.identifier) \($0.status)" }, workgroups = chooser.directory.workgroups.map(\.name)
        let first = chosen(chooser)
        chooser.selectedClusterID = "pugshop-archive"
        let pausedNote = chooser.selectionNote, pausedTitle = chooser.useTitle
        iam.finishChoosingCluster(chooser.choice)
        let paused = iam.draft
        check("editors: redshift: Choose Cluster… lists the Region’s clusters and workgroups in name order, chooses the first cluster, and says a paused one takes no connections",
              chooser.state == .loaded && clusters == ["pugshop available", "pugshop-archive paused", "pugshop-staging creating"]
                  && workgroups == ["pugshop", "pugshop-adhoc"] && first == "cluster pugshop" && pausedTitle == "Use This Cluster"
                  && pausedNote == "The Amazon Redshift cluster “pugshop-archive” is paused, so it takes no connections. Resume it, then connect again.",
              "\(chooser.state) \(clusters) \(workgroups) \(first ?? "nothing chosen") \(pausedNote ?? "no note")")
        check("editors: redshift: choosing a cluster fills in its endpoint, port and database, and the cluster identifier IAM asks for",
              iam.clusterChooser == nil && paused.profile.host == SampleRedshiftChooser.archiveHost && paused.port == "5440" && paused.profile.database == "archive"
                  && paused.profile.deployment == .provisioned && paused.profile.clusterIdentifier == "pugshop-archive" && paused.profile.workgroupName.isEmpty,
              "\(paused.profile.host):\(paused.port)/\(paused.profile.database) \(paused.profile.clusterIdentifier)")
        iam.close()

        // A password, with the workgroup's endpoint as the host: that workgroup chosen first; another one fills in only its
        // endpoint, leaving the database typed; and a cluster identifier typed for another cluster gives way to the one chosen.
        let password = editor { draft in
            draft.profile.host = SampleRedshift.workgroupHost
            draft.profile.deployment = .serverless
            draft.profile.database = "shop"
        }
        let workgroupChooser = await choose(in: password)
        let preselected = chosen(workgroupChooser) == "workgroup pugshop" && workgroupChooser?.useTitle == "Use This Workgroup"
        workgroupChooser?.selectedWorkgroupName = "pugshop-adhoc"
        let changingNote = workgroupChooser?.selectionNote
        password.finishChoosingCluster(workgroupChooser?.choice)
        let adhoc = password.draft
        password.draft.profile.clusterIdentifier = "oldcluster"
        let secondChooser = await choose(in: password)
        secondChooser?.selectedClusterID = "pugshop"
        password.finishChoosingCluster(secondChooser?.choice)
        let pugshop = password.draft
        check("editors: redshift: choosing a workgroup without IAM fills in its endpoint and keeps the database typed, and a cluster identifier typed for another cluster gives way",
              preselected && changingNote == "The Redshift Serverless workgroup “pugshop-adhoc” is being changed, so it may refuse connections for a few minutes."
                  && adhoc.profile.host == SampleRedshiftChooser.adhocHost && adhoc.port.isEmpty && adhoc.profile.deployment == .serverless
                  && adhoc.profile.database == "shop" && adhoc.profile.workgroupName.isEmpty
                  && pugshop.profile.host == SampleRedshift.clusterHost && pugshop.profile.deployment == .provisioned && pugshop.profile.database == "dev"
                  && pugshop.profile.clusterIdentifier == "pugshop" && pugshop.profile.workgroupName.isEmpty,
              "\(changingNote ?? "no note") | \(adhoc.profile.host):\(adhoc.port)/\(adhoc.profile.database) | \(pugshop.profile.host) \(pugshop.profile.clusterIdentifier)")
        password.close()

        // One AWS gives no endpoint yet can't be used, and says why.
        let staging = editor()
        let stagingChooser = await choose(in: staging)
        stagingChooser?.selectedClusterID = "pugshop-staging"
        let noEndpoint = stagingChooser?.selectionNote
        let stagingChoice = stagingChooser?.choice
        check("editors: redshift: a cluster AWS gives no endpoint yet can’t be chosen, and the sheet says to refresh once it’s available",
              stagingChoice == nil && noEndpoint == "AWS gives the cluster “pugshop-staging” no endpoint yet (its status is “creating”). Refresh once it’s available.",
              noEndpoint ?? "no note")
        staging.finishChoosingCluster(nil)
        staging.close()

        // Without AWS keys, a Region or a secret access key: what's missing is said, and AWS isn't asked.
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let counting: RedshiftConnectionClusterChooserModel.Loader = { _ in
            asked.withLock { $0 += 1 }
            return SampleRedshiftChooser.directory
        }
        let noKeys = editor { $0.awsKeys = .none }
        let noKeysState = await choose(in: noKeys, with: counting)?.state
        let noRegion = editor { $0.profile.region = "" }
        let noRegionState = await choose(in: noRegion, with: counting)?.state
        let noSecret = editor { $0.awsSecretAccessKey = "" }
        let noSecretState = await choose(in: noSecret, with: nil)?.state
        check("editors: redshift: Choose Cluster… without AWS keys, a Region or a secret access key says what’s missing, and asks AWS nothing",
              noKeysState == .failed(RedshiftConnectionClusterChooserModel.noKeys)
                  && noRegionState == .failed("Choose the AWS Region on the Connection tab: Choose Cluster… lists the clusters and workgroups in it.")
                  && noSecretState == .failed("Enter the secret access key for AKIA… in the connection’s AWS settings.") && asked.withLock { $0 } == 0,
              "\(String(describing: noKeysState)) | \(String(describing: noRegionState)) | \(String(describing: noSecretState))")
        for made in [noKeys, noRegion, noSecret] { made.close() }

        // AWS refusing one list, both, or out of reach.
        func denied(_ action: String) -> AWSServiceError {
            AWSServiceError(code: "AccessDeniedException", message: "User: arn:aws:iam::123456789012:user/pug is not authorized to perform: \(action) on resource: *",
                            status: 400, action: action, region: SampleRedshiftChooser.region)
        }
        let region = SampleRedshiftChooser.region
        let clustersDenied = denied(RedshiftAWSDirectory.clustersAction), workgroupsDenied = denied(RedshiftAWSDirectory.workgroupsAction)
        let oneRefused = editor()
        let oneChooser = await choose(in: oneRefused) { _ in
            RedshiftAWSDirectory(region: region, clusters: SampleRedshiftChooser.clusters, workgroupsFailure: workgroupsDenied)
        }
        let bothRefused = editor()
        let bothState = await choose(in: bothRefused) { _ in
            RedshiftAWSDirectory(region: region, clustersFailure: clustersDenied, workgroupsFailure: workgroupsDenied)
        }?.state
        let offline = DatabaseError.connection(message: "PuggleDB couldn’t reach AWS at redshift.us-west-2.amazonaws.com: The Internet connection appears to be offline.")
        let unreachable = editor()
        let unreachableState = await choose(in: unreachable) { _ in
            RedshiftAWSDirectory(region: region, clustersFailure: offline,
                                 workgroupsFailure: DatabaseError.connection(message: "PuggleDB couldn’t reach AWS at redshift-serverless.us-west-2.amazonaws.com: "
                                                                                 + "The Internet connection appears to be offline."))
        }?.state
        check("editors: redshift: a list AWS refused leaves the other listed, naming the action to allow; both refused name both; AWS out of reach is said once",
              oneChooser?.state == .loaded && oneChooser?.directory.clusters.count == 3 && oneChooser?.directory.problem
                  == "The Serverless workgroups aren’t listed. These AWS keys aren’t allowed to call redshift-serverless:ListWorkgroups. Ask whoever manages "
                      + "the AWS account to allow it for the user or role the keys belong to."
                  && bothState == .failed("These AWS keys aren’t allowed to list the region’s clusters or workgroups. Ask whoever manages the AWS account to allow "
                      + "redshift:DescribeClusters and redshift-serverless:ListWorkgroups for the user or role the keys belong to.")
                  && unreachableState == .failed(offline.errorDescription ?? ""),
              "\(oneChooser?.directory.problem ?? "no problem") | \(String(describing: bothState)) | \(String(describing: unreachableState))")
        for made in [oneRefused, bothRefused, unreachable] { made.close() }

        // Pressed before the keychain answers: the saved secret access key is waited for, then AWS is asked with it.
        let profile = RedshiftProfile(name: "Self-Test Choose Cluster", host: "", user: "pug", region: SampleRedshiftChooser.region,
                                      authentication: .iam(RedshiftIAMSettings(databaseUser: "pug")),
                                      aws: RedshiftAWSSettings(credentials: .accessKey(accessKeyID: "AKIASAVEDKEY")))
        let saved = SavedConnection(redshift: profile)
        let store = SelfTestSecretStore()
        try? await store.setSecrets(ConnectionSecrets(awsSecretAccessKey: "saved secret"), for: saved.id)
        await store.hold(true)
        let (_, waiting) = redshiftEditor(saved, store: store, app: app)
        let secretsAsked = OSAllocatedUnfairLock(initialState: [String]())
        waiting.clusterLoader = { context in
            secretsAsked.withLock { $0.append(context.secrets.awsSecretAccessKey ?? "none") }
            return SampleRedshiftChooser.directory
        }
        waiting.chooseCluster()
        try? await Task.sleep(for: .milliseconds(150))
        let before = waiting.clusterChooser != nil
        await store.hold(false)
        _ = await waitFor(5) { waiting.clusterChooser != nil }
        waiting.clusterChooser?.load()
        _ = await waitFor(5) { waiting.clusterChooser.map { $0.state != .loading } ?? true }
        let waitedState = waiting.clusterChooser.map { "\($0.state)" } ?? "no Choose Cluster… sheet"
        let used = secretsAsked.withLock { $0 }
        check("editors: redshift: Choose Cluster… pressed before the keychain answers waits for the saved secret access key, and lists with it",
              !before && used == ["saved secret"] && waiting.clusterChooser?.state == .loaded,
              "\(before ? "shown" : "not shown") before the keychain answered; \(waitedState); asked \(used.count) times")
        waiting.finishChoosingCluster(nil)
        waiting.close()
    }

    // MARK: Test Connection

    private static func checkRedshiftEditorTest(app: AppModel) async {
        func editor(_ ending: SelfTestRedshiftConnector.Ending, _ setUp: (inout RedshiftConnectionDraft) -> Void = { _ in }) -> RedshiftConnectionEditorState {
            var draft = RedshiftConnectionDraft()
            draft.profile.host = redshiftCluster
            draft.profile.user = "pug"
            draft.password = "pw"
            setUp(&draft)
            return RedshiftConnectionEditorState(app: app, draft: draft, isNew: true, connector: SelfTestRedshiftConnector(ending), environment: [:])
        }
        func run(_ editor: RedshiftConnectionEditorState, until last: ConnectionTestStep.Kind) async -> Bool {
            editor.test()
            // Each step is told to the editor on its own: the last may come a moment after the result.
            return await waitFor(10) {
                !editor.isTesting && (editor.testResult != nil || editor.testFailure != nil)
                    && editor.testSteps.contains { $0.kind == last && $0.outcome != .running }
            }
        }
        func titles(_ editor: RedshiftConnectionEditorState) -> [String] {
            editor.testSteps.map { editor.stepTitle($0.kind) ?? ConnectionTestSheet.title($0.kind) }
        }
        // The steps as Amazon Redshift's connector reports them: those that don't apply skipped, `discovering` always.
        func ran(_ kind: ConnectionTestStep.Kind, _ detail: String) -> [ConnectionTestStep] {
            [ConnectionTestStep(kind: kind, outcome: .running, detail: detail + "…"), ConnectionTestStep(kind: kind, outcome: .succeeded, detail: detail + ".")]
        }
        func skipped(_ kinds: ConnectionTestStep.Kind...) -> [ConnectionTestStep] {
            kinds.map { ConnectionTestStep(kind: $0, outcome: .skipped, detail: "Not needed.") }
        }
        let place = "\(redshiftCluster):5439"
        let signedIn = ran(.connecting, "Connected to \(place) with TLS 1.3") + ran(.authenticating, "Signed in as pug with a SHA-256 password digest")
            + skipped(.discovering) + ran(.serverVersion, "Amazon Redshift 1.0.77467") + ran(.listingDatabases, "Found 4 databases")
        let databases = ["dev", "padb_harvest", "shop", "sales"]

        // A password, to a host: the steps that apply, in Redshift's words; the server summed up; the databases offered.
        let connected = editor(.connected(skipped(.tunneling, .awsCredentials, .resolving, .awsSecret, .iamToken) + signedIn, databases))
        let tested = await run(connected, until: .listingDatabases)
        let listed = titles(connected)
        let summary = connected.testResult.map { RedshiftConnectionEditorView.summary($0) } ?? ""
        let offered = connected.databasesToOffer
        connected.open(database: "shop")
        check("editors: redshift: Test Connection lists the steps that apply in Redshift’s words, sums up the server, and offers the databases it found to start in",
              tested && connected.testFailure == nil
                  && listed == ["Reaching the cluster", "Signing in", "Reading Amazon Redshift’s version", "Listing the databases you can use"]
                  && summary == "Amazon Redshift 1.0.77467, TLS 1.3" && offered == ["shop", "sales"]
                  && connected.draft.makeProfile().database == "shop" && connected.databasesToOffer.isEmpty && connected.hasChanges
                  && RedshiftSignInPrompter.testCancellers[connected.draft.profile.id] == nil,
              "\(listed) \(summary) \(offered) \(connected.testFailure ?? "")")
        connected.close()

        // Single sign-on through IAM without a host: the sign-in first, then the endpoint AWS gives the role's credentials.
        let federated = editor(.connected(skipped(.tunneling, .awsCredentials, .awsSecret)
                                              + ran(.iamToken, "Signed in to the identity provider and got temporary credentials for pug")
                                              + ran(.resolving, "AWS gave the endpoint \(place)") + signedIn, databases)) { draft in
            draft.signIn = .browserSSO
            draft.sso = RedshiftSSOSettings(kind: .saml, loginURL: "https://login.pugshop.example/app/aws/sso/saml")
            draft.profile.host = ""
            draft.profile.clusterIdentifier = "examplecluster"
            draft.profile.region = "us-west-2"
        }
        let federatedTested = await run(federated, until: .listingDatabases)
        let federatedListed = titles(federated)
        check("editors: redshift: Test Connection of a single sign-on through IAM without a host lists the sign-in, then the endpoint AWS gave",
              federatedTested && federated.testFailure == nil
                  && federatedListed == ["Signing in with your identity provider", "Looking up the endpoint in AWS", "Reaching the cluster", "Signing in",
                                         "Reading Amazon Redshift’s version", "Listing the databases you can use"],
              "\(federatedListed) \(federated.testFailure ?? "")")
        federated.close()

        // Nothing took the connection, or nothing answered: the connector's sentence goes on with AWS's word on the
        // cluster or workgroup, or else what can keep one from connections; the editor adds what that doesn't say.
        let refusedSentence = "Couldn’t reach \(place): connection refused. A paused cluster takes no connections until it’s resumed, and one that takes "
            + "connections only from its VPC needs an SSH tunnel or a VPN."
        let refused = editor(.failed(.connecting, refusedSentence))
        _ = await run(refused, until: .connecting)
        let silentSentence = "Couldn’t reach \(redshiftWorkgroup):5439 within 30 seconds: the server didn’t answer. If the workgroup takes connections "
            + "only from its VPC, connect through an SSH tunnel or a VPN."
        let silent = editor(.failed(.connecting, silentSentence)) { draft in
            draft.profile.host = redshiftWorkgroup
            draft.profile.deployment = .serverless
        }
        _ = await run(silent, until: .connecting)
        let pausedSentence = "Couldn’t reach \(place): connection refused. The Amazon Redshift cluster “examplecluster” is paused, so it takes no "
            + "connections. Resume it, then connect again."
        let paused = editor(.failed(.connecting, pausedSentence)) { draft in
            draft.awsKeys = .accessKey
            draft.accessKeyID = "AKIAPUGGLEDBEDITOR01"
            draft.awsSecretAccessKey = "aws-s3cret"
        }
        _ = await run(paused, until: .connecting)
        // Without a host, the sentence names the endpoint AWS gave.
        let found = editor(.failed(.connecting, refusedSentence)) { draft in
            draft.signIn = .iam
            draft.awsKeys = .accessKey
            draft.accessKeyID = "AKIAPUGGLEDBEDITOR01"
            draft.awsSecretAccessKey = "aws-s3cret"
            draft.profile.host = ""
            draft.profile.clusterIdentifier = "examplecluster"
            draft.profile.region = "us-west-2"
        }
        _ = await run(found, until: .connecting)
        let portAdvice = "Nothing takes connections there. Check the host and the port: a cluster takes connections on port 5439 unless it was made with another."
        check("editors: redshift: a Test Connection nothing took or answered adds only what the connector’s sentence doesn’t say: the port, the security group",
              refused.testFailure == refusedSentence && refused.testAdvice == portAdvice && silent.testFailure == silentSentence
                  && silent.testAdvice == "Nothing answered there. Check that the workgroup’s security group lets this Mac in on port 5439."
                  && paused.testFailure == pausedSentence && paused.testAdvice == portAdvice && found.testAdvice == portAdvice,
              [refused, silent, paused, found].map { $0.testAdvice ?? "no advice" }.joined(separator: " | "))
        for made in [refused, silent, paused, found] { made.close() }

        // Failing before the endpoint, even in the same words: no advice.
        let provider = editor(.failed(.iamToken, "Couldn’t reach the identity provider: connection refused.")) { draft in
            draft.signIn = .browserSSO
            draft.sso = RedshiftSSOSettings(kind: .saml, loginURL: "https://login.pugshop.example/app/aws/sso/saml")
        }
        _ = await run(provider, until: .iamToken)
        check("editors: redshift: a Test Connection that failed before reaching the endpoint gives no advice",
              provider.testFailure == "Couldn’t reach the identity provider: connection refused." && provider.testAdvice == nil,
              "\(provider.testFailure ?? "nothing") | \(provider.testAdvice ?? "no advice")")
        provider.close()

        // The connector itself, to a port of this Mac nothing listens on: nothing leaves the Mac.
        if let port = RedshiftSelfTestIdentityProvider.freePort() {
            var draft = RedshiftConnectionDraft()
            draft.profile.host = "127.0.0.1"
            draft.port = String(port)
            draft.profile.user = "pug"
            draft.password = "pw"
            draft.profile.sslMode = .disable
            let standIn = RedshiftConnectionEditorState(app: app, draft: draft, isNew: true, connector: RedshiftConnector(), environment: [:])
            _ = await run(standIn, until: .connecting)
            check("editors: redshift: Test Connection to the local stand-in when nothing listens says to start it, after the connector’s sentence",
                  standIn.testFailure?.hasPrefix("Couldn’t reach 127.0.0.1:\(port): connection refused.") == true && standIn.testSteps.map(\.kind) == [.connecting]
                      && standIn.testAdvice == "Nothing takes connections there. Check that the Redshift stand-in is running on this Mac, and that the port is the "
                          + "one it listens on.",
                  "\(standIn.testFailure ?? "nothing") | \(standIn.testAdvice ?? "no advice") | \(standIn.testSteps.map(\.kind.rawValue))")
            standIn.close()
        } else {
            check("editors: redshift: Test Connection to the local stand-in when nothing listens says to start it, after the connector’s sentence", false,
                  "no port of this Mac was free")
        }

        // A sign-in waiting for the person: the waiting sheet's Cancel stops the test.
        let waiting = editor(.waits)
        let id = waiting.draft.profile.id
        waiting.test()
        let registered = await waitFor(5) { RedshiftSignInPrompter.testCancellers[id] != nil && waiting.testSteps.contains { $0.kind == .iamToken } }
        RedshiftSignInPrompter.cancel(id)
        let stopped = await waitFor(5) { !waiting.isTesting }
        check("editors: redshift: Cancel on a sign-in’s waiting sheet stops Test Connection, and nothing is left to stop after",
              registered && stopped && waiting.testFailure == "Stopped." && RedshiftSignInPrompter.testCancellers[id] == nil,
              "registered \(registered), \(waiting.testFailure ?? "still testing")")
        waiting.close()
    }

    // MARK: Live: Choose Cluster… on the stand-in's fake AWS

    /// The live self-test's "connect" area: Choose Cluster… against the local Redshift stand-in's fake AWS endpoint, signed
    /// with the run's test keys as an IAM sign-in signs. It lists the stand-in's clusters (`DescribeClusters`), the paused
    /// one with its state, and its workgroup (`ListWorkgroups`), each with its endpoint; choosing the available cluster
    /// fills in its endpoint, port, database and the cluster identifier IAM asks for. Keys from an AWS profile that takes
    /// on the role the stand-in lets only COPY and UNLOAD (AWS STS's `AssumeRole`, through the AWS folder) are refused both
    /// lists, and the sheet names both actions to allow. Check names start "redshift live connect".
    static func checkRedshiftLiveConnect(_ run: RedshiftLiveRun) async {
        let environment = ProcessInfo.processInfo.environment
        let line = DebugLaunchOptions.redshiftStandIn
        let endpoint = AWSServiceEndpoints.override ?? line?.awsURL ?? environment["PUGGLEDB_LIVE_REDSHIFT_AWS"].flatMap(URL.init(string:))
        let keys = DebugLaunchOptions.redshiftTestKeys
            ?? environment["PUGGLEDB_LIVE_REDSHIFT_AWS_ACCESS_KEY_ID"].flatMap { id in
                environment["PUGGLEDB_LIVE_REDSHIFT_AWS_SECRET_ACCESS_KEY"].map { (accessKeyID: id, secretAccessKey: $0) }
            }
        guard let endpoint, ["127.0.0.1", "localhost", "::1"].contains(endpoint.host ?? ""),
              let key = keys?.accessKeyID, !key.isEmpty, let secret = keys?.secretAccessKey, !secret.isEmpty else {
            check("redshift live connect: the run has the stand-in’s fake AWS endpoint on this Mac and its test keys", false,
                  AWSServiceEndpoints.override?.absoluteString ?? "no fake AWS endpoint")
            return
        }
        let endpointBefore = AWSServiceEndpoints.override
        AWSServiceEndpoints.override = endpoint
        defer { AWSServiceEndpoints.override = endpointBefore }
        let region = line.map(\.region).flatMap { $0.isEmpty ? nil : $0 } ?? environment["PUGGLEDB_LIVE_REDSHIFT_REGION"] ?? "us-east-1"
        let provisioned = line?.endpoints.filter { $0.deployment == RedshiftDeployment.provisioned.rawValue } ?? []
        let available = provisioned.first(where: \.isAvailable)
        let paused = provisioned.first { $0.status.lowercased() == "paused" }
        let workgroup = line?.endpoints.first { $0.deployment == RedshiftDeployment.serverless.rawValue }

        var draft = RedshiftConnectionDraft()
        draft.signIn = .iam
        draft.profile.user = "puggle"
        draft.awsKeys = .accessKey
        draft.accessKeyID = key
        draft.awsSecretAccessKey = secret
        draft.profile.region = region
        let editor = RedshiftConnectionEditorState(app: run.app, draft: draft, isNew: true, environment: [:])
        defer { editor.close() }
        editor.chooseCluster()
        guard let chooser = editor.clusterChooser else {
            check("redshift live connect: Choose Cluster… opens its sheet", false)
            return
        }
        chooser.load()
        let answered = await waitFor(30) { chooser.state != .loading }
        let clusters = chooser.directory.clusters, workgroups = chooser.directory.workgroups
        let listedAvailable = clusters.first { $0.identifier == available?.target }
        let listedPaused = clusters.first { $0.identifier == paused?.target }
        let listedWorkgroup = workgroups.first { $0.name == workgroup?.target }
        check("redshift live connect: Choose Cluster… lists the stand-in’s clusters, the paused one with its state, and its workgroup, with their endpoints, "
                  + "from its fake AWS endpoint with the test keys",
              answered && chooser.state == .loaded && chooser.directory.problem == nil && chooser.directory.region == region
                  && available != nil && listedAvailable?.address == available?.host && listedAvailable?.isAvailable == true
                  && (paused == nil || listedPaused?.isPaused == true) && workgroup != nil && listedWorkgroup?.address == workgroup?.host,
              "\(chooser.state) \(clusters.map { "\($0.identifier) \($0.status) \($0.address ?? "no endpoint")" }) "
                  + "\(workgroups.map { "\($0.name) \($0.status) \($0.address ?? "no endpoint")" }) \(chooser.directory.problem ?? "")")

        if let listedAvailable {
            chooser.selectedClusterID = listedAvailable.identifier
            editor.finishChoosingCluster(chooser.choice)
        } else {
            editor.finishChoosingCluster(nil)
        }
        let made = editor.draft.makeProfile()
        check("redshift live connect: choosing the available cluster fills in its endpoint, port and database, and the cluster identifier IAM asks for",
              listedAvailable != nil && made.host == listedAvailable?.address && made.port == (listedAvailable?.port ?? RedshiftProfile.defaultPort)
                  && made.database == (listedAvailable?.databaseName ?? RedshiftProfile.defaultDatabase) && made.deployment == .provisioned
                  && made.clusterIdentifier == listedAvailable?.identifier,
              "\(made.host):\(made.port)/\(made.database) \(made.clusterIdentifier)")

        await checkRedshiftLiveConnectRefused(app: run.app, region: region, key: key, secret: secret, account: line?.account ?? "", environment: environment)
    }

    /// Keys from an AWS profile that takes on the stand-in's COPY and UNLOAD role, which may list nothing: Choose Cluster…
    /// names both actions to allow. The AWS folder is one of the self-test's own, kept with defaults of its own.
    private static func checkRedshiftLiveConnectRefused(app: AppModel, region: String, key: String, secret: String, account: String,
                                                        environment: [String: String]) async {
        let role = environment["PUGGLEDB_LIVE_REDSHIFT_COPY_ROLE"].flatMap { $0.isEmpty ? nil : $0 }
            ?? "arn:aws:iam::\(account.isEmpty ? "123456789012" : account):role/puggledb-copy"
        let suite = "PuggleDB.SelfTest.RedshiftLiveConnect.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("puggledb-redshift-live-aws-\(UUID().uuidString)", isDirectory: true)
        let aws = base.appendingPathComponent(".aws", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: base)
        }
        try? FileManager.default.createDirectory(at: aws, withIntermediateDirectories: true)
        try? Data("[default]\nregion = \(region)\n\n[profile copy]\nrole_arn = \(role)\nsource_profile = default\nregion = \(region)\n".utf8)
            .write(to: aws.appendingPathComponent("config"))
        try? Data("[default]\naws_access_key_id = \(key)\naws_secret_access_key = \(secret)\n".utf8).write(to: aws.appendingPathComponent("credentials"))
        let folder = RedshiftConnectionAWSFolder(defaults: defaults)
        var given = true
        do { try folder.give(aws) } catch { given = false }

        var draft = RedshiftConnectionDraft()
        draft.signIn = .iam
        draft.profile.user = "puggle"
        draft.awsKeys = .profile
        draft.awsProfileName = "copy"
        let editor = RedshiftConnectionEditorState(app: app, draft: draft, isNew: true, environment: [:], awsFolder: folder)
        defer { editor.close() }
        editor.chooseCluster()
        editor.clusterChooser?.load()
        _ = await waitFor(30) { editor.clusterChooser.map { $0.state != .loading } ?? true }
        let state = editor.clusterChooser?.state
        check("redshift live connect: keys from an AWS profile whose role may only COPY and UNLOAD are refused both lists, and Choose Cluster… names both "
                  + "actions to allow",
              given && state == .failed("These AWS keys aren’t allowed to list the region’s clusters or workgroups. Ask whoever manages the AWS account to allow "
                  + "redshift:DescribeClusters and redshift-serverless:ListWorkgroups for the user or role the keys belong to."),
              given ? state.map { "\($0)" } ?? "no Choose Cluster… sheet" : "the AWS folder made for the check couldn’t be given")
    }
}

/// A made-up Amazon Redshift connector that reaches nothing: each test reports the steps and sentences Amazon Redshift's
/// connector would, and ends as told.
private nonisolated final class SelfTestRedshiftConnector: RelationalConnecting {
    enum Ending: Sendable {
        /// Signed in, reporting these steps, and finding these databases.
        case connected([ConnectionTestStep], [String])
        /// Failed at this step, with this sentence.
        case failed(ConnectionTestStep.Kind, String)
        /// Signing in, waiting for the person until the test is stopped.
        case waits
    }

    let ending: Ending

    init(_ ending: Ending) {
        self.ending = ending
    }

    func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        guard saved.redshift != nil else { throw DatabaseError.configuration(message: "This connection isn’t an Amazon Redshift connection.") }
        switch ending {
        case .connected(let steps, let databases):
            steps.forEach(progress)
            return RelationalTestResult(serverDescription: "Amazon Redshift 1.0.77467", tlsVersion: "TLS 1.3", databases: databases)
        case .failed(let kind, let sentence):
            progress(ConnectionTestStep(kind: .tunneling, outcome: .skipped, detail: "Not needed."))
            progress(ConnectionTestStep(kind: kind, outcome: .running, detail: "Working…"))
            progress(ConnectionTestStep(kind: kind, outcome: .failed, detail: sentence))
            throw DatabaseError.connection(message: sentence)
        case .waits:
            progress(ConnectionTestStep(kind: .tunneling, outcome: .skipped, detail: "Not needed."))
            progress(ConnectionTestStep(kind: .iamToken, outcome: .running, detail: "Signing in to the identity provider in the browser…"))
            try await Task.sleep(for: .seconds(30))
            throw DatabaseError.connection(message: "The self-test’s sign-in was never finished.")
        }
    }

    func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        throw DatabaseError.connection(message: "The self-test’s Amazon Redshift can’t be reached.")
    }
}
#endif
