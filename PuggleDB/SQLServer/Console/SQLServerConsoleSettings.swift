import AppKit
import PuggleDBKit
import SwiftUI

/// What SQL Server's consoles take from Settings ▸ Results and Settings ▸ Queries (`SQLServerSettings`), their own
/// Session Options (Settings' sheet, with the options sent around runs), and connection failures in plain words.
extension SQLServerDialect {
    // MARK: Settings

    @MainActor func consolePreferences(in settings: AppSettings) -> RelationalConsolePreferences {
        let sqlServer = settings.sqlServer
        var preferences = RelationalConsolePreferences()
        preferences.resultsAsText = sqlServer.resultsStyle == .text
        preferences.textColumnWidth = sqlServer.textColumnWidth
        preferences.textSeparator = sqlServer.textLayout == .aligned ? nil : sqlServer.textLayout.separator
        preferences.copiesHeaders = sqlServer.copiesHeaders
        preferences.maxValueLength = sqlServer.maxValueLength
        preferences.showsCompletionTime = sqlServer.showsCompletionTime
        preferences.sessionOptions = SQLServerConsoleOptions.options(from: sqlServer.sessionOptions)
        preferences.continuesAfterError = sqlServer.continuesAfterError
        preferences.parameterLimit = sqlServer.warnsAboutParameterLimit ? SQLServerSettings.parameterLimit : nil
        preferences.queryCodeLanguage = sqlServer.queryCodeLanguage.rawValue
        return preferences
    }

    @MainActor func keepQueryCodeLanguage(_ language: String, in settings: AppSettings) {
        guard let language = SQLServerQueryCode.Language(rawValue: language) else { return }
        settings.sqlServer.queryCodeLanguage = language
    }

    // MARK: Session options

    @MainActor func editSessionOptions(_ options: [RelationalSessionOption], inEffect: [String: RelationalSessionOption.Value],
                                       over window: NSWindow?) async -> [RelationalSessionOption]? {
        let shown = SQLServerConsoleOptions.session(options, inEffect: inEffect)
        let chosen = await RelationalConsoleSheets.present("Session Options", over: window) { finish in
            SQLServerConsoleSessionOptionsView(options: shown, finish: finish)
        }
        guard let chosen, chosen != shown else { return nil }
        return SQLServerConsoleOptions.options(from: chosen)
    }

    // MARK: The connection

    @MainActor func connectionFailure(_ error: any Error) -> String {
        SQLServerEntraErrorText.message(error)
    }
}

/// A console's own Session Options: Settings' sheet with NOEXEC and PARSEONLY too, starting from what's in effect on
/// the console's session; Done sends them.
private struct SQLServerConsoleSessionOptionsView: View {
    @State var options: SQLServerSessionOptions
    let finish: (SQLServerSessionOptions?) -> Void

    var body: some View {
        SQLServerSessionOptionsSheet(title: "Session Options", options: $options, includesRunOptions: true) { finish(options) }
    }
}
