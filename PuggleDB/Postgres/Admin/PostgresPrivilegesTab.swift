import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// An object whose privileges the Privileges tab shows: a database, a schema, a table (or view, materialized view,
/// foreign table, sequence) or a function.
enum PostgresPrivilegeTarget: Hashable {
    case database(String)
    case schema(database: String, name: String)
    case relation(PGRelationRef, kind: PGRelationKind?)
    case function(database: String, PGFunction)

    /// The object as the catalog knows it.
    var object: PGObjectRef {
        switch self {
        case .database(let name): .database(name)
        case .schema(let database, let name): .schema(database: database, name: name)
        case .relation(let ref, _): .relation(ref)
        case .function(let database, let function): .function(database: database, oid: function.oid)
        }
    }

    /// The database it's in (and its statements run in); nil for a database, whose statements can run anywhere.
    var database: String? {
        switch self {
        case .database: nil
        case .schema(let database, _), .function(let database, _): database
        case .relation(let ref, _): ref.database
        }
    }

    /// "orders", "public", "pugshop", "order_total(order_id integer)".
    var name: String {
        switch self {
        case .database(let name): name
        case .schema(_, let name): name
        case .relation(let ref, _): ref.name
        case .function(_, let function): function.signature
        }
    }

    /// Where it is, for the tab's subtitle: "public · pugshop".
    var place: String {
        switch self {
        case .database: "Database"
        case .schema(let database, _): database
        case .relation(let ref, _): "\(ref.schema) · \(ref.database)"
        case .function(let database, let function): "\(function.schema) · \(database)"
        }
    }

    /// "Table", "Schema", "Function"…
    var kindName: String {
        switch self {
        case .database: "Database"
        case .schema: "Schema"
        case .relation(_, let kind): kind?.displayName ?? "Table"
        case .function(_, let function): function.kind.rawValue.capitalized
        }
    }

    var symbol: String {
        switch self {
        case .database: "cylinder"
        case .schema: "square.3.layers.3d"
        case .relation(_, let kind): kind.map { TreeCellView.symbol($0) } ?? "tablecells"
        case .function: "function"
        }
    }

    /// Which object it is, for its tab (`RelationalTabIdentity`): its kind, then its database and names each quoted, so
    /// names that hold a slash or a dot never make another object's (the database “a/b” with the schema “c” isn't the
    /// database “a” with the schema “b/c”). Tabs compare keys scalar by scalar.
    var key: String {
        switch self {
        case .database(let name): RelationalTabIdentity.make("d", name)
        case .schema(let database, let name): RelationalTabIdentity.make("s", database, name)
        case .relation(let ref, _): RelationalTabIdentity.make("r", ref.database, ref.schema, ref.name)
        case .function(let database, let function): RelationalTabIdentity.make("f", database, String(function.oid))
        }
    }
}

/// The Privileges tab: who may do what with one object, as a grid of roles and privileges that can be changed, and
/// the GRANT and REVOKE statements the changes make, run in the object's own database.
@Observable
final class PostgresPrivilegesModel: PostgresAdminModel {
    /// One box of the grid.
    enum Cell: Hashable {
        case none
        case granted
        /// Granted, with the right to grant it to others (WITH GRANT OPTION).
        case grantable
    }

    let target: PostgresPrivilegeTarget
    let connection: PostgresOpenConnection
    let session: any PostgresSession
    /// The privileges an object of its kind can be granted, in the order GRANT lists them: the grid's columns.
    let privileges: [String]
    /// Its owner, when the explorer knows it.
    let owner: String?
    private(set) var original: [PGGrant] = []
    /// Each role's privileges as edited, and whether it may grant each. Roles are told apart scalar by scalar, as
    /// PostgreSQL tells them apart: two whose names differ only in how an accent is written each have their own row.
    private(set) var held: [ScalarName: [String: Bool]] = [:]
    /// The grid's rows: PUBLIC first, then roles by name, then those added.
    private(set) var grantees: [String] = []
    private(set) var roles: [PGRole] = []
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    private(set) var isApplying = false
    var notice: (text: String, isError: Bool)?
    var picking: PostgresRolePickerRequest?
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// Counts loads, so only the latest one's grants reset the grid.
    @ObservationIgnored private var loadCount = 0

    static let needs = "Changing privileges takes owning the object, or having been granted them with the right to grant them."

    init(target: PostgresPrivilegeTarget, connection: PostgresOpenConnection, session: any PostgresSession) {
        self.target = target
        self.connection = connection
        self.session = session
        switch target {
        case .relation(let ref, let kind):
            privileges = PGRoles.privileges(for: target.object, kind: kind, version: session.serverVersion)
            owner = connection.database(ref.database)?.schema(ref.schema)?.relations?.first { $0.ref == ref }?.owner
        case .schema(let database, let name):
            privileges = PGRoles.privileges(for: target.object)
            owner = connection.database(database)?.schema(name)?.info.owner
        case .database(let name):
            privileges = PGRoles.privileges(for: target.object)
            owner = connection.database(name)?.info?.owner
        case .function:
            privileges = PGRoles.privileges(for: target.object)
            owner = nil
        }
    }

    var isReadOnly: Bool { connection.isReadOnly }

    /// The database the statements run in.
    var runDatabase: String { target.database ?? session.profile.initialDatabase }

    // MARK: Loading

    func load() {
        isLoading = true
        loadCount += 1
        let count = loadCount
        let session = session
        let object = target.object
        Task {
            defer {
                if count == loadCount {
                    isLoading = false
                    hasLoaded = true
                }
            }
            do {
                async let grants = PGRoles.grants(on: object, session: session)
                async let roles = PGRoles.roles(session: session)
                let read = try await grants
                let listed = (try? await roles) ?? []
                guard count == loadCount else { return }
                original = read
                self.roles = listed
                reset()
            } catch {
                guard count == loadCount else { return }
                notice = (PostgresAdmin.message(error), true)
            }
        }
    }

    /// The grid as the server has it.
    func reset() {
        var held: [ScalarName: [String: Bool]] = [:]
        for grant in original {
            let grantee = ScalarName(grant.grantee)
            held[grantee, default: [:]][grant.privilege.uppercased()] = (held[grantee]?[grant.privilege.uppercased()] ?? false) || grant.isGrantable
        }
        self.held = held
        grantees = Self.ordered(held.keys.map(\.text))
    }

    /// PUBLIC, then the rest as people read names; two that differ only in how an accent is written go by their bytes.
    static func ordered(_ names: [String]) -> [String] {
        names.sorted { lhs, rhs in
            if lhs == "PUBLIC" { return rhs != "PUBLIC" }
            if rhs == "PUBLIC" { return false }
            switch lhs.localizedStandardCompare(rhs) {
            case .orderedAscending: return true
            case .orderedDescending: return false
            case .orderedSame: return lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
            }
        }
    }

    // MARK: The grid

    func cell(_ grantee: String, _ privilege: String) -> Cell {
        guard let grantable = held[ScalarName(grantee)]?[privilege] else { return .none }
        return grantable ? .grantable : .granted
    }

    func originalCell(_ grantee: String, _ privilege: String) -> Cell {
        let matching = original.filter { ScalarName.same($0.grantee, grantee) && $0.privilege.uppercased() == privilege }
        if matching.isEmpty { return .none }
        return matching.contains(where: \.isGrantable) ? .grantable : .granted
    }

    func isChanged(_ grantee: String, _ privilege: String) -> Bool {
        cell(grantee, privilege) != originalCell(grantee, privilege)
    }

    /// A click on a box: not granted, granted, granted with the right to grant it, and round again. PUBLIC can't be
    /// given the right to grant.
    func toggle(_ grantee: String, _ privilege: String) {
        guard !isReadOnly else { return }
        switch cell(grantee, privilege) {
        case .none: set(grantee, privilege, .granted)
        case .granted: set(grantee, privilege, grantee == "PUBLIC" ? .none : .grantable)
        case .grantable: set(grantee, privilege, .none)
        }
    }

    func set(_ grantee: String, _ privilege: String, _ cell: Cell) {
        if !grantees.containsByScalars(grantee) { grantees.append(grantee) }
        switch cell {
        case .none: held[ScalarName(grantee), default: [:]][privilege] = nil
        case .granted: held[ScalarName(grantee), default: [:]][privilege] = false
        case .grantable: held[ScalarName(grantee), default: [:]][privilege] = grantee != "PUBLIC"
        }
    }

    /// Every privilege of a row at once.
    func setAll(_ grantee: String, _ cell: Cell) {
        for privilege in privileges { set(grantee, privilege, cell) }
    }

    /// Takes a role off the grid: everything it has is revoked when the changes are applied.
    func remove(_ grantee: String) {
        held[ScalarName(grantee)] = nil
        grantees.removeAll { ScalarName.same($0, grantee) }
    }

    func addGrantees() {
        picking = PostgresRolePickerRequest(title: "Add Roles", message: "Choose the roles to grant privileges on \(target.name) to.",
                                            roles: roles, chosen: Set(grantees.map(ScalarName.init)), offersPublic: true, action: "Add") { [weak self] names in
            guard let self else { return }
            for name in names where !grantees.containsByScalars(name) {
                grantees.append(name)
                held[ScalarName(name)] = held[ScalarName(name)] ?? [:]
            }
        }
    }

    var editedGrants: [PGGrant] {
        held.flatMap { grantee, privileges in
            privileges.map { PGGrant(grantee: grantee.text, privilege: $0.key, isGrantable: $0.value) }
        }
    }

    /// The statements that take the server's grants to the grid's.
    var statements: [String] {
        switch target {
        case .function(_, let function): PGRoles.grantSQL(on: function, from: original, to: editedGrants)
        default: PGRoles.grantSQL(on: target.object, from: original, to: editedGrants)
        }
    }

    var hasChanges: Bool { !statements.isEmpty }

    // MARK: Applying

    func apply() {
        let statements = statements
        guard !statements.isEmpty, !isReadOnly else { return }
        isApplying = true
        let session = session
        let database = runDatabase
        Task {
            defer { isApplying = false }
            do {
                try await PostgresAdmin.run(statements, in: database, session: session)
                notice = (statements.count == 1 ? "The privileges were changed: 1 statement ran." : "The privileges were changed: \(statements.count) statements ran.", false)
                load()
            } catch {
                notice = (PostgresAdmin.message(error, needs: Self.needs), true)
            }
        }
    }

    func role(named name: String) -> PGRole? { roles.first { ScalarName.same($0.name, name) } }

    /// Whether `grantee` is the object's owner, scalar by scalar.
    func isOwner(_ grantee: String) -> Bool { owner.map { ScalarName.same($0, grantee) } ?? false }

    func close() {}

    /// What a privilege lets a role do with this kind of object.
    func explanation(_ privilege: String) -> String {
        switch (privilege, target) {
        case ("SELECT", .relation(_, .sequence?)): "Read its current value (currval)"
        case ("UPDATE", .relation(_, .sequence?)): "Set its value (nextval, setval)"
        case ("USAGE", .relation(_, .sequence?)): "Take its next value (currval, nextval)"
        case ("SELECT", _): "Read its rows"
        case ("INSERT", _): "Add rows"
        case ("UPDATE", _): "Change rows"
        case ("DELETE", _): "Delete rows"
        case ("TRUNCATE", _): "Empty it"
        case ("REFERENCES", _): "Refer to it from foreign keys"
        case ("TRIGGER", _): "Create triggers on it"
        case ("MAINTAIN", _): "Vacuum, analyze, reindex, refresh and lock it"
        case ("USAGE", .schema): "Look up what’s in it"
        case ("CREATE", .schema): "Create objects in it"
        case ("CREATE", .database): "Create schemas in it"
        case ("CONNECT", _): "Connect to it"
        case ("TEMPORARY", _): "Create temporary tables while connected"
        case ("EXECUTE", _): "Call it"
        default: privilege
        }
    }
}

// MARK: The tab

struct PostgresPrivilegesView: View {
    @Bindable var model: PostgresPrivilegesModel
    private let roleWidth: CGFloat = 190
    private let cellWidth: CGFloat = 84

    var body: some View {
        VStack(spacing: 0) {
            PostgresToolHeader(connection: model.connection, database: model.target.database,
                               item: (model.target.symbol, model.target.name), tool: "Privileges") {
                BarButton(title: "Add Roles", symbol: "person.badge.plus", help: "Grant privileges to more roles", isDisabled: model.isReadOnly) {
                    model.addGrantees()
                }
                BarDivider()
                BarButton(title: "Revert", symbol: "arrow.uturn.backward", help: "Put back what the server has", isDisabled: !model.hasChanges) {
                    model.reset()
                }
                BarButton(title: "Apply", symbol: "checkmark", help: "Run the statements below in \(model.runDatabase)", isProminent: true,
                          isDisabled: !model.hasChanges || model.isReadOnly || model.isApplying) {
                    model.apply()
                }
                BarDivider()
                BarButton(symbol: "arrow.clockwise", help: "Read the privileges again") { model.load() }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            VSplitView {
                grid
                    .frame(minHeight: 160, idealHeight: 320)
                statements
                    .frame(minHeight: 110, idealHeight: 170)
            }
            Divider()
            PostgresStatusBar {
                if model.isLoading || model.isApplying { ProgressView().controlSize(.small) }
                Text("\(model.target.kindName) · \(model.grantees.count) \(model.grantees.count == 1 ? "role" : "roles") with privileges")
                if let owner = model.owner { Text("· owned by \(owner)") }
                Spacer()
                legend
            }
        }
        .background(Theme.surface)
        .sheet(item: $model.picking) { request in PostgresRolePicker(request: request) { model.picking = nil } }
        .onAppear { if !model.hasLoaded && !model.isLoading { model.load() } }
    }

    private var legend: some View {
        HStack(spacing: 10) {
            HStack(spacing: 3) { PrivilegeBox(cell: .granted); Text("granted") }
            HStack(spacing: 3) { PrivilegeBox(cell: .grantable); Text("and may grant it") }
            if !model.isReadOnly { Text("Click a box to change it.").foregroundStyle(Theme.textTertiary) }
        }
        .font(.db(10.5))
    }

    @ViewBuilder private var grid: some View {
        if model.grantees.isEmpty && model.hasLoaded {
            EmptyStateView(symbol: "lock.shield", title: "No Privileges Granted",
                           message: model.privileges.isEmpty ? "A \(model.target.kindName.lowercased()) has no privileges of its own."
                               : "No role has privileges on \(model.target.name). Its owner still may do anything with it.",
                           buttonTitle: model.isReadOnly || model.privileges.isEmpty ? nil : "Add Roles…") { model.addGrantees() }
        } else {
            ScrollView([.vertical, .horizontal]) {
                Grid(alignment: .center, horizontalSpacing: 0, verticalSpacing: 0) {
                    GridRow {
                        Text("Role").font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
                            .frame(width: roleWidth, alignment: .leading)
                            .padding(.leading, 12)
                        ForEach(model.privileges, id: \.self) { privilege in
                            Text(privilege).font(.db(10.5, .semibold)).foregroundStyle(Theme.textSecondary)
                                .frame(width: cellWidth)
                                .help(model.explanation(privilege))
                        }
                        Color.clear.frame(width: 36, height: 1)
                    }
                    .frame(height: 30)
                    .background(Theme.bar)
                    ForEach(Array(model.grantees.enumerated()), id: \.element.scalarName) { index, grantee in
                        GridRow {
                            granteeLabel(grantee)
                                .frame(width: roleWidth, alignment: .leading)
                                .padding(.leading, 12)
                            ForEach(model.privileges, id: \.self) { privilege in
                                Button { model.toggle(grantee, privilege) } label: {
                                    PrivilegeBox(cell: model.cell(grantee, privilege))
                                        .frame(width: cellWidth, height: 28)
                                        .background(model.isChanged(grantee, privilege) ? Theme.selection.opacity(0.7) : .clear)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(model.isReadOnly)
                                .help("\(privilege): \(model.explanation(privilege))")
                            }
                            rowMenu(grantee)
                                .frame(width: 36)
                        }
                        .frame(height: 30)
                        .background(index.isMultiple(of: 2) ? Color.clear : Theme.bar.opacity(0.6))
                    }
                }
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
    }

    private func granteeLabel(_ grantee: String) -> some View {
        let role = model.role(named: grantee)
        let symbol = grantee == "PUBLIC" ? "globe" : role?.isPredefined == true ? "shield" : role?.canLogin == false ? "person.2.circle" : "person.crop.circle"
        return HStack(spacing: 6) {
            Image(systemName: symbol).foregroundStyle(Theme.accent).frame(width: 16)
            Text(grantee).font(.db(12.5, .medium)).lineLimit(1)
            if model.isOwner(grantee) { PostgresBadge(text: "Owner", color: Theme.success) }
        }
        .help(grantee == "PUBLIC" ? "Every role, now and to come" : model.isOwner(grantee) ? "Its owner: may do anything with it, whatever is ticked" : "")
    }

    private func rowMenu(_ grantee: String) -> some View {
        Menu {
            Button("Grant Everything") { model.setAll(grantee, .granted) }
            if grantee != "PUBLIC" {
                Button("Grant Everything, and the Right to Grant It") { model.setAll(grantee, .grantable) }
            }
            Button("Revoke Everything") { model.setAll(grantee, .none) }
            Divider()
            Button("Take Off the List") { model.remove(grantee) }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(model.isReadOnly)
        .help("Change every privilege of \(grantee)")
    }

    private var statements: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Statements").font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
                Spacer()
                Text(model.hasChanges ? "Run in \(model.runDatabase) when you click Apply." : "Change a box to see what it runs.")
                    .font(.db(10.5)).foregroundStyle(Theme.textTertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            Divider()
            PostgresSQLPreview(text: model.hasChanges ? PostgresSQLColors.script(model.statements) : "-- Nothing has changed.")
        }
        .background(Theme.surface)
    }
}

/// A box of the privileges grid: empty, ticked, or ticked with the right to grant it.
private struct PrivilegeBox: View {
    let cell: PostgresPrivilegesModel.Cell

    var body: some View {
        switch cell {
        case .none:
            Image(systemName: "square").font(.system(size: 14)).foregroundStyle(Theme.textTertiary.opacity(0.7))
        case .granted:
            Image(systemName: "checkmark.square.fill").font(.system(size: 14)).foregroundStyle(Theme.accent)
        case .grantable:
            Image(systemName: "checkmark.square.fill").font(.system(size: 14)).foregroundStyle(Theme.success)
                .overlay(alignment: .topTrailing) {
                    Image(systemName: "plus.circle.fill").font(.system(size: 8, weight: .bold)).foregroundStyle(Theme.success)
                        .background(Circle().fill(Theme.surface))
                        .offset(x: 5, y: -4)
                }
        }
    }
}
