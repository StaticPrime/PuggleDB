import AppKit
import PuggleDBKit
import SwiftUI

/// A connector that can sign in while changing a SQL Server login's password, as SQL Server asks of a login whose
/// password has expired or must be changed (`SQLServerPasswordChangeRequired`).
nonisolated protocol SQLServerPasswordChanging: Sendable {
    /// A live session whose first sign-in changes the login's password from `secrets.password` to `newPassword`.
    func connect(_ profile: SQLServerProfile, secrets: ConnectionSecrets, changingPasswordTo newPassword: String) async throws -> any SQLServerSession
}

nonisolated extension SQLServerConnector: SQLServerPasswordChanging {}

/// The app's SQL Server connector for windows and tasks: PuggleDB's client, plus a new password asked for when a
/// window's connection meets a login whose password has expired or must be changed. The new password is sent with the
/// sign-in, then kept in the keychain. Connections that aren't a window's (a task's) aren't asked about: they fail with
/// the client's sentence.
nonisolated struct SQLServerPasswordChangingConnector: RelationalConnecting, SQLServerPasswordChanging {
    let base: any RelationalConnecting & SQLServerPasswordChanging

    func test(_ saved: SavedConnection, secrets: ConnectionSecrets, progress: @escaping @Sendable (ConnectionTestStep) -> Void) async throws
        -> RelationalTestResult {
        try await base.test(saved, secrets: secrets, progress: progress)
    }

    func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> any RelationalSession {
        do {
            return try await base.connect(saved, secrets: secrets)
        } catch let required as SQLServerPasswordChangeRequired {
            guard let profile = saved.sqlServer, let newPassword = await SQLServerPasswordChange.askForWindow(connecting: saved, required) else {
                throw required
            }
            let session = try await base.connect(profile, secrets: secrets, changingPasswordTo: newPassword)
            await SQLServerPasswordChange.keep(newPassword, for: saved)
            return session
        }
    }

    func connect(_ profile: SQLServerProfile, secrets: ConnectionSecrets, changingPasswordTo newPassword: String) async throws -> any SQLServerSession {
        try await base.connect(profile, secrets: secrets, changingPasswordTo: newPassword)
    }
}

/// Asking for a SQL Server login's new password when SQL Server says it has expired or must be changed, and keeping it
/// in the keychain once the server has taken it.
enum SQLServerPasswordChange {
    /// The question showing now, if one is.
    private(set) static var question: SQLServerPasswordChangeModel?

    /// Asks for a new password in a sheet over `window` (the window in front without one), saying why and for which
    /// connection; nil when the person cancels.
    static func ask(_ required: SQLServerPasswordChangeRequired, connectionName: String, over window: NSWindow? = nil) async -> String? {
        question?.finish(nil)
        let model = SQLServerPasswordChangeModel(required: required, connectionName: connectionName)
        question = model
        var panel: NSWindow?
        let parent = window ?? DatabaseWindowController.frontmost?.presentingWindow
        // Kept to the window's height as it's resized while the question shows.
        let heightLimit = SheetHeightLimitFollower(over: parent)
        let newPassword = await withCheckedContinuation { continuation in
            model.finished = { continuation.resume(returning: $0) }
            panel = SQLServerSignInScreens.present(heightLimit.limiting(SQLServerPasswordChangeView(model: model)), title: "New Password", over: parent)
        }
        if let panel { SQLServerSignInScreens.dismiss(panel) }
        heightLimit.stop()
        if question === model { question = nil }
        return newPassword
    }

    /// Asks for a new password when a SQL Server window is connecting the connection, over that window; nil when no
    /// window is (a task connects it), or when the person cancels.
    static func askForWindow(connecting saved: SavedConnection, _ required: SQLServerPasswordChangeRequired) async -> String? {
        guard let app = (NSApp.delegate as? AppDelegate)?.app, let window = window(connecting: saved, in: app) else { return nil }
        return await ask(required, connectionName: saved.displayName, over: window.presentingWindow)
    }

    /// The SQL Server window that's connecting the connection, if one is.
    private static func window(connecting saved: SavedConnection, in app: AppModel) -> SQLServerWindowController? {
        app.sqlServerWindows.first { window in
            window.workspace.connections.contains { connection in
                guard connection.id == saved.id else { return false }
                if case .connecting = connection.state { return true }
                return false
            }
        }
    }

    /// Keeps the new password of a window's connection in the keychain, with its other secrets as they were; when the
    /// keychain won't take it, an alert over that window says so.
    static func keep(_ newPassword: String, for saved: SavedConnection) async {
        guard let app = (NSApp.delegate as? AppDelegate)?.app, let account = saved.sqlServer,
              let problem = await keep(newPassword, for: account, in: app.library) else { return }
        let window = window(connecting: saved, in: app)?.presentingWindow ?? DatabaseWindowController.frontmost?.presentingWindow
        tell("The new password isn’t in your keychain", problem, over: window)
    }

    /// Keeps the new password of the login `account` signs in as in a library's secrets, with the connection's other
    /// secrets as they are, whether or not they can be read; what went wrong, in a sentence, or nil. A connection that's
    /// been deleted, or that signs in to another server or as another login since, keeps what it has: the password isn't
    /// its login's. Only the password is written, so settings saved meanwhile aren't saved over.
    static func keep(_ newPassword: String, for account: SQLServerProfile, in library: LibraryModel) async -> String? {
        guard let saved = library[account.id], isSameAccount(saved.sqlServer, account) else { return nil }
        do {
            try await library.secrets.setSecret(Data(newPassword.utf8), .password, for: saved.id)
            return nil
        } catch {
            return "The server has the new password, but PuggleDB couldn’t keep it, so type it in the connection’s settings. \(OpenConnection.message(error))"
        }
    }

    /// Whether two connections' settings sign in to the same server as the same SQL Server login.
    static func isSameAccount(_ first: SQLServerProfile?, _ second: SQLServerProfile?) -> Bool {
        guard let first, let second, case .sqlLogin(let firstUser) = first.authentication, case .sqlLogin(let secondUser) = second.authentication else {
            return false
        }
        return isSameServer(first, second) && firstUser.trimmingCharacters(in: .whitespaces) == secondUser.trimmingCharacters(in: .whitespaces)
    }

    /// Whether two connections' settings reach the same server, the same way: its host, its port (or, without one, its
    /// named instance), and the SSH tunnel and proxy they go through.
    static func isSameServer(_ first: SQLServerProfile, _ second: SQLServerProfile) -> Bool {
        func host(_ text: String) -> String { text.trimmingCharacters(in: .whitespaces).lowercased() }
        func place(_ profile: SQLServerProfile) -> String {
            if let port = profile.port { return String(port) }
            let instance = host(profile.instanceName ?? "")
            return instance.isEmpty ? String(SQLServerProfile.defaultPort) : "\\" + instance
        }
        func route(_ profile: SQLServerProfile) -> [String] {
            let ssh = profile.usesSSH ? profile.ssh.map { host($0.host) + ":\($0.port)" } : nil
            return [ssh ?? "", profile.proxy.map { host($0.host) + ":\($0.port)" } ?? ""]
        }
        return host(first.host) == host(second.host) && place(first) == place(second) && route(first) == route(second)
    }
}

/// The new password question while it shows: why it's asked, the two fields, and the answer.
@Observable
final class SQLServerPasswordChangeModel {
    let required: SQLServerPasswordChangeRequired
    let connectionName: String
    var newPassword = ""
    var confirmation = ""
    /// Hears the new password (nil for Cancel), once.
    @ObservationIgnored var finished: ((String?) -> Void)?

    init(required: SQLServerPasswordChangeRequired, connectionName: String) {
        self.required = required
        self.connectionName = connectionName
    }

    /// What's wrong with the fields, in a sentence; nil when the password can be sent.
    var problem: String? {
        if newPassword.isEmpty { return nil }
        if newPassword != confirmation { return confirmation.isEmpty ? nil : "The two passwords aren’t the same." }
        return nil
    }

    var canChange: Bool { !newPassword.isEmpty && newPassword == confirmation }

    /// Answers the question (only the first answer counts).
    func finish(_ password: String?) {
        guard let finished else { return }
        self.finished = nil
        finished(password)
    }
}

/// The question for a SQL Server login's new password: why (expired, or to be changed before its first use), the new
/// password twice, Cancel and Change Password. The server checks it against its password policy.
struct SQLServerPasswordChangeView: View {
    @Bindable var model: SQLServerPasswordChangeModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "key.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.required.hasExpired ? "The password has expired" : "The password must be changed").font(.db(14, .bold))
                    Text("SQL Server asks for a new password for \(model.required.user) on \(model.required.server) before “\(model.connectionName)” can sign in. PuggleDB sends it as it signs in, then keeps it in your keychain.")
                        .font(.db(12))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .scrollsWhenShort()
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("New password:").font(.db(12.5)).gridColumnAlignment(.trailing)
                    SecureField("", text: $model.newPassword).textFieldStyle(.roundedBorder).frame(width: 260)
                        .accessibilityLabel("New password")
                }
                GridRow {
                    Text("Confirm:").font(.db(12.5))
                    SecureField("", text: $model.confirmation).textFieldStyle(.roundedBorder).frame(width: 260)
                        .accessibilityLabel("Confirm the new password")
                }
            }
            .padding(.leading, 36)
            if let problem = model.problem {
                Text(problem).font(.db(11.5)).foregroundStyle(Theme.danger).padding(.leading, 36)
            }
            Text("The server’s password policy decides what it takes: often a length, and a mix of letters, digits and symbols.")
                .font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true).padding(.leading, 36)
            HStack {
                Spacer()
                Button("Cancel") { model.finish(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("Change Password") { model.finish(model.newPassword) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canChange)
            }
        }
        .padding(20)
        .frame(width: 520)
        .fitsSheetHeightLimit()
    }
}
