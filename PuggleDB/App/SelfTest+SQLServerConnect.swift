#if DEBUG
import AppKit
import os
import PuggleDBKit
import SwiftUI

/// The Connect area's self-test checks: the SQL Server connection editor (every sign-in, the server's parts, checks on
/// each tab, secrets, Test Connection), connection strings and links, the Microsoft Entra ID sign-in screens, Entra's
/// errors in plain words, and Settings' SQL Server sections. `checkSQLServerConnectOnSample` runs in the main self-test
/// against the made-up `SampleSQLServer` (from `checkSQLServerShell`); `checkSQLServerConnect` runs in the SQL Server
/// self-test against a real server (see SelfTest+SQLServer.swift). Check names start with "sqlserver connect: ". Each
/// leaves the window as it found it, the Connection Manager closed and the connections it saved deleted; nothing opens
/// in the browser, and the clipboard is left alone (copies go on pasteboards of the checks’ own).
extension SelfTest {
    static func checkSQLServerConnect(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        await checkSQLServerConnectLive(app: app, connection: connection)
    }

    static func checkSQLServerConnectOnSample(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        guard let window = controller.window else { return }
        checkSQLServerConnectDrafts()
        checkSQLServerConnectStrings()
        checkSQLServerConnectValidation(app: app)
        await checkSQLServerConnectSaving(app: app)
        await checkSQLServerConnectTest(app: app)
        await checkSQLServerConnectManager(app: app, over: window)
        await checkSQLServerConnectSignIn(app: app)
        await checkSQLServerConnectSignInSettings(app: app)
        await checkSQLServerConnectPasswordChange(app: app, controller: controller, connection: connection)
        checkSQLServerConnectErrors()
        checkSQLServerConnectSettings()
    }

    // MARK: The draft

    /// Each sign-in's settings, the server's parts and pasting a connection string in the Server field.
    private static func checkSQLServerConnectDrafts() {
        let authentications: [SQLServerAuthentication] = [
            .sqlLogin(user: "pug"), .windows(user: "alice", domain: "PUGSHOP"), .kerberos(principal: "alice@PUGSHOP.EXAMPLE"), .kerberos(principal: nil),
            .entraInteractive(loginHint: "alice@pugshop.example"), .entraInteractive(loginHint: nil), .entraDeviceCode,
            .entraServicePrincipal(clientID: SQLServerConnectSamples.clientID, tenantID: "pugshop.onmicrosoft.com"), .entraAccessToken,
        ]
        let lost = authentications.filter { authentication in
            let saved = SavedConnection(sqlServer: SQLServerProfile(name: "Self-Test", host: "db.pugshop.example", authentication: authentication))
            return SQLServerConnectionDraft(saved: saved).makeProfile().authentication != authentication
        }
        check("sqlserver connect: every sign-in opens in the editor with its settings and is saved as it was",
              lost.isEmpty, lost.map(\.displayName).joined(separator: ", "))

        var draft = SQLServerConnectionDraft()
        draft.user = "pug"
        draft.signIn = .windows
        draft.windowsUser = "CORP\\alice"
        let windows = draft.authentication
        draft.signIn = .sqlLogin
        check("sqlserver connect: switching the sign-in keeps what was typed for each, and CORP\\alice is a domain and a user",
              windows == .windows(user: "alice", domain: "CORP") && draft.authentication == .sqlLogin(user: "pug"), "\(windows)")

        draft.profile.host = " tcp:db.pugshop.example,1500 "
        let withPort = draft.serverParts()
        draft.profile.host = "db.pugshop.example\\SQLEXPRESS"
        let withInstance = draft.serverParts()
        let profile = draft.makeProfile()
        draft.tidyServer()
        let tidied = (draft.profile.host, draft.instance)
        draft.profile.host = "[2001:db8::1]"
        let address = draft.serverParts().host
        draft.profile.kind = .azureSQL
        let azureInstance = draft.serverParts().instance
        check("sqlserver connect: the Server field takes tcp:host,port and host\\instance, and Azure SQL Database has no instances",
              withPort == ("db.pugshop.example", "1500", "") && withInstance == ("db.pugshop.example", "", "SQLEXPRESS")
                  && profile.host == "db.pugshop.example" && profile.instanceName == "SQLEXPRESS" && profile.port == nil
                  && tidied == ("db.pugshop.example", "SQLEXPRESS") && address == "2001:db8::1" && azureInstance.isEmpty,
              "\(withPort) \(withInstance) \(tidied) \(address)")

        // A mark typed after the comma or backslash joins it into one character, which the server and a connection
        // string still read as the comma or backslash.
        let accent = "\u{301}"
        var marked = SQLServerConnectionDraft()
        marked.profile.host = "db.pugshop.example," + accent + "1500"
        let markedPort = marked.serverParts()
        marked.profile.host = "db.pugshop.example\\" + accent + "SALES"
        let markedInstance = marked.serverParts()
        marked.signIn = .windows
        marked.windowsUser = "CORP\\" + accent + "alice"
        let markedUser = marked.authentication
        check("sqlserver connect: a comma or backslash with a mark after it still parts the server from its port or instance, and the domain from the user",
              markedPort.host == "db.pugshop.example" && markedPort.port.unicodeScalars.elementsEqual((accent + "1500").unicodeScalars)
                  && markedInstance.host == "db.pugshop.example" && markedInstance.instance.unicodeScalars.elementsEqual((accent + "SALES").unicodeScalars)
                  && markedUser == .windows(user: accent + "alice", domain: "CORP"),
              "\(markedPort) \(markedInstance) \(markedUser)")

        var pasted = SQLServerConnectionDraft()
        pasted.typeHost(#"Server=tcp:db.pugshop.example,1500;Database=pugshop;User ID=pug;Password="se;cret";Encrypt=Strict"#)
        var typed = SQLServerConnectionDraft()
        typed.profile.host = ""
        for character in "sqlserver://db" { typed.typeHost(typed.profile.host + String(character)) }
        check("sqlserver connect: a connection string pasted in the Server field fills in the form, but typing one doesn't",
              pasted.profile.host == "db.pugshop.example" && pasted.port == "1500" && pasted.profile.database == "pugshop" && pasted.user == "pug"
                  && pasted.password == "se;cret" && pasted.profile.encryption == .strict && typed.profile.host == "sqlserver://db",
              "\(pasted.profile.host) \(pasted.port) \(typed.profile.host)")
    }

    // MARK: Connection strings

    /// Every form of connection string fills in the form; the string the editor writes reads back the same.
    private static func checkSQLServerConnectStrings() {
        func applied(_ text: String, to start: SQLServerConnectionDraft = SQLServerConnectionDraft()) -> SQLServerConnectionDraft? {
            var draft = start
            return (try? draft.apply(connectionString: text)) != nil ? draft : nil
        }
        let odbc = applied("Driver={ODBC Driver 18 for SQL Server};Server=tcp:db.pugshop.example,1433;Database=pugshop;UID=pug;PWD={p;w};Encrypt=yes;TrustServerCertificate=yes")
        let jdbc = applied(#"jdbc:sqlserver://db.pugshop.example\SQLEXPRESS;databaseName=pugshop;user=pug;encrypt=strict"#)
        let url = applied("sqlserver://pug@db.pugshop.example:1500?database=pugshop")
        let node = applied("mssql://pug@db.pugshop.example/SQLEXPRESS/pugshop")
        check("sqlserver connect: Connection String… reads key=value, brace-quoted, jdbc:sqlserver:// and sqlserver:// or mssql:// strings",
              odbc?.profile.host == "db.pugshop.example" && odbc?.port == "1433" && odbc?.user == "pug" && odbc?.password == "p;w"
                  && odbc?.profile.trustServerCertificate == true && odbc?.profile.encryption == .mandatory
                  && jdbc?.instance == "SQLEXPRESS" && jdbc?.profile.encryption == .strict && jdbc?.profile.database == "pugshop"
                  && url?.port == "1500" && url?.user == "pug" && url?.profile.database == "pugshop"
                  && node?.instance == "SQLEXPRESS" && node?.profile.database == "pugshop",
              [odbc, jdbc, url, node].map { $0.map { "\($0.profile.host) \($0.port) \($0.instance) \($0.profile.database)" } ?? "unread" }.joined(separator: " | "))

        var kept = SQLServerConnectionDraft()
        kept.profile.name = "Keep Me"
        kept.profile.color = .red
        kept.profile.environment = .production
        kept.profile.isReadOnly = true
        kept.profile.transport = .ssh
        kept.profile.ssh = SSHSettings(host: "bastion.pugshop.example", username: "deploy")
        kept.password = "kept-pass"
        let principal = applied("Server=tcp:pugshop.database.windows.net,1433;Initial Catalog=pugshop;Authentication=ActiveDirectoryServicePrincipal;"
            + "User ID=\(SQLServerConnectSamples.clientID);Password=pug-secret;Tenant ID=pugshop.onmicrosoft.com", to: kept)
        kept.signIn = .kerberos
        let silent = applied("Server=db.pugshop.example;Database=pugshop", to: kept)
        check("sqlserver connect: a string fills in the sign-in (a service principal's password is its secret) and keeps the name, color, environment, read-only and SSH",
              principal?.profile.kind == .azureSQL && principal?.signIn == .entraServicePrincipal && principal?.clientSecret == "pug-secret"
                  && principal?.password == "kept-pass" && principal?.tenantID == "pugshop.onmicrosoft.com" && principal?.profile.name == "Keep Me"
                  && principal?.profile.color == .red && principal?.profile.environment == .production && principal?.profile.isReadOnly == true
                  && principal?.profile.usesSSH == true && silent?.signIn == .kerberos,
              "\(String(describing: principal?.signIn)) \(String(describing: silent?.signIn))")

        var written = SQLServerConnectionDraft()
        written.profile.host = "db.pugshop.example"
        written.port = "1500"
        written.profile.database = "pugshop"
        written.user = "pug"
        written.password = "never-written"
        written.profile.encryption = .strict
        written.profile.hostNameInCertificate = "sql.pugshop.example"
        written.profile.applicationName = "Pug Shop Reports"
        written.profile.applicationIntent = .readOnly
        written.profile.multiSubnetFailover = true
        written.parameters = [ParameterRow(key: "Workstation ID", value: "PUG-MAC")]
        let text = written.connectionString
        let read = try? SQLServerConnectionString.parse(text).profile
        check("sqlserver connect: the connection string the editor writes reads back the same settings, without the password",
              !text.contains("never-written") && read?.host == "db.pugshop.example" && read?.port == 1500 && read?.database == "pugshop"
                  && read?.authentication == .sqlLogin(user: "pug") && read?.encryption == .strict && read?.hostNameInCertificate == "sql.pugshop.example"
                  && read?.applicationName == "Pug Shop Reports" && read?.applicationIntent == .readOnly && read?.multiSubnetFailover == true
                  && read?.extraParameters["Workstation ID"] == "PUG-MAC", text)

        check("sqlserver connect: a SQL Server string is told from another driver's and from PostgreSQL's settings",
              SQLServerConnectionDraft.looksLikeConnectionString("jdbc:sqlserver://db.pugshop.example:1433;databaseName=pugshop")
                  && SQLServerConnectionDraft.looksLikeConnectionString("Driver={ODBC Driver 18 for SQL Server};Server=db.pugshop.example;Database=pugshop")
                  && !SQLServerConnectionDraft.looksLikeConnectionString("Driver={PostgreSQL Unicode};Server=db.pugshop.example;Port=5432;Database=pugshop")
                  && !SQLServerConnectionDraft.looksLikeConnectionString("Host=db.pugshop.example;Database=pugshop;Username=pug")
                  && ConnectionManagerState.kind(ofConnectionString: "Data Source=db.pugshop.example;Initial Catalog=pugshop") == .sqlServer)
    }

    // MARK: Checking the settings

    /// Each tab's checks, the tab a problem is on, and the Entra choices without PuggleDB's application ID.
    private static func checkSQLServerConnectValidation(app: AppModel) {
        func editor(_ change: (inout SQLServerConnectionDraft) -> Void, kind: DatabaseKind = .sqlServer, clientID: String? = nil) -> SQLServerConnectionEditorState {
            var draft = SQLServerConnectionDraft(kind: kind)
            draft.profile.name = "Self-Test Connect Checks"
            draft.profile.host = kind == .azureSQL ? "pugshop.database.windows.net" : "db.pugshop.example"
            draft.user = "pug"
            change(&draft)
            return SQLServerConnectionEditorState(app: app, draft: draft, isNew: true, entraClientID: clientID)
        }
        func problem(_ change: (inout SQLServerConnectionDraft) -> Void, kind: DatabaseKind = .sqlServer, connecting: Bool = false) -> (String, SQLServerConnectionEditorState.Tab)? {
            editor(change, kind: kind).validation(connecting: connecting).map { ($0.message, $0.tab) }
        }
        let cases: [(String, (String, SQLServerConnectionEditorState.Tab)?, String, SQLServerConnectionEditorState.Tab)] = [
            ("no server", problem({ $0.profile.host = "" }), "Type the server’s host name or address.", .server),
            ("no Azure server", problem({ $0.profile.host = "" }, kind: .azureSQL), "Type the server’s name, such as pugshop.database.windows.net.", .server),
            ("a bad port", problem({ $0.port = "70000" }), "The port is a number from 1 to 65,535. Leave it empty for 1433.", .server),
            ("Windows on Azure", problem({ $0.signIn = .windows }, kind: .azureSQL),
             "Azure SQL Database doesn’t take Windows or Kerberos sign-ins. Sign in with a SQL Server login or Microsoft Entra ID.", .authentication),
            ("no Windows user", problem({ $0.signIn = .windows }), "Type the Windows account’s user name.", .authentication),
            ("a client ID that isn't a GUID", problem({ SQLServerConnectSamples.fill(&$0, signingInWith: .entraServicePrincipal); $0.clientID = "pugshop-app" }),
             "The application (client) ID is a GUID, as the app registration’s overview shows it: 8-4-4-4-12 hexadecimal digits.", .authentication),
            ("no tenant", problem({ SQLServerConnectSamples.fill(&$0, signingInWith: .entraServicePrincipal); $0.tenantID = "" }),
             "Type the directory (tenant) ID, or the directory’s domain, such as pugshop.onmicrosoft.com.", .authentication),
            ("no client secret, to connect", problem({ SQLServerConnectSamples.fill(&$0, signingInWith: .entraServicePrincipal); $0.clientSecret = "" }, connecting: true),
             "Type the service principal’s client secret.", .authentication),
            ("no access token, to connect", problem({ $0.signIn = .entraAccessToken }, connecting: true), "Paste an access token for Azure SQL Database.", .authentication),
            ("text that isn't a token", problem({ $0.signIn = .entraAccessToken; $0.accessToken = "pug" }, connecting: true),
             "That isn’t an access token: a Microsoft Entra ID access token is three parts separated by dots, starting with eyJ.", .authentication),
            ("no SSH server", problem({ $0.profile.transport = .ssh; $0.profile.ssh = SSHSettings(username: "deploy") }), "Type the SSH server’s host name.", .ssh),
            ("no proxy server", problem({ $0.profile.proxy = ProxySettings(kind: .socks5) }), "Type the proxy server’s host name.", .proxy),
            ("a packet size too small", problem({ $0.profile.packetSize = 100 }), "The packet size is from 512 to 32,767 bytes. Leave it empty for 8,000.", .advanced),
            ("a failover partner with multi-subnet failover", problem({ $0.profile.failoverPartner = "db2"; $0.profile.multiSubnetFailover = true }),
             "A failover partner doesn’t work with multi-subnet failover: they’re two ways of reaching a server that fails over. Choose one.", .advanced),
            ("a keyword with a setting of its own", problem({ $0.parameters = [ParameterRow(key: "Database", value: "shop")] }),
             "Database has a setting of its own, on the Server tab: set it there instead.", .advanced),
            ("a password among the keywords", problem({ $0.parameters = [ParameterRow(key: "PWD", value: "x")] }),
             "Type the password on the Authentication tab: other keywords aren’t kept in your keychain.", .advanced),
            ("a keyword twice", problem({ $0.parameters = [ParameterRow(key: "Workstation ID", value: "a"), ParameterRow(key: "workstation id", value: "b")] }),
             "workstation id is listed twice in the other keywords.", .advanced),
        ]
        let wrong = cases.filter { $0.1?.0 != $0.2 || $0.1?.1 != $0.3 }.map { "\($0.0): \($0.1?.0 ?? "none")" }
        check("sqlserver connect: the editor says what's missing or wrong, and on which tab", wrong.isEmpty, wrong.joined(separator: " | "))

        let expired = problem({ $0.signIn = .entraAccessToken; $0.accessToken = SQLServerConnectSamples.accessToken(expiresIn: -120) }, connecting: true)
        let fine = [
            problem({ SQLServerConnectSamples.fill(&$0, signingInWith: .entraServicePrincipal); $0.clientSecret = "" }),
            problem({ $0.signIn = .entraAccessToken }),
            problem({ $0.signIn = .entraAccessToken; $0.accessToken = SQLServerConnectSamples.accessToken() }, connecting: true),
            problem({ $0.parameters = [ParameterRow(key: "ServerCertificate", value: "/etc/ssl/sql.cer"), ParameterRow(key: "Workstation ID", value: "PUG")] }),
        ].compactMap { $0?.0 }
        check("sqlserver connect: an expired token can't connect, but a secret or a token is needed only to connect",
              expired?.0.hasPrefix("The access token expired at ") == true && expired?.0.hasSuffix("Paste a new one.") == true && fine.isEmpty,
              (expired?.0 ?? "none") + " | " + fine.joined(separator: " | "))

        let notSetUp = editor({ $0.signIn = .entraInteractive }, kind: .azureSQL)
        let setUp = editor({ $0.signIn = .entraDeviceCode }, kind: .azureSQL, clientID: SQLServerConnectSamples.clientID)
        check("sqlserver connect: without PuggleDB's application ID the browser and device code sign-ins say they aren't set up, and can still be saved",
              notSetUp.validation(connecting: true)?.message.hasPrefix("Signing in with Microsoft Entra ID in the browser or with a code isn’t set up") == true
                  && notSetUp.validate() == nil && setUp.validation(connecting: true) == nil
                  && SQLServerAuthenticationTab.title(.entraInteractive, isSetUp: false) == "Microsoft Entra ID (Browser) — isn’t set up in this copy"
                  && SQLServerAuthenticationTab.title(.entraServicePrincipal, isSetUp: false) == "Microsoft Entra ID (Service Principal)"
                  && SQLServerAuthenticationTab.title(.entraDeviceCode, isSetUp: true) == "Microsoft Entra ID (Device Code)",
              notSetUp.validation(connecting: true)?.message ?? "none")

        let tabs = editor({ SQLServerConnectSamples.fillAdvanced(&$0); SQLServerConnectSamples.fill(&$0, signingInWith: .entraAccessToken) }, kind: .azureSQL)
        let host = NSHostingView(rootView: SQLServerConnectionEditorView(editor: tabs) { _, _ in })
        var shown: [String] = []
        for tab in SQLServerConnectionEditorState.Tab.allCases {
            tabs.tab = tab
            host.layoutSubtreeIfNeeded()
            if host.fittingSize.height > 300 { shown.append(tab.rawValue) }
        }
        check("sqlserver connect: every tab of the editor lays out, filled in", shown.count == SQLServerConnectionEditorState.Tab.allCases.count,
              shown.joined(separator: ", "))
    }

    // MARK: Secrets

    /// A service principal's secret goes to the keychain as its client secret; a pasted token stays in memory.
    private static func checkSQLServerConnectSaving(app: AppModel) async {
        var draft = SQLServerConnectionDraft(kind: .azureSQL)
        draft.profile.name = "Self-Test Connect Service Principal"
        draft.profile.host = "pugshop.database.windows.net"
        draft.profile.database = "pugshop"
        SQLServerConnectSamples.fill(&draft, signingInWith: .entraServicePrincipal)
        draft.password = "not-used"
        let editor = SQLServerConnectionEditorState(app: app, draft: draft, isNew: true)
        guard let saved = await editor.save(connecting: true) else {
            check("sqlserver connect: a service principal connection is saved", false, editor.problem ?? "")
            return
        }
        let secrets = try? await app.library.secrets(for: saved.id)
        let reopened = SQLServerConnectionEditorState(app: app, draft: SQLServerConnectionDraft(saved: saved), isNew: false)
        _ = await waitFor { reopened.draft.clientSecret == "pug-secret" }
        check("sqlserver connect: a service principal's secret is kept in the keychain as its client secret, never as the password",
              secrets?.clientSecret == "pug-secret" && secrets?.password == nil
                  && saved.sqlServer?.authentication == .entraServicePrincipal(clientID: SQLServerConnectSamples.clientID, tenantID: "pugshop.onmicrosoft.com")
                  && reopened.draft.clientSecret == "pug-secret" && !reopened.hasChanges, "\(String(describing: secrets))")

        var tokenDraft = SQLServerConnectionDraft(kind: .azureSQL)
        tokenDraft.profile.name = "Self-Test Connect Token"
        tokenDraft.profile.host = "pugshop.database.windows.net"
        tokenDraft.profile.database = "pugshop"
        SQLServerConnectSamples.fill(&tokenDraft, signingInWith: .entraAccessToken)
        let token = tokenDraft.accessToken
        let tokenEditor = SQLServerConnectionEditorState(app: app, draft: tokenDraft, isNew: true)
        let tokenSaved = await tokenEditor.save(connecting: true)
        var tokenSecrets: ConnectionSecrets?
        if let tokenSaved { tokenSecrets = try? await app.library.secrets(for: tokenSaved.id) }
        let remembered = tokenSaved.map { SQLServerConnectionDraft(saved: $0).accessToken }
        check("sqlserver connect: a pasted access token stays in memory for this run, never in the keychain, and is back when the connection is edited",
              tokenSaved != nil && tokenSecrets == ConnectionSecrets() && remembered == token
                  && tokenSaved.flatMap { SQLServerAccessTokens.token(for: $0.id) } == token, tokenEditor.problem ?? "\(String(describing: tokenSecrets))")

        let summary = SQLServerAccessTokenSummary(token: token)
        let described = summary?.description(at: Date()) ?? ""
        let other = SQLServerAccessTokenSummary(token: SQLServerConnectSamples.accessToken(audience: "https://management.azure.com/"))
        let old = SQLServerAccessTokenSummary(token: SQLServerConnectSamples.accessToken(expiresIn: -60))
        check("sqlserver connect: an access token says who and what it's for and when it expires, without being shown, and a wrong or old one is named",
              summary?.account == "alice@pugshop.example" && summary?.audience == "https://database.windows.net/" && summary?.problem(at: Date()) == nil
                  && described.hasPrefix("A token for alice@pugshop.example, for https://database.windows.net/, which expires at ")
                  && !described.contains(token.prefix(20)) && other?.isForAnotherResource == true && other?.problem(at: Date())?.hasPrefix("It’s for https://management.azure.com/") == true
                  && old?.problem(at: Date()) == "It has expired: paste a new one." && SQLServerAccessTokenSummary(token: "eyJ.pug") == nil, described)

        for saved in [saved] + (tokenSaved.map { [$0] } ?? []) { SQLServerAccessTokens.set(nil, for: saved.id) }
        await app.library.delete([saved.id] + (tokenSaved.map { [$0.id] } ?? []))
    }

    // MARK: Test Connection

    /// Test Connection through the app's connector: its steps, the databases it offers, and a server that can't be
    /// reached.
    private static func checkSQLServerConnectTest(app: AppModel) async {
        var draft = SQLServerConnectionDraft()
        draft.profile.name = "Self-Test Connect Test"
        draft.user = "pug"
        let editor = SQLServerConnectionEditorState(app: app, draft: draft, isNew: true)
        editor.test()
        _ = await waitFor(10) { !editor.isTesting }
        let succeeded = Set(editor.testSteps.filter { $0.outcome == .succeeded }.map(\.kind))
        check("sqlserver connect: Test Connection signs in step by step through the app's connector, and names a named instance's step its own way",
              editor.testResult.map(SQLServerConnectionEditorView.summary) == "SQL Server 2022 (16.0.4135.4), Developer Edition (64-bit), TLS 1.2"
                  && succeeded.isSuperset(of: [.connecting, .authenticating, .serverVersion, .listingDatabases])
                  && SQLServerConnectionEditorState.stepTitle(.resolving) == "Finding the named instance" && SQLServerConnectionEditorState.stepTitle(.connecting) == nil,
              editor.testFailure ?? editor.testSteps.map { "\($0.kind)" }.joined(separator: ", "))
        let offered = editor.databasesToOffer
        editor.draft.profile.database = "pugshop"
        check("sqlserver connect: when the connection names no database, Test Connection offers the ones it found",
              offered.contains("pugshop") && offered.contains("analytics") && editor.databasesToOffer.isEmpty, offered.joined(separator: ", "))

        editor.draft.profile.host = SampleSQLServer.unreachableHost
        editor.test()
        _ = await waitFor(10) { !editor.isTesting }
        check("sqlserver connect: a server that can't be reached fails Test Connection with a sentence",
              editor.testResult == nil && editor.testFailure == SampleSQLServer.unreachableMessage, editor.testFailure ?? "none")
        editor.close()
    }

    // MARK: The Connection Manager

    /// Copy Connection String, and links that fill in the editor (or say why they can't).
    private static func checkSQLServerConnectManager(app: AppModel, over window: NSWindow) async {
        let saved = SavedConnection(sqlServer: SQLServerProfile(name: "Self-Test Connect Copy", host: "db.pugshop.example", port: 1500, database: "pugshop",
                                                                authentication: .sqlLogin(user: "pug")))
        try? await app.library.save(saved, secrets: ConnectionSecrets(password: "copy-secret"))
        ConnectionManager.show(app: app, over: window)
        _ = await waitFor { window.attachedSheet != nil }
        guard let state = ConnectionManager.shownState else {
            check("sqlserver connect: the Connection Manager shows", false)
            return
        }
        state.selection = [saved.id]
        let clipboard = sqlServerCheckPasteboard()
        state.copyConnectionStrings(to: clipboard)
        let copied = clipboard.string(forType: .string) ?? ""
        clipboard.releaseGlobally()
        check("sqlserver connect: Copy Connection String writes a SQL Server connection's string, never its password",
              copied == "Server=tcp:db.pugshop.example,1500;Database=pugshop;User ID=pug;Encrypt=Mandatory" && !copied.contains("copy-secret"), copied)

        let count = app.library.connections.count
        state.open(.connectionString(SQLServerConnectSamples.link), askingIn: nil)
        var linked: SQLServerConnectionEditorState?
        if case .sqlServerEditor(let editor) = state.page { linked = editor }
        check("sqlserver connect: a sqlserver:// link opens the SQL Server editor filled in, new and unsaved",
              linked?.isNew == true && linked?.draft.profile.host == "sql01.pugshop.example" && linked?.draft.port == "1500" && linked?.draft.user == "pug"
                  && linked?.draft.profile.database == "pugshop" && linked?.draft.profile.encryption == .strict
                  && linked?.draft.profile.applicationName == "Pug Shop Reports" && linked?.hasChanges == false && app.library.connections.count == count,
              "\(linked?.draft.profile.host ?? "no editor") \(linked?.draft.port ?? "")")
        state.open(.connectionString("sqlserver://db.pugshop.example:99999"), askingIn: nil)
        var unread: SQLServerConnectionEditorState?
        if case .sqlServerEditor(let editor) = state.page { unread = editor }
        check("sqlserver connect: a link that can't be read opens a blank editor that says why",
              unread?.problem?.hasPrefix("That connection string couldn’t be read. ") == true && unread?.draft.profile.host == "localhost",
              unread?.problem ?? "none")
        ConnectionManager.closeIfOpen()
        _ = await waitFor { window.attachedSheet == nil }
        await app.library.delete([saved.id])
    }

    // MARK: Microsoft Entra ID's screens

    /// The question before the browser opens, through the client's hooks, and the device code sheet during Test
    /// Connection, which closes itself when the test is over. Nothing opens in the browser.
    private static func checkSQLServerConnectSignIn(app: AppModel) async {
        let pages = SelfTestOpenedPages()
        let openURL = SQLServerSignInScreens.openURL
        let isSigningIn = SQLServerSignInScreens.isSigningIn
        SQLServerSignInScreens.openURL = { pages.urls.append($0); return true }
        defer {
            SQLServerSignInScreens.openURL = openURL
            SQLServerSignInScreens.isSigningIn = isSigningIn
        }
        let hooks = SQLServerEntraSignIn.hooks()
        let sheetShows = { DatabaseWindowController.frontmost?.window?.attachedSheet != nil }

        let declining = Task.detached { await hooks.openBrowser(SQLServerConnectSamples.signInPage) }
        _ = await waitFor { SQLServerSignInScreens.question != nil && sheetShows() }
        let request = SQLServerSignInScreens.question?.request
        check("sqlserver connect: before the browser opens, PuggleDB asks, showing the sign-in page, the directory, its application and the account",
              request?.site == "login.microsoftonline.com" && request?.tenantDescription == "Any work or school account"
                  && request?.clientID == SQLServerConnectSamples.clientID && request?.account == "alice@pugshop.example"
                  && request?.resourceDescription == "Azure SQL Database (https://database.windows.net/)" && sheetShows(),
              "\(String(describing: request))")
        SQLServerSignInScreens.question?.decide(false)
        let declined = await declining.value
        _ = await waitFor { !sheetShows() }
        check("sqlserver connect: Cancel ends the sign-in without opening anything", !declined && pages.urls.isEmpty && SQLServerSignInScreens.question == nil
              && !sheetShows())
        let opening = Task.detached { await hooks.openBrowser(SQLServerConnectSamples.signInPage) }
        _ = await waitFor { SQLServerSignInScreens.question != nil }
        SQLServerSignInScreens.question?.decide(true)
        let opened = await opening.value
        _ = await waitFor { !sheetShows() }
        check("sqlserver connect: Open Browser opens Microsoft's sign-in page", opened && pages.urls == [SQLServerConnectSamples.signInPage] && !sheetShows())

        let first = Task.detached { await hooks.openBrowser(SQLServerConnectSamples.signInPage) }
        _ = await waitFor { SQLServerSignInScreens.question != nil }
        let firstQuestion = SQLServerSignInScreens.question
        let tenantPage = URL(string: "https://login.microsoftonline.com/pugshop.onmicrosoft.com/oauth2/v2.0/authorize?client_id=\(SQLServerConnectSamples.clientID)")!
        let second = Task.detached { await hooks.openBrowser(tenantPage) }
        try? await Task.sleep(for: .milliseconds(200))
        let waited = SQLServerSignInScreens.question === firstQuestion
        firstQuestion?.decide(false)
        _ = await waitFor { SQLServerSignInScreens.question != nil && SQLServerSignInScreens.question !== firstQuestion }
        let secondTenant = SQLServerSignInScreens.question?.request.tenant
        SQLServerSignInScreens.question?.decide(false)
        let firstOpened = await first.value
        let secondOpened = await second.value
        _ = await waitFor { !sheetShows() }
        check("sqlserver connect: a second sign-in's question waits for the first one's answer, and each one closes",
              waited && secondTenant == "pugshop.onmicrosoft.com" && !firstOpened && !secondOpened && !sheetShows() && SQLServerSignInScreens.question == nil
                  && pages.urls.count == 1, "\(waited) \(secondTenant ?? "no second question")")

        SQLServerSignInScreens.isSigningIn = { SQLServerSignInScreens.testsRunning > 0 }
        var draft = SQLServerConnectionDraft(kind: .azureSQL)
        draft.profile.name = "Self-Test Connect Device Code"
        draft.profile.host = "pugshop.database.windows.net"
        draft.profile.database = "pugshop"
        draft.signIn = .entraDeviceCode
        let editor = SQLServerConnectionEditorState(app: app, draft: draft, isNew: true, connector: SelfTestEntraConnector(hooks: hooks, wait: .seconds(3)),
                                                    entraClientID: SQLServerConnectSamples.clientID)
        editor.test()
        _ = await waitFor { SQLServerSignInScreens.deviceCode != nil && sheetShows() }
        let sheet = SQLServerSignInScreens.deviceCode
        let codeClipboard = sqlServerCheckPasteboard()
        sheet?.copyCode(to: codeClipboard)
        sheet?.openPage()
        check("sqlserver connect: a device code sign-in shows its code while Test Connection waits, and Copy Code and Open Page work",
              sheet?.code == SQLServerConnectSamples.deviceCode && sheet?.pageName == "microsoft.com/devicelogin" && editor.isTesting
                  && codeClipboard.string(forType: .string) == SQLServerConnectSamples.deviceCode && pages.urls.last == SQLServerConnectSamples.deviceCodePage)
        codeClipboard.releaseGlobally()
        _ = await waitFor(10) { !editor.isTesting }
        let closed = await waitFor(10) { SQLServerSignInScreens.deviceCode == nil && !sheetShows() }
        check("sqlserver connect: the device code sheet closes itself once the sign-in is over", closed && editor.testResult != nil,
              editor.testFailure ?? "still showing")
        SQLServerSignInScreens.closeDeviceCode()
    }

    // MARK: Windows and Entra settings

    /// The Kerberos service principal name, named instances through SSH, a pasted token handed to the client, signing
    /// out, and Connection ▸ Sign Out of Microsoft Entra ID.
    private static func checkSQLServerConnectSignInSettings(app: AppModel) async {
        let spn = "MSSQLSvc/listener.pugshop.example:1433"
        let profile = SQLServerProfile(name: "Self-Test", host: "sql01.pugshop.example", authentication: .kerberos(principal: nil),
                                       extraParameters: ["Server SPN": spn, "Workstation ID": "PUG-MAC"])
        let draft = SQLServerConnectionDraft(saved: SavedConnection(sqlServer: profile))
        let made = draft.makeProfile()
        var typed = draft
        typed.parameters.append(ParameterRow(key: "ServerSPN", value: "MSSQLSvc/other"))
        let typedProblem = SQLServerConnectionEditorState(app: app, draft: typed, isNew: true).validation(connecting: false)
        check("sqlserver connect: Kerberos's service principal name has a field of its own, kept as the ServerSPN keyword",
              draft.serverSPN == spn && !draft.parameters.contains { $0.key == "Server SPN" } && made.extraParameters["ServerSPN"] == spn
                  && made.extraParameters["Server SPN"] == nil && made.extraParameters["Workstation ID"] == "PUG-MAC"
                  && typedProblem?.message == "ServerSPN has a setting of its own, on the Authentication tab: set it there instead."
                  && typedProblem?.tab == .advanced, "\(made.extraParameters) \(typedProblem?.message ?? "none")")

        var tunneled = SQLServerConnectionDraft()
        tunneled.user = "pug"
        tunneled.instance = "SQLEXPRESS"
        tunneled.profile.transport = .ssh
        tunneled.profile.ssh = SSHSettings(host: "bastion.pugshop.example", username: "deploy")
        let viaTunnel = SQLServerConnectionEditorState(app: app, draft: tunneled, isNew: true).validation(connecting: false)
        tunneled.port = "1500"
        let withPort = SQLServerConnectionEditorState(app: app, draft: tunneled, isNew: true).validation(connecting: false)
        check("sqlserver connect: a named instance through an SSH tunnel or a proxy needs its port, as the SQL Server Browser can't be reached",
              viaTunnel?.message.hasPrefix("A named instance is found through the SQL Server Browser") == true && viaTunnel?.tab == .server && withPort == nil,
              viaTunnel?.message ?? "none")

        var tokenDraft = SQLServerConnectionDraft(kind: .azureSQL)
        tokenDraft.profile.name = "Self-Test Connect Pasted Token"
        tokenDraft.profile.host = "pugshop.database.windows.net"
        SQLServerConnectSamples.fill(&tokenDraft, signingInWith: .entraAccessToken)
        let tokenEditor = SQLServerConnectionEditorState(app: app, draft: tokenDraft, isNew: true)
        let saved = await tokenEditor.save(connecting: true)
        let handed = saved.map { SQLServerEntraTokens.hasPastedToken(for: $0.id) } ?? false
        tokenEditor.signOutOfEntra()
        let forgotten = saved.map { !SQLServerEntraTokens.hasPastedToken(for: $0.id) && SQLServerAccessTokens.token(for: $0.id) == nil } ?? false
        check("sqlserver connect: a pasted token goes to the client for the connection's sign-in, and Sign Out forgets it",
              handed && forgotten && tokenEditor.draft.accessToken.isEmpty && !tokenEditor.hasChanges, tokenEditor.problem ?? "")
        if let saved { await app.library.delete([saved.id]) }

        let other = SQLServerProfile.ID(UUID())
        SQLServerAccessTokens.set(SQLServerConnectSamples.accessToken(), for: other)
        let item = SQLServerWindowController.connectMenuItems.first?.item
        let window = app.sqlServerWindows.first
        let canSignOut = window?.canPerformConnectCommand(#selector(SQLServerWindowController.signOutOfMicrosoftEntraID(_:)))
        SQLServerAccessTokens.signOutAll()
        check("sqlserver connect: Connection ▸ Sign Out of Microsoft Entra ID is a SQL Server window's, and forgets every token",
              item?.title == "Sign Out of Microsoft Entra ID" && SQLServerWindowController.connectMenuItems.first?.menu == .connection
                  && item?.keyEquivalent.isEmpty == true && canSignOut == true && window?.canPerformConnectCommand(#selector(NSResponder.selectAll(_:))) == nil
                  && !SQLServerEntraTokens.hasPastedToken(for: other) && MenuBuilder.owners(of: #selector(SQLServerWindowController.signOutOfMicrosoftEntraID(_:))) == [.sqlServer],
              "\(String(describing: canSignOut))")
    }

    // MARK: Expired passwords

    /// Test Connection's Change Password… and a window's connection asking for a new password, against a made-up
    /// server whose login's password has expired; the new password goes to the keychain.
    private static func checkSQLServerConnectPasswordChange(app: AppModel, controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        let expired = SelfTestExpiredPasswordConnector()
        let saved = SampleSQLServer.connection("Self-Test Connect Expired Password", color: .red)
        try? await app.library.save(saved, secrets: ConnectionSecrets(password: "pug-old"))
        let editor = SQLServerConnectionEditorState(app: app, draft: SQLServerConnectionDraft(saved: saved), isNew: false, connector: expired)
        _ = await waitFor { editor.draft.password == "pug-old" }
        editor.test()
        _ = await waitFor(10) { !editor.isTesting }
        let asked = editor.passwordChange
        check("sqlserver connect: Test Connection says when the login's password has expired, and offers to change it",
              asked?.hasExpired == true && editor.testFailure == asked?.errorDescription, editor.testFailure ?? "none")
        await editor.changePassword(to: "pug-new-pass")
        _ = await waitFor(10) { !editor.isTesting }
        let kept = try? await app.library.secrets(for: saved.id)
        check("sqlserver connect: Change Password… signs in with the new password, keeps it in the keychain at once, and tests again",
              expired.changedTo == ["pug-new-pass"] && editor.draft.password == "pug-new-pass" && kept?.password == "pug-new-pass"
                  && editor.testResult != nil && editor.passwordChange == nil && !editor.hasChanges, editor.testFailure ?? "\(expired.changedTo)")
        editor.close()
        await checkSQLServerPasswordElsewhere(app: app, "another login", { $0.user = "ann" })
        await checkSQLServerPasswordElsewhere(app: app, "the login on another server", { $0.port = "1500" })
        await checkSQLServerPasswordLocked(app: app)

        let windowExpired = SelfTestExpiredPasswordConnector()
        let windowSaved = SampleSQLServer.connection("Self-Test Connect Expired Window", color: .red)
        try? await app.library.save(windowSaved, secrets: ConnectionSecrets(password: "pug-old"))
        let workspace = controller.workspace
        let open = workspace.connect(windowSaved, using: SQLServerPasswordChangingConnector(base: windowExpired))
        _ = await waitFor { SQLServerPasswordChange.question != nil }
        let question = SQLServerPasswordChange.question
        question?.newPassword = "pug-window-pass"
        question?.confirmation = "pug-different"
        let mismatch = question?.problem
        question?.confirmation = "pug-window-pass"
        question?.finish(question?.newPassword)
        let connected = await waitFor(10) { open.session != nil }
        let windowKept = try? await app.library.secrets(for: windowSaved.id)
        check("sqlserver connect: a window's connection asks for a new password when the login's has expired, then signs in and keeps it",
              question?.connectionName == "Self-Test Connect Expired Window" && mismatch == "The two passwords aren’t the same." && connected
                  && windowExpired.changedTo == ["pug-window-pass"] && windowKept?.password == "pug-window-pass" && SQLServerPasswordChange.question == nil,
              "\(open.state)")
        workspace.disconnect(windowSaved.id)

        // The saved connection made another login's while the window asked: the new password isn't that login's.
        let movedExpired = SelfTestExpiredPasswordConnector()
        let movedSaved = SampleSQLServer.connection("Self-Test Connect Expired Moved", color: .red)
        try? await app.library.save(movedSaved, secrets: ConnectionSecrets(password: "pug-old"))
        let moving = workspace.connect(movedSaved, using: SQLServerPasswordChangingConnector(base: movedExpired))
        _ = await waitFor { SQLServerPasswordChange.question != nil }
        var moved = movedSaved
        moved.sqlServer?.authentication = .sqlLogin(user: "ann")
        try? await app.library.save(moved, secrets: nil)
        SQLServerPasswordChange.question?.finish("pug-moved-pass")
        _ = await waitFor(10) { moving.session != nil }
        let movedKept = try? await app.library.secrets(for: movedSaved.id)
        check("sqlserver connect: a window's new password isn't kept for a saved connection made another login's while it asked",
              movedExpired.changedTo.count == 1 && movedKept?.password == "pug-old", "kept: \(movedKept?.password == "pug-moved-pass")")
        workspace.disconnect(movedSaved.id)
        workspace.treeSelection = .connection(connection.id)
        await app.library.delete([saved.id, windowSaved.id, movedSaved.id])
    }

    /// Change Password… for an account the form was changed to and not saved (`change`: another login, or another
    /// server): the new password is that account's, so the saved connection's keychain item stays as it is, and the form
    /// keeps the new one, to be saved.
    private static func checkSQLServerPasswordElsewhere(app: AppModel, _ account: String, _ change: (inout SQLServerConnectionDraft) -> Void) async {
        let expired = SelfTestExpiredPasswordConnector()
        let saved = SampleSQLServer.connection("Self-Test Connect Expired Elsewhere", color: .red)
        try? await app.library.save(saved, secrets: ConnectionSecrets(password: "pug-old"))
        let editor = SQLServerConnectionEditorState(app: app, draft: SQLServerConnectionDraft(saved: saved), isNew: false, connector: expired)
        _ = await waitFor { editor.draft.password == "pug-old" }
        change(&editor.draft)
        editor.test()
        _ = await waitFor(10) { !editor.isTesting }
        await editor.changePassword(to: "ann-new-pass")
        _ = await waitFor(10) { !editor.isTesting }
        let kept = try? await app.library.secrets(for: saved.id)
        check("sqlserver connect: a new password for \(account) than the saved connection's stays in the form until it's saved",
              expired.changedTo.count == 1 && editor.draft.password == "ann-new-pass" && kept?.password == "pug-old" && editor.hasChanges,
              "changed: \(expired.changedTo.count), kept: \(kept?.password == "ann-new-pass"), unsaved changes: \(editor.hasChanges)")
        editor.close()
        await app.library.delete([saved.id])
    }

    /// Change Password… when the keychain can't take the new password: the server has it all the same, so an alert says
    /// so, and the form keeps it, to be saved.
    private static func checkSQLServerPasswordLocked(app: AppModel) async {
        let saved = SampleSQLServer.connection("Self-Test Connect Expired Locked", color: .red)
        let own = AppModel(store: nil, secrets: SelfTestLockedSecretStore(), connector: app.connector, defaults: DebugLaunchOptions.sampleDefaults,
                           initialLibrary: ConnectionLibrary(connections: [saved]))
        let expired = SelfTestExpiredPasswordConnector()
        let editor = SQLServerConnectionEditorState(app: own, draft: SQLServerConnectionDraft(saved: saved), isNew: false, connector: expired)
        _ = await waitFor { editor.secretsProblem != nil }
        editor.draft.password = "pug-old"
        editor.test()
        _ = await waitFor(10) { !editor.isTesting }
        let window = DatabaseWindowController.frontmost?.presentingWindow
        await editor.changePassword(to: "pug-locked-pass")
        let said = await closeAlert(over: window)
        _ = await waitFor(10) { !editor.isTesting }
        check("sqlserver connect: when the keychain can't take a new password, an alert says so, and the form keeps it to be saved",
              expired.changedTo.count == 1 && editor.draft.password == "pug-locked-pass" && editor.hasChanges
                  && said == "The new password isn’t in your keychain\nThe server has the new password, but PuggleDB couldn’t keep it, so type it in "
                  + "the connection’s settings. The made-up keychain is locked.", said ?? "no alert")
        editor.close()
    }

    /// The words of the alert in front of a window (over any sheet), once one comes; the alert is then closed.
    private static func closeAlert(over window: NSWindow?) async -> String? {
        guard let window else { return nil }
        var alert: NSWindow?
        _ = await waitFor(5) {
            var front = window
            while let sheet = front.attachedSheet { front = sheet }
            if front !== window, front is NSPanel { alert = front }
            return alert != nil
        }
        guard let alert, let parent = alert.sheetParent else { return nil }
        func texts(in view: NSView?) -> [String] {
            guard let view else { return [] }
            let own = (view as? NSTextField).map { [$0.stringValue] }?.filter { !$0.isEmpty } ?? []
            return own + view.subviews.flatMap { texts(in: $0) }
        }
        let words = texts(in: alert.contentView).joined(separator: "\n")
        parent.endSheet(alert)
        return words
    }

    // MARK: Entra's errors

    private static func checkSQLServerConnectErrors() {
        let secret = SQLServerEntraErrorText.plain("AADSTS7000215: Invalid client secret provided. Ensure the secret being sent in the request is the client "
            + "secret value, not the client secret ID. Trace ID: 0c5f Correlation ID: 77a1 Timestamp: 2026-11-30 21:40:12Z")
        let declined = SQLServerEntraErrorText.plain("The device code sign-in failed: authorization_declined.")
        let noUser = SQLServerEntraErrorText.plain("Login failed for user '<token-identified principal>'.")
        let plain = "Couldn’t connect to db.pugshop.example: the server couldn’t be reached."
        check("sqlserver connect: Microsoft Entra ID's error codes read as plain sentences, and other messages stay as they are",
              secret == "The client secret is wrong. Type the secret’s value, not its ID, from the app registration. (Microsoft Entra ID’s error AADSTS7000215.)"
                  && declined == "The sign-in was declined on the sign-in page." && noUser == SQLServerEntraErrorText.tokenWithoutUser
                  && SQLServerEntraErrorText.plain(plain) == plain && SQLServerEntraErrorText.plain("AADSTS1: odd") == "AADSTS1: odd", secret)

        let certificate = SQLServerCertificateFile.read(Data(SQLServerConnectSamples.certificatePEM.utf8), fileName: "sql01.pem")
        let der = certificate.flatMap { pem -> Data? in
            let body = pem.pem.components(separatedBy: "\n").filter { !$0.hasPrefix("-----") }.joined()
            return Data(base64Encoded: body)
        }
        let fromDER = der.flatMap { SQLServerCertificateFile.read($0, fileName: "sql01.cer") }
        let facts = fromDER.flatMap(SQLServerCertificateFile.facts(of:))
        check("sqlserver connect: a pinned certificate is read from PEM or DER, with who it was issued to and its fingerprint",
              facts?.subject == "sql.pugshop.example" && facts?.fingerprint == SQLServerConnectSamples.certificateFingerprint
                  && fromDER?.pem.hasPrefix("-----BEGIN CERTIFICATE-----\n") == true
                  && SQLServerCertificateFile.read(Data("not a certificate".utf8), fileName: "x.cer") == nil, "\(String(describing: facts))")
    }

    // MARK: Settings

    /// SQL Server's settings: their defaults, keeping them, and the session options' summary.
    private static func checkSQLServerConnectSettings() {
        let suite = "com.pugglesoft.PuggleDB.SelfTest.SQLServerSettings"
        guard let defaults = UserDefaults(suiteName: suite) else { return }
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let fresh = AppSettings(defaults: defaults).sqlServer
        check("sqlserver connect: SQL Server's settings start as SQL Server's own tools do",
              fresh.resultsStyle == .grid && fresh.textColumnWidth == 256 && fresh.textLayout == .aligned && !fresh.copiesHeaders && fresh.valueLimit == 65_535
                  && fresh.maxValueLength == 65_535 && fresh.showsCompletionTime && !fresh.continuesAfterError && fresh.warnsAboutParameterLimit
                  && fresh.sessionOptions == SQLServerSessionOptions() && fresh.changedSessionOptions.isEmpty)
        fresh.resultsStyle = .text
        fresh.textColumnWidth = 9_000
        fresh.textLayout = .tabs
        fresh.copiesHeaders = true
        fresh.valueLimit = 0
        fresh.continuesAfterError = true
        fresh.warnsAboutParameterLimit = false
        fresh.queryCodeLanguage = .go
        var options = SQLServerSessionOptions()
        options.noCount = true
        options.xactAbort = true
        fresh.sessionOptions = options
        let kept = AppSettings(defaults: defaults).sqlServer
        check("sqlserver connect: SQL Server's settings are kept, a text column at most 8,192 characters, and 0 keeps values whole",
              kept.resultsStyle == .text && kept.textColumnWidth == 8_192 && kept.textLayout == .tabs && kept.copiesHeaders && kept.maxValueLength == nil
                  && kept.continuesAfterError && !kept.warnsAboutParameterLimit && kept.queryCodeLanguage == .go && kept.sessionOptions == options
                  && kept.changedSessionOptions == ["SET NOCOUNT ON", "SET XACT_ABORT ON"]
                  && SQLServerQuerySettings.summary(kept.changedSessionOptions) == "SET NOCOUNT ON and SET XACT_ABORT ON"
                  && SQLServerQuerySettings.summary([]) == "SQL Server’s defaults", kept.changedSessionOptions.joined(separator: ", "))
    }

    // MARK: A real server

    /// The editor against the real server: Test Connection with the window's own connection, a wrong password, and the
    /// connection string it writes.
    private static func checkSQLServerConnectLive(app: AppModel, connection: RelationalOpenConnection) async {
        let editor = SQLServerConnectionEditorState(app: app, draft: SQLServerConnectionDraft(saved: connection.saved), isNew: false)
        _ = await waitFor { !editor.draft.password.isEmpty }
        editor.test()
        _ = await waitFor(60) { !editor.isTesting }
        let steps = Dictionary(editor.testSteps.map { ($0.kind, $0) }, uniquingKeysWith: { _, last in last })
        check("sqlserver connect: Test Connection signs in to the real server from the editor, step by step",
              editor.testResult?.serverDescription.hasPrefix("SQL Server 20") == true && steps[.connecting]?.outcome == .succeeded
                  && steps[.authenticating]?.outcome == .succeeded && steps[.serverVersion]?.outcome == .succeeded
                  && steps[.listingDatabases]?.outcome == .succeeded && editor.testResult?.databases.contains("master") == true,
              editor.testFailure ?? editor.testSteps.map { "\($0.kind): \($0.detail)" }.joined(separator: " | "))

        let password = editor.draft.password
        editor.draft.password = "puggledb-t-wrong-password"
        editor.test()
        _ = await waitFor(60) { !editor.isTesting }
        let failure = editor.testFailure ?? ""
        check("sqlserver connect: a wrong password fails Test Connection with the server's refusal in a sentence, never the password",
              editor.testResult == nil && !failure.isEmpty && !failure.contains("puggledb-t-wrong-password")
                  && editor.testSteps.contains { $0.kind == .authenticating && $0.outcome == .failed }, failure)
        editor.draft.password = password

        let read = try? SQLServerConnectionString.parse(editor.draft.connectionString).profile
        let profile = editor.draft.makeProfile()
        check("sqlserver connect: the connection string the editor writes for the real server reads back its server, login and encryption",
              read?.host == profile.host && read?.port == profile.port && read?.authentication == profile.authentication
                  && read?.encryption == profile.encryption && read?.trustServerCertificate == profile.trustServerCertificate,
              editor.draft.connectionString)
        editor.close()
    }
}

/// The pages a self-test's sign-ins would have opened in the browser.
private final class SelfTestOpenedPages {
    var urls: [URL] = []
}

/// A made-up server whose login's password has expired: signing in throws `SQLServerPasswordChangeRequired` until the
/// password is changed, and then takes only the new one; the sessions are the sample server's.
nonisolated private final class SelfTestExpiredPasswordConnector: RelationalConnecting, SQLServerPasswordChanging {
    private let changes = OSAllocatedUnfairLock(initialState: [String]())

    /// The new passwords sign-ins changed to, in order.
    var changedTo: [String] { changes.withLock { $0 } }

    func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        try checkPassword(secrets)
        return try await SampleSQLServer.connector.test(saved, secrets: secrets, progress: progress)
    }

    func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        try checkPassword(secrets)
        return try await SampleSQLServer.connector.connect(saved, secrets: secrets)
    }

    func connect(_ profile: SQLServerProfile, secrets: ConnectionSecrets, changingPasswordTo newPassword: String) async throws -> any SQLServerSession {
        changes.withLock { $0.append(newPassword) }
        guard let session = try await SampleSQLServer.connector.connect(SavedConnection(sqlServer: profile), secrets: secrets) as? any SQLServerSession else {
            throw DatabaseError.configuration(message: "The sample server didn’t answer as SQL Server.")
        }
        return session
    }

    /// Refuses the expired password: anything but the last new one.
    private func checkPassword(_ secrets: ConnectionSecrets) throws {
        let current = changes.withLock { $0.last }
        guard let current, secrets.password == current else {
            throw SQLServerPasswordChangeRequired(user: "pug", server: "localhost:1433", hasExpired: true)
        }
    }
}

/// A connector that signs in as the client's Microsoft Entra ID sign-ins do, through the app's hooks (the device code
/// sheet for Device Code, the browser question for Browser), then connects to the sample server: the sign-in screens
/// from Test Connection, without a network.
nonisolated private struct SelfTestEntraConnector: RelationalConnecting {
    let hooks: SQLServerSignInHooks
    /// How long the made-up sign-in waits once the code shows.
    let wait: Duration

    func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        try await signIn(saved)
        return try await SampleSQLServer.connector.test(saved, secrets: secrets, progress: progress)
    }

    func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        try await signIn(saved)
        return try await SampleSQLServer.connector.connect(saved, secrets: secrets)
    }

    private func signIn(_ saved: SavedConnection) async throws {
        switch saved.sqlServer?.authentication {
        case .entraDeviceCode?:
            await hooks.showDeviceCode(SQLServerConnectSamples.deviceCodeMessage, SQLServerConnectSamples.deviceCodePage, SQLServerConnectSamples.deviceCode)
            try await Task.sleep(for: wait)
        case .entraInteractive?:
            guard await hooks.openBrowser(SQLServerConnectSamples.signInPage) else {
                throw DatabaseError.configuration(message: "The sign-in was cancelled.")
            }
        default:
            break
        }
    }
}
#endif
