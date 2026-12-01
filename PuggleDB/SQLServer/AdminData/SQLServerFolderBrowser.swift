import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The server folder browser: the server's own file system (inside its container, for Docker), which backups, restores,
/// attaching and event files name. It starts in the folder last chosen for the same purpose on the connection, else at
/// the instance's default folder for it, and lists folders and files through the server; a login that may not list them
/// (that usually takes a sysadmin) types the path instead, which the server checks.
@MainActor
@Observable
final class SQLServerFolderBrowserModel {
    /// What the browser chooses.
    enum Mode: Equatable {
        /// A folder.
        case folder
        /// One file or several that are there, of these extensions (any, when empty).
        case files(multiple: Bool, extensions: [String])
        /// A new file's name, in a folder: where a backup goes.
        case save(suggestedName: String)
    }

    /// The browser being shown, for the self-tests.
    static weak var shown: SQLServerFolderBrowserModel?

    let connection: RelationalOpenConnection
    let purpose: SQLServerRememberedFolders.Purpose
    let mode: Mode
    let title: String
    /// The folder listed.
    private(set) var folder = ""
    /// The path field: where to go, or (when the server can't be browsed) the path itself.
    var typedPath = ""
    private(set) var entries: [SQLServerServerFileEntry] = []
    /// Sizes and dates were left out: the folder holds too much below it to read them quickly.
    private(set) var detailsLeftOut = false
    private(set) var drives: [SQLServerServerDrive] = []
    private(set) var defaults: SQLServerServerFolders?
    private(set) var recent: [String] = []
    var selection: Set<String> = []
    /// The new file's name, in save mode.
    var fileName = ""
    private(set) var isLoading = false
    /// Why the folder couldn't be listed.
    private(set) var problem: String?
    /// The server can't be browsed by this login: paths are typed, and checked.
    private(set) var cannotBrowse = false
    /// What the server found at the typed path, once checked.
    private(set) var typedCheck: SQLServerPathCheck?
    private(set) var clockZone: TimeZone = .current
    @ObservationIgnored private let choose: ([String]) -> Void
    @ObservationIgnored var close: () -> Void = {}

    init(connection: RelationalOpenConnection, purpose: SQLServerRememberedFolders.Purpose, mode: Mode, title: String, choose: @escaping ([String]) -> Void) {
        self.connection = connection
        self.purpose = purpose
        self.mode = mode
        self.title = title
        self.choose = choose
        if case .save(let name) = mode { fileName = name }
    }

    /// Shows a browser over `window`; `choose` gets the paths chosen.
    @discardableResult
    static func present(connection: RelationalOpenConnection, purpose: SQLServerRememberedFolders.Purpose, mode: Mode, title: String, startingAt start: String? = nil,
                        over window: NSWindow?, choose: @escaping ([String]) -> Void) -> SQLServerFolderBrowserModel {
        let model = SQLServerFolderBrowserModel(connection: connection, purpose: purpose, mode: mode, title: title, choose: choose)
        shown = model
        RelationalSheet.present(title, over: window, resizable: true) { closer in
            model.close = { [weak model] in
                closer.close()
                if SQLServerFolderBrowserModel.shown === model { SQLServerFolderBrowserModel.shown = nil }
            }
            return SQLServerFolderBrowserView(model: model)
        }
        Task { await model.start(at: start) }
        return model
    }

    /// The path style of the server's paths.
    var style: SQLServerPathStyle { connection.sqlServerInfo.map(SQLServerPathStyle.init(server:)) ?? .posix }

    // MARK: Loading

    /// Reads the server's default folders and drives, then lists where the browser starts.
    func start(at start: String?) async {
        recent = SQLServerFolderMemory.shared.recent(for: purpose, connection: connection.id)
        if let clock = connection.adminData.clock { clockZone = clock.timeZone }
        do {
            let folders = try await connection.readServerFolders()
            defaults = folders
            let first = start.flatMap { $0.isEmpty ? nil : (isFilePath($0) ? SQLServerServerPath.folder(of: $0) : $0) }
            await open(first ?? SQLServerFolderMemory.shared.startingFolder(for: purpose, connection: connection.id, defaults: folders))
        } catch {
            problem = SQLServerDataText.message(error)
            await open(start ?? (style == .posix ? "/var/opt/mssql/data" : "C:\\"))
        }
        if let session = connection.sqlServerSession, let found = try? await SQLServerServerFiles.drives(session: session) {
            drives = found
        }
    }

    private func isFilePath(_ path: String) -> Bool {
        !SQLServerServerPath.pathExtension(SQLServerServerPath.lastComponent(path)).isEmpty
    }

    /// Lists a folder (going into it).
    func open(_ path: String) async {
        let target = SQLServerServerPath.trimmingTrailingSeparators(path)
        guard let session = connection.sqlServerSession else { return }
        isLoading = true
        typedPath = target
        typedCheck = nil
        defer { isLoading = false }
        do {
            let listing = try await SQLServerServerFiles.list(target, session: session)
            folder = listing.folder
            typedPath = listing.folder
            entries = listing.entries
            detailsLeftOut = listing.detailsLeftOut
            selection = []
            problem = nil
            cannotBrowse = false
        } catch let error as SQLServerToolsError where error.kind == .notPermitted {
            folder = target
            entries = []
            cannotBrowse = true
            problem = error.message
        } catch {
            if connection.noteFailure(error) { return }
            problem = SQLServerDataText.message(error)
        }
    }

    /// The folder above the one listed.
    func up() async {
        let parent = SQLServerServerPath.folder(of: folder)
        guard !parent.isEmpty, parent != folder else { return }
        await open(parent)
    }

    /// Goes to the path typed: a folder is listed; a file's folder is listed with the file selected.
    func goToTyped() async {
        let path = typedPath.trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty else { return }
        if cannotBrowse {
            await checkTyped()
            return
        }
        if isFilePath(path), case .files = mode {
            await open(SQLServerServerPath.folder(of: path))
            if entries.contains(where: { $0.path == path }) { selection = [path] }
            return
        }
        await open(path)
    }

    /// Asks the server what's at the typed path.
    func checkTyped() async {
        guard let session = connection.sqlServerSession else { return }
        do {
            typedCheck = try await SQLServerServerFiles.check(typedPath, session: session)
            problem = nil
        } catch {
            typedCheck = nil
            problem = SQLServerDataText.message(error)
        }
    }

    // MARK: Choosing

    /// The entries shown: folders, and the files the mode can choose (every file in save mode, to see what's there).
    var shownEntries: [SQLServerServerFileEntry] {
        entries.filter { entry in
            guard !entry.isDirectory else { return true }
            switch mode {
            case .folder: return false
            case .save: return true
            case .files(_, let extensions):
                return extensions.isEmpty || extensions.contains { SQLServerServerPath.pathExtension(entry.name).caseInsensitiveCompare($0) == .orderedSame }
            }
        }
    }

    /// Whether a file entry can be chosen in this mode.
    func isChoosable(_ entry: SQLServerServerFileEntry) -> Bool {
        if entry.isDirectory { return mode == .folder }
        if case .files = mode { return true }
        return false
    }

    /// What Choose hands back now.
    var chosenPaths: [String] {
        switch mode {
        case .folder:
            if let selected = entries.first(where: { selection.contains($0.path) && $0.isDirectory }) { return [selected.path] }
            let typed = typedPath.trimmingCharacters(in: .whitespaces)
            return cannotBrowse ? (typed.isEmpty ? [] : [typed]) : (folder.isEmpty ? [] : [folder])
        case .files(let multiple, _):
            if cannotBrowse {
                let typed = typedPath.trimmingCharacters(in: .whitespaces)
                return typed.isEmpty ? [] : [typed]
            }
            let files = entries.filter { selection.contains($0.path) && !$0.isDirectory }.map(\.path)
            return multiple ? files : Array(files.prefix(1))
        case .save:
            let name = fileName.trimmingCharacters(in: .whitespaces)
            let base = cannotBrowse ? typedPath.trimmingCharacters(in: .whitespaces) : folder
            guard !name.isEmpty, !base.isEmpty else { return [] }
            return [SQLServerServerPath.join(base, name, style: style)]
        }
    }

    /// Why Choose can't hand the paths back yet, as a sentence.
    var choiceProblem: String? {
        if case .save = mode {
            if let problem = SQLServerBackupFileName.problem(fileName) { return problem }
        }
        guard let first = chosenPaths.first else {
            switch mode {
            case .folder: return "Choose a folder."
            case .files(let multiple, _): return multiple ? "Choose the files." : "Choose a file."
            case .save: return "Enter the file’s name."
            }
        }
        return SQLServerServerPath.problem(first, style: style)
    }

    /// Hands the chosen paths back, remembers the folder, and closes.
    func finish() {
        let paths = chosenPaths
        guard choiceProblem == nil, !paths.isEmpty else { return }
        let remembered: String = switch mode {
        case .folder: paths[0]
        case .files, .save: SQLServerServerPath.folder(of: paths[0])
        }
        SQLServerFolderMemory.shared.remember(remembered, for: purpose, connection: connection.id)
        close()
        choose(paths)
    }

    /// A row double-clicked (or Return): a folder opens; a file is chosen (or, in save mode, named).
    func activate(_ path: String) {
        guard let entry = entries.first(where: { $0.path == path }) else { return }
        if entry.isDirectory {
            Task { await open(entry.path) }
        } else if case .save = mode {
            fileName = entry.name
        } else if isChoosable(entry) {
            selection = [entry.path]
            finish()
        }
    }

    /// Shortcuts to folders in the sidebar: the server's default folders, its drives and the folders chosen before.
    var places: [(title: String, items: [(name: String, path: String, symbol: String)])] {
        var sections: [(String, [(String, String, String)])] = []
        if let defaults {
            var items = [("Backups", defaults.backup, "archivebox"), ("Data", defaults.data, "cylinder"), ("Logs", defaults.log, "doc.plaintext")]
            if let errorLog = defaults.errorLog { items.append(("Error log", errorLog, "doc.text.magnifyingglass")) }
            // One place per folder: the data and log folders are often the same one ("Data and logs").
            var merged: [(String, String, String)] = []
            for item in items {
                let path = SQLServerServerPath.trimmingTrailingSeparators(item.1)
                if let index = merged.firstIndex(where: { SQLServerServerPath.trimmingTrailingSeparators($0.1) == path }) {
                    merged[index].0 += " and " + item.0.lowercased()
                } else {
                    merged.append(item)
                }
            }
            sections.append(("On the Server", merged))
        }
        if !drives.isEmpty { sections.append(("Drives", drives.map { ($0.path, $0.path, "internaldrive") })) }
        if !recent.isEmpty { sections.append(("Recent", recent.map { (SQLServerServerPath.lastComponent($0).isEmpty ? $0 : SQLServerServerPath.lastComponent($0), $0, "clock") })) }
        return sections.map { section in (section.0, section.1.map { (name: $0.0, path: $0.1, symbol: $0.2) }) }
    }

    /// The action button's title.
    var actionTitle: String {
        switch mode {
        case .folder: "Choose Folder"
        case .files(let multiple, _): multiple ? "Choose Files" : "Choose"
        case .save: "Choose"
        }
    }
}

/// The browser's sheet: places on the left, the folder's entries on the right, the path at the top.
struct SQLServerFolderBrowserView: View {
    @Bindable var model: SQLServerFolderBrowserModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.title).font(.db(15, .bold))
                    Text("Paths are on the server, “\(model.connection.name)”, not on this Mac.").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 10)
            Divider()
            HSplitView {
                sidebar.frame(minWidth: 150, idealWidth: 180, maxWidth: 260)
                VStack(spacing: 0) {
                    pathBar
                    Divider()
                    if model.cannotBrowse {
                        typedOnly
                    } else {
                        entryTable
                    }
                }
                .frame(minWidth: 380)
            }
            Divider()
            footer
        }
        .frame(minWidth: 680, idealWidth: 760, minHeight: 440, idealHeight: 520)
    }

    private var sidebar: some View {
        List {
            ForEach(model.places, id: \.title) { section in
                Section(section.title) {
                    ForEach(section.items, id: \.path) { place in
                        Button {
                            Task { await model.open(place.path) }
                        } label: {
                            Label(place.name, systemImage: place.symbol).lineLimit(1).truncationMode(.middle)
                        }
                        .buttonStyle(.plain)
                        .help(place.path)
                    }
                }
            }
        }
        .listStyle(.sidebar)
    }

    private var pathBar: some View {
        HStack(spacing: 6) {
            IconButton(symbol: "chevron.up", help: "Go to the folder above", size: 24, iconSize: 11, isDisabled: model.cannotBrowse || model.folder.isEmpty) {
                Task { await model.up() }
            }
            TextField(model.cannotBrowse ? "The full path on the server" : "Go to a folder on the server", text: $model.typedPath)
                .textFieldStyle(.roundedBorder)
                .font(.code(11.5))
                .onSubmit { Task { await model.goToTyped() } }
                .accessibilityLabel("Path on the server")
            Button(model.cannotBrowse ? "Check" : "Go") { Task { await model.goToTyped() } }
            if model.isLoading { ProgressView().controlSize(.small) }
        }
        .padding(8)
        .background(Theme.bar)
    }

    private var entryTable: some View {
        Table(model.shownEntries, selection: $model.selection) {
            TableColumn("Name") { entry in
                HStack(spacing: 6) {
                    Image(systemName: entry.isDirectory ? "folder.fill" : "doc").foregroundStyle(entry.isDirectory ? Theme.accent : Theme.textSecondary)
                        .frame(width: 16)
                    Text(entry.name).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(entry.isDirectory || model.isChoosable(entry) ? Theme.textPrimary : Theme.textSecondary)
                }
            }
            .width(min: 180, ideal: 300)
            TableColumn("Size") { entry in Text(SQLServerDataText.size(entry.size)).monospacedDigit().foregroundStyle(Theme.textSecondary) }
                .width(min: 60, ideal: 80)
            TableColumn("Modified") { entry in Text(SQLServerDataTime.short(entry.modified, in: model.clockZone)).foregroundStyle(Theme.textSecondary) }
                .width(min: 90, ideal: 130)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: String.self) { paths in
            if let path = paths.first {
                Button("Copy Path") { SQLServerDataText.copy(path) }
            }
        } primaryAction: { paths in
            if let path = paths.first { model.activate(path) }
        }
        .overlay {
            if model.shownEntries.isEmpty, !model.isLoading {
                EmptyStateView(symbol: "folder", title: model.problem == nil ? "Nothing Here" : "Can’t List This Folder",
                               message: model.problem ?? (model.mode == .folder ? "It holds no folders." : "It holds nothing that can be chosen here."))
            }
        }
    }

    private var typedOnly: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("This login can’t list the server’s folders (that usually takes a sysadmin). Type the full path above, and Check it.",
                  systemImage: "info.circle")
                .font(.db(12))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let check = model.typedCheck {
                if check.isDirectory {
                    Label("There’s a folder there.", systemImage: "folder").foregroundStyle(Theme.success)
                } else if check.isFile {
                    Label("There’s a file there.", systemImage: "doc").foregroundStyle(Theme.success)
                } else if check.parentExists {
                    Label("Nothing is there yet, but its folder is.", systemImage: "questionmark.folder").foregroundStyle(Theme.textSecondary)
                } else {
                    Label("Neither it nor its folder is on the server.", systemImage: "xmark.circle").foregroundStyle(Theme.warning)
                }
            }
            Spacer()
        }
        .font(.db(12))
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if case .save = model.mode {
                HStack {
                    Text("File name").font(.db(12)).foregroundStyle(Theme.textSecondary)
                    TextField("shop_full.bak", text: $model.fileName).textFieldStyle(.roundedBorder).font(.code(12))
                        .accessibilityLabel("File name")
                }
            }
            if model.detailsLeftOut {
                Text("Sizes and dates are left out: the folder holds too much below it to read them quickly.")
                    .font(.db(11)).foregroundStyle(Theme.textTertiary)
            }
            HStack {
                if let first = model.chosenPaths.first {
                    Text(model.chosenPaths.count > 1 ? "\(model.chosenPaths.count) files chosen" : first)
                        .font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                } else if let problem = model.choiceProblem {
                    Text(problem).font(.db(11.5)).foregroundStyle(Theme.textTertiary)
                }
                Spacer()
                Button("Cancel") { model.close() }.keyboardShortcut(.cancelAction)
                Button(model.actionTitle) { model.finish() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.choiceProblem != nil)
            }
        }
        .padding(14)
    }
}
