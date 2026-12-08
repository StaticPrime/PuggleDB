import AppKit
import PuggleDBKit
import SwiftUI

/// A DynamoDB window's content beside the explorer: the tab strip and the selected tab (each model makes its own view),
/// or a welcome when nothing is open; a bar when the tab's connection was lost or its credentials expired; and under it
/// all the status line (where the connection in front reaches, through DAX or not, and whether it's read-only).
struct DynamoDBWorkspaceView: View {
    let app: AppModel
    let workspace: DynamoDBWorkspaceModel
    weak var window: DynamoDBWindowController?

    var body: some View {
        VStack(spacing: 0) {
            UpdateBannerView(banner: UpdateController.shared.banner)
                .padding(.top, 8)
            if workspace.tabs.isEmpty {
                if let connection = workspace.frontConnection {
                    DynamoDBConnectionStateBar(connection: connection)
                }
                DynamoDBWelcomeView(workspace: workspace, window: window)
            } else {
                TabStrip(workspace: workspace)
                Divider()
                if let connection = workspace.selectedTab?.connection {
                    DynamoDBConnectionStateBar(connection: connection)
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
            if let connection = workspace.frontConnection {
                Divider()
                DynamoDBStatusLine(connection: connection)
            }
        }
        .background(Theme.canvas)
    }
}

/// Over a connection's tabs once it stopped working: what happened and a way back. Expired credentials offer Sign In
/// Again (connecting again fetches new ones: a new session from the keys' source, or the browser's sign-in); a lost
/// connection offers Reconnect. Then "Reconnecting…" while it connects again. The tabs keep what they showed, and carry
/// on once connected.
struct DynamoDBConnectionStateBar: View {
    let connection: DynamoDBOpenConnection

    var body: some View {
        switch connection.state {
        case .failed(let message) where connection.wasLost:
            HStack(spacing: 8) {
                Image(systemName: connection.loss == .credentials ? "key.slash" : "bolt.horizontal.circle.fill")
                    .foregroundStyle(Theme.danger)
                    .accessibilityHidden(true)
                Text(sentence(message))
                    .font(.db(12))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(3)
                    .textSelection(.enabled)
                Spacer(minLength: 8)
                Button(connection.loss == .credentials ? "Sign In Again" : "Reconnect") { connection.start() }
                    .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Theme.danger.opacity(0.08))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("dynamoDBConnectionLost")
        case .connecting where connection.wasLost:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(connection.loss == .credentials ? "Signing in to “\(connection.name)” again…" : "Reconnecting to “\(connection.name)”…")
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

    private func sentence(_ message: String) -> String {
        switch connection.loss {
        case .credentials?: "The AWS credentials for “\(connection.name)” expired. \(message)"
        default: "The connection to “\(connection.name)” was lost. \(message)"
        }
    }
}

/// The window's status line, under the tabs: the connection in front, where its requests go ("Amazon DynamoDB in
/// us-west-2 (FIPS)", "DynamoDB local at localhost:8000", "DAX cluster orders-cache · us-east-1"), whether items go
/// through DAX, and whether it's read-only.
struct DynamoDBStatusLine: View {
    let connection: DynamoDBOpenConnection

    var body: some View {
        RelationalStatusBar {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(connection.name)
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
            Text(DynamoDBConnectionPlace.long(connection.profile))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(DynamoDBConnectionPlace.long(connection.profile))
            Spacer(minLength: 8)
            if connection.profile.deployment == .dax {
                RelationalBadge(text: "DAX", symbol: "bolt.fill")
                    .help("Items are read and written through the DAX cluster; tables and everything else go to DynamoDB in \(regionWords).")
            }
            if connection.isReadOnly {
                RelationalBadge(text: "Read-Only", color: Theme.warning, symbol: "lock.fill")
                    .help("PuggleDB changes nothing through this connection.")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("dynamoDBStatusLine")
    }

    private var regionWords: String {
        let region = connection.profile.effectiveRegion
        return region.isEmpty ? "the region" : region
    }

    private var dotColor: Color {
        switch connection.state {
        case .connected: Theme.success
        case .connecting: Theme.warning
        case .failed: Theme.danger
        }
    }
}

/// What the window shows with no tabs open: how to get started.
private struct DynamoDBWelcomeView: View {
    let workspace: DynamoDBWorkspaceModel
    weak var window: DynamoDBWindowController?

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
                Text("Connect to Amazon DynamoDB in an AWS Region, DynamoDB local, or a DAX cluster to browse its tables and their items. Tables, consoles and tools open here as tabs.")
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
                Text("Double-click a table in the sidebar to see its items, or open a PartiQL console (⌥⌘N). Each opens in its own tab.")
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
