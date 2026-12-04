import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A read-only view of how the server is set up around its databases, each in a tab of its own: Resource Governor
/// (its pools, workload groups and classifier, with what each uses now), Always On (availability groups, their
/// replicas, databases and listeners) and linked servers (with their logins and Test Connection).
@Observable
final class SQLServerTopologyModel: SQLServerAdminTool {
    enum View: String, CaseIterable, Identifiable {
        case resourceGovernor = "Resource Governor"
        case alwaysOn = "Always On"
        case linkedServers = "Linked Servers"
        var id: Self { self }

        var symbol: String {
            switch self {
            case .resourceGovernor: "dial.medium"
            case .alwaysOn: "point.3.connected.trianglepath.dotted"
            case .linkedServers: "link"
            }
        }
    }

    let connection: RelationalOpenConnection
    let view: View
    @ObservationIgnored weak var hostWindow: NSWindow?
    private(set) var resourceGovernor: SQLServerResourceGovernorState?
    private(set) var alwaysOn: SQLServerAlwaysOnState?
    private(set) var linkedServers: [SQLServerLinkedServer] = []
    private(set) var tests: [String: SQLServerLinkedServerTest] = [:]
    private(set) var testing: Set<String> = []
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    private(set) var problem: String?
    var selectedGroup: String?
    var selectedServer: Int?
    /// The columns the lists are sorted by, the first first; none keeps the server's order.
    var poolOrder: [KeyPathComparator<SQLServerResourcePool>] = []
    var groupOrder: [KeyPathComparator<SQLServerWorkloadGroup>] = []
    var replicaOrder: [KeyPathComparator<SQLServerAvailabilityReplica>] = []
    var groupDatabaseOrder: [KeyPathComparator<SQLServerAvailabilityDatabase>] = []
    var linkedServerOrder: [KeyPathComparator<SQLServerLinkedServer>] = []

    init(connection: RelationalOpenConnection, view: View) {
        self.connection = connection
        self.view = view
    }

    static func identity(_ view: View) -> String {
        switch view {
        case .resourceGovernor: "sqlserver.resourcegovernor"
        case .alwaysOn: "sqlserver.alwayson"
        case .linkedServers: "sqlserver.linkedservers"
        }
    }

    var tabTitle: String { view.rawValue }
    var tabSymbol: String { view.symbol }
    var tabIdentity: String? { Self.identity(view) }

    func makeView(app: AppModel) -> AnyView { AnyView(SQLServerTopologyView(model: self)) }

    func refresh() { load() }

    func close() {}

    /// Why the view has nothing to show on this server, or nil.
    var unavailableReason: String? {
        guard let server else { return nil }
        switch view {
        case .resourceGovernor: return SQLServerTopology.resourceGovernorUnavailableReason(server: server)
        case .alwaysOn: return SQLServerTopology.alwaysOnUnavailableReason(server: server)
        case .linkedServers: return SQLServerTopology.linkedServersUnavailableReason(server: server)
        }
    }

    func load() {
        guard let session else {
            problem = sqlServerNotConnected
            return
        }
        guard unavailableReason == nil else { return }
        isLoading = true
        Task {
            defer { isLoading = false }
            do {
                switch view {
                case .resourceGovernor: resourceGovernor = try await SQLServerTopology.resourceGovernor(session: session)
                case .alwaysOn:
                    let state = try await SQLServerTopology.alwaysOn(session: session)
                    alwaysOn = state
                    if selectedGroup == nil { selectedGroup = state.groups.first?.id }
                case .linkedServers:
                    linkedServers = try await SQLServerTopology.linkedServers(session: session)
                    if selectedServer == nil { selectedServer = linkedServers.first?.id }
                }
                hasLoaded = true
                problem = nil
            } catch {
                if !connection.noteFailure(error) { problem = SQLServerAdminText.message(error) }
            }
        }
    }

    var group: SQLServerAvailabilityGroup? { alwaysOn?.groups.first { $0.id == selectedGroup } }

    var linkedServer: SQLServerLinkedServer? { linkedServers.first { $0.id == selectedServer } }

    /// Test Connection: asks the linked server to answer (`sp_testlinkedserver`), and keeps what happened.
    func test(_ linked: SQLServerLinkedServer) {
        guard let session else { return }
        testing.insert(linked.name)
        Task {
            defer { testing.remove(linked.name) }
            do {
                tests[linked.name] = try await SQLServerTopology.testLinkedServer(named: linked.name, session: session)
            } catch {
                tests[linked.name] = SQLServerLinkedServerTest(succeeded: false, message: SQLServerAdminText.message(error))
            }
        }
    }
}

/// The topology views' view.
struct SQLServerTopologyView: View {
    @Bindable var model: SQLServerTopologyModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: SQLServerAdminConnectionDisplay(model.connection), tool: model.view.rawValue) {
                Text("Read-only").font(.db(11)).foregroundStyle(Theme.textTertiary)
                BarButton(symbol: "arrow.clockwise", help: "Read it again") { model.load() }
            }
            Divider()
            if let reason = model.unavailableReason {
                SQLServerUnavailableView(symbol: model.view.symbol, title: "Not on This Server", reason: reason)
            } else if !model.hasLoaded {
                SQLServerLoadOverlay(isLoading: model.isLoading, isEmpty: true, problem: model.problem, emptySymbol: model.view.symbol, emptyTitle: "Nothing Read",
                                     emptyMessage: "")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                switch model.view {
                case .resourceGovernor: resourceGovernor
                case .alwaysOn: alwaysOn
                case .linkedServers: linkedServers
                }
            }
        }
        .background(Theme.surface)
        .onAppear { if !model.hasLoaded && !model.isLoading { model.load() } }
    }

    // MARK: Resource Governor

    @ViewBuilder private var resourceGovernor: some View {
        if let state = model.resourceGovernor {
            VStack(spacing: 0) {
                RelationalToolFilterBar {
                    Label(state.isEnabled ? "On" : "Off", systemImage: state.isEnabled ? "checkmark.circle.fill" : "pause.circle")
                        .foregroundStyle(state.isEnabled ? Theme.success : Theme.textSecondary)
                    Text(state.classifier.map { "Classifier: \($0)" } ?? "No classifier: every session goes to the default group")
                        .foregroundStyle(Theme.textSecondary)
                    if state.maxOutstandingIOPerVolume > 0 {
                        Text("At most \(state.maxOutstandingIOPerVolume) I/O per volume").foregroundStyle(Theme.textSecondary)
                    }
                    Spacer()
                }
                Divider()
                VSplitView {
                    Table(state.pools.sorted(using: model.poolOrder), sortOrder: $model.poolOrder) {
                        TableColumn("Pool", value: \.name) { pool in Text(pool.name).font(.db(12, .medium)) }.width(min: 80, ideal: 120)
                        TableColumn("CPU", value: \.cpuText) { pool in
                            Text("\(pool.minimumCPUPercent)–\(pool.maximumCPUPercent)%" + (pool.capCPUPercent < 100 ? ", cap \(pool.capCPUPercent)%" : ""))
                                .monospacedDigit()
                        }
                        .width(min: 70, ideal: 110)
                        TableColumn("Memory", value: \.memoryText) { pool in Text("\(pool.minimumMemoryPercent)–\(pool.maximumMemoryPercent)%").monospacedDigit() }
                            .width(min: 60, ideal: 90)
                        TableColumn("IOPS per Volume", value: \.iopsText) { pool in
                            Text(pool.maximumIOPSPerVolume > 0 ? "\(pool.minimumIOPSPerVolume)–\(pool.maximumIOPSPerVolume)" : "No limit").foregroundStyle(Theme.textSecondary)
                        }
                        .width(min: 70, ideal: 110)
                        TableColumn("CPU Used", value: \.cpuUsedOrNone) { pool in Text(pool.totalCPUMilliseconds.map { SQLServerAdminText.milliseconds(Double($0)) } ?? "").monospacedDigit() }
                            .width(min: 60, ideal: 90)
                        TableColumn("Memory Used", value: \.memoryUsedOrNone) { pool in Text(pool.usedMemoryKB.map(SQLServerAdminText.kilobytes) ?? "").monospacedDigit() }
                            .width(min: 60, ideal: 90)
                        TableColumn("Grants", value: \.grantsOrNone) { pool in Text(pool.activeMemoryGrants.map(String.init) ?? "").monospacedDigit() }
                            .width(min: 40, ideal: 60)
                    }
                    .font(.db(12))
                    .frame(minHeight: 110, idealHeight: 160)
                    Table(state.groups.sorted(using: model.groupOrder), sortOrder: $model.groupOrder) {
                        TableColumn("Workload Group", value: \.name) { group in Text(group.name).font(.db(12, .medium)) }.width(min: 90, ideal: 130)
                        TableColumn("Pool", value: \.poolText) { group in Text(group.pool ?? "").foregroundStyle(Theme.textSecondary) }.width(min: 60, ideal: 90)
                        TableColumn("Importance", value: \.importanceRank) { group in Text(group.importance.capitalized).foregroundStyle(Theme.textSecondary) }.width(min: 60, ideal: 80)
                        TableColumn("Grant Limit", value: \.requestMaxMemoryGrantPercent) { group in Text(SQLServerAdminText.percent(group.requestMaxMemoryGrantPercent)).monospacedDigit() }
                            .width(min: 50, ideal: 80)
                        TableColumn("MAXDOP", value: \.maxDegreeOfParallelism) { group in Text(group.maxDegreeOfParallelism == 0 ? "Server’s" : String(group.maxDegreeOfParallelism)) }
                            .width(min: 50, ideal: 70)
                        TableColumn("Requests", value: \.runningRequests) { group in
                            Text("\(group.activeRequests ?? 0) running, \(group.queuedRequests ?? 0) queued").foregroundStyle(Theme.textSecondary)
                        }
                        .width(min: 90, ideal: 130)
                        TableColumn("Since Start", value: \.requestsSinceStart) { group in
                            Text("\((group.totalRequests ?? 0).formatted()) requests, \(SQLServerAdminText.milliseconds(Double(group.totalCPUMilliseconds ?? 0))) CPU")
                                .foregroundStyle(Theme.textSecondary).lineLimit(1)
                        }
                    }
                    .font(.db(12))
                    .frame(minHeight: 110, idealHeight: 160)
                    if let definition = state.classifierDefinition {
                        RelationalSQLPreview(text: definition, syntax: model.connection.dialect ?? SQLServerDialect(server: nil), fontSize: 11.5)
                            .frame(minHeight: 80, idealHeight: 140)
                    }
                }
                if !state.isEditionSupported {
                    Divider()
                    Label("This edition doesn’t run Resource Governor; these are its defaults.", systemImage: "info.circle")
                        .font(.db(11.5)).foregroundStyle(Theme.textSecondary).padding(8)
                }
            }
        }
    }

    // MARK: Always On

    @ViewBuilder private var alwaysOn: some View {
        if let state = model.alwaysOn {
            if !state.isHadrEnabled {
                SQLServerUnavailableView(symbol: "point.3.connected.trianglepath.dotted", title: "Always On Is Off",
                                         reason: "This server doesn’t have Always On availability groups turned on.")
            } else if state.groups.isEmpty {
                SQLServerUnavailableView(symbol: "point.3.connected.trianglepath.dotted", title: "No Availability Groups",
                                         reason: "Always On is on, but this server is in no availability group.")
            } else {
                HSplitView {
                    List(state.groups, selection: $model.selectedGroup) { group in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(group.name).font(.db(12.5, .medium))
                            Text([group.primaryReplica.map { "Primary: \($0)" }, group.synchronizationHealth].compactMap { $0 }.joined(separator: " · "))
                                .font(.db(10.5)).foregroundStyle(health(group.synchronizationHealth))
                        }
                        .tag(group.id)
                    }
                    .listStyle(.inset)
                    .frame(minWidth: 180, idealWidth: 220, maxWidth: 300)
                    if let group = model.group { groupDetail(group) } else { EmptyStateView(symbol: "point.3.connected.trianglepath.dotted", title: "Choose a Group") }
                }
            }
        }
    }

    private func health(_ text: String?) -> Color {
        switch text?.uppercased() {
        case "HEALTHY"?: Theme.success
        case "PARTIALLY_HEALTHY"?: Theme.warning
        case "NOT_HEALTHY"?: Theme.danger
        default: Theme.textSecondary
        }
    }

    private func groupDetail(_ group: SQLServerAvailabilityGroup) -> some View {
        VStack(spacing: 0) {
            RelationalToolFilterBar {
                Text(group.name).font(.db(12.5, .semibold))
                if let cluster = group.clusterType { Text("Cluster: \(cluster.lowercased())").foregroundStyle(Theme.textSecondary) }
                if !group.listeners.isEmpty {
                    Text("Listeners: " + group.listeners.map { "\($0.name)\($0.port.map { ":\($0)" } ?? "")" }.joined(separator: ", ")).foregroundStyle(Theme.textSecondary)
                }
                Spacer()
            }
            Divider()
            VSplitView {
                Table(group.replicas.sorted(using: model.replicaOrder), sortOrder: $model.replicaOrder) {
                    TableColumn("Replica", value: \.server) { replica in
                        HStack(spacing: 4) {
                            Text(replica.server).font(.db(12, .medium))
                            if replica.isLocal { RelationalBadge(text: "This server") }
                        }
                    }
                    .width(min: 100, ideal: 150)
                    TableColumn("Role", value: \.roleText) { replica in Text(replica.role?.capitalized ?? "").foregroundStyle(Theme.textSecondary) }.width(min: 60, ideal: 80)
                    TableColumn("Mode", value: \.modeText) { replica in Text(replica.availabilityMode.replacingOccurrences(of: "_", with: " ").lowercased()) }.width(min: 90, ideal: 130)
                    TableColumn("Failover", value: \.failoverText) { replica in Text(replica.failoverMode.lowercased()).foregroundStyle(Theme.textSecondary) }.width(min: 60, ideal: 80)
                    TableColumn("Health", value: \.healthText) { replica in
                        Text(replica.synchronizationHealth?.replacingOccurrences(of: "_", with: " ").lowercased() ?? "")
                            .foregroundStyle(health(replica.synchronizationHealth))
                    }
                    .width(min: 60, ideal: 100)
                    TableColumn("Connected", value: \.connectedText) { replica in Text(replica.connectedState?.lowercased() ?? "").foregroundStyle(Theme.textSecondary) }
                        .width(min: 60, ideal: 90)
                    TableColumn("Last Error", value: \.lastErrorText) { replica in
                        Text(replica.lastConnectErrorDescription ?? "").foregroundStyle(Theme.danger).lineLimit(1).help(replica.lastConnectErrorDescription ?? "")
                    }
                }
                .font(.db(12))
                .frame(minHeight: 100, idealHeight: 150)
                Table(group.databases.sorted(using: model.groupDatabaseOrder), sortOrder: $model.groupDatabaseOrder) {
                    TableColumn("Database", value: \.database) { database in Text(database.database).font(.db(12, .medium)) }.width(min: 80, ideal: 120)
                    TableColumn("Replica", value: \.replica) { database in Text(database.replica).foregroundStyle(Theme.textSecondary) }.width(min: 80, ideal: 120)
                    TableColumn("State", value: \.stateText) { database in
                        Text((database.isSuspended ? "suspended" : database.synchronizationState?.lowercased()) ?? "")
                            .foregroundStyle(database.isSuspended ? Theme.warning : health(database.synchronizationHealth))
                            .help(database.suspendReason ?? "")
                    }
                    .width(min: 70, ideal: 110)
                    TableColumn("Send Queue", value: \.sendQueueOrNone) { database in Text(database.logSendQueueKB.map(SQLServerAdminText.kilobytes) ?? "").monospacedDigit() }
                        .width(min: 60, ideal: 90)
                    TableColumn("Redo Queue", value: \.redoQueueOrNone) { database in Text(database.redoQueueKB.map(SQLServerAdminText.kilobytes) ?? "").monospacedDigit() }
                        .width(min: 60, ideal: 90)
                    TableColumn("Lag", value: \.lagOrNone) { database in Text(database.secondaryLagSeconds.map { "\($0) s" } ?? "").monospacedDigit() }
                        .width(min: 40, ideal: 60)
                    TableColumn("Could Lose", value: \.couldLoseOrNone) { database in
                        Text(database.estimatedDataLossSeconds.map { SQLServerAdminText.duration(seconds: $0) } ?? "").monospacedDigit()
                            .help("Estimated data loss if it failed over now")
                    }
                    .width(min: 50, ideal: 80)
                    TableColumn("Recovery", value: \.recoveryOrNone) { database in
                        Text(database.estimatedRecoverySeconds.map { SQLServerAdminText.duration(seconds: $0) } ?? "").monospacedDigit()
                            .help("Estimated time to catch up on its redo queue")
                    }
                    .width(min: 50, ideal: 80)
                }
                .font(.db(12))
                .frame(minHeight: 100, idealHeight: 180)
            }
        }
    }

    // MARK: Linked servers

    private var linkedServers: some View {
        VStack(spacing: 0) {
            Table(model.linkedServers.sorted(using: model.linkedServerOrder), selection: $model.selectedServer, sortOrder: $model.linkedServerOrder) {
                TableColumn("Linked Server", value: \.name) { linked in Text(linked.name).font(.db(12, .medium)) }.width(min: 100, ideal: 150)
                TableColumn("Product", value: \.product) { linked in Text(linked.product).foregroundStyle(Theme.textSecondary) }.width(min: 60, ideal: 100)
                TableColumn("Provider", value: \.provider) { linked in Text(linked.provider).font(.code(11)).foregroundStyle(Theme.textSecondary) }.width(min: 60, ideal: 100)
                TableColumn("Data Source", value: \.dataSourceText) { linked in Text(linked.dataSource ?? "").font(.code(11)).lineLimit(1) }.width(min: 80, ideal: 140)
                TableColumn("Catalog", value: \.catalogText) { linked in Text(linked.catalog ?? "").foregroundStyle(Theme.textSecondary) }.width(min: 50, ideal: 80)
                TableColumn("Allows", value: \.allowsText) { linked in
                    Text([linked.allowsDataAccess ? "data access" : nil, linked.allowsRPCOut ? "RPC out" : nil].compactMap { $0 }.joined(separator: ", "))
                        .foregroundStyle(Theme.textSecondary)
                }
                .width(min: 70, ideal: 120)
                TableColumn("Test") { linked in testResult(linked) }
            }
            .font(.db(12))
            .contextMenu(forSelectionType: Int.self) { ids in
                if let linked = model.linkedServers.first(where: { ids.contains($0.id) }) {
                    Button("Test Connection") { model.test(linked) }
                }
            }
            .overlay {
                if model.linkedServers.isEmpty {
                    EmptyStateView(symbol: "link", title: "No Linked Servers", message: "This server reaches no other servers through linked servers.")
                }
            }
            Divider()
            if let linked = model.linkedServer {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("\(linked.name)’s logins").font(.db(12, .semibold))
                        Text("Times out after \(linked.connectTimeoutSeconds == 0 ? "the server’s default" : "\(linked.connectTimeoutSeconds) s") to connect")
                            .font(.db(11)).foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Button("Test Connection") { model.test(linked) }.disabled(model.testing.contains(linked.name))
                    }
                    if linked.logins.isEmpty {
                        Text("No login mappings: every login connects as itself.").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    } else {
                        ForEach(linked.logins) { login in
                            Text("\(login.localLogin ?? "Every login") → " + (login.usesSelfCredential ? "itself" : login.remoteUser.map { "the remote login \($0)" } ?? "no login"))
                                .font(.db(11.5))
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.bar)
            }
        }
    }

    @ViewBuilder private func testResult(_ linked: SQLServerLinkedServer) -> some View {
        if model.testing.contains(linked.name) {
            ProgressView().controlSize(.small)
        } else if let test = model.tests[linked.name] {
            Label(test.succeeded ? "Answered" : test.message, systemImage: test.succeeded ? "checkmark.circle.fill" : "xmark.octagon.fill")
                .foregroundStyle(test.succeeded ? Theme.success : Theme.danger).lineLimit(1).help(test.message)
        } else {
            Button("Test") { model.test(linked) }.controlSize(.small)
        }
    }
}

// MARK: What the columns sort by

/// What the lists' columns show, which a click on their header sorts by, blanks first; Importance sorts from low to
/// high. A linked server's Test column holds a button, and doesn't sort.
fileprivate extension SQLServerResourcePool {
    var cpuText: String { "\(minimumCPUPercent)–\(maximumCPUPercent)%" + (capCPUPercent < 100 ? ", cap \(capCPUPercent)%" : "") }
    var memoryText: String { "\(minimumMemoryPercent)–\(maximumMemoryPercent)%" }
    var iopsText: String { maximumIOPSPerVolume > 0 ? "\(minimumIOPSPerVolume)–\(maximumIOPSPerVolume)" : "No limit" }
    var cpuUsedOrNone: Int64 { totalCPUMilliseconds ?? -1 }
    var memoryUsedOrNone: Int64 { usedMemoryKB ?? -1 }
    var grantsOrNone: Int { activeMemoryGrants ?? -1 }
}

fileprivate extension SQLServerWorkloadGroup {
    var poolText: String { pool ?? "" }
    var importanceRank: Int { ["LOW": 0, "MEDIUM": 1, "HIGH": 2][importance.uppercased()] ?? 1 }
    var runningRequests: Int { activeRequests ?? 0 }
    var requestsSinceStart: Int64 { totalRequests ?? 0 }
}

fileprivate extension SQLServerAvailabilityReplica {
    var roleText: String { role?.capitalized ?? "" }
    var modeText: String { availabilityMode.replacingOccurrences(of: "_", with: " ").lowercased() }
    var failoverText: String { failoverMode.lowercased() }
    var healthText: String { synchronizationHealth?.replacingOccurrences(of: "_", with: " ").lowercased() ?? "" }
    var connectedText: String { connectedState?.lowercased() ?? "" }
    var lastErrorText: String { lastConnectErrorDescription ?? "" }
}

fileprivate extension SQLServerAvailabilityDatabase {
    var stateText: String { (isSuspended ? "suspended" : synchronizationState?.lowercased()) ?? "" }
    var sendQueueOrNone: Int64 { logSendQueueKB ?? -1 }
    var redoQueueOrNone: Int64 { redoQueueKB ?? -1 }
    var lagOrNone: Int64 { secondaryLagSeconds ?? -1 }
    var couldLoseOrNone: Double { estimatedDataLossSeconds ?? -1 }
    var recoveryOrNone: Double { estimatedRecoverySeconds ?? -1 }
}

fileprivate extension SQLServerLinkedServer {
    var dataSourceText: String { dataSource ?? "" }
    var catalogText: String { catalog ?? "" }
    var allowsText: String { [allowsDataAccess ? "data access" : nil, allowsRPCOut ? "RPC out" : nil].compactMap { $0 }.joined(separator: ", ") }
}
