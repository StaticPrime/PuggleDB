import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Datashares tab of a Redshift connection: the datashares this namespace shares (outbound) and those other
/// namespaces share with it (inbound), from SVV_DATASHARES, with this namespace's GUID (`current_namespace`), which
/// producers grant datashares to. The selected datashare shows what it shares (SVV_DATASHARE_OBJECTS) and, for an
/// outbound one, who it's granted to (SVV_DATASHARE_CONSUMERS).
///
/// It reads when it opens, when a datashare is first selected and when Refresh is clicked, and never on its own: on
/// Serverless every query is billed. What Redshift warns about while reading or changing shows until it's dismissed,
/// since a datashare's problems come as warnings rather than errors.
///
/// Every change shows its SQL first, saying what each statement shares and with whom: New Datashare…, Add Objects…,
/// Remove…, new objects in a schema, public access, Grant Usage…, Revoke…, Drop Datashare…, and for an inbound one
/// Create Database… and Grant Usage on its database.
@Observable
final class RedshiftDatasharesModel: RelationalTabModel {
    static let identity = "redshift:datashares"

    /// What a datashare's selection shows, as last read.
    struct Details {
        var objects: [RedshiftDatashareObjectInfo]
        var consumers: [RedshiftDatashareConsumerInfo]
        var warnings: [String]
    }

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    let reading = RedshiftSharingReading()
    /// This namespace's GUID; "" until it's read.
    private(set) var namespace = ""
    private(set) var shares: [RedshiftDatashareInfo] = []
    /// The selected datashare's objects and consumers, as last read.
    private(set) var objects: [RedshiftDatashareObjectInfo] = []
    private(set) var consumers: [RedshiftDatashareConsumerInfo] = []
    private(set) var isReadingDetails = false
    private(set) var detailsProblem: String?
    /// What Redshift warned about, shown until dismissed: a change's warnings, then the last reads'.
    private(set) var warnings: [String] = []
    /// What the last change did, shown until dismissed.
    var notice: String?
    var search = ""
    var selection: Set<String> = [] { didSet { if selection != oldValue { showSelected() } } }
    var objectSelection: Set<String> = []
    var consumerSelection: Set<String> = []
    /// The datashare to select once the list has been read, by its id (the explorer's double-click).
    @ObservationIgnored var selectOnRead: String?
    @ObservationIgnored private var details: [String: Details] = [:]
    @ObservationIgnored private var detailsTask: Task<Void, Never>?
    @ObservationIgnored private var started = false
    /// What changes warned about, kept through the reads that follow them until dismissed.
    @ObservationIgnored private var changeWarnings: [String] = []

    init(connection: RelationalOpenConnection) {
        self.connection = connection
    }

    var tabArea: RelationalTabArea { .tool }
    var tabTitle: String { "Datashares" }
    var tabSymbol: String { "shared.with.you" }
    var tabIdentity: String? { Self.identity }

    func makeView(app: AppModel) -> AnyView { AnyView(RedshiftDatasharesView(model: self)) }

    /// The first time the tab shows: one read.
    func start() {
        guard !started else { return }
        started = true
        refresh()
    }

    func close() {
        detailsTask?.cancel()
    }

    func refresh() {
        Task { await read() }
    }

    /// The database the reads run in: the connection's own.
    private var database: String { connection.redshiftSession?.defaultDatabase ?? connection.redshiftProfile?.effectiveDatabase ?? "" }

    /// One refresh: this namespace and the datashares, then the selected datashare's objects and consumers.
    func read() async {
        let database = database
        guard let found = await reading.read(on: connection, { session -> (String, RedshiftSharingRead<[RedshiftDatashareInfo]>) in
            let catalog = RedshiftSharingCatalog(session: session, database: database, dialect: Self.dialect(of: session))
            let namespace = try await catalog.namespace()
            return (namespace, try await catalog.datashares())
        }) else { return }
        let (namespace, list) = found
        self.namespace = namespace
        shares = list.value
        details = [:]
        warnings = changeWarnings + list.warnings.filter { !changeWarnings.contains($0) }
        // The selection kept, or the datashare asked for; each shown once, so nothing is read twice.
        let ids = Set(shares.map(\.id))
        var wanted = selection.intersection(ids)
        if let pick = selectOnRead, ids.contains(pick) {
            selectOnRead = nil
            wanted = [pick]
        }
        if wanted != selection {
            selection = wanted
        } else {
            showSelected()
        }
    }

    /// Selects a datashare by its id: now when it's listed, else once the list is read (again, when it was read before
    /// without it).
    func select(_ shareID: String) {
        if shares.contains(where: { $0.id == shareID }) {
            selection = [shareID]
            return
        }
        selectOnRead = shareID
        if reading.hasFinished, !reading.isReading { refresh() }
    }

    /// The session's Redshift dialect, which knows whether names keep their case.
    nonisolated static func dialect(of session: any RedshiftSession) -> RedshiftDialect {
        session.dialect as? RedshiftDialect ?? RedshiftDialect()
    }

    /// Shows the selected datashare's objects and consumers: as read before, else read now.
    private func showSelected() {
        objectSelection = []
        consumerSelection = []
        detailsTask?.cancel()
        guard let share = selected else {
            objects = []
            consumers = []
            detailsProblem = nil
            return
        }
        if let known = details[share.id] {
            objects = known.objects
            consumers = known.consumers
            detailsProblem = nil
            return
        }
        objects = []
        consumers = []
        detailsTask = Task { await readDetails(of: share) }
    }

    private func readDetails(of share: RedshiftDatashareInfo) async {
        guard let session = connection.redshiftSession else { return }
        isReadingDetails = true
        detailsProblem = nil
        defer { isReadingDetails = false }
        let catalog = RedshiftSharingCatalog(session: session, database: database, dialect: Self.dialect(of: session))
        do {
            let objects = try await catalog.objects(of: share)
            var consumers = RedshiftSharingRead<[RedshiftDatashareConsumerInfo]>([], warnings: [])
            if share.direction == .outbound { consumers = try await catalog.consumers(of: share.name) }
            try Task.checkCancellation()
            let found = Details(objects: objects.value, consumers: consumers.value, warnings: objects.warnings + consumers.warnings.filter { !objects.warnings.contains($0) })
            details[share.id] = found
            guard selected?.id == share.id else { return }
            self.objects = found.objects
            self.consumers = found.consumers
            for warning in found.warnings where !warnings.contains(warning) { warnings.append(warning) }
        } catch is CancellationError {
            return
        } catch {
            if connection.noteFailure(error) { return }
            detailsProblem = OpenConnection.message(error)
        }
    }

    /// The datashares the search lets through.
    var shown: [RedshiftDatashareInfo] {
        let text = search.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return shares }
        return shares.filter { share in
            [share.name, share.sourceDatabase, share.consumerDatabase, share.producerAccount, share.producerNamespace].contains { $0.localizedCaseInsensitiveContains(text) }
        }
    }

    /// The selected datashare, while it's listed.
    var selected: RedshiftDatashareInfo? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return shares.first { $0.id == id }
    }

    var outboundCount: Int { shares.filter { $0.direction == .outbound }.count }

    /// The objects selected in the selected datashare's list.
    var selectedObjects: [RedshiftDatashareObjectInfo] { objects.filter { objectSelection.contains($0.id) } }

    /// The consumers selected in the selected datashare's list.
    var selectedConsumers: [RedshiftDatashareConsumerInfo] { consumers.filter { consumerSelection.contains($0.id) } }

    // MARK: Why a command can't run

    private var readOnlyRefusal: String? {
        connection.isReadOnly ? "The connection is read-only: PuggleDB changes nothing on it." : nil
    }

    var newRefusal: String? { readOnlyRefusal }

    /// Why the selected outbound datashare can't be changed; nil when it can.
    var outboundRefusal: String? {
        if let refusal = readOnlyRefusal { return refusal }
        guard let share = selected else { return "Select a datashare this namespace shares." }
        return share.direction == .outbound ? nil : "\(share.name) is shared with this namespace: only its producer changes it."
    }

    var removeRefusal: String? {
        if let refusal = outboundRefusal { return refusal }
        if selectedObjects.isEmpty { return "Select what to stop sharing." }
        return selectedObjects.contains { $0.object == nil } ? "PuggleDB can’t name one of the selected objects: remove it in a console." : nil
    }

    /// The schema object whose new objects can be shared or not; nil when there's none.
    var includeNewSchema: RedshiftDatashareObjectInfo? {
        guard selectedObjects.count == 1, let object = selectedObjects.first, object.kind == .schema else { return nil }
        return object
    }

    var includeNewRefusal: String? {
        if let refusal = outboundRefusal { return refusal }
        return includeNewSchema == nil ? "Select one shared schema." : nil
    }

    var revokeRefusal: String? {
        if let refusal = outboundRefusal { return refusal }
        return selectedConsumers.isEmpty ? "Select the consumers to revoke." : nil
    }

    var dropRefusal: String? { outboundRefusal }

    /// Why a database can't be made from the selection; nil when it can.
    var createDatabaseRefusal: String? {
        if let refusal = readOnlyRefusal { return refusal }
        guard let share = selected else { return "Select a datashare shared with this namespace." }
        if share.direction == .outbound { return "\(share.name) is this namespace’s own: a consumer makes a database from it." }
        return share.consumerDatabase.isEmpty ? nil : "Database \(share.consumerDatabase) is made from it already."
    }

    var grantDatabaseRefusal: String? {
        if let refusal = readOnlyRefusal { return refusal }
        guard let share = selected, share.direction == .inbound else { return "Select a datashare shared with this namespace." }
        return share.consumerDatabase.isEmpty ? "Make a database from it first." : nil
    }

    // MARK: Warnings

    /// Shows what a change warned about, and keeps it shown through the reads that follow until it's dismissed.
    func keepWarnings(_ new: [String]) {
        for warning in new {
            if !changeWarnings.contains(warning) { changeWarnings.append(warning) }
            if !warnings.contains(warning) { warnings.append(warning) }
        }
    }

    /// The warnings bar's close button.
    func dismissWarnings() {
        changeWarnings = []
        warnings = []
    }

    // MARK: Commands

    private var controller: RedshiftWindowController? { hostWindow?.windowController as? RedshiftWindowController }

    func newDatashare() {
        guard newRefusal == nil else { return }
        RedshiftDatashareForms.newDatashare(on: connection, over: hostWindow) { [weak self] warnings in self?.changed(warnings, "The datashare was made.") }
    }

    func addObjects() {
        guard outboundRefusal == nil, let share = selected else { return }
        RedshiftDatashareForms.addObjects(to: share, shared: objects, consumers: consumers, on: connection, over: hostWindow) { [weak self] warnings in
            self?.changed(warnings, "\(share.name) shares more now.")
        }
    }

    func removeObjects() {
        guard removeRefusal == nil, let share = selected else { return }
        RedshiftDatashareForms.remove(selectedObjects.compactMap(\.object), from: share, shared: objects, on: connection, over: hostWindow) { [weak self] warnings in
            self?.changed(warnings, "\(share.name) shares less now.")
        }
    }

    func setIncludeNew(_ isOn: Bool) {
        guard includeNewRefusal == nil, let share = selected, let schema = includeNewSchema else { return }
        RedshiftDatashareForms.setIncludeNew(isOn, schema: schema.name, share: share, on: connection, over: hostWindow) { [weak self] warnings in
            self?.changed(warnings, isOn ? "New objects in \(schema.name) are shared by \(share.name) from now on." : "New objects in \(schema.name) aren’t shared from now on.")
        }
    }

    func setPubliclyAccessible(_ isOn: Bool) {
        guard outboundRefusal == nil, let share = selected else { return }
        RedshiftDatashareForms.setPubliclyAccessible(isOn, share: share, on: connection, over: hostWindow) { [weak self] warnings in
            self?.changed(warnings, isOn ? "\(share.name) can be used by publicly accessible clusters." : "\(share.name) can’t be used by publicly accessible clusters.")
        }
    }

    func grantUsage() {
        guard outboundRefusal == nil, let share = selected else { return }
        RedshiftDatashareForms.grantUsage(on: share, on: connection, over: hostWindow) { [weak self] warnings in
            self?.changed(warnings, "\(share.name) is granted.")
        }
    }

    func revokeUsage() {
        guard revokeRefusal == nil, let share = selected else { return }
        let chosen = selectedConsumers.map { $0.consumer(producerAccount: share.producerAccount) }
        RedshiftDatashareForms.revokeUsage(on: share, from: chosen, on: connection, over: hostWindow) { [weak self] warnings in
            self?.changed(warnings, "\(share.name) is revoked.")
        }
    }

    func drop() {
        guard dropRefusal == nil, let share = selected else { return }
        RedshiftDatashareForms.drop(share, on: connection, over: hostWindow) { [weak self] warnings in
            self?.changed(warnings, "\(share.name) was dropped.")
        }
    }

    func createDatabase() {
        guard createDatabaseRefusal == nil, let share = selected else { return }
        RedshiftDatashareForms.createDatabase(from: share, on: connection, over: hostWindow) { [weak self] warnings, database in
            self?.changed(warnings, "Database \(database) was made from \(share.name).", databases: true)
        }
    }

    func grantDatabaseUsage() {
        guard grantDatabaseRefusal == nil, let share = selected else { return }
        RedshiftDatashareForms.grantDatabaseUsage(share.consumerDatabase, on: connection, over: hostWindow) { [weak self] warnings in
            self?.changed(warnings, "USAGE on \(share.consumerDatabase) is granted.")
        }
    }

    func copyNamespace() {
        guard !namespace.isEmpty else { return }
        RedshiftSharingText.copy(namespace)
        notice = "This namespace’s GUID is copied: give it to the producer to be granted a datashare."
    }

    /// After a change: what Redshift warned about shows, and the window reads what the change touched again (this tab,
    /// the explorer's Datashares and, after a new database, the databases).
    private func changed(_ warnings: [String], _ done: String, databases: Bool = false) {
        notice = done
        keepWarnings(warnings)
        if let controller {
            controller.redshiftSharingChanged(on: connection, datashares: true, databases: databases)
        } else {
            refresh()
        }
    }
}

// MARK: - The view

struct RedshiftDatasharesView: View {
    @Bindable var model: RedshiftDatasharesModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), tool: "Datashares") {
                if !model.namespace.isEmpty {
                    HStack(spacing: 4) {
                        Text("This namespace:").foregroundStyle(Theme.textSecondary)
                        Text(model.namespace).font(.code(11)).textSelection(.enabled).lineLimit(1)
                        IconButton(symbol: "doc.on.doc", help: "Copy this namespace’s GUID, which producers grant datashares to", size: 20, iconSize: 10) {
                            model.copyNamespace()
                        }
                    }
                    .font(.db(11.5))
                }
            }
            Divider()
            RelationalToolFilterBar {
                RelationalSearchField(text: $model.search, placeholder: "Search datashares", width: 170)
                Spacer(minLength: 0)
                BarButton(symbol: "arrow.clockwise", help: "Read the datashares again") { model.refresh() }
                BarDivider()
                BarButton(title: "New Datashare…", symbol: "plus", help: model.newRefusal ?? "Make a datashare of this namespace’s data",
                          isDisabled: model.newRefusal != nil) { model.newDatashare() }
                BarButton(title: "Create Database…", symbol: "cylinder", help: model.createDatabaseRefusal ?? "Make a database from the selected inbound datashare",
                          isDisabled: model.createDatabaseRefusal != nil) { model.createDatabase() }
                BarButton(title: "Drop…", symbol: "trash", help: model.dropRefusal ?? "Drop the selected datashare", isDisabled: model.dropRefusal != nil) {
                    model.drop()
                }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice, isError: false) { model.notice = nil }
                Divider()
            }
            if !model.warnings.isEmpty {
                RedshiftSharingWarningsBar(warnings: model.warnings) { model.dismissWarnings() }
                Divider()
            }
            if let problem = model.reading.problem {
                RedshiftSharingProblemBar(text: problem) { model.refresh() }
                Divider()
            }
            VSplitView {
                sharesTable
                    .frame(minHeight: 110, idealHeight: 200)
                detail
                    .frame(minHeight: 170, idealHeight: 260)
            }
            Divider()
            RelationalStatusBar {
                if model.reading.isReading || model.isReadingDetails { ProgressView().controlSize(.small) }
                Text("\(RedshiftSharingText.count(model.shares.count, "datashare")): \(model.outboundCount.formatted()) outbound, "
                     + "\((model.shares.count - model.outboundCount).formatted()) inbound")
                Spacer()
            }
        }
        .background(Theme.surface)
        .onAppear { model.start() }
    }

    // MARK: The datashares

    private var sharesTable: some View {
        Table(model.shown, selection: $model.selection) {
            TableColumn("Name") { share in
                HStack(spacing: 4) {
                    Image(systemName: share.direction == .outbound ? "square.and.arrow.up" : "square.and.arrow.down")
                        .foregroundStyle(Theme.accent)
                        .help(share.direction == .outbound ? "Outbound: this namespace shares it" : "Inbound: another namespace shares it with this one")
                    Text(share.name).font(.code(12)).lineLimit(1)
                    if share.isPubliclyAccessible { RelationalBadge(text: "Public").help("Clusters that are publicly accessible can use it") }
                    if share.isManagedByDataExchange { RelationalBadge(text: "AWS Data Exchange").help(RedshiftDatashares.dataExchangeNote) }
                }
            }
            .width(min: 120, ideal: 200)
            TableColumn("Direction") { share in
                Text(share.direction == .outbound ? "Outbound" : "Inbound").foregroundStyle(Theme.textSecondary)
            }
            .width(min: 60, ideal: 80, max: 100)
            TableColumn("Database") { share in
                let database = share.direction == .outbound ? share.sourceDatabase : share.consumerDatabase
                Text(database.isEmpty ? (share.direction == .inbound ? "None yet" : "") : database)
                    .foregroundStyle(database.isEmpty ? Theme.textTertiary : Theme.textSecondary).lineLimit(1)
                    .help(share.direction == .outbound ? "The database it shares from" : "The database made from it here")
            }
            .width(min: 70, ideal: 120)
            TableColumn("Producer Account") { share in Text(share.producerAccount).font(.code(11.5)).foregroundStyle(Theme.textSecondary) }
                .width(min: 90, ideal: 110, max: 140)
            TableColumn("Producer Namespace") { share in
                Text(share.producerNamespace).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                    .help(share.producerNamespace)
            }
            .width(min: 90, ideal: 260)
            TableColumn("Made") { share in Text(share.created).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 70, ideal: 140, max: 200)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: String.self) { ids in
            if let share = model.shares.first(where: { ids.contains($0.id) }) {
                menu(for: share)
            }
        }
        .overlay {
            RedshiftSharingListOverlay(isLoading: !model.reading.hasFinished, isEmpty: model.shown.isEmpty && model.reading.problem == nil,
                                       symbol: "shared.with.you", title: "No Datashares",
                                       message: model.search.isEmpty ? "This namespace shares none, and none is shared with it that you can see."
                                           : "No datashare matches the search.")
        }
    }

    @ViewBuilder
    private func menu(for share: RedshiftDatashareInfo) -> some View {
        let readOnly = model.connection.isReadOnly
        if share.direction == .outbound {
            Button("Add Objects…") { model.addObjects() }.disabled(readOnly)
            Button("Grant Usage…") { model.grantUsage() }.disabled(readOnly)
            Button(share.isPubliclyAccessible ? "Turn Off Public Access…" : "Turn On Public Access…") {
                model.setPubliclyAccessible(!share.isPubliclyAccessible)
            }
            .disabled(readOnly)
            Divider()
            Button("Copy Name") { RedshiftSharingText.copy(share.name) }
            Divider()
            Button("Drop Datashare…") { model.drop() }.disabled(readOnly)
        } else {
            Button("Create Database from Datashare…") { model.createDatabase() }.disabled(readOnly || !share.consumerDatabase.isEmpty)
            Button("Grant Usage on Its Database…") { model.grantDatabaseUsage() }.disabled(readOnly || share.consumerDatabase.isEmpty)
            Divider()
            Button("Copy Name") { RedshiftSharingText.copy(share.name) }
            Button("Copy Producer Namespace") { RedshiftSharingText.copy(share.producerNamespace) }
        }
    }

    // MARK: The selected datashare

    @ViewBuilder
    private var detail: some View {
        if let share = model.selected {
            VStack(spacing: 0) {
                facts(of: share)
                Divider()
                if let problem = model.detailsProblem {
                    RedshiftSharingProblemBar(text: problem) { model.refresh() }
                    Divider()
                }
                if share.direction == .outbound {
                    HSplitView {
                        objectsList(of: share).frame(minWidth: 260)
                        consumersList(of: share).frame(minWidth: 240)
                    }
                } else {
                    objectsList(of: share)
                }
            }
        } else {
            EmptyStateView(symbol: "shared.with.you", title: model.selection.count > 1 ? "Several Datashares Selected" : "No Datashare Selected",
                           message: "Select a datashare to see what it shares and who it’s granted to.")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func facts(of share: RedshiftDatashareInfo) -> some View {
        HStack(spacing: 10) {
            Text(share.name).font(.code(12, .semibold)).lineLimit(1)
            if share.direction == .outbound {
                Text(share.sourceDatabase.isEmpty ? "Outbound" : "Shares from \(share.sourceDatabase)").foregroundStyle(Theme.textSecondary)
                Spacer(minLength: 8)
                BarButton(title: share.isPubliclyAccessible ? "Public Access: On" : "Public Access: Off", symbol: "globe",
                          help: model.outboundRefusal ?? (share.isPubliclyAccessible ? "Stop publicly accessible clusters from using it"
                              : "Let publicly accessible clusters use it"),
                          isDisabled: model.outboundRefusal != nil, isOn: share.isPubliclyAccessible) {
                    model.setPubliclyAccessible(!share.isPubliclyAccessible)
                }
            } else {
                Text("From account \(share.producerAccount)").foregroundStyle(Theme.textSecondary).lineLimit(1)
                Spacer(minLength: 8)
                if share.consumerDatabase.isEmpty {
                    BarButton(title: "Create Database…", symbol: "cylinder", help: model.createDatabaseRefusal ?? "Make a database from it",
                              isDisabled: model.createDatabaseRefusal != nil) { model.createDatabase() }
                } else {
                    Label("In database \(share.consumerDatabase)", systemImage: "cylinder").foregroundStyle(Theme.textSecondary)
                    BarButton(title: "Grant Usage…", symbol: "person.badge.key", help: model.grantDatabaseRefusal ?? "Let users and roles read \(share.consumerDatabase)",
                              isDisabled: model.grantDatabaseRefusal != nil) { model.grantDatabaseUsage() }
                }
            }
        }
        .font(.db(12))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.bar)
    }

    private func objectsList(of share: RedshiftDatashareInfo) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("Shared Objects").font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
                Spacer(minLength: 0)
                if share.direction == .outbound {
                    BarButton(title: "Add…", symbol: "plus", help: model.outboundRefusal ?? "Share more of this namespace’s data",
                              isDisabled: model.outboundRefusal != nil) { model.addObjects() }
                    BarButton(title: "Remove…", symbol: "minus", help: model.removeRefusal ?? "Stop sharing what’s selected",
                              isDisabled: model.removeRefusal != nil) { model.removeObjects() }
                    let includesNew = model.includeNewSchema?.includesNew == true
                    BarButton(title: includesNew ? "New Objects: Shared" : "New Objects: Not Shared", symbol: "sparkles",
                              help: model.includeNewRefusal ?? (includesNew ? "Stop sharing objects made in the schema from now on"
                                  : "Share objects made in the schema from now on (a superuser’s change)"),
                              isDisabled: model.includeNewRefusal != nil, isOn: includesNew) { model.setIncludeNew(!includesNew) }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            Table(model.objects, selection: $model.objectSelection) {
                TableColumn("Name") { object in
                    Label(object.name, systemImage: object.kind.symbol).font(.code(12)).lineLimit(1)
                }
                .width(min: 120, ideal: 220)
                TableColumn("Kind") { object in Text(object.kind.title).foregroundStyle(Theme.textSecondary) }
                    .width(min: 60, ideal: 110, max: 150)
                TableColumn("New Objects") { object in
                    Text(object.kind == .schema ? (object.includesNew ? "Shared" : "Not shared") : "")
                        .foregroundStyle(object.includesNew ? Theme.textPrimary : Theme.textTertiary)
                }
                .width(min: 60, ideal: 90, max: 110)
            }
            .font(.db(12))
            .overlay {
                RedshiftSharingListOverlay(isLoading: model.isReadingDetails && model.objects.isEmpty, isEmpty: !model.isReadingDetails && model.objects.isEmpty,
                                           symbol: "tray", title: "Nothing Shared",
                                           message: share.direction == .outbound ? "Add a schema, then its tables, views and functions."
                                               : "The producer shares nothing in it that you can see.")
            }
        }
    }

    private func consumersList(of share: RedshiftDatashareInfo) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("Granted To").font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
                Spacer(minLength: 0)
                BarButton(title: "Grant…", symbol: "plus", help: model.outboundRefusal ?? "Grant it to a namespace or an AWS account",
                          isDisabled: model.outboundRefusal != nil) { model.grantUsage() }
                BarButton(title: "Revoke…", symbol: "minus", help: model.revokeRefusal ?? "Take it back from the selected consumers",
                          isDisabled: model.revokeRefusal != nil) { model.revokeUsage() }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            Table(model.consumers, selection: $model.consumerSelection) {
                TableColumn("Account") { consumer in Text(consumer.account).font(.code(11.5)) }
                    .width(min: 80, ideal: 110, max: 140)
                TableColumn("Namespace") { consumer in
                    Text(consumer.namespace).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle).help(consumer.namespace)
                }
                .width(min: 90, ideal: 240)
                TableColumn("Granted") { consumer in Text(consumer.shareDate).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                    .width(min: 60, ideal: 130, max: 180)
            }
            .font(.db(12))
            .overlay {
                RedshiftSharingListOverlay(isLoading: model.isReadingDetails && model.consumers.isEmpty, isEmpty: !model.isReadingDetails && model.consumers.isEmpty,
                                           symbol: "person.2.slash", title: "Not Granted",
                                           message: "No one can use it yet: grant it to a namespace or an AWS account.")
            }
        }
    }
}
