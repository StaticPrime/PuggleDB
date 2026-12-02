import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Privileges sheet's contents for one account or role: its privileges at every level (the server, databases,
/// tables, columns, procedures and functions), each level's privileges ticked in a grid with its grant option, the
/// server level's dynamic privileges each with its own; levels added (a database chosen from the list is matched
/// exactly, `_` and `%` escaped unless partial revokes are on) and removed; and the GRANT and REVOKE statements that
/// take the server from what it has to what's ticked, shown before they run. Privileges Amazon Aurora's master user
/// can't grant are named and block Apply.
@MainActor
@Observable
final class MySQLGrantEditorState {
    /// One level's privileges as the grid edits them.
    struct Level: Identifiable, Hashable {
        var level: MySQLPrivilegeLevel
        /// Its static privileges, in GRANT's words.
        var privileges: Set<String> = []
        /// The level's grant option, which its static privileges share (a column's is its table's).
        var withGrantOption = false
        /// The server level's dynamic privileges, each with its own grant option.
        var dynamic: [String: Bool] = [:]

        var id: MySQLPrivilegeLevel { level }

        var isEmpty: Bool { privileges.isEmpty && dynamic.isEmpty && !withGrantOption }
    }

    /// The kinds of level the Add row offers.
    enum NewLevelKind: String, CaseIterable, Identifiable {
        case database = "Database"
        case table = "Table"
        case column = "Column"
        case procedure = "Procedure"
        case function = "Function"
        var id: Self { self }
    }

    /// The sheet being shown, for the self-tests.
    static weak var shown: MySQLGrantEditorState?

    let grantee: MySQLAccountName
    let isRole: Bool
    let connection: RelationalOpenConnection
    let original: [MySQLGrant]
    let dynamicPrivileges: [MySQLDynamicPrivilege]
    let partialRevokes: Bool
    var levels: [Level]
    var selection: MySQLPrivilegeLevel?
    let runner = MySQLServerChangeRunner()
    // The Add row.
    var newKind: NewLevelKind = .database { didSet { loadNames(); if newKind == .column { loadColumns() } } }
    var newDatabase = "" { didSet { if newDatabase != oldValue { newName = ""; newColumn = ""; loadNames() } } }
    var newIsPattern = false
    var newPattern = ""
    var newName = "" { didSet { if newName != oldValue { newColumn = ""; if newKind == .column { loadColumns() } } } }
    var newColumn = ""
    private(set) var nameChoices: [String] = []
    private(set) var columnChoices: [String] = []
    @ObservationIgnored var onDone: (() -> Void)?
    @ObservationIgnored var close: () -> Void = {}
    @ObservationIgnored weak var window: NSWindow?

    init(grantee: MySQLAccountName, isRole: Bool, connection: RelationalOpenConnection, original: [MySQLGrant], dynamicPrivileges: [MySQLDynamicPrivilege],
         partialRevokes: Bool, focus: MySQLPrivilegeLevel?) {
        self.grantee = grantee
        self.isRole = isRole
        self.connection = connection
        self.original = original
        self.dynamicPrivileges = dynamicPrivileges
        self.partialRevokes = partialRevokes
        var levels = Self.levels(from: original)
        if !levels.contains(where: { $0.level == .global }) { levels.insert(Level(level: .global), at: 0) }
        if let focus, !levels.contains(where: { $0.level == focus }) { levels.append(Level(level: focus)) }
        self.levels = Self.sorted(levels)
        selection = focus ?? .global
        newDatabase = Self.databaseChoices(of: connection).first ?? ""
    }

    /// Reads what the account has, then shows its sheet; a read that fails says so in an alert.
    static func open(for grantee: MySQLAccountName, isRole: Bool, focus: MySQLPrivilegeLevel?, connection: RelationalOpenConnection, over window: NSWindow?,
                     done: @escaping () -> Void) {
        guard let session = connection.mySQLSession else { return }
        Task {
            do {
                let grants = try await MySQLAccounts.grants(for: grantee, session: session)
                let dynamic = (try? await MySQLAccounts.dynamicPrivileges(session: session)) ?? []
                let settings = try? await MySQLAccounts.settings(session: session)
                let state = MySQLGrantEditorState(grantee: grantee, isRole: isRole, connection: connection, original: grants, dynamicPrivileges: dynamic,
                                                  partialRevokes: settings?.partialRevokes ?? false, focus: focus)
                state.onDone = done
                state.present(over: window)
            } catch {
                if error is CancellationError { return }
                tell("PuggleDB couldn’t read \(grantee)’s privileges.", MySQLServerText.message(error), over: window)
            }
        }
    }

    // MARK: Levels and grants

    /// The grid's levels for grants as the server has them: one per level, the dynamic privileges' options kept.
    static func levels(from grants: [MySQLGrant]) -> [Level] {
        var byLevel: [MySQLPrivilegeLevel: Level] = [:]
        for grant in grants {
            var level = byLevel[grant.level] ?? Level(level: grant.level)
            let dynamic = grant.privileges.filter(MySQLPrivileges.isDynamic)
            for privilege in dynamic { level.dynamic[privilege] = grant.withGrantOption || (level.dynamic[privilege] ?? false) }
            let statics = grant.privileges.filter { !MySQLPrivileges.isDynamic($0) }
            level.privileges.formUnion(statics)
            if !statics.isEmpty || grant.privileges.isEmpty { level.withGrantOption = level.withGrantOption || grant.withGrantOption }
            byLevel[grant.level] = level
        }
        return sorted(Array(byLevel.values))
    }

    /// Grants for the grid's levels, as the Kit compares them: a level's static privileges with its grant option, and
    /// the dynamic ones split by theirs.
    static func grants(from levels: [Level], grantee: MySQLAccountName) -> [MySQLGrant] {
        var grants: [MySQLGrant] = []
        for level in levels {
            let statics = MySQLPrivileges.ordered(level.privileges)
            let option = level.withGrantOption && level.level.kind != .column
            if !statics.isEmpty || option {
                grants.append(MySQLGrant(grantee: grantee, level: level.level, privileges: statics, withGrantOption: option))
            }
            let withOption = MySQLPrivileges.ordered(level.dynamic.filter(\.value).keys)
            let without = MySQLPrivileges.ordered(level.dynamic.filter { !$0.value }.keys)
            if !withOption.isEmpty { grants.append(MySQLGrant(grantee: grantee, level: level.level, privileges: withOption, withGrantOption: true)) }
            if !without.isEmpty { grants.append(MySQLGrant(grantee: grantee, level: level.level, privileges: without)) }
        }
        return grants
    }

    /// The server first, then databases, tables, columns and routines, each by name.
    static func sorted(_ levels: [Level]) -> [Level] {
        let order: [MySQLPrivilegeLevel.Kind] = [.global, .database, .table, .column, .routine]
        return levels.sorted {
            let (a, b) = (order.firstIndex(of: $0.level.kind) ?? 9, order.firstIndex(of: $1.level.kind) ?? 9)
            return a != b ? a < b : $0.level.displayName.localizedStandardCompare($1.level.displayName) == .orderedAscending
        }
    }

    var newGrants: [MySQLGrant] { Self.grants(from: levels, grantee: grantee) }

    var change: MySQLServerAdminChange {
        guard let server = connection.mySQLServerInfo else { return MySQLServerAdminChange() }
        return MySQLAccounts.grantChanges(for: grantee, from: original, to: newGrants, server: server)
    }

    var problems: [String] {
        guard let server = connection.mySQLServerInfo else { return [mySQLServerNotConnected] }
        return MySQLAccounts.grantProblems(for: grantee, from: original, to: newGrants, server: server)
    }

    var areaRefusal: String? { MySQLServerAccess.of(connection).refusal(.accounts) }

    var canApply: Bool {
        let change = change
        return !runner.isRunning && problems.isEmpty && change.refusal == nil && !change.isEmpty && areaRefusal == nil
            && connection.mySQLSession != nil && !connection.isReadOnly
    }

    var selectedIndex: Int? { levels.firstIndex { $0.level == selection } }

    /// The privileges the grid offers for a level, static ones first.
    func choices(for level: MySQLPrivilegeLevel) -> (statics: [String], dynamic: [String]) {
        let all = MySQLPrivileges.privileges(for: level.kind, dynamic: dynamicPrivileges.map(\.name))
        return (all.filter { !MySQLPrivileges.isDynamic($0) }, level.kind == .global ? all.filter(MySQLPrivileges.isDynamic) : [])
    }

    /// What a privilege allows, for its tooltip.
    func summary(of privilege: String) -> String {
        dynamicPrivileges.first { $0.name == privilege }?.summary.nilIfBlank ?? MySQLPrivileges.summary(of: privilege) ?? privilege
    }

    func removeSelected() {
        guard let index = selectedIndex else { return }
        if levels[index].level == .global {
            levels[index] = Level(level: .global)
        } else {
            levels.remove(at: index)
            selection = levels.first?.level
        }
    }

    // MARK: Adding a level

    static func databaseChoices(of connection: RelationalOpenConnection) -> [String] {
        (connection.databases ?? []).map(\.name).filter { $0.lowercased() != "information_schema" }
    }

    /// The level the Add row describes, or nil while it's missing something.
    var newLevel: MySQLPrivilegeLevel? {
        switch newKind {
        case .database:
            if newIsPattern { return newPattern.isEmpty ? nil : .database(newPattern) }
            return newDatabase.isEmpty ? nil : .database(exactly: newDatabase, partialRevokes: partialRevokes)
        case .table: return newDatabase.isEmpty || newName.isEmpty ? nil : .table(database: newDatabase, table: newName)
        case .column:
            return newDatabase.isEmpty || newName.isEmpty || newColumn.isEmpty ? nil : .column(database: newDatabase, table: newName, column: newColumn)
        case .procedure: return newDatabase.isEmpty || newName.isEmpty ? nil : .procedure(database: newDatabase, name: newName)
        case .function: return newDatabase.isEmpty || newName.isEmpty ? nil : .function(database: newDatabase, name: newName)
        }
    }

    func addLevel() {
        guard let level = newLevel else { return }
        if !levels.contains(where: { $0.level == level }) { levels = Self.sorted(levels + [Level(level: level)]) }
        selection = level
    }

    /// Reads the tables or routines of the Add row's database for its name picker.
    private func loadNames() {
        nameChoices = []
        guard newKind != .database, !newDatabase.isEmpty, let session = connection.mySQLSession else { return }
        let (sql, parameters): (String, [String]) = switch newKind {
        case .table, .column: ("SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = ? ORDER BY TABLE_NAME", [newDatabase])
        case .procedure: ("SELECT ROUTINE_NAME FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = ? AND ROUTINE_TYPE = 'PROCEDURE' ORDER BY ROUTINE_NAME", [newDatabase])
        case .function: ("SELECT ROUTINE_NAME FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = ? AND ROUTINE_TYPE = 'FUNCTION' ORDER BY ROUTINE_NAME", [newDatabase])
        case .database: ("", [])
        }
        let kind = newKind, database = newDatabase
        Task {
            let names = await Self.names(sql, parameters, session: session)
            guard kind == newKind, database == newDatabase else { return }
            nameChoices = names
            if newName.isEmpty { newName = names.first ?? "" }
        }
    }

    private func loadColumns() {
        columnChoices = []
        guard !newDatabase.isEmpty, !newName.isEmpty, let session = connection.mySQLSession else { return }
        let table = newName
        Task {
            let names = await Self.names("SELECT COLUMN_NAME FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = ? AND TABLE_NAME = ? ORDER BY ORDINAL_POSITION",
                                         [newDatabase, table], session: session)
            guard table == newName else { return }
            columnChoices = names
            if newColumn.isEmpty { newColumn = names.first ?? "" }
        }
    }

    private static func names(_ sql: String, _ parameters: [String], session: any MySQLSession) async -> [String] {
        let results = try? await session.execute(sql, parameters: parameters.map { RelationalParameter(value: $0) }, in: "")
        return results?.last(where: \.hasResultSet)?.rows.compactMap { $0.first ?? nil } ?? []
    }

    // MARK: Applying

    func apply() async -> Bool {
        guard canApply else { return false }
        guard await runner.run(change, on: connection, area: .accounts, risk: .edit, title: "Change \(grantee)’s privileges?", action: "Apply",
                               window: window) else { return false }
        close()
        onDone?()
        return true
    }

    func present(over window: NSWindow?) {
        self.window = window
        Self.shown = self
        RelationalSheet.present("Privileges of \(grantee)", over: window) { closer in
            self.close = { [weak self] in
                closer.close()
                if Self.shown === self { Self.shown = nil }
            }
            return MySQLGrantEditorSheet(state: self)
        }
    }
}

private extension String {
    var nilIfBlank: String? { trimmingCharacters(in: .whitespaces).isEmpty ? nil : self }
}

// MARK: The sheet

/// The Privileges sheet: the levels on the left with the Add row, the selected level's grid on the right, then the
/// statements and Apply.
struct MySQLGrantEditorSheet: View {
    @Bindable var state: MySQLGrantEditorState

    var body: some View {
        let change = state.change
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "key.fill").foregroundStyle(Theme.accent)
                    Text("Privileges of \(state.grantee.description)").font(.db(15, .bold)).lineLimit(1).truncationMode(.middle)
                    if state.isRole { RelationalBadge(text: "Role", color: Theme.accent) }
                }
                HStack(alignment: .top, spacing: 12) {
                    levelList
                        .frame(width: 250)
                    grid
                        .frame(maxWidth: .infinity)
                }
                .frame(height: 320)
                MySQLServerScriptPreview(change: change, connection: state.connection, height: 92, emptyText: "Nothing to change yet: tick or untick privileges above.")
                MySQLServerChangeStatus(change: change, problems: state.problems, runner: state.runner, areaRefusal: state.areaRefusal)
            }
            .padding(18)
            Divider()
            MySQLServerChangeButtons(change: change, problems: state.problems, runner: state.runner, connection: state.connection, actionTitle: "Apply", canApply: state.canApply,
                                     cancel: { state.close() }, apply: { Task { await state.apply() } })
                .padding(14)
        }
        .frame(width: 800)
    }

    private var levelList: some View {
        VStack(alignment: .leading, spacing: 6) {
            List(selection: $state.selection) {
                ForEach(state.levels) { level in
                    HStack(spacing: 6) {
                        Image(systemName: Self.symbol(of: level.level)).font(.system(size: 11)).foregroundStyle(Theme.accent).frame(width: 14)
                        Text(level.level.displayName).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(level.isEmpty ? Theme.textTertiary : Theme.textPrimary)
                        Spacer(minLength: 2)
                        if !level.isEmpty {
                            Text("\(level.privileges.count + level.dynamic.count)").font(.db(10.5)).foregroundStyle(Theme.textTertiary).monospacedDigit()
                        }
                    }
                    .tag(level.level)
                    .help(level.level.isPattern ? "\(level.level.displayName): _ and % match any characters" : level.level.displayName)
                }
            }
            .listStyle(.bordered)
            HStack(spacing: 6) {
                Button { state.removeSelected() } label: { Image(systemName: "minus") }
                    .disabled(state.selectedIndex == nil)
                    .help(state.selection == .global ? "Take away every server-level privilege" : "Take away every privilege at the selected level")
                    .accessibilityLabel("Remove the selected level")
                Spacer()
            }
            addRow
        }
    }

    private var addRow: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Add a level").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
            Picker("Kind", selection: $state.newKind) {
                ForEach(MySQLGrantEditorState.NewLevelKind.allCases) { kind in Text(kind.rawValue).tag(kind) }
            }
            .labelsHidden()
            if state.newKind == .database && state.newIsPattern {
                TextField("Pattern", text: $state.newPattern, prompt: Text("app\\_%")).font(.code(11.5))
            } else {
                Picker("Database", selection: $state.newDatabase) {
                    ForEach(MySQLGrantEditorState.databaseChoices(of: state.connection), id: \.self) { name in Text(name).tag(name) }
                }
                .labelsHidden()
            }
            if state.newKind == .database {
                Toggle("A pattern (_ and % match any characters)", isOn: $state.newIsPattern).toggleStyle(.checkbox).font(.db(11))
            } else {
                Picker("Name", selection: $state.newName) {
                    if state.nameChoices.isEmpty { Text("None").tag("") }
                    ForEach(state.nameChoices, id: \.self) { name in Text(name).tag(name) }
                }
                .labelsHidden()
                if state.newKind == .column {
                    Picker("Column", selection: $state.newColumn) {
                        if state.columnChoices.isEmpty { Text("None").tag("") }
                        ForEach(state.columnChoices, id: \.self) { name in Text(name).tag(name) }
                    }
                    .labelsHidden()
                }
            }
            Button("Add") { state.addLevel() }
                .disabled(state.newLevel == nil)
        }
        .controlSize(.small)
    }

    @ViewBuilder
    private var grid: some View {
        if let index = state.selectedIndex {
            let level = state.levels[index]
            let choices = state.choices(for: level.level)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(level.level.kind == .global ? "On the whole server" : level.level.displayName).font(.db(13, .semibold)).lineLimit(1)
                    Spacer()
                    Button("All") { state.levels[index].privileges = Set(choices.statics) }.controlSize(.small)
                    Button("None") {
                        state.levels[index].privileges = []
                        state.levels[index].dynamic = [:]
                    }
                    .controlSize(.small)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8, alignment: .leading)], alignment: .leading, spacing: 5) {
                            ForEach(choices.statics, id: \.self) { privilege in
                                Toggle(privilege, isOn: Binding(get: { state.levels[index].privileges.contains(privilege) }, set: { on in
                                    if on { state.levels[index].privileges.insert(privilege) } else { state.levels[index].privileges.remove(privilege) }
                                }))
                                .help(state.summary(of: privilege))
                            }
                        }
                        if level.level.kind == .column {
                            Text("A column’s grant option is its table’s: give it at the table’s level.").font(.db(11)).foregroundStyle(Theme.textTertiary)
                        } else {
                            Toggle("Can grant these to others (WITH GRANT OPTION)", isOn: $state.levels[index].withGrantOption)
                        }
                        if !choices.dynamic.isEmpty {
                            Divider()
                            Text("Dynamic privileges").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                            ForEach(choices.dynamic, id: \.self) { privilege in
                                HStack {
                                    Toggle(privilege, isOn: Binding(get: { state.levels[index].dynamic[privilege] != nil }, set: { on in
                                        state.levels[index].dynamic[privilege] = on ? false : nil
                                    }))
                                    .font(.code(11.5))
                                    .help(state.summary(of: privilege))
                                    Spacer()
                                    Toggle("Can grant", isOn: Binding(get: { state.levels[index].dynamic[privilege] == true }, set: { on in
                                        state.levels[index].dynamic[privilege] = on
                                    }))
                                    .disabled(state.levels[index].dynamic[privilege] == nil)
                                }
                            }
                        }
                    }
                    .toggleStyle(.checkbox)
                    .font(.db(12))
                    .padding(.trailing, 6)
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Theme.bar))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.divider))
        } else {
            Text("Select a level.").font(.db(12)).foregroundStyle(Theme.textTertiary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    static func symbol(of level: MySQLPrivilegeLevel) -> String {
        switch level.kind {
        case .global: "server.rack"
        case .database: "cylinder"
        case .table: "tablecells"
        case .column: "list.bullet.indent"
        case .routine: "function"
        }
    }
}
