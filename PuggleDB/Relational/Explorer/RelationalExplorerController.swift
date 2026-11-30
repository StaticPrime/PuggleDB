import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A SQL window's sidebar (Explorer area): every connected server and what's in it, as the kind's explorer tree has it
/// (`RelationalOpenConnection.explorerRoots` and `loadChildren(of:)`), with state badges, context menus, search and
/// drags. Selecting a row sets `RelationalWorkspaceModel.treeSelection`, which the menus and the toolbar act on.
///
/// Until the Explorer area builds the tree, it lists each connection with its databases, and selects them.
final class RelationalExplorerController: NSViewController {
    let app: AppModel
    /// The window's connections and tabs.
    let workspace: RelationalWorkspaceModel
    /// Opens the Connection Manager (set by the window).
    var onConnect: (() -> Void)?

    init(app: AppModel, workspace: RelationalWorkspaceModel) {
        self.app = app
        self.workspace = workspace
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The window the explorer is in, whose commands its menus use.
    var windowController: RelationalWindowController? { view.window?.windowController as? RelationalWindowController }

    override func loadView() {
        let host = NSHostingView(rootView: RelationalExplorerPlaceholder(app: app, workspace: workspace) { [weak self] in self?.onConnect?() })
        host.setAccessibilityLabel("Databases")
        view = host
    }

    /// Refresh on the explorer (Connection ▸ Refresh Connection, ⌘R there): what's selected is read again (the
    /// connection's databases).
    func refreshSelection() {
        guard let id = workspace.treeSelection?.connectionID, let connection = workspace.connection(id) else { return }
        if case .failed = connection.state {
            connection.start()
            return
        }
        Task { await connection.refreshDatabases() }
    }
}

/// The explorer until the Explorer area builds it: each connection, connecting or with why it couldn't, and its
/// databases, each a row that selects it.
private struct RelationalExplorerPlaceholder: View {
    let app: AppModel
    @Bindable var workspace: RelationalWorkspaceModel
    let connect: () -> Void

    var body: some View {
        if workspace.connections.isEmpty {
            SidebarEmptyView(app: app, connect: connect)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(workspace.connections) { connection in
                        row(.connection(connection.id)) {
                            ColorDot(color: Theme.connectionColor(connection.color), size: 8)
                            Text(connection.name).font(.db(13, .semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                        }
                        switch connection.state {
                        case .connecting:
                            Label("Connecting…", systemImage: "hourglass")
                                .font(.db(12))
                                .foregroundStyle(Theme.textSecondary)
                                .padding(.leading, 26)
                                .padding(.vertical, 3)
                        case .failed(let message):
                            Label(message, systemImage: "exclamationmark.triangle")
                                .font(.db(12))
                                .foregroundStyle(Theme.danger)
                                .lineLimit(3)
                                .padding(.leading, 26)
                                .padding(.vertical, 3)
                        case .connected:
                            ForEach(connection.databases ?? []) { database in
                                row(.node(connection.id, Self.node(for: database))) {
                                    Image(systemName: database.isSystem ? "cylinder" : "cylinder.fill")
                                        .foregroundStyle(Theme.icon)
                                        .accessibilityHidden(true)
                                    Text(database.name)
                                        .font(.db(13))
                                        .foregroundStyle(database.allowsConnections ? Theme.textPrimary : Theme.textTertiary)
                                        .lineLimit(1)
                                }
                                .padding(.leading, 14)
                            }
                        }
                    }
                }
                .padding(8)
            }
        }
    }

    /// A row that selects what it shows, highlighted while it's selected.
    private func row(_ selection: RelationalTreeSelection, @ViewBuilder content: () -> some View) -> some View {
        let isSelected = workspace.treeSelection == selection
        return Button {
            workspace.treeSelection = selection
        } label: {
            HStack(spacing: 6) { content() }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 5).fill(isSelected ? Theme.selection : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// A database as a tree node, until the kind's tree supplies its own.
    static func node(for database: RelationalDatabase) -> RelationalExplorerNode {
        RelationalExplorerNode(id: "db:" + database.name, kind: "database", title: database.name, symbol: "cylinder", isExpandable: true,
                               isDimmed: !database.allowsConnections, database: database.name)
    }
}
