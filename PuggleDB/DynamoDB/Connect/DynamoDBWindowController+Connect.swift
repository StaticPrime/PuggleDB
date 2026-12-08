import AppKit
import PuggleDBKit

/// The Connect area of a DynamoDB window: connections and signing in. Its connector signs each connection in as its AWS
/// settings say (an access key, the environment's keys, an AWS profile, IAM Identity Center, SAML or OpenID Connect, an
/// IAM role with an MFA device), asking the person through `DynamoDBSignInPrompts`; its window commands are Sign In
/// Again, which forgets the keys and sign-ins the connection kept in this run and connects again.
///
/// The area joins the window through these hooks, which `DynamoDBWindowController` and its `+Explorer` gather:
/// - `dynamoDBConnectMenuItems`: items it adds to the menu bar (`MenuBuilder.Extra`: the menu and the item). Each key
///   equivalent must be the menu bar's only one.
/// - `dynamoDBConnectToolbarButtons`: toolbar buttons, each a menu command's (it's enabled when the command is).
/// - `canPerformDynamoDBConnectCommand(_:)`: whether one of its commands can run now; nil for a command that isn't its.
/// - `updateDynamoDBConnectItem(_:)`: its items' titles and checkmarks, as the window has them.
/// - `dynamoDBConnectExplorerRows(under:connection:)`, `openDynamoDBConnectNode(_:connection:)` and
///   `addDynamoDBConnectItems(for:connection:to:)`: its explorer rows, opening a row, and its context menu items.
///
/// The made-up account answers its sign-ins in `SampleDynamoDB+Connect.swift`, and its offline checks are
/// `checkDynamoDBConnect` in `SelfTest+DynamoDBConnect.swift`.
extension DynamoDBWindowController {
    static var dynamoDBConnectMenuItems: [MenuBuilder.Extra] { [] }

    var dynamoDBConnectToolbarButtons: [RelationalToolbarButton] { [] }

    func canPerformDynamoDBConnectCommand(_ action: Selector) -> Bool? {
        guard action == #selector(signInDynamoDBAgain(_:)) else { return nil }
        return selectedDynamoDBConnection.map(Self.signsIn) ?? false
    }

    /// Whether a connection's keys come from a sign-in or a role, which Sign In Again starts afresh.
    private static func signsIn(_ connection: DynamoDBOpenConnection) -> Bool {
        connection.saved.dynamoDB.map { DynamoDBSignIn.signsIn($0.aws) } ?? false
    }

    func updateDynamoDBConnectItem(_ menuItem: NSMenuItem) {}

    func dynamoDBConnectExplorerRows(under parent: DynamoDBTreeSelection, connection: DynamoDBOpenConnection) -> [DynamoDBExplorerRow] { [] }

    func openDynamoDBConnectNode(_ node: DynamoDBTreeSelection, connection: DynamoDBOpenConnection) -> Bool { false }

    /// Sign In Again, on a connection whose keys come from a sign-in or a role.
    func addDynamoDBConnectItems(for rows: [DynamoDBTreeSelection], connection: DynamoDBOpenConnection, to menu: DynamoDBExplorerMenu) {
        guard rows.count == 1, case .connection = rows.first, Self.signsIn(connection) else { return }
        menu.command("Sign In Again", #selector(signInDynamoDBAgain(_:)), symbol: "person.badge.key", in: .refresh)
    }

    /// The connection selected in the explorer, or the one the front tab belongs to.
    private var selectedDynamoDBConnection: DynamoDBOpenConnection? {
        workspace.treeSelection.flatMap { workspace.connection($0.connectionID) }
    }

    /// Sign In Again: forgets the keys, tokens and choices the connection's sign-ins kept in this run (not the refresh
    /// token in the keychain), and connects again, which signs in afresh.
    @objc func signInDynamoDBAgain(_ sender: Any?) {
        guard let connection = selectedDynamoDBConnection else { return }
        DynamoDBSignIn.forgetSignIns(of: connection.id)
        connection.start()
    }
}

/// The app's DynamoDB connector: the Kit's, signing in as each connection's AWS settings say and asking the person
/// through the sign-in prompts, with the AWS folder the person allowed PuggleDB to read and the app's known SSH hosts.
nonisolated struct DynamoDBAppConnector: DynamoDBConnecting {
    let connector: DynamoDBConnector

    func connect(_ saved: SavedConnection, secrets: ConnectionSecrets) async throws -> DynamoDBSession {
        try await Self.connect(saved, secrets: secrets, with: connector)
    }

    /// Connects through a Kit connector, asking the person through the sign-in prompts. A connection that signs in (a
    /// role, IAM Identity Center, single sign-on, an AWS profile) does so before it counts as connected, so its prompts
    /// show while the explorer says it's connecting, and their Cancel stops it.
    static func connect(_ saved: SavedConnection, secrets: ConnectionSecrets, with connector: DynamoDBConnector) async throws -> DynamoDBSession {
        let session = try await connector.connect(saved, secrets: secrets, interaction: DynamoDBSignInPrompts())
        guard DynamoDBSignIn.signsIn(session.profile.aws) else { return session }
        do {
            _ = try await session.client.credentials.credentials()
            return session
        } catch {
            await session.close()
            throw error
        }
    }

    /// The Kit's connector as the app uses it.
    @MainActor static func kitConnector(awsFolder: RedshiftConnectionAWSFolder = .shared) -> DynamoDBConnector {
        DynamoDBConnector(sshHostKeys: KnownHosts.shared, awsProfileFiles: awsFolder)
    }
}

extension AppModel {
    /// Amazon DynamoDB's connector over the network: the Kit's, signing requests with the keys the connection's AWS
    /// settings name, asking the person for what only they can do (an MFA code, a sign-in in the browser, a role).
    static func liveDynamoDBConnector() -> any DynamoDBConnecting {
        DynamoDBAppConnector(connector: DynamoDBAppConnector.kitConnector())
    }
}
