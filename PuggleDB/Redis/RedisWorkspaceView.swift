import AppKit
import PuggleDBKit
import SwiftUI

/// A Redis window's content beside the explorer: the tab strip and the selected tab (or a welcome when nothing is open),
/// a bar when the tab's connection was lost, and under it all the drawer with its bar.
struct RedisWorkspaceView: View {
    let app: AppModel
    let workspace: RedisWorkspaceModel
    weak var window: RedisWindowController?

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                UpdateBannerView(banner: UpdateController.shared.banner)
                    .padding(.top, 8)
                if workspace.tabs.isEmpty {
                    RedisWelcomeView(workspace: workspace, window: window)
                } else {
                    TabStrip(workspace: workspace)
                    Divider()
                    if let connection = workspace.selectedTab?.connection {
                        RedisConnectionStateBar(connection: connection)
                    }
                    ZStack {
                        ForEach(workspace.tabs) { tab in
                            if tab.id == workspace.selectedTabID {
                                tabContent(tab)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                RedisDrawerArea(drawer: workspace.drawer, app: app, maximumHeight: proxy.size.height * 0.7)
            }
        }
        .background(Theme.canvas)
    }

    /// Each kind of tab's view. A new kind of tab adds its case to `RedisTab.Kind` and its view here.
    @ViewBuilder private func tabContent(_ tab: RedisTab) -> some View {
        switch tab.kind {
        case .browser(let model):
            RedisBrowserView(model: model, app: app).id(tab.id)
        case .workbench(let model):
            RedisWorkbenchView(model: model, app: app).id(tab.id)
        case .search(let model):
            RedisSearchView(model: model, app: app).id(tab.id)
        case .analysis(let model):
            RedisAnalysisView(model: model, app: app).id(tab.id)
        case .slowLog(let model):
            RedisSlowLogView(model: model, app: app).id(tab.id)
        case .pubSub(let model):
            RedisPubSubView(model: model, app: app).id(tab.id)
        case .cluster(let model):
            RedisClusterView(model: model, app: app).id(tab.id)
        case .clients(let model):
            RedisClientsView(model: model, app: app).id(tab.id)
        case .serverConfig(let model):
            RedisServerConfigView(model: model, app: app).id(tab.id)
        }
    }
}

/// Over a tab whose connection was lost: what happened, and Reconnect; then "Reconnecting…" while it connects again.
/// The tab keeps what it showed, and carries on once connected.
private struct RedisConnectionStateBar: View {
    let connection: RedisOpenConnection

    var body: some View {
        switch connection.state {
        case .failed(let message) where connection.wasLost:
            HStack(spacing: 8) {
                Image(systemName: "bolt.horizontal.circle.fill")
                    .foregroundStyle(Theme.danger)
                    .accessibilityHidden(true)
                Text("The connection to “\(connection.name)” was lost. \(message)")
                    .font(.db(12))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(2)
                    .textSelection(.enabled)
                Spacer(minLength: 8)
                Button("Reconnect") { connection.start() }
                    .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Theme.danger.opacity(0.08))
        case .connecting where connection.wasLost:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Reconnecting to “\(connection.name)”…")
                    .font(.db(12))
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Theme.bar)
        default:
            EmptyView()
        }
    }
}

/// What the window shows with no tabs open: how to get started.
private struct RedisWelcomeView: View {
    let workspace: RedisWorkspaceModel
    weak var window: RedisWindowController?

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
                Text("Connect to a Redis server to browse its keys, run commands in a Workbench and search its indexes. Each opens here in its own tab.")
                    .font(.db(13))
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)
                HStack(spacing: 10) {
                    Button("New Connection…") { window?.newConnection(nil) }
                        .controlSize(.large)
                    Button("Connect…") { window?.showConnectionManager(nil) }
                        .controlSize(.large)
                        .keyboardShortcut(.defaultAction)
                }
                .padding(.top, 4)
            } else {
                Text("Open the Browser")
                    .font(.db(19, .bold))
                    .foregroundStyle(Theme.textPrimary)
                Text("Double-click a database in the sidebar to browse its keys (⌥⌘B), or open a Workbench to run commands (⌥⌘N). Each opens in its own tab.")
                    .font(.db(13))
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)
            }
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
