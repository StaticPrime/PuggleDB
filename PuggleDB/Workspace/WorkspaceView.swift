import AppKit
import PuggleDBKit
import SwiftUI

/// A MongoDB window's content beside the tree: the tab strip and the selected tab, or a welcome when nothing is open.
struct WorkspaceView: View {
    let app: AppModel
    let workspace: WorkspaceModel
    weak var window: MainWindowController?

    var body: some View {
        VStack(spacing: 0) {
            UpdateBannerView(banner: UpdateController.shared.banner)
                .padding(.top, 8)
            if workspace.tabs.isEmpty {
                WelcomeView(workspace: workspace, window: window)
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

    @ViewBuilder private func tabContent(_ tab: WorkspaceTab) -> some View {
        switch tab.kind {
        case .collection(let model):
            CollectionTabView(model: model, app: app)
                .id(tab.id)
        case .aggregation(let model):
            AggregationTabView(model: model, app: app)
                .id(tab.id)
        case .shell(let model):
            ShellTabView(model: model, app: app)
                .id(tab.id)
        case .sql(let model):
            SQLTabView(model: model, app: app)
                .id(tab.id)
        case .indexes(let model):
            IndexManagerView(model: model)
                .id(tab.id)
        case .schema(let model):
            SchemaExplorerView(model: model)
                .id(tab.id)
        case .compare(let model, let connection):
            CompareView(model: model, connection: connection)
                .id(tab.id)
        case .profiler(let model):
            ProfilerView(model: model)
                .id(tab.id)
        case .users(let model):
            UsersTabView(model: model)
                .id(tab.id)
        case .roles(let model):
            RolesTabView(model: model)
                .id(tab.id)
        case .serverStatus(let model):
            ServerStatusView(model: model)
                .id(tab.id)
        case .gridFS(let model):
            GridFSTabView(model: model)
                .id(tab.id)
        }
    }
}

/// What the window shows with no tabs open: how to get started.
private struct WelcomeView: View {
    let workspace: WorkspaceModel
    weak var window: MainWindowController?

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
                Text("Connect to a wide variety of database servers to browse their databases. Its collections and tables open here as tabs.")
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
                Text("Open a Collection")
                    .font(.db(19, .bold))
                    .foregroundStyle(Theme.textPrimary)
                Text("Double-click a collection in the connection tree to see its documents. Each collection opens in its own tab.")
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

/// The sidebar with nothing connected.
struct SidebarEmptyView: View {
    let app: AppModel
    let connect: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "powerplug")
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(Theme.textTertiary)
            Text("Not Connected")
                .font(.db(13, .semibold))
                .foregroundStyle(Theme.textSecondary)
            Button("Connect…", action: connect)
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
