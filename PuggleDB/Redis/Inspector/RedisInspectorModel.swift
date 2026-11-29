import AppKit
import Observation
import PuggleDBKit

/// The right inspector of a Redis window: Tips for the connection in front, and Tutorials. One per window
/// (`RedisWorkspaceModel.inspector`). The window's split view follows `isShown` (and sets it when the inspector is
/// dragged shut); the toolbar's Tips button and View ▸ Show Tips and Show Tutorials change it.
@Observable
final class RedisInspectorModel {
    /// One of the inspector's panes.
    enum Pane: String, CaseIterable, Identifiable {
        case tips
        case tutorials

        var id: Self { self }

        var title: String {
            switch self {
            case .tips: "Tips"
            case .tutorials: "Tutorials"
            }
        }

        var symbol: String {
            switch self {
            case .tips: "lightbulb"
            case .tutorials: "graduationcap"
            }
        }
    }

    /// The pane showing.
    var pane: Pane = .tips
    /// Whether the inspector shows.
    var isShown = false
    weak var workspace: RedisWorkspaceModel? {
        didSet { tips.inspector = self }
    }
    /// The Tips pane's state (Tools area): it follows the window's connections and this inspector, and its unread
    /// count badges the toolbar's Tips button.
    let tips = RedisTipsModel()
    /// The Tutorials pane's state (Workbench area).
    let tutorials = RedisTutorialsModel()

    /// Shows the inspector on a pane.
    func show(_ pane: Pane) {
        self.pane = pane
        isShown = true
    }

    /// Shows the inspector on a pane, or hides it when it shows that pane already.
    func toggle(_ pane: Pane) {
        if isShown, self.pane == pane { isShown = false } else { show(pane) }
    }

    /// Whether a pane shows now.
    func isShowing(_ pane: Pane) -> Bool { isShown && self.pane == pane }

    /// The connection the panes follow: the one in front (`RedisWorkspaceModel.frontConnection`).
    var connection: RedisOpenConnection? { workspace?.frontConnection }

    /// The logical database the panes follow: the one in front.
    var database: Int? { workspace?.frontDatabase }

    /// A connection was disconnected: the panes let go of it.
    func disconnected(_ connection: RedisOpenConnection) {
        tips.disconnected(connection)
        tutorials.disconnected(connection)
    }

    /// The window is closing: the panes stop.
    func close() {
        tips.close()
        tutorials.close()
    }
}
