import AppKit
import PuggleDBKit
import SwiftUI

/// PuggleDB ▸ Settings: General (the Connection Manager at launch, updates), Results (how documents show) and Queries.
final class SettingsWindowController: NSWindowController {
    private static var shared: SettingsWindowController?

    enum Pane: Int, CaseIterable {
        case general, results, queries

        var title: String {
            switch self {
            case .general: "General"
            case .results: "Results"
            case .queries: "Queries"
            }
        }

        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .results: "tablecells"
            case .queries: "line.3.horizontal.decrease.circle"
            }
        }

        @MainActor func view(_ app: AppModel) -> AnyView {
            switch self {
            case .general: AnyView(GeneralSettings(settings: app.settings))
            case .results: AnyView(ResultsSettings(settings: app.settings))
            case .queries: AnyView(QuerySettings(settings: app.settings))
            }
        }
    }

    private let tabs = NSTabViewController()

    static func show(_ app: AppModel, pane: Pane? = nil) {
        let controller = shared ?? SettingsWindowController(app: app)
        shared = controller
        if let pane { controller.tabs.selectedTabViewItemIndex = pane.rawValue }
        if controller.window?.isVisible != true { controller.window?.center() }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    private init(app: AppModel) {
        tabs.tabStyle = .toolbar
        for pane in Pane.allCases {
            let host = NSHostingController(rootView: pane.view(app))
            host.sizingOptions = .preferredContentSize
            host.title = pane.title
            let item = NSTabViewItem(viewController: host)
            item.label = pane.title
            item.image = NSImage(systemSymbolName: pane.symbol, accessibilityDescription: pane.title)
            tabs.addTabViewItem(item)
        }
        let window = NSWindow(contentViewController: tabs)
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.identifier = NSUserInterfaceItemIdentifier("PuggleDBSettings")
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        super.init(window: window)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

private struct GeneralSettings: View {
    @Bindable var settings: AppSettings
    /// Kept where the update check reads it: PuggleDB's own settings, or the sample data's in sample runs.
    @AppStorage(UpdateController.automaticUpdatesKey, store: UpdateController.shared.defaults) private var automaticUpdates = true

    var body: some View {
        Form {
            Section("When PuggleDB Opens") {
                Toggle("Show the Connection Manager", isOn: $settings.showsConnectionManagerAtLaunch)
            }
            Section {
                HStack {
                    Text("Trusted SSH servers")
                    Spacer()
                    Button("Forget Them…") { forgetSSHServers() }
                }
            } header: {
                Text("SSH")
            } footer: {
                Text("PuggleDB remembers each SSH server’s key the first time it connects, and checks it every time after. Forgetting them shows each key again.")
                    .font(.db(11.5))
                    .foregroundStyle(.secondary)
            }
            Section {
                updates
            } header: {
                Text("Updates")
            } footer: {
                Text(AboutView.version)
                    .font(.db(11.5))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
    }

    private func forgetSSHServers() {
        let alert = NSAlert()
        alert.messageText = "Forget every trusted SSH server?"
        alert.informativeText = "The next time PuggleDB connects to each, it shows the server’s key to check again."
        alert.addButton(withTitle: "Forget").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn { KnownHosts.shared.forgetAll() }
    }

    /// Automatic Updates, or what keeps this copy up to date instead.
    @ViewBuilder private var updates: some View {
        switch UpdateController.shared.capability {
        case .appStore:
            Text("The App Store keeps PuggleDB up to date. When it has a new version, a banner at the top of the window says so.")
                .font(.db(11.5)).foregroundStyle(.secondary)
        case let .none(reason):
            automaticToggle
            Text(reason).font(.db(11.5)).foregroundStyle(.secondary)
        case .updatesItself:
            automaticToggle
        }
    }

    @ViewBuilder private var automaticToggle: some View {
        Toggle("Automatic Updates", isOn: $automaticUpdates)
        Text("When PuggleDB opens, it checks for a new version. With Automatic Updates on, it downloads the new version and installs it, then opens again. With it off, a banner at the top of the window says when a new version is available.")
            .font(.db(11.5)).foregroundStyle(.secondary)
    }
}

private struct ResultsSettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        Form {
            Section("New Tabs") {
                Picker("Show a collection’s results as", selection: $settings.defaultResultView) {
                    ForEach(ResultView.allCases) { view in Text("\(view.title) View").tag(view) }
                }
                Picker("Documents or rows per page", selection: $settings.pageSize) {
                    ForEach(Pagination.pageSizes, id: \.self) { size in Text("\(size)").tag(size) }
                }
            }
            Section("Values") {
                Picker("Show dates in", selection: $settings.dateDisplay) {
                    ForEach(DateDisplay.allCases) { display in Text(display.title).tag(display) }
                }
                Text("MongoDB keeps dates in UTC. The JSON view always shows them as they’re stored.")
                    .font(.db(11.5)).foregroundStyle(.secondary)
            }
            Section("Safety") {
                Toggle("Ask before deleting documents", isOn: $settings.confirmsDeletes)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
    }
}

private struct QuerySettings: View {
    @Bindable var settings: AppSettings

    var body: some View {
        Form {
            Section("Opening a Collection or Table") {
                Toggle("Run a collection’s query straight away", isOn: $settings.runsQueryOnOpen)
                Toggle("Show the Visual Query Builder", isOn: $settings.opensQueryBuilder)
            }
            Section("Running Queries") {
                Picker("Stop a query after", selection: $settings.queryTimeoutSeconds) {
                    Text("15 seconds").tag(15)
                    Text("1 minute").tag(60)
                    Text("5 minutes").tag(300)
                    Text("15 minutes").tag(900)
                    Text("Never").tag(0)
                }
                Text("The server stops a collection’s or a table’s query that runs longer than this, so a slow query can’t keep running unseen.")
                    .font(.db(11.5)).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
    }
}
