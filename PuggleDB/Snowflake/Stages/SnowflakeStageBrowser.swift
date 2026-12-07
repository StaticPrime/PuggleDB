import AppKit
import Observation
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// A row of the stage browser: a folder or a file.
struct SnowflakeStageBrowserRow: Identifiable, Hashable {
    /// Its path in the stage: a folder's ends with "/".
    let id: String
    let name: String
    let isFolder: Bool
    let size: Int64
    let lastModified: Date?
    let md5: String
    /// A folder's files, in its folders too.
    let fileCount: Int

    init(folder: SnowflakeStageFolder) {
        id = folder.path
        name = folder.name
        isFolder = true
        size = folder.size
        lastModified = folder.lastModified
        md5 = ""
        fileCount = folder.fileCount
    }

    init(file: SnowflakeStageFile) {
        id = file.path
        name = file.name
        isFolder = false
        size = file.size
        lastModified = file.lastModified
        md5 = file.md5
        fileCount = 1
    }
}

/// The stage browser: one stage's files (the user's `@~`, a table's `@%TABLE` or a named stage), a folder at a time,
/// read with LIST, which needs no warehouse. Folders are the paths files share up to a slash; a pattern (a regular
/// expression, as LIST takes it) narrows what's listed. Rows can be removed (REMOVE, shown first), a file's first rows
/// previewed in a console, files loaded into a table and rows unloaded into the folder (COPY), and a named stage's
/// directory table refreshed; Upload Files… and Download… are the Files area's (`SnowflakeStageFileTransferring`).
@Observable
final class SnowflakeStageBrowserModel: RelationalTabModel {
    let connection: RelationalOpenConnection
    let stage: SnowflakeStageLocation.Stage
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// A named stage's facts (SHOW STAGES); nil for the user's or a table's stage, and until read.
    private(set) var info: SnowflakeStageInfo?
    /// The folder shown ("" for the stage's top).
    private(set) var folder = ""
    /// What's in it; nil until it's read.
    private(set) var listing: SnowflakeStageListing?
    /// The pattern being typed, and the one the listing was read with.
    var pattern = ""
    private(set) var listedPattern = ""
    private(set) var isLoading = false
    private(set) var problem: String?
    /// What the last change did ("Removed 2 files.").
    var notice: String?
    /// The selected rows' ids (paths).
    var selection: Set<String> = []
    /// The folder LIST was run for, and every file under it it found.
    @ObservationIgnored private var listedFolder: String?
    @ObservationIgnored private var listedFiles: [SnowflakeStageFile] = []
    @ObservationIgnored private var listedIsPartial = false
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The session's database and schema, where names typed in a COPY from the user's stage resolve.
    @ObservationIgnored private var sessionSchema: (database: String, schema: String)?

    init(connection: RelationalOpenConnection, stage: SnowflakeStageLocation.Stage, info: SnowflakeStageInfo? = nil, folder: String = "") {
        self.connection = connection
        self.stage = stage
        self.info = info
        self.folder = SnowflakeStageLocation(stage, path: folder.isEmpty || folder.hasSuffix("/") ? folder : folder + "/").path
    }

    /// "snowflake.stage:@SHOP.PUBLIC.RAW".
    static func identity(of stage: SnowflakeStageLocation.Stage) -> String {
        "snowflake.stage:" + SnowflakeStageLocation(stage).stageReference
    }

    var tabArea: RelationalTabArea { .tool }
    var tabTitle: String { SnowflakeStageLocation(stage).displayName }
    var tabSymbol: String { "tray.full" }
    var tabIdentity: String? { Self.identity(of: stage) }

    func makeView(app: AppModel) -> AnyView { AnyView(SnowflakeStageBrowserView(model: self)) }

    func refresh() {
        listedFolder = nil
        load()
    }

    func close() {
        task?.cancel()
    }

    /// The folder shown, as a location.
    var location: SnowflakeStageLocation { SnowflakeStageLocation(stage, path: folder) }

    /// The database LIST runs in: the stage's, or none for the user's.
    var database: String { stage.object?.database ?? "" }

    /// The Snowflake window the tab is in.
    var windowController: SnowflakeWindowController? { hostWindow?.windowController as? SnowflakeWindowController }

    // MARK: Reading

    /// Reads the folder: from what was listed already when it's under the folder LIST was run for (with the same
    /// pattern, and all of it read), else with LIST.
    func load() {
        task?.cancel()
        task = Task { await read() }
    }

    /// Reads the folder; whether it did.
    @discardableResult
    func read() async -> Bool {
        if let listedFolder, folder.hasPrefix(listedFolder), pattern == listedPattern, !listedIsPartial {
            listing = SnowflakeStageListing(files: listedFiles, in: folder, isPartial: false)
            return true
        }
        guard let session = connection.snowflakeSession else {
            problem = SnowflakeStageText.notConnected(connection)
            return false
        }
        isLoading = true
        defer { isLoading = false }
        do {
            if case .named(let ref) = stage, info == nil {
                info = try await SnowflakeStages.info(ref, session: session)
            }
            if stage == .user, sessionSchema == nil {
                let context = await session.context
                sessionSchema = (context.database, context.schema)
            }
            let pattern = self.pattern
            let (files, isPartial) = try await SnowflakeStageFiles.list(location, url: info?.url, pattern: pattern, session: session, database: database)
            try Task.checkCancellation()
            listedFolder = folder
            listedFiles = files
            listedIsPartial = isPartial
            listedPattern = pattern
            listing = SnowflakeStageListing(files: files, in: folder, isPartial: isPartial)
            selection = selection.filter { id in rows.contains { $0.id == id } }
            problem = nil
            return true
        } catch is CancellationError {
            return false
        } catch {
            if connection.noteFailure(error) { return false }
            problem = SnowflakeStageText.message(error)
            return false
        }
    }

    /// The rows shown: folders, then files.
    var rows: [SnowflakeStageBrowserRow] {
        guard let listing else { return [] }
        return listing.folders.map(SnowflakeStageBrowserRow.init(folder:)) + listing.files.map(SnowflakeStageBrowserRow.init(file:))
    }

    /// What the folder holds, in words: "12 files in 3 folders, 4.2 MB".
    var summary: String {
        guard let listing else { return "" }
        var text = SnowflakeStageText.count(listing.totalFiles, "file", "files")
        if !listing.folders.isEmpty { text += " in " + SnowflakeStageText.count(listing.folders.count + (listing.files.isEmpty ? 0 : 1), "folder", "folders") }
        text += ", " + SnowflakeStageText.bytes(listing.totalSize)
        if listing.isPartial { text += " (the first \(SnowflakeStageFiles.listLimit.formatted()) files)" }
        return text
    }

    // MARK: Moving around

    /// Opens a folder of the stage ("" for its top).
    func open(folder path: String) {
        folder = SnowflakeStageLocation(stage, path: path.isEmpty || path.hasSuffix("/") ? path : path + "/").path
        selection = []
        notice = nil
        load()
    }

    /// Opens the folder a row is, or the one it's in.
    func open(_ row: SnowflakeStageBrowserRow) {
        if row.isFolder { open(folder: row.id) }
    }

    /// The folder the one shown is in.
    func openEnclosingFolder() {
        guard let parent = location.parent else { return }
        open(folder: parent.path)
    }

    /// Reads the folder again with the pattern typed.
    func applyPattern() {
        listedFolder = nil
        load()
    }

    // MARK: Selection

    /// The selected files and folders; with `ids` given (a context menu's rows), those.
    func chosen(_ ids: Set<String>? = nil) -> (files: [SnowflakeStageFile], folders: [String]) {
        let ids = ids ?? selection
        let files = (listing?.files ?? []).filter { ids.contains($0.path) }
        let folders = (listing?.folders ?? []).map(\.path).filter { ids.contains($0) }
        return (files, folders)
    }

    /// Where Upload Files… and Download… work: the folder shown, and the rows chosen in it.
    func fileTarget(_ ids: Set<String>? = nil) -> SnowflakeStageFileTarget {
        let (files, folders) = chosen(ids)
        return SnowflakeStageFileTarget(connection: connection, folder: location, files: files, folders: folders, browser: self)
    }

    /// The selected file, when one file (and nothing else) is.
    func singleFile(_ ids: Set<String>? = nil) -> SnowflakeStageFile? {
        let (files, folders) = chosen(ids)
        return files.count == 1 && folders.isEmpty ? files.first : nil
    }

    /// Copies the chosen rows' locations, as SQL writes them, one a line.
    func copyLocations(_ ids: Set<String>? = nil) {
        let (files, folders) = chosen(ids)
        let locations = folders.map { location.at($0).sql } + files.map { location.at($0.path).sql }
        guard !locations.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(locations.joined(separator: "\n"), forType: .string)
    }

    // MARK: Changing

    /// Whether files can be removed: connected, and not read-only.
    var canChange: Bool { connection.snowflakeSession != nil && !connection.isReadOnly }

    /// Remove…: REMOVE of the chosen files and folders, shown first.
    func removeChosen(_ ids: Set<String>? = nil) {
        let (files, folders) = chosen(ids)
        guard canChange, !files.isEmpty || !folders.isEmpty, let runner = SnowflakeStageChangeRunner(connection) else { return }
        let statements = SnowflakeStageFiles.removeStatements(files: files, folders: folders, in: stage)
        let folderFiles = (listing?.folders ?? []).filter { folders.contains($0.path) }.reduce(0) { $0 + $1.fileCount }
        let count = files.count + folderFiles
        let what: String = switch (files.count, folders.count) {
        case (1, 0): "“\(files[0].name)”"
        case (0, 1): "the folder “\(SnowflakeStageLocation(stage, path: folders[0]).name)”"
        default: SnowflakeStageText.count(files.count + folders.count, "item", "items")
        }
        let review = RelationalChangeState(
            title: "Remove \(what) from \(SnowflakeStageLocation(stage).displayName)?",
            message: "REMOVE deletes " + SnowflakeStageText.count(count, "file", "files") + " from the stage for good"
                + (info?.isExternal == true ? ", in the cloud storage its URL names." : ": a stage keeps no copies.")
                + (folders.isEmpty ? "" : " A folder goes with every file under it, also those LIST didn’t show (a pattern hides some)."),
            actionTitle: "Remove", isDestructive: true, connection: runner,
            change: RelationalChange(statements: statements, mode: .eachOnItsOwn, database: database))
        review.onDone = { [weak self, weak runner] in
            guard let self else { return }
            let removed = (runner?.lastResults ?? []).reduce(0) { $0 + SnowflakeStageFiles.removedCount(columns: $1.columns.map(\.name), rows: $1.rows) }
            notice = "Removed " + SnowflakeStageText.count(removed, "file", "files") + "."
            selection = []
            refresh()
        }
        review.onPartlyApplied = { [weak self] in self?.refresh() }
        review.present(over: hostWindow)
    }

    /// Whether the stage has a directory table to refresh.
    var hasDirectoryTable: Bool { info?.hasDirectoryTable == true }

    /// Refresh Directory Table: ALTER STAGE … REFRESH, for the folder shown (or the whole stage at its top), shown first.
    func refreshDirectoryTable() {
        guard case .named(let ref) = stage, canChange, let runner = SnowflakeStageChangeRunner(connection) else { return }
        let review = RelationalChangeState(
            title: "Refresh the directory table of \(SnowflakeStageLocation(stage).displayName)?",
            message: folder.isEmpty ? "The directory table reads the stage’s files again, adding new ones and dropping those that are gone."
                : "The directory table reads the files under \(folder) again, adding new ones and dropping those that are gone.",
            actionTitle: "Refresh", connection: runner,
            change: RelationalChange(statements: [SnowflakeStageFiles.refreshSQL(ref, subpath: folder)], mode: .eachOnItsOwn, database: database))
        review.onDone = { [weak self, weak runner] in
            guard let self, let result = runner?.lastResults.last else { return }
            notice = "Directory table refreshed: " + SnowflakeStageFiles.refreshSummary(columns: result.columns.map(\.name), rows: result.rows)
        }
        review.present(over: hostWindow)
    }

    // MARK: Reading files and COPY

    /// The schema names typed in a COPY resolve in: the stage's, or the session's for the user's stage.
    private var schema: (database: String, schema: String) {
        if let object = stage.object { return (object.database, object.schema) }
        return sessionSchema ?? (connection.initialDatabase, "PUBLIC")
    }

    /// What Load into Table… and Unload Here… start with: this stage, the folder shown, and the files chosen in it (one
    /// folder chosen alone is the folder loaded).
    func copyTarget(_ ids: Set<String>? = nil) -> SnowflakeCopyTarget {
        let (files, folders) = chosen(ids)
        let (database, schema) = self.schema
        var target = SnowflakeCopyTarget(connection: connection, database: database, schema: schema, table: "", stage: .user, path: folder)
        switch stage {
        case .user:
            break
        case .table(let ref):
            target.table = SnowflakeDialect().quoteIdentifier(ref.name)
            target.stage = .tableOwn
        case .named(let ref):
            target.stage = .named(ref)
        }
        if files.isEmpty, folders.count == 1 {
            target.path = folders[0]
        } else {
            target.files = files.map { String($0.path.dropFirst(folder.count)) }
        }
        return target
    }

    /// Preview File…: the chosen file's first rows, in a console, once the sheet says how to read it.
    func preview(_ ids: Set<String>? = nil) {
        guard let file = singleFile(ids), connection.snowflakeSession != nil else { return }
        SnowflakeStagePreviewForm.present(location.at(file.path), on: connection, over: hostWindow)
    }

    /// Load into Table…: COPY INTO a table from the chosen files (or the folder shown).
    func load(_ ids: Set<String>? = nil) {
        guard canChange else { return }
        let target = copyTarget(ids)
        SnowflakeCopySheets.load(intoTable: target.table, stage: target.stage, path: target.path, files: target.files, database: target.database,
                                 schema: target.schema, on: connection, over: hostWindow)
    }

    /// Unload Rows Here…: COPY INTO the folder shown from a table, a view or a query.
    func unloadHere() {
        guard canChange else { return }
        let target = copyTarget([])
        SnowflakeCopySheets.unload(table: target.table, stage: target.stage, path: folder, database: target.database, schema: target.schema, on: connection,
                                   over: hostWindow)
    }

    // MARK: Files

    /// The Files area, once it's there.
    var transfers: (any SnowflakeStageFileTransferring)? { windowController }

    func upload(_ urls: [URL]? = nil) {
        transfers?.uploadFiles(urls, to: fileTarget([]))
    }

    func download(_ ids: Set<String>? = nil) {
        transfers?.downloadFiles(fileTarget(ids))
    }
}

// MARK: - The view

struct SnowflakeStageBrowserView: View {
    @Bindable var model: SnowflakeStageBrowserModel
    @State private var isDropTarget = false

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), database: model.stage.object?.database,
                                 item: (symbol: "tray.full", name: SnowflakeStageLocation(model.stage).stageReference), tool: "Stage") {
                BarButton(symbol: "arrow.clockwise", help: "List the folder’s files again (⌘R)") { model.refresh() }
            }
            Divider()
            pathBar
            Divider()
            if let problem = model.problem {
                SnowflakeStageNote(text: problem)
                Divider()
            }
            if let notice = model.notice {
                SnowflakeStageNote(text: notice, isError: false) { model.notice = nil }
                Divider()
            }
            content
        }
        .background(Theme.surface)
        .task { if model.listing == nil { await model.read() } }
    }

    // MARK: The path and the pattern

    private var pathBar: some View {
        HStack(spacing: 4) {
            ForEach(Array(model.location.folderChain.enumerated()), id: \.offset) { index, folder in
                if index > 0 { Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary) }
                Button(index == 0 ? SnowflakeStageLocation(model.stage).displayName : folder.name) { model.open(folder: folder.path) }
                    .buttonStyle(.plain)
                    .font(.code(12, index == model.location.folderChain.count - 1 ? .semibold : .regular))
                    .foregroundStyle(index == model.location.folderChain.count - 1 ? Theme.textPrimary : Theme.accentText)
                    .help(folder.sql)
            }
            if let info = model.info {
                Text(Self.facts(info)).font(.db(11)).foregroundStyle(Theme.textTertiary).lineLimit(1).truncationMode(.middle).padding(.leading, 8)
                    .help(info.url.isEmpty ? info.kindName : info.url)
            }
            Spacer(minLength: 12)
            if model.isLoading { ProgressView().controlSize(.small) }
            Text(model.summary).font(.db(11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
            TextField("Pattern: .*[.]csv", text: $model.pattern)
                .textFieldStyle(.roundedBorder)
                .font(.code(11.5))
                .frame(width: 170)
                .onSubmit { model.applyPattern() }
                .help("A regular expression the files’ whole names must match, as LIST takes it; Return lists them")
                .accessibilityLabel("Pattern")
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
        .background(Theme.bar)
    }

    /// "External · s3://bucket/data/ · directory table".
    static func facts(_ info: SnowflakeStageInfo) -> String {
        var parts = [info.kindName]
        if !info.url.isEmpty { parts.append(info.url) }
        if !info.storageIntegration.isEmpty { parts.append("through " + info.storageIntegration) }
        if info.hasDirectoryTable { parts.append("directory table") }
        return parts.joined(separator: " · ")
    }

    // MARK: The files

    @ViewBuilder
    private var content: some View {
        if model.listing == nil {
            Group {
                if model.isLoading || model.problem == nil {
                    ProgressView("Listing the stage’s files…").controlSize(.small)
                } else {
                    EmptyStateView(symbol: "tray", title: "Couldn’t List the Files", message: "Fix what the note says, then refresh.")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.canvas)
        } else if model.rows.isEmpty {
            EmptyStateView(symbol: "tray", title: model.listedPattern.isEmpty ? "No Files Here" : "No Files Match",
                           message: model.listedPattern.isEmpty ? "Files uploaded to the stage, or unloaded into it with COPY INTO, show here."
                               : "No file under this folder matches the pattern.")
                .background(Theme.canvas)
                .contextMenu { backgroundMenu }
                .onDrop(of: [.fileURL], isTargeted: $isDropTarget, perform: drop)
        } else {
            table
        }
    }

    private var table: some View {
        Table(model.rows, selection: $model.selection) {
            TableColumn("Name") { row in
                HStack(spacing: 6) {
                    Image(systemName: row.isFolder ? "folder.fill" : "doc").foregroundStyle(row.isFolder ? Theme.accent : Theme.textTertiary)
                    Text(row.name).font(.code(12)).lineLimit(1).truncationMode(.middle).help(row.id)
                }
            }
            .width(min: 160, ideal: 320)
            TableColumn("Size") { row in
                Text(SnowflakeStageText.bytes(row.size)).font(.db(12)).monospacedDigit().foregroundStyle(Theme.textSecondary)
            }
            .width(min: 60, ideal: 80, max: 110)
            TableColumn("Files") { row in
                Text(row.isFolder ? row.fileCount.formatted() : "").font(.db(12)).monospacedDigit().foregroundStyle(Theme.textTertiary)
            }
            .width(min: 40, ideal: 50, max: 80)
            TableColumn("Last Modified") { row in
                Text(SnowflakeStageText.date(row.lastModified)).font(.db(12)).foregroundStyle(Theme.textSecondary)
            }
            .width(min: 100, ideal: 150, max: 200)
            TableColumn("MD5") { row in
                Text(row.md5).font(.code(11)).foregroundStyle(Theme.textTertiary).lineLimit(1).truncationMode(.middle).help(row.md5)
            }
            .width(min: 80, ideal: 220)
        }
        .font(.db(12))
        .accessibilityLabel("Files")
        .contextMenu(forSelectionType: String.self) { ids in
            if ids.isEmpty {
                backgroundMenu
            } else {
                rowMenu(ids)
            }
        } primaryAction: { ids in
            guard ids.count == 1, let row = model.rows.first(where: { ids.contains($0.id) }) else { return }
            model.open(row)
        }
        .onDeleteCommand { model.removeChosen() }
        .onDrop(of: [.fileURL], isTargeted: $isDropTarget, perform: drop)
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.accent, lineWidth: 2).padding(2).allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder
    private func rowMenu(_ ids: Set<String>) -> some View {
        let rows = model.rows.filter { ids.contains($0.id) }
        if rows.count == 1, let row = rows.first, row.isFolder {
            Button("Open") { model.open(row) }
            Divider()
        }
        Button("Download…") { model.download(ids) }.disabled(model.transfers == nil)
        Button("Upload Files…") { model.upload() }.disabled(model.transfers == nil || !model.canChange)
        Divider()
        Button("Preview File…") { model.preview(ids) }.disabled(model.singleFile(ids) == nil)
        Button("Load into Table…") { model.load(ids) }.disabled(!model.canChange)
        Divider()
        Button(rows.count == 1 ? "Copy Location" : "Copy Locations") { model.copyLocations(ids) }
        Divider()
        Button("Remove…") { model.removeChosen(ids) }.disabled(!model.canChange)
    }

    @ViewBuilder
    private var backgroundMenu: some View {
        Button("Upload Files…") { model.upload() }.disabled(model.transfers == nil || !model.canChange)
        Button("Download…") { model.download([]) }.disabled(model.transfers == nil || model.rows.isEmpty)
        Divider()
        Button("Load into Table…") { model.load([]) }.disabled(!model.canChange || model.rows.isEmpty)
        Button("Unload Rows Here…") { model.unloadHere() }.disabled(!model.canChange)
        Divider()
        if model.location.parent != nil {
            Button("Enclosing Folder") { model.openEnclosingFolder() }
        }
        if model.hasDirectoryTable {
            Button("Refresh Directory Table…") { model.refreshDirectoryTable() }.disabled(!model.canChange)
        }
        Button("Refresh") { model.refresh() }
    }

    /// Files dropped from the Finder go to Upload Files….
    private func drop(_ providers: [NSItemProvider]) -> Bool {
        guard model.transfers != nil, model.canChange else { return false }
        return ImportFilePicking.takeDrop(providers) { [model] urls in model.upload(urls) }
    }
}
