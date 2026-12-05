import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Database Properties tab of one database: its file and the files SQLite keeps beside it, its pages and the room a
/// VACUUM would give back, what its header says (journal mode, encoding, auto vacuum, user version, application ID,
/// schema version), how many objects of each kind it holds, the SQLite library PuggleDB includes, and on request how
/// much room each table and index takes (`dbstat` reads every page, so that waits for Measure).
@Observable
final class SQLiteDatabasePropertiesModel: SQLiteTool {
    let connection: RelationalOpenConnection
    let database: String
    @ObservationIgnored weak var hostWindow: NSWindow?
    private(set) var properties: SQLiteDatabaseProperties?
    private(set) var isLoading = false
    private(set) var problem: String?
    /// Each table's and index's size, the biggest first; nil until measured.
    private(set) var sizes: [SQLiteObjectSize]?
    private(set) var isMeasuring = false
    private(set) var sizeProblem: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var sizeTask: Task<Void, Never>?

    init(connection: RelationalOpenConnection, database: String) {
        self.connection = connection
        self.database = database
    }

    var tabTitle: String { SQLiteToolKind.properties.title }
    var tabSymbol: String { SQLiteToolKind.properties.symbol }
    var tabIdentity: String? { SQLiteToolKind.properties.identity(database: database) }

    func makeView(app: AppModel) -> AnyView { AnyView(SQLiteDatabasePropertiesView(model: self)) }

    func refresh() {
        task?.cancel()
        task = Task { await load() }
        if sizes != nil { measure() }
    }

    func close() {
        task?.cancel()
        sizeTask?.cancel()
    }

    /// Reads the database's properties; whether it did.
    @discardableResult
    func load() async -> Bool {
        guard let session else {
            problem = notConnected
            return false
        }
        isLoading = true
        defer { isLoading = false }
        do {
            properties = try await SQLiteProperties.read(schema: database, session: session)
            problem = nil
            return true
        } catch is CancellationError {
            return false
        } catch {
            connection.noteFailure(error)
            problem = error.localizedDescription
            return false
        }
    }

    /// Measure: reads each table's and index's size.
    func measure() {
        sizeTask?.cancel()
        sizeTask = Task { await measureSizes() }
    }

    @discardableResult
    func measureSizes() async -> Bool {
        guard let session else {
            sizeProblem = notConnected
            return false
        }
        isMeasuring = true
        defer { isMeasuring = false }
        do {
            sizes = try await SQLiteProperties.sizes(schema: database, session: session)
            sizeProblem = nil
            return true
        } catch is CancellationError {
            return false
        } catch {
            connection.noteFailure(error)
            sizeProblem = error.localizedDescription
            return false
        }
    }

    /// The objects line: "4 tables (1 WITHOUT ROWID, 2 STRICT)".
    static func tables(_ objects: SQLiteDatabaseProperties.ObjectCounts) -> String {
        var notes: [String] = []
        if objects.withoutRowIDTables > 0 { notes.append("\(objects.withoutRowIDTables.formatted()) WITHOUT ROWID") }
        if objects.strictTables > 0 { notes.append("\(objects.strictTables.formatted()) STRICT") }
        return objects.tables.formatted() + (notes.isEmpty ? "" : " (" + notes.joined(separator: ", ") + ")")
    }
}

// MARK: The view

struct SQLiteDatabasePropertiesView: View {
    let model: SQLiteDatabasePropertiesModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), database: model.database, tool: SQLiteToolKind.properties.title) {
                BarButton(symbol: "arrow.clockwise", help: "Read the database’s properties again (⌘R)") { model.refresh() }
            }
            Divider()
            if let properties = model.properties {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let problem = model.problem { SQLiteToolNote(text: problem) }
                        facts(properties)
                        sizes
                        library(properties)
                    }
                    .padding(12)
                }
                .background(Theme.canvas)
            } else {
                SQLiteToolLoading(isLoading: model.isLoading || model.problem == nil, problem: model.problem)
            }
        }
        .background(Theme.surface)
        .task { if model.properties == nil { await model.load() } }
    }

    @ViewBuilder
    private func facts(_ properties: SQLiteDatabaseProperties) -> some View {
        SQLiteToolSection(title: "File") {
            SQLiteFactRow(label: "Path", value: properties.path ?? (model.isTemporary ? "None: temp goes when its connection closes" : "None: it’s in memory"),
                          isCode: properties.path != nil)
            if let size = properties.fileSize { SQLiteFactRow(label: "File size", value: SQLiteToolText.bytes(size)) }
            if let size = properties.walSize { SQLiteFactRow(label: "Write-ahead log", value: SQLiteToolText.bytes(size)) }
            if let size = properties.journalSize { SQLiteFactRow(label: "Rollback journal", value: SQLiteToolText.bytes(size)) }
            SQLiteFactRow(label: "Read-only", value: properties.isReadOnly ? "Yes" : "No")
        }
        SQLiteToolSection(title: "Pages") {
            SQLiteFactRow(label: "Page size", value: SQLiteToolText.bytes(properties.pageSize))
            SQLiteFactRow(label: "Pages", value: properties.pageCount.formatted() + " (" + SQLiteToolText.bytes(properties.size) + ")")
            SQLiteFactRow(label: "Free pages", value: properties.freePages.formatted() + " (" + SQLiteToolText.bytes(properties.freeSize) + ")")
            SQLiteFactRow(label: "Auto vacuum", value: properties.autoVacuum)
        }
        SQLiteToolSection(title: "Header") {
            SQLiteFactRow(label: "Journal mode", value: properties.journalMode)
            SQLiteFactRow(label: "Encoding", value: properties.encoding)
            SQLiteFactRow(label: "User version", value: String(properties.userVersion))
            SQLiteFactRow(label: "Application ID", value: String(properties.applicationID) + (properties.applicationIDText.map { " (“\($0)”)" } ?? ""))
            SQLiteFactRow(label: "Schema version", value: String(properties.schemaVersion))
        }
        SQLiteToolSection(title: "Contents", subtitle: "SQLite’s own tables left out") {
            let objects = properties.objects
            SQLiteFactRow(label: "Tables", value: SQLiteDatabasePropertiesModel.tables(objects))
            SQLiteFactRow(label: "Virtual tables", value: objects.virtualTables.formatted()
                + (objects.shadowTables > 0 ? " (with \(SQLiteToolText.count(objects.shadowTables, "shadow table", "shadow tables")))" : ""))
            SQLiteFactRow(label: "Views", value: objects.views.formatted())
            SQLiteFactRow(label: "Indexes", value: objects.indexes.formatted())
            SQLiteFactRow(label: "Triggers", value: objects.triggers.formatted())
        }
    }

    private var sizes: some View {
        SQLiteToolSection(title: "Sizes", subtitle: "each table and index, the biggest first") {
            if let sizeProblem = model.sizeProblem { SQLiteToolNote(text: sizeProblem) }
            if let sizes = model.sizes {
                Table(sizes) {
                    TableColumn("Name") { size in Text(size.name).font(.db(12)).help(size.isIndex ? "An index of \(size.table)" : size.name) }
                    TableColumn("Kind") { size in Text(size.isIndex ? "Index" : "Table").font(.db(12)).foregroundStyle(Theme.textSecondary) }
                        .width(60)
                    TableColumn("Size") { size in Text(SQLiteToolText.bytes(size.size)).font(.db(12)).monospacedDigit() }
                        .width(80)
                    TableColumn("Unused") { size in Text(SQLiteToolText.bytes(size.unused)).font(.db(12)).monospacedDigit() }
                        .width(80)
                    TableColumn("Pages") { size in Text(size.pages.formatted()).font(.db(12)).monospacedDigit() }
                        .width(70)
                }
                .frame(minHeight: 160, idealHeight: min(CGFloat(sizes.count) * 24 + 32, 360))
            }
            HStack(spacing: 8) {
                Button(model.sizes == nil ? "Measure" : "Measure Again") { model.measure() }
                    .disabled(model.isMeasuring)
                if model.isMeasuring { ProgressView().controlSize(.small) }
                Text("Measuring reads every page of the database, which takes a while on a big one.")
                    .font(.db(11)).foregroundStyle(Theme.textTertiary)
            }
        }
    }

    private func library(_ properties: SQLiteDatabaseProperties) -> some View {
        SQLiteToolSection(title: "SQLite", subtitle: "the library PuggleDB includes") {
            SQLiteFactRow(label: "Version", value: properties.sqliteVersion)
            SQLiteFactRow(label: "Source ID", value: properties.sourceID, isCode: true)
            SQLiteFactRow(label: "Compile options", value: properties.compileOptions.joined(separator: " "), isCode: true)
        }
    }
}
