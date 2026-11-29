import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The tutorials PuggleDB brings with it, written in its own Markdown dialect (`RedisTutorial`) and kept in the app's
/// resources (`Resources/RedisTutorials`): nothing is downloaded. Each says what it needs from the server, if anything.
enum RedisTutorialLibrary {
    /// What a tutorial's commands need from the server.
    enum Need {
        case search, json, timeSeries, probabilistic, vectorSets

        func isMet(by capabilities: RedisCapabilities) -> Bool {
            switch self {
            case .search: capabilities.search
            case .json: capabilities.json
            case .timeSeries: capabilities.timeSeries
            case .probabilistic: capabilities.probabilistic
            case .vectorSets: capabilities.vectorSets && capabilities.search && capabilities.json
            }
        }

        /// "search", "JSON"…: what the server lacks, in a sentence.
        var missing: String {
            switch self {
            case .search: "search"
            case .json: "JSON"
            case .timeSeries: "time series"
            case .probabilistic: "probabilistic structures"
            case .vectorSets: "vector sets, search and JSON"
            }
        }
    }

    struct Entry: Identifiable {
        let id: String
        let title: String
        let summary: String
        let symbol: String
        var needs: Need?
    }

    static let entries: [Entry] = [
        Entry(id: "redis-tutorial-strings", title: "Strings and counters", summary: "Values, counters that never miss a count, and keys that expire.",
              symbol: "textformat"),
        Entry(id: "redis-tutorial-hashes", title: "Hashes for objects", summary: "A pug’s details under one key, field by field.", symbol: "list.bullet.rectangle"),
        Entry(id: "redis-tutorial-lists", title: "Lists as queues", summary: "Jobs that wait their turn, and workers that wait for jobs.", symbol: "list.number"),
        Entry(id: "redis-tutorial-sets", title: "Sets and sorted sets", summary: "Tricks in common, and a leaderboard for treats.", symbol: "trophy"),
        Entry(id: "redis-tutorial-streams", title: "Streams and consumer groups", summary: "A log that many readers share.", symbol: "water.waves"),
        Entry(id: "redis-tutorial-json", title: "JSON documents", summary: "Whole documents, read and changed in place.", symbol: "curlybraces", needs: .json),
        Entry(id: "redis-tutorial-search", title: "Searching with indexes", summary: "Find keys by what’s in them.", symbol: "text.magnifyingglass",
              needs: .search),
        Entry(id: "redis-tutorial-vectors", title: "Vector similarity", summary: "Find the pugs most alike.", symbol: "point.3.connected.trianglepath.dotted",
              needs: .vectorSets),
        Entry(id: "redis-tutorial-timeseries", title: "Time series", summary: "Readings over time, as a chart.", symbol: "chart.xyaxis.line",
              needs: .timeSeries),
        Entry(id: "redis-tutorial-probabilistic", title: "Probabilistic structures", summary: "Counting a lot in very little room.", symbol: "dice",
              needs: .probabilistic),
    ]

    static func entry(_ id: String) -> Entry? { entries.first { $0.id == id } }

    /// The tutorials read so far.
    private static var cache: [String: RedisTutorial] = [:]

    /// A tutorial, read from the app's resources.
    static func tutorial(_ id: String) -> RedisTutorial? {
        if let cached = cache[id] { return cached }
        guard let url = Bundle.main.url(forResource: id, withExtension: "md"), let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let tutorial = RedisTutorial(markdown: text)
        cache[id] = tutorial
        return tutorial
    }
}

/// The Tutorials pane's state (Workbench area): the tutorial open and its page, each block's last Run, and the
/// databases already agreed to. One per window (`RedisInspectorModel.tutorials`).
@Observable
final class RedisTutorialsModel {
    /// What became of a block's Run.
    enum RunState: Equatable {
        case running
        case done
        case failed(String)
    }

    /// The tutorial open; nil shows the list.
    var openID: String?
    var pageIndex = 0
    /// Each block's last Run, by `blockKey`.
    var runStates: [String: RunState] = [:]
    /// The connections and databases (`"<connection>/<database>"`) tutorials were allowed to run in: asked once each.
    @ObservationIgnored var agreedDatabases: Set<String> = []

    func open(_ id: String) {
        guard RedisTutorialLibrary.tutorial(id) != nil else { return }
        openID = id
        pageIndex = 0
    }

    func showList() {
        openID = nil
    }

    /// A block's key: its tutorial, page and place on the page.
    static func blockKey(tutorial: String, page: Int, block: Int) -> String { "\(tutorial)/\(page)/\(block)" }

    static func agreementKey(_ connection: RedisOpenConnection, database: Int) -> String {
        connection.id.rawValue.uuidString + "/" + String(database)
    }

    /// Why a block can't run on the connection in front, or nil when it can.
    static func reasonNotToRun(on connection: RedisOpenConnection?, needs: RedisTutorialLibrary.Need?) -> String? {
        guard let connection else { return "Connect to a Redis server to run the tutorial’s commands." }
        guard connection.session != nil else { return "“\(connection.name)” isn’t connected." }
        if connection.isProduction { return "Tutorials don’t run on production connections. Copy the commands instead." }
        if let needs, !needs.isMet(by: connection.capabilities) { return "“\(connection.name)” doesn’t have \(needs.missing), so these commands can’t run there." }
        return nil
    }

    /// Run: the block's commands in a Workbench on the connection and database in front (the one showing, or one already
    /// open there, or a new one), their results as cards there. The first Run on a database asks first; production
    /// connections never run tutorials.
    func run(_ block: RedisTutorialCodeBlock, key: String, needs: RedisTutorialLibrary.Need?, workspace: RedisWorkspaceModel?) {
        guard let workspace, let connection = workspace.frontConnection, let database = workspace.frontDatabase,
              Self.reasonNotToRun(on: connection, needs: needs) == nil else { return }
        let agreement = Self.agreementKey(connection, database: database)
        Task { [weak self] in
            guard let self else { return }
            if !self.agreedDatabases.contains(agreement) {
                let agreed = await ask("Run the tutorial’s commands on “\(connection.name)”, db\(database)?",
                                       "Tutorials add, change and delete keys whose names start with “tutorial:”. Run them on a database you can experiment with. PuggleDB asks once for each database.",
                                       action: "Run", over: workspace.hostWindow)
                guard agreed else { return }
                self.agreedDatabases.insert(agreement)
            }
            let workbench = Self.workbench(for: connection, database: database, in: workspace)
            guard let task = workbench.runTutorialBlock(block) else {
                self.runStates[key] = .failed(workbench.isRunning ? "The Workbench is busy running other commands." : (workbench.notice?.text ?? "It didn’t run."))
                return
            }
            self.runStates[key] = .running
            let run = await task.value
            if let run {
                self.runStates[key] = run.failed == 0 && !run.wasCancelled ? .done
                    : .failed(run.wasCancelled ? "The run was stopped." : "\(run.failed) of \(run.commandCount) commands failed: see their results in the Workbench.")
            } else {
                self.runStates[key] = nil
            }
            if self.runStates[key] == .done {
                try? await Task.sleep(for: .seconds(5))
                if self.runStates[key] == .done { self.runStates[key] = nil }
            }
        }
    }

    /// The Workbench to run a tutorial in: the one showing, when it's on the connection and database; else one already
    /// open there; else a new one. It's brought forward.
    static func workbench(for connection: RedisOpenConnection, database: Int, in workspace: RedisWorkspaceModel) -> RedisWorkbenchModel {
        func fits(_ tab: RedisTab) -> Bool { tab.connection === connection && tab.workbench?.database == database }
        if let tab = workspace.selectedTab, fits(tab), let workbench = tab.workbench { return workbench }
        if let tab = workspace.tabs.first(where: fits), let workbench = tab.workbench {
            workspace.selectedTabID = tab.id
            return workbench
        }
        return workspace.openWorkbench(in: connection, database: database)
    }

    /// A tutorial's link into the app, on the connection and database in front. A link to the Browser with a pattern or
    /// a type (`puggledb:browser?pattern=tutorial:*&type=hash`) shows the keys they match; one to Pub/Sub with a channel
    /// (`puggledb:pubsub?channel=tutorial:barks`) fills in its subscribe form, for the person to subscribe.
    func follow(_ link: RedisTutorialAppLink, workspace: RedisWorkspaceModel?) {
        guard let workspace else { return }
        let connection = workspace.frontConnection
        let database = workspace.frontDatabase ?? 0
        switch link {
        case .tutorial(let id): open(id)
        case .commandHelper(let command):
            workspace.drawer.show(.commandHelper)
            if let command { workspace.drawer.commandHelper.shownCommand = command.uppercased() }
        case .profiler: workspace.drawer.show(.profiler)
        case .browser(let pattern, let type):
            guard let connection, connection.session != nil else { return }
            let keyType = type.flatMap(RedisTypeStyle.type(named:))
            let keyPattern = pattern.flatMap { $0.isEmpty ? nil : RedisPattern(text: $0) }
            if keyPattern == nil, keyType == nil {
                workspace.openBrowser(in: connection, database: database)
            } else {
                workspace.showKeys(matching: (keyPattern ?? .all).bytes, type: keyType, in: connection, database: database)
            }
        case .workbench(let script):
            if let connection, connection.session != nil { workspace.openWorkbench(in: connection, database: database, script: script ?? "") }
        case .search(let index):
            if let connection, connection.session != nil {
                let search = workspace.openSearch(in: connection, database: 0)
                if let index { search.show(index: index) }
            }
        case .pubSub(let channel):
            guard let connection, connection.session != nil else { return }
            let pubSub = workspace.openPubSub(in: connection)
            if let channel, !channel.isEmpty { pubSub.fillSubscribeForm(channel: channel) }
        case .analysis:
            if let connection, connection.session != nil { workspace.openAnalysis(in: connection, database: database) }
        case .slowLog:
            if let connection, connection.session != nil { workspace.openSlowLog(in: connection) }
        case .other:
            NSSound.beep()
        }
    }

    /// A connection was disconnected.
    func disconnected(_ connection: RedisOpenConnection) {
        agreedDatabases = agreedDatabases.filter { !$0.hasPrefix(connection.id.rawValue.uuidString) }
    }

    /// The window is closing.
    func close() {}
}

/// The inspector's Tutorials pane (Workbench area): PuggleSoft's own guides to Redis, each a few pages long, with
/// commands that run in a Workbench on the connection in front.
struct RedisTutorialsPane: View {
    let inspector: RedisInspectorModel
    let app: AppModel

    var body: some View {
        let model = inspector.tutorials
        if let id = model.openID, let tutorial = RedisTutorialLibrary.tutorial(id) {
            RedisTutorialReader(id: id, tutorial: tutorial, model: model, inspector: inspector)
        } else {
            RedisTutorialList(model: model, inspector: inspector)
        }
    }
}

/// Every tutorial, with what it covers, and what the connection in front lacks for it.
private struct RedisTutorialList: View {
    let model: RedisTutorialsModel
    let inspector: RedisInspectorModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                Text("Learn Redis by trying it: each tutorial’s commands run in a Workbench, one block at a time.")
                    .font(.db(12))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 6)
                    .padding(.bottom, 6)
                ForEach(RedisTutorialLibrary.entries) { entry in
                    Button {
                        model.open(entry.id)
                    } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: entry.symbol)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(Theme.accent)
                                .frame(width: 28, height: 28)
                                .background(Circle().fill(Theme.accent.opacity(0.12)))
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.title).font(.db(12.5, .semibold)).foregroundStyle(Theme.textPrimary)
                                Text(entry.summary).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                                if let needs = entry.needs, let connection = inspector.connection, connection.session != nil,
                                   !needs.isMet(by: connection.capabilities) {
                                    Text("Needs \(needs.missing)").font(.db(10.5)).foregroundStyle(Theme.warning)
                                }
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.textTertiary)
                                .padding(.top, 8)
                                .accessibilityHidden(true)
                        }
                        .padding(8)
                        .contentShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(RedisTutorialRowStyle())
                    .accessibilityLabel(entry.title + ". " + entry.summary)
                }
            }
            .padding(10)
        }
    }
}

/// A list row that lights up under the pointer.
private struct RedisTutorialRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        RedisTutorialRowBody(configuration: configuration)
    }

    private struct RedisTutorialRowBody: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .background(RoundedRectangle(cornerRadius: 8).fill(configuration.isPressed ? Theme.pressed : hovering ? Theme.hover : .clear))
                .onHover { hovering = $0 }
        }
    }
}

/// A tutorial open on a page: Back to the list, the page, and the way to the other pages.
private struct RedisTutorialReader: View {
    let id: String
    let tutorial: RedisTutorial
    @Bindable var model: RedisTutorialsModel
    let inspector: RedisInspectorModel

    private var pageIndex: Int { min(max(model.pageIndex, 0), max(tutorial.pages.count - 1, 0)) }

    var body: some View {
        let entry = RedisTutorialLibrary.entry(id)
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    model.showList()
                } label: {
                    Label("Tutorials", systemImage: "chevron.left").font(.db(11.5))
                }
                .buttonStyle(.borderless)
                .help("Back to every tutorial")
                Spacer()
                Text(tutorial.title).font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            Divider()
            if let reason = RedisTutorialsModel.reasonNotToRun(on: inspector.connection, needs: entry?.needs) {
                Label(reason, systemImage: "info.circle")
                    .font(.db(11))
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.bar)
            }
            ScrollView {
                if tutorial.pages.indices.contains(pageIndex) {
                    RedisTutorialBlocks(blocks: tutorial.pages[pageIndex].blocks, path: "\(id)/\(pageIndex)",
                                        context: RedisTutorialContext(model: model, inspector: inspector, needs: entry?.needs))
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .id("\(id)/\(pageIndex)")
            .environment(\.openURL, OpenURLAction { url in
                if let link = RedisTutorialAppLink(url.absoluteString) {
                    model.follow(link, workspace: inspector.workspace)
                    return .handled
                }
                return url.scheme == "https" || url.scheme == "http" || url.scheme == "mailto" ? .systemAction : .discarded
            })
            Divider()
            HStack(spacing: 6) {
                IconButton(symbol: "chevron.left", help: "Previous page", size: 24, iconSize: 11, isDisabled: pageIndex == 0) {
                    model.pageIndex = pageIndex - 1
                }
                Spacer()
                Menu("Page \(pageIndex + 1) of \(tutorial.pages.count)") {
                    ForEach(tutorial.pages) { page in
                        Button("\(page.id + 1). \(page.title)") { model.pageIndex = page.id }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                Spacer()
                if pageIndex + 1 < tutorial.pages.count {
                    IconButton(symbol: "chevron.right", help: "Next page", size: 24, iconSize: 11) {
                        model.pageIndex = pageIndex + 1
                    }
                } else if let next = RedisTutorialLibrary.entries.firstIndex(where: { $0.id == id }).flatMap({ RedisTutorialLibrary.entries.indices.contains($0 + 1) ? RedisTutorialLibrary.entries[$0 + 1] : nil }) {
                    Button("Next Tutorial") { model.open(next.id) }
                        .help(next.title)
                }
            }
            .font(.db(11.5))
            .controlSize(.small)
            .padding(.horizontal, 10)
            .frame(height: 34)
        }
    }
}

/// What a tutorial's blocks need to run and to follow links.
struct RedisTutorialContext {
    let model: RedisTutorialsModel
    let inspector: RedisInspectorModel
    let needs: RedisTutorialLibrary.Need?
}
