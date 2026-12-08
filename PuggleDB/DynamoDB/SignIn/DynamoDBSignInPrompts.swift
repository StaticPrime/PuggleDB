import AppKit
import PuggleDBKit
import SwiftUI

/// The app's side of DynamoDB sign-ins that need the person, given to the Kit's connector: the browser opened for IAM
/// Identity Center, SAML and OpenID Connect, with a sheet saying so while the sign-in waits; a sheet for an MFA device's
/// code; sheets to choose the IAM role a SAML response offers, or the AWS account and role IAM Identity Center gives.
/// Cancel on any of them stops the sign-in: Test Connection's, or the window's connection signing in. A refresh token
/// goes to the keychain with the saved connection's secrets; an unsaved connection keeps none. MFA codes are never kept.
nonisolated struct DynamoDBSignInPrompts: DynamoDBSignInInteraction {
    func signInWaiting(_ wait: DynamoDBSignInWait?, for subject: DynamoDBSignInSubject) async {
        await DynamoDBSignInPrompter.showWaiting(wait, for: subject)
    }

    func openInBrowser(_ url: URL, for subject: DynamoDBSignInSubject) async throws {
        guard await DynamoDBSignInPrompter.open(url) else {
            throw AWSSignInError(.configuration, "PuggleDB couldn’t open your browser to sign in for “\(subject.connectionName)”.")
        }
    }

    /// Cancel on the sheet stops everything signing in to the connection, as the waiting sheet's Cancel does.
    func chooseRole(from roles: [AWSSAMLRole], for subject: DynamoDBSignInSubject) async throws -> AWSSAMLRole {
        guard let role = await DynamoDBSignInPrompter.askForRole(roles, for: subject) else {
            await DynamoDBSignInPrompter.cancel(subject.connectionID)
            throw CancellationError()
        }
        return role
    }

    /// Cancel on the sheet stops everything signing in to the connection.
    func chooseAccountRole(from assignments: [AWSIdentityCenterAssignment], for subject: DynamoDBSignInSubject) async throws
        -> AWSIdentityCenterAssignment {
        guard let chosen = await DynamoDBSignInPrompter.askForAccountRole(assignments, for: subject) else {
            await DynamoDBSignInPrompter.cancel(subject.connectionID)
            throw CancellationError()
        }
        return chosen
    }

    /// Cancel on the sheet stops everything signing in to the connection.
    func mfaCode(_ request: DynamoDBMFARequest, for subject: DynamoDBSignInSubject) async throws -> String {
        guard let code = await DynamoDBSignInPrompter.askForMFACode(request, for: subject) else {
            await DynamoDBSignInPrompter.cancel(subject.connectionID)
            throw CancellationError()
        }
        return code
    }

    func keep(_ token: String?, as kind: SecretKind, for subject: DynamoDBSignInSubject) async {
        await DynamoDBSignInPrompter.keep(token, as: kind, for: subject.connectionID)
    }
}

/// The sheets and keychain work of DynamoDB sign-ins, on the main thread.
@MainActor
enum DynamoDBSignInPrompter {
    /// The waiting sheet shown for each connection while its sign-in waits for the browser.
    private static var waiting: [ConnectionProfile.ID: SheetCloser] = [:]

    /// What Cancel stops for a connection while Test Connection signs in to it (set by the editor while it tests).
    static var testCancellers: [ConnectionProfile.ID: () -> Void] = [:]

    #if DEBUG
    /// The addresses the self-test was asked to open, in place of the browser (nil opens the browser).
    static var selfTestOpened: [URL]?
    /// Every wait shown since the self-test last cleared it, in order (nil for "no longer waiting").
    static var selfTestWaits: [DynamoDBSignInWait?] = []
    /// Chooses the IAM role in place of the sheet (nil shows the sheet; a choice of nil cancels).
    static var selfTestRole: (([AWSSAMLRole]) -> AWSSAMLRole?)?
    /// Chooses the account and role in place of the sheet (nil shows the sheet; a choice of nil cancels).
    static var selfTestAccountRole: (([AWSIdentityCenterAssignment]) -> AWSIdentityCenterAssignment?)?
    /// The accounts and roles each choice offered, in order.
    static var selfTestOfferedAccountRoles: [[AWSIdentityCenterAssignment]] = []
    /// Types the MFA code in place of the sheet, for each request (nil shows the sheet; a code of nil cancels).
    static var selfTestMFACode: ((DynamoDBMFARequest) -> String?)?
    /// Every MFA request the self-test answered, in order.
    static var selfTestMFARequests: [DynamoDBMFARequest] = []
    /// The tokens kept or forgotten ("oauthRefreshToken=…", "oauthRefreshToken=nil"), in place of the keychain (nil uses
    /// the keychain).
    static var selfTestKept: [String]?
    #endif

    /// Shows that the sign-in waits for the browser, with Open the Browser Again and Cancel, or closes it (nil).
    static func showWaiting(_ wait: DynamoDBSignInWait?, for subject: DynamoDBSignInSubject) {
        #if DEBUG
        selfTestWaits.append(wait)
        #endif
        waiting.removeValue(forKey: subject.connectionID)?.close()
        guard let wait else { return }
        #if DEBUG
        if selfTestOpened != nil { return }
        #endif
        let closer = SheetCloser()
        let view = DynamoDBSignInWaitingView(subject: subject, openAgain: {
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
    static func askForRole(_ roles: [AWSSAMLRole], for subject: DynamoDBSignInSubject) async -> AWSSAMLRole? {
        #if DEBUG
        if let selfTestRole { return selfTestRole(roles) }
        #endif
        return await RelationalConsoleSheets.present("IAM Role", over: window(for: subject.connectionID)) { finish in
            DynamoDBRoleChoiceView(subject: subject, roles: roles, finish: finish)
        }
    }

    /// Asks which AWS account and role to sign in with, over the window the sign-in is for; nil when the person cancels.
    static func askForAccountRole(_ assignments: [AWSIdentityCenterAssignment], for subject: DynamoDBSignInSubject) async
        -> AWSIdentityCenterAssignment? {
        #if DEBUG
        if let selfTestAccountRole {
            selfTestOfferedAccountRoles.append(assignments)
            return selfTestAccountRole(assignments)
        }
        #endif
        return await RelationalConsoleSheets.present("AWS Account", over: window(for: subject.connectionID)) { finish in
            DynamoDBAccountRoleChoiceView(subject: subject, assignments: assignments, finish: finish)
        }
    }

    /// Asks for the code an MFA device shows, over the window the sign-in is for; nil when the person cancels.
    static func askForMFACode(_ request: DynamoDBMFARequest, for subject: DynamoDBSignInSubject) async -> String? {
        #if DEBUG
        if let selfTestMFACode {
            selfTestMFARequests.append(request)
            return selfTestMFACode(request)
        }
        #endif
        return await RelationalConsoleSheets.present("MFA Code", over: window(for: subject.connectionID)) { finish in
            DynamoDBMFACodeView(subject: subject, request: request, finish: finish)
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

    /// Stops what's signing in to a connection: Test Connection's test, else the windows' connection while it connects.
    static func cancel(_ id: ConnectionProfile.ID) {
        if let stop = testCancellers[id] {
            stop()
            return
        }
        guard let app = (NSApp.delegate as? AppDelegate)?.app else { return }
        for window in app.dynamoDBWindows {
            guard let connection = window.workspace.connection(id) else { continue }
            if case .connecting = connection.state {
                connection.disconnect()
                connection.treeChanged()
            }
        }
    }

    /// The window a sign-in's sheets show over: the one in front holding the connection (over whatever sheet it shows,
    /// Test Connection's in the Connection Manager), else the window in front.
    static func window(for id: ConnectionProfile.ID) -> NSWindow? {
        guard let app = (NSApp.delegate as? AppDelegate)?.app else { return nil }
        if testCancellers[id] != nil { return DatabaseWindowController.frontmost?.presentingWindow }
        let holding = app.dynamoDBWindows.first { $0.workspace.connection(id) != nil && $0.window?.isMainWindow == true }
            ?? app.dynamoDBWindows.first { $0.workspace.connection(id) != nil }
        return (holding ?? DatabaseWindowController.frontmost)?.presentingWindow
    }
}

// MARK: - The sheets

/// The sheet shown while a sign-in waits for the person to finish in the browser.
struct DynamoDBSignInWaitingView: View {
    let subject: DynamoDBSignInSubject
    let openAgain: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Waiting for the browser…").font(.db(15, .semibold))
            }
            Text("PuggleDB opened your browser to sign in to AWS for “\(subject.connectionName)”. Finish signing in there; PuggleDB connects"
                 + "\(subject.toServer) when you have.")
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

/// The sheet that asks for the code an MFA device shows, to take on an IAM role whose trust policy asks for MFA.
struct DynamoDBMFACodeView: View {
    let subject: DynamoDBSignInSubject
    let request: DynamoDBMFARequest
    let finish: (String?) -> Void
    @State private var code = ""

    private var digits: String { code.filter { !$0.isWhitespace } }
    private var isSixDigits: Bool { digits.count == 6 && digits.allSatisfy { $0.isASCII && $0.isNumber } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("MFA code for “\(subject.connectionName)”")
                .font(.db(15, .semibold))
            Text(request.message)
                .font(.db(12))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let problem = request.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.db(12))
                    .foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TextField("123456", text: $code)
                .textFieldStyle(.roundedBorder)
                .font(.code(15))
                .frame(width: 140)
                .onSubmit { if isSixDigits { finish(digits) } }
                .accessibilityLabel("MFA code")
            Text("PuggleDB asks again when the role’s keys run out, and never keeps the code.")
                .font(.db(11))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { finish(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("Sign In") { finish(digits) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isSixDigits)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}

/// The sheet that asks which IAM role to sign in with, when a SAML response offers several.
struct DynamoDBRoleChoiceView: View {
    let subject: DynamoDBSignInSubject
    let roles: [AWSSAMLRole]
    let finish: (AWSSAMLRole?) -> Void
    @State private var chosen: AWSSAMLRole.ID?

    private var choice: AWSSAMLRole? { roles.first { $0.id == chosen } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose an IAM role for “\(subject.connectionName)”")
                .font(.db(15, .semibold))
            Text("The identity provider lets you sign in to AWS with any of these IAM roles. Choose the one to use DynamoDB with. To skip this next time, "
                 + "name the role in the connection’s settings.")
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

/// The sheet that asks which AWS account and role to sign in with, when IAM Identity Center gives several.
struct DynamoDBAccountRoleChoiceView: View {
    let subject: DynamoDBSignInSubject
    let assignments: [AWSIdentityCenterAssignment]
    let finish: (AWSIdentityCenterAssignment?) -> Void
    @State private var chosen: AWSIdentityCenterAssignment.ID?

    private var choice: AWSIdentityCenterAssignment? { assignments.first { $0.id == chosen } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose an AWS account for “\(subject.connectionName)”")
                .font(.db(15, .semibold))
            Text("IAM Identity Center lets you use these accounts and roles. Choose the one to use DynamoDB with. To skip this next time, name the "
                 + "account and role in the connection’s settings.")
                .font(.db(12))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            List(assignments, selection: $chosen) { assignment in
                VStack(alignment: .leading, spacing: 2) {
                    Text(assignment.roleName).font(.db(13, .medium))
                    Text(assignment.accountTitle)
                        .font(.db(11))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.vertical, 2)
                .tag(assignment.id)
                .accessibilityElement(children: .combine)
            }
            .frame(height: min(CGFloat(assignments.count) * 42 + 12, 280))
            .accessibilityLabel("AWS accounts and roles")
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
        .frame(width: 500)
        .onAppear { chosen = chosen ?? assignments.first?.id }
    }
}

extension DynamoDBSignInSubject {
    /// The server as the connection list names it, for the middle of a sentence: " to us-east-1", " to localhost:8000";
    /// empty when nothing names it.
    var toServer: String {
        let server = server.trimmingCharacters(in: .whitespacesAndNewlines)
        return server.isEmpty ? "" : " to " + server
    }
}
