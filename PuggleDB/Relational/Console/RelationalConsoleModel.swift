import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A SQL console: a script typed and run on a connection of its own, in a database, with its results and messages
/// (Console area). The window opens it (`RelationalWorkspaceModel.openConsole`) and sends it the commands consoles
/// answer (`RelationalWindowController+Console`). Until the Console area builds it, it keeps its script and shows it
/// in a plain editor.
@Observable
final class RelationalConsoleModel: RelationalDatabaseTabModel {
    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// The database it works in.
    private(set) var database: String
    /// The script in the editor.
    var script = ""
    /// The saved query it was opened from or saved as, so Save Query updates it.
    var savedQueryID: UUID?

    init(connection: RelationalOpenConnection, database: String) {
        self.connection = connection
        self.database = database
    }

    var tabArea: RelationalTabArea { .console }

    var tabTitle: String { "Console" }

    var tabSymbol: String { "terminal" }

    var switchesDatabases: Bool { true }

    /// Moves the console to another database.
    func switchDatabase(to database: String) {
        self.database = database
    }

    /// Whether a transaction is open on the console's connection: closing the tab, disconnecting and quitting ask
    /// about it first.
    var hasOpenTransaction: Bool { false }

    /// Whether it's running something.
    var isBusy: Bool { false }

    /// Notes that the script was saved as a query.
    func markSaved(as id: UUID) {
        savedQueryID = id
    }

    func close() {}

    func makeView(app: AppModel) -> AnyView {
        AnyView(RelationalConsoleView(model: self, app: app))
    }
}

/// A console's content (Console area): for now the script in a plain editor.
struct RelationalConsoleView: View {
    @Bindable var model: RelationalConsoleModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "cylinder")
                    .foregroundStyle(Theme.textSecondary)
                    .accessibilityHidden(true)
                Text(model.database.isEmpty ? model.connection.name : "\(model.database) · \(model.connection.name)")
                    .font(.db(12))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(Theme.bar)
            Divider()
            CodeEditor(text: $model.script, highlights: false)
        }
    }
}
