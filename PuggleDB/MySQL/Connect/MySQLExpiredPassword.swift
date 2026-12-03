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
/// (`MySQLWindowConnector`), and the connection editor when Test Connection finds it (`MySQLConnectionEditorState`).
enum MySQLExpiredPassword {
    /// The question showing now, if one is, and the sheet it shows in.
    private(set) static var question: MySQLExpiredPasswordModel?
    private(set) static var sheet: NSWindow?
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
        guard let newPassword = await ask(model, app: app, over: { [weak controller] in controller?.presentingWindow }) else { return nil }
        if let problem = await keep(newPassword, for: saved, in: app.library) {
            tell("The new password isn’t in your keychain", problem, over: controller.presentingWindow)
        }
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
        return newPassword
    }

    /// Shows the question as a sheet over a window. It can't be closed but by its buttons (Escape is Cancel): the
    /// connection waits for an answer. PuggleDB asks for attention when it isn't in front.
    private static func present(_ view: MySQLExpiredPasswordView, over window: NSWindow) {
        let host = NSHostingController(rootView: view)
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
