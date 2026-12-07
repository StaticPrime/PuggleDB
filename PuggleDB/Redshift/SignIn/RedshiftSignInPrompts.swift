import AppKit
import PuggleDBKit
import SwiftUI

/// The app's side of Redshift sign-ins that need the person, given to the app's `RedshiftConnector`: the browser opened
/// for single sign-on (SAML, OpenID Connect, IAM Identity Center) and Microsoft Entra ID, with a sheet saying so while
/// the sign-in waits; a sheet to choose the IAM role when the identity provider offers several; a sheet to paste a
/// token. Cancel on any of them stops the sign-in: Test Connection's, or the window's connection (or a console's own
/// session) signing in, with every other session of the connection waiting for it. A refresh token the identity
/// provider gives goes to the keychain with the saved connection's secrets; an unsaved connection keeps none.
nonisolated struct RedshiftSignInPrompts: RedshiftSignInInteraction {
    func signInWaiting(_ wait: RedshiftSignInWait?, for subject: RedshiftSignInSubject) async {
        await RedshiftSignInPrompter.showWaiting(wait, for: subject)
    }

    func openInBrowser(_ url: URL, for subject: RedshiftSignInSubject) async throws {
        guard await RedshiftSignInPrompter.open(url) else {
            throw RedshiftSignInError(.configuration, "PuggleDB couldn’t open your browser to sign in for “\(subject.connectionName)”.")
        }
    }

    /// Cancel on the sheet stops everything signing in to the connection, as the waiting sheet's Cancel does.
    func chooseRole(from roles: [RedshiftSAMLRole], for subject: RedshiftSignInSubject) async throws -> RedshiftSAMLRole {
        guard let role = await RedshiftSignInPrompter.askForRole(roles, for: subject) else {
            await RedshiftSignInPrompter.cancel(subject.connectionID)
            throw CancellationError()
        }
        return role
    }

    /// Cancel on the sheet stops everything signing in to the connection, as the waiting sheet's Cancel does.
    func pastedToken(_ kind: RedshiftPastedTokenKind, for subject: RedshiftSignInSubject, problem: String?) async throws -> String {
        guard let token = await RedshiftSignInPrompter.askForToken(kind, for: subject, problem: problem) else {
            await RedshiftSignInPrompter.cancel(subject.connectionID)
            throw CancellationError()
        }
        return token
    }

    func keep(_ token: String?, as kind: SecretKind, for subject: RedshiftSignInSubject) async {
        await RedshiftSignInPrompter.keep(token, as: kind, for: subject.connectionID)
    }
}

/// The sheets and keychain work of Redshift sign-ins, on the main thread.
@MainActor
enum RedshiftSignInPrompter {
    /// The waiting sheet shown for each connection while its sign-in waits for the browser.
    private static var waiting: [ConnectionProfile.ID: SheetCloser] = [:]

    /// What Cancel stops for a connection while Test Connection signs in to it (set by the editor while it tests).
    static var testCancellers: [ConnectionProfile.ID: () -> Void] = [:]

    #if DEBUG
    /// The addresses the self-test was asked to open, in place of the browser; it plays the browser with them (nil
    /// opens the browser).
    static var selfTestOpened: [URL]?
    /// Every wait shown since the self-test last cleared it, in order (nil for "no longer waiting").
    static var selfTestWaits: [RedshiftSignInWait?] = []
    /// Chooses the IAM role in place of the sheet, from the roles offered (nil shows the sheet; a choice of nil cancels).
    static var selfTestRole: (([RedshiftSAMLRole]) -> RedshiftSAMLRole?)?
    /// The roles each choice offered, in order.
    static var selfTestOfferedRoles: [[RedshiftSAMLRole]] = []
    /// The token the self-test pastes in place of the sheet (nil shows the sheet).
    static var selfTestToken: String?
    /// Why each token the self-test pasted was asked for again (nil the first time), in order.
    static var selfTestProblems: [String?] = []
    /// The tokens kept or forgotten ("oauthRefreshToken=…", "oauthRefreshToken=nil"), in place of the keychain (nil uses
    /// the keychain).
    static var selfTestKept: [String]?
    #endif

    /// Shows that the sign-in waits for the browser, with Open the Browser Again and Cancel, or closes it (nil).
    static func showWaiting(_ wait: RedshiftSignInWait?, for subject: RedshiftSignInSubject) {
        #if DEBUG
        selfTestWaits.append(wait)
        #endif
        waiting.removeValue(forKey: subject.connectionID)?.close()
        guard let wait else { return }
        #if DEBUG
        if selfTestOpened != nil { return }
        #endif
        let closer = SheetCloser()
        let view = RedshiftSignInWaitingView(wait: wait, subject: subject, openAgain: {
            if case .browser(let url) = wait { _ = open(url) }
        }, cancel: {
            waiting.removeValue(forKey: subject.connectionID)?.close()
            cancel(subject.connectionID)
        })
        let sheet = NSWindow(contentViewController: NSHostingController(rootView: view))
        sheet.title = "Signing In"
        sheet.styleMask = [.titled]
        sheet.isReleasedWhenClosed = false
        closer.window = sheet
        waiting[subject.connectionID] = closer
        if let window = window(for: subject.connectionID) { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }

    /// Opens an address in the person's browser.
    static func open(_ url: URL) -> Bool {
        #if DEBUG
        if selfTestOpened != nil {
            selfTestOpened?.append(url)
            return true
        }
        #endif
        return NSWorkspace.shared.open(url)
    }

    /// Asks which IAM role to sign in with, over the window the sign-in is for; nil when the person cancels.
    static func askForRole(_ roles: [RedshiftSAMLRole], for subject: RedshiftSignInSubject) async -> RedshiftSAMLRole? {
        #if DEBUG
        if let selfTestRole {
            selfTestOfferedRoles.append(roles)
            return selfTestRole(roles)
        }
        #endif
        return await RelationalConsoleSheets.present("IAM Role", over: window(for: subject.connectionID)) { finish in
            RedshiftRoleChoiceView(subject: subject, roles: roles, finish: finish)
        }
    }

    /// Asks for a token to paste, over the window the sign-in is for; nil when the person cancels.
    static func askForToken(_ kind: RedshiftPastedTokenKind, for subject: RedshiftSignInSubject, problem: String?) async -> String? {
        #if DEBUG
        if let selfTestToken {
            selfTestProblems.append(problem)
            return selfTestToken
        }
        #endif
        return await RelationalConsoleSheets.present("Token", over: window(for: subject.connectionID)) { finish in
            RedshiftPastedTokenView(subject: subject, kind: kind, problem: problem, finish: finish)
        }
    }

    /// Keeps a token with a saved connection's secrets, or forgets it (nil); nothing for a connection that isn't saved.
    static func keep(_ token: String?, as kind: SecretKind, for id: ConnectionProfile.ID) async {
        #if DEBUG
        if selfTestKept != nil {
            selfTestKept?.append("\(kind.rawValue)=\(token ?? "nil")")
            return
        }
        #endif
        guard let app = (NSApp.delegate as? AppDelegate)?.app, app.library[id] != nil else { return }
        try? await app.library.secrets.setSecret(token.flatMap { $0.isEmpty ? nil : Data($0.utf8) }, kind, for: id)
    }

    /// Signs every Redshift connection out of its identity provider: what this run holds for their sign-ins is forgotten
    /// (`RedshiftSignInMemory`), and so are the refresh tokens kept in the keychain for saved connections. Sessions
    /// already open stay open.
    static func signOutAll() async {
        RedshiftSignInMemory.signOutAll()
        guard let app = (NSApp.delegate as? AppDelegate)?.app else { return }
        for saved in app.library.connections where saved.redshift?.authentication.secretKinds.contains(.oauthRefreshToken) == true {
            await keep(nil, as: .oauthRefreshToken, for: saved.id)
        }
    }

    /// Stops what's signing in to a connection: Test Connection's test, else the windows' connection while it connects
    /// and the consoles still opening their own sessions on it (their tabs close).
    static func cancel(_ id: ConnectionProfile.ID) {
        if let stop = testCancellers[id] {
            stop()
            return
        }
        guard let app = (NSApp.delegate as? AppDelegate)?.app else { return }
        for window in app.relationalWindows {
            guard let connection = window.workspace.connection(id) else { continue }
            if case .connecting = connection.state {
                connection.disconnect()
                connection.treeChanged()
            }
            window.workspace.closeTabs { tab in tab.console.map { $0.connection === connection && $0.connectionState == .connecting } ?? false }
        }
    }

    /// The window a sign-in's sheets show over: the one in front holding the connection (over whatever sheet it shows,
    /// Test Connection's in the Connection Manager), else the window in front.
    static func window(for id: ConnectionProfile.ID) -> NSWindow? {
        guard let app = (NSApp.delegate as? AppDelegate)?.app else { return nil }
        if testCancellers[id] != nil { return DatabaseWindowController.frontmost?.presentingWindow }
        let holding = app.relationalWindows.first { $0.workspace.connection(id) != nil && $0.window?.isMainWindow == true }
            ?? app.relationalWindows.first { $0.workspace.connection(id) != nil }
        return (holding ?? DatabaseWindowController.frontmost)?.presentingWindow
    }
}

// MARK: - The sheets

/// The sheet shown while a sign-in waits for the person to finish in the browser.
struct RedshiftSignInWaitingView: View {
    let wait: RedshiftSignInWait
    let subject: RedshiftSignInSubject
    let openAgain: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Waiting for the browser…").font(.db(15, .semibold))
            }
            Text("PuggleDB opened your browser to sign in for “\(subject.connectionName)”. Finish signing in there; PuggleDB connects\(subject.toServer) when you have.")
                .font(.db(12))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Open the Browser Again") { openAgain() }
                Spacer()
                Button("Cancel") { cancel() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

/// The sheet that asks which IAM role to sign in with, when the identity provider offers several.
struct RedshiftRoleChoiceView: View {
    let subject: RedshiftSignInSubject
    let roles: [RedshiftSAMLRole]
    let finish: (RedshiftSAMLRole?) -> Void
    @State private var chosen: RedshiftSAMLRole.ID?

    private var choice: RedshiftSAMLRole? { roles.first { $0.id == chosen } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose an IAM role for “\(subject.connectionName)”")
                .font(.db(15, .semibold))
            Text("The identity provider lets you sign in to AWS with any of these IAM roles. Choose the one to sign in to Redshift with. To skip this next time, name the role in the connection’s settings.")
                .font(.db(12))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            List(roles, selection: $chosen) { role in
                VStack(alignment: .leading, spacing: 2) {
                    Text(role.name).font(.db(13, .medium))
                    Text(role.roleARN)
                        .font(.code(11))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.vertical, 2)
                .tag(role.id)
                .accessibilityElement(children: .combine)
            }
            .frame(height: min(CGFloat(roles.count) * 42 + 12, 240))
            .accessibilityLabel("IAM roles")
            HStack {
                Spacer()
                Button("Cancel") { finish(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("Sign In") { finish(choice) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(choice == nil)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear { chosen = chosen ?? roles.first?.id }
    }
}

/// The sheet that asks for a token to paste: what kind the connection takes, and why it's asked again.
struct RedshiftPastedTokenView: View {
    let subject: RedshiftSignInSubject
    let kind: RedshiftPastedTokenKind
    let problem: String?
    let finish: (String?) -> Void
    @State private var token = ""

    private var trimmed: String { token.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Paste a token for “\(subject.connectionName)”")
                .font(.db(15, .semibold))
            Text(explanation)
                .font(.db(12))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.db(12))
                    .foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            SecureField(kind.displayName, text: $token)
                .textFieldStyle(.roundedBorder)
                .font(.code(12))
                .onSubmit { if !trimmed.isEmpty { finish(trimmed) } }
                .accessibilityLabel(kind.displayName)
            Text("PuggleDB keeps it only in memory, until it quits.")
                .font(.db(11))
                .foregroundStyle(Theme.textSecondary)
            HStack {
                Spacer()
                Button("Cancel") { finish(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("Sign In") { finish(trimmed) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(trimmed.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private var explanation: String {
        switch kind {
        case .identityProviderJWT:
            "Redshift signs you in\(subject.toServer) with a token from your organization’s identity provider. Paste the access token it gave you."
        case .identityCenterAccessToken:
            "Redshift signs you in\(subject.toServer) with an access token from IAM Identity Center. Paste the one you were given."
        case .identityCenterJWT:
            "Redshift signs you in\(subject.toServer) with a token from an identity provider that IAM Identity Center trusts. Paste the token it gave you."
        }
    }
}

extension RedshiftSignInSubject {
    /// The server as the connection list names it, for the middle of a sentence: " to examplecluster in us-west-2", or
    /// " to " and the endpoint; empty when nothing names it.
    var toServer: String {
        let server = server.trimmingCharacters(in: .whitespacesAndNewlines)
        return server.isEmpty ? "" : " to " + server
    }
}
