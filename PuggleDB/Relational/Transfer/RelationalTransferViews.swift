import AppKit
import PuggleDBKit
import SwiftUI

// What the SQL windows' transfer sheets share: their units in Operations, what a kind offers in them, how they open,
// how the explorer hears about what they changed, and the small views they're made of.

nonisolated extension OperationUnit {
    /// A script's batches, as Run SQL File… counts them (a `GO 5` batch counts five).
    static let batches = OperationUnit(singular: "batch", plural: "batches")
    /// The objects a script was written for, as Generate Scripts… and Dump to SQL File… count them.
    static let objects = OperationUnit(singular: "object", plural: "objects")
}

/// What a kind offers in the transfer sheets beyond what the shared jobs need: the types a new table's columns can be
/// given, the server versions a script can be written for, and the schema and database things go in when none is
/// chosen. Each kind's own are in its folder (`RelationalTransferChoices.sqlServer`).
struct RelationalTransferChoices {
    /// Common types for a new table's columns, as the kind writes them.
    var columnTypes: [String]
    /// The server versions Generate Scripts can write for, by major version, newest first; empty when the kind has no
    /// such choice.
    var serverVersions: [(version: Int, name: String)]
    /// The schema a new table goes in when none is chosen ("dbo"); empty for kinds without schemas.
    var defaultSchema: String
    /// The database statements about databases run in (CREATE DATABASE): "master"; empty for the session's own.
    var serverDatabase: String
    /// What the kind's own scripting lists for Generate Scripts beyond the catalog; nil to list the catalog's objects.
    var generateScriptsSource: (any RelationalGenerateScriptsSource)?
    /// What the kind adds to Import: how its bulk load sends rows on a connection; nil for nothing.
    var importSupport: (any RelationalImportSupport)?
    /// The kind's own way of running Run SQL File…'s scripts; nil for the shared runner's batches.
    var scriptFileRunner: (any RelationalScriptFileRunning)?
    /// What Run SQL File… says about running a script in one transaction; nil for the shared sentence.
    var transactionNote: String?
    /// What Paste Tables… says about how the kind copies tables; nil for the shared sentence.
    var copyNote: String?
    /// What the kind calls a column that numbers a table's rows: "identity", "AUTO_INCREMENT".
    var identityName = "identity"
    /// The Tasks window's options for the kind's dump tasks, in place of the shared ones; nil for the shared ones.
    var dumpTaskOptions: ((Binding<RelationalScriptOptions>) -> AnyView)?

    /// A kind's choices (an Azure SQL Database connection's are SQL Server's, an Amazon Aurora MySQL one's MySQL's).
    static func choices(for kind: DatabaseKind) -> RelationalTransferChoices {
        switch kind.windowKind {
        case .sqlServer: .sqlServer
        case .mySQL: .mySQL
        case .sqlite: .sqlite
        case .snowflake: .snowflake
        case .redshift: .redshift
        default: .standard
        }
    }

    /// Standard SQL's, for a kind that hasn't its own.
    static let standard = RelationalTransferChoices(
        columnTypes: ["integer", "bigint", "smallint", "decimal(18,2)", "double precision", "boolean", "date", "timestamp", "time", "varchar(255)",
                      "text"],
        serverVersions: [], defaultSchema: "", serverDatabase: "")

    /// The name of a server version, as Generate Scripts offers it ("SQL Server 2019"); nil for one it doesn't list.
    func versionName(_ version: Int) -> String? {
        serverVersions.first { $0.version == version }?.name
    }
}

/// What a kind's own scripting adds to Generate Scripts beyond its catalog: every object its chooser can include (users,
/// roles and types besides schemas, tables, views and routines), and what it notices about the order they'd be scripted
/// in. SQL Server's is `SQLServerGenerateScriptsSource`.
protocol RelationalGenerateScriptsSource {
    /// The objects the chooser lists from a database, each in its group; nil when the kind's scripting can't list them
    /// for this session, so the catalog's are listed instead.
    func items(in database: String, session: any RelationalSession) async throws -> [RelationalGenerateScriptsState.Item]?

    /// Sentences about references the order can't honor or that point elsewhere; none when there's nothing to say.
    func orderNotes(for targets: [RelationalDefinitionTarget], session: any RelationalSession) async throws -> [String]
}

/// What a kind adds to the Import sheet: a sentence about how its bulk load would send the rows on a connection. MySQL's is
/// `MySQLTableImportSupport` (LOAD DATA LOCAL INFILE or INSERT statements); how the rows went in, the Kit's import says in
/// its report's notes.
protocol RelationalImportSupport: Sendable {
    /// A sentence about how a bulk load sends the rows on `connection`, read from the server; nil for nothing to say.
    func bulkLoadNote(on connection: RelationalOpenConnection) async -> String?
}

/// A kind's own way of running Run SQL File…'s scripts. MySQL's (`MySQLScriptFileRunner`) runs one statement at a time,
/// never sends one bigger than the server takes, and ends with a sentence saying how much of the script ran.
protocol RelationalScriptFileRunning: Sendable {
    /// Runs the script in `file` on `database`, handing each statement's (or batch's) result to `batch` as it ends;
    /// returns the report and the sentence for its end ("All 345 statements ran.").
    nonisolated func run(file: URL, database: String, options: RelationalScriptRunner.Options, session: any RelationalSession, stop: TransferStopSignal,
                         batch: @escaping @Sendable (RelationalScriptRunner.BatchResult) -> Void,
                         progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> (report: TransferReport, summary: String)
}

/// A script being written to a file a piece at a time: into a scratch file beside it, put in place (replacing a file of
/// the same name) only when the script is whole, so a stopped or failed run leaves nothing. Pieces may come from any
/// task, one at a time.
nonisolated final class RelationalScriptFile: @unchecked Sendable {
    private let destination: URL
    private let temporary: URL
    private let scratchFolder: URL?
    private let handle: FileHandle
    private let lock = NSLock()
    private var isClosed = false
    /// Whether what's written so far ends a line (or nothing is written yet).
    private var endsLine = true

    init(destination: URL) throws {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDirectory), isDirectory.boolValue {
            throw TransferError("“\(destination.lastPathComponent)” is a folder, so the script can’t replace it with a file.")
        }
        self.destination = destination
        scratchFolder = try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        temporary = scratchFolder?.appendingPathComponent(destination.lastPathComponent, isDirectory: false)
            ?? destination.deletingLastPathComponent().appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).partial", isDirectory: false)
        do {
            try Data().write(to: temporary)
            handle = try FileHandle(forWritingTo: temporary)
        } catch {
            try? FileManager.default.removeItem(at: scratchFolder ?? temporary)
            throw error
        }
    }

    deinit {
        discard()
    }

    /// Adds a piece of the script.
    func append(_ text: String) throws {
        try lock.withLock {
            guard !isClosed, !text.isEmpty else { return }
            try handle.write(contentsOf: Data(text.utf8))
            endsLine = text.hasSuffix("\n")
        }
    }

    /// Puts the file in place, ending with a line break.
    func finish() throws {
        try lock.withLock {
            guard !isClosed else { return }
            isClosed = true
            defer { try? FileManager.default.removeItem(at: scratchFolder ?? temporary) }
            if !endsLine { try handle.write(contentsOf: Data([UInt8(ascii: "\n")])) }
            try handle.close()
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
            } else {
                try FileManager.default.moveItem(at: temporary, to: destination)
            }
        }
    }

    /// Leaves nothing behind.
    func discard() {
        lock.withLock {
            guard !isClosed else { return }
            isClosed = true
            try? handle.close()
            try? FileManager.default.removeItem(at: scratchFolder ?? temporary)
        }
    }
}

/// How the transfer sheets open: as a sheet on the window they're for (or a window of their own without one), resizable,
/// at their size.
@MainActor
enum RelationalTransferSheet {
    /// Shows `content` titled `title`, closed by `closer`.
    static func present(_ title: String, size: NSSize?, over window: NSWindow?, closer: SheetCloser, content: some View) {
        let host = NSHostingController(rootView: content)
        let sheet = NSWindow(contentViewController: host)
        sheet.title = title
        sheet.styleMask = [.titled, .closable, .resizable]
        if let size { sheet.setContentSize(size) }
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }

    /// Runs a save or open panel over the sheet (or on its own without one), and hands the URL chosen to `chosen`.
    static func run(_ panel: NSSavePanel, over window: NSWindow?, chosen: @escaping (URL) -> Void) {
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            chosen(url)
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
    }

    /// The SQL window a connection is open in, for asking before a change on a production connection.
    static func windowController(of connection: RelationalOpenConnection) -> RelationalWindowController? {
        connection.workspace?.hostWindow?.windowController as? RelationalWindowController
    }

    /// Asks before a transfer changes a production connection (see `RelationalWindowController.confirm`): every change
    /// there is confirmed, and a bulk one is typed to confirm. True to go ahead; a connection that isn't production
    /// goes ahead without asking.
    static func confirm(_ risk: RelationalChangeRisk, on connection: RelationalOpenConnection, title: String, message: String, action: String) async -> Bool {
        guard connection.isProduction else { return true }
        guard let controller = windowController(of: connection) else { return false }
        return await controller.confirm(risk, on: connection, title: title, message: message, action: action)
    }
}

/// Has the explorer read again what a transfer made or changed: a database's tables (after an import made one, or
/// tables were pasted), or the server's databases (after a script made one).
@MainActor
enum RelationalTransferRefresh {
    /// The folders kinds keep a database's objects in, which a transfer's new tables change.
    static let objectFolders: Set<String> = ["tables", "views", "synonyms", "schemas", "schema"]

    /// Forgets the children of the nodes that list a database's objects (its Tables and Views folders, its schemas),
    /// so the explorer reads them again as it shows them.
    static func objectsChanged(in database: String, on connection: RelationalOpenConnection) {
        let known = (connection.explorerRoots ?? []) + connection.explorerChildren.values.flatMap { $0 }
        let listing = known.filter { node in
            objectFolders.contains(node.kind) && node.database?.caseInsensitiveCompare(database) == .orderedSame
        }
        for id in Set(listing.map(\.id)) where connection.explorerChildren[id] != nil {
            connection.forgetChildren(of: id)
        }
    }

    /// Lists the server's databases again.
    static func databasesChanged(on connection: RelationalOpenConnection) {
        Task { await connection.refreshDatabases() }
    }
}

/// Words the transfer sheets share.
enum RelationalTransferText {
    /// An error as a sentence, off the main actor too (as `OpenConnection.message` words it).
    nonisolated static func message(_ error: any Error) -> String {
        if let error = error as? LocalizedError, let description = error.errorDescription { return description }
        return error.localizedDescription
    }

    /// "Orders", "dbo.Orders" when the schema matters: an object as a list names it.
    static func name(_ ref: RelationalObjectRef) -> String {
        ref.displayName
    }

    /// "pugshop.dbo.Orders": an object with its database.
    static func fullName(_ ref: RelationalObjectRef) -> String {
        ref.database.isEmpty ? ref.displayName : ref.database + "." + ref.displayName
    }

    /// "1 table", "3 tables".
    static func tables(_ count: Int) -> String {
        count == 1 ? "1 table" : "\(count.formatted()) tables"
    }

    /// The sentence a read-only connection gets for a change.
    static func readOnly(_ connection: RelationalOpenConnection) -> String {
        "“\(connection.name)” is read-only: PuggleDB never writes to a read-only connection."
    }

    /// "customers" for Customers.csv: letters, digits and underscores, as a name needs no quotes; never empty.
    static func tableName(for url: URL) -> String {
        let base = url.deletingPathExtension().lastPathComponent
        var name = String(base.map { $0.isLetter || $0.isNumber ? $0 : "_" })
        while name.contains("__") { name = name.replacingOccurrences(of: "__", with: "_") }
        name = name.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        if let first = name.first, first.isNumber { name = "t_" + name }
        return name.isEmpty ? "imported" : name
    }

    /// A file's size, when it can be read.
    static func fileSize(of url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }
}

// MARK: Views

/// A transfer sheet's problem in a line, in red, or nothing.
struct RelationalTransferProblem: View {
    let text: String?

    var body: some View {
        if let text {
            Label(text, systemImage: "exclamationmark.triangle.fill")
                .font(.db(11.5))
                .foregroundStyle(Theme.danger)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A short note under a sheet's control, in the tertiary color.
struct RelationalTransferNote: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text).font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
    }
}

/// Rows as a grid of text, for previews: each value as it reads, NULL dimmed.
struct RelationalTransferRowsPreview: View {
    let columns: [String]
    let rows: [RelationalRow]

    var body: some View {
        if columns.isEmpty {
            Text("No rows to show.").font(.db(12)).foregroundStyle(Theme.textTertiary).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView([.horizontal, .vertical]) {
                Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                    GridRow {
                        ForEach(Array(columns.enumerated()), id: \.offset) { _, name in
                            Text(name).font(.code(11, .semibold)).foregroundStyle(Theme.textSecondary)
                                .lineLimit(1)
                                .frame(width: 130, alignment: .leading)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                        }
                    }
                    .background(Theme.bar)
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        GridRow {
                            ForEach(columns.indices, id: \.self) { column in
                                let value = row.indices.contains(column) ? row[column] : nil
                                Text(value ?? "NULL")
                                    .font(.code(11))
                                    .foregroundStyle(value == nil ? Theme.textTertiary : Theme.textPrimary)
                                    .lineLimit(1)
                                    .frame(width: 130, alignment: .leading)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                            }
                        }
                        .background(index.isMultiple(of: 2) ? Color.clear : Theme.bar.opacity(0.5))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
    }
}

/// A column's type, typed or chosen from the kind's common ones (the one guessed from the file first).
struct RelationalTransferTypeField: View {
    @Binding var type: String
    let guessed: String
    let types: [String]

    var body: some View {
        HStack(spacing: 4) {
            TextField("type", text: $type).textFieldStyle(.plain).font(.code(11.5)).accessibilityLabel("Type")
            Menu {
                Button("\(guessed) (guessed)") { type = guessed }
                Divider()
                ForEach(types.filter { $0 != guessed }, id: \.self) { name in
                    Button(name) { type = name }
                }
            } label: {
                Image(systemName: "chevron.down")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Common types")
        }
    }
}

/// A connection's databases for a transfer sheet's picker: those that take connections and aren't the system's, with
/// the one chosen kept even when it's neither, unless the server takes it for one listed (by its kind's rule:
/// `RelationalDatabaseNames`).
@MainActor
enum RelationalTransferDatabases {
    static func names(on connection: RelationalOpenConnection, keeping chosen: String = "") -> [String] {
        var names = (connection.databases ?? []).filter { $0.allowsConnections && !$0.isSystem }.map(\.name)
        let chosen = chosen.trimmingCharacters(in: .whitespaces)
        let isListed = names.contains { RelationalDatabaseNames.areSame($0, chosen, kind: connection.kind, dialect: connection.dialect) }
        if !chosen.isEmpty, !isListed { names.append(chosen) }
        return names
    }
}

/// A picker of a connection's databases, told apart by their names' scalars: of two whose names differ only in how an
/// accent is written (MySQL's, or a binary collation's), each is a choice of its own.
struct RelationalTransferDatabasePicker: View {
    @Binding var database: String
    let names: [String]
    var label = "Database"

    var body: some View {
        Picker(label, selection: $database.scalarName) {
            ForEach(names.map(ScalarName.init), id: \.self) { name in Text(name.text).tag(name) }
            if !names.containsByScalars(database) { Text(database.isEmpty ? "Choose a database" : database).tag(database.scalarName) }
        }
        .labelsHidden()
        .fixedSize()
        .accessibilityLabel(label)
    }
}
