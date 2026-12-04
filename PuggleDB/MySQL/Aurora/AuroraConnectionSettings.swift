import AppKit
import PuggleDBKit

/// Where Aurora's area sends a connection's settings, and what it says when they can't hold what an action needs.
///
/// An Amazon Aurora MySQL connection keeps its AWS keys on its editor's Cluster tab: Add AWS Keys… and Edit AWS Keys…
/// open them there (`showAWSKeys`). A MySQL connection whose server turns out to be Aurora (an endpoint pasted on the
/// MySQL tile, say) shows Aurora's badge and topology, which need nothing more, but it has no AWS settings or Aurora
/// sign-ins: what needs AWS keys or Aurora's sign-ins says so in a sentence (`noKeysSentence`, `noIAMSentence`) and
/// offers **Make It an Aurora Connection…** (`makeAurora`), which switches the saved connection's kind, with AWS settings
/// in its host's region and everything else as it was, before its settings open at the AWS keys. When it can't, it says
/// why.
@MainActor
enum AuroraConnectionSettings {
    /// The offer's title, on the buttons and alerts that make it.
    static let makeAuroraTitle = "Make It an Aurora Connection…"

    /// Why a MySQL connection can't do what needs AWS keys, and what to do: one sentence.
    static func noKeysSentence(_ name: String) -> String {
        "“\(name)” is a MySQL connection, which has no AWS keys: make it an Amazon Aurora MySQL connection to add them."
    }

    /// Why a MySQL connection can't check a cluster's IAM setting or sign in with IAM, in one sentence, for Set Up IAM
    /// Sign-In…, whose Make It an Aurora Connection… button and last step say what to do.
    static func noIAMSentence(_ name: String) -> String {
        "“\(name)” is a MySQL connection, which has no AWS keys or IAM sign-in."
    }

    /// A MySQL connection's settings made Amazon Aurora MySQL's: the kind, and AWS settings in the host's region
    /// (`us-east-1` for a host that names none), without keys yet; the host, sign-in, TLS and everything else stay.
    static func auroraProfile(from profile: MySQLProfile) -> MySQLProfile {
        var made = profile
        made.kind = .auroraMySQL
        made.aws = profile.aws ?? MySQLAWSSettings(region: RDSAuthToken.region(fromHost: profile.host) ?? MySQLAWSSettings.defaultRegion)
        return made
    }

    /// Makes the connection's saved settings Amazon Aurora MySQL's (`auroraProfile(from:)`), keeping its secrets: nil
    /// once it's an Aurora connection (or when it already was one), or a sentence saying why it isn't: the connection
    /// isn't saved (any more), its settings couldn't be saved, or they're open in the Connection Manager with changes
    /// not saved, whose Save would make it a MySQL connection again. (An editor open on it without changes is read again
    /// from what's saved when its settings open at the AWS keys, `showAWSKeys`.) The open connection keeps the session it
    /// connected with; Aurora's actions read the settings as saved now.
    static func makeAurora(_ connection: RelationalOpenConnection) async -> String? {
        let name = connection.name
        guard let library = connection.workspace?.app?.library, var saved = library[connection.id], let profile = saved.mySQL else {
            return "“\(name)” isn’t saved, so it can’t be made an Amazon Aurora MySQL connection: make a new Amazon Aurora MySQL connection to the cluster instead."
        }
        guard profile.kind == .mySQL else { return nil }
        if case .mySQLEditor(let editor)? = ConnectionManager.shownState?.page, editor.draft.profile.id == connection.id, editor.hasChanges {
            return "“\(name)” is open in the Connection Manager with changes that aren’t saved, and saving them would make it a MySQL connection again: "
                + "save or cancel them there, then make it an Aurora connection."
        }
        saved.settings = .mySQL(auroraProfile(from: profile))
        do {
            try await library.save(saved, secrets: nil)
            return nil
        } catch {
            return "PuggleDB couldn’t save “\(name)” as an Amazon Aurora MySQL connection: \(OpenConnection.message(error))"
        }
    }

    /// Opens the connection's settings in the Connection Manager, over `window`, at its AWS keys: an Aurora connection's
    /// Cluster tab, with what AWS said about the keys when there's something to say.
    static func showAWSKeys(of connection: RelationalOpenConnection, over window: NSWindow?, problem: String?) {
        guard let app = connection.workspace?.app else { return }
        ConnectionManager.show(app: app, over: window, startingWith: .edit(connection.id))
        Task {
            for _ in 0..<60 {
                if case .mySQLEditor(let editor)? = ConnectionManager.shownState?.page, editor.draft.profile.id == connection.id {
                    // A MySQL connection's editor has no Cluster tab: it stays on its Server tab.
                    editor.tab = .cluster
                    editor.awsKeyProblem = problem
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }
}
