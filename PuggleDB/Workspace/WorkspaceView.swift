import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// The main window's content beside the tree: the tab strip and the selected tab, or a welcome when nothing is open.
struct WorkspaceView: View {
    let app: AppModel
    weak var window: MainWindowController?

    private var workspace: WorkspaceModel { app.workspace }

    var body: some View {
        VStack(spacing: 0) {
            UpdateBannerView(banner: UpdateController.shared.banner)
                .padding(.top, 8)
            if workspace.tabs.isEmpty {
                WelcomeView(app: app, window: window)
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
    let app: AppModel
    weak var window: MainWindowController?

    var body: some View {
        VStack(spacing: 14) {
            Image("AboutLogo")
                .resizable()
                .interpolation(.high)
                .frame(width: 150, height: 150)
                .accessibilityHidden(true)
            if app.workspace.connections.isEmpty {
                Text("Not Connected")
                    .font(.db(19, .bold))
                    .foregroundStyle(Theme.textPrimary)
                Text("Connect to a MongoDB server to browse its databases. Its collections open here as tabs.")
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

/// The row of tabs: the collection's name, its database and connection, and the connection's color. Tabs can be
/// dragged to reorder them; a tab closes from its button or ⌘W.
struct TabStrip: View {
    let workspace: WorkspaceModel

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(workspace.tabs) { tab in
                        TabButton(tab: tab, workspace: workspace)
                            .id(tab.id)
                            .onDrag {
                                NSItemProvider(object: tab.id.uuidString as NSString)
                            }
                            .onDrop(of: [.text], delegate: TabDropDelegate(target: tab, workspace: workspace))
                    }
                }
            }
            .onChange(of: workspace.selectedTabID) { _, id in
                if let id { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id) } }
            }
        }
        .frame(height: 36)
        .background(Theme.bar)
    }
}

private struct TabButton: View {
    let tab: WorkspaceTab
    let workspace: WorkspaceModel
    @State private var hovering = false

    private var isSelected: Bool { workspace.selectedTabID == tab.id }
    private var connection: OpenConnection? { workspace.connection(tab.connectionID) }

    var body: some View {
        HStack(spacing: 7) {
            ColorDot(color: Theme.connectionColor(connection?.profile.color), size: 8)
            VStack(alignment: .leading, spacing: 0) {
                Text(tab.title)
                    .font(.db(12, isSelected ? .semibold : .medium))
                    .foregroundStyle(Theme.textPrimary)
                Text(tab.subtitle)
                    .font(.db(10))
                    .foregroundStyle(Theme.textSecondary)
            }
            .lineLimit(1)
            Spacer(minLength: 4)
            Button {
                workspace.closeTab(tab.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 16, height: 16)
                    .background(Circle().fill(hovering ? Theme.hover : .clear))
            }
            .buttonStyle(.plain)
            .opacity(hovering || isSelected ? 1 : 0)
            .help("Close Tab (⌘W)")
            .accessibilityLabel("Close \(tab.title)")
        }
        .padding(.leading, 12)
        .padding(.trailing, 6)
        .frame(minWidth: 130, maxWidth: 240, minHeight: 36, maxHeight: 36)
        .background(isSelected ? Theme.surface : (hovering ? Theme.hover : .clear))
        .overlay(alignment: .top) {
            if isSelected {
                Rectangle().fill(Theme.connectionColor(connection?.profile.color) ?? Theme.accent).frame(height: 2)
            }
        }
        .overlay(alignment: .trailing) { Rectangle().fill(Theme.divider).frame(width: 1) }
        .contentShape(Rectangle())
        .onTapGesture { workspace.selectedTabID = tab.id }
        .onHover { hovering = $0 }
        .help("\(tab.title) — \(tab.subtitle)")
        .contextMenu {
            Button("Close Tab") { workspace.closeTab(tab.id) }
            Button("Close Other Tabs") {
                workspace.closeTabs { $0.id != tab.id }
            }
            Button("Close Tabs to the Right") {
                guard let index = workspace.tabs.firstIndex(where: { $0.id == tab.id }) else { return }
                let ids = Set(workspace.tabs.suffix(from: index + 1).map(\.id))
                workspace.closeTabs { ids.contains($0.id) }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isSelected, .isButton] : .isButton)
    }
}

/// Dropping a dragged tab on another moves it there.
private struct TabDropDelegate: DropDelegate {
    let target: WorkspaceTab
    let workspace: WorkspaceModel

    func performDrop(info: DropInfo) -> Bool {
        guard let provider = info.itemProviders(for: [.text]).first else { return false }
        let workspace = workspace
        let targetID = target.id
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let text = object as? String, let id = UUID(uuidString: text) else { return }
            DispatchQueue.main.async {
                guard let index = workspace.tabs.firstIndex(where: { $0.id == targetID }), id != targetID else { return }
                let from = workspace.tabs.firstIndex { $0.id == id } ?? index
                workspace.moveTab(id, to: from < index ? index + 1 : index)
            }
        }
        return true
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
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
