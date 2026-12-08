import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// A table's Global Table tab: whether it's a table of one region or a global table, and of which version. A global
/// table of version 2019.11.21 lists its replicas with their status and their own settings (read capacity or on-demand
/// maximum reads, table class, KMS key, indexes' reads), its consistency and witness; replicas are added, changed and
/// deleted here (UpdateTable ReplicaUpdates), and the tab follows each change until DynamoDB says ACTIVE. A strong
/// consistency (MRSC) table says what it allows; a legacy (2017.11.29) one shows its replicas and explains how to
/// update it, changing nothing.
@Observable
final class DynamoDBReplicasModel: DynamoDBTabModel {
    let connection: DynamoDBOpenConnection
    let table: String
    @ObservationIgnored weak var hostWindow: NSWindow?
    let reading = DynamoDBOpsReading()
    private(set) var opsTable: DynamoDBOpsTable?
    private(set) var shape: DynamoDBGlobalTableShape?
    /// Why the shape is a guess, when it is.
    private(set) var shapeNote: String?
    var selection: Set<String> = []
    var notice: (text: String, isError: Bool)?
    /// Following a change until the table settles.
    private(set) var isWatching = false
    @ObservationIgnored private var watch: Task<Void, Never>?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var hasLoaded = false

    init(connection: DynamoDBOpenConnection, table: String) {
        self.connection = connection
        self.table = table
    }

    var tabTitle: String { DynamoDBOpsTool.replicas.title }
    var tabSymbol: String { DynamoDBOpsTool.replicas.symbol }
    var tableName: String? { table }

    func makeView(app: AppModel) -> AnyView { AnyView(DynamoDBReplicasView(model: self)) }

    func appeared() {
        guard !hasLoaded else { return }
        hasLoaded = true
        refresh()
    }

    func close() {
        watch?.cancel()
        task?.cancel()
    }

    func refresh() {
        task?.cancel()
        task = Task { await read() }
    }

    /// The table's description, and what kind of table it is (DescribeGlobalTable for one that isn't global by its
    /// description). Keeps following while something changes.
    func read() async {
        let table = table
        guard let found = await reading.read(on: connection, { client -> (DynamoDBOpsTable, DynamoDBGlobalTableShape, String?) in
            let description = DynamoDBOpsTable(try await client.send(DynamoDBDescribeTableRequest(tableName: table)),
                                               connectionRegion: client.profile.effectiveRegion)
            let shape = try await DynamoDBGlobalTables.shape(of: description, client: client)
            return (description, shape.shape, shape.note)
        }) else { return }
        guard !Task.isCancelled else { return }
        opsTable = found.0
        shape = found.1
        shapeNote = found.2
        selection = selection.intersection(Set(replicas.map(\.regionName)))
        if !found.0.isSettled { follow() }
    }

    /// Reads the table every few seconds until it and its replicas are ACTIVE.
    func follow() {
        guard watch == nil, let client = connection.session?.client else { return }
        isWatching = true
        let table = table
        watch = Task { [weak self] in
            do {
                let settled = try await DynamoDBGlobalTables.waitUntilSettled(table, client: client) { [weak self] described in
                    await MainActor.run { self?.opsTable = described }
                }
                guard let self else { return }
                opsTable = settled
                if case .legacy? = shape {} else {
                    shape = settled.globalTable.isGlobal ? .current(settled.globalTable) : .regional
                }
                if let failed = settled.globalTable.replicas.first(where: { $0.status == "CREATION_FAILED" }) {
                    notice = ("The replica in \(failed.regionName) failed. " + (failed.trouble ?? ""), true)
                }
            } catch is CancellationError {
            } catch {
                guard let self else { return }
                if !connection.noteFailure(error) { reading.fail(DynamoDBOpenConnection.message(error)) }
            }
            // The explorer's Replicas row follows the table as it now is.
            if let connection = self?.connection { await connection.describe(table) }
            self?.isWatching = false
            self?.watch = nil
        }
    }

    // MARK: What it shows

    /// The replicas, the connection's region first: a current global table's (its own region among them), a legacy one's
    /// replication group, or none.
    var replicas: [DynamoDBReplica] {
        switch shape {
        case .current(let facts)?:
            return facts.replicasWithOwn(region: opsTable?.region ?? connection.profile.effectiveRegion, status: opsTable?.status ?? "ACTIVE")
        case .legacy(let legacy)?:
            return legacy.replicationGroup
        case .regional?, nil:
            return []
        }
    }

    var selected: DynamoDBReplica? {
        guard selection.count == 1, let region = selection.first else { return nil }
        return replicas.first { $0.regionName == region }
    }

    /// What the table is, in a sentence.
    var summary: String {
        switch shape {
        case nil: return ""
        case .regional?:
            return "“\(table)” is a table of one region, \(opsTable?.region ?? connection.profile.effectiveRegion). Adding a replica makes it a global table "
                + "(version 2019.11.21) with eventual consistency."
        case .current(let facts)?:
            let consistency = (facts.consistency ?? .eventual).title.lowercased()
            let accounts = facts.isMultiAccount ? ", with replicas in several accounts" : ""
            return "A global table of version \(facts.version ?? DynamoDBGlobalTables.currentVersion) with \(consistency)\(accounts), in "
                + DynamoDBOpsText.count(replicas.count, "region") + "."
        case .legacy?:
            return DynamoDBGlobalTables.legacyExplanation
        }
    }

    /// Things to know before adding a replica, from the table's settings.
    var hints: [String] {
        guard let opsTable, opsTable.globalTable.consistency != .strong else { return [] }
        if case .legacy? = shape { return [] }
        var hints: [String] = []
        if opsTable.isProvisioned {
            hints.append("The table’s capacity is provisioned: DynamoDB needs auto scaling on its write capacity (or on-demand capacity) "
                + "before it adds a replica, and keeps every replica’s write capacity the same.")
        }
        if let stream = opsTable.stream, stream.isEnabled, stream.viewType != "NEW_AND_OLD_IMAGES" {
            hints.append("The table’s stream keeps \(DynamoDBOpsStream.words(stream.viewType)). Global tables with eventual consistency "
                + "replicate through a stream of new and old images, so DynamoDB may refuse a replica until the stream keeps both.")
        }
        return hints
    }

    var addRefusal: String? {
        guard let opsTable, let shape else { return "The table isn’t read yet." }
        return DynamoDBGlobalTables.addRefusal(opsTable, shape: shape, profile: connection.profile)
    }

    func deleteRefusal(_ region: String?) -> String? {
        guard let region else { return "Select a replica." }
        guard let opsTable, let shape else { return "The table isn’t read yet." }
        return DynamoDBGlobalTables.deleteRefusal(opsTable, region: region, shape: shape, profile: connection.profile)
    }

    func updateRefusal(_ region: String?) -> String? {
        guard let region else { return "Select a replica." }
        guard let opsTable, let shape else { return "The table isn’t read yet." }
        return DynamoDBGlobalTables.updateRefusal(opsTable, region: region, shape: shape, profile: connection.profile)
    }

    // MARK: Changes

    func addReplica() {
        guard addRefusal == nil, let opsTable else { return }
        let form = DynamoDBReplicaForm(table: opsTable, change: .add)
        DynamoDBReplicaSheet.present(form, model: self)
    }

    func changeReplica(_ region: String) {
        guard updateRefusal(region) == nil, let opsTable, let replica = replicas.first(where: { $0.regionName == region }) else { return }
        let form = DynamoDBReplicaForm(table: opsTable, change: .change(replica))
        DynamoDBReplicaSheet.present(form, model: self)
    }

    /// Delete Replica…: asked first (always: the replica's items in its region go with it), then sent and followed.
    func deleteReplica(_ region: String) {
        guard deleteRefusal(region) == nil else { return }
        Task {
            guard await ask("Delete the replica in \(region)?", "DynamoDB deletes “\(table)” in \(DynamoDBOpsText.region(region)) with every item it "
                + "holds there. The other replicas keep theirs.", action: "Delete Replica", destructive: true, over: hostWindow) else { return }
            await send(DynamoDBReplicaUpdatesRequest(tableName: table, changes: [.delete(region: region)]), done: "Deleting the replica in \(region).")
        }
    }

    /// Sends a replica change, then follows the table until it settles. Nil when it went; AWS's words when it didn't.
    @discardableResult
    func send(_ request: DynamoDBReplicaUpdatesRequest, done: String) async -> String? {
        guard let client = connection.session?.client else { return "“\(connection.name)” isn’t connected." }
        do {
            let description = try await client.send(request)
            opsTable = DynamoDBOpsTable(description, connectionRegion: client.profile.effectiveRegion)
            if let opsTable, opsTable.globalTable.isGlobal { shape = .current(opsTable.globalTable) }
            notice = (done, false)
            watch?.cancel()
            watch = nil
            follow()
            connection.treeChanged()
            return nil
        } catch {
            if connection.noteFailure(error) { return DynamoDBOpenConnection.message(error) }
            return DynamoDBOpenConnection.message(error)
        }
    }
}

extension DynamoDBReplica {
    var readOverrideText: String {
        if let units = readCapacityOverride { return "\(units.formatted()) units" }
        if let units = maxReadRequestUnitsOverride { return "\(units.formatted()) max per s" }
        return "Table’s"
    }

    var tableClassText: String {
        switch tableClass {
        case "STANDARD_INFREQUENT_ACCESS": "Standard-IA"
        case "STANDARD": "Standard"
        default: "Table’s"
        }
    }

    var kmsText: String {
        kmsKeyID.map { $0.components(separatedBy: "/").last ?? $0 } ?? "Table’s"
    }

    var indexText: String {
        let set = indexes.filter { $0.readCapacityUnits != nil || $0.maxReadRequestUnits != nil }
        return set.isEmpty ? "" : DynamoDBOpsText.count(set.count, "index", "indexes")
    }
}

struct DynamoDBReplicasView: View {
    @Bindable var model: DynamoDBReplicasModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: model.connection, item: (symbol: "tablecells", name: model.table), tool: DynamoDBOpsTool.replicas.title) {
                EmptyView()
            }
            Divider()
            bar
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            if let problem = model.reading.problem {
                DynamoDBOpsProblemBar(text: problem) { model.refresh() }
                Divider()
            }
            facts
            Divider()
            list
            Divider()
            RelationalStatusBar {
                if model.reading.isReading || model.isWatching { ProgressView().controlSize(.small) }
                Text(model.isWatching ? "Following the change until DynamoDB says ACTIVE…" : DynamoDBOpsText.count(model.replicas.count, "replica"))
                Spacer()
            }
        }
        .background(Theme.surface)
        .onAppear { model.appeared() }
    }

    private var bar: some View {
        RelationalToolFilterBar {
            BarButton(title: "Add Replica…", symbol: "plus", help: model.addRefusal ?? "Add a replica in another region", isDisabled: model.addRefusal != nil) {
                model.addReplica()
            }
            BarButton(title: "Change…", symbol: "slider.horizontal.3", help: model.updateRefusal(model.selected?.regionName) ?? "Change the replica’s own settings",
                      isDisabled: model.updateRefusal(model.selected?.regionName) != nil) {
                if let region = model.selected?.regionName { model.changeReplica(region) }
            }
            BarButton(title: "Delete…", symbol: "trash", help: model.deleteRefusal(model.selected?.regionName) ?? "Delete the replica and its items in its region",
                      isDisabled: model.deleteRefusal(model.selected?.regionName) != nil) {
                if let region = model.selected?.regionName { model.deleteReplica(region) }
            }
            Spacer(minLength: 0)
            BarButton(symbol: "arrow.clockwise", help: "Read the table again") { model.refresh() }
        }
    }

    @ViewBuilder
    private var facts: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !model.summary.isEmpty {
                Label(model.summary, systemImage: shapeSymbol)
                    .font(.db(12))
                    .foregroundStyle(Theme.textPrimary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if case .current(let facts)? = model.shape, facts.consistency == .strong {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Multi-Region strong consistency").font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
                    ForEach(DynamoDBGlobalTables.strongConsistencyLimits, id: \.self) { limit in
                        Label(limit, systemImage: "checkmark.shield").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(facts.witnesses, id: \.regionName) { witness in
                        Label("Witness in \(DynamoDBOpsText.region(witness.regionName)): \(witness.status.lowercased())", systemImage: "eye")
                            .font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    }
                }
            }
            if let note = model.shapeNote {
                Label(note, systemImage: "questionmark.circle").font(.db(11.5)).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(model.hints, id: \.self) { hint in
                Label(hint, systemImage: "info.circle").font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.bar)
    }

    private var shapeSymbol: String {
        switch model.shape {
        case .current?: "globe"
        case .legacy?: "exclamationmark.triangle"
        case .regional?, nil: "mappin.and.ellipse"
        }
    }

    private var list: some View {
        Table(model.replicas, selection: $model.selection) {
            TableColumn("Region") { replica in
                HStack(spacing: 4) {
                    Text(DynamoDBOpsText.region(replica.regionName)).lineLimit(1)
                    if replica.regionName == model.opsTable?.region {
                        RelationalBadge(text: "This Connection", symbol: "link").help("The region this connection reaches")
                    }
                }
            }
            .width(min: 160, ideal: 240)
            TableColumn("Status") { replica in
                Label(replica.statusWords, systemImage: replica.trouble != nil ? "exclamationmark.triangle.fill" : replica.isChanging ? "clock" : "checkmark.circle")
                    .foregroundStyle(replica.trouble != nil ? Theme.warning : replica.isChanging ? Theme.textSecondary : Theme.success)
                    .help(replica.trouble ?? replica.statusWords)
            }
            .width(min: 90, ideal: 130)
            TableColumn("Reads") { replica in Text(replica.readOverrideText).foregroundStyle(Theme.textSecondary) }
                .width(min: 70, ideal: 110)
            TableColumn("Table Class") { replica in Text(replica.tableClassText).foregroundStyle(Theme.textSecondary) }
                .width(min: 60, ideal: 90)
            TableColumn("KMS Key") { replica in Text(replica.kmsText).font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1).help(replica.kmsKeyID ?? "") }
                .width(min: 60, ideal: 120)
            TableColumn("Index Reads") { replica in Text(replica.indexText).foregroundStyle(Theme.textSecondary) }
                .width(min: 60, ideal: 90)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: String.self) { regions in
            if let region = regions.first, regions.count == 1 {
                Button("Change Replica…") { model.changeReplica(region) }.disabled(model.updateRefusal(region) != nil)
                Button("Delete Replica…") { model.deleteReplica(region) }.disabled(model.deleteRefusal(region) != nil)
                Divider()
                Button("Copy Region") { DynamoDBOpsText.copy(region) }
            }
        } primaryAction: { regions in
            if let region = regions.first, model.updateRefusal(region) == nil { model.changeReplica(region) }
        }
        .overlay {
            if model.replicas.isEmpty {
                if !model.reading.hasFinished {
                    ProgressView().controlSize(.small)
                } else if case .regional? = model.shape {
                    EmptyStateView(symbol: "globe", title: "No Replicas", message: "The table is in one region.",
                                   buttonTitle: model.addRefusal == nil ? "Add Replica…" : nil) { model.addReplica() }
                }
            }
        }
    }
}

// MARK: The replica sheet

/// Add Replica… and Change Replica…: the region (when adding), and the settings a replica may have of its own.
@Observable
final class DynamoDBReplicaForm {
    enum Change {
        case add
        case change(DynamoDBReplica)
    }

    let table: DynamoDBOpsTable
    let change: Change
    let regions: [AWSRegion]
    var region: String
    /// Read capacity units (provisioned) or maximum reads per second (on-demand); empty for the table's.
    var reads: String
    /// "" for the table's.
    var tableClass: String
    var kmsKey: String
    var indexReads: [String: String]
    var problem: String?
    var isSending = false

    init(table: DynamoDBOpsTable, change: Change) {
        self.table = table
        self.change = change
        regions = DynamoDBGlobalTables.regions(forReplicaOf: table)
        switch change {
        case .add:
            region = regions.first(where: { $0.code.hasPrefix(String(table.region.prefix(3))) })?.code ?? regions.first?.code ?? ""
            reads = ""
            tableClass = ""
            kmsKey = ""
            indexReads = [:]
        case .change(let replica):
            region = replica.regionName
            reads = (replica.readCapacityOverride ?? replica.maxReadRequestUnitsOverride).map(String.init) ?? ""
            tableClass = replica.tableClass ?? ""
            kmsKey = replica.kmsKeyID ?? ""
            indexReads = Dictionary(uniqueKeysWithValues: replica.indexes.compactMap { index in
                (index.readCapacityUnits ?? index.maxReadRequestUnits).map { (index.indexName, String($0)) }
            })
        }
    }

    var isAdding: Bool { if case .add = change { true } else { false } }

    var readsLabel: String { table.isProvisioned ? "Read capacity units" : "Maximum reads per second" }

    /// The settings as typed, or why they can't be sent.
    var settings: Result<DynamoDBReplicaSettings, DynamoDBReplicaFormProblem> {
        guard !region.isEmpty else { return .failure(.init(text: "Choose a region.")) }
        func number(_ text: String, _ what: String) -> Result<Int?, DynamoDBReplicaFormProblem> {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { return .success(nil) }
            guard let value = Int(trimmed), value >= 1 else { return .failure(.init(text: "\(what) must be a whole number of at least 1.")) }
            return .success(value)
        }
        let read: Int?
        switch number(reads, readsLabel) {
        case .success(let value): read = value
        case .failure(let problem): return .failure(problem)
        }
        var indexes: [DynamoDBReplicaIndexSettings] = []
        for name in table.globalIndexNames {
            switch number(indexReads[name] ?? "", "\(name)’s reads") {
            case .success(let value?):
                indexes.append(table.isProvisioned ? DynamoDBReplicaIndexSettings(indexName: name, readCapacityUnits: value)
                    : DynamoDBReplicaIndexSettings(indexName: name, maxReadRequestUnits: value))
            case .success(nil): break
            case .failure(let problem): return .failure(problem)
            }
        }
        let key = kmsKey.trimmingCharacters(in: .whitespaces)
        return .success(DynamoDBReplicaSettings(regionName: region, kmsMasterKeyID: key.isEmpty ? nil : key,
                                                readCapacityUnits: table.isProvisioned ? read : nil, maxReadRequestUnits: table.isProvisioned ? nil : read,
                                                tableClass: tableClass.isEmpty ? nil : tableClass, indexes: indexes))
    }

    var request: DynamoDBReplicaUpdatesRequest? {
        guard case .success(let settings) = settings else { return nil }
        return DynamoDBReplicaUpdatesRequest(tableName: table.name, changes: [isAdding ? .create(settings) : .update(settings)])
    }
}

struct DynamoDBReplicaFormProblem: Error {
    let text: String
}

enum DynamoDBReplicaSheet {
    static func present(_ form: DynamoDBReplicaForm, model: DynamoDBReplicasModel) {
        RelationalSheet.present(form.isAdding ? "Add Replica" : "Change Replica", over: model.hostWindow) { closer in
            DynamoDBReplicaSheetView(form: form, cancel: { closer.close() }) {
                guard let request = form.request else { return }
                form.isSending = true
                form.problem = nil
                Task {
                    let region = form.region
                    let failure = await model.send(request, done: form.isAdding ? "Adding a replica in \(region): DynamoDB copies the table’s items there first."
                        : "Changing the replica in \(region).")
                    form.isSending = false
                    if let failure { form.problem = failure } else { closer.close() }
                }
            }
        }
    }
}

struct DynamoDBReplicaSheetView: View {
    @Bindable var form: DynamoDBReplicaForm
    let cancel: () -> Void
    let save: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(form.isAdding ? "Add a replica of “\(form.table.name)”" : "Change the replica in \(form.region)")
                .font(.db(15, .bold))
            Text(form.isAdding ? "DynamoDB makes the table in the region, copies its items there, and keeps every replica in step. Settings left "
                + "empty are the table’s." : "Settings left empty are the table’s.")
                .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                if form.isAdding {
                    GridRow {
                        Text("Region").gridColumnAlignment(.trailing)
                        Picker("Region", selection: $form.region) {
                            ForEach(form.regions) { region in Text("\(region.name) · \(region.code)").tag(region.code) }
                        }
                        .labelsHidden()
                        .frame(width: 300)
                    }
                }
                GridRow {
                    Text(form.readsLabel)
                    TextField("Table’s", text: $form.reads).textFieldStyle(.roundedBorder).frame(width: 120)
                }
                GridRow {
                    Text("Table class")
                    Picker("Table class", selection: $form.tableClass) {
                        Text("Table’s").tag("")
                        Text("Standard").tag("STANDARD")
                        Text("Standard-IA").tag("STANDARD_INFREQUENT_ACCESS")
                    }
                    .labelsHidden()
                    .frame(width: 160)
                }
                GridRow {
                    Text("KMS key")
                    TextField("Table’s kind of key", text: $form.kmsKey).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 300)
                        .help("A key in the replica’s region (key ID, ARN or alias), when the table uses a customer managed key")
                }
                ForEach(form.table.globalIndexNames, id: \.self) { index in
                    GridRow {
                        Text("Index \(index) reads")
                        TextField("Table’s", text: Binding(get: { form.indexReads[index] ?? "" }, set: { form.indexReads[index] = $0 }))
                            .textFieldStyle(.roundedBorder).frame(width: 120)
                    }
                }
            }
            .font(.db(12))
            Text("Write capacity is the same in every replica: it’s the table’s.")
                .font(.db(11)).foregroundStyle(Theme.textTertiary)
            if let problem = form.problem ?? settingsProblem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").font(.db(12)).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                if form.isSending { ProgressView().controlSize(.small) }
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button(form.isAdding ? "Add Replica" : "Change Replica", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(form.request == nil || form.isSending)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private var settingsProblem: String? {
        if case .failure(let problem) = form.settings { return problem.text }
        return nil
    }
}
