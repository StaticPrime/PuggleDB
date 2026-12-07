import AppKit
import PuggleDBKit

/// The Sign-In area of a Redshift window: Connection ▸ Sign Out of Identity Providers, which forgets every Redshift
/// sign-in through an identity provider that PuggleDB holds (single sign-on's temporary passwords and tokens, the IAM
/// roles chosen, pasted tokens) and the refresh tokens in the keychain. What signing in asks of the person, waiting for
/// the browser with Cancel and the prompts, is `RedshiftSignInPrompts`.
///
/// Its menu items, commands and explorer items join the window's through these hooks: `kindMenuItems` and
/// `canPerformAreaCommand` (RedshiftWindowController.swift), and `openExplorerNode` and `addExplorerItems` (`+Explorer`).
extension RedshiftWindowController {
    /// What the area adds to the menu bar: Connection ▸ Sign Out of Identity Providers.
    static var redshiftSignInMenuItems: [MenuBuilder.Extra] {
        [MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("Sign Out of Identity Providers", #selector(signOutOfIdentityProviders(_:)),
                                                                     symbol: "person.badge.key"))]
    }

    /// Whether one of the area's commands can run now; nil for a command that isn't the area's.
    func canPerformRedshiftSignInCommand(_ action: Selector) -> Bool? {
        action == #selector(signOutOfIdentityProviders(_:)) ? true : nil
    }

    /// Opens a node the area shows in a tool of its own; the area has none.
    func openRedshiftSignInNode(_ node: RelationalExplorerNode, connection: RelationalOpenConnection) -> Bool { false }

    /// Adds the area's items to a node's context menu; the area adds none.
    func addRedshiftSignInItems(for node: RelationalExplorerNode, connection: RelationalOpenConnection, to menu: RelationalExplorerMenu) {}

    /// Signs every Redshift connection out of its identity provider, after asking. Connections already open stay open;
    /// the next session one opens signs in again.
    @objc func signOutOfIdentityProviders(_ sender: Any?) {
        Task {
            guard await ask("Sign out of identity providers?",
                            "PuggleDB forgets every Redshift sign-in through an identity provider that it holds: temporary passwords and tokens, the IAM roles you chose, pasted tokens, and the refresh tokens in the keychain. Connections already open stay open; the next time one needs a new session, you sign in again.",
                            action: "Sign Out", over: presentingWindow) else { return }
            await RedshiftSignInPrompter.signOutAll()
        }
    }
}
