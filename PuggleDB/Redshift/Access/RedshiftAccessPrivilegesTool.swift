import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Privileges tab of a Redshift object (Connection ▸ Privileges, or Privileges in an object's context menu): who
/// holds what on a database, schema, table, view, function, procedure, language or model, read with SHOW GRANTS (or
/// the object's privilege views where that's refused), and edited in place.
///
/// The grid has a row for each user, group and role that holds something (PUBLIC too) and a column for each privilege
/// the object's kind takes; a click turns a privilege on, then (for a user) on with the grant option, then off. A table's
/// or view's column grants, and a database's or schema's grants on every object of a kind in it (scoped grants), have
/// lists of their own. Nothing is sent until Review Changes… shows the GRANT and REVOKE statements, never with CASCADE.
/// What a reader sees depends on who it is: only a superuser sees every grant.
@Observable
final class RedshiftAccessPrivilegesModel: RelationalTabModel {
    enum Pane: String, CaseIterable, Identifiable {
        case object = "On It"
        case columns = "Columns"
        case scoped = "On Everything in It"
        var id: Self { self }
    }

    /// A privilege of a grantee, as the grid shows it.
    enum Cell: Equatable {
        case none
        case granted
        /// Granted WITH GRANT OPTION.
        case grantable
    }

    static func identity(of object: RedshiftGrantObject) -> String {
        RelationalTabIdentity.make("redshift:privileges", object.type.id, object.database, object.schema, object.name, object.argumentTypes)
    }

    let connection: RelationalOpenConnection
    let object: RedshiftGrantObject
    @ObservationIgnored weak var hostWindow: NSWindow?
    @ObservationIgnored weak var controller: RedshiftWindowController?
    var pane: Pane = .object
    var search = ""
    var notice: (text: String, isError: Bool)?

    private(set) var original: [RedshiftGrant] = []
    /// The grants as edited, sent as GRANT and REVOKE by Review Changes….
    var edited: [RedshiftGrant] = []
    /// Grantees added to the grid that hold nothing yet.
    private(set) var addedGrantees: [RedshiftGrantee] = []
    private(set) var problem: String?
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    var columnSelection = Set<RedshiftGrant.ID>()
    var scopedSelection = Set<RedshiftGrant.ID>()

    /// The users, groups and roles grants can go to, read when Add… is first used.
    private(set) var principals: RedshiftAccessPrincipals?
    private(set) var principalsProblem: String?
    /// The table's or view's columns, read when Add… of a column grant is first used; empty when they couldn't be.
    private(set) var columnNames: [String] = []

    init(connection: RelationalOpenConnection, object: RedshiftGrantObject) {
        self.connection = connection
        self.object = object
    }

    var tabArea: RelationalTabArea { .tool }
    var tabTitle: String { "Privileges: " + object.displayName }
    var tabSymbol: String { "key" }
    var tabIdentity: String? { Self.identity(of: object) }

    func makeView(app: AppModel) -> AnyView { AnyView(RedshiftAccessPrivilegesView(model: self)) }

    func close() {}

    func refresh() {
        Task { await load() }
    }

    /// A tab with changes not reviewed asks before it closes.
    func askBeforeClosing(over window: NSWindow?, then close: @escaping () -> Void) {
        guard !statements.isEmpty else {
            close()
            return
        }
        Task {
            if await ask("Discard the privilege changes?", "\(RedshiftAccessWords.plural(statements.count, "statement")) for \(object.displayName) haven’t been reviewed and run.",
                         action: "Discard", destructive: true, over: window) {
                close()
            }
        }
    }

    /// The panes the object's kind has.
    var panes: [Pane] {
        [.object] + (object.type.takesColumnGrants ? [.columns] : []) + (RedshiftGrantScope.scopes(in: object.type).isEmpty ? [] : [.scoped])
    }

    // MARK: Reading

    /// Reads the grants again; what was edited and not run is let go.
    func load() async {
        guard let session = connection.session else {
            problem = "“\(connection.name)” isn’t connected."
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            let grants = try await RedshiftGrantCatalog.grants(on: object, session: session)
            original = grants
            edited = grants
            addedGrantees = []
            problem = nil
        } catch {
            if connection.noteFailure(error) { return }
            problem = RedshiftAccessWords.message(error)
        }
        hasLoaded = true
        columnSelection = []
        scopedSelection = []
    }

    /// Reads the users, groups and roles (and a table's columns) the Add… choices offer, once.
    func loadChoices() async {
        guard let session = connection.session else { return }
        if principals == nil {
            do {
                principals = try await RedshiftAccessCatalog.principals(session: session)
                principalsProblem = nil
            } catch {
                if connection.noteFailure(error) { return }
                principalsProblem = RedshiftAccessWords.message(error)
            }
        }
        if object.type.takesColumnGrants, columnNames.isEmpty, let catalog = connection.dialect?.catalog {
            columnNames = (try? await catalog.columns(of: object.ref, session: session).map(\.name)) ?? []
        }
    }

    // MARK: The grid

    /// The privileges the grid has a column for: those GRANT takes on the object's kind.
    var privileges: [String] { object.type.privileges }

    /// The grid's rows: everyone who holds something on the object itself, and those added, PUBLIC first.
    var grantees: [RedshiftGrantee] {
        var seen = Set<RedshiftGrantee>()
        let all = (edited.filter(\.isOnObject).map(\.grantee) + original.filter(\.isOnObject).map(\.grantee) + addedGrantees).filter { seen.insert($0).inserted }
        return all.sorted { $0.precedes($1) }
    }

    var shownGrantees: [RedshiftGrantee] {
        grantees.filter { RedshiftAccessWords.matches(search, $0.name, $0.kind.title) }
    }

    func cell(_ grantee: RedshiftGrantee, _ privilege: String, in grants: [RedshiftGrant]? = nil) -> Cell {
        guard let grant = (grants ?? edited).first(where: { $0.isOnObject && $0.grantee == grantee && $0.privilege == privilege }) else { return .none }
        return grant.grantOption ? .grantable : .granted
    }

    func isChanged(_ grantee: RedshiftGrantee, _ privilege: String) -> Bool {
        cell(grantee, privilege) != cell(grantee, privilege, in: original)
    }

    /// Privileges SHOW GRANTS lists that GRANT doesn't take on their own (a table's RULE and TRIGGER, which ALL gives).
    func otherPrivileges(of grantee: RedshiftGrantee) -> [String] {
        edited.filter { $0.isOnObject && $0.grantee == grantee && !privileges.contains($0.privilege) }.map(\.privilege)
    }

    func set(_ grantee: RedshiftGrantee, _ privilege: String, to cell: Cell) {
        guard changeRefusal == nil else { return }
        edited.removeAll { $0.isOnObject && $0.grantee == grantee && $0.privilege == privilege }
        guard cell != .none else { return }
        let grantor = original.first { $0.isOnObject && $0.grantee == grantee && $0.privilege == privilege }?.grantor ?? ""
        edited.append(RedshiftGrant(privilege: privilege, object: object, grantee: grantee, grantOption: cell == .grantable && grantee.takesGrantOption,
                                    grantor: grantor))
    }

    /// A click on a cell: off, on, on with the grant option (users only), then off again.
    func cycle(_ grantee: RedshiftGrantee, _ privilege: String) {
        let next: Cell = switch cell(grantee, privilege) {
        case .none: .granted
        case .granted: grantee.takesGrantOption ? .grantable : .none
        case .grantable: .none
        }
        set(grantee, privilege, to: next)
    }

    /// Every privilege on, or off, for a row.
    func setAll(_ grantee: RedshiftGrantee, to cell: Cell) {
        for privilege in privileges { set(grantee, privilege, to: cell) }
        if cell == .none { edited.removeAll { $0.isOnObject && $0.grantee == grantee } }
    }

    func addGrantee(_ grantee: RedshiftGrantee) {
        if !grantees.contains(grantee) { addedGrantees.append(grantee) }
        search = ""
    }

    // MARK: Columns and scoped grants

    var columnGrants: [RedshiftGrant] {
        edited.filter { $0.column != nil }.filter { RedshiftAccessWords.matches(search, $0.column ?? "", $0.privilege, $0.grantee.name) }
    }

    var scopedGrants: [RedshiftGrant] {
        edited.filter { $0.scope != nil }.filter { RedshiftAccessWords.matches(search, $0.scope?.title ?? "", $0.privilege, $0.grantee.name) }
    }

    func isNew(_ grant: RedshiftGrant) -> Bool { !original.contains(grant) }

    func addColumnGrants(_ privileges: [String], columns: [String], to grantee: RedshiftGrantee) {
        guard changeRefusal == nil else { return }
        for column in columns {
            for privilege in privileges {
                let grant = RedshiftGrant(privilege: privilege, object: object, column: column, grantee: grantee)
                if !edited.contains(where: { $0.id == grant.id }) { edited.append(grant) }
            }
        }
    }

    func addScopedGrants(_ privileges: [String], scope: RedshiftGrantScope, to grantee: RedshiftGrantee, grantOption: Bool) {
        guard changeRefusal == nil else { return }
        for privilege in privileges {
            let grant = RedshiftGrant(privilege: privilege, object: object, scope: scope, grantee: grantee, grantOption: grantOption && grantee.takesGrantOption)
            edited.removeAll { $0.id == grant.id }
            edited.append(grant)
        }
    }

    func remove(_ ids: Set<RedshiftGrant.ID>) {
        guard changeRefusal == nil else { return }
        edited.removeAll { ids.contains($0.id) }
        columnSelection.subtract(ids)
        scopedSelection.subtract(ids)
    }

    // MARK: Changing

    var changeRefusal: String? {
        if connection.isReadOnly { return "“\(connection.name)” is read-only, so its privileges are shown but can’t be changed here." }
        if !object.type.isKnown { return "PuggleDB doesn’t know what a \(object.type.title.lowercased()) takes, so its privileges are only shown." }
        return nil
    }

    /// The statements that take the object's grants from what was read to what's edited.
    var statements: [String] {
        RedshiftGrantSQL.changes(from: original, to: edited, on: object)
    }

    /// Revert: back to the grants as read.
    func revert() {
        edited = original
        addedGrantees = []
    }

    func reviewChanges() {
        let statements = statements
        guard changeRefusal == nil, !statements.isEmpty else { return }
        guard let runner = RedshiftAccessRunner(connection), let session = connection.session else {
            notice = ("“\(connection.name)” isn’t connected.", true)
            return
        }
        let state = RelationalChangeState(
            title: "Change the privileges on \(object.displayName)?",
            message: "The statements run in one transaction: if one fails, none of them is applied. Nothing is revoked with CASCADE: privileges others were given on by a grantee stay.",
            actionTitle: "Change Privileges", connection: runner,
            change: RelationalChange(statements: statements, mode: .together, database: object.statementDatabase(default: session.defaultDatabase)))
        state.onDone = { [weak self] in
            self?.notice = ("The privileges on \(self?.object.displayName ?? "it") were changed.", false)
            self?.refresh()
        }
        state.present(over: hostWindow)
    }

    /// Opens Users, Groups and Roles at a grantee.
    func showGrantee(_ grantee: RedshiftGrantee) {
        guard let controller else { return }
        let model = controller.openRedshiftUsersGroupsAndRoles(on: connection)
        switch grantee.kind {
        case .user: model.select(.users, grantee.name)
        case .group: model.select(.groups, grantee.name)
        case .role: model.select(.roles, grantee.name)
        default: break
        }
    }
}

// MARK: The view

struct RedshiftAccessPrivilegesView: View {
    @Bindable var model: RedshiftAccessPrivilegesModel
    @State private var addingGrantee = false
    @State private var addingColumns = false
    @State private var addingScoped = false

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), database: model.object.database,
                                 item: model.object.type == .database ? nil : (RedshiftAccessWords.symbol(of: model.object.type), model.object.displayName),
                                 tool: "Privileges") { EmptyView() }
            Divider()
            filterBar
            Divider()
            if let refusal = model.changeRefusal {
                RedshiftAccessProblemBox(text: refusal, symbol: "lock.fill").padding(.horizontal, 8).padding(.vertical, 4)
                Divider()
            }
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            switch model.pane {
            case .object: RedshiftAccessPrivilegeGrid(model: model)
            case .columns: RedshiftAccessColumnGrantList(model: model)
            case .scoped: RedshiftAccessScopedGrantList(model: model)
            }
            Divider()
            RelationalStatusBar {
                if model.isLoading { ProgressView().controlSize(.small) }
                Text("\(model.object.type.title) \(model.object.displayName): \(RedshiftAccessWords.plural(model.grantees.count, "grantee"))")
                Spacer()
                let pending = model.statements.count
                if pending > 0 {
                    Text("\(RedshiftAccessWords.plural(pending, "statement")) to review").foregroundStyle(Theme.accentText)
                } else {
                    Text("Only a superuser sees every grant").foregroundStyle(Theme.textTertiary).lineLimit(1)
                }
            }
        }
        .background(Theme.surface)
        .task { if !model.hasLoaded { await model.load() } }
    }

    private var filterBar: some View {
        RelationalToolFilterBar {
            if model.panes.count > 1 {
                Picker("Show", selection: $model.pane) {
                    ForEach(model.panes) { pane in Text(pane.rawValue).tag(pane) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                .accessibilityLabel("Which grants")
            }
            RelationalSearchField(text: $model.search, placeholder: "Search grantees and privileges", width: 200)
            Spacer()
            BarButton(symbol: "arrow.clockwise", help: "Read the grants again; changes not run are let go") { model.refresh() }
            BarDivider()
            let refusal = model.changeRefusal
            switch model.pane {
            case .object:
                BarButton(title: "Add Grantee…", symbol: "person.badge.plus", help: refusal ?? "Add a user, group, role or PUBLIC to the grid", isDisabled: refusal != nil) {
                    addingGrantee = true
                    Task { await model.loadChoices() }
                }
                .popover(isPresented: $addingGrantee) { RedshiftAccessAddGranteePopover(model: model, isPresented: $addingGrantee) }
            case .columns:
                BarButton(title: "Add…", symbol: "plus.circle", help: refusal ?? "Grant SELECT or UPDATE on some columns", isDisabled: refusal != nil) {
                    addingColumns = true
                    Task { await model.loadChoices() }
                }
                .popover(isPresented: $addingColumns) { RedshiftAccessAddColumnsPopover(model: model, isPresented: $addingColumns) }
                BarButton(title: "Remove", symbol: "minus.circle", help: refusal ?? "Revoke the selected column grants",
                          isDisabled: refusal != nil || model.columnSelection.isEmpty) { model.remove(model.columnSelection) }
            case .scoped:
                BarButton(title: "Add…", symbol: "plus.circle", help: refusal ?? "Grant privileges on every object of a kind in it", isDisabled: refusal != nil) {
                    addingScoped = true
                    Task { await model.loadChoices() }
                }
                .popover(isPresented: $addingScoped) { RedshiftAccessAddScopedPopover(model: model, isPresented: $addingScoped) }
                BarButton(title: "Remove", symbol: "minus.circle", help: refusal ?? "Revoke the selected grants",
                          isDisabled: refusal != nil || model.scopedSelection.isEmpty) { model.remove(model.scopedSelection) }
            }
            BarDivider()
            BarButton(title: "Revert", symbol: "arrow.uturn.backward", help: "Back to the grants as read", isDisabled: model.statements.isEmpty) { model.revert() }
            BarButton(title: "Review Changes…", symbol: "checkmark.circle", help: "See the GRANT and REVOKE statements, then run them", isProminent: !model.statements.isEmpty,
                      isDisabled: model.statements.isEmpty || refusal != nil) { model.reviewChanges() }
        }
    }
}

/// Who holds what on the object itself: a row for each grantee, a column for each privilege.
private struct RedshiftAccessPrivilegeGrid: View {
    @Bindable var model: RedshiftAccessPrivilegesModel

    var body: some View {
        ScrollView([.vertical, .horizontal]) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    Text("Grantee").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary).frame(width: 220, alignment: .leading).padding(.leading, 12)
                    ForEach(model.privileges, id: \.self) { privilege in
                        Text(privilege).font(.code(10.5, .semibold)).foregroundStyle(Theme.textSecondary).frame(width: 84)
                    }
                    Text("Also").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary).frame(width: 120, alignment: .leading)
                }
                .frame(height: 28)
                Divider()
                ForEach(model.shownGrantees) { grantee in
                    GridRow {
                        RedshiftAccessGranteeLabel(grantee: grantee).frame(width: 220, alignment: .leading).padding(.leading, 12)
                        ForEach(model.privileges, id: \.self) { privilege in
                            RedshiftAccessPrivilegeCell(model: model, grantee: grantee, privilege: privilege)
                        }
                        Text(model.otherPrivileges(of: grantee).joined(separator: ", ")).font(.code(11)).foregroundStyle(Theme.textTertiary)
                            .frame(width: 120, alignment: .leading).help("Listed by Redshift, given by ALL: not granted on their own")
                    }
                    .frame(height: 28)
                    .contextMenu {
                        Button("Grant Every Privilege") { model.setAll(grantee, to: .granted) }.disabled(model.changeRefusal != nil)
                        Button("Revoke Every Privilege") { model.setAll(grantee, to: .none) }.disabled(model.changeRefusal != nil)
                        if [.user, .group, .role].contains(grantee.kind) {
                            Divider()
                            Button("Show \(grantee.displayName) in Users, Groups and Roles") { model.showGrantee(grantee) }
                        }
                    }
                    Divider()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.canvas)
        .overlay {
            RedshiftAccessLoadOverlay(isLoading: model.isLoading, isEmpty: model.shownGrantees.isEmpty, problem: model.problem, emptySymbol: "key",
                                      emptyTitle: "No Grants", emptyMessage: model.search.isEmpty
                                          ? "No one holds a privilege on it that \(model.connection.session?.user ?? "this user") can see; its owner holds every one. Add Grantee… to grant some."
                                          : "No grantee matches the search.")
        }
    }
}

private struct RedshiftAccessPrivilegeCell: View {
    @Bindable var model: RedshiftAccessPrivilegesModel
    let grantee: RedshiftGrantee
    let privilege: String

    var body: some View {
        let cell = model.cell(grantee, privilege)
        let changed = model.isChanged(grantee, privilege)
        Button { model.cycle(grantee, privilege) } label: {
            Image(systemName: cell == .none ? "circle" : cell == .granted ? "checkmark.circle.fill" : "checkmark.seal.fill")
                .font(.system(size: 13))
                .foregroundStyle(cell == .none ? Theme.textTertiary : Theme.accent)
                .frame(width: 84, height: 26)
                .background(changed ? Theme.accent.opacity(0.14) : Color.clear)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.changeRefusal != nil)
        .help(help(cell, changed: changed))
        .accessibilityLabel("\(privilege) for \(grantee.displayName)")
        .accessibilityValue(cell == .none ? "Not granted" : cell == .granted ? "Granted" : "Granted with grant option")
    }

    private func help(_ cell: Cell, changed: Bool) -> String {
        let now = switch cell {
        case .none: "\(privilege) isn’t granted."
        case .granted: "\(privilege) is granted."
        case .grantable: "\(privilege) is granted WITH GRANT OPTION: it may be granted on."
        }
        return now + (changed ? " Changed, not run yet." : "") + " Click to change."
    }

    typealias Cell = RedshiftAccessPrivilegesModel.Cell
}

/// A table's or view's column grants.
private struct RedshiftAccessColumnGrantList: View {
    @Bindable var model: RedshiftAccessPrivilegesModel

    var body: some View {
        Table(model.columnGrants, selection: $model.columnSelection) {
            TableColumn("Column") { grant in
                HStack(spacing: 4) {
                    Text(grant.column ?? "").font(.code(11.5)).lineLimit(1)
                    if model.isNew(grant) { RelationalBadge(text: "New", color: Theme.accentText).help("Not run yet") }
                }
            }
            .width(min: 100, ideal: 180)
            TableColumn("Privilege") { grant in Text(grant.privilege).font(.code(11.5)) }
                .width(min: 60, ideal: 90)
            TableColumn("Grantee") { grant in RedshiftAccessGranteeLabel(grantee: grant.grantee) }
                .width(min: 90, ideal: 180)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: RedshiftGrant.ID.self) { ids in
            Button("Remove") { model.remove(ids) }.disabled(model.changeRefusal != nil || ids.isEmpty)
        }
        .overlay {
            RedshiftAccessLoadOverlay(isLoading: model.isLoading, isEmpty: model.columnGrants.isEmpty, problem: model.problem, emptySymbol: "tablecells",
                                      emptyTitle: "No Column Grants", emptyMessage: "SELECT and UPDATE can be granted on some columns only: Add… to grant them.")
        }
    }
}

/// A database's or schema's grants on every object of a kind in it.
private struct RedshiftAccessScopedGrantList: View {
    @Bindable var model: RedshiftAccessPrivilegesModel

    var body: some View {
        Table(model.scopedGrants, selection: $model.scopedSelection) {
            TableColumn("On Every") { grant in
                HStack(spacing: 4) {
                    Text(grant.scope?.title ?? "").lineLimit(1)
                    if model.isNew(grant) { RelationalBadge(text: "New", color: Theme.accentText).help("Not run yet") }
                }
            }
            .width(min: 90, ideal: 150)
            TableColumn("Privilege") { grant in
                HStack(spacing: 4) {
                    Text(grant.privilege).font(.code(11.5))
                    if grant.grantOption { RelationalBadge(text: "Can grant", color: Theme.accentText).help("WITH GRANT OPTION") }
                }
            }
            .width(min: 60, ideal: 120)
            TableColumn("Grantee") { grant in RedshiftAccessGranteeLabel(grantee: grant.grantee) }
                .width(min: 90, ideal: 180)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: RedshiftGrant.ID.self) { ids in
            Button("Remove") { model.remove(ids) }.disabled(model.changeRefusal != nil || ids.isEmpty)
        }
        .overlay {
            RedshiftAccessLoadOverlay(isLoading: model.isLoading, isEmpty: model.scopedGrants.isEmpty, problem: model.problem, emptySymbol: "square.stack.3d.up",
                                      emptyTitle: "No Scoped Grants",
                                      emptyMessage: "Privileges granted for every table, function or procedure in it reach those made later too. They go to users and roles.")
        }
    }
}

// MARK: Adding

private struct RedshiftAccessAddGranteePopover: View {
    @Bindable var model: RedshiftAccessPrivilegesModel
    @Binding var isPresented: Bool
    @State private var kind = RedshiftGrantee.Kind.user
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Add a Grantee").font(.db(13, .semibold))
            RedshiftAccessGranteePicker(kind: $kind, name: $name, kinds: [.user, .group, .role, .public], names: names)
            if let problem = model.principalsProblem { Text(problem).font(.db(11)).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { isPresented = false }
                Button("Add") {
                    model.addGrantee(kind == .public ? .everyone : RedshiftGrantee(kind: kind, name: name))
                    isPresented = false
                }
                .keyboardShortcut(.defaultAction)
                .disabled(kind != .public && name.isEmpty)
            }
        }
        .font(.db(12))
        .padding(14)
        .frame(width: 380)
        .onChange(of: kind) { name = "" }
    }

    private func names(_ kind: RedshiftGrantee.Kind) -> [String] {
        let principals = model.principals ?? RedshiftAccessPrincipals()
        let taken = Set(model.grantees)
        return switch kind {
        case .user: principals.users.map(\.name).filter { $0 != "rdsdb" && !taken.contains(.user($0)) }
        case .group: principals.groups.map(\.name).filter { !taken.contains(.group($0)) }
        case .role: principals.roles.map(\.name).filter { !taken.contains(.role($0)) }
        default: []
        }
    }
}

private struct RedshiftAccessAddColumnsPopover: View {
    @Bindable var model: RedshiftAccessPrivilegesModel
    @Binding var isPresented: Bool
    @State private var kind = RedshiftGrantee.Kind.user
    @State private var name = ""
    @State private var columns = ""
    @State private var privileges: Set<String> = ["SELECT"]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Grant on Columns").font(.db(13, .semibold))
            RedshiftAccessGranteePicker(kind: $kind, name: $name, kinds: [.user, .group, .role, .public], names: names)
            if model.columnNames.isEmpty {
                TextField("Columns, separated by commas", text: $columns).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Columns")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(model.columnNames, id: \.self) { column in
                            Toggle(column, isOn: Binding(get: { chosenColumns.contains(column) }, set: { on in
                                var chosen = chosenColumns
                                if on { chosen.append(column) } else { chosen.removeAll { $0 == column } }
                                columns = chosen.joined(separator: ", ")
                            }))
                            .font(.code(12))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 180)
            }
            HStack(spacing: 10) {
                ForEach(RedshiftGrantObjectType.columnPrivileges, id: \.self) { privilege in
                    Toggle(privilege, isOn: Binding(get: { privileges.contains(privilege) }, set: { on in
                        if on { privileges.insert(privilege) } else { privileges.remove(privilege) }
                    }))
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { isPresented = false }
                Button("Add") {
                    model.addColumnGrants(RedshiftGrantObjectType.columnPrivileges.filter(privileges.contains), columns: chosenColumns,
                                          to: kind == .public ? .everyone : RedshiftGrantee(kind: kind, name: name))
                    isPresented = false
                }
                .keyboardShortcut(.defaultAction)
                .disabled((kind != .public && name.isEmpty) || chosenColumns.isEmpty || privileges.isEmpty)
            }
        }
        .font(.db(12))
        .padding(14)
        .frame(width: 400)
        .onChange(of: kind) { name = "" }
    }

    private var chosenColumns: [String] {
        columns.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private func names(_ kind: RedshiftGrantee.Kind) -> [String] {
        let principals = model.principals ?? RedshiftAccessPrincipals()
        return switch kind {
        case .user: principals.users.map(\.name).filter { $0 != "rdsdb" }
        case .group: principals.groups.map(\.name)
        case .role: principals.roles.map(\.name)
        default: []
        }
    }
}

private struct RedshiftAccessAddScopedPopover: View {
    @Bindable var model: RedshiftAccessPrivilegesModel
    @Binding var isPresented: Bool
    @State private var kind = RedshiftGrantee.Kind.role
    @State private var name = ""
    @State private var scope: RedshiftGrantScope = .tables
    @State private var privileges: Set<String> = ["SELECT"]
    @State private var grantOption = false

    var body: some View {
        let scopes = RedshiftGrantScope.scopes(in: model.object.type)
        VStack(alignment: .leading, spacing: 10) {
            Text("Grant on Everything of a Kind").font(.db(13, .semibold))
            Text("Covers what’s in \(model.object.displayName) now and what’s made in it later.").font(.db(11)).foregroundStyle(Theme.textTertiary)
            RedshiftAccessGranteePicker(kind: $kind, name: $name, kinds: [.user, .role], names: names)
            Picker("On every", selection: $scope) {
                ForEach(scopes) { scope in Text(scope.title).tag(scope) }
            }
            .fixedSize()
            HStack(spacing: 10) {
                ForEach(scope.privileges, id: \.self) { privilege in
                    Toggle(privilege, isOn: Binding(get: { privileges.contains(privilege) }, set: { on in
                        if on { privileges.insert(privilege) } else { privileges.remove(privilege) }
                    }))
                }
            }
            if kind == .user { Toggle("It may grant them on (WITH GRANT OPTION)", isOn: $grantOption) }
            HStack {
                Spacer()
                Button("Cancel") { isPresented = false }
                Button("Add") {
                    model.addScopedGrants(scope.privileges.filter(privileges.contains), scope: scope, to: RedshiftGrantee(kind: kind, name: name),
                                          grantOption: grantOption)
                    isPresented = false
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty || !scope.privileges.contains(where: privileges.contains))
            }
        }
        .font(.db(12))
        .padding(14)
        .frame(width: 440)
        .onChange(of: kind) { name = "" }
        .onChange(of: scope) { privileges = Set(scope.privileges.prefix(1)) }
        .onAppear { if !scopes.contains(scope), let first = scopes.first { scope = first } }
    }

    private func names(_ kind: RedshiftGrantee.Kind) -> [String] {
        let principals = model.principals ?? RedshiftAccessPrincipals()
        return kind == .user ? principals.users.map(\.name).filter { $0 != "rdsdb" } : principals.roles.map(\.name)
    }
}
