import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Exports and Imports tab (Table ▸ Exports and Imports, or the explorer's row of that name): a connection's
/// exports to Amazon S3 (ListExports) and imports from it (ListImports), or one table's exports, newest first, with
/// what DescribeExport or DescribeImport tells of the one selected. A finished export's manifests can be read
/// (Show Manifest…, `DynamoDBManifestSheet`) and its data files imported into a new table (Import This Export…). Export
/// to Amazon S3… and Import from Amazon S3… start new ones.
@MainActor
@Observable
final class DynamoDBS3TabModel: DynamoDBTabModel {
    enum Kind: String, CaseIterable, Identifiable {
        case exports = "Exports"
        case imports = "Imports"

        var id: String { rawValue }
    }

    let connection: DynamoDBOpenConnection
    /// The table whose exports it shows; nil for every table's.
    let table: String?
    @ObservationIgnored weak var hostWindow: NSWindow?
    var kind: Kind = .exports
    private(set) var exports: [DynamoDBExportDescription] = []
    private(set) var imports: [DynamoDBImportDescription] = []
    var selectedExport: String?
    var selectedImport: String?
    /// What DescribeExport or DescribeImport told of the one selected.
    private(set) var exportDetails: DynamoDBExportDescription?
    private(set) var importDetails: DynamoDBImportDescription?
    private(set) var isLoading = false
    private(set) var problem: String?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var detailsTask: Task<Void, Never>?

    init(connection: DynamoDBOpenConnection, table: String?) {
        self.connection = connection
        self.table = table
    }

    /// The identity a connection's (or a table's) Exports and Imports tab opens under.
    static func identity(_ table: String?) -> String {
        "data.s3" + (table.map { "/" + $0 } ?? "")
    }

    var tabTitle: String { table.map { "Exports of \($0)" } ?? "Exports and Imports" }
    var tabSymbol: String { "shippingbox" }
    var tableName: String? { table }

    func refresh() { load() }

    func close() {
        loadTask?.cancel()
        detailsTask?.cancel()
    }

    func makeView(app: AppModel) -> AnyView { AnyView(DynamoDBS3View(model: self)) }

    // MARK: Reading

    /// Lists the exports and imports again (every page, up to a thousand of each).
    func load() {
        loadTask?.cancel()
        guard let session = connection.session else {
            problem = "“\(connection.name)” isn’t connected."
            return
        }
        isLoading = true
        problem = nil
        let table = table
        let connection = connection
        loadTask = Task {
            defer { isLoading = false }
            do {
                var tableARN: String?
                if let table {
                    tableARN = await connection.description(of: table)?.tableARN
                }
                var listedExports: [DynamoDBExportDescription] = []
                var token: String?
                repeat {
                    let page = try await session.client.send(DynamoDBListExportsRequest(tableARN: tableARN, nextToken: token))
                    listedExports += page.exports
                    token = page.nextToken
                } while token != nil && listedExports.count < 1000 && !Task.isCancelled
                var listedImports: [DynamoDBImportDescription] = []
                if table == nil {
                    token = nil
                    repeat {
                        let page = try await session.client.send(DynamoDBListImportsRequest(nextToken: token))
                        listedImports += page.imports
                        token = page.nextToken
                    } while token != nil && listedImports.count < 1000 && !Task.isCancelled
                }
                guard !Task.isCancelled else { return }
                exports = listedExports.sorted { ($0.startTime ?? .distantPast) > ($1.startTime ?? .distantPast) }
                imports = listedImports.sorted { ($0.startTime ?? .distantPast) > ($1.startTime ?? .distantPast) }
                if let selected = selectedExport, !exports.contains(where: { $0.exportARN == selected }) { selectedExport = nil }
                if let selected = selectedImport, !imports.contains(where: { $0.importARN == selected }) { selectedImport = nil }
                readDetails()
            } catch is CancellationError {
                return
            } catch {
                if connection.noteFailure(error) { return }
                problem = OpenConnection.message(error)
            }
        }
    }

    /// Reads what DescribeExport or DescribeImport tells of the one selected.
    func readDetails() {
        detailsTask?.cancel()
        guard let session = connection.session else { return }
        let kind = kind
        let exportARN = selectedExport
        let importARN = selectedImport
        detailsTask = Task {
            do {
                switch kind {
                case .exports:
                    guard let exportARN else {
                        exportDetails = nil
                        return
                    }
                    let described = try await session.client.send(DynamoDBDescribeExportRequest(exportARN: exportARN))
                    guard !Task.isCancelled else { return }
                    exportDetails = described
                case .imports:
                    guard let importARN else {
                        importDetails = nil
                        return
                    }
                    let described = try await session.client.send(DynamoDBDescribeImportRequest(importARN: importARN))
                    guard !Task.isCancelled else { return }
                    importDetails = described
                }
            } catch is CancellationError {
                return
            } catch {
                if connection.noteFailure(error) { return }
                problem = OpenConnection.message(error)
            }
        }
    }

    /// The export selected, as DescribeExport last told of it.
    var selectedExportDetails: DynamoDBExportDescription? {
        guard let selectedExport, let details = exportDetails, details.exportARN == selectedExport else { return nil }
        return details
    }

    var selectedImportDetails: DynamoDBImportDescription? {
        guard let selectedImport, let details = importDetails, details.importARN == selectedImport else { return nil }
        return details
    }

    func dismissProblem() {
        problem = nil
    }

    // MARK: Acting on one

    /// Show Manifest…: the selected export's manifests and data files.
    func showManifest() {
        guard let export = selectedExportDetails, export.exportStatus == "COMPLETED" else { return }
        DynamoDBManifestSheet.show(connection: connection, export: export, over: hostWindow)
    }

    /// Import This Export…: the Import from Amazon S3 sheet, reading the selected export's data files.
    func importSelectedExport() {
        guard let export = selectedExportDetails, export.exportStatus == "COMPLETED", let source = DynamoDBImportSettings.source(of: export) else { return }
        let format = export.exportFormat.flatMap(DynamoDBS3DataFormat.init(rawValue:)) ?? .dynamoDBJSON
        DynamoDBS3ImportSheet.show(connection: connection, source: source, format: format, compression: "GZIP", likeTable: export.tableName,
                                   bucketOwner: export.s3BucketOwner, over: hostWindow)
    }
}

private struct DynamoDBS3View: View {
    @Bindable var model: DynamoDBS3TabModel

    var body: some View {
        VStack(spacing: 0) {
            bar
            Divider()
            if let problem = model.problem {
                NoticeBar(text: problem) { model.dismissProblem() }
                Divider()
            }
            HSplitView {
                list.frame(minWidth: 440)
                details.frame(minWidth: 260, idealWidth: 320)
            }
        }
        .onAppear { if model.exports.isEmpty && model.imports.isEmpty { model.load() } }
        .onChange(of: model.selectedExport) { _, _ in model.readDetails() }
        .onChange(of: model.selectedImport) { _, _ in model.readDetails() }
        .onChange(of: model.kind) { _, _ in model.readDetails() }
    }

    private var bar: some View {
        HStack(spacing: 6) {
            ColorDot(color: Theme.connectionColor(model.connection.color), size: 8)
            Text(model.connection.name).font(.db(12)).foregroundStyle(Theme.textSecondary)
            if let table = model.table {
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary)
                Text(table).font(.code(12, .semibold))
            }
            if model.table == nil {
                Picker("Show", selection: $model.kind) {
                    ForEach(DynamoDBS3TabModel.Kind.allCases) { kind in Text(kind.rawValue).tag(kind) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            if model.isLoading { ProgressView().controlSize(.small) }
            Spacer()
            BarButton(title: "Export…", symbol: "square.and.arrow.up.on.square", help: "Export a table to Amazon S3", isProminent: true,
                      isDisabled: model.connection.session == nil) {
                DynamoDBS3ExportSheet.show(connection: model.connection, table: model.table, over: model.hostWindow)
            }
            if model.table == nil {
                BarButton(title: "Import…", symbol: "square.and.arrow.down.on.square", help: "Make a table from files in Amazon S3",
                          isDisabled: model.connection.session == nil || model.connection.isReadOnly) {
                    DynamoDBS3ImportSheet.show(connection: model.connection, over: model.hostWindow)
                }
            }
            BarButton(symbol: "arrow.clockwise", help: "List them again", isDisabled: model.isLoading) { model.load() }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(Theme.bar)
    }

    @ViewBuilder private var list: some View {
        switch model.kind {
        case .exports:
            if model.exports.isEmpty {
                EmptyStateView(symbol: "shippingbox", title: model.isLoading ? "Reading Exports…" : "No Exports",
                               message: "An export writes a table, as it was at a time, to an Amazon S3 bucket. It needs point-in-time recovery.")
            } else {
                Table(model.exports, selection: $model.selectedExport) {
                    TableColumn("Table") { export in Text(export.tableName ?? "—").font(.code(12)) }
                    TableColumn("Started") { export in Text(DynamoDBBackupText.time(export.startTime)) }
                    TableColumn("Type") { export in Text(export.exportType.flatMap(DynamoDBExportType.init(rawValue:))?.displayName ?? "—") }
                        .width(min: 70, ideal: 90)
                    TableColumn("Status") { export in Text(export.exportStatus).foregroundStyle(DynamoDBBackupText.color(export.exportStatus)) }
                        .width(min: 80, ideal: 100)
                    TableColumn("ID") { export in Text(export.exportID).font(.code(11)).foregroundStyle(Theme.textSecondary) }
                }
                .font(.db(12))
            }
        case .imports:
            if model.imports.isEmpty {
                EmptyStateView(symbol: "shippingbox", title: model.isLoading ? "Reading Imports…" : "No Imports",
                               message: "An import makes a new table from DynamoDB JSON, Amazon Ion or CSV files in an Amazon S3 bucket.")
            } else {
                Table(model.imports, selection: $model.selectedImport) {
                    TableColumn("Table") { item in Text(item.tableName ?? "—").font(.code(12)) }
                    TableColumn("Started") { item in Text(DynamoDBBackupText.time(item.startTime)) }
                    TableColumn("Status") { item in Text(item.importStatus).foregroundStyle(DynamoDBBackupText.color(item.importStatus)) }
                        .width(min: 80, ideal: 100)
                    TableColumn("Items") { item in Text(item.importedItemCount.map { $0.formatted() } ?? "—") }.width(min: 60, ideal: 80)
                }
                .font(.db(12))
            }
        }
    }

    private var details: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                switch model.kind {
                case .exports: exportDetails
                case .imports: importDetails
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.surface)
    }

    @ViewBuilder private var exportDetails: some View {
        if let export = model.selectedExportDetails {
            Text(export.tableName ?? export.exportID).font(.code(13, .semibold)).textSelection(.enabled)
            fact("Status", export.exportStatus + (export.failureCode.map { " (\($0))" } ?? ""))
            if let message = export.failureMessage { fact("Why", message) }
            fact("To", export.s3Bucket.map { DynamoDBS3Location(bucket: $0, key: export.s3Prefix ?? "").url } ?? "—")
            fact("Format", export.exportFormat.flatMap(DynamoDBS3DataFormat.init(rawValue:))?.displayName ?? "—")
            if export.exportType == DynamoDBExportType.incremental.rawValue {
                fact("Changes", DynamoDBBackupText.time(export.incrementalFrom) + " to " + DynamoDBBackupText.time(export.incrementalTo))
                fact("View", export.incrementalView == "NEW_IMAGE" ? "New images" : "New and old images")
            } else {
                fact("As at", DynamoDBBackupText.time(export.exportTime))
            }
            fact("Started", DynamoDBBackupText.time(export.startTime))
            fact("Ended", DynamoDBBackupText.time(export.endTime))
            fact("Items", export.itemCount.map { $0.formatted() } ?? "—")
            fact("Billed size", DynamoDBBackupText.size(export.billedSizeBytes))
            fact("Encryption", export.s3SseAlgorithm.map { $0 + (export.s3SseKmsKeyID.map { " · " + $0 } ?? "") } ?? "—")
            fact("ARN", export.exportARN)
            if export.exportStatus == "COMPLETED" {
                HStack {
                    Button("Show Manifest…") { model.showManifest() }
                    Button("Import This Export…") { model.importSelectedExport() }
                        .disabled(model.connection.isReadOnly || export.exportType == DynamoDBExportType.incremental.rawValue)
                }
                .padding(.top, 4)
            }
        } else {
            Text(model.selectedExport == nil ? "Select an export to see where it went and what it holds." : "Reading…")
                .font(.db(12)).foregroundStyle(Theme.textSecondary)
        }
    }

    @ViewBuilder private var importDetails: some View {
        if let item = model.selectedImportDetails {
            Text(item.tableName ?? "—").font(.code(13, .semibold)).textSelection(.enabled)
            fact("Status", item.importStatus + (item.failureCode.map { " (\($0))" } ?? ""))
            if let message = item.failureMessage { fact("Why", message) }
            fact("From", item.s3Bucket.map { DynamoDBS3Location(bucket: $0, key: item.s3KeyPrefix ?? "").url } ?? "—")
            fact("Format", (item.inputFormat.flatMap(DynamoDBS3DataFormat.init(rawValue:))?.displayName ?? "—")
                + (item.inputCompressionType.map { $0 == "NONE" ? "" : ", " + $0 } ?? ""))
            fact("Started", DynamoDBBackupText.time(item.startTime))
            fact("Ended", DynamoDBBackupText.time(item.endTime))
            fact("Items read", item.processedItemCount.map { $0.formatted() } ?? "—")
            fact("Items imported", item.importedItemCount.map { $0.formatted() } ?? "—")
            fact("Errors", item.errorCount.map { $0.formatted() } ?? "—")
            if let logs = item.cloudWatchLogGroupARN { fact("Amazon CloudWatch log group", logs) }
            fact("ARN", item.importARN)
        } else {
            Text(model.selectedImport == nil ? "Select an import to see what it read and made." : "Reading…")
                .font(.db(12)).foregroundStyle(Theme.textSecondary)
        }
    }

    private func fact(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.db(10.5, .semibold)).foregroundStyle(Theme.textTertiary)
            Text(value.isEmpty ? "—" : value).font(.db(12)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Show Manifest… (an export in the Exports and Imports tab): the export's summary manifest and files manifest, read
/// from Amazon S3 with the connection's keys, and the first records of the data file selected. A full export's records
/// are items; an incremental export's are changes, each with its keys and its new and old images.
@MainActor
enum DynamoDBManifestSheet {
    /// The sheet opened last, while it's there: for the self-test.
    static weak var shown: DynamoDBManifestState?

    @discardableResult
    static func show(connection: DynamoDBOpenConnection, export: DynamoDBExportDescription, over window: NSWindow?) -> DynamoDBManifestState? {
        guard let session = connection.session, let location = export.manifestLocation else { return nil }
        let closer = SheetCloser()
        let state = DynamoDBManifestState(client: session.client, export: export, location: location, closer: closer)
        DynamoDBSheets.show(DynamoDBManifestView(state: state), title: "Export Manifest", size: NSSize(width: 860, height: 600), closer: closer, over: window)
        shown = state
        Task { await state.load() }
        return state
    }
}

@MainActor
@Observable
final class DynamoDBManifestState {
    let client: DynamoDBClient
    let export: DynamoDBExportDescription
    /// The summary manifest's place in the bucket.
    let location: DynamoDBS3Location
    let closer: SheetCloser
    private(set) var manifest: DynamoDBExportManifest?
    var selectedFile: String? {
        didSet { if oldValue != selectedFile { Task { await readFile() } } }
    }
    /// The first records of the file selected, as DynamoDB JSON.
    private(set) var recordsText = ""
    private(set) var recordsNote: String?
    private(set) var isLoading = false
    private(set) var isReadingFile = false
    private(set) var problem: String?
    /// How many records of a file the sheet shows.
    static let shownRecords = 50

    init(client: DynamoDBClient, export: DynamoDBExportDescription, location: DynamoDBS3Location, closer: SheetCloser) {
        self.client = client
        self.export = export
        self.location = location
        self.closer = closer
    }

    /// Reads the manifests, and the first data file's records.
    func load() async {
        isLoading = true
        problem = nil
        defer { isLoading = false }
        do {
            manifest = try await DynamoDBExportManifest.read(location, with: DynamoDBS3Reader(client: client))
            if selectedFile == nil { selectedFile = manifest?.files.first(where: { $0.itemCount > 0 })?.id ?? manifest?.files.first?.id }
        } catch {
            problem = OpenConnection.message(error)
        }
    }

    /// Reads the selected data file from Amazon S3, and its first records.
    func readFile() async {
        guard let manifest, let key = selectedFile, let file = manifest.files.first(where: { $0.id == key }) else {
            recordsText = ""
            return
        }
        isReadingFile = true
        recordsNote = nil
        defer { isReadingFile = false }
        do {
            let data = try await DynamoDBS3Reader(client: client).object(DynamoDBS3Location(bucket: manifest.s3Bucket ?? location.bucket, key: file.dataFileS3Key))
            let name = file.name
            let limit = Self.shownRecords
            let records = try await offMain { try DynamoDBExportData.records(in: data, name: name, limit: limit) }
            guard selectedFile == key else { return }
            recordsText = records.map(Self.text).joined(separator: "\n")
            recordsNote = records.isEmpty ? "The file has no records." : (file.itemCount > records.count
                ? "The first \(records.count.formatted()) of \(file.itemCount.formatted()) records." : nil)
        } catch {
            guard selectedFile == key else { return }
            recordsText = ""
            recordsNote = OpenConnection.message(error)
        }
    }

    func dismissProblem() {
        problem = nil
    }

    /// A record as a line: a full export's item, or an incremental export's change.
    static func text(_ record: DynamoDBExportRecord) -> String {
        if let item = record.item { return item.dynamoDBJSON() }
        var parts: [String] = []
        if let keys = record.keys { parts.append("Keys " + keys.dynamoDBJSON()) }
        if let new = record.newImage { parts.append("New " + new.dynamoDBJSON()) }
        if let old = record.oldImage { parts.append("Old " + old.dynamoDBJSON()) }
        if record.isDeletion { parts.append("(deleted)") }
        return parts.joined(separator: "  ")
    }
}

private struct DynamoDBManifestView: View {
    @Bindable var state: DynamoDBManifestState

    var body: some View {
        VStack(spacing: 0) {
            DynamoDBSheetHeader(title: "Export Manifest", subtitle: state.location.url)
            Divider()
            if let problem = state.problem {
                NoticeBar(text: problem) { state.dismissProblem() }
                Divider()
            }
            HSplitView {
                VStack(alignment: .leading, spacing: 0) {
                    summary.padding(12)
                    Divider()
                    files
                }
                .frame(minWidth: 300, idealWidth: 340)
                DynamoDBPreviewPane(title: state.selectedFile.map { $0.split(separator: "/").last.map(String.init) ?? $0 } ?? "Records",
                                    text: state.recordsText, note: state.recordsNote, isLoading: state.isReadingFile, wraps: false)
                    .frame(minWidth: 360)
            }
            Divider()
            HStack {
                Spacer()
                Button("Done") { state.closer.close() }.keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(minWidth: 700, minHeight: 440)
    }

    @ViewBuilder private var summary: some View {
        if let manifest = state.manifest {
            VStack(alignment: .leading, spacing: 4) {
                line("Format", manifest.outputFormat.flatMap(DynamoDBS3DataFormat.init(rawValue:))?.displayName ?? manifest.outputFormat ?? "—")
                line("Type", manifest.isIncremental ? "Incremental (\(manifest.outputView == "NEW_IMAGE" ? "new images" : "new and old images"))" : "Full")
                if manifest.isIncremental {
                    line("Changes", DynamoDBBackupText.time(manifest.exportFromTime) + " to " + DynamoDBBackupText.time(manifest.exportToTime))
                } else {
                    line("As at", DynamoDBBackupText.time(manifest.exportTime))
                }
                line("Items", manifest.itemCount.map { $0.formatted() } ?? "—")
                line("Billed size", DynamoDBBackupText.size(manifest.billedSizeBytes))
                line("Files", manifest.files.count.formatted())
                line("Manifest version", manifest.version ?? "—")
            }
            .font(.db(12))
        } else {
            HStack {
                if state.isLoading { ProgressView().controlSize(.small) }
                Text(state.isLoading ? "Reading the manifests…" : "The manifests weren’t read.").font(.db(12)).foregroundStyle(Theme.textSecondary)
            }
        }
    }

    private var files: some View {
        List(state.manifest?.files ?? [], selection: $state.selectedFile) { file in
            HStack {
                Text(file.name).font(.code(11.5)).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(file.itemCount == 1 ? "1 item" : "\(file.itemCount.formatted()) items").font(.db(11)).foregroundStyle(Theme.textSecondary)
            }
            .help(file.dataFileS3Key + (file.md5Checksum.map { "\nMD5 " + $0 } ?? ""))
            .tag(file.id)
        }
        .listStyle(.inset)
    }

    private func line(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).foregroundStyle(Theme.textTertiary).frame(width: 110, alignment: .trailing)
            Text(value).textSelection(.enabled)
        }
    }
}
