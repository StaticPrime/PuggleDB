#if DEBUG
import AppKit
import PuggleDBKit
import SwiftUI

/// Snowflake's part of the editor checks (SelfTest+ConnectionEditors.swift), with the made-up account (`SampleSnowflake`)
/// and a keychain of the self-test's own: each sign-in's secrets saved and read back, a keychain that can't be read, the
/// tokens Snowflake gave kept only for the same account, user and sign-in; links and connection strings pasted on the
/// paste page, in the Account field and in the connection string sheet, and a link handed to the copy an update opens;
/// and Test Connection offering the databases it found. Check names start with "editors: snowflake".
extension SelfTest {
    static func checkSnowflakeEditors(app: AppModel) async {
        await checkSnowflakeEditorSecrets(app: app)
        await checkSnowflakeEditorStrings(app: app)
        await checkSnowflakeEditorHandoff(app: app)
        await checkSnowflakeEditorTest(app: app)
    }

    // MARK: Secrets

    /// An editor of a saved connection in an app of its own, whose keychain is `store`.
    private static func snowflakeEditor(_ saved: SavedConnection, store: SelfTestSecretStore, app: AppModel) -> (app: AppModel, editor: SnowflakeConnectionEditorState) {
        let own = AppModel(store: nil, secrets: store, connector: app.connector, defaults: DebugLaunchOptions.sampleDefaults,
                           initialLibrary: ConnectionLibrary(connections: [saved]), relationalConnectors: [.snowflake: SampleSnowflake.connector])
        return (own, SnowflakeConnectionEditorState(app: own, draft: SnowflakeConnectionDraft(saved: saved), isNew: false, connector: SampleSnowflake.connector))
    }

    private static func checkSnowflakeEditorSecrets(app: AppModel) async {
        let tunnel = SSHSettings(host: "bastion.pugshop.example", username: "pug")
        let proxy = ProxySettings(host: "proxy.pugshop.example", port: 3128, username: "pug")
        func profile(_ authentication: SnowflakeAuthentication) -> SnowflakeProfile {
            SnowflakeProfile(name: "Self-Test Snowflake Keychain", color: .blue, account: "pugshop-main", user: "PUG", authentication: authentication,
                             database: "SHOP", transport: .ssh, ssh: tunnel, proxy: proxy)
        }
        let key = Data("-----BEGIN PRIVATE KEY-----\nMIIE\n-----END PRIVATE KEY-----\n".utf8)

        // Each sign-in's secrets, saved and read back with SSH's and the proxy's.
        let methods: [(SnowflakeSignInMethod, SnowflakeAuthentication, (inout SnowflakeConnectionDraft) -> Void, ConnectionSecrets)] = [
            (.password, .password, { $0.password = "pw-s3cret" }, ConnectionSecrets(password: "pw-s3cret")),
            (.mfaPasscode, .passwordWithMFA(.passcode), { $0.password = "mfa-s3cret" }, ConnectionSecrets(password: "mfa-s3cret")),
            (.keyPair, .keyPair(keyFileName: "rsa_key.p8"), { draft in
                draft.privateKey = key
                draft.privateKeyPassphrase = "key-s3cret"
            }, ConnectionSecrets(privateKey: key, privateKeyPassphrase: "key-s3cret")),
            (.programmaticAccessToken, .programmaticAccessToken, { $0.programmaticAccessToken = "pat-s3cret" }, ConnectionSecrets(programmaticAccessToken: "pat-s3cret")),
            (.snowflakeOAuth, .oauth(SnowflakeOAuthSettings(provider: .snowflake, clientID: "puggle")), { $0.clientSecret = "client-s3cret" },
             ConnectionSecrets(clientSecret: "client-s3cret")),
        ]
        var wrong: [String] = []
        for (method, authentication, fill, own) in methods {
            let saved = SavedConnection(snowflake: profile(authentication))
            let store = SelfTestSecretStore()
            let (_, editor) = snowflakeEditor(saved, store: store, app: app)
            _ = await waitFor(5) { !editor.isReadingSecrets }
            fill(&editor.draft)
            editor.draft.sshPassword = "ssh-s3cret"
            editor.draft.proxyPassword = "proxy-s3cret"
            let resaved = await editor.save()
            var expected = own
            expected.sshPassword = "ssh-s3cret"
            expected.proxyPassword = "proxy-s3cret"
            let held = await store.held(for: saved.id)
            editor.close()
            let (_, reopened) = snowflakeEditor(saved, store: store, app: app)
            _ = await waitFor(5) { !reopened.isReadingSecrets }
            let back = reopened.draft.secrets
            reopened.close()
            if resaved == nil || held != expected || back != expected || reopened.hasChanges {
                wrong.append("\(method.rawValue): saved \(resaved != nil), kept \(snowflakeSecretKinds(held)), read back \(snowflakeSecretKinds(back))")
            }
        }
        check("editors: snowflake: each way of signing in saves its own secret with SSH’s and the proxy’s in the keychain, and reads them back when edited",
              wrong.isEmpty, wrong.joined(separator: "; "))

        // A keychain that can't be read: saving keeps what's stored, the sentence says so, and Try Again reads it.
        let saved = SavedConnection(snowflake: profile(.keyPair(keyFileName: "rsa_key.p8")))
        let store = SelfTestSecretStore()
        let all = ConnectionSecrets(sshPassword: "ssh-s3cret", proxyPassword: "proxy-s3cret", privateKey: key, privateKeyPassphrase: "key-s3cret")
        try? await store.setSecrets(all, for: saved.id)
        await store.refuse(true)
        let (own, locked) = snowflakeEditor(saved, store: store, app: app)
        _ = await waitFor(5) { locked.secretsProblem != nil }
        let said = locked.secretsProblem ?? ""
        locked.draft.profile.color = .purple
        let recolored = await locked.save()
        let untouched = await store.held(for: saved.id)
        check("editors: snowflake: saving while the keychain can’t be read keeps the saved key and passwords, and the editor says so",
              said == "The self-test’s keychain can’t be read. Saving keeps the passwords, keys and tokens stored there, except any typed here."
                  && recolored?.color == .purple && own.library[saved.id]?.color == .purple && untouched == all,
              said.isEmpty ? "nothing said" : said + " | kept \(snowflakeSecretKinds(untouched))")
        await store.refuse(false)
        locked.readSecrets()
        _ = await waitFor(5) { !locked.isReadingSecrets && locked.draft.privateKey != nil }
        check("editors: snowflake: …and Try Again reads them once the keychain gives them",
              locked.secretsProblem == nil && locked.draft.privateKey == key && locked.draft.privateKeyPassphrase == "key-s3cret" && locked.draft.sshPassword == "ssh-s3cret",
              locked.secretsProblem ?? "")
        // Another way of signing in: the key goes, the new sign-in's token and SSH's and the proxy's stay.
        locked.draft.signIn = .programmaticAccessToken
        locked.draft.programmaticAccessToken = "pat-s3cret"
        _ = await locked.save()
        let switched = await store.held(for: saved.id)
        locked.close()
        check("editors: snowflake: signing in another way saves that way’s secret and removes the old one’s, SSH’s and the proxy’s staying",
              switched == ConnectionSecrets(sshPassword: "ssh-s3cret", proxyPassword: "proxy-s3cret", programmaticAccessToken: "pat-s3cret"),
              snowflakeSecretKinds(switched))

        // The MFA token Snowflake gave stays while the account, user and sign-in do.
        let mfa = SavedConnection(snowflake: profile(.passwordWithMFA(.push)))
        let tokens = SelfTestSecretStore()
        try? await tokens.setSecrets(ConnectionSecrets(password: "pw-s3cret", mfaToken: "mfa-token"), for: mfa.id)
        let (_, recoloring) = snowflakeEditor(mfa, store: tokens, app: app)
        _ = await waitFor(5) { !recoloring.isReadingSecrets }
        recoloring.draft.profile.color = .green
        _ = await recoloring.save()
        let afterColor = await tokens.held(for: mfa.id)
        recoloring.close()
        let (_, renaming) = snowflakeEditor(mfa, store: tokens, app: app)
        _ = await waitFor(5) { !renaming.isReadingSecrets }
        renaming.draft.profile.user = "BISCUIT"
        _ = await renaming.save()
        let afterUser = await tokens.held(for: mfa.id)
        renaming.close()
        check("editors: snowflake: the MFA token Snowflake gave is kept while the account, user and way of signing in stay, and dropped for another user",
              afterColor.mfaToken == "mfa-token" && afterColor.password == "pw-s3cret" && afterUser.mfaToken == nil && afterUser.password == "pw-s3cret",
              "\(snowflakeSecretKinds(afterColor)) then \(snowflakeSecretKinds(afterUser))")
    }

    /// The kinds of secret held, by name (never what they are).
    private static func snowflakeSecretKinds(_ secrets: ConnectionSecrets) -> String {
        let kinds = SecretKind.allCases.filter { secrets[$0] != nil }.map(\.rawValue)
        return kinds.isEmpty ? "none" : kinds.joined(separator: ", ")
    }

    // MARK: Links and connection strings

    private static func checkSnowflakeEditorStrings(app: AppModel) async {
        // The paste page: a JDBC link and an account's address.
        let state = ConnectionManagerState(app: app)
        var pasted: [String] = []
        for (text, account, user, database) in [
            ("jdbc:snowflake://myorg-myaccount.snowflakecomputing.com/?user=JANE&db=SALES&warehouse=REPORTING_WH", "myorg-myaccount", "JANE", "SALES"),
            ("https://myorg-myaccount.snowflakecomputing.com", "myorg-myaccount", "", ""),
        ] {
            state.choose(.snowflake)
            state.pastedString = text
            state.continueFromPaste(.snowflake)
            if case .snowflakeEditor(let editor) = state.page {
                let profile = editor.draft.makeProfile()
                if profile.account != account || profile.user != user || profile.database != database || !editor.isNew {
                    pasted.append("\(text): \(SnowflakeConnectionString.format(profile))")
                }
                editor.close()
            } else {
                pasted.append("\(text): \(state.pasteProblem ?? "no editor")")
            }
        }
        check("editors: snowflake: the paste page takes a jdbc:snowflake:// link and an account’s https:// address", pasted.isEmpty, pasted.joined(separator: "; "))

        // The Account field and the connection string sheet fill in what a link names, with its password.
        let editor = SnowflakeConnectionEditorState(app: app, draft: SnowflakeConnectionDraft(), isNew: true, connector: SampleSnowflake.connector)
        editor.account.wrappedValue = "snowflake://JANE:pw-s3cret@myorg-myaccount/SALES/PUBLIC?warehouse=REPORTING_WH&role=ANALYST"
        let typed = editor.draft.makeProfile()
        check("editors: snowflake: a link pasted in the Account field fills in the account, user, database, schema, warehouse, role and password",
              typed.account == "myorg-myaccount" && typed.user == "JANE" && typed.database == "SALES" && typed.schema == "PUBLIC" && typed.warehouse == "REPORTING_WH"
                  && typed.role == "ANALYST" && editor.draft.password == "pw-s3cret", SnowflakeConnectionString.format(typed))
        var sheet = SnowflakeConnectionDraft()
        let used = (try? sheet.apply(connectionString: "snowflake://BISCUIT@127.0.0.1:16461/SHOP?account=puggle-shop&protocol=http&authenticator=programmatic_access_token")) != nil
        let link = sheet.connectionString
        let made = sheet.makeProfile()
        let round = (try? SnowflakeConnectionString.parse(link))?.profile
        check("editors: snowflake: the connection string sheet takes a link to a host of its own over plain HTTP, and the link it gives back reads the same, never with a secret",
              used && made.host == "127.0.0.1" && made.port == 16461 && !made.usesTLS && made.isLoopbackHost && made.account == "puggle-shop"
                  && sheet.signIn == .programmaticAccessToken && round?.host == made.host && round?.port == made.port && round?.account == made.account
                  && round?.authentication == made.authentication && !editor.draft.connectionString.contains("pw-s3cret"),
              link + " | " + editor.draft.connectionString)
        editor.close()
    }

    /// A snowflake:// link kept for the copy an update opens (`LaunchHandoff`) opens there as a link from another app does:
    /// in Snowflake's editor over the window in front, filled in, without the password the link had.
    private static func checkSnowflakeEditorHandoff(app: AppModel) async {
        let link = "snowflake://JANE:pw-s3cret@myorg-myaccount/SALES/PUBLIC?warehouse=REPORTING_WH&role=ANALYST"
        let kept = LaunchHandoff.connectionString(link).forNewCopy.flatMap(LaunchHandoff.init)
        let text = if case let .connectionString(text)? = kept { text } else { "" }
        guard let front = app.frontmostWindow, let window = front.window else {
            check("editors: snowflake: a window is in front to open a handed-over link over", false)
            return
        }
        ConnectionManager.closeIfOpen()
        _ = await waitFor { window.attachedSheet == nil }
        front.newConnection(fromConnectionString: text)
        _ = await waitFor { window.attachedSheet != nil && ConnectionManager.shownState != nil }
        var shown = "no Snowflake editor"
        var filled = false
        if case .snowflakeEditor(let editor)? = ConnectionManager.shownState?.page {
            let profile = editor.draft.makeProfile()
            shown = SnowflakeConnectionString.format(profile)
            filled = editor.isNew && profile.account == "myorg-myaccount" && profile.user == "JANE" && profile.database == "SALES" && profile.schema == "PUBLIC"
                && profile.warehouse == "REPORTING_WH" && profile.role == "ANALYST" && editor.draft.password.isEmpty
        }
        ConnectionManager.closeIfOpen()
        _ = await waitFor { window.attachedSheet == nil }
        check("editors: snowflake: a snowflake:// link handed to the copy an update opens opens Snowflake’s editor there, filled in, its password left out",
              filled && !text.isEmpty && !text.contains("pw-s3cret"), text + " → " + shown)
    }

    // MARK: Test Connection

    private static func checkSnowflakeEditorTest(app: AppModel) async {
        let editor = SnowflakeConnectionEditorState(app: app, draft: SnowflakeConnectionDraft(saved: SampleSnowflake.connection()), isNew: true,
                                                    connector: SampleSnowflake.connector)
        editor.draft.profile.database = ""
        editor.draft.password = "pw"
        editor.test()
        let tested = await waitFor(10) { !editor.isTesting && (editor.testResult != nil || editor.testFailure != nil) }
        let offered = editor.databasesToOffer
        let titles = editor.testSteps.map { SnowflakeConnectionEditorState.stepTitle($0.kind) ?? $0.kind.rawValue }
        editor.open(database: "SHOP")
        check("editors: snowflake: Test Connection on the made-up account names its steps in Snowflake’s words, and offers the databases it found to start in",
              tested && editor.testFailure == nil && titles.contains("Reaching the account") && offered == ["SHOP"] && editor.draft.makeProfile().database == "SHOP"
                  && editor.databasesToOffer.isEmpty && editor.hasChanges, "\(titles) \(offered) \(editor.testFailure ?? "")")
        editor.close()
    }
}
#endif
