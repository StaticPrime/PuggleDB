import AppKit
import PuggleDBKit

/// Where Aurora's area sends a connection's settings, and what it says when they can't hold what an action needs.
///
/// An Amazon Aurora MySQL connection keeps its AWS keys on its editor's Cluster tab: Add AWS Keys… and Edit AWS Keys…
/// open them there (`showAWSKeys`). A MySQL connection whose server turns out to be Aurora (an endpoint pasted on the
/// MySQL tile, say) shows Aurora's badge and topology, which need nothing more, but it has no AWS settings or Aurora
/// sign-ins: what needs AWS keys or Aurora's sign-ins says so in a sentence (`noKeysSentence`, `noIAMSentence`) and
/// offers **Make It an Aurora Connection…** (`makeAurora`), which switches the saved connection's kind, with AWS settings
/// in its host's region and everything else as it was, before its settings open at the AWS keys.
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

    /// Makes the connection's saved settings Amazon Aurora MySQL's (`auroraProfile(from:)`), keeping its secrets: true
    /// once it's an Aurora connection, false when it was already one or isn't saved any more. The open connection keeps
    /// the session it connected with; Aurora's actions read the settings as saved now.
    static func makeAurora(_ connection: RelationalOpenConnection) async -> Bool {
        guard let library = connection.workspace?.app?.library, var saved = library[connection.id], let profile = saved.mySQL,
              profile.kind == .mySQL else { return false }
        saved.settings = .mySQL(auroraProfile(from: profile))
        do {
            try await library.save(saved, secrets: nil)
            return true
        } catch {
            return false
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
