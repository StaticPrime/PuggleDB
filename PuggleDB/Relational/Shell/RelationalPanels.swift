import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A pane of a SQL window's inspector (on the right), or a panel of its drawer (under the tabs), as an area offers it.
/// The window collects every area's (`RelationalWindowController.panels`), so an area adds one in its own file without
/// touching the window's. A panel's lasting state belongs in `RelationalWorkspaceModel.areaState(_:make:)`, since its
/// view is made again each time it shows.
struct RelationalPanel: Identifiable {
    /// Where it shows.
    enum Place {
        case inspector
        case drawer
    }

    /// A name that stays the same: "explorer.details", "console.templates".
    let id: String
    let place: Place
    let title: String
    /// An SF Symbol's name.
    let symbol: String
    /// What it shows, for the window it's in.
    let content: (RelationalWorkspaceModel, AppModel) -> AnyView
}

/// The right inspector of a SQL window: the panes the areas offer (`RelationalPanel.Place.inspector`), one at a time.
/// One per window (`RelationalWorkspaceModel.inspector`). The window's split view follows `isShown` (and sets it when
/// the inspector is dragged shut); View ▸ Show Inspector and the toolbar's button change it.
@Observable
final class RelationalInspectorModel {
    /// The panes, in the order the areas offer them.
    private(set) var panes: [RelationalPanel] = []
    /// The pane showing (its ID); the first pane when it's nil or gone.
    var paneID: String?
    /// Whether the inspector shows.
    var isShown = false
    weak var workspace: RelationalWorkspaceModel?

    /// Sets the panes (the window does, as it opens).
    func setPanes(_ panes: [RelationalPanel]) {
        self.panes = panes
    }

    /// The pane showing.
    var pane: RelationalPanel? {
        panes.first { $0.id == paneID } ?? panes.first
    }

    /// Shows the inspector, on a pane when one is named.
    func show(_ id: String? = nil) {
        if let id { paneID = id }
        isShown = true
    }

    /// Shows the inspector (on a pane when one is named), or hides it when it shows that pane already.
    func toggle(_ id: String? = nil) {
        if isShown, id == nil || pane?.id == id {
            isShown = false
        } else {
            show(id)
        }
    }

    /// Whether a pane shows now.
    func isShowing(_ id: String) -> Bool { isShown && pane?.id == id }
}

/// The bottom drawer of a SQL window: the panels the areas offer (`RelationalPanel.Place.drawer`), side by side under
/// the tabs, and the bar beneath them that shows and hides each. One per window (`RelationalWorkspaceModel.drawer`).
/// Without panels it doesn't show at all. Its height is remembered.
@Observable
final class RelationalDrawerModel {
    /// The panels, in the order the areas offer them.
    private(set) var panels: [RelationalPanel] = []
    /// The panels showing, in the order they're laid out (the order of `panels`).
    private(set) var openPanelIDs: [String] = []
    /// The panels' height, above the bar (remembered between launches).
    var height: CGFloat {
        didSet { UserDefaults.standard.set(Double(height), forKey: Self.heightKey) }
    }
    weak var workspace: RelationalWorkspaceModel?

    static let heightKey = "RelationalDrawerHeight"
    static let defaultHeight: CGFloat = 240
    static let minimumHeight: CGFloat = 120

    init() {
        let saved = UserDefaults.standard.double(forKey: Self.heightKey)
        height = saved >= Self.minimumHeight ? saved : Self.defaultHeight
    }

    /// Sets the panels (the window does, as it opens).
    func setPanels(_ panels: [RelationalPanel]) {
        self.panels = panels
        openPanelIDs.removeAll { id in !panels.contains { $0.id == id } }
    }

    /// Whether the drawer has anything to show at all.
    var hasPanels: Bool { !panels.isEmpty }

    /// Whether any panel shows.
    var isOpen: Bool { !openPanelIDs.isEmpty }

    /// The panels showing.
    var openPanels: [RelationalPanel] { panels.filter { openPanelIDs.contains($0.id) } }

    func isShowing(_ id: String) -> Bool { openPanelIDs.contains(id) }

    /// Shows a panel that's hidden, hides one that shows.
    func toggle(_ id: String) {
        if isShowing(id) { hide(id) } else { show(id) }
    }

    func show(_ id: String) {
        guard !isShowing(id), panels.contains(where: { $0.id == id }) else { return }
        openPanelIDs = panels.map(\.id).filter { $0 == id || openPanelIDs.contains($0) }
    }

    /// Hides a panel; what its area keeps for it stays until the window closes.
    func hide(_ id: String) {
        openPanelIDs.removeAll { $0 == id }
    }
}

/// The right inspector's content: a switch between its panes (when it has more than one) over the pane that shows.
struct RelationalInspectorView: View {
    @Bindable var inspector: RelationalInspectorModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            if inspector.panes.count > 1 {
                Picker("Pane", selection: Binding(get: { inspector.pane?.id ?? "" }, set: { inspector.paneID = $0 })) {
                    ForEach(inspector.panes) { pane in
                        Text(pane.title).tag(pane.id)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Divider()
            }
            if let pane = inspector.pane, let workspace = inspector.workspace {
                pane.content(workspace, app)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                EmptyStateView(symbol: "sidebar.right", title: "Nothing to Inspect", message: "This window has nothing to show here yet.")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 240, maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The bottom of a SQL window, under the tabs: the drawer's panels when any shows (with a handle above them to make
/// them taller or shorter), and the bar with a button for each panel. Nothing when the drawer has no panels.
struct RelationalDrawerArea: View {
    let drawer: RelationalDrawerModel
    let app: AppModel
    /// The tallest the panels may be: most of the window's content.
    let maximumHeight: CGFloat

    var body: some View {
        if drawer.hasPanels {
            VStack(spacing: 0) {
                if drawer.isOpen, let workspace = drawer.workspace {
                    RelationalDrawerResizeHandle(drawer: drawer, maximumHeight: maximumHeight)
                    HStack(spacing: 0) {
                        ForEach(drawer.openPanels) { panel in
                            if panel.id != drawer.openPanels.first?.id {
                                Divider()
                            }
                            RelationalDrawerPanelFrame(panel: panel, drawer: drawer) {
                                panel.content(workspace, app)
                            }
                            .frame(maxWidth: .infinity)
                        }
                    }
                    .background(Theme.surface)
                    .frame(height: min(max(drawer.height, RelationalDrawerModel.minimumHeight), max(maximumHeight, RelationalDrawerModel.minimumHeight)))
                }
                RelationalDrawerBar(drawer: drawer)
            }
        }
    }
}

/// The divider above the drawer's panels: dragged up or down, it makes them taller or shorter (VoiceOver can adjust it
/// too).
private struct RelationalDrawerResizeHandle: View {
    let drawer: RelationalDrawerModel
    let maximumHeight: CGFloat
    @State private var startHeight: CGFloat?

    var body: some View {
        Theme.bar
            .frame(height: 5)
            .overlay(alignment: .top) { Rectangle().fill(Theme.divider).frame(height: 1) }
            .overlay(alignment: .bottom) { Rectangle().fill(Theme.divider).frame(height: 1) }
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = startHeight ?? drawer.height
                        if startHeight == nil { startHeight = start }
                        resize(to: start - value.translation.height)
                    }
                    .onEnded { _ in startHeight = nil }
            )
            .accessibilityElement()
            .accessibilityLabel("Drawer height")
            .accessibilityValue("\(Int(drawer.height)) points")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: resize(to: drawer.height + 40)
                case .decrement: resize(to: drawer.height - 40)
                @unknown default: break
                }
            }
    }

    private func resize(to height: CGFloat) {
        drawer.height = min(max(height, RelationalDrawerModel.minimumHeight), max(maximumHeight, RelationalDrawerModel.minimumHeight))
    }
}

/// A drawer panel's frame: its name and a button that hides it, over what the panel shows.
private struct RelationalDrawerPanelFrame<Content: View>: View {
    let panel: RelationalPanel
    let drawer: RelationalDrawerModel
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: panel.symbol)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)
                Text(panel.title)
                    .font(.db(11.5, .semibold))
                    .foregroundStyle(Theme.textSecondary)
                Spacer(minLength: 6)
                IconButton(symbol: "chevron.down", help: "Hide the \(panel.title)", size: 20, iconSize: 10) {
                    drawer.hide(panel.id)
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, 4)
            .frame(height: 26)
            .background(Theme.bar)
            Divider()
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// The bar at the very bottom: a button for each panel (lit while it shows), and the connection the panels follow.
private struct RelationalDrawerBar: View {
    let drawer: RelationalDrawerModel

    var body: some View {
        HStack(spacing: 2) {
            ForEach(drawer.panels) { panel in
                BarButton(title: panel.title, symbol: panel.symbol, help: (drawer.isShowing(panel.id) ? "Hide the " : "Show the ") + panel.title,
                          isOn: drawer.isShowing(panel.id)) {
                    drawer.toggle(panel.id)
                }
            }
            Spacer(minLength: 8)
            if let connection = drawer.workspace?.frontConnection {
                ColorDot(color: Theme.connectionColor(connection.color), size: 7)
                Text(connection.name + (drawer.workspace?.frontDatabase.map { " · \($0)" } ?? ""))
                    .font(.db(11))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 30)
        .background(Theme.bar)
        .overlay(alignment: .top) {
            Rectangle().fill(Theme.divider).frame(height: 1)
        }
    }
}
