import AppKit
import Observation
import PuggleDBKit

/// The bottom drawer of a Redis window: the CLI, the Command Helper and the Profiler, side by side under the tabs, and
/// the bar beneath them that shows and hides each. One per window (`RedisWorkspaceModel.drawer`). Its panels follow the
/// connection in front and its logical database (`connection`, `database`); each panel keeps its own state in its
/// model (`cli`, `commandHelper`, `profiler`), made by the area that owns it. The drawer's height is remembered.
@Observable
final class RedisDrawerModel {
    /// One of the drawer's panels.
    enum Panel: String, CaseIterable, Identifiable {
        case cli
        case commandHelper
        case profiler

        var id: Self { self }

        var title: String {
            switch self {
            case .cli: "CLI"
            case .commandHelper: "Command Helper"
            case .profiler: "Profiler"
            }
        }

        var symbol: String {
            switch self {
            case .cli: "terminal"
            case .commandHelper: "book"
            case .profiler: "waveform.path.ecg"
            }
        }
    }

    /// The panels showing, in the order they're laid out: the CLI first, then the Command Helper, then the Profiler.
    private(set) var openPanels: [Panel] = []
    /// The panels' height, above the bar (remembered between launches).
    var height: CGFloat {
        didSet { UserDefaults.standard.set(Double(height), forKey: Self.heightKey) }
    }
    weak var workspace: RedisWorkspaceModel?
    /// The CLI panel's state (Workbench area).
    let cli = RedisCLIModel()
    /// The Command Helper panel's state (Workbench area).
    let commandHelper = RedisCommandHelperModel()
    /// The Profiler panel's state (Tools area).
    let profiler = RedisProfilerModel()

    static let heightKey = "RedisDrawerHeight"
    static let defaultHeight: CGFloat = 240
    static let minimumHeight: CGFloat = 120

    init() {
        let saved = UserDefaults.standard.double(forKey: Self.heightKey)
        height = saved >= Self.minimumHeight ? saved : Self.defaultHeight
        cli.drawer = self
    }

    /// Whether any panel shows.
    var isOpen: Bool { !openPanels.isEmpty }

    func isShowing(_ panel: Panel) -> Bool { openPanels.contains(panel) }

    /// Shows a panel that's hidden, hides one that shows: the bar's buttons and View ▸ Show CLI and the rest.
    func toggle(_ panel: Panel) {
        if isShowing(panel) { hide(panel) } else { show(panel) }
    }

    func show(_ panel: Panel) {
        guard !isShowing(panel) else { return }
        openPanels = Panel.allCases.filter { $0 == panel || openPanels.contains($0) }
    }

    /// Hides a panel; its model keeps its state (a CLI's history, a running Profiler) until the window closes.
    func hide(_ panel: Panel) {
        openPanels.removeAll { $0 == panel }
    }

    /// The connection the panels follow: the one in front (`RedisWorkspaceModel.frontConnection`).
    var connection: RedisOpenConnection? { workspace?.frontConnection }

    /// The logical database the panels follow: the one in front.
    var database: Int? { workspace?.frontDatabase }

    /// A connection was disconnected: the panels close what they had open on it.
    func disconnected(_ connection: RedisOpenConnection) {
        cli.disconnected(connection)
        commandHelper.disconnected(connection)
        profiler.disconnected(connection)
    }

    /// The window is closing: the panels close their connections and stop.
    func close() {
        cli.close()
        commandHelper.close()
        profiler.close()
    }
}
