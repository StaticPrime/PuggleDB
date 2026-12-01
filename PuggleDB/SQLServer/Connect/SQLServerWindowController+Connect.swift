import AppKit
import PuggleDBKit

/// The Connect area's commands in SQL Server windows: Connection ▸ Sign Out of Microsoft Entra ID, which forgets every
/// Microsoft Entra ID sign-in and pasted access token PuggleDB holds for this run (each connection's own is in its
/// editor).
extension SQLServerWindowController {
    /// The menu items the Connect area adds.
    static var connectMenuItems: [MenuBuilder.Extra] {
        [MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("Sign Out of Microsoft Entra ID", #selector(signOutOfMicrosoftEntraID(_:)),
                                                                     symbol: "person.badge.key"))]
    }

    /// Whether a Connect command can run now; nil for commands that aren't the Connect area's.
    func canPerformConnectCommand(_ action: Selector) -> Bool? {
        action == #selector(signOutOfMicrosoftEntraID(_:)) ? true : nil
    }

    /// Forgets every Microsoft Entra ID sign-in and pasted access token, after asking. Connections already open stay
    /// open; the next one that needs a new connection to its server signs in again.
    @objc func signOutOfMicrosoftEntraID(_ sender: Any?) {
        Task {
            guard await ask("Sign out of Microsoft Entra ID?",
                            "PuggleDB forgets every Microsoft Entra ID sign-in and pasted access token it holds. Connections already open stay open; the next time one needs a new connection to its server, you sign in again.",
                            action: "Sign Out", over: presentingWindow) else { return }
            SQLServerAccessTokens.signOutAll()
        }
    }
}
