import AppKit
import PuggleDBKit
import SwiftUI

/// What a tab offers Export Items…: what it shows (a table tab's Query or Scan, a console's SELECT) and the items
/// selected in it. A tab's model conforms in its own area's files; with such a tab in front, the sheet offers them.
protocol DynamoDBTransferSource: AnyObject {
    /// What the tab reads now: `.request` for a table tab's Query or Scan, `.statement` for a SELECT; nil for nothing.
    var exportSource: DynamoDBExportSource? { get }
    /// The items selected in it, with what to call them; nil when none is.
    var selectedExportItems: DynamoDBExportSource? { get }
}

/// A table tab offers its Query or Scan as it would run, and the rows selected in it as the views show them (edits
/// applied, items deleted but not yet sent left out).
extension DynamoDBTableTabModel: DynamoDBTransferSource {
    var exportSource: DynamoDBExportSource? {
        if request.operation == .query, request.keyConditionExpression.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
        return .request(request)
    }

    var selectedExportItems: DynamoDBExportSource? {
        let items = selectedRows.filter { $0.state != .deleted }.map(\.item)
        return items.isEmpty ? nil : .items(items, name: table)
    }
}

/// A PartiQL console offers the SELECT that Run would run now (the selection's first statement, else the one at the
/// cursor) as it's sent; nothing for another kind of statement, or one that asks for `?` parameters.
extension DynamoDBConsoleModel: DynamoDBTransferSource {
    var exportSource: DynamoDBExportSource? {
        guard let text = statementAtCursor?.text else { return nil }
        let sent = DynamoDBPartiQLSyntax.sentText(text)
        let statement = DynamoDBPartiQLStatement(sent)
        guard statement.kind == .select, statement.parameterCount == 0 else { return nil }
        return .statement(sent)
    }

    var selectedExportItems: DynamoDBExportSource? { nil }
}

/// Export Items… (File, ⇧⌘X, in a DynamoDB window): a table's items (several tables, a file each), a tab's Query or
/// Scan, a PartiQL SELECT, or the items selected in a tab, written as DynamoDB JSON, plain JSON (numbers kept exact) or
/// CSV, to a file, to a folder under a dated name, or to the clipboard, with a preview of what the first items become.
/// On a provisioned table it keeps to a share of the read capacity. The export runs in Operations, and can be saved as
/// a task.
@MainActor
enum DynamoDBExportSheet {
    /// The sheet opened last, while it's there: for the self-test.
    static weak var shown: DynamoDBExportState?

    /// Opens the sheet on a connection, with `tables` chosen (the explorer's selection) and, when a tab offers them, its
    /// own source and selection.
    @discardableResult
    static func show(connection: DynamoDBOpenConnection, tables: [String], tabSource: DynamoDBExportSource? = nil,
                     selection: DynamoDBExportSource? = nil, over window: NSWindow?) -> DynamoDBExportState? {
        guard connection.session != nil, let app = connection.workspace?.app else { return nil }
        let closer = SheetCloser()
        let state = DynamoDBExportState(connection: connection, tables: tables, tabSource: tabSource, selection: selection, app: app, closer: closer)
        DynamoDBSheets.show(DynamoDBExportView(state: state), title: "Export Items", size: NSSize(width: 900, height: 640), closer: closer, over: window)
        shown = state
        state.refreshPreview(after: .zero)
        return state
    }
}

@MainActor
@Observable
final class DynamoDBExportState {
    enum Scope: Hashable {
        /// Every item of the tables chosen.
        case tables
        /// The tab's Query or Scan, or its SELECT.
        case tab
        /// The items selected in the tab.
        case selection
        /// A PartiQL SELECT typed here.
        case statement
    }

    enum Destination: Hashable {
        case file
        /// A folder: each file named for its table, with the date and time.
        case folder
        case clipboard
    }

    let app: AppModel
    let closer: SheetCloser
    let connection: DynamoDBOpenConnection
    let tabSource: DynamoDBExportSource?
    let selection: DynamoDBExportSource?
    var scope: Scope
    /// The tables chosen, in the connection's order.
    var chosenTables: Set<String>
    var statement: String
    var format: DynamoDBFileFormat = .dynamoDBJSON
    var layout: DynamoDBJSONLayout = .lines
    var pretty = false
    var delimiter = ","
    var csvHeader = true
    /// The CSV's columns, separated by commas; empty finds every attribute (the keys first).
    var columnsText = ""
    var limitsItems = false
    var limit = 1000
    var destination: Destination = .file
    /// Saved as a task with a file, each run writes a file of its own, with the date in its name.
    var datesTaskFiles = false
    /// The share of a provisioned table's read capacity the export uses.
    var capacityShare = 0.5
    private(set) var preview = ""
    private(set) var previewNote: String?
    private(set) var previewItems = 0
    private(set) var isLoadingPreview = false
    private(set) var problem: String?
    @ObservationIgnored private var previewTask: Task<Void, Never>?

    init(connection: DynamoDBOpenConnection, tables: [String], tabSource: DynamoDBExportSource?, selection: DynamoDBExportSource?, app: AppModel,
         closer: SheetCloser) {
        self.connection = connection
        self.tabSource = tabSource
        self.selection = selection
        self.app = app
        self.closer = closer
        chosenTables = Set(tables)
        if case .statement(let text) = tabSource { statement = text } else { statement = "" }
        scope = selection != nil ? .selection : tabSource != nil ? .tab : .tables
        if tables.isEmpty, tabSource == nil, selection == nil, let first = connection.tables?.first { chosenTables = [first] }
        if tables.count > 1 { destination = .folder }
    }

    /// The connection's tables, as ListTables listed them.
    var allTables: [String] { connection.tables ?? [] }

    var orderedTables: [String] { allTables.filter(chosenTables.contains) + chosenTables.subtracting(allTables).sorted() }

    /// What the export reads, a file each.
    var sources: [DynamoDBExportSource] {
        switch scope {
        case .tables: orderedTables.map { .table($0) }
        case .tab: tabSource.map { [$0] } ?? []
        case .selection: selection.map { [$0] } ?? []
        case .statement: statement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : [.statement(statement)]
        }
    }

    var isSeveral: Bool { sources.count > 1 }

    /// The tab's source in words: "The tab’s Query on orders", "The SELECT in the tab".
    var tabSourceTitle: String {
        switch tabSource {
        case .request(let request): "The tab’s \(request.operation.displayName) on \(request.tableName)"
        case .statement: "The tab’s SELECT"
        case .table(let table): "Every item of \(table)"
        case .items(let items, _): items.count == 1 ? "The tab’s item" : "The tab’s \(items.count.formatted()) items"
        case nil: ""
        }
    }

    var selectionTitle: String {
        if case .items(let items, _) = selection { return items.count == 1 ? "The item selected in the tab" : "The \(items.count.formatted()) items selected in the tab" }
        return "The items selected in the tab"
    }

    var options: DynamoDBFileOptions {
        let columns = columnsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return DynamoDBFileOptions(format: format, layout: layout, pretty: pretty, csvDelimiter: delimiter, csvHeader: csvHeader, csvColumns: columns)
    }

    /// The file's name for a source: "orders.json".
    func fileName(_ source: DynamoDBExportSource, dated: Bool = false) -> String {
        DynamoDBSheets.fileName(source.name) + (dated ? " " + DynamoDBSheets.stamp() : "") + "." + format.fileExtension
    }

    /// What the export takes, in a few words, for the operation: "orders", "3 tables", "a Query on orders".
    var summary: String {
        switch scope {
        case .tables: orderedTables.count == 1 ? orderedTables[0] : "\(orderedTables.count) tables"
        case .tab:
            switch tabSource {
            case .request(let request): "a \(request.operation.displayName) on \(request.tableName)"
            default: "a SELECT"
            }
        case .selection: selectionTitle.replacingOccurrences(of: " selected in the tab", with: "").lowercased()
        case .statement: "a SELECT"
        }
    }

    /// Whether the table a source reads is provisioned (so the export keeps to a share of its reads).
    var readsProvisionedTable: Bool {
        sources.contains { source in
            guard let table = source.tableName else { return false }
            guard let described = connection.descriptions[table] else { return false }
            return (described.billingMode ?? "PROVISIONED") == "PROVISIONED" && (described.provisionedThroughput?.readCapacityUnits ?? 0) > 0
        }
    }

    // MARK: Preview

    /// Reads the first items again and writes them in the format, once typing pauses.
    func refreshPreview(after delay: Duration = .milliseconds(300)) {
        previewTask?.cancel()
        guard let session = connection.session else {
            preview = ""
            previewNote = "“\(connection.name)” isn’t connected."
            return
        }
        guard let source = sources.first else {
            preview = ""
            previewNote = scope == .tables ? "Choose a table to export." : "Nothing to export."
            return
        }
        let options = options
        previewTask = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            isLoadingPreview = true
            defer { isLoadingPreview = false }
            do {
                let report = try await DynamoDBExportJob(source: source, options: options, destination: .text, limit: 5).run(on: session)
                guard !Task.isCancelled else { return }
                preview = report.text ?? ""
                previewItems = report.documents
                previewNote = report.documents == 0 ? "No items to show." : nil
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                if connection.noteFailure(error) { return }
                preview = ""
                previewItems = 0
                previewNote = "The preview couldn’t be read: \(OpenConnection.message(error))"
            }
        }
    }

    var previewCaption: String {
        guard previewItems > 0 else { return "" }
        let what = previewItems == 1 ? "The first item" : "The first \(previewItems) items"
        return isSeveral ? what + " of " + (sources.first?.name ?? "") : what
    }

    // MARK: Exporting

    /// Whether it can be exported as chosen; `problem` says why not.
    func check() -> Bool {
        problem = nil
        if connection.session == nil {
            problem = "“\(connection.name)” isn’t connected."
        } else if sources.isEmpty {
            problem = scope == .tables ? "Choose a table to export." : scope == .statement ? "Type a SELECT to export its items." : "There’s nothing to export."
        } else if scope == .statement, DynamoDBPartiQLStatement(statement).kind != .select {
            problem = "Only a SELECT’s items can be exported."
        } else if destination == .clipboard, isSeveral {
            problem = "Several tables go to a folder, a file each."
        } else if limitsItems, limit < 1 {
            problem = "Export at least one item."
        } else if format == .csv, delimiter.count != 1 {
            problem = "The delimiter is one character."
        }
        return problem == nil
    }

    /// Asks where, then starts the export in Operations and closes the sheet.
    func export() {
        guard check() else { return }
        let window = closer.window
        Task {
            if isSeveral || destination == .folder {
                let message = isSeveral
                    ? "Choose the folder to export to. Each table is written to a file of its own, named for the table, with the date and time."
                    : "Choose the folder to export to. The file is named for the table, with the date and time: “\(sources.first.map { fileName($0, dated: true) } ?? "")”."
                guard let folder = await DynamoDBSheets.chooseFolder(prompt: "Export", message: message, over: window) else { return }
                start(inFolder: folder)
            } else if destination == .clipboard {
                start(to: .text)
            } else if let source = sources.first, let url = await DynamoDBSheets.saveFile(named: fileName(source), over: window) {
                start(to: .file(url))
            }
        }
    }

    /// Exports each source into a folder, under a dated name no file there has yet.
    @discardableResult
    func start(inFolder folder: URL) -> [OperationsModel.Operation] {
        guard check(), let session = connection.session else { return [] }
        let operations = sources.map { source in
            run(source, to: .file(Self.unusedFile(in: folder, name: DynamoDBSheets.fileName(source.name), stamp: DynamoDBSheets.stamp(),
                                                  ending: "." + format.fileExtension)), session: session)
        }
        closer.close()
        return operations
    }

    /// Starts the export of the one source in Operations and closes the sheet. Nil when it can't run as chosen.
    @discardableResult
    func start(to destination: ExportDestination) -> OperationsModel.Operation? {
        guard check(), let session = connection.session, let source = sources.first else { return nil }
        let operation = run(source, to: destination, session: session)
        closer.close()
        return operation
    }

    /// A dated file in a folder that no file there has yet: "orders 2026-11-28 14.05.json", else with "2", "3"…
    static func unusedFile(in folder: URL, name: String, stamp: String, ending: String) -> URL {
        var url = folder.appendingPathComponent("\(name) \(stamp)\(ending)", isDirectory: false)
        var number = 2
        while FileManager.default.fileExists(atPath: url.path), number < 1000 {
            url = folder.appendingPathComponent("\(name) \(stamp) \(number)\(ending)", isDirectory: false)
            number += 1
        }
        return url
    }

    private func run(_ source: DynamoDBExportSource, to destination: ExportDestination, session: DynamoDBSession) -> OperationsModel.Operation {
        let options = options
        let limit = limitsItems ? limit : nil
        let share = capacityShare
        let detail = switch destination {
        case .text: "to the clipboard"
        case .file(let url), .folder(let url): "to \(url.lastPathComponent)"
        }
        let title = "Export \(source.name) from \(connection.name)"
        return app.operations.start(title, detail: detail, symbol: "square.and.arrow.up", connections: [connection.id], unit: .dynamoDBItems) { stop, progress in
            var pace: Double?
            if let table = source.tableName, let described = try? await session.client.send(DynamoDBDescribeTableRequest(tableName: table)) {
                pace = DynamoDBCopyJob.readPace(described, share: share)
            }
            return try await DynamoDBExportJob(source: source, options: options, destination: destination, limit: limit, readUnitsPerSecond: pace)
                .run(on: session, stop: stop, progress: progress)
        } finished: { report in
            if case .text = destination, let text = report.text {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            DynamoDBTransferResults.show(report, title: title)
        }
    }

    // MARK: Saving as a task

    /// Whether the export can be a task: items chosen one by one can't be read again.
    var canSaveAsTask: Bool { scope != .selection && destination != .clipboard }

    /// Asks for the folder the task writes in, then saves the export as a task instead of running it.
    func saveAsTask() {
        guard canSaveAsTask else {
            problem = "Items chosen one by one can’t be read again by a task: export a table, a Query or a SELECT."
            return
        }
        guard check() else { return }
        let window = closer.window
        let message = isSeveral || destination == .folder
            ? "Choose the folder the task exports to. Each run writes a file for each table there, with the date and time in its name."
            : "Choose the folder the task writes \(sources.first.map { fileName($0) } ?? "the file") to."
        Task {
            guard let folder = await DynamoDBSheets.chooseFolder(prompt: "Choose", message: message, over: window) else { return }
            saveAsTask(in: folder)
        }
    }

    /// The task the export would be, writing in `folder`.
    func task(in folder: URL) throws -> DynamoDBExportTask {
        let isFolder = isSeveral || destination == .folder
        let url = isFolder ? folder : folder.appendingPathComponent(sources.first.map { fileName($0) } ?? "items.json", isDirectory: false)
        let location = try TaskLocation(url: url, isFolder: isFolder, bookmarksFolder: !isFolder)
        var task = DynamoDBExportTask(connectionID: connection.id, destination: location, options: options, datesFileNames: isFolder || datesTaskFiles,
                                      capacityShare: capacityShare)
        switch scope {
        case .tables: task.tableNames = orderedTables
        case .statement: task.statement = statement
        case .tab:
            switch tabSource {
            case .request(let request): task.request = request
            case .statement(let text): task.statement = text
            case .table(let table): task.tableNames = [table]
            default: break
            }
        case .selection: break
        }
        return task
    }

    /// Saves the export as a task writing in `folder`; `taskName` saves it without asking for a name.
    func saveAsTask(in folder: URL, named taskName: String? = nil) {
        guard check() else { return }
        do {
            let task = try task(in: folder)
            let parent = closer.window?.sheetParent
            closer.close()
            if let taskName {
                app.tasks.save(TaskDefinition(name: taskName, job: .dynamoDBExport(task)))
            } else {
                app.tasks.saveNew(.dynamoDBExport(task), suggestedName: "Export \(summary)", over: parent)
            }
        } catch {
            problem = OpenConnection.message(error)
        }
    }
}

private struct DynamoDBExportView: View {
    @Bindable var state: DynamoDBExportState

    var body: some View {
        VStack(spacing: 0) {
            DynamoDBSheetHeader(title: "Export Items", subtitle: "from \(state.connection.name) · \(state.connection.place)", color: state.connection.color)
            HStack(alignment: .top, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        sourceSection
                        formatSection
                        destinationSection
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(width: 420)
                Divider()
                DynamoDBPreviewPane(title: "Preview", text: state.preview, note: state.previewNote, caption: state.previewCaption,
                                    isLoading: state.isLoadingPreview, wraps: state.format != .csv)
            }
            Divider()
            HStack {
                DynamoDBSheetProblem(text: state.problem)
                Spacer()
                Button("Save as Task…") { state.saveAsTask() }
                    .help(state.canSaveAsTask ? "Save this export to run again from Tasks, now or on a schedule"
                        : "Items chosen one by one, and the clipboard, can’t be a task")
                    .disabled(!state.canSaveAsTask)
                Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                Button("Export…") { state.export() }.keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(minWidth: 800, minHeight: 560)
        .onChange(of: state.scope) { _, _ in state.refreshPreview(after: .zero) }
        .onChange(of: state.chosenTables) { _, _ in state.refreshPreview(after: .zero) }
        .onChange(of: state.statement) { _, _ in state.refreshPreview() }
        .onChange(of: state.format) { _, _ in state.refreshPreview(after: .zero) }
        .onChange(of: state.layout) { _, _ in state.refreshPreview(after: .zero) }
        .onChange(of: state.pretty) { _, _ in state.refreshPreview(after: .zero) }
        .onChange(of: state.delimiter) { _, _ in state.refreshPreview() }
        .onChange(of: state.csvHeader) { _, _ in state.refreshPreview(after: .zero) }
        .onChange(of: state.columnsText) { _, _ in state.refreshPreview() }
    }

    private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Items")
            Picker("Items", selection: $state.scope) {
                Text(state.orderedTables.count > 1 ? "Every item of the tables chosen" : "Every item of a table").tag(DynamoDBExportState.Scope.tables)
                if state.tabSource != nil { Text(state.tabSourceTitle).tag(DynamoDBExportState.Scope.tab) }
                if state.selection != nil { Text(state.selectionTitle).tag(DynamoDBExportState.Scope.selection) }
                Text("The items a PartiQL SELECT returns").tag(DynamoDBExportState.Scope.statement)
            }
            .labelsHidden()
            .pickerStyle(.radioGroup)
            switch state.scope {
            case .tables:
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(state.allTables, id: \.self) { table in
                            Toggle(table, isOn: Binding(get: { state.chosenTables.contains(table) }, set: { on in
                                if on { state.chosenTables.insert(table) } else { state.chosenTables.remove(table) }
                                if state.chosenTables.count > 1, state.destination != .folder { state.destination = .folder }
                            }))
                            .font(.code(12))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 130)
                .padding(.leading, 20)
                .toggleStyle(.checkbox)
                .accessibilityLabel("Tables")
            case .statement:
                TextField("SELECT * FROM \"orders\" WHERE …", text: $state.statement, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .font(.code(12))
                    .lineLimit(2...5)
                    .padding(.leading, 20)
                    .accessibilityLabel("SELECT statement")
            case .tab, .selection:
                EmptyView()
            }
            HStack(spacing: 6) {
                Toggle("Only the first", isOn: $state.limitsItems).toggleStyle(.checkbox)
                TextField("", value: $state.limit, format: .number).textFieldStyle(.roundedBorder).frame(width: 80).disabled(!state.limitsItems)
                    .accessibilityLabel("Most items")
                Text("items").foregroundStyle(Theme.textSecondary)
            }
            .font(.db(12))
            if state.readsProvisionedTable {
                HStack(spacing: 6) {
                    Text("Read capacity to use:").font(.db(12)).foregroundStyle(Theme.textSecondary)
                    DynamoDBCapacitySharePicker(share: $state.capacityShare, label: "Read capacity")
                }
                DynamoDBSheetNote("The table is provisioned: the export keeps to this share of its read capacity, so the table’s own reads aren’t throttled.")
            }
        }
        .font(.db(12))
    }

    private var formatSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle("Format")
            Picker("Format", selection: $state.format) {
                ForEach(DynamoDBFileFormat.allCases, id: \.self) { format in Text(format.displayName).tag(format) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            Text(explanation).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            switch state.format {
            case .dynamoDBJSON, .plainJSON:
                Picker("Layout", selection: $state.layout) {
                    ForEach(DynamoDBJSONLayout.allCases, id: \.self) { layout in Text(layout.displayName).tag(layout) }
                }
                .fixedSize()
                Toggle("Indented, one attribute to a line", isOn: $state.pretty).disabled(state.layout == .lines)
            case .csv:
                FieldRow("Delimiter", width: 70) {
                    Picker("Delimiter", selection: $state.delimiter) {
                        Text("Comma").tag(",")
                        Text("Semicolon").tag(";")
                        Text("Tab").tag("\t")
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                Toggle("A first row naming the columns", isOn: $state.csvHeader)
                FieldRow("Columns", width: 70) {
                    TextField("every attribute, the keys first", text: $state.columnsText).textFieldStyle(.roundedBorder).font(.code(12))
                        .accessibilityLabel("Columns")
                }
                DynamoDBSheetNote("Name the attributes to write, separated by commas, or leave it empty to write every attribute any item has. "
                    + "A string, number or boolean is written as it is, binary as base64, null as an empty cell, and sets, lists and maps as JSON.")
            }
        }
        .toggleStyle(.checkbox)
        .font(.db(12))
    }

    private var explanation: String {
        switch state.format {
        case .dynamoDBJSON: "Each item as DynamoDB writes it, every value with its type (“S”, “N”, “M”…): Import Items… and the AWS tools read it back exactly."
        case .plainJSON: "Each item as ordinary JSON: numbers keep every digit, sets become arrays, binary values base64 text."
        case .csv: "A row for each item and a column for each attribute, for a spreadsheet."
        }
    }

    private var destinationSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Export To")
            Picker("Export to", selection: $state.destination) {
                Text("A file").tag(DynamoDBExportState.Destination.file).disabled(state.isSeveral)
                Text("A folder, under a name with the date and time").tag(DynamoDBExportState.Destination.folder)
                Text("The clipboard").tag(DynamoDBExportState.Destination.clipboard).disabled(state.isSeveral)
            }
            .labelsHidden()
            .pickerStyle(.radioGroup)
            if state.isSeveral {
                DynamoDBSheetNote("Several tables go to a folder, a file for each, named for the table.")
            }
            DynamoDBSheetNote("The export runs in the background: its progress shows in Operations, counted in items.")
            Toggle("Saved as a task, each run writes a file of its own, with the date in its name", isOn: $state.datesTaskFiles)
                .toggleStyle(.checkbox)
                .font(.db(11.5))
                .disabled(state.destination != .file || state.isSeveral)
        }
        .font(.db(12))
    }
}
