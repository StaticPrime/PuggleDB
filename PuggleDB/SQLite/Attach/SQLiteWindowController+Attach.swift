import AppKit
import PuggleDBKit
import SwiftUI

/// Attaching another database file to a SQLite connection (`ATTACH DATABASE … AS name`), and detaching one: Connection ▸
/// Attach Database… picks the file in an open panel and names it in a sheet; Connection ▸ Detach Database… lets go of
/// the attached database selected in the explorer (or the tab's). An attachment can be kept in the connection's settings,
/// so it's attached each time the connection opens.
extension SQLiteWindowController {
    /// Connection ▸ Attach Database… and Detach Database….
    static var sqliteAttachMenuItems: [MenuBuilder.Extra] {
        [
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("Attach Database…", #selector(attachSQLiteDatabase(_:)), symbol: "link")),
            MenuBuilder.Extra(menu: .connection, item: MenuBuilder.item("Detach Database…", #selector(detachSQLiteDatabase(_:)))),
        ]
    }

    /// The area's commands: nil for a command that isn't one of them.
    func canPerformSQLiteAttachCommand(_ action: Selector) -> Bool? {
        switch action {
        case #selector(attachSQLiteDatabase(_:)):
            guard let connection = sqliteAttachConnection else { return false }
            return connection.sqliteSession != nil
        case #selector(detachSQLiteDatabase(_:)):
            return sqliteDetachTarget != nil
        default:
            return nil
        }
    }

    /// The connected SQLite connection in front, which Attach Database… attaches to.
    var sqliteAttachConnection: RelationalOpenConnection? {
        guard let connection = workspace.frontConnection, connection.sqliteSession != nil else { return nil }
        return connection
    }

    /// The attached database Detach Database… lets go of: the database selected in the explorer, else the one in front,
    /// unless it's `main` or `temp`.
    var sqliteDetachTarget: (connection: RelationalOpenConnection, name: String)? {
        guard let connection = sqliteAttachConnection else { return nil }
        var database = workspace.frontDatabase
        if let selection = workspace.treeSelection, selection.connectionID == connection.id,
           selection.node?.kind == SQLiteExplorerKind.database.rawValue {
            database = selection.database
        }
        guard let database, !SQLiteAttaching.builtInNames.contains(database.lowercased()) else { return nil }
        return (connection, database)
    }

    @objc func attachSQLiteDatabase(_ sender: Any?) {
        guard let connection = sqliteAttachConnection else { return }
        Task {
            guard let url = await SQLiteFilePanels.chooseFile(message: "Choose a SQLite database file to attach to “\(connection.name)”.", prompt: "Choose",
                                                               over: window) else { return }
            let taken = (connection.databases ?? []).map(\.name)
            let model = SQLiteAttachSheetModel(connection: connection, file: url, name: SQLiteAttaching.unusedSchemaName(for: url, besides: taken),
                                               taken: taken)
            let closer = SheetCloser()
            RelationalTransferSheet.present("Attach Database", size: nil, over: window, closer: closer,
                                            content: SQLiteAttachSheet(model: model) { closer.close() })
        }
    }

    @objc func detachSQLiteDatabase(_ sender: Any?) {
        guard let (connection, name) = sqliteDetachTarget, let window else { return }
        let alert = NSAlert()
        alert.messageText = "Detach “\(name)” from “\(connection.name)”?"
        let kept = connection.currentSQLiteProfile?.attachments.contains { $0.schemaName == name } == true
        alert.informativeText = "Its file stays as it is: only this connection lets go of it."
            + (kept ? " It’s no longer attached when the connection opens, either." : "")
        alert.addButton(withTitle: "Detach")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            Task { await SQLiteAttaching.detach(name, from: connection, over: window) }
        }
    }
}

/// What attaching and detaching do, apart from the window's commands.
@MainActor
enum SQLiteAttaching {
    /// The databases every connection has, which can't be detached (or used as an attachment's name).
    static let builtInNames: Set<String> = ["main", "temp"]

    /// A name for an attached file that isn't taken: its file's name without the extension, made a plain identifier
    /// ("Shop Archive.sqlite" is shop_archive), with a number added when another database has it.
    static func unusedSchemaName(for url: URL, besides taken: [String]) -> String {
        let stem = url.deletingPathExtension().lastPathComponent.lowercased()
        var base = String(stem.map { $0.isLetter || $0.isNumber ? $0 : "_" })
        while base.contains("__") { base = base.replacingOccurrences(of: "__", with: "_") }
        base = base.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        if base.isEmpty || base.first?.isNumber == true { base = "attached" + (base.isEmpty ? "" : "_" + base) }
        let used = Set(taken.map { $0.lowercased() }).union(builtInNames)
        guard used.contains(base) else { return base }
        var number = 2
        while used.contains("\(base)_\(number)") { number += 1 }
        return "\(base)_\(number)"
    }

    /// What's wrong with a name for an attached database, in a sentence; nil when it can be used.
    static func problem(with name: String, besides taken: [String]) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "Give the database a name: statements read its tables as name.table." }
        if builtInNames.contains(trimmed.lowercased()) { return "“\(trimmed)” is one of SQLite’s own databases: choose another name." }
        if taken.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return "A database named “\(trimmed)” is attached already: choose another name."
        }
        return nil
    }

    /// Attaches a file to a connection's session (every connection it has, and those it opens later), and keeps it in the
    /// connection's settings when `keeps`; then the explorer lists it. Throws SQLite's error.
    static func attach(_ attachment: SQLiteAttachment, to connection: RelationalOpenConnection, keeps: Bool) async throws {
        guard let session = connection.sqliteSession else { return }
        try await session.attach(attachment)
        if keeps, let app = connection.workspace?.app, var saved = app.library[connection.id], var profile = saved.sqlite {
            profile.attachments.removeAll { $0.schemaName.caseInsensitiveCompare(attachment.schemaName) == .orderedSame }
            profile.attachments.append(attachment)
            saved.settings = .sqlite(profile)
            try? await app.library.save(saved, secrets: nil)
        }
        await connection.refreshDatabases()
        await connection.loadExplorerRoots()
        connection.treeChanged()
    }

    /// Detaches a database from a connection's session, and from its settings when they keep it; an alert over `window`
    /// says what went wrong.
    static func detach(_ name: String, from connection: RelationalOpenConnection, over window: NSWindow?) async {
        guard let session = connection.sqliteSession else { return }
        do {
            try await session.detach(name)
        } catch {
            let alert = NSAlert()
            alert.messageText = "“\(name)” couldn’t be detached"
            alert.informativeText = OpenConnection.message(error)
            if let window { alert.beginSheetModal(for: window) { _ in } } else { alert.runModal() }
            return
        }
        if let app = connection.workspace?.app, var saved = app.library[connection.id], var profile = saved.sqlite,
           profile.attachments.contains(where: { $0.schemaName == name }) {
            profile.attachments.removeAll { $0.schemaName == name }
            saved.settings = .sqlite(profile)
            try? await app.library.save(saved, secrets: nil)
        }
        await connection.refreshDatabases()
        await connection.loadExplorerRoots()
        connection.treeChanged()
    }
}

/// Attach Database…'s sheet: the file chosen, its name, read-only, and whether it's attached each time the connection
/// opens.
@MainActor
@Observable
final class SQLiteAttachSheetModel {
    let connection: RelationalOpenConnection
    let file: URL
    var name: String
    var isReadOnly = false
    var keeps = true
    var problem: String?
    var isWorking = false
    let taken: [String]

    init(connection: RelationalOpenConnection, file: URL, name: String, taken: [String]) {
        self.connection = connection
        self.file = file
        self.name = name
        self.taken = taken
    }

    /// Attaches it; true once it's attached.
    func attach() async -> Bool {
        if let found = SQLiteAttaching.problem(with: name, besides: taken) {
            problem = found
            return false
        }
        isWorking = true
        defer { isWorking = false }
        do {
            let picked = try SQLiteConnector().profile(forFileAt: file, readOnly: isReadOnly)
            let attachment = SQLiteAttachment(schemaName: name.trimmingCharacters(in: .whitespaces), fileBookmark: picked.fileBookmark, path: picked.path,
                                              isReadOnly: isReadOnly)
            try await SQLiteAttaching.attach(attachment, to: connection, keeps: keeps)
            return true
        } catch {
            problem = OpenConnection.message(error)
            return false
        }
    }
}

private struct SQLiteAttachSheet: View {
    @Bindable var model: SQLiteAttachSheetModel
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Attach a Database").font(.db(15, .bold))
            Text(SQLiteProfile.abbreviatingHome(model.file.path))
                .font(.db(12))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(2)
                .truncationMode(.middle)
            HStack {
                Text("Name:").font(.db(12.5)).frame(width: 60, alignment: .trailing)
                TextField("archive", text: $model.name)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Name of the attached database")
            }
            Text("Statements read its tables as \(model.name.isEmpty ? "name" : model.name).table, and the explorer lists it beside main.")
                .font(.db(11)).foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle("Read-only", isOn: $model.isReadOnly)
            Toggle("Attach it each time “\(model.connection.name)” opens", isOn: $model.keeps)
            if let problem = model.problem {
                Text(problem).font(.db(12)).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Attach") {
                    Task { if await model.attach() { close() } }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.isWorking)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}
