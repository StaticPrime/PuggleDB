import AppKit
import Observation
import PuggleDBKit
import SwiftUI

// MARK: The grid's state

/// One principal's explicit permissions on one securable, as the grid edits them: each permission granted, granted
/// with the right to grant it on, denied, or neither. Column-level permissions aren't in the grid; they're kept as
/// they are.
struct SQLServerPermissionCells: Hashable {
    var states: [String: SQLServerPermissionState] = [:]

    func state(_ permission: String) -> SQLServerPermissionState? { states[permission] }

    func isGranted(_ permission: String) -> Bool { states[permission] == .grant || states[permission] == .grantWithGrantOption }

    /// Ticks or clears Grant: clearing it takes With Grant away too; ticking it takes a Deny away.
    mutating func setGrant(_ permission: String, _ on: Bool) {
        states[permission] = on ? (states[permission] == .grantWithGrantOption ? .grantWithGrantOption : .grant) : nil
    }

    /// Ticks or clears With Grant, which includes Grant.
    mutating func setWithGrant(_ permission: String, _ on: Bool) {
        states[permission] = on ? .grantWithGrantOption : (states[permission] == .grantWithGrantOption ? .grant : states[permission])
    }

    /// Ticks or clears Deny, which takes a Grant away.
    mutating func setDeny(_ permission: String, _ on: Bool) {
        states[permission] = on ? .deny : (states[permission] == .deny ? nil : states[permission])
    }
}

/// A permission grid's row: a permission the securable's class can be granted, with what implies it.
struct SQLServerPermissionRow: Identifiable, Hashable {
    let name: String
    var covering: String?
    var parent: String?
    var id: String { name }

    init(_ builtin: SQLServerBuiltinPermission) {
        name = builtin.name
        covering = builtin.coveringPermission
        parent = builtin.parentCoveringPermission.map { permission in builtin.parentClass.map { "\(permission) on the \($0.lowercased())" } ?? permission }
    }

    init(name: String) {
        self.name = name
    }
}

/// The grid of one principal's permissions on one securable: a row per permission, with Grant, With Grant and Deny
/// boxes, what the principal has in effect (granted, through a role, or implied), the grantor and what implies it.
struct SQLServerPermissionGrid: View {
    let rows: [SQLServerPermissionRow]
    @Binding var cells: SQLServerPermissionCells
    /// The permissions in effect, when they've been worked out; nil hides the column's ticks.
    var effective: Set<String>?
    var grantors: [String: String] = [:]
    var isEditable = true
    var search = ""
    /// The columns the grid is sorted by, the first first; none keeps the permissions' order. Grant, With Grant and Deny
    /// don't sort: a row would move from under the pointer as its box is ticked.
    @State private var order: [KeyPathComparator<SQLServerPermissionGridRow>] = []

    var body: some View {
        Table(shownRows, sortOrder: $order) {
            TableColumn("Permission", value: \.name) { row in Text(row.name).font(.db(12, .medium)).lineLimit(1) }
                .width(min: 140, ideal: 200)
            TableColumn("Grant") { row in
                Toggle("Grant \(row.name)", isOn: Binding(get: { cells.isGranted(row.name) }, set: { cells.setGrant(row.name, $0) }))
                    .labelsHidden().toggleStyle(.checkbox).disabled(!isEditable)
            }
            .width(48)
            TableColumn("With Grant") { row in
                Toggle("\(row.name) with grant option", isOn: Binding(get: { cells.state(row.name) == .grantWithGrantOption },
                                                                    set: { cells.setWithGrant(row.name, $0) }))
                    .labelsHidden().toggleStyle(.checkbox).disabled(!isEditable)
                    .help("May grant it to others too")
            }
            .width(70)
            TableColumn("Deny") { row in
                Toggle("Deny \(row.name)", isOn: Binding(get: { cells.state(row.name) == .deny }, set: { cells.setDeny(row.name, $0) }))
                    .labelsHidden().toggleStyle(.checkbox).disabled(!isEditable)
                    .help("Denied, whatever a role grants")
            }
            .width(44)
            TableColumn("Effective", value: \.inEffect) { row in
                if let effective {
                    Image(systemName: effective.contains(row.name) ? "checkmark.circle.fill" : "minus")
                        .foregroundStyle(effective.contains(row.name) ? Theme.success : Theme.textTertiary)
                        .help(effective.contains(row.name) ? "Has it in effect: granted, through a role, or implied by a wider permission" : "Doesn’t have it")
                        .accessibilityLabel(effective.contains(row.name) ? "In effect" : "Not in effect")
                }
            }
            .width(60)
            TableColumn("Grantor", value: \.grantor) { row in Text(row.grantor).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 50, ideal: 80)
            TableColumn("Implied By", value: \.impliedBy) { row in
                Text(row.impliedBy).foregroundStyle(Theme.textTertiary).lineLimit(1)
                    .help("The wider permissions that include it")
            }
        }
        .font(.db(12))
    }

    private var shownRows: [SQLServerPermissionGridRow] {
        let text = search.trimmingCharacters(in: .whitespaces)
        return (text.isEmpty ? rows : rows.filter { $0.name.localizedCaseInsensitiveContains(text) })
            .map { SQLServerPermissionGridRow(row: $0, inEffect: effective?.contains($0.name) == true ? 1 : 0, grantor: grantors[$0.name] ?? "") }
            .sorted(using: order)
    }
}

/// A permission grid's row as it shows, with what its columns sort by.
struct SQLServerPermissionGridRow: Identifiable {
    let row: SQLServerPermissionRow
    /// 1 when the principal has the permission in effect.
    let inEffect: Int
    let grantor: String
    var id: String { row.id }
    var name: String { row.name }
    var impliedBy: String { [row.covering, row.parent].compactMap { $0 }.joined(separator: ", ") }
}

// MARK: Choosing principals

/// Someone who can be granted permissions, as the principal picker lists them.
struct SQLServerPrincipalChoice: Identifiable, Hashable {
    let name: String
    /// “User”, “Database role”, “Login”, “Server role”…
    let kind: String
    let symbol: String
    var id: String { name }
}

/// Chooses principals, searchable.
struct SQLServerPrincipalPicker: View {
    let title: String
    let message: String
    let choices: [SQLServerPrincipalChoice]
    let chosen: Set<String>
    var action = "Add"
    let choose: ([String]) -> Void
    let close: () -> Void
    @State private var picked: Set<String> = []
    @State private var search = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.db(14, .bold))
            Text(message).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            TextField("Search", text: $search).textFieldStyle(.roundedBorder)
            List(shown) { choice in
                Toggle(isOn: Binding(get: { picked.contains(choice.name) || chosen.contains(choice.name) },
                                     set: { if $0 { picked.insert(choice.name) } else { picked.remove(choice.name) } })) {
                    HStack(spacing: 6) {
                        Image(systemName: choice.symbol).foregroundStyle(Theme.accent).frame(width: 16)
                        Text(choice.name).font(.db(12.5, .medium))
                        Text(choice.kind).font(.db(11)).foregroundStyle(Theme.textSecondary)
                    }
                }
                .toggleStyle(.checkbox)
                .disabled(chosen.contains(choice.name))
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            HStack {
                Text(picked.isEmpty ? "" : "\(picked.count) chosen").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button(action) {
                    choose(picked.sorted { $0.localizedStandardCompare($1) == .orderedAscending })
                    close()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(picked.isEmpty)
            }
        }
        .padding(18)
        .frame(width: 440, height: 500)
    }

    private var shown: [SQLServerPrincipalChoice] {
        let text = search.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? choices : choices.filter { $0.name.localizedCaseInsensitiveContains(text) || $0.kind.localizedCaseInsensitiveContains(text) }
    }
}

extension SQLServerPrincipalPicker {
    /// Shows the picker over a window.
    @MainActor
    static func present(title: String, message: String, choices: [SQLServerPrincipalChoice], chosen: Set<String>, over window: NSWindow?,
                        choose: @escaping ([String]) -> Void) {
        RelationalSheet.present(title, over: window) { closer in
            SQLServerPrincipalPicker(title: title, message: message, choices: choices, chosen: chosen, choose: choose) { closer.close() }
        }
    }
}

// MARK: The Privileges tab

/// The Privileges tab of any securable: the server, a database, a schema, an object, a principal… Every principal
/// with an explicit permission on it is listed; the selected one's permissions are a grid of Grant, With Grant and
/// Deny boxes with what it has in effect beside them. Changes collect until Apply…, which shows the GRANT, DENY and
/// REVOKE statements first.
@Observable
final class SQLServerPrivilegesModel: SQLServerAdminTool {
    let connection: RelationalOpenConnection
    let securable: SQLServerSecurable
    @ObservationIgnored weak var hostWindow: NSWindow?
    private(set) var rows: [SQLServerPermissionRow] = []
    /// The explicit permissions as read.
    private(set) var permissions: [SQLServerPermission] = []
    /// Each principal's grid as edited, by name.
    var cells: [String: SQLServerPermissionCells] = [:]
    /// The principals listed: those with permissions, and those added.
    private(set) var principals: [SQLServerPrincipalChoice] = []
    var selectedPrincipal: String? { didSet { if selectedPrincipal != oldValue { loadEffective() } } }
    private(set) var effective: Set<String>?
    private(set) var effectiveNote: String?
    var search = ""
    private(set) var isLoading = false
    private(set) var problem: String?
    var notice: (text: String, isError: Bool)?

    init(connection: RelationalOpenConnection, securable: SQLServerSecurable) {
        self.connection = connection
        self.securable = securable
    }

    /// What the tab shows (`RelationalTabIdentity`): the securable’s class, then its database and names each quoted, so
    /// names that hold colons or dots never make another securable’s (the database “a:b” with the user “c” isn’t the
    /// database “a” with the user “b:c”, nor the schema “a.b” with the table “c” the schema “a” with the table “b.c”).
    static func identity(_ securable: SQLServerSecurable) -> String {
        let kind = "sqlserver.privileges"
        switch securable {
        case .server:
            return RelationalTabIdentity.make(kind, securable.className)
        case .object(let object), .type(let object), .xmlSchemaCollection(let object):
            return RelationalTabIdentity.make(kind, securable.className, object.database, object.schema, object.name)
        default:
            return RelationalTabIdentity.make(kind, securable.className, securable.database, securable.displayName)
        }
    }

    var tabTitle: String { securable == .server ? "Server Permissions" : securable.displayName }
    var tabSymbol: String { "lock.shield" }
    var tabIdentity: String? { Self.identity(securable) }

    func makeView(app: AppModel) -> AnyView { AnyView(SQLServerPrivilegesView(model: self)) }

    /// “Table permissions”, “Database permissions”: what the header says.
    var kindTitle: String { securable.className.capitalized + " Permissions" }

    func refresh() { load() }

    func close() {}

    func load() {
        guard let session else {
            problem = sqlServerNotConnected
            return
        }
        isLoading = true
        let securable = securable
        Task {
            defer { isLoading = false }
            do {
                async let builtins = SQLServerSecurity.builtinPermissions(for: securable, session: session)
                async let explicit = SQLServerSecurity.permissions(on: securable, session: session)
                let (rows, permissions) = try await (builtins, explicit)
                self.rows = rows.map(SQLServerPermissionRow.init)
                self.permissions = permissions
                var cells: [String: SQLServerPermissionCells] = [:]
                var kinds: [String: String] = [:]
                for permission in permissions where permission.column == nil {
                    cells[permission.grantee, default: SQLServerPermissionCells()].states[permission.permission] = permission.state
                    kinds[permission.grantee] = permission.granteeKind
                }
                // Permissions the server lists that the class's built-in list doesn't (older names) still show.
                for name in Set(permissions.map(\.permission)) where !self.rows.contains(where: { $0.name == name }) {
                    self.rows.append(SQLServerPermissionRow(name: name))
                }
                self.cells = cells
                let added = principals.filter { cells[$0.name] == nil && !kinds.keys.contains($0.name) }
                principals = kinds.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { name in
                    Self.choice(name, kind: kinds[name] ?? nil)
                } + added
                if selectedPrincipal == nil || !principals.contains(where: { $0.name == selectedPrincipal }) { selectedPrincipal = principals.first?.name }
                else { loadEffective() }
                problem = nil
            } catch {
                if !connection.noteFailure(error) { problem = SQLServerAdminText.message(error) }
            }
        }
    }

    /// A principal as the list shows it, from SQL Server's word for its kind.
    static func choice(_ name: String, kind: String?) -> SQLServerPrincipalChoice {
        switch kind?.uppercased() {
        case "DATABASE_ROLE"?: SQLServerPrincipalChoice(name: name, kind: "Database role", symbol: "person.2")
        case "APPLICATION_ROLE"?: SQLServerPrincipalChoice(name: name, kind: "Application role", symbol: "app.badge")
        case "SERVER_ROLE"?: SQLServerPrincipalChoice(name: name, kind: "Server role", symbol: "person.2.badge.gearshape")
        case "SQL_LOGIN"?, "WINDOWS_LOGIN"?, "WINDOWS_GROUP"?, "EXTERNAL_LOGIN"?, "EXTERNAL_GROUP"?, "CERTIFICATE_MAPPED_LOGIN"?,
             "ASYMMETRIC_KEY_MAPPED_LOGIN"?:
            SQLServerPrincipalChoice(name: name, kind: "Login", symbol: "person.crop.circle")
        case let other?: SQLServerPrincipalChoice(name: name, kind: other.contains("ROLE") ? "Role" : "User", symbol: other.contains("ROLE") ? "person.2" : "person")
        case nil: SQLServerPrincipalChoice(name: name, kind: "User", symbol: "person")
        }
    }

    /// The selected principal's grid.
    var selectedCells: Binding<SQLServerPermissionCells> {
        Binding(get: { [weak self] in self?.selectedPrincipal.flatMap { self?.cells[$0] } ?? SQLServerPermissionCells() },
                set: { [weak self] value in
                    guard let self, let name = selectedPrincipal else { return }
                    cells[name] = value
                })
    }

    /// Who granted the selected principal each permission.
    var selectedGrantors: [String: String] {
        guard let name = selectedPrincipal else { return [:] }
        return Dictionary(permissions.filter { $0.grantee == name && $0.column == nil }.compactMap { permission in permission.grantor.map { (permission.permission, $0) } },
                          uniquingKeysWith: { first, _ in first })
    }

    /// The permissions as edited, column-level ones kept as read.
    var editedPermissions: [SQLServerPermission] {
        let kinds = Dictionary(permissions.map { ($0.grantee, $0.granteeKind) }, uniquingKeysWith: { first, _ in first })
        var list = permissions.filter { $0.column != nil }
        for (grantee, grid) in cells {
            for (permission, state) in grid.states {
                list.append(SQLServerPermission(securable: securable, grantee: grantee, granteeKind: kinds[grantee] ?? nil, permission: permission, state: state))
            }
        }
        return list
    }

    var change: SQLServerAdminChange {
        SQLServerSecurity.permissionChange(on: securable, from: permissions, to: editedPermissions)
    }

    var hasChanges: Bool { !change.isEmpty }

    func revert() {
        load()
    }

    /// Apply…: the GRANT, DENY and REVOKE statements first, then the permissions read again.
    func apply() {
        let review = SQLServerChangeReview(title: "Change the permissions on \(securable.displayName)?",
                                           message: "Each changed box becomes a GRANT, DENY or REVOKE.", actionTitle: "Apply", connection: connection,
                                           changes: [change])
        review.onDone = { [weak self] _ in
            self?.notice = ("The permissions were changed.", false)
            self?.load()
        }
        review.present(over: hostWindow)
    }

    // MARK: Effective permissions

    /// Works out what the selected principal has in effect: as that user (or, for a server-level securable, that
    /// login). Roles can't be acted as, so they have none to show.
    func loadEffective() {
        effective = nil
        effectiveNote = nil
        guard let name = selectedPrincipal, let session, let choice = principals.first(where: { $0.name == name }) else { return }
        let principal: SQLServerEffectivePrincipal
        switch choice.kind {
        case "Login": principal = .login(name)
        case "User": principal = .user(name)
        default:
            effectiveNote = "Effective permissions are worked out for users and logins; a role’s members have its permissions."
            return
        }
        let securable = securable
        Task {
            do {
                let list = try await SQLServerSecurity.effectivePermissions(on: securable, for: principal, session: session)
                guard selectedPrincipal == name else { return }
                effective = Set(list.filter { $0.column == nil }.map(\.permission))
            } catch {
                guard selectedPrincipal == name else { return }
                effectiveNote = SQLServerAdminText.message(error)
            }
        }
    }

    // MARK: Adding principals

    /// Add Principal…: the database's users and roles (or the server's logins and server roles) to choose from.
    func addPrincipals() {
        guard let session else { return }
        let securable = securable
        Task { [weak self] in
            guard let self else { return }
            do {
                var choices: [SQLServerPrincipalChoice] = []
                if let database = securable.database {
                    async let users = SQLServerSecurity.users(in: database, session: session)
                    async let roles = SQLServerSecurity.roles(in: database, session: session)
                    async let applicationRoles = SQLServerSecurity.applicationRoles(in: database, session: session)
                    let (u, r, a) = try await (users, roles, applicationRoles)
                    choices = u.filter { !$0.isSystem || $0.name == "guest" }.map { SQLServerPrincipalChoice(name: $0.name, kind: "User", symbol: "person") }
                        + r.map { SQLServerPrincipalChoice(name: $0.name, kind: "Database role", symbol: "person.2") }
                        + a.map { SQLServerPrincipalChoice(name: $0.name, kind: "Application role", symbol: "app.badge") }
                } else {
                    async let logins = SQLServerSecurity.logins(session: session)
                    async let roles = SQLServerSecurity.serverRoles(session: session)
                    let (l, r) = try await (logins, roles)
                    choices = l.filter { !$0.isSystem }.map { SQLServerPrincipalChoice(name: $0.name, kind: "Login", symbol: "person.crop.circle") }
                        + r.map { SQLServerPrincipalChoice(name: $0.name, kind: "Server role", symbol: "person.2.badge.gearshape") }
                }
                SQLServerPrincipalPicker.present(title: "Add to \(securable.displayName)’s Permissions",
                                                 message: "Choose who to give permissions to. They’re listed here; nothing changes until you apply.",
                                                 choices: choices, chosen: Set(principals.map(\.name)), over: hostWindow) { [weak self] names in
                    guard let self else { return }
                    for name in names where !principals.contains(where: { $0.name == name }) {
                        if let choice = choices.first(where: { $0.name == name }) { principals.append(choice) }
                    }
                    selectedPrincipal = names.first ?? selectedPrincipal
                }
            } catch {
                notice = (SQLServerAdminText.message(error), true)
            }
        }
    }

    /// Takes every explicit permission of the selected principal away (on Apply).
    func clearSelected() {
        guard let name = selectedPrincipal else { return }
        cells[name] = SQLServerPermissionCells()
    }
}

/// The Privileges tab's view.
struct SQLServerPrivilegesView: View {
    @Bindable var model: SQLServerPrivilegesModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: SQLServerAdminConnectionDisplay(model.connection), database: model.securable.database,
                                 item: model.securable == .server || model.securable == .database(model.securable.database ?? "") ? nil
                                     : (symbol: "lock.shield", name: model.securable.displayName),
                                 tool: model.kindTitle) {
                BarButton(symbol: "arrow.clockwise", help: "Read the permissions again") { model.load() }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            if let problem = model.problem, model.rows.isEmpty {
                SQLServerUnavailableView(symbol: "lock.shield", title: "Permissions Can’t Be Read", reason: problem)
            } else {
                HSplitView {
                    principalList
                        .frame(minWidth: 190, idealWidth: 230, maxWidth: 320)
                    VStack(spacing: 0) {
                        RelationalToolFilterBar {
                            Text(model.selectedPrincipal.map { "\($0)’s permissions" } ?? "Choose who").font(.db(12, .semibold))
                            Spacer()
                            RelationalSearchField(text: $model.search, placeholder: "Search permissions", width: 170)
                            BarButton(title: "Clear", symbol: "eraser", help: "Take every permission of theirs away (when you apply)",
                                      isDisabled: model.selectedPrincipal == nil || model.isReadOnly) { model.clearSelected() }
                        }
                        Divider()
                        if model.selectedPrincipal == nil {
                            EmptyStateView(symbol: "person.crop.circle.badge.questionmark", title: "No One Has Permissions Here",
                                           message: "Add a user, role or login to grant or deny them permissions.")
                        } else {
                            SQLServerPermissionGrid(rows: model.rows, cells: model.selectedCells, effective: model.effective,
                                                    grantors: model.selectedGrantors, isEditable: !model.isReadOnly, search: model.search)
                        }
                        if let note = model.effectiveNote {
                            Divider()
                            Label(note, systemImage: "info.circle").font(.db(11)).foregroundStyle(Theme.textSecondary)
                                .padding(.horizontal, 12).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
            Divider()
            RelationalStatusBar {
                if model.isLoading { ProgressView().controlSize(.small) }
                Text(SQLServerAdminText.plural(model.principals.count, "principal") + " with permissions here")
                Spacer()
                if model.isReadOnly {
                    Text("Read-only: PuggleDB changes nothing here.").foregroundStyle(Theme.textTertiary)
                } else {
                    Button("Revert") { model.revert() }.disabled(!model.hasChanges)
                    Button("Apply…") { model.apply() }.disabled(!model.hasChanges).keyboardShortcut(.defaultAction)
                }
            }
        }
        .background(Theme.surface)
        .onAppear { if model.rows.isEmpty && !model.isLoading { model.load() } }
    }

    private var principalList: some View {
        VStack(spacing: 0) {
            List(model.principals, selection: $model.selectedPrincipal) { choice in
                HStack(spacing: 6) {
                    Image(systemName: choice.symbol).foregroundStyle(Theme.accent).frame(width: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(choice.name).font(.db(12.5, .medium)).lineLimit(1)
                        Text(choice.kind).font(.db(10.5)).foregroundStyle(Theme.textSecondary)
                    }
                }
                .tag(choice.name)
            }
            .listStyle(.inset)
            Divider()
            HStack(spacing: 4) {
                BarButton(title: "Add…", symbol: "plus", help: "Give someone else permissions here", isDisabled: model.isReadOnly) { model.addPrincipals() }
                Spacer()
            }
            .padding(6)
        }
    }
}
