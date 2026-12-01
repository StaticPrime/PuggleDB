#if DEBUG
import AppKit
import PuggleDBKit
import SwiftUI

/// The Connect area's launch options, for screenshots of the SQL Server connection editor and of Microsoft Entra ID's
/// sign-in screens. They run after `-DBConnect` has connected the window's first sample connection
/// (`connectSampleSQLServer`). Prefix new options `-DBSQLServer`, and list them here:
/// - `-DBSQLServerEditor new|azure|edit|link`: the Connection Manager over the window, on the SQL Server editor for a new
///   SQL Server or Azure SQL Database connection, for the window's connection, or for a link (`-DBSQLServerLink <text>`,
///   else a sample `sqlserver://` one);
/// - `-DBSQLServerEditorTab server|authentication|encryption|ssh|proxy|advanced`: the editor's tab;
/// - `-DBSQLServerAuth sqlLogin|windows|kerberos|entraInteractive|entraDeviceCode|entraServicePrincipal|entraAccessToken`:
///   the sign-in, with sample settings;
/// - `-DBSQLServerEditorFill YES`: a pinned certificate, SSH, a proxy, the advanced settings and other keywords;
/// - `-DBSQLServerEditorProblem YES` saves, to show the first problem; `-DBSQLServerEditorTest YES` runs Test
///   Connection; `-DBSQLServerEditorString YES` opens the connection string sheet;
/// - `-DBSQLServerEditorDatabase <name>`: the new connection's database (empty for none), else pugshop;
/// - `-DBSQLServerSignIn browser|device|password`: a Microsoft Entra ID sign-in's question before the browser opens, its
///   device code sheet, or the question for an expired password's new one, with sample values. The browser never opens;
/// - `-DBSQLServerSessionOptionsSheet YES`: the default session options sheet, over the window.
///
/// Settings' SQL Server sections show with `-DBSettings results` or `queries` (`-DBSQLServerSessionOptions YES` opens the
/// session options sheet there).
extension DebugLaunchOptions {
    static func applySQLServerConnectOptions(in controller: SQLServerWindowController, connection: RelationalOpenConnection, database: String) async {
        if let screen = defaults.string(forKey: "DBSQLServerSignIn") { showSQLServerSignInScreen(screen, over: controller) }
        if let which = defaults.string(forKey: "DBSQLServerEditor") { await showSQLServerEditor(which, over: controller, connection: connection) }
        if defaults.bool(forKey: "DBSQLServerSessionOptionsSheet") { showSQLServerSessionOptions(over: controller) }
    }

    /// `-DBSQLServerSessionOptionsSheet`: Settings' session options sheet, over the window (a sheet over the Settings
    /// window isn't in its snapshot).
    private static func showSQLServerSessionOptions(over controller: SQLServerWindowController) {
        let settings = controller.app.settings.sqlServer
        var close: () -> Void = {}
        let sheet = SQLServerSessionOptionsSheet(title: "Default Session Options",
                                                 options: Binding(get: { settings.sessionOptions }, set: { settings.sessionOptions = $0 })) { close() }
        let panel = NSWindow(contentViewController: NSHostingController(rootView: sheet))
        close = { [weak panel] in if let panel { panel.sheetParent?.endSheet(panel) } }
        controller.presentingWindow?.beginSheet(panel)
    }

    /// `-DBSQLServerEditor`: the SQL Server editor in the Connection Manager, set up by the other editor options.
    private static func showSQLServerEditor(_ which: String, over controller: SQLServerWindowController, connection: RelationalOpenConnection) async {
        let app = controller.app
        guard let window = controller.window else { return }
        switch which.lowercased() {
        case "edit":
            ConnectionManager.show(app: app, over: window, startingWith: .edit(connection.id))
        case "link":
            ConnectionManager.show(app: app, over: window, startingWith: .connectionString(rawArgument("DBSQLServerLink") ?? SQLServerConnectSamples.link))
        default:
            ConnectionManager.show(app: app, over: window)
            let kind: DatabaseKind = which.lowercased() == "azure" ? .azureSQL : .sqlServer
            var draft = SQLServerConnectionDraft(kind: kind)
            draft.profile.name = kind == .azureSQL ? "Pug Shop (Azure)" : "Pug Shop Reports"
            draft.profile.host = kind == .azureSQL ? "pugshop.database.windows.net" : "sql01.pugshop.example"
            draft.profile.database = rawArgument("DBSQLServerEditorDatabase") ?? "pugshop"
            draft.user = "pug"
            draft.password = "pug-pass"
            ConnectionManager.shownState?.page = .sqlServerEditor(SQLServerConnectionEditorState(app: app, draft: draft, isNew: true))
        }
        guard case .sqlServerEditor(let editor)? = ConnectionManager.shownState?.page else { return }
        // An edited connection's secrets are read a moment after the editor opens.
        try? await Task.sleep(for: .milliseconds(150))
        if let method = defaults.string(forKey: "DBSQLServerAuth").flatMap(SQLServerSignInMethod.init(rawValue:)) {
            SQLServerConnectSamples.fill(&editor.draft, signingInWith: method)
        }
        if defaults.bool(forKey: "DBSQLServerEditorFill") { SQLServerConnectSamples.fillAdvanced(&editor.draft) }
        if let name = defaults.string(forKey: "DBSQLServerEditorTab"),
           let tab = SQLServerConnectionEditorState.Tab.allCases.first(where: { $0.rawValue.lowercased() == name.lowercased() }) {
            editor.tab = tab
        }
        if defaults.bool(forKey: "DBSQLServerEditorProblem") { _ = await editor.save() }
        if defaults.bool(forKey: "DBSQLServerEditorTest") { editor.test() }
        if defaults.bool(forKey: "DBSQLServerEditorString") { editor.showsConnectionString = true }
    }

    /// `-DBSQLServerSignIn`: one of Microsoft Entra ID's sign-in screens over the window, as a sign-in shows it; nothing
    /// opens in the browser.
    private static func showSQLServerSignInScreen(_ screen: String, over controller: SQLServerWindowController) {
        SQLServerSignInScreens.openURL = { _ in false }
        SQLServerSignInScreens.isSigningIn = { true }
        switch screen.lowercased() {
        case "password":
            let required = SQLServerPasswordChangeRequired(user: "pug", server: "sql01.pugshop.example:1433", hasExpired: true)
            Task { _ = await SQLServerPasswordChange.ask(required, connectionName: "Pug Shop Reports", over: controller.presentingWindow) }
        case "device":
            SQLServerSignInScreens.showDeviceCode(message: SQLServerConnectSamples.deviceCodeMessage, url: SQLServerConnectSamples.deviceCodePage,
                                                  code: SQLServerConnectSamples.deviceCode, over: controller.presentingWindow)
        default:
            Task { _ = await SQLServerSignInScreens.askToOpen(SQLServerConnectSamples.signInPage, over: controller.presentingWindow) }
        }
    }
}

/// Made-up values for the Connect area's screenshots and self-test checks: sign-in settings for each way of signing in,
/// a self-signed certificate to pin, an access token, a link, and Microsoft Entra ID's sign-in page and device code.
enum SQLServerConnectSamples {
    /// A made-up application (client) ID.
    nonisolated static let clientID = "6f1c2a9e-3b4d-4e8a-9c71-2d5b8e0f4a13"
    static let link = "sqlserver://pug@sql01.pugshop.example:1500?database=pugshop&encrypt=strict&app+name=Pug+Shop+Reports"

    /// The sign-in page a browser sign-in opens, for PuggleDB's made-up application, any work or school account.
    nonisolated static let signInPage = URL(string: "https://login.microsoftonline.com/organizations/oauth2/v2.0/authorize?client_id=\(clientID)"
        + "&response_type=code&redirect_uri=http%3A%2F%2Flocalhost%3A53122&response_mode=query"
        + "&scope=https%3A%2F%2Fdatabase.windows.net%2F%2F.default%20offline_access&state=b1c8&code_challenge=Qm9vay1vZi1wdWdz"
        + "&code_challenge_method=S256&login_hint=alice%40pugshop.example")!
    nonisolated static let deviceCodePage = URL(string: "https://microsoft.com/devicelogin")!
    nonisolated static let deviceCode = "D7KQ4MZ9P"
    nonisolated static let deviceCodeMessage = "To sign in, use a web browser to open the page https://microsoft.com/devicelogin and enter the code D7KQ4MZ9P to authenticate."

    /// A self-signed certificate for sql.pugshop.example (ECDSA P-256), to pin.
    static let certificatePEM = """
        -----BEGIN CERTIFICATE-----
        MIIBkTCCATegAwIBAgIULqHOlUATarXxHvdhp70WOsdMcfUwCgYIKoZIzj0EAwIw
        HjEcMBoGA1UEAwwTc3FsLnB1Z3Nob3AuZXhhbXBsZTAeFw0yNjEyMDEwMjQ2MTha
        Fw0zNjExMjgwMjQ2MThaMB4xHDAaBgNVBAMME3NxbC5wdWdzaG9wLmV4YW1wbGUw
        WTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAAQP62pcb9+VtAotVOYtXKHON5WTTDSf
        1dVyZl/118KBehoqUlkkLSQmb61L+UfZnYaWrEQM5sy/AlXmVeLaXssRo1MwUTAd
        BgNVHQ4EFgQUq87VNRcg1UEdTruA10rWE5seMXMwHwYDVR0jBBgwFoAUq87VNRcg
        1UEdTruA10rWE5seMXMwDwYDVR0TAQH/BAUwAwEB/zAKBggqhkjOPQQDAgNIADBF
        AiB2UHSuGjQYnsHj/uJ40DuVzgFaJcq1fddHzPyz7+7TdAIhALPt7n873yN1iUeG
        ROjRmMDHvf69aLjtC4dLsPPmOaKg
        -----END CERTIFICATE-----

        """
    /// The certificate's SHA-256 fingerprint.
    static let certificateFingerprint = "E0:BC:7F:C0:DE:63:75:83:43:59:C8:6D:77:CD:A6:0B:3F:BF:13:9D:0B:DB:70:A3:11:FA:AA:A7:97:91:8F:5D"

    /// A made-up access token (its signature is nonsense: only its claims are read) for an account and a resource,
    /// expiring a while from now (or before, for a negative interval).
    static func accessToken(account: String = "alice@pugshop.example", audience: String = "https://database.windows.net/",
                            expiresIn seconds: TimeInterval = 50 * 60) -> String {
        func part(_ json: String) -> String {
            Data(json.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let expires = Int(Date().addingTimeInterval(seconds).timeIntervalSince1970)
        return part(#"{"typ":"JWT","alg":"RS256","kid":"pug"}"#) + "." + part(#"{"aud":"\#(audience)","upn":"\#(account)","exp":\#(expires)}"#)
            + ".UHVnU2hvcFNpZ25hdHVyZQ"
    }

    /// Sample settings for a way of signing in.
    static func fill(_ draft: inout SQLServerConnectionDraft, signingInWith method: SQLServerSignInMethod) {
        draft.signIn = method
        switch method {
        case .sqlLogin:
            draft.user = "pug"
            draft.password = "pug-pass"
        case .windows:
            draft.windowsUser = "alice"
            draft.windowsDomain = "PUGSHOP"
            draft.password = "pug-pass"
        case .kerberos:
            draft.kerberosPrincipal = "alice@PUGSHOP.EXAMPLE"
        case .entraInteractive:
            draft.loginHint = "alice@pugshop.example"
        case .entraDeviceCode:
            break
        case .entraServicePrincipal:
            draft.clientID = clientID
            draft.tenantID = "pugshop.onmicrosoft.com"
            draft.clientSecret = "pug-secret"
        case .entraAccessToken:
            draft.accessToken = accessToken()
        }
    }

    /// A pinned certificate, an SSH tunnel and a proxy, the advanced settings and two other keywords.
    static func fillAdvanced(_ draft: inout SQLServerConnectionDraft) {
        draft.profile.encryption = .strict
        draft.profile.serverCertificate = CACertificate(fileName: "sql01.cer", pem: certificatePEM)
        draft.profile.hostNameInCertificate = "sql.pugshop.example"
        draft.profile.transport = .ssh
        draft.profile.ssh = SSHSettings(host: "bastion.pugshop.example", username: "deploy", authMethod: .password)
        draft.sshPassword = "ssh-pass"
        draft.profile.proxy = ProxySettings(kind: .socks5, host: "proxy.pugshop.example", port: 1080, username: "pug")
        draft.profile.applicationName = "Pug Shop Reports"
        draft.profile.applicationIntent = .readOnly
        draft.profile.multiSubnetFailover = true
        draft.profile.connectTimeoutSeconds = 30
        draft.profile.commandTimeoutSeconds = 300
        draft.profile.environment = .production
        draft.profile.color = .red
        draft.profile.isReadOnly = true
        draft.parameters = [ParameterRow(key: "Workstation ID", value: "PUG-MAC"), ParameterRow(key: "Current Language", value: "us_english")]
    }
}
#endif
