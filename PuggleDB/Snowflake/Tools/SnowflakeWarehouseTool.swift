import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Warehouses tab of a Snowflake connection: every warehouse the role can see, from SHOW WAREHOUSES (which needs no
/// warehouse, so reading it wakes none), refreshed on a visible interval while the tab is in front: its state, size and
/// type, the statements running and queued on it, its clusters and scaling policy, auto-suspend and auto-resume, query
/// acceleration, resource monitor, owner and comment. The window's sessions' warehouse is marked.
///
/// Resume, Suspend, Resize…, Change…, Abort All Queries…, Drop Warehouse… and New Warehouse… each show their SQL first
/// (`SnowflakeWarehouseActions`), saying plainly when the change uses credits; they're in Connection ▸ Warehouse, the
/// explorer's warehouse rows and the list's own context menu too.
@Observable
final class SnowflakeWarehousesModel: SnowflakeOpsTool {
    static let identity = SnowflakeOpsToolKind.warehouses.identity

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow? { didSet { polling.window = hostWindow } }
    let polling = SnowflakeOpsPolling(interval: 10)
    let reading = SnowflakeOpsReading()
    private(set) var warehouses: [SnowflakeWarehouse] = []
    /// The warehouse the window's sessions use; empty for none.
    private(set) var sessionWarehouse = ""
    var search = ""
    var selection: Set<String> = []
    var sortOrder: [KeyPathComparator<SnowflakeWarehouse>] = []
    var notice: (text: String, isError: Bool)?

    init(connection: RelationalOpenConnection) {
        self.connection = connection
    }

    var tabTitle: String { SnowflakeOpsToolKind.warehouses.title }
    var tabSymbol: String { SnowflakeOpsToolKind.warehouses.symbol }
    var tabIdentity: String? { Self.identity }

    func makeView(app: AppModel) -> AnyView { AnyView(SnowflakeWarehousesView(model: self)) }

    func start() {
        polling.start { [weak self] in await self?.read() }
    }

    func disappeared() {
        polling.suspend()
    }

    func close() {
        polling.stop()
    }

    func refresh() {
        Task { await read() }
    }

    /// One refresh: SHOW WAREHOUSES, and the window's sessions' warehouse.
    func read() async {
        guard let list = await reading.read(on: connection, { try await SnowflakeWarehouses.list(on: $0) }) else { return }
        polling.noteRefreshed()
        warehouses = list
        let names = Set(list.map(\.name))
        if !selection.isSubset(of: names) { selection = selection.intersection(names) }
        sessionWarehouse = await connection.snowflakeSession?.context.warehouse ?? ""
    }

    /// The warehouses the search lets through, sorted as the headers say.
    var shown: [SnowflakeWarehouse] {
        let text = search.trimmingCharacters(in: .whitespaces)
        let found = text.isEmpty ? warehouses : warehouses.filter { warehouse in
            [warehouse.name, warehouse.comment, warehouse.owner, warehouse.state.title, warehouse.sizeText].contains { $0.localizedCaseInsensitiveContains(text) }
        }
        return sortOrder.isEmpty ? found : found.sorted(using: sortOrder)
    }

    /// The selected warehouse, while it's listed.
    var selected: SnowflakeWarehouse? {
        guard selection.count == 1, let name = selection.first else { return nil }
        return warehouses.first { $0.name == name }
    }

    var runningCount: Int { warehouses.filter(\.state.isRunning).count }

    // MARK: Commands

    /// Why the selected warehouse can't be changed from here; nil when it can.
    var changeRefusal: String? {
        if selected == nil { return "Select a warehouse." }
        if connection.isReadOnly { return "The connection is read-only: PuggleDB changes nothing on it." }
        return nil
    }

    var resumeRefusal: String? {
        if let refusal = changeRefusal { return refusal }
        return selected?.state.isRunning == true ? "It’s running already." : nil
    }

    var suspendRefusal: String? {
        if let refusal = changeRefusal { return refusal }
        return selected?.state == .suspended ? "It’s suspended already." : nil
    }

    func perform(_ action: SnowflakeWarehouseActions.Action, on warehouse: SnowflakeWarehouse? = nil) {
        guard let warehouse = warehouse ?? selected else { return }
        SnowflakeWarehouseActions.perform(action, on: warehouse, connection: connection, over: hostWindow) { [weak self] in self?.changed() }
    }

    func newWarehouse() {
        SnowflakeWarehouseActions.create(on: connection, over: hostWindow) { [weak self] in self?.changed() }
    }

    /// After a change: the list, the explorer's warehouses and the session pickers read again (the window reads this
    /// tab again with the rest).
    private func changed() {
        if let controller = windowController {
            controller.snowflakeWarehousesChanged(on: connection)
        } else {
            refresh()
        }
    }

    /// The warehouse's queries in Query History.
    func showHistory(of warehouse: SnowflakeWarehouse) {
        windowController?.openSnowflakeQueryHistory(on: connection, warehouse: warehouse.name)
    }

    /// The window's sessions use the warehouse (USE WAREHOUSE, which starts none).
    func use(_ warehouse: SnowflakeWarehouse) {
        guard let controller = windowController else { return }
        Task {
            await controller.sessionModel.use(.warehouse, warehouse.name)
            sessionWarehouse = await connection.snowflakeSession?.context.warehouse ?? sessionWarehouse
        }
    }
}

/// What the list sorts by.
extension SnowflakeWarehouse {
    var sizeRank: Int { size.map { SnowflakeWarehouseSize.allCases.firstIndex(of: $0) ?? 0 } ?? -1 }
    var stateTitle: String { state.title }
    var autoSuspendRank: Int { autoSuspendSeconds ?? Int.max }
    var monitorText: String { resourceMonitor ?? "" }
    var typeTitle: String { type?.title ?? typeText }
    var maxClusters: Int { maxClusterCount ?? 1 }
    var autoResumeText: String { autoResume ? "Yes" : "No" }
}

struct SnowflakeWarehousesView: View {
    @Bindable var model: SnowflakeWarehousesModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), tool: SnowflakeOpsToolKind.warehouses.title) { EmptyView() }
            Divider()
            RelationalToolFilterBar {
                RelationalSearchField(text: $model.search, placeholder: "Search warehouses", width: 170)
                Spacer(minLength: 0)
                BarButton(symbol: "arrow.clockwise", help: "Refresh now (SHOW WAREHOUSES needs no warehouse)") { model.refresh() }
                BarDivider()
                BarButton(title: "Resume", symbol: "play.circle", help: model.resumeRefusal ?? "Start the selected warehouse: it uses credits while it runs",
                          isDisabled: model.resumeRefusal != nil) { model.perform(.resume) }
                BarButton(title: "Suspend", symbol: "pause.circle", help: model.suspendRefusal ?? "Stop the selected warehouse once its statements finish",
                          isDisabled: model.suspendRefusal != nil) { model.perform(.suspend) }
                BarButton(title: "Resize…", symbol: "arrow.up.left.and.arrow.down.right", help: model.changeRefusal ?? "Give the selected warehouse another size",
                          isDisabled: model.changeRefusal != nil) { model.perform(.resize) }
                BarButton(title: "Change…", symbol: "slider.horizontal.3", help: model.changeRefusal ?? "Change the selected warehouse’s settings",
                          isDisabled: model.changeRefusal != nil) { model.perform(.change) }
                BarDivider()
                BarButton(title: "New Warehouse…", symbol: "plus", help: model.connection.isReadOnly ? "The connection is read-only." : "Make a warehouse",
                          isDisabled: model.connection.isReadOnly) { model.newWarehouse() }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            if let problem = model.reading.problem {
                SnowflakeOpsProblemBar(text: problem) { model.refresh() }
                Divider()
            }
            table
            Divider()
            RelationalStatusBar {
                if model.reading.isReading { ProgressView().controlSize(.small) }
                Text("\(model.shown.count.formatted()) of \(SnowflakeOpsText.count(model.warehouses.count, "warehouse")), \(model.runningCount.formatted()) running")
                if !model.sessionWarehouse.isEmpty {
                    Label("Sessions use \(model.sessionWarehouse)", systemImage: "cpu").help("The warehouse this window’s sessions run their queries on")
                }
                Spacer()
                SnowflakeOpsPollingControls(polling: model.polling)
            }
        }
        .background(Theme.surface)
        .onAppear { model.start() }
        .onDisappear { model.disappeared() }
    }

    private var table: some View {
        Table(model.shown, selection: $model.selection, sortOrder: $model.sortOrder) {
            leadingColumns
            trailingColumns
        }
        .font(.db(12))
        .contextMenu(forSelectionType: String.self) { names in
            if let warehouse = model.warehouses.first(where: { names.contains($0.name) }) {
                menu(for: warehouse)
            }
        } primaryAction: { names in
            if let warehouse = model.warehouses.first(where: { names.contains($0.name) }), !model.connection.isReadOnly {
                model.perform(.change, on: warehouse)
            }
        }
        .overlay {
            SnowflakeOpsListOverlay(isLoading: !model.reading.hasFinished, isEmpty: model.shown.isEmpty && model.reading.problem == nil, symbol: "server.rack",
                                    title: "No Warehouses", message: model.search.isEmpty ? "The role can see no warehouse." : "No warehouse matches the search.")
        }
    }

    @ViewBuilder
    private func menu(for warehouse: SnowflakeWarehouse) -> some View {
        let readOnly = model.connection.isReadOnly
        Button("Use Warehouse \(warehouse.name)") { model.use(warehouse) }
            .disabled(warehouse.name == model.sessionWarehouse)
        Divider()
        Button("Resume…") { model.perform(.resume, on: warehouse) }.disabled(readOnly || warehouse.state.isRunning)
        Button("Suspend…") { model.perform(.suspend, on: warehouse) }.disabled(readOnly || warehouse.state == .suspended)
        Button("Resize…") { model.perform(.resize, on: warehouse) }.disabled(readOnly)
        Button("Change…") { model.perform(.change, on: warehouse) }.disabled(readOnly)
        Button("Abort All Queries…") { model.perform(.abortAllQueries, on: warehouse) }.disabled(readOnly)
        Divider()
        Button("Show Query History") { model.showHistory(of: warehouse) }
        Button("Copy Name") { SnowflakeOpsText.copy(warehouse.name) }
        Divider()
        Button("Drop Warehouse…") { model.perform(.drop, on: warehouse) }.disabled(readOnly)
    }

    @TableColumnBuilder<SnowflakeWarehouse, KeyPathComparator<SnowflakeWarehouse>>
    private var leadingColumns: some TableColumnContent<SnowflakeWarehouse, KeyPathComparator<SnowflakeWarehouse>> {
        TableColumn("Name", value: \.name) { warehouse in
            HStack(spacing: 4) {
                Text(warehouse.name).font(.code(12)).lineLimit(1)
                if warehouse.name == model.sessionWarehouse {
                    RelationalBadge(text: "In Use", symbol: "cpu").help("This window’s sessions run their queries on it")
                }
            }
        }
        .width(min: 90, ideal: 150)
        TableColumn("State", value: \.stateTitle) { warehouse in
            Label(warehouse.state.title, systemImage: warehouse.state.isRunning ? "circle.fill" : "moon.zzz")
                .foregroundStyle(warehouse.state.isRunning ? Theme.success : Theme.textSecondary)
                .help(warehouse.state.isRunning ? "Running: it uses credits until it suspends" : "Suspended: it uses no credits")
        }
        .width(min: 70, ideal: 90, max: 120)
        TableColumn("Size", value: \.sizeRank) { warehouse in Text(warehouse.sizeText) }
            .width(min: 50, ideal: 70, max: 90)
        TableColumn("Type", value: \.typeTitle) { warehouse in Text(warehouse.typeTitle).foregroundStyle(Theme.textSecondary).lineLimit(1) }
            .width(min: 50, ideal: 80, max: 140)
        TableColumn("Running", value: \.running) { warehouse in
            Text(warehouse.running.formatted()).monospacedDigit().foregroundStyle(warehouse.running > 0 ? Theme.textPrimary : Theme.textTertiary)
        }
        .width(min: 44, ideal: 56, max: 70)
        TableColumn("Queued", value: \.queued) { warehouse in
            Text(warehouse.queued.formatted()).monospacedDigit().foregroundStyle(warehouse.queued > 0 ? Theme.warning : Theme.textTertiary)
        }
        .width(min: 44, ideal: 56, max: 70)
        TableColumn("Clusters", value: \.maxClusters) { warehouse in
            Text(warehouse.clustersText + (warehouse.isMultiCluster ? " (\(warehouse.startedClusters ?? 0) on)" : ""))
                .monospacedDigit().foregroundStyle(Theme.textSecondary)
        }
        .width(min: 50, ideal: 74, max: 110)
    }

    @TableColumnBuilder<SnowflakeWarehouse, KeyPathComparator<SnowflakeWarehouse>>
    private var trailingColumns: some TableColumnContent<SnowflakeWarehouse, KeyPathComparator<SnowflakeWarehouse>> {
        TableColumn("Auto-Suspend", value: \.autoSuspendRank) { warehouse in
            Text(warehouse.autoSuspendText).foregroundStyle(warehouse.autoSuspendSeconds == nil ? Theme.warning : Theme.textSecondary)
                .help(warehouse.autoSuspendSeconds == nil ? "It never suspends itself: it uses credits until someone suspends it" : "")
        }
        .width(min: 60, ideal: 84, max: 110)
        TableColumn("Auto-Resume", value: \.autoResumeText) { warehouse in Text(warehouse.autoResumeText).foregroundStyle(Theme.textSecondary) }
            .width(min: 50, ideal: 80, max: 100)
        TableColumn("Scaling", value: \.scalingPolicy) { warehouse in
            Text(warehouse.scalingPolicy.capitalized).foregroundStyle(Theme.textSecondary)
        }
        .width(min: 50, ideal: 70, max: 100)
        TableColumn("Monitor", value: \.monitorText) { warehouse in Text(warehouse.monitorText).foregroundStyle(Theme.textSecondary).lineLimit(1) }
            .width(min: 50, ideal: 80, max: 160)
        TableColumn("Owner", value: \.owner) { warehouse in Text(warehouse.owner).foregroundStyle(Theme.textSecondary).lineLimit(1) }
            .width(min: 50, ideal: 90, max: 160)
        TableColumn("Comment", value: \.comment) { warehouse in Text(warehouse.comment).foregroundStyle(Theme.textSecondary).lineLimit(1).help(warehouse.comment) }
            .width(min: 60, ideal: 140)
    }
}
