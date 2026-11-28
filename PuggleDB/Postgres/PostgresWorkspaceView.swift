import AppKit
import PuggleDBKit
import SwiftUI

/// A PostgreSQL window's content beside the explorer: the tab strip and the selected tab, or a welcome when nothing is
/// open.
struct PostgresWorkspaceView: View {
    let app: AppModel
    let workspace: PostgresWorkspaceModel
    weak var window: PostgresWindowController?

    var body: some View {
        VStack(spacing: 0) {
            UpdateBannerView(banner: UpdateController.shared.banner)
                .padding(.top, 8)
            if workspace.tabs.isEmpty {
                PostgresWelcomeView(workspace: workspace, window: window)
            } else {
                TabStrip(workspace: workspace)
                Divider()
                ZStack {
                    ForEach(workspace.tabs) { tab in
                        if tab.id == workspace.selectedTabID {
                            tabContent(tab)
                        }
                    }
                }
            }
        }
        .background(Theme.canvas)
    }

    /// Each kind of tab's view. A new kind of tab adds its case to `PostgresTab.Kind` and its view here.
    @ViewBuilder private func tabContent(_ tab: PostgresTab) -> some View {
        switch tab.kind {
        case .console(let model):
            PostgresConsoleView(model: model, app: app)
                .id(tab.id)
        case .table(let table):
            PostgresTableView(model: table, app: app)
                .id(tab.id)
        case .structure(let model):
            PostgresStructureView(model: model)
                .id(tab.id)
        case .ddl(let model):
            PostgresDDLView(model: model)
                .id(tab.id)
        case .admin(let tool):
            PostgresAdminToolView(tool: tool)
                .id(tab.id)
        }
    }
}

/// What the window shows with no tabs open: how to get started.
private struct PostgresWelcomeView: View {
    let workspace: PostgresWorkspaceModel
    weak var window: PostgresWindowController?

    var body: some View {
        VStack(spacing: 14) {
            Image("AboutLogo")
                .resizable()
                .interpolation(.high)
                .frame(width: 150, height: 150)
                .accessibilityHidden(true)
            if workspace.connections.isEmpty {
                Text("Not Connected")
                    .font(.db(19, .bold))
                    .foregroundStyle(Theme.textPrimary)
                Text("Connect to a PostgreSQL server to browse its databases and schemas. Its tables and SQL consoles open here as tabs.")
                    .font(.db(13))
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                HStack(spacing: 10) {
                    Button("New Connection…") { window?.newConnection(nil) }
                        .controlSize(.large)
                    Button("Connect…") { window?.showConnectionManager(nil) }
                        .controlSize(.large)
                        .keyboardShortcut(.defaultAction)
                }
                .padding(.top, 4)
            } else {
                Text("Open a Table")
                    .font(.db(19, .bold))
                    .foregroundStyle(Theme.textPrimary)
                Text("Double-click a table in the sidebar to see its rows, or open a SQL console (⌥⌘N). Each opens in its own tab.")
                    .font(.db(13))
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
