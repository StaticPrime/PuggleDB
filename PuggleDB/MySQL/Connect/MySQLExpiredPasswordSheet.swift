import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The question for a new password while it shows: why it's asked, the two fields, and what the server said to the last
/// try. The sheet stays until the server takes a password, so one it refuses can be changed for another.
@Observable
final class MySQLExpiredPasswordModel {
    let expired: MySQLPasswordExpired
    let profile: MySQLProfile
    let connectionName: String
    /// Whether the connection is saved, so its keychain item gets the new password at once.
    let isSaved: Bool
    /// The account's other saved connections (`MySQLExpiredPassword.sameAccountConnections`), whose keychain items get the
    /// new password too while `keepsForOthers` is on, as it is at first.
    var otherConnections: [SavedConnection] = []
    var keepsForOthers = true
    var newPassword = "" {
        didSet { if newPassword != oldValue { refusal = nil } }
    }
    var confirmation = ""
    /// Whether the server is being given the new password.
    private(set) var isChanging = false
    /// Why the server didn't take the last password, in a sentence, until another is typed.
    private(set) var refusal: String?
    /// What the server asks of a password, when that can be read; until then, what MySQL servers usually ask.
    private(set) var advice = MySQLPasswordPolicy.usualAdvice
    /// Hears the password the server took, or nil for Cancel, once.
    @ObservationIgnored var finished: ((String?) -> Void)?
    @ObservationIgnored private let expiredPassword: String
    @ObservationIgnored private let change: (String) async throws -> Void
    @ObservationIgnored private var changing: Task<Void, Never>?
    @ObservationIgnored private var isCancelled = false

    /// `change` has the server take a password, and throws why it didn't.
    init(expired: MySQLPasswordExpired, profile: MySQLProfile, connectionName: String, isSaved: Bool, expiredPassword: String,
         change: @escaping (String) async throws -> Void) {
        self.expired = expired
        self.profile = profile
        self.connectionName = connectionName
        self.isSaved = isSaved
        self.expiredPassword = expiredPassword
        self.change = change
        if profile.kind == .mariaDB { advice = MySQLPasswordPolicy.usualAdvice(isMariaDB: true) }
    }

    // MARK: What it says

    /// Who asks, for which account, and what happens to the password.
    var explanation: String {
        "\(profile.kind.displayName) asks for a new password for \(expired.user) on \(expired.server) before “\(connectionName)” can connect. PuggleDB has the server change it, then "
            + (isSaved ? "keeps it in your keychain." : "fills it in, to be kept in your keychain when you save the connection.")
    }

    /// The offer to keep the new password for the account's other saved connections, naming them; nil when there are none.
    var othersOffer: String? {
        guard !otherConnections.isEmpty else { return nil }
        let names = ListFormatter.localizedString(byJoining: otherConnections.map { "“\($0.displayName)”" })
        return "Also keep it for \(names), which " + (otherConnections.count == 1 ? "signs" : "sign") + " in to the same server as the same account"
    }

    /// The caution for a connection without TLS, where the password could be read on its way: not for a server on this
    /// Mac, nor one on the SSH server's own machine.
    var caution: String? {
        guard !expired.usedTLS, !Self.isLoopback(profile.host) else { return nil }
        return "The connection doesn’t use TLS, so the new password goes to the server as plain text, which others on its network could read. To avoid that, cancel, and turn TLS on first."
    }

    /// Whether a host is this Mac (or, through an SSH tunnel, the SSH server itself).
    static func isLoopback(_ host: String) -> Bool {
        let host = host.trimmingCharacters(in: CharacterSet(charactersIn: " []")).lowercased()
        return host == "localhost" || host == "::1" || host.hasPrefix("127.")
    }

    /// What's wrong with the fields, in a sentence; nil when the password can be sent, or nothing is typed yet.
    var problem: String? {
        if newPassword != confirmation, !newPassword.isEmpty, !confirmation.isEmpty { return "The two passwords aren’t the same." }
        return nil
    }

    /// What the fields say about the password itself, which doesn't stop it.
    var remark: String? {
        guard problem == nil, !newPassword.isEmpty, newPassword == expiredPassword else { return nil }
        return "That’s the password that expired. The server may take it again, but a different one is safer."
    }

    var canChange: Bool { !newPassword.isEmpty && newPassword == confirmation && !isChanging }

    /// Reads the server's password policy on another connection to it that's open in a MySQL window, since an account
    /// whose password has expired may not read it.
    func readAdvice(from app: AppModel) async {
        let open = app.mySQLWindows.lazy.flatMap(\.workspace.connections).first { connection in
            connection.mySQLSession != nil && connection.mySQLProfile.map { MySQLExpiredPassword.isSameServer($0, self.profile) } == true
        }
        guard let session = open?.mySQLSession else { return }
        do {
            advice = try await MySQLPasswordPolicy.read(session: session)?.summary ?? "The server doesn’t check how strong a new password is."
        } catch {
            // The usual advice stays.
        }
    }

    // MARK: Answering

    /// Change Password: the server takes the password and the question is answered, or it stays with why not.
    func apply() {
        guard canChange else { return }
        let password = newPassword
        isChanging = true
        refusal = nil
        changing = Task {
            do {
                try await change(password)
                finish(password)
            } catch {
                isChanging = false
                if isCancelled || error is CancellationError { finish(nil) } else { refusal = OpenConnection.message(error) }
            }
        }
    }

    /// Cancel: the question is answered with nothing. While the server is being given a password, that's stopped if it
    /// still can be; a password the server has taken is the answer all the same.
    func cancel() {
        isCancelled = true
        if let changing, isChanging { changing.cancel() } else { finish(nil) }
    }

    /// Answers the question (only the first answer counts).
    private func finish(_ password: String?) {
        guard let finished else { return }
        self.finished = nil
        finished(password)
    }
}

/// The question for the new password of an account whose password has expired: why, the new password twice, whether the
/// account's other saved connections keep it too, what the server asks of it, Cancel and Change Password.
struct MySQLExpiredPasswordView: View {
    @Bindable var model: MySQLExpiredPasswordModel
    @FocusState private var focus: Field?

    private enum Field { case newPassword, confirmation }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "key.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("The password has expired").font(.db(14, .bold))
                    Text(model.explanation)
                        .font(.db(12))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("New password:").font(.db(12.5)).gridColumnAlignment(.trailing)
                    SecureField("", text: $model.newPassword)
                        .textFieldStyle(.roundedBorder).frame(width: 260)
                        .focused($focus, equals: .newPassword)
                        .accessibilityLabel("New password")
                }
                GridRow {
                    Text("Confirm:").font(.db(12.5))
                    SecureField("", text: $model.confirmation)
                        .textFieldStyle(.roundedBorder).frame(width: 260)
                        .focused($focus, equals: .confirmation)
                        .accessibilityLabel("Confirm the new password")
                }
            }
            .disabled(model.isChanging)
            .padding(.leading, 36)
            if let offer = model.othersOffer {
                Toggle(offer, isOn: $model.keepsForOthers)
                    .toggleStyle(.checkbox)
                    .font(.db(12))
                    .fixedSize(horizontal: false, vertical: true)
                    .disabled(model.isChanging)
                    .padding(.leading, 36)
                    .scrollsWhenShort()
            }
            VStack(alignment: .leading, spacing: 8) {
                if let problem = model.problem ?? model.refusal {
                    Text(problem).font(.db(11.5)).foregroundStyle(Theme.danger).textSelection(.enabled)
                } else if let remark = model.remark {
                    Text(remark).font(.db(11.5)).foregroundStyle(Theme.warning)
                }
                Text(model.advice).font(.db(11)).foregroundStyle(Theme.textTertiary)
                if let caution = model.caution {
                    Label(caution, systemImage: "lock.open.fill").font(.db(11)).foregroundStyle(Theme.warning)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 36)
            .scrollsWhenShort()
            HStack(spacing: 8) {
                if model.isChanging {
                    ProgressView().controlSize(.small)
                    Text("Changing the password…").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                }
                Spacer()
                Button("Cancel") { model.cancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Change Password") { model.apply() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canChange)
            }
        }
        .padding(20)
        .frame(width: 520)
        .fitsSheetHeightLimit()
        .onAppear { focus = .newPassword }
        // The fields, out of use while the server had a password, take the keyboard again for another one.
        .onChange(of: model.refusal) { if model.refusal != nil { focus = .newPassword } }
    }
}
