import AppKit
import PuggleDBKit

/// Microsoft Entra ID sign-in for SQL Server and Azure SQL Database connections, as the app gives it to its SQL Server
/// client (`SQLServerSignInHooks`): PuggleDB's application (client) ID, a question before the browser opens, and a
/// device code's instructions.
///
/// The client ID comes from the `PUGGLEDB_ENTRA_CLIENT_ID` build setting (kept in `Config/Secrets.xcconfig`, which Git
/// ignores, or passed by the release workflow from a repository secret), which the build writes into the Info.plist as
/// `PuggleDBEntraClientID`; an environment variable of the same name wins over it, for runs from Xcode or a shell.
enum SQLServerEntraSignIn {
    /// The environment variable and build setting that hold the client ID.
    nonisolated static let clientIDVariable = "PUGGLEDB_ENTRA_CLIENT_ID"
    /// The Info.plist key the build fills in from the build setting.
    nonisolated static let clientIDInfoKey = "PuggleDBEntraClientID"

    /// PuggleDB's application (client) ID: the environment variable's, else the Info.plist's; nil when neither has one.
    /// Empty values and unexpanded build settings ("$(…)") count as missing.
    nonisolated static func clientID(environment: [String: String] = ProcessInfo.processInfo.environment,
                                     info: [String: Any] = Bundle.main.infoDictionary ?? [:]) -> String? {
        for candidate in [environment[clientIDVariable], info[clientIDInfoKey] as? String] {
            guard let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, !text.hasPrefix("$(") else { continue }
            return text
        }
        return nil
    }

    /// Whether this copy of PuggleDB can sign in with Microsoft Entra ID in the browser or with a device code.
    nonisolated static var isSetUp: Bool { clientID() != nil }

    /// What the Entra choices say in a copy without a client ID.
    nonisolated static let notSetUpMessage = """
        Signing in with Microsoft Entra ID in the browser or with a code needs PuggleDB’s application (client) ID, and \
        this copy of PuggleDB doesn’t have one. Whoever built it sets it with the PUGGLEDB_ENTRA_CLIENT_ID build setting \
        or environment variable. A service principal or an access token signs in without it.
        """

    /// The hooks the app's SQL Server client signs in with.
    nonisolated static func hooks() -> SQLServerSignInHooks {
        SQLServerSignInHooks(openBrowser: { url in await askToOpen(url) },
                             showDeviceCode: { message, url, code in await showDeviceCode(message: message, url: url, code: code) },
                             entraClientID: clientID())
    }

    /// Asks before opening Microsoft Entra ID's sign-in page in the browser, showing the directory (tenant) and the
    /// application (client) the sign-in is for (`SQLServerSignInScreens`), then opens it; false when it's declined (the
    /// sign-in then ends without connecting).
    static func askToOpen(_ url: URL) async -> Bool {
        guard await SQLServerSignInScreens.askToOpen(url, over: DatabaseWindowController.frontmost?.presentingWindow) else { return false }
        return SQLServerSignInScreens.openURL(url)
    }

    /// Shows a device code sign-in's code while the sign-in waits, with Copy Code and Open Page and Microsoft Entra ID's
    /// instructions (`SQLServerSignInScreens`). It doesn't wait for the sheet to be closed: the sheet closes itself once
    /// the sign-in is over.
    static func showDeviceCode(message: String, url: URL, code: String) async {
        SQLServerSignInScreens.showDeviceCode(message: message, url: url, code: code, over: DatabaseWindowController.frontmost?.presentingWindow)
    }
}
