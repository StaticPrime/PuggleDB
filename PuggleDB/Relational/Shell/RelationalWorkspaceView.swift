import AppKit
import PuggleDBKit
import SwiftUI

/// A SQL window's content beside the explorer: the tab strip and the selected tab (each model makes its own view), or a
/// welcome when nothing is open; a bar when the tab's connection was lost; and under it all the drawer.
struct RelationalWorkspaceView: View {
    let app: AppModel
    let workspace: RelationalWorkspaceModel
    weak var window: RelationalWindowController?

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                UpdateBannerView(banner: UpdateController.shared.banner)
                    .padding(.top, 8)
                if workspace.tabs.isEmpty {
                    RelationalWelcomeView(workspace: workspace, window: window)
                } else {
                    TabStrip(workspace: workspace)
                    Divider()
                    if let connection = workspace.selectedTab?.connection {
                        RelationalConnectionStateBar(connection: connection)
                    }
                    ZStack {
                        ForEach(workspace.tabs) { tab in
                            if tab.id == workspace.selectedTabID {
                                tab.model.makeView(app: app)
                                    .id(tab.id)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                RelationalDrawerArea(drawer: workspace.drawer, app: app, maximumHeight: proxy.size.height * 0.7)
            }
        }
        .background(Theme.canvas)
    }
}

/// Over a tab whose connection was lost: what happened, and Reconnect; then "Reconnecting…" while it connects again.
/// The tab keeps what it showed, and carries on once connected.
private struct RelationalConnectionStateBar: View {
    let connection: RelationalOpenConnection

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
private struct RelationalWelcomeView: View {
    let workspace: RelationalWorkspaceModel
    weak var window: RelationalWindowController?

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
                Text("Connect to a server to browse its databases and what’s in them. Its tables, consoles and tools open here as tabs.")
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
                Text("Double-click a table in the sidebar to see its rows, or open a console (⌥⌘N) to run SQL. Each opens in its own tab.")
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
