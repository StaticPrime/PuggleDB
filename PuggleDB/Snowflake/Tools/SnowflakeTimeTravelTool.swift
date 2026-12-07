import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Time Travel tab of a Snowflake connection: the tables, schemas and databases dropped in reach (the account's
/// databases, and a database's schemas and tables, or one schema's tables), read with SHOW … HISTORY, which needs no
/// warehouse, with when each was dropped and until when UNDROP can bring it back. Restore… shows the UNDROP for
/// review, renaming what has the name now first when something has; Data Retention… changes how long the database or
/// schema keeps dropped data.
@Observable
final class SnowflakeTimeTravelModel: SnowflakeOpsTool {
    /// "snowflake.timeTravel", "snowflake.timeTravel:SALES" or "snowflake.timeTravel:SALES.PUBLIC".
    static func identity(database: String?, schema: String = "") -> String {
        SnowflakeOpsToolKind.timeTravel.identity + (database.map { ":" + $0 + (schema.isEmpty ? "" : "." + schema) } ?? "")
    }

    enum KindFilter: String, CaseIterable {
        case all, databases, schemas, tables

        var title: String {
            switch self {
            case .all: "All"
            case .databases: "Databases"
            case .schemas: "Schemas"
            case .tables: "Tables"
            }
        }

        var kind: SnowflakeTimeTravelTarget.Kind? {
            switch self {
            case .all: nil
            case .databases: .database
            case .schemas: .schema
            case .tables: .table
            }
        }
    }

    let connection: RelationalOpenConnection
    /// The database whose dropped schemas and tables it lists; nil for the account's dropped databases only.
    let database: String?
    /// The schema whose dropped tables it lists; empty for the database's.
    let schema: String
    @ObservationIgnored weak var hostWindow: NSWindow?
    let reading = SnowflakeOpsReading()
    private(set) var listing = SnowflakeTimeTravelListing()
    /// The database's or schema's retention (SHOW PARAMETERS, no warehouse needed); nil until read, or for the account.
    private(set) var retention: SnowflakeRetention?
    private(set) var lastRead: Date?
    var kindFilter: KindFilter = .all
    var search = ""
    var selection: Set<String> = []
    var sortOrder: [KeyPathComparator<SnowflakeDroppedObject>] = []
    var notice: (text: String, isError: Bool)?

    init(connection: RelationalOpenConnection, database: String?, schema: String = "") {
        self.connection = connection
        self.database = database
        self.schema = database == nil ? "" : schema
    }

    var tabTitle: String { database.map { "Time Travel – " + (schema.isEmpty ? $0 : schema) } ?? SnowflakeOpsToolKind.timeTravel.title }
    var tabSymbol: String { SnowflakeOpsToolKind.timeTravel.symbol }
    var tabIdentity: String? { Self.identity(database: database, schema: schema) }

    func makeView(app: AppModel) -> AnyView { AnyView(SnowflakeTimeTravelView(model: self)) }

    func close() {}

    func appeared() {
        if lastRead == nil, !reading.isReading { refresh() }
    }

    func refresh() {
        Task { await read() }
    }

    /// The database or schema the tab is about; nil for the account.
    var scope: SnowflakeTimeTravelTarget? {
        database.map { schema.isEmpty ? .database($0) : .schema(schema, in: $0) }
    }

    func read() async {
        let (database, schema, scope) = (database, schema, scope)
        guard let found = await reading.read(on: connection, { session in
            let listing = try await SnowflakeTimeTravel.dropped(database: database, schema: schema, on: session)
            var retention: SnowflakeRetention?
            if let scope { retention = try? await SnowflakeTimeTravel.retention(of: scope, on: session) }
            return (listing: listing, retention: retention)
        }) else { return }
        listing = found.listing
        retention = found.retention
        lastRead = Date()
        let ids = Set(listing.dropped.map(\.id))
        if !selection.isSubset(of: ids) { selection = selection.intersection(ids) }
    }

    var shown: [SnowflakeDroppedObject] {
        let text = search.trimmingCharacters(in: .whitespaces)
        let found = listing.dropped.filter { object in
            (kindFilter.kind.map { object.target.kind == $0 } ?? true)
                && (text.isEmpty || [object.target.displayName, object.owner, object.comment].contains { $0.localizedCaseInsensitiveContains(text) })
        }
        return sortOrder.isEmpty ? found : found.sorted(using: sortOrder)
    }

    var selected: SnowflakeDroppedObject? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return listing.dropped.first { $0.id == id }
    }

    /// Why the selected object can't be restored from here; nil when it can.
    var restoreRefusal: String? {
        guard let selected else { return "Select a dropped table, schema or database." }
        if connection.isReadOnly { return "The connection is read-only: PuggleDB changes nothing on it." }
        if !selected.isRestorable() { return "Its retention time has passed: UNDROP can’t bring it back." }
        return nil
    }

    func restore(_ object: SnowflakeDroppedObject? = nil) {
        guard let object = object ?? selected else { return }
        let target = object.target
        SnowflakeTimeTravelActions.undrop(object, listing: listing, connection: connection, over: hostWindow) { [weak self] in
            guard let self else { return }
            notice = ("\(target.displayName) is back.", false)
            if let windowController { windowController.snowflakeCatalogChanged(target, on: connection) } else { refresh() }
        }
    }

    func changeRetention() {
        guard let scope else { return }
        let (connection, window) = (connection, hostWindow)
        Task { [weak self] in
            await SnowflakeTimeTravelActions.retention(scope, connection: connection, over: window) { [weak self] in
                guard let self else { return }
                if let windowController { windowController.snowflakeCatalogChanged(scope, on: connection) } else { refresh() }
            }
        }
    }
}

/// What the Time Travel list sorts by.
extension SnowflakeDroppedObject {
    var nameText: String { target.displayName }
    var kindTitle: String { target.kind.title }
    var droppedRank: Date { droppedOn ?? .distantPast }
    var restorableRank: Date { restorableUntil ?? .distantPast }
    var retentionRank: Int { retentionDays ?? -1 }
    var rowsRank: Int64 { rows ?? -1 }
    var bytesRank: Int64 { bytes ?? -1 }
}

struct SnowflakeTimeTravelView: View {
    @Bindable var model: SnowflakeTimeTravelModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), database: model.database,
                                 tool: SnowflakeOpsToolKind.timeTravel.title) { EmptyView() }
            Divider()
            RelationalToolFilterBar {
                Picker("Kind", selection: $model.kindFilter) {
                    ForEach(SnowflakeTimeTravelModel.KindFilter.allCases, id: \.self) { filter in Text(filter.title).tag(filter) }
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                RelationalSearchField(text: $model.search, placeholder: "Search dropped objects", width: 190)
                Spacer(minLength: 0)
                BarButton(symbol: "arrow.clockwise", help: "Read again (SHOW … HISTORY needs no warehouse)") { model.refresh() }
                BarDivider()
                BarButton(title: "Restore…", symbol: "arrow.uturn.backward", help: model.restoreRefusal ?? "Bring the selected object back with UNDROP",
                          isDisabled: model.restoreRefusal != nil) { model.restore() }
                if model.scope != nil {
                    BarButton(title: "Data Retention…", symbol: "clock.badge.checkmark",
                              help: "How long \(model.scope?.displayName ?? "") keeps changed and dropped data") { model.changeRetention() }
                }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            if let problem = model.reading.problem {
                SnowflakeOpsProblemBar(text: problem) { model.refresh() }
                Divider()
            } else if model.listing.isCut {
                SnowflakeOpsInfoBar(text: "Snowflake listed only the first \(SnowflakeTimeTravelListing.pageSize.formatted()) of each: open a schema’s Time Travel "
                    + "for fewer.")
                Divider()
            }
            table
            Divider()
            RelationalStatusBar {
                if model.reading.isReading { ProgressView().controlSize(.small) }
                Text(SnowflakeOpsText.count(model.listing.dropped.count, "dropped object"))
                if let scope = model.scope, let retention = model.retention {
                    Label("\(scope.displayName) keeps \(retention.description(for: scope.kind))", systemImage: "clock.badge.checkmark")
                        .foregroundStyle(Theme.textSecondary).lineLimit(1)
                }
                Spacer()
                if let lastRead = model.lastRead {
                    Text("Read at \(lastRead.formatted(date: .omitted, time: .standard))").foregroundStyle(Theme.textTertiary)
                }
            }
        }
        .background(Theme.surface)
        .onAppear { model.appeared() }
    }

    private var table: some View {
        Table(model.shown, selection: $model.selection, sortOrder: $model.sortOrder) {
            TableColumn("Name", value: \.nameText) { object in
                Label(object.target.displayName, systemImage: symbol(object.target.kind)).font(.code(12)).lineLimit(1)
                    .foregroundStyle(object.isRestorable() ? Theme.textPrimary : Theme.textTertiary)
            }
            .width(min: 120, ideal: 240)
            TableColumn("Kind", value: \.kindTitle) { object in
                Text(object.target.tableKind.map { $0 == "Permanent" ? object.target.kind.title : "\($0) \(object.target.kind.title)" }
                    ?? object.target.kind.title)
                    .foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            .width(min: 50, ideal: 80, max: 140)
            TableColumn("Dropped", value: \.droppedRank) { object in Text(SnowflakeOpsText.time(object.droppedOn)).monospacedDigit().lineLimit(1) }
                .width(min: 90, ideal: 150, max: 200)
            TableColumn("Restorable Until", value: \.restorableRank) { object in
                if object.isRestorable() {
                    Text(SnowflakeOpsText.time(object.restorableUntil)).monospacedDigit().lineLimit(1)
                } else {
                    Text("Retention passed").foregroundStyle(Theme.textTertiary).help("UNDROP can’t bring it back any more")
                }
            }
            .width(min: 90, ideal: 150, max: 200)
            TableColumn("Retention", value: \.retentionRank) { object in
                Text(object.retentionDays.map { $0 == 1 ? "1 day" : "\($0) days" } ?? "").foregroundStyle(Theme.textSecondary)
            }
            .width(min: 50, ideal: 70, max: 90)
            TableColumn("Rows", value: \.rowsRank) { object in
                Text(object.rows.map { $0.formatted() } ?? "").monospacedDigit().foregroundStyle(Theme.textSecondary)
            }
            .width(min: 40, ideal: 70, max: 110)
            TableColumn("Size", value: \.bytesRank) { object in Text(SnowflakeOpsText.bytes(object.bytes)).foregroundStyle(Theme.textSecondary) }
                .width(min: 40, ideal: 70, max: 100)
            TableColumn("Owner", value: \.owner) { object in Text(object.owner).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 50, ideal: 100, max: 160)
            TableColumn("Comment", value: \.comment) { object in Text(object.comment).foregroundStyle(Theme.textSecondary).lineLimit(1).help(object.comment) }
                .width(min: 60, ideal: 140)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: String.self) { ids in
            if let object = model.listing.dropped.first(where: { ids.contains($0.id) }) {
                Button("Restore…") { model.restore(object) }
                    .disabled(model.connection.isReadOnly || !object.isRestorable())
                Divider()
                Button("Copy Name") { SnowflakeOpsText.copy(object.target.qualifiedName) }
            }
        } primaryAction: { ids in
            if let object = model.listing.dropped.first(where: { ids.contains($0.id) }), !model.connection.isReadOnly, object.isRestorable() {
                model.restore(object)
            }
        }
        .overlay {
            SnowflakeOpsListOverlay(isLoading: !model.reading.hasFinished, isEmpty: model.shown.isEmpty && model.reading.problem == nil,
                                    symbol: "arrow.uturn.backward.circle", title: "Nothing Dropped",
                                    message: model.search.isEmpty && model.kindFilter == .all
                                        ? "Nothing dropped is still in its retention time here." : "Nothing dropped matches.")
        }
    }

    private func symbol(_ kind: SnowflakeTimeTravelTarget.Kind) -> String {
        switch kind {
        case .database: "cylinder"
        case .schema: "folder"
        case .table: "tablecells"
        }
    }
}
