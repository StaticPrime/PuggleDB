import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The External Schemas tab of a Redshift database: its external schemas (SVV_EXTERNAL_SCHEMAS), where each reads from
/// (an AWS Glue Data Catalog or Hive metastore database, a federated PostgreSQL or MySQL database, a stream, or another
/// Redshift database) and with which IAM role; the selected schema's external tables (SVV_EXTERNAL_TABLES), and the
/// selected table's columns (SVV_EXTERNAL_COLUMNS) and partitions (SVV_EXTERNAL_PARTITIONS, with whole locations from SHOW
/// EXTERNAL TABLE … PARTITION when the view cuts one).
///
/// It reads when it opens, when a schema or table is first selected and when Refresh is clicked, and never on its own:
/// on Serverless every query is billed. What Redshift warns about shows until it's dismissed.
///
/// Every change shows its SQL first and runs on its own, outside a transaction, as Redshift requires for external
/// tables' DDL (an external schema's runs the same way): New External Schema…, Drop External Schema…, New External
/// Table…, Set Location…, Set Table Properties…, Set File Format…, Add Partitions…, Drop Partitions…, Set Partition
/// Location… and Drop External Table….
@Observable
final class RedshiftExternalSchemasModel: RelationalDatabaseTabModel {
    /// A tab per database.
    static func identity(database: String) -> String { "redshift:external schemas:" + database }

    /// What a table's selection shows, as last read.
    struct TableDetails {
        var columns: [RedshiftExternalColumnInfo]
        var partitions: [RedshiftExternalPartitionInfo]
    }

    let connection: RelationalOpenConnection
    let database: String
    @ObservationIgnored weak var hostWindow: NSWindow?
    let reading = RedshiftSharingReading()
    private(set) var schemas: [RedshiftExternalSchemaInfo] = []
    private(set) var externalDatabases: [RedshiftExternalDatabaseInfo] = []
    /// The selected schema's tables, and the selected table's columns and partitions, as last read.
    private(set) var tables: [RedshiftExternalTableInfo] = []
    private(set) var columns: [RedshiftExternalColumnInfo] = []
    private(set) var partitions: [RedshiftExternalPartitionInfo] = []
    private(set) var isReadingTables = false
    private(set) var isReadingDetails = false
    private(set) var detailsProblem: String?
    /// What Redshift warned about, shown until dismissed: a change's warnings, then the last reads'.
    private(set) var warnings: [String] = []
    var notice: String?
    var search = ""
    var schemaSelection: Set<String> = [] { didSet { if schemaSelection != oldValue { showSchema() } } }
    var tableSelection: Set<String> = [] { didSet { if tableSelection != oldValue { showTable() } } }
    var partitionSelection: Set<String> = []
    /// The schema, and table in it, to select once the lists have been read (the explorer's commands).
    @ObservationIgnored var selectOnRead: (schema: String, table: String?)?
    @ObservationIgnored private var tablesBySchema: [String: [RedshiftExternalTableInfo]] = [:]
    @ObservationIgnored private var detailsByTable: [String: TableDetails] = [:]
    /// What changes warned about, kept through the reads that follow them until dismissed.
    @ObservationIgnored private var changeWarnings: [String] = []
    @ObservationIgnored private var tablesTask: Task<Void, Never>?
    @ObservationIgnored private var detailsTask: Task<Void, Never>?
    @ObservationIgnored private var started = false

    init(connection: RelationalOpenConnection, database: String) {
        self.connection = connection
        self.database = database
    }

    var tabArea: RelationalTabArea { .tool }
    var tabTitle: String { "External Schemas" }
    var tabSymbol: String { "externaldrive.connected.to.line.below" }
    var tabIdentity: String? { Self.identity(database: database) }

    func makeView(app: AppModel) -> AnyView { AnyView(RedshiftExternalSchemasView(model: self)) }

    func start() {
        guard !started else { return }
        started = true
        refresh()
    }

    func close() {
        tablesTask?.cancel()
        detailsTask?.cancel()
    }

    func refresh() {
        Task { await read() }
    }

    private var dialect: RedshiftDialect { connection.dialect as? RedshiftDialect ?? RedshiftDialect() }

    /// One refresh: the external schemas and their catalogs' databases, then the selected schema's tables and the
    /// selected table's columns and partitions.
    func read() async {
        let database = database, dialect = dialect
        guard let found = await reading.read(on: connection, { session in
            let catalog = RedshiftSharingCatalog(session: session, database: database, dialect: dialect)
            let schemas = try await catalog.externalSchemas()
            return (schemas, try await catalog.externalDatabases())
        }) else { return }
        let (schemas, databases) = found
        // The table selected, to select again once its schema's tables are read again.
        let keptSchema = selectedSchema?.name, keptTables = selectedTables.map(\.name)
        self.schemas = schemas.value
        externalDatabases = databases.value
        let read = schemas.warnings + databases.warnings.filter { !schemas.warnings.contains($0) }
        warnings = changeWarnings + read.filter { !changeWarnings.contains($0) }
        tablesBySchema = [:]
        detailsByTable = [:]
        // The selection kept, or the schema asked for; each shown once, so nothing is read twice.
        let names = Set(self.schemas.map(\.name))
        var wanted = schemaSelection.intersection(names)
        if let pick = selectOnRead, names.contains(pick.schema) {
            wanted = [pick.schema]
            if pick.table == nil { selectOnRead = nil }
        } else if let keptSchema, wanted == [keptSchema], keptTables.count == 1 {
            selectOnRead = (keptSchema, keptTables[0])
        }
        if wanted != schemaSelection {
            schemaSelection = wanted
        } else {
            showSchema()
        }
    }

    // MARK: The selection

    var shownSchemas: [RedshiftExternalSchemaInfo] {
        let text = search.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return schemas }
        return schemas.filter { [$0.name, $0.databaseName, $0.kindTitle].contains { $0.localizedCaseInsensitiveContains(text) } }
    }

    var selectedSchemas: [RedshiftExternalSchemaInfo] { schemas.filter { schemaSelection.contains($0.id) } }

    var selectedSchema: RedshiftExternalSchemaInfo? { selectedSchemas.count == 1 ? selectedSchemas.first : nil }

    var selectedTables: [RedshiftExternalTableInfo] { tables.filter { tableSelection.contains($0.id) } }

    var selectedTable: RedshiftExternalTableInfo? { selectedTables.count == 1 ? selectedTables.first : nil }

    /// The selected table's partition columns, in order.
    var partitionKeys: [String] { RedshiftExternalTables.partitionKeys(of: columns) }

    var selectedPartitions: [RedshiftExternalPartitionInfo] { partitions.filter { partitionSelection.contains($0.id) } }

    /// The data catalog's database row for the selected schema, when it has one.
    var selectedExternalDatabase: RedshiftExternalDatabaseInfo? {
        guard let schema = selectedSchema else { return nil }
        return externalDatabases.first { $0.kindNumber == schema.kindNumber && RedshiftSharingNames.same($0.name, schema.databaseName) }
    }

    /// The schemas tables can be made in: AWS Glue Data Catalog and Hive metastore ones.
    var tableSchemas: [RedshiftExternalSchemaInfo] { schemas.filter { $0.source == .dataCatalog || $0.source == .hiveMetastore } }

    private func showSchema() {
        tableSelection = []
        tablesTask?.cancel()
        guard let schema = selectedSchema else {
            tables = []
            return
        }
        if let known = tablesBySchema[schema.name] {
            tables = known
            selectWantedTable()
            return
        }
        tables = []
        tablesTask = Task { await readTables(of: schema.name) }
    }

    private func readTables(of schema: String) async {
        guard let session = connection.redshiftSession else { return }
        isReadingTables = true
        defer { isReadingTables = false }
        do {
            let read = try await RedshiftSharingCatalog(session: session, database: database, dialect: dialect).externalTables(inSchema: schema)
            try Task.checkCancellation()
            tablesBySchema[schema] = read.value
            for warning in read.warnings where !warnings.contains(warning) { warnings.append(warning) }
            guard selectedSchema?.name == schema else { return }
            tables = read.value
            selectWantedTable()
        } catch is CancellationError {
            return
        } catch {
            if connection.noteFailure(error) { return }
            detailsProblem = OpenConnection.message(error)
        }
    }

    /// Selects a schema, and a table in it: now when they're listed, else once they're read (again, when the schemas were
    /// read before without it).
    func select(schema: String, table: String?) {
        selectOnRead = (schema, table)
        guard reading.hasFinished, !reading.isReading else { return }
        guard schemas.contains(where: { RedshiftSharingNames.same($0.name, schema) }) else {
            refresh()
            return
        }
        if schemaSelection == [schema] {
            if table == nil { selectOnRead = nil }
            selectWantedTable()
        } else {
            schemaSelection = [schema]
            if table == nil { selectOnRead = nil }
        }
    }

    private func selectWantedTable() {
        guard let wanted = selectOnRead, wanted.schema == selectedSchema?.name else { return }
        selectOnRead = nil
        if let table = wanted.table, let found = tables.first(where: { RedshiftSharingNames.same($0.name, table) }) {
            tableSelection = [found.id]
        }
    }

    private func showTable() {
        partitionSelection = []
        detailsTask?.cancel()
        detailsProblem = nil
        guard let table = selectedTable else {
            columns = []
            partitions = []
            return
        }
        if let known = detailsByTable[table.id] {
            columns = known.columns
            partitions = known.partitions
            return
        }
        columns = []
        partitions = []
        detailsTask = Task { await readDetails(of: table) }
    }

    private func readDetails(of table: RedshiftExternalTableInfo) async {
        guard let session = connection.redshiftSession else { return }
        isReadingDetails = true
        defer { isReadingDetails = false }
        let catalog = RedshiftSharingCatalog(session: session, database: database, dialect: dialect)
        let ref = RelationalObjectRef(database: database, schema: table.schema, name: table.name)
        do {
            let columns = try await catalog.externalColumns(of: ref)
            let keys = RedshiftExternalTables.partitionKeys(of: columns.value)
            var partitions = RedshiftSharingRead<[RedshiftExternalPartitionInfo]>([], warnings: [])
            if !keys.isEmpty { partitions = try await catalog.partitions(of: ref) }
            try Task.checkCancellation()
            detailsByTable[table.id] = TableDetails(columns: columns.value, partitions: partitions.value)
            for warning in columns.warnings + partitions.warnings where !warnings.contains(warning) { warnings.append(warning) }
            guard selectedTable?.id == table.id else { return }
            self.columns = columns.value
            self.partitions = partitions.value
        } catch is CancellationError {
            return
        } catch {
            if connection.noteFailure(error) { return }
            detailsProblem = OpenConnection.message(error)
        }
    }

    // MARK: Why a command can't run

    private var readOnlyRefusal: String? {
        connection.isReadOnly ? "The connection is read-only: PuggleDB changes nothing on it." : nil
    }

    var newSchemaRefusal: String? { readOnlyRefusal }

    var dropSchemaRefusal: String? {
        if let refusal = readOnlyRefusal { return refusal }
        return selectedSchemas.isEmpty ? "Select the external schemas to drop." : nil
    }

    var newTableRefusal: String? {
        if let refusal = readOnlyRefusal { return refusal }
        if let schema = selectedSchema, schema.source != .dataCatalog, schema.source != .hiveMetastore {
            return "\(schema.name) reads from a \(schema.kindTitle.lowercased()): external tables are made in AWS Glue Data Catalog and Hive metastore schemas."
        }
        return tableSchemas.isEmpty ? "Make an AWS Glue Data Catalog or Hive metastore schema first." : nil
    }

    var tableRefusal: String? {
        if let refusal = readOnlyRefusal { return refusal }
        return selectedTable == nil ? "Select an external table." : nil
    }

    var dropTableRefusal: String? {
        if let refusal = readOnlyRefusal { return refusal }
        return selectedTables.isEmpty ? "Select the external tables to drop." : nil
    }

    var addPartitionsRefusal: String? {
        if let refusal = tableRefusal { return refusal }
        if isReadingDetails { return "Its columns are being read." }
        return partitionKeys.isEmpty ? "\(selectedTable?.name ?? "The table") isn’t partitioned." : nil
    }

    var dropPartitionsRefusal: String? {
        if let refusal = tableRefusal { return refusal }
        return selectedPartitions.isEmpty ? "Select the partitions to drop." : nil
    }

    var partitionLocationRefusal: String? {
        if let refusal = tableRefusal { return refusal }
        return selectedPartitions.count == 1 ? nil : "Select one partition."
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

    private func ref(_ table: RedshiftExternalTableInfo) -> RelationalObjectRef {
        RelationalObjectRef(database: database, schema: table.schema, name: table.name)
    }

    func newSchema() {
        guard newSchemaRefusal == nil else { return }
        RedshiftExternalForms.newSchema(in: database, on: connection, over: hostWindow) { [weak self] warnings, name in
            self?.selectOnRead = (name, nil)
            self?.changed(warnings, "External schema \(name) was made.")
        }
    }

    func dropSchemas() {
        guard dropSchemaRefusal == nil else { return }
        let chosen = selectedSchemas
        RedshiftExternalForms.dropSchemas(chosen, in: database, on: connection, over: hostWindow) { [weak self] warnings in
            self?.changed(warnings, chosen.count == 1 ? "External schema \(chosen[0].name) was dropped." : "The external schemas were dropped.")
        }
    }

    func newTable() {
        guard newTableRefusal == nil else { return }
        RedshiftExternalForms.newTable(in: selectedSchema?.name, schemas: tableSchemas.map(\.name), database: database, on: connection,
                                       over: hostWindow) { [weak self] warnings, ref in
            self?.selectOnRead = (ref.schema, ref.name)
            self?.changed(warnings, "External table \(ref.schema).\(ref.name) was made.")
        }
    }

    func setLocation() {
        guard tableRefusal == nil, let table = selectedTable else { return }
        RedshiftExternalForms.setLocation(of: ref(table), current: table.location, on: connection, over: hostWindow) { [weak self] warnings in
            self?.changed(warnings, "\(table.name) reads from its new location.")
        }
    }

    /// Set Table Properties…: the selected table's properties, as SVV_EXTERNAL_TABLES gave them, are shown above the ones
    /// to set.
    func setProperties() {
        guard tableRefusal == nil, let table = selectedTable else { return }
        RedshiftExternalForms.setProperties(of: ref(table), current: table.parameters, on: connection, over: hostWindow) { [weak self] warnings in
            self?.changed(warnings, "The table properties of \(table.name) are set.")
        }
    }

    /// Set File Format…: starts at the format the selected table reads its files as.
    func setFileFormat() {
        guard tableRefusal == nil, let table = selectedTable else { return }
        RedshiftExternalForms.setFileFormat(of: ref(table), current: table.fileFormat, on: connection, over: hostWindow) { [weak self] warnings in
            self?.changed(warnings, "The file format of \(table.name) is set.")
        }
    }

    func addPartitions() {
        guard addPartitionsRefusal == nil, let table = selectedTable else { return }
        RedshiftExternalForms.addPartitions(to: ref(table), keys: partitionKeys, tableLocation: table.location, on: connection, over: hostWindow,
                                            onPartlyApplied: { [weak self] warnings in self?.partlyChanged(warnings) }) { [weak self] warnings in
            self?.changed(warnings, "The partitions were added to \(table.name).")
        }
    }

    func dropPartitions() {
        guard dropPartitionsRefusal == nil, let table = selectedTable else { return }
        let specs = selectedPartitions.compactMap { $0.spec(keys: partitionKeys) }
        guard !specs.isEmpty else { return }
        RedshiftExternalForms.dropPartitions(specs, from: ref(table), on: connection, over: hostWindow,
                                             onPartlyApplied: { [weak self] warnings in self?.partlyChanged(warnings) }) { [weak self] warnings in
            self?.changed(warnings, specs.count == 1 ? "Partition \(specs[0].displayName) was dropped from \(table.name)." : "The partitions were dropped from \(table.name).")
        }
    }

    func setPartitionLocation() {
        guard partitionLocationRefusal == nil, let table = selectedTable, let spec = selectedPartitions.first?.spec(keys: partitionKeys) else { return }
        RedshiftExternalForms.setPartitionLocation(spec, of: ref(table), on: connection, over: hostWindow) { [weak self] warnings in
            self?.changed(warnings, "Partition \(spec.displayName) reads from its new location.")
        }
    }

    func dropTables() {
        guard dropTableRefusal == nil else { return }
        let chosen = selectedTables.map(ref)
        RedshiftExternalForms.dropTables(chosen, on: connection, over: hostWindow,
                                         onPartlyApplied: { [weak self] warnings in self?.partlyChanged(warnings) }) { [weak self] warnings in
            self?.changed(warnings, chosen.count == 1 ? "External table \(chosen[0].name) was dropped." : "The external tables were dropped.")
        }
    }

    /// After a change: what Redshift warned about shows, and the window reads what the change touched again (this tab,
    /// and the database's schemas in the explorer).
    private func changed(_ warnings: [String], _ done: String) {
        notice = done
        partlyChanged(warnings)
    }

    /// After a change, or a run that failed after its first statements stayed done: reads again without saying it's done.
    private func partlyChanged(_ warnings: [String]) {
        keepWarnings(warnings)
        if let controller {
            controller.redshiftSharingChanged(on: connection, externalSchemasIn: database)
        } else {
            refresh()
        }
    }
}

// MARK: - The view

struct RedshiftExternalSchemasView: View {
    @Bindable var model: RedshiftExternalSchemasModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), database: model.database, tool: "External Schemas") { EmptyView() }
            Divider()
            RelationalToolFilterBar {
                RelationalSearchField(text: $model.search, placeholder: "Search external schemas", width: 190)
                Spacer(minLength: 0)
                BarButton(symbol: "arrow.clockwise", help: "Read the external schemas again") { model.refresh() }
                BarDivider()
                BarButton(title: "New External Schema…", symbol: "plus", help: model.newSchemaRefusal ?? "Make an external schema",
                          isDisabled: model.newSchemaRefusal != nil) { model.newSchema() }
                BarButton(title: "New External Table…", symbol: "tablecells.badge.ellipsis", help: model.newTableRefusal ?? "Make an external table over files in Amazon S3",
                          isDisabled: model.newTableRefusal != nil) { model.newTable() }
                BarButton(title: "Drop…", symbol: "trash", help: model.dropSchemaRefusal ?? "Drop the selected external schemas",
                          isDisabled: model.dropSchemaRefusal != nil) { model.dropSchemas() }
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
            if let problem = model.reading.problem ?? model.detailsProblem {
                RedshiftSharingProblemBar(text: problem) { model.refresh() }
                Divider()
            }
            HSplitView {
                schemasList.frame(minWidth: 250, idealWidth: 320)
                VSplitView {
                    tablesPane.frame(minHeight: 120, idealHeight: 200)
                    tableDetail.frame(minHeight: 150, idealHeight: 240)
                }
                .frame(minWidth: 380)
            }
            Divider()
            RelationalStatusBar {
                if model.reading.isReading || model.isReadingTables || model.isReadingDetails { ProgressView().controlSize(.small) }
                Text(RedshiftSharingText.count(model.schemas.count, "external schema"))
                if let schema = model.selectedSchema {
                    Text("·")
                    Text("\(schema.name): \(RedshiftSharingText.count(model.tables.count, "table"))")
                }
                Spacer()
            }
        }
        .background(Theme.surface)
        .onAppear { model.start() }
    }

    // MARK: Schemas

    private var schemasList: some View {
        Table(model.shownSchemas, selection: $model.schemaSelection) {
            TableColumn("Name") { schema in Text(schema.name).font(.code(12)).lineLimit(1) }
                .width(min: 80, ideal: 120)
            TableColumn("Source") { schema in Text(schema.kindTitle).foregroundStyle(Theme.textSecondary).lineLimit(1).help(schema.kindTitle) }
                .width(min: 80, ideal: 150)
            TableColumn("Database") { schema in Text(schema.databaseName).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 60, ideal: 110)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: String.self) { names in
            if !names.isEmpty {
                Button("New External Table…") { model.newTable() }.disabled(model.newTableRefusal != nil)
                Button("Copy Name") { RedshiftSharingText.copy(names.sorted().joined(separator: ", ")) }
                Divider()
                Button("Drop External Schema…") { model.dropSchemas() }.disabled(model.dropSchemaRefusal != nil)
            }
        }
        .overlay {
            RedshiftSharingListOverlay(isLoading: !model.reading.hasFinished, isEmpty: model.shownSchemas.isEmpty && model.reading.problem == nil,
                                       symbol: "externaldrive.connected.to.line.below", title: "No External Schemas",
                                       message: model.search.isEmpty ? "\(model.database) has none you can see. Make one to read data outside Redshift."
                                           : "No external schema matches the search.")
        }
    }

    // MARK: Tables

    @ViewBuilder
    private var tablesPane: some View {
        if let schema = model.selectedSchema {
            VStack(spacing: 0) {
                schemaFacts(schema)
                Divider()
                Table(model.tables, selection: $model.tableSelection) {
                    TableColumn("Table") { table in Text(table.name).font(.code(12)).lineLimit(1) }
                        .width(min: 80, ideal: 160)
                    TableColumn("Format") { table in Text(table.fileFormat.title).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                        .width(min: 50, ideal: 80, max: 140)
                    TableColumn("Location") { table in
                        Text(table.location).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle).help(table.location)
                    }
                    .width(min: 100, ideal: 260)
                }
                .font(.db(12))
                .contextMenu(forSelectionType: String.self) { ids in
                    if !ids.isEmpty {
                        Button("Set Location…") { model.setLocation() }.disabled(model.tableRefusal != nil)
                        Button("Set Table Properties…") { model.setProperties() }.disabled(model.tableRefusal != nil)
                        Button("Set File Format…") { model.setFileFormat() }.disabled(model.tableRefusal != nil)
                        Button("Add Partitions…") { model.addPartitions() }.disabled(model.addPartitionsRefusal != nil)
                        Divider()
                        Button("Copy Location") { RedshiftSharingText.copy(model.selectedTables.map(\.location).joined(separator: "\n")) }
                        Divider()
                        Button("Drop External Table…") { model.dropTables() }.disabled(model.dropTableRefusal != nil)
                    }
                }
                .overlay {
                    RedshiftSharingListOverlay(isLoading: model.isReadingTables && model.tables.isEmpty, isEmpty: !model.isReadingTables && model.tables.isEmpty,
                                               symbol: "tablecells", title: "No External Tables",
                                               message: schema.source == .dataCatalog || schema.source == .hiveMetastore
                                                   ? "Make one over files in Amazon S3 with New External Table…." : "Its source’s tables show here as they’re read.")
                }
            }
        } else {
            EmptyStateView(symbol: "externaldrive.connected.to.line.below", title: model.schemaSelection.count > 1 ? "Several Schemas Selected" : "No Schema Selected",
                           message: "Select an external schema to see its tables.")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func schemaFacts(_ schema: RedshiftExternalSchemaInfo) -> some View {
        HStack(spacing: 10) {
            Text(schema.name).font(.code(12, .semibold))
            Text(schema.kindTitle + (schema.databaseName.isEmpty ? "" : ", database \(schema.databaseName)")).foregroundStyle(Theme.textSecondary).lineLimit(1)
            if let location = model.selectedExternalDatabase?.location, !location.isEmpty {
                Text(location).font(.code(11)).foregroundStyle(Theme.textTertiary).lineLimit(1).truncationMode(.middle).help(location)
            }
            Spacer(minLength: 8)
            if let role = schema.iamRole {
                Label(role.description, systemImage: "person.badge.key").foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                    .help("Redshift reaches its source with " + role.description)
            }
            if !schema.options.isEmpty {
                Menu {
                    ForEach(schema.sortedOptions, id: \.name) { option in
                        Button(option.name + ": " + option.value) { RedshiftSharingText.copy(option.value) }
                    }
                } label: {
                    Image(systemName: "list.bullet.rectangle")
                }
                .menuStyle(.borderlessButton).fixedSize()
                .help("Its options, as SVV_EXTERNAL_SCHEMAS gives them: choose one to copy its value")
            }
        }
        .font(.db(12))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.bar)
    }

    // MARK: The selected table

    @ViewBuilder
    private var tableDetail: some View {
        if let table = model.selectedTable {
            HSplitView {
                VStack(spacing: 0) {
                    paneHeader("Columns") {
                        BarButton(title: "Set Location…", symbol: "folder", help: model.tableRefusal ?? "Read the table’s files from another Amazon S3 folder",
                                  isDisabled: model.tableRefusal != nil) { model.setLocation() }
                        BarButton(title: "Drop…", symbol: "trash", help: model.dropTableRefusal ?? "Drop the external table: its files stay in Amazon S3",
                                  isDisabled: model.dropTableRefusal != nil) { model.dropTables() }
                    }
                    Table(model.columns) {
                        TableColumn("Column") { column in
                            HStack(spacing: 4) {
                                Text(column.name).font(.code(12)).lineLimit(1)
                                if column.isPartitionKey { RelationalBadge(text: "Partition \(column.partitionKey)").help("A partition column: its value is in each partition’s folder") }
                            }
                        }
                        .width(min: 80, ideal: 150)
                        TableColumn("Type") { column in Text(column.type).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                            .width(min: 60, ideal: 120)
                    }
                    .font(.db(12))
                }
                .frame(minWidth: 220)
                VStack(spacing: 0) {
                    paneHeader("Partitions") {
                        BarButton(title: "Add…", symbol: "plus", help: model.addPartitionsRefusal ?? "Add partitions: folders of files the table reads",
                                  isDisabled: model.addPartitionsRefusal != nil) { model.addPartitions() }
                        BarButton(title: "Set Location…", symbol: "folder", help: model.partitionLocationRefusal ?? "Read the partition’s files from another folder",
                                  isDisabled: model.partitionLocationRefusal != nil) { model.setPartitionLocation() }
                        BarButton(title: "Drop…", symbol: "minus", help: model.dropPartitionsRefusal ?? "Drop the selected partitions: their files stay in Amazon S3",
                                  isDisabled: model.dropPartitionsRefusal != nil) { model.dropPartitions() }
                    }
                    Table(model.partitions, selection: $model.partitionSelection) {
                        TableColumn(model.partitionKeys.isEmpty ? "Values" : model.partitionKeys.joined(separator: ", ")) { partition in
                            Text(partition.values.joined(separator: ", ")).font(.code(12)).lineLimit(1)
                        }
                        .width(min: 80, ideal: 140)
                        TableColumn("Location") { partition in
                            Text(partition.location).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle).help(partition.location)
                        }
                        .width(min: 100, ideal: 280)
                    }
                    .font(.db(12))
                    .overlay {
                        RedshiftSharingListOverlay(isLoading: model.isReadingDetails && model.partitions.isEmpty, isEmpty: !model.isReadingDetails && model.partitions.isEmpty,
                                                   symbol: "square.grid.3x1.below.line.grid.1x2", title: model.partitionKeys.isEmpty ? "Not Partitioned" : "No Partitions",
                                                   message: model.partitionKeys.isEmpty ? "\(table.name) reads every file at its location."
                                                       : "Until partitions are added, \(table.name) reads no rows.")
                    }
                }
                .frame(minWidth: 280)
            }
        } else {
            EmptyStateView(symbol: "tablecells", title: model.tableSelection.count > 1 ? "Several Tables Selected" : "No Table Selected",
                           message: "Select an external table to see its columns and partitions.")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func paneHeader<Buttons: View>(_ title: String, @ViewBuilder buttons: () -> Buttons) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
            Spacer(minLength: 0)
            buttons()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }
}
