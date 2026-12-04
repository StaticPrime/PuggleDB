import AppKit
import Charts
import Observation
import PuggleDBKit
import SwiftUI

/// The Azure Settings tab of an Azure SQL Database connection: the server's and the database's firewall rules, the
/// database's resource use (the last hour, 15 seconds a point, and the last day, 5 minutes a point), its service
/// objective with Scale… and the operations in progress, automatic tuning with its recommendations, and
/// geo-replication. What needs Azure itself (failover groups, auditing, firewall changes before connecting) isn't
/// here: it has no T-SQL.
@Observable
final class SQLServerAzureSettingsModel: SQLServerAdminTool {
    enum Pane: String, CaseIterable, Identifiable {
        case firewall = "Firewall"
        case resources = "Resources"
        case scale = "Scale"
        case tuning = "Automatic Tuning"
        case replication = "Geo-Replication"
        var id: Self { self }
    }

    static let identity = "sqlserver.azure"

    let connection: RelationalOpenConnection
    let database: String
    @ObservationIgnored weak var hostWindow: NSWindow?
    private(set) var pane: Pane = .firewall
    private(set) var serverRules: [SQLServerFirewallRule] = []
    private(set) var databaseRules: [SQLServerFirewallRule] = []
    private(set) var serverRulesProblem: String?
    private(set) var recent: [SQLServerResourceStatistic] = []
    private(set) var history: [SQLServerResourceUsage] = []
    private(set) var objective: SQLServerServiceObjective?
    private(set) var operations: [SQLServerAzureOperation] = []
    private(set) var tuning: SQLServerAutomaticTuning?
    private(set) var links: [SQLServerGeoReplicationLink] = []
    private(set) var loaded: Set<Pane> = []
    private(set) var loading: Set<Pane> = []
    private(set) var problems: [Pane: String] = [:]
    var notice: (text: String, isError: Bool)?
    var selectedRule: String?
    /// The columns the lists are sorted by, the first first; none keeps the server's order.
    var ruleOrder: [KeyPathComparator<SQLServerFirewallRule>] = []
    var tuningOptionOrder: [KeyPathComparator<SQLServerTuningOption>] = []
    var recommendationOrder: [KeyPathComparator<SQLServerTuningRecommendation>] = []
    var linkOrder: [KeyPathComparator<SQLServerGeoReplicationLink>] = []

    init(connection: RelationalOpenConnection, database: String) {
        self.connection = connection
        self.database = database
    }

    var tabTitle: String { "Azure Settings" }
    var tabSymbol: String { "cloud" }
    var tabIdentity: String? { Self.identity }

    func makeView(app: AppModel) -> AnyView { AnyView(SQLServerAzureSettingsView(model: self)) }

    func refresh() { load(pane) }

    func close() {}

    func show(_ pane: Pane) {
        self.pane = pane
        if !loaded.contains(pane) { load(pane) }
    }

    var unavailableReason: String? { server.flatMap(SQLServerAzure.unavailableReason(server:)) }

    func load(_ pane: Pane) {
        guard let session else {
            problems[pane] = sqlServerNotConnected
            return
        }
        guard unavailableReason == nil else { return }
        loading.insert(pane)
        let database = database
        Task {
            defer { loading.remove(pane) }
            do {
                switch pane {
                case .firewall:
                    databaseRules = try await SQLServerAzure.firewallRules(databaseLevel: true, database: database, session: session)
                    do {
                        serverRules = try await SQLServerAzure.firewallRules(session: session)
                        serverRulesProblem = nil
                    } catch {
                        serverRulesProblem = SQLServerAdminText.message(error)
                    }
                case .resources:
                    recent = try await SQLServerServerStatus.resourceStatistics(session: session)
                    history = (try? await SQLServerAzure.resourceHistory(of: database, session: session)) ?? []
                case .scale:
                    objective = try await SQLServerAzure.serviceObjective(of: database, session: session)
                    operations = (try? await SQLServerAzure.operations(of: database, session: session)) ?? []
                case .tuning:
                    tuning = try await SQLServerAzure.automaticTuning(of: database, session: session)
                case .replication:
                    links = try await SQLServerAzure.geoReplicationLinks(of: database, session: session)
                }
                loaded.insert(pane)
                problems[pane] = nil
            } catch {
                if !connection.noteFailure(error) { problems[pane] = SQLServerAdminText.message(error) }
            }
        }
    }

    private func done(_ pane: Pane, _ text: String) -> ([RelationalMessage]) -> Void {
        { [weak self] _ in
            self?.notice = (text, false)
            self?.load(pane)
        }
    }

    // MARK: Firewall

    func editRule(_ rule: SQLServerFirewallRule?, databaseLevel: Bool) {
        SQLServerSheets.present(rule == nil ? "New Firewall Rule" : "Edit Firewall Rule", over: hostWindow) { close in
            SQLServerFirewallRuleSheet(model: self, existing: rule, databaseLevel: rule?.isDatabaseLevel ?? databaseLevel, close: close,
                                       onDone: done(.firewall, rule == nil ? "The rule was added." : "The rule was changed."))
        }
    }

    func deleteRule(_ rule: SQLServerFirewallRule) {
        let review = SQLServerChangeReview(title: "Delete the firewall rule “\(rule.name)”?",
                                           message: "Clients from \(rule.startAddress)\(rule.startAddress == rule.endAddress ? "" : " to \(rule.endAddress)") can’t connect after this, unless another rule lets them. Don’t lock yourself out.",
                                           actionTitle: "Delete Rule", isDestructive: true, risk: .delete, connection: connection,
                                           changes: [SQLServerAzure.deleteFirewallRule(named: rule.name, databaseLevel: rule.isDatabaseLevel,
                                                                                       database: rule.isDatabaseLevel ? database : nil)])
        review.onDone = done(.firewall, "The rule was deleted.")
        review.present(over: hostWindow)
    }

    var allRules: [SQLServerFirewallRule] { serverRules + databaseRules }

    var selectedRuleItem: SQLServerFirewallRule? { allRules.first { $0.id == selectedRule } }

    // MARK: Scale

    func scale() {
        SQLServerSheets.present("Scale", over: hostWindow) { close in
            SQLServerScaleSheet(model: self, close: close, onDone: done(.scale, "Azure is scaling the database. It stays online, with a brief disconnect at the end."))
        }
    }

    // MARK: Tuning

    func setMode(_ mode: SQLServerTuningMode) {
        let review = SQLServerChangeReview(title: "Set automatic tuning to \(mode.rawValue.lowercased())?",
                                           message: mode == .inherit ? "The database takes the server’s settings." : "",
                                           actionTitle: "Apply", connection: connection, changes: [SQLServerAzure.setAutomaticTuningMode(mode, in: database)])
        review.onDone = done(.tuning, "Automatic tuning was changed.")
        review.present(over: hostWindow)
    }

    func setOption(_ option: SQLServerTuningOptionName, _ state: SQLServerTuningState) {
        guard let server else { return }
        let review = SQLServerChangeReview(title: "Set \(option.rawValue) to \(state.rawValue)?", message: "", actionTitle: "Apply", connection: connection,
                                           changes: [SQLServerAzure.setAutomaticTuningOption(option, to: state, in: database, server: server)])
        review.onDone = done(.tuning, "Automatic tuning was changed.")
        review.present(over: hostWindow)
    }

    // MARK: Geo-replication

    func addSecondary() {
        SQLServerSheets.present("Add a Secondary", over: hostWindow) { close in
            SQLServerSecondarySheet(model: self, close: close, onDone: done(.replication, "Azure is seeding the secondary. It shows here as it catches up."))
        }
    }

    func removeSecondary(_ link: SQLServerGeoReplicationLink) {
        let review = SQLServerChangeReview(title: "Stop replicating to \(link.partnerServer)?", message: "", actionTitle: "Remove Secondary", isDestructive: true,
                                           risk: .bulk, connection: connection,
                                           changes: [SQLServerAzure.removeSecondary(of: database, onServer: link.partnerServer)])
        review.onDone = done(.replication, "The secondary no longer follows this database.")
        review.present(over: hostWindow)
    }

    func failover(_ link: SQLServerGeoReplicationLink) {
        let review = SQLServerChangeReview(title: "Fail over to the secondary?",
                                           message: "Run this on a connection to the secondary’s server, \(link.partnerServer): it becomes the primary.",
                                           actionTitle: "Fail Over", isDestructive: true, risk: .bulk, connection: connection,
                                           options: [RelationalChangeOption(id: "loss", title: "Even if the latest changes haven’t reached it (forced)",
                                                                            help: "Only when the primary can’t be reached: changes it hadn’t sent are lost.",
                                                                            isOn: false)]) { [database] chosen in
            [SQLServerAzure.failover(of: database, allowingDataLoss: chosen["loss"] ?? false)]
        }
        review.onDone = done(.replication, "The failover was started.")
        review.present(over: hostWindow)
    }
}

/// The Azure Settings tab's view.
struct SQLServerAzureSettingsView: View {
    @Bindable var model: SQLServerAzureSettingsModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: SQLServerAdminConnectionDisplay(model.connection), database: model.database, tool: "Azure Settings") {
                Picker("Show", selection: Binding(get: { model.pane }, set: { model.show($0) })) {
                    ForEach(SQLServerAzureSettingsModel.Pane.allCases) { pane in Text(pane.rawValue).tag(pane) }
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                .accessibilityLabel("Azure Settings pane")
                BarButton(symbol: "arrow.clockwise", help: "Read it again") { model.load(model.pane) }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            if let reason = model.unavailableReason {
                SQLServerUnavailableView(symbol: "cloud", title: "Not an Azure SQL Database", reason: reason)
            } else if let problem = model.problems[model.pane], !model.loaded.contains(model.pane) {
                SQLServerUnavailableView(symbol: "exclamationmark.triangle", title: "Couldn’t Read It", reason: problem)
            } else {
                switch model.pane {
                case .firewall: firewall
                case .resources: resources
                case .scale: scale
                case .tuning: tuning
                case .replication: replication
                }
            }
        }
        .background(Theme.surface)
        .onAppear { model.show(model.pane) }
    }

    private var readOnly: Bool { model.isReadOnly }

    // MARK: Firewall

    private var firewall: some View {
        VStack(spacing: 0) {
            RelationalToolFilterBar {
                Text("Who may connect, by IP address. 0.0.0.0 to 0.0.0.0 lets Azure’s own services in.").foregroundStyle(Theme.textSecondary)
                Spacer()
                Menu {
                    Button("Server Rule…") { model.editRule(nil, databaseLevel: false) }.disabled(model.serverRulesProblem != nil)
                    Button("Rule for \(model.database)…") { model.editRule(nil, databaseLevel: true) }
                } label: {
                    Label("New Rule", systemImage: "plus")
                }
                .menuStyle(.borderlessButton).fixedSize().disabled(readOnly)
                BarButton(title: "Edit…", symbol: "pencil", help: "Change the selected rule", isDisabled: model.selectedRuleItem == nil || readOnly) {
                    if let rule = model.selectedRuleItem { model.editRule(rule, databaseLevel: rule.isDatabaseLevel) }
                }
                BarButton(title: "Delete…", symbol: "trash", help: "Delete the selected rule", isDisabled: model.selectedRuleItem == nil || readOnly) {
                    if let rule = model.selectedRuleItem { model.deleteRule(rule) }
                }
            }
            Divider()
            if let problem = model.serverRulesProblem {
                NoticeBar(text: "The server’s rules couldn’t be read: \(problem)", isError: false)
                Divider()
            }
            Table(model.allRules.sorted(using: model.ruleOrder), selection: $model.selectedRule, sortOrder: $model.ruleOrder) {
                TableColumn("Rule", value: \.name) { rule in
                    HStack(spacing: 5) {
                        Text(rule.name).font(.db(12, .medium))
                        if rule.allowsAzureServices { RelationalBadge(text: "Azure services") }
                    }
                }
                .width(min: 120, ideal: 200)
                TableColumn("For", value: \.levelRank) { rule in Text(rule.isDatabaseLevel ? model.database : "The whole server").foregroundStyle(Theme.textSecondary) }
                    .width(min: 80, ideal: 130)
                TableColumn("From", value: \.startAddress) { rule in Text(rule.startAddress).font(.code(11.5)) }.width(min: 90, ideal: 130)
                TableColumn("To", value: \.endAddress) { rule in Text(rule.endAddress).font(.code(11.5)) }.width(min: 90, ideal: 130)
                TableColumn("Changed", value: \.modifiedOrNever) { rule in Text(SQLServerAdminText.when(rule.modified)).foregroundStyle(Theme.textSecondary) }
            }
            .font(.db(12))
            .contextMenu(forSelectionType: String.self) { ids in
                if let rule = model.allRules.first(where: { ids.contains($0.id) }) {
                    Button("Edit…") { model.editRule(rule, databaseLevel: rule.isDatabaseLevel) }.disabled(readOnly)
                    Button("Delete…") { model.deleteRule(rule) }.disabled(readOnly)
                }
            }
            .overlay {
                SQLServerLoadOverlay(isLoading: model.loading.contains(.firewall), isEmpty: model.allRules.isEmpty, problem: nil, emptySymbol: "network.badge.shield.half.filled",
                                     emptyTitle: "No Rules", emptyMessage: "No firewall rule lets clients in by address.")
            }
        }
    }

    // MARK: Resources

    private var resources: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                SQLServerChartCard(title: "The Last Hour", unit: "percent of the database’s limits, every 15 seconds",
                                   points: model.recent.reversed().flatMap { row in
                                       [SQLServerChartPoint(time: row.end, series: "CPU", segment: 0, value: row.cpuPercent),
                                        SQLServerChartPoint(time: row.end, series: "data I/O", segment: 0, value: row.dataIOPercent),
                                        SQLServerChartPoint(time: row.end, series: "log writes", segment: 0, value: row.logWritePercent),
                                        SQLServerChartPoint(time: row.end, series: "memory", segment: 0, value: row.memoryPercent)]
                                   }, maximum: 100, format: SQLServerAdminText.percent, waiting: "No resource use recorded yet.")
                SQLServerChartCard(title: "The Last Day", unit: "percent of the database’s limits, every 5 minutes",
                                   points: model.history.sorted { $0.start < $1.start }.flatMap { row in
                                       [SQLServerChartPoint(time: row.end, series: "CPU", segment: 0, value: row.cpuPercent),
                                        SQLServerChartPoint(time: row.end, series: "data I/O", segment: 0, value: row.dataIOPercent),
                                        SQLServerChartPoint(time: row.end, series: "log writes", segment: 0, value: row.logWritePercent),
                                        SQLServerChartPoint(time: row.end, series: "workers", segment: 0, value: row.workersPercent)]
                                   }, maximum: 100, format: SQLServerAdminText.percent,
                                   waiting: "The day’s history is in master, which this login may not read.")
                if let latest = model.recent.first {
                    SQLServerSection(title: "Now") {
                        SQLServerFactRow(label: "Workers", value: SQLServerAdminText.percent(latest.workersPercent) + " of the limit")
                        SQLServerFactRow(label: "Sessions", value: SQLServerAdminText.percent(latest.sessionsPercent) + " of the limit")
                        if let dtu = latest.dtuLimit { SQLServerFactRow(label: "DTU limit", value: String(dtu)) }
                        if let cpu = latest.cpuLimit { SQLServerFactRow(label: "vCores", value: SQLServerAdminText.number(cpu)) }
                    }
                }
            }
            .padding(12)
        }
        .background(Theme.canvas)
        .overlay { if model.loading.contains(.resources) && model.recent.isEmpty { ProgressView("Reading the resource use…").controlSize(.small) } }
    }

    // MARK: Scale

    private var scale: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let objective = model.objective {
                    SQLServerSection(title: "Service Objective") {
                        SQLServerFactRow(label: "Edition", value: objective.edition)
                        SQLServerFactRow(label: "Service objective", value: objective.serviceObjective, isCode: true)
                        SQLServerFactRow(label: "Largest size", value: objective.maxSizeBytes.map(SQLServerAdminText.bytes) ?? "")
                        SQLServerFactRow(label: "Elastic pool", value: objective.elasticPool ?? "None")
                        HStack {
                            Spacer()
                            Button("Scale…") { model.scale() }.disabled(readOnly)
                        }
                    }
                }
                SQLServerSection(title: "Operations", subtitle: "scaling, copies and restores Azure is doing") {
                    if model.operations.isEmpty {
                        Text("None lately.").font(.db(11.5)).foregroundStyle(Theme.textTertiary)
                    } else {
                        ForEach(model.operations) { operation in
                            HStack(spacing: 8) {
                                Text(operation.operation).font(.db(12, .medium))
                                Text(operation.state.lowercased()).foregroundStyle(Theme.textSecondary)
                                if operation.percentComplete < 100 { ProgressView(value: Double(operation.percentComplete), total: 100).frame(width: 120) }
                                Text(SQLServerAdminText.when(operation.start)).foregroundStyle(Theme.textTertiary)
                                if let error = operation.errorDescription { Text(error).foregroundStyle(Theme.danger).lineLimit(1) }
                                Spacer()
                            }
                            .font(.db(12))
                        }
                    }
                }
            }
            .padding(12)
        }
        .background(Theme.canvas)
    }

    // MARK: Tuning

    @ViewBuilder private var tuning: some View {
        if let tuning = model.tuning {
            VStack(spacing: 0) {
                RelationalToolFilterBar {
                    Text("Mode: \((tuning.actualMode ?? tuning.desiredMode ?? "").lowercased())").font(.db(12, .medium))
                    Menu("Set Mode") {
                        ForEach(SQLServerTuningMode.allCases, id: \.self) { mode in Button(mode.rawValue.capitalized) { model.setMode(mode) } }
                    }
                    .menuStyle(.borderlessButton).fixedSize().disabled(readOnly)
                    Spacer()
                }
                Divider()
                Table(tuning.options.sorted(using: model.tuningOptionOrder), sortOrder: $model.tuningOptionOrder) {
                    TableColumn("Option", value: \.name) { option in Text(option.name).font(.code(11.5, .medium)) }.width(min: 150, ideal: 200)
                    TableColumn("Wanted", value: \.wantedText) { option in Text(option.desiredState.lowercased()) }.width(min: 60, ideal: 80)
                    TableColumn("In Effect", value: \.inEffectText) { option in
                        Text(option.actualState.lowercased()).foregroundStyle(option.actualState == option.desiredState ? Theme.textPrimary : Theme.warning)
                    }
                    .width(min: 60, ideal: 80)
                    TableColumn("Why", value: \.reasonText) { option in Text(option.reason ?? "").foregroundStyle(Theme.textSecondary).lineLimit(1) }
                }
                .font(.db(12))
                .contextMenu(forSelectionType: String.self) { names in
                    if let name = names.first, let option = SQLServerTuningOptionName(rawValue: name) {
                        ForEach(SQLServerTuningState.allCases, id: \.self) { state in
                            Button("Set to \(state.rawValue)") { model.setOption(option, state) }.disabled(readOnly)
                        }
                    }
                }
                .frame(minHeight: 110, maxHeight: 170)
                Divider()
                Table(tuning.recommendations.sorted(using: model.recommendationOrder), sortOrder: $model.recommendationOrder) {
                    TableColumn("Recommendation", value: \.type) { item in Text(item.type).font(.db(12, .medium)) }.width(min: 100, ideal: 160)
                    TableColumn("Why", value: \.reason) { item in Text(item.reason).foregroundStyle(Theme.textSecondary).lineLimit(1).help(item.reason) }
                    TableColumn("Since", value: \.sinceOrNever) { item in Text(SQLServerAdminText.when(item.validSince)).foregroundStyle(Theme.textSecondary) }.width(min: 60, ideal: 110)
                    TableColumn("State", value: \.stateText) { item in Text(item.state ?? "").font(.code(10.5)).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                        .width(min: 60, ideal: 120)
                }
                .font(.db(12))
                .overlay {
                    if tuning.recommendations.isEmpty {
                        EmptyStateView(symbol: "wand.and.stars", title: "No Recommendations", message: "Automatic tuning has nothing to suggest now.")
                    }
                }
            }
        } else {
            ProgressView("Reading automatic tuning…").controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: Geo-replication

    private var replication: some View {
        VStack(spacing: 0) {
            RelationalToolFilterBar {
                Text("Failover groups are set up in Azure; they don’t show here.").foregroundStyle(Theme.textTertiary)
                Spacer()
                BarButton(title: "Add Secondary…", symbol: "plus", help: "Replicate this database to another server", isDisabled: readOnly) { model.addSecondary() }
            }
            Divider()
            Table(model.links.sorted(using: model.linkOrder), sortOrder: $model.linkOrder) {
                TableColumn("Partner", value: \.partnerText) { link in Text("\(link.partnerServer) · \(link.partnerDatabase)").font(.db(12, .medium)) }.width(min: 150, ideal: 240)
                TableColumn("This Database Is", value: \.roleText) { link in Text(link.role?.lowercased() ?? "").foregroundStyle(Theme.textSecondary) }.width(min: 70, ideal: 110)
                TableColumn("State", value: \.stateText) { link in Text(link.replicationState?.lowercased() ?? "").foregroundStyle(Theme.textSecondary) }.width(min: 60, ideal: 100)
                TableColumn("Lag", value: \.lagOrNone) { link in Text(link.lagSeconds.map { "\($0) s" } ?? "").monospacedDigit() }.width(min: 40, ideal: 60)
                TableColumn("Last Replicated", value: \.lastReplicatedOrNever) { link in Text(SQLServerAdminText.when(link.lastReplication)).foregroundStyle(Theme.textSecondary) }
            }
            .font(.db(12))
            .contextMenu(forSelectionType: String.self) { ids in
                if let link = model.links.first(where: { ids.contains($0.id) }) {
                    Button("Fail Over…") { model.failover(link) }.disabled(readOnly)
                    Button("Remove Secondary…") { model.removeSecondary(link) }.disabled(readOnly)
                }
            }
            .overlay {
                SQLServerLoadOverlay(isLoading: model.loading.contains(.replication), isEmpty: model.links.isEmpty, problem: nil,
                                     emptySymbol: "arrow.triangle.branch", emptyTitle: "Not Replicated",
                                     emptyMessage: "This database has no geo-replicated secondary.")
            }
        }
    }
}

// MARK: Sheets

/// New Firewall Rule… and a rule's Edit…: its name and address range, for the server or the database.
struct SQLServerFirewallRuleSheet: View {
    let model: SQLServerAzureSettingsModel
    let existing: SQLServerFirewallRule?
    let databaseLevel: Bool
    let close: () -> Void
    let onDone: ([RelationalMessage]) -> Void
    @State private var name = ""
    @State private var start = ""
    @State private var end = ""
    @State private var started = false

    var body: some View {
        SQLServerFormSheet(title: existing.map { "Firewall Rule “\($0.name)”" } ?? (databaseLevel ? "New Rule for \(model.database)" : "New Server Rule"),
                           message: databaseLevel ? "A database rule lets clients reach only \(model.database), and needs contained users or logins to sign in."
                               : "A server rule lets clients reach every database on the server.",
                           actionTitle: existing == nil ? "Add Rule" : "Apply", connection: model.connection, changes: changes, problems: problems,
                           window: model.hostWindow, close: close, onDone: onDone) {
            SQLServerFormRow(label: "Name") { TextField("Office", text: $name).textFieldStyle(.roundedBorder).disabled(existing != nil) }
            SQLServerFormRow(label: "From address") { TextField("203.0.113.10", text: $start).textFieldStyle(.roundedBorder).font(.code(12)) }
            SQLServerFormRow(label: "To address") { TextField("The same, for one address", text: $end).textFieldStyle(.roundedBorder).font(.code(12)) }
        }
        .onAppear {
            guard !started else { return }
            started = true
            name = existing?.name ?? ""
            start = existing?.startAddress ?? ""
            end = existing?.endAddress ?? ""
        }
    }

    private var endAddress: String { end.trimmingCharacters(in: .whitespaces).isEmpty ? start : end }

    private var problems: [String] {
        SQLServerAzure.firewallRuleProblems(name: name.trimmingCharacters(in: .whitespaces), startAddress: start.trimmingCharacters(in: .whitespaces),
                                            endAddress: endAddress.trimmingCharacters(in: .whitespaces))
    }

    private var changes: [SQLServerAdminChange] {
        guard problems.isEmpty else { return [] }
        return [SQLServerAzure.setFirewallRule(named: name.trimmingCharacters(in: .whitespaces), startAddress: start.trimmingCharacters(in: .whitespaces),
                                               endAddress: endAddress.trimmingCharacters(in: .whitespaces), databaseLevel: databaseLevel,
                                               database: databaseLevel ? model.database : nil)]
    }
}

/// Scale…: another edition, service objective, largest size or elastic pool.
struct SQLServerScaleSheet: View {
    let model: SQLServerAzureSettingsModel
    let close: () -> Void
    let onDone: ([RelationalMessage]) -> Void
    @State private var edition = ""
    @State private var objective = ""
    @State private var maxSizeGB = ""
    @State private var pool = ""
    @State private var started = false

    static let commonObjectives = ["Basic", "S0", "S1", "S2", "S3", "P1", "P2", "GP_Gen5_2", "GP_Gen5_4", "GP_Gen5_8", "GP_S_Gen5_1", "GP_S_Gen5_2",
                                   "BC_Gen5_2", "BC_Gen5_4", "HS_Gen5_2", "HS_Gen5_4"]

    var body: some View {
        SQLServerFormSheet(title: "Scale \(model.database)",
                           message: "Azure scales the database while it stays online, with a brief disconnect at the end. Which objectives a region offers isn’t something T-SQL can list.",
                           actionTitle: "Scale", risk: .bulk, connection: model.connection, changes: changes, problems: problems, window: model.hostWindow,
                           close: close, onDone: onDone) {
            SQLServerFormRow(label: "Edition") { TextField("GeneralPurpose, Hyperscale, Standard… (unchanged when empty)", text: $edition).textFieldStyle(.roundedBorder) }
            SQLServerFormRow(label: "Service objective") {
                TextField("GP_Gen5_2", text: $objective).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 160)
                Menu("Common") { ForEach(Self.commonObjectives, id: \.self) { name in Button(name) { objective = name } } }.fixedSize()
            }
            SQLServerFormRow(label: "Largest size") {
                TextField("Unchanged", text: $maxSizeGB).textFieldStyle(.roundedBorder).frame(width: 100)
                Text("GB").foregroundStyle(Theme.textSecondary)
            }
            SQLServerFormRow(label: "Elastic pool") { TextField("None (or a pool’s name, to move into it)", text: $pool).textFieldStyle(.roundedBorder) }
        }
        .onAppear {
            guard !started else { return }
            started = true
            objective = model.objective?.serviceObjective ?? ""
        }
    }

    private func value(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    private var problems: [String] {
        var list = SQLServerAzure.scaleProblems(edition: value(edition), serviceObjective: value(objective), maxSizeGB: value(maxSizeGB).flatMap { Int($0) },
                                                elasticPool: value(pool))
        if value(maxSizeGB) != nil, Int(maxSizeGB.trimmingCharacters(in: .whitespaces)) == nil { list.append("Enter the largest size as whole gigabytes.") }
        return list
    }

    private var changes: [SQLServerAdminChange] {
        guard problems.isEmpty else { return [] }
        let change = SQLServerAzure.scale(model.database, edition: value(edition),
                                          serviceObjective: value(objective) == model.objective?.serviceObjective ? nil : value(objective),
                                          maxSizeGB: value(maxSizeGB).flatMap { Int($0) }, elasticPool: value(pool))
        return [change]
    }
}

/// Add Secondary…: a geo-replicated copy of the database on another server.
struct SQLServerSecondarySheet: View {
    let model: SQLServerAzureSettingsModel
    let close: () -> Void
    let onDone: ([RelationalMessage]) -> Void
    @State private var partner = ""
    @State private var readable = true
    @State private var objective = ""

    var body: some View {
        SQLServerFormSheet(title: "Add a Secondary of \(model.database)",
                           message: "The partner server must already exist, with this login allowed to make databases there.", actionTitle: "Add Secondary",
                           connection: model.connection, changes: changes, problems: problems, window: model.hostWindow, close: close, onDone: onDone) {
            SQLServerFormRow(label: "Partner server") { TextField("partner-server (without .database.windows.net)", text: $partner).textFieldStyle(.roundedBorder) }
            SQLServerFormRow(label: "") { Toggle("Readable: clients may read from it", isOn: $readable).toggleStyle(.checkbox) }
            SQLServerFormRow(label: "Service objective") {
                TextField("The same as this database", text: $objective).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 200)
            }
        }
    }

    private var problems: [String] {
        partner.trimmingCharacters(in: .whitespaces).isEmpty ? ["Enter the partner server’s name."] : []
    }

    private var changes: [SQLServerAdminChange] {
        guard problems.isEmpty else { return [] }
        let objective = objective.trimmingCharacters(in: .whitespaces)
        return [SQLServerAzure.addSecondary(of: model.database, onServer: partner.trimmingCharacters(in: .whitespaces), allowsConnections: readable,
                                            serviceObjective: objective.isEmpty ? nil : objective)]
    }
}

// MARK: What the columns sort by

/// What the lists' columns show, which a click on their header sorts by, blanks first; For puts the server's rules
/// before the database's.
fileprivate extension SQLServerFirewallRule {
    var levelRank: Int { isDatabaseLevel ? 1 : 0 }
    var modifiedOrNever: Date { modified ?? .distantPast }
}

fileprivate extension SQLServerTuningOption {
    var wantedText: String { desiredState.lowercased() }
    var inEffectText: String { actualState.lowercased() }
    var reasonText: String { reason ?? "" }
}

fileprivate extension SQLServerTuningRecommendation {
    var sinceOrNever: Date { validSince ?? .distantPast }
    var stateText: String { state ?? "" }
}

fileprivate extension SQLServerGeoReplicationLink {
    var partnerText: String { "\(partnerServer) · \(partnerDatabase)" }
    var roleText: String { role?.lowercased() ?? "" }
    var stateText: String { replicationState?.lowercased() ?? "" }
    var lagOrNone: Int { lagSeconds ?? -1 }
    var lastReplicatedOrNever: Date { lastReplication ?? .distantPast }
}
