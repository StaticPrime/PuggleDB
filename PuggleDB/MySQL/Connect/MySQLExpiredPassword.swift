import AppKit
import PuggleDBKit
import SwiftUI

/// A connector that can give a MySQL account whose password has expired (`MySQLPasswordExpired`) a new one.
nonisolated protocol MySQLPasswordChanging: Sendable {
    /// Signs in with the expired password (`secrets.password`) and changes it to `newPassword`; returns once the server
    /// has taken it. Throws why not, in a sentence that never holds a password.
    func changeExpiredPassword(of saved: SavedConnection, secrets: ConnectionSecrets, to newPassword: String) async throws
}

/// Choosing a new password when MySQL (or Amazon Aurora MySQL) says an account's has expired: asking for it in a sheet,
/// which has the server take it, keeping it in the keychain, and connecting with it. Windows ask as they connect
/// (`MySQLWindowConnector`), and the connection editor when Test Connection finds it (`MySQLConnectionEditorState`). The
/// sheet offers the new password to the account's other saved connections too (`passwordTaken`).
enum MySQLExpiredPassword {
    /// The question showing now, if one is, and the sheet it shows in.
    private(set) static var question: MySQLExpiredPasswordModel?
    private(set) static var sheet: NSWindow?
    /// The sheet's height limit, kept to its window's as the window is resized.
    private static var heightLimit: SheetHeightLimitFollower?
    /// Connections waiting to ask until the question showing is answered.
    private static var waiting: [CheckedContinuation<Void, Never>] = []

    // MARK: Connecting

    /// Connects with `attempt`. When the server says the account's password has expired and a MySQL window is connecting
    /// the connection, asks for a new one over that window, has the server take it, keeps it in the keychain, and
    /// connects with it. Connections that aren't a window's (a task's) aren't asked about: they fail with the sentence,
    /// as they do when the person cancels.
    nonisolated static func connecting(_ saved: SavedConnection, secrets: ConnectionSecrets, changer: any MySQLPasswordChanging,
                                       attempt: @Sendable (ConnectionSecrets) async throws -> any RelationalSession) async throws -> any RelationalSession {
        do {
            return try await attempt(secrets)
        } catch let expired as MySQLPasswordExpired {
            guard let newPassword = await askForWindow(connecting: saved, secrets: secrets, expired, changer: changer) else {
                throw Task.isCancelled ? CancellationError() : expired
            }
            try Task.checkCancellation()
            var renewed = secrets
            renewed.password = newPassword
            return try await attempt(renewed)
        }
    }

    /// Asks over the MySQL window that's connecting the connection; the new password once the server has taken it and
    /// it's in the keychain. Nil when no window is connecting it, when the password can't be changed here, and when the
    /// person cancels or disconnects.
    private static func askForWindow(connecting saved: SavedConnection, secrets: ConnectionSecrets, _ expired: MySQLPasswordExpired,
                                     changer: any MySQLPasswordChanging) async -> String? {
        guard expired.canChange, let app = (NSApp.delegate as? AppDelegate)?.app, let profile = saved.mySQL else { return nil }
        let controller = app.mySQLWindows.first { controller in
            controller.workspace.connections.contains { connection in
                guard connection.id == saved.id, case .connecting = connection.state else { return false }
                return true
            }
        }
        guard let controller else { return nil }
        let model = MySQLExpiredPasswordModel(expired: expired, profile: profile, connectionName: saved.displayName, isSaved: true,
                                              expiredPassword: secrets.password ?? "") { newPassword in
            try await changer.changeExpiredPassword(of: saved, secrets: secrets, to: newPassword)
        }
        model.otherConnections = sameAccountConnections(as: profile, except: saved.id, in: app.library)
        guard let newPassword = await ask(model, app: app, over: { [weak controller] in controller?.presentingWindow }) else { return nil }
        if let problem = await keep(newPassword, for: saved, in: app.library) {
            tell("The new password isn’t in your keychain", problem, over: controller.presentingWindow)
        }
        await passwordTaken(newPassword, asked: model, app: app, over: { [weak controller] in controller?.presentingWindow })
        return newPassword
    }

    // MARK: Asking

    /// Asks for a new password in a sheet over a window, which has the server take it; nil when the person cancels (or
    /// the connection's attempt is stopped) or there's no window. One question shows at a time: another waits for its
    /// answer.
    static func ask(_ model: MySQLExpiredPasswordModel, app: AppModel, over window: () -> NSWindow?) async -> String? {
        while question != nil {
            await withCheckedContinuation { waiting.append($0) }
        }
        defer {
            question = nil
            if !waiting.isEmpty { waiting.removeFirst().resume() }
        }
        guard !Task.isCancelled, let window = window() else { return nil }
        question = model
        Task { await model.readAdvice(from: app) }
        let newPassword = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                model.finished = { continuation.resume(returning: $0) }
                present(MySQLExpiredPasswordView(model: model), over: window)
            }
        } onCancel: {
            Task { @MainActor in model.cancel() }
        }
        if let sheet {
            if let parent = sheet.sheetParent { parent.endSheet(sheet) } else { sheet.close() }
        }
        sheet = nil
        heightLimit?.stop()
        heightLimit = nil
        return newPassword
    }

    /// Shows the question as a sheet over a window. It can't be closed but by its buttons (Escape is Cancel): the
    /// connection waits for an answer. PuggleDB asks for attention when it isn't in front.
    private static func present(_ view: MySQLExpiredPasswordView, over window: NSWindow) {
        let limit = SheetHeightLimitFollower(over: window)
        heightLimit = limit
        let host = NSHostingController(rootView: limit.limiting(view))
        host.sizingOptions = .preferredContentSize
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "New Password"
        sheet.styleMask = [.titled]
        sheet.isReleasedWhenClosed = false
        window.beginSheet(sheet)
        self.sheet = sheet
        if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
    }

    // MARK: Keeping it

    /// Keeps a connection's new password in the keychain, its other secrets as they are; what went wrong, in a sentence,
    /// or nil. A connection that's been deleted, or made another account's since, keeps what it has.
    static func keep(_ newPassword: String, for saved: SavedConnection, in library: LibraryModel) async -> String? {
        guard isSameAccount(library[saved.id]?.mySQL, saved.mySQL) else { return nil }
        do {
            try await library.secrets.setSecret(Data(newPassword.utf8), .password, for: saved.id)
            return nil
        } catch {
            return "The server has the new password, but PuggleDB couldn’t keep it, so type it in the connection’s settings. \(OpenConnection.message(error))"
        }
    }

    /// The account's other saved connections, which the question offers the new password to: those that sign in to the
    /// same server as the same account, with a password (`isSameAccount`), but for the one with `id`.
    static func sameAccountConnections(as profile: MySQLProfile, except id: ConnectionProfile.ID, in library: LibraryModel) -> [SavedConnection] {
        library.connections.filter { $0.id != id && isSameAccount($0.mySQL, profile) }
    }

    /// The server took the new password the question asked for: the sessions open in MySQL windows that signed in as that
    /// account sign their later connections in with it, and the account's other saved connections the question offered it
    /// to keep it in the keychain too, unless the person said not to. Which couldn't keep it is said over `window`.
    static func passwordTaken(_ newPassword: String, asked model: MySQLExpiredPasswordModel, app: AppModel, over window: () -> NSWindow?) async {
        for connection in app.mySQLWindows.flatMap(\.workspace.connections) where isSameAccount(connection.mySQLProfile, model.profile) {
            connection.mySQLSession?.usePassword(newPassword)
        }
        guard model.keepsForOthers else { return }
        var failed: [String] = []
        var problem: String?
        for other in model.otherConnections {
            guard let refusal = await keep(newPassword, for: other, in: app.library) else { continue }
            failed.append("“\(other.displayName)”")
            problem = problem ?? refusal
        }
        if let problem {
            tell("The new password isn’t in your keychain for \(ListFormatter.localizedString(byJoining: failed))", problem, over: window())
        }
    }

    /// Whether two connections' settings sign in to the same server as the same account, with a password.
    static func isSameAccount(_ first: MySQLProfile?, _ second: MySQLProfile?) -> Bool {
        guard let first, let second, case .password = first.authentication, case .password = second.authentication else { return false }
        return isSameServer(first, second)
            && first.authentication.userName?.trimmingCharacters(in: .whitespaces) == second.authentication.userName?.trimmingCharacters(in: .whitespaces)
    }

    /// Whether two connections' settings reach the same server, the same way.
    static func isSameServer(_ first: MySQLProfile, _ second: MySQLProfile) -> Bool {
        func host(_ text: String) -> String { text.trimmingCharacters(in: .whitespaces).lowercased() }
        func route(_ profile: MySQLProfile) -> [String] {
            let ssh = profile.usesSSH ? profile.ssh.map { host($0.host) + ":\($0.port)" } : nil
            return [ssh ?? "", profile.proxy.map { host($0.host) + ":\($0.port)" } ?? ""]
        }
        return host(first.host) == host(second.host) && first.effectivePort == second.effectivePort && route(first) == route(second)
    }
}

nonisolated extension MySQLWindowConnector: MySQLPasswordChanging {
    func changeExpiredPassword(of saved: SavedConnection, secrets: ConnectionSecrets, to newPassword: String) async throws {
        guard let profile = trusted(saved).mySQL else {
            throw DatabaseError.configuration(message: "“\(saved.displayName)” isn’t an Amazon Aurora MySQL or MySQL connection.")
        }
        try await base.changeExpiredPassword(profile, secrets: secrets, to: newPassword)
    }
}
