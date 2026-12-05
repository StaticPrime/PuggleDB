import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Database Settings tab of one database: SQLite's settings (its PRAGMAs, `SQLiteSetting`), as PuggleDB's
/// connections to the file have them. Those kept in the file (WAL as the journal mode, auto vacuum, the page size, the
/// user version and the application ID) change here, every change shown as SQL first (with the VACUUM a page size or
/// auto vacuum needs); those that last for the connection that sets them are shown with what to do instead, since each
/// of PuggleDB's connections has its own. The encoding is chosen only when a database is made.
@Observable
final class SQLiteDatabaseSettingsModel: SQLiteTool {
    /// One setting's change, in the order the review runs them.
    struct Change: Sendable {
        let setting: SQLiteSetting
        let value: String
        let statements: [String]
    }

    let connection: RelationalOpenConnection
    let database: String
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// Each setting as SQLite words it; nil until read.
    private(set) var values: [SQLiteSetting: String]?
    /// What's chosen for each setting kept in the file, applied with Apply….
    var drafts: [SQLiteSetting: String] = [:]
    private(set) var isLoading = false
    private(set) var problem: String?
    var notice: (text: String, isError: Bool)?
    @ObservationIgnored private var task: Task<Void, Never>?

    init(connection: RelationalOpenConnection, database: String) {
        self.connection = connection
        self.database = database
    }

    var tabTitle: String { SQLiteToolKind.settings.title }
    var tabSymbol: String { SQLiteToolKind.settings.symbol }
    var tabIdentity: String? { SQLiteToolKind.settings.identity(database: database) }

    func makeView(app: AppModel) -> AnyView { AnyView(SQLiteDatabaseSettingsView(model: self)) }

    func refresh() {
        task?.cancel()
        task = Task { await load() }
    }

    func close() { task?.cancel() }

    /// The settings kept in the file, and those of each connection, in the order they show.
    static let fileSettings = SQLiteSetting.shown.filter(\.isStoredInFile)
    static let connectionSettings = SQLiteSetting.shown.filter { !$0.isStoredInFile }

    /// Reads every setting on one of the session's connections; whether it did. What was chosen but not applied stays
    /// chosen.
    @discardableResult
    func load() async -> Bool {
        guard let session else {
            problem = notConnected
            return false
        }
        isLoading = true
        defer { isLoading = false }
        let schema = database
        do {
            let read = try await session.withConnection(to: schema) { connection in
                await PuggleDBKit.SQLiteSettings.read(schema: schema, on: connection, session: session)
            }
            let before = values
            values = read
            for setting in Self.fileSettings where before == nil || drafts[setting] == before?[setting] {
                drafts[setting] = read[setting] ?? ""
            }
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

    /// Why the settings kept in the file can't change here; nil when they can.
    var editRefusal: String? {
        if connection.isReadOnly { return "The connection opens the file read-only: PuggleDB changes nothing in it." }
        if isTemporary { return "temp lasts only as long as its connection, so its settings aren’t worth changing." }
        return nil
    }

    func isEditable(_ setting: SQLiteSetting) -> Bool {
        setting.isStoredInFile && setting.isChangeable && editRefusal == nil
    }

    /// The values a setting offers. A journal mode other than WAL lasts only for the connection that sets it, and
    /// leaving WAL goes back to DELETE, so the file's journal mode is WAL or DELETE (and what it is now).
    func choices(for setting: SQLiteSetting) -> [String] {
        guard setting == .journalMode else { return setting.choices }
        var choices = ["DELETE", "WAL"]
        if let current = values?[setting], !current.isEmpty, !choices.contains(current) { choices.insert(current, at: 0) }
        return choices
    }

    /// The settings whose chosen value differs from what SQLite said, with the statements that change each.
    func changes() throws -> [Change] {
        guard let values else { return [] }
        var changes: [Change] = []
        for setting in Self.fileSettings where isEditable(setting) {
            let value = (drafts[setting] ?? "").trimmingCharacters(in: .whitespaces)
            let current = values[setting] ?? ""
            guard !value.isEmpty, value.caseInsensitiveCompare(current) != .orderedSame else { continue }
            let statements = try PuggleDBKit.SQLiteSettings.statements(changing: setting, to: value, schema: database, current: current)
            changes.append(Change(setting: setting, value: value, statements: statements))
        }
        return changes
    }

    var hasChanges: Bool { ((try? changes()) ?? []).isEmpty == false || changeProblem != nil }

    /// Why what's chosen can't be applied: a value a setting doesn't take.
    var changeProblem: String? {
        do {
            _ = try changes()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func revert() {
        for setting in Self.fileSettings { drafts[setting] = values?[setting] ?? "" }
    }

    /// Apply…: shows the statements, then has SQLite make each change in turn on one connection, and reads the settings
    /// again.
    func apply() {
        let changes: [Change]
        do {
            changes = try self.changes()
        } catch {
            notice = (error.localizedDescription, true)
            return
        }
        guard !changes.isEmpty, editRefusal == nil, let review = review(of: changes) else { return }
        review.present(over: hostWindow)
    }

    /// The review of changes; nil when the connection isn't open.
    func review(of changes: [Change]) -> RelationalChangeState? {
        let schema = database
        guard let runner = SQLiteToolChangeRunner(connection, perform: { session in try await Self.make(changes, schema: schema, session: session) }) else {
            return nil
        }
        let statements = changes.flatMap(\.statements)
        var change = RelationalChange(statements: statements, mode: .eachOnItsOwn, database: schema)
        change.runNote = "The statements run in turn on one connection, outside a transaction: if one fails, the ones before it stay done."
        var notes: [String] = []
        if changes.contains(where: { $0.setting.needsVacuum && $0.statements.count > 1 }) {
            notes.append("The VACUUM rebuilds the whole file: it needs room for a copy of the database, and every other connection waits until it’s done.")
        }
        if changes.contains(where: { $0.setting == .journalMode && $0.value.uppercased() != "WAL" }) {
            notes.append("Leaving WAL needs every other connection to the file closed: close its consoles and the other windows on it first.")
        }
        let names = changes.map(\.setting.displayName)
        let review = RelationalChangeState(title: changes.count == 1 ? "Change \(names[0])?" : "Change \(changes.count) Settings?",
                                           message: "In \(schema) of “\(connection.name)”: " + names.joined(separator: ", ") + ".",
                                           actionTitle: "Apply", connection: runner, change: change, notes: notes)
        review.onDone = { [weak self] in
            guard let self else { return }
            Task {
                await self.load()
                let now = changes.map { "\($0.setting.displayName) is \(self.values?[$0.setting] ?? $0.value)" }
                self.notice = (now.joined(separator: ", ") + ".", false)
            }
        }
        review.onPartlyApplied = { [weak self] in self?.refresh() }
        return review
    }

    /// Makes each change in turn on one of the session's connections. A failure says which statement failed and what
    /// stays applied.
    static func make(_ changes: [Change], schema: String, session: any SQLiteSession) async throws {
        let count = changes.reduce(0) { $0 + $1.statements.count }
        try await session.withConnection(to: schema) { connection in
            var applied: [String] = []
            for change in changes {
                do {
                    _ = try await PuggleDBKit.SQLiteSettings.change(change.setting, to: change.value, schema: schema, on: connection, session: session)
                } catch {
                    throw RelationalChange.Failure.of(error, at: applied.count, count: count, applied: applied)
                }
                applied += change.statements
            }
        }
    }
}

// MARK: The view

struct SQLiteDatabaseSettingsView: View {
    @Bindable var model: SQLiteDatabaseSettingsModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), database: model.database, tool: SQLiteToolKind.settings.title) {
                BarButton(symbol: "arrow.clockwise", help: "Read the settings again (⌘R)") { model.refresh() }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            if let values = model.values {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let problem = model.problem { SQLiteToolNote(text: problem) }
                        fileSettings(values)
                        connectionSettings(values)
                    }
                    .padding(12)
                }
                .background(Theme.canvas)
            } else {
                SQLiteToolLoading(isLoading: model.isLoading || model.problem == nil, problem: model.problem)
            }
        }
        .background(Theme.surface)
        .task { if model.values == nil { await model.load() } }
    }

    private func fileSettings(_ values: [SQLiteSetting: String]) -> some View {
        SQLiteToolSection(title: "Kept in the File", subtitle: "every connection sees them, now and after the file opens again") {
            if let refusal = model.editRefusal { SQLiteToolNote(text: refusal, symbol: "lock.fill", color: Theme.warning) }
            ForEach(SQLiteDatabaseSettingsModel.fileSettings) { setting in
                row(setting, value: values[setting])
            }
            if let problem = model.changeProblem { SQLiteToolNote(text: problem) }
            HStack {
                Spacer()
                Button("Revert") { model.revert() }
                    .disabled(!model.hasChanges)
                Button("Apply…") { model.apply() }
                    .disabled(!model.hasChanges || model.changeProblem != nil || model.editRefusal != nil)
            }
        }
    }

    private func connectionSettings(_ values: [SQLiteSetting: String]) -> some View {
        SQLiteToolSection(title: "For Each Connection", subtitle: "as PuggleDB’s connections to the file have them") {
            Text("These last for the connection that sets them, until it closes, so each of PuggleDB’s connections to the file has its own. "
                + "PuggleDB opens every connection with foreign keys and the busy timeout from the connection’s settings (Edit Connection…); "
                + "set the others with PRAGMA in a console, for that console’s own connection.")
                .font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            ForEach(SQLiteDatabaseSettingsModel.connectionSettings) { setting in
                row(setting, value: values[setting])
            }
        }
    }

    private func row(_ setting: SQLiteSetting, value: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(setting.displayName).font(.db(12)).foregroundStyle(Theme.textSecondary).frame(width: 160, alignment: .trailing)
            VStack(alignment: .leading, spacing: 3) {
                if model.isEditable(setting) {
                    editor(setting)
                } else {
                    Text(value.map { $0.isEmpty ? "—" : $0 } ?? "Not read").font(.code(12)).textSelection(.enabled)
                }
                Text(setting.explanation).font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func editor(_ setting: SQLiteSetting) -> some View {
        let draft = Binding(get: { model.drafts[setting] ?? "" }, set: { model.drafts[setting] = $0 })
        let choices = model.choices(for: setting)
        if choices.isEmpty {
            TextField(setting.displayName, text: draft)
                .labelsHidden()
                .font(.code(12))
                .frame(width: 160)
        } else {
            Picker(setting.displayName, selection: draft) {
                ForEach(choices, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
        }
    }
}
