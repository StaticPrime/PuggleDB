import AppKit
import PuggleDBKit
import SwiftUI

/// The app's side of Snowflake sign-ins that need the person, given to the app's `SnowflakeConnector`: a sheet asking for
/// the passcode from an authenticator app; a sheet saying to approve the sign-in on the phone while a push waits; the
/// browser opened for single sign-on and OAuth, with a sheet saying so while it waits. Cancel on any of them stops the
/// sign-in: Test Connection's, or the window's connection (or a console's own session) signing in. Tokens the server
/// gives to keep (an MFA token, an ID token, an OAuth refresh token) go to the keychain with the saved connection's
/// secrets; an unsaved connection keeps none.
nonisolated struct SnowflakeSignInPrompts: SnowflakeSignInInteraction {
    /// Cancel on the passcode sheet stops everything signing in to the connection, as the waiting sheets' Cancel does,
    /// so the window doesn't stay at Signing In.
    func passcode(for context: SnowflakeSignInContext, problem: String?) async throws -> String {
        guard let passcode = await SnowflakeSignInPrompter.askForPasscode(context, problem: problem) else {
            await SnowflakeSignInPrompter.cancel(context.connectionID)
            throw CancellationError()
        }
        return passcode
    }

    func signInWaiting(_ wait: SnowflakeSignInWait?, for context: SnowflakeSignInContext) async {
        await SnowflakeSignInPrompter.showWaiting(wait, for: context)
    }

    func openInBrowser(_ url: URL, for context: SnowflakeSignInContext) async throws {
        guard await SnowflakeSignInPrompter.open(url) else {
            throw SnowflakeError(.configuration, message: "PuggleDB couldn’t open your browser to sign in to \(context.account).")
        }
    }

    func keep(_ token: String?, as kind: SecretKind, for context: SnowflakeSignInContext) async {
        await SnowflakeSignInPrompter.keep(token, as: kind, for: context.connectionID)
    }
}

/// The sheets and keychain work of Snowflake sign-ins, on the main thread.
@MainActor
enum SnowflakeSignInPrompter {
    /// The waiting sheet shown for each connection while its sign-in waits for the person.
    private static var waiting: [ConnectionProfile.ID: SheetCloser] = [:]

    /// What Cancel stops for a connection while Test Connection signs in to it (set by the editor while it tests).
    static var testCancellers: [ConnectionProfile.ID: () -> Void] = [:]

    #if DEBUG
    /// The passcode the self-test types, in place of the sheet (nil shows the sheet).
    static var selfTestPasscode: String?
    /// Why each passcode the self-test typed was asked for again (nil the first time), in order.
    static var selfTestProblems: [String?] = []
    /// Every wait shown since the self-test last cleared it, in order (nil for "no longer waiting").
    static var selfTestWaits: [SnowflakeSignInWait?] = []
    /// The addresses the self-test was asked to open, in place of the browser.
    static var selfTestOpened: [URL]?
    /// The tokens kept or forgotten ("idToken=…", "mfaToken=nil"), in place of the keychain (nil uses the keychain).
    static var selfTestKept: [String]?
    #endif

    /// Asks for the passcode over the window the sign-in is for; nil when the person cancels.
    static func askForPasscode(_ context: SnowflakeSignInContext, problem: String?) async -> String? {
        #if DEBUG
        if let selfTestPasscode {
            selfTestProblems.append(problem)
            return selfTestPasscode
        }
        #endif
        return await RelationalConsoleSheets.present("Passcode", over: window(for: context.connectionID)) { finish in
            SnowflakePasscodeView(context: context, problem: problem, finish: finish)
        }
    }

    /// Shows what the sign-in waits for, with Cancel, or closes it (nil).
    static func showWaiting(_ wait: SnowflakeSignInWait?, for context: SnowflakeSignInContext) {
        #if DEBUG
        selfTestWaits.append(wait)
        #endif
        waiting.removeValue(forKey: context.connectionID)?.close()
        guard let wait else { return }
        #if DEBUG
        if selfTestOpened != nil { return }
        #endif
        let closer = SheetCloser()
        let view = SnowflakeSignInWaitingView(wait: wait, context: context, openAgain: { if case .browser(let url) = wait { _ = open(url) } }) {
            waiting.removeValue(forKey: context.connectionID)?.close()
            cancel(context.connectionID)
        }
        let sheet = NSWindow(contentViewController: NSHostingController(rootView: view))
        sheet.title = "Signing In"
        sheet.styleMask = [.titled]
        closer.window = sheet
        waiting[context.connectionID] = closer
        if let window = window(for: context.connectionID) { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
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

    /// Stops what's signing in to a connection: Test Connection's test, else the windows' connection while it connects,
    /// else the consoles still opening their own sessions on it (their tabs close).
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
                continue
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

/// The passcode sheet: who's signing in, why it's asked again, and the passcode from the authenticator app.
struct SnowflakePasscodeView: View {
    let context: SnowflakeSignInContext
    let problem: String?
    let finish: (String?) -> Void
    @State private var passcode = ""

    private var trimmed: String { passcode.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Enter the passcode for “\(context.connectionName)”")
                .font(.db(15, .semibold))
            Text("Snowflake asks \(context.user) for a second factor to sign in to \(context.account). Enter the passcode your authenticator app shows.")
                .font(.db(12))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.db(12))
                    .foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TextField("Passcode", text: $passcode)
                .textFieldStyle(.roundedBorder)
                .font(.code(14))
                .frame(width: 160)
                .onSubmit { if !trimmed.isEmpty { finish(trimmed) } }
                .accessibilityLabel("Passcode")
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
        .frame(width: 420)
    }
}

/// The sheet shown while a sign-in waits for the person: to approve it on their phone, or to finish in the browser.
struct SnowflakeSignInWaitingView: View {
    let wait: SnowflakeSignInWait
    let context: SnowflakeSignInContext
    let openAgain: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(title).font(.db(15, .semibold))
            }
            Text(message)
                .font(.db(12))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                if case .browser = wait {
                    Button("Open the Browser Again") { openAgain() }
                }
                Spacer()
                Button("Cancel") { cancel() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private var title: String {
        switch wait {
        case .push: "Approve the sign-in on your phone"
        case .browser: "Waiting for the browser…"
        }
    }

    private var message: String {
        switch wait {
        case .push:
            "PuggleDB is signing in to \(context.account) as \(context.user) for “\(context.connectionName)”. Approve the notification on your phone to go on."
        case .browser:
            "PuggleDB opened your browser to sign in to \(context.account) for “\(context.connectionName)”. Finish signing in there; PuggleDB goes on when you have."
        }
    }
}
