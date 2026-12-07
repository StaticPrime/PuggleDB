import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Default Privileges tab of a Redshift database (Connection ▸ Default Privileges, or a database's or schema's
/// context menu): what tables, views, functions and procedures a user makes later get, set with ALTER DEFAULT
/// PRIVILEGES and read from SVV_DEFAULT_PRIVILEGES. Defaults belong to the database they're set in and never change
/// objects that already exist. Add… and Remove… show their statements first; a user who isn't a superuser may set only
/// its own defaults, and sees only those granted to it.
@Observable
final class RedshiftAccessDefaultsModel: RelationalTabModel {
    /// The defaults of one owner, schema, kind and grantee, as a row.
    struct Row: Identifiable, Hashable {
        let owner: String
        let schema: String
        let kind: RedshiftDefaultObjectKind
        let grantee: RedshiftGrantee
        let privileges: [RedshiftDefaultPrivilege]

        var id: String { [owner, schema, kind.rawValue, grantee.id].joined(separator: "\u{1E}") }

        var privilegeText: String {
            privileges.map { $0.privilege + ($0.grantOption ? " (can grant)" : "") }.joined(separator: ", ")
        }
    }

    static func identity(of database: String) -> String {
        RelationalTabIdentity.make("redshift:defaultPrivileges", database)
    }

    let connection: RelationalOpenConnection
    let database: String
    @ObservationIgnored weak var hostWindow: NSWindow?
    @ObservationIgnored weak var controller: RedshiftWindowController?
    var search = ""
    var notice: (text: String, isError: Bool)?
    var selection = Set<Row.ID>()

    private(set) var defaults: [RedshiftDefaultPrivilege] = []
    private(set) var problem: String?
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    private(set) var principals: RedshiftAccessPrincipals?

    init(connection: RelationalOpenConnection, database: String) {
        self.connection = connection
        self.database = database
    }

    var tabArea: RelationalTabArea { .tool }
    var tabTitle: String { "Default Privileges: " + database }
    var tabSymbol: String { "key.viewfinder" }
    var tabIdentity: String? { Self.identity(of: database) }

    func makeView(app: AppModel) -> AnyView { AnyView(RedshiftAccessDefaultsView(model: self)) }

    func close() {}

    func refresh() {
        Task { await load() }
    }

    func load() async {
        guard let session = connection.session else {
            problem = "“\(connection.name)” isn’t connected."
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            defaults = try await RedshiftGrantCatalog.defaultPrivileges(in: database, session: session)
            problem = nil
        } catch {
            if connection.noteFailure(error) { return }
            problem = RedshiftAccessWords.message(error)
        }
        hasLoaded = true
        selection = selection.filter { id in rows.contains { $0.id == id } }
    }

    /// The users, groups and roles Add… offers, read once.
    func loadPrincipals() async -> RedshiftAccessPrincipals {
        if let principals { return principals }
        guard let session = connection.session else { return RedshiftAccessPrincipals() }
        let read = (try? await RedshiftAccessCatalog.principals(session: session)) ?? RedshiftAccessPrincipals()
        principals = read
        return read
    }

    /// The defaults, a row for each owner, schema, kind and grantee.
    var rows: [Row] {
        var order: [String] = []
        var grouped: [String: [RedshiftDefaultPrivilege]] = [:]
        for privilege in defaults {
            let id = [privilege.owner, privilege.schema, privilege.kind.rawValue, privilege.grantee.id].joined(separator: "\u{1E}")
            if grouped[id] == nil { order.append(id) }
            grouped[id, default: []].append(privilege)
        }
        return order.compactMap { id in
            guard let privileges = grouped[id], let first = privileges.first else { return nil }
            return Row(owner: first.owner, schema: first.schema, kind: first.kind, grantee: first.grantee, privileges: privileges)
        }
    }

    var shownRows: [Row] {
        rows.filter { RedshiftAccessWords.matches(search, $0.owner, $0.schema, $0.kind.title, $0.grantee.name, $0.privilegeText) }
    }

    var changeRefusal: String? {
        connection.isReadOnly ? "“\(connection.name)” is read-only, so its default privileges are shown but can’t be changed here." : nil
    }

    func runner() -> RedshiftAccessRunner? {
        let runner = RedshiftAccessRunner(connection)
        if runner == nil { notice = ("“\(connection.name)” isn’t connected.", true) }
        return runner
    }

    func add(schema: String? = nil) {
        guard changeRefusal == nil else { return }
        Task {
            let principals = await loadPrincipals()
            RedshiftAccessDefaultsForm.present(model: self, principals: principals, schema: schema)
        }
    }

    /// Remove…: the selected rows' defaults, taken away.
    func remove(_ ids: Set<Row.ID>) {
        let removed = rows.filter { ids.contains($0.id) }.flatMap(\.privileges)
        guard changeRefusal == nil, !removed.isEmpty, let runner = runner() else { return }
        let kept = defaults.filter { !removed.contains($0) }
        let statements = RedshiftDefaultPrivilegeSQL.changes(from: defaults, to: kept)
        guard !statements.isEmpty else { return }
        let state = RelationalChangeState(
            title: ids.count == 1 ? "Remove these default privileges?" : "Remove \(ids.count) sets of default privileges?",
            message: "Objects made from now on don’t get them; objects made before keep what they have. Only a superuser may change another user’s defaults.",
            actionTitle: "Remove", isDestructive: true, connection: runner,
            change: RelationalChange(statements: statements, mode: .together, database: database))
        state.onDone = { [weak self] in self?.changed(notice: "The default privileges were removed.") }
        state.present(over: hostWindow)
    }

    func changed(notice text: String) {
        notice = (text, false)
        Task { await load() }
    }
}

// MARK: Add

/// Add… of default privileges: whose new objects (a user's, the signed-in user's when none is chosen), in which schema
/// (or every one), of which kind, get what for whom.
@Observable
final class RedshiftAccessDefaultsForm {
    var owner = ""
    var schema: String
    var kind = RedshiftDefaultObjectKind.tables
    var granteeKind = RedshiftGrantee.Kind.role
    var granteeName = ""
    var privileges: Set<String> = ["SELECT"]
    var grantOption = false
    let principals: RedshiftAccessPrincipals
    let signedInAs: String?

    init(principals: RedshiftAccessPrincipals, schema: String?, signedInAs: String?) {
        self.principals = principals
        self.schema = schema ?? ""
        self.signedInAs = signedInAs
    }

    var grantee: RedshiftGrantee? {
        granteeKind == .public ? .everyone : granteeName.isEmpty ? nil : RedshiftGrantee(kind: granteeKind, name: granteeName)
    }

    func names(_ kind: RedshiftGrantee.Kind) -> [String] {
        switch kind {
        case .user: principals.users.map(\.name).filter { $0 != "rdsdb" }
        case .group: principals.groups.map(\.name)
        case .role: principals.roles.map(\.name)
        default: []
        }
    }

    var chosen: [String] { kind.privileges.filter(privileges.contains) }

    var statement: String? {
        guard let grantee, !chosen.isEmpty else { return nil }
        let schema = schema.trimmingCharacters(in: .whitespaces)
        return RedshiftDefaultPrivilegeSQL.grant(chosen, on: kind, to: grantee, owner: owner.isEmpty ? nil : owner, schema: schema.isEmpty ? nil : schema,
                                                 withGrantOption: grantOption)
    }

    var problem: String? {
        if grantee == nil { return "Choose who gets them." }
        if chosen.isEmpty { return "Choose the privileges." }
        return nil
    }

    static func present(model: RedshiftAccessDefaultsModel, principals: RedshiftAccessPrincipals, schema: String?) {
        let state = RedshiftAccessDefaultsForm(principals: principals, schema: schema, signedInAs: model.connection.session?.user)
        let flow = RelationalFormFlow()
        flow.makeChange = { [weak state, weak model] in
            guard let state, let model, state.problem == nil, let statement = state.statement, let runner = model.runner() else { return nil }
            let whose = state.owner.isEmpty ? (state.signedInAs ?? "the signed-in user") : state.owner
            let review = RelationalChangeState(
                title: "Set default privileges in \(model.database)?",
                message: "\(state.kind.title) \(whose) makes from now on\(state.schema.isEmpty ? "" : " in \(state.schema)") get them; what exists already doesn’t change.",
                actionTitle: "Set Defaults", connection: runner, change: RelationalChange(statements: [statement], mode: .together, database: model.database))
            review.onDone = { [weak model] in model?.changed(notice: "The default privileges were set.") }
            return review
        }
        RelationalFormFlow.present("Default Privileges", over: model.hostWindow, flow: flow, form: state) {
            RedshiftAccessDefaultsFormView(state: state, flow: flow, syntax: model.connection.dialect ?? RedshiftDialect())
        }
    }
}

private struct RedshiftAccessDefaultsFormView: View {
    @Bindable var state: RedshiftAccessDefaultsForm
    @Bindable var flow: RelationalFormFlow
    let syntax: any RelationalSyntax

    var body: some View {
        RelationalFormSheet(title: "Add Default Privileges", subtitle: "ALTER DEFAULT PRIVILEGES: what objects made later get.", flow: flow, syntax: syntax,
                            problem: state.problem, width: 560) {
            FieldRow("Made by", width: 90) {
                Picker("Made by", selection: $state.owner) {
                    Text(state.signedInAs.map { "\($0) (you)" } ?? "You").tag("")
                    ForEach(state.names(.user).filter { $0 != state.signedInAs }, id: \.self) { user in Text(user).tag(user) }
                }
                .labelsHidden()
                .frame(minWidth: 200)
                .accessibilityLabel("Whose new objects")
            }
            FieldRow("In schema", width: 90) {
                TextField("Every schema", text: $state.schema).textFieldStyle(.roundedBorder).font(.code(12)).accessibilityLabel("Schema")
            }
            FieldRow("Objects", width: 90) {
                Picker("Objects", selection: $state.kind) {
                    ForEach(RedshiftDefaultObjectKind.allCases) { kind in Text(kind.title).tag(kind) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                .accessibilityLabel("Kind of objects")
            }
            FieldRow("Get", width: 90) {
                HStack(spacing: 10) {
                    ForEach(state.kind.privileges, id: \.self) { privilege in
                        Toggle(privilege, isOn: Binding(get: { state.privileges.contains(privilege) }, set: { on in
                            if on { state.privileges.insert(privilege) } else { state.privileges.remove(privilege) }
                        }))
                    }
                }
            }
            FieldRow("For", width: 90) {
                RedshiftAccessGranteePicker(kind: $state.granteeKind, name: $state.granteeName, kinds: [.user, .group, .role, .public], names: state.names)
            }
            if state.granteeKind == .user {
                FieldRow("", width: 90) { Toggle("It may grant them on (WITH GRANT OPTION)", isOn: $state.grantOption) }
            }
        }
        .font(.db(12))
        .onChange(of: state.granteeKind) { state.granteeName = "" }
        .onChange(of: state.kind) { state.privileges = Set(state.kind.privileges.prefix(1)) }
    }
}

// MARK: The view

struct RedshiftAccessDefaultsView: View {
    @Bindable var model: RedshiftAccessDefaultsModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), database: model.database, tool: "Default Privileges") { EmptyView() }
            Divider()
            RelationalToolFilterBar {
                RelationalSearchField(text: $model.search, placeholder: "Search default privileges", width: 200)
                Spacer()
                BarButton(symbol: "arrow.clockwise", help: "Read the default privileges again") { model.refresh() }
                BarDivider()
                BarButton(title: "Add…", symbol: "plus.circle", help: model.changeRefusal ?? "Set what objects made later get", isDisabled: model.changeRefusal != nil) {
                    model.add()
                }
                BarButton(title: "Remove…", symbol: "minus.circle", help: model.changeRefusal ?? "Remove the selected defaults",
                          isDisabled: model.changeRefusal != nil || model.selection.isEmpty) { model.remove(model.selection) }
            }
            Divider()
            if let refusal = model.changeRefusal {
                RedshiftAccessProblemBox(text: refusal, symbol: "lock.fill").padding(.horizontal, 8).padding(.vertical, 4)
                Divider()
            }
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            Table(model.shownRows, selection: $model.selection) {
                TableColumn("Made By") { row in Text(row.owner).font(.code(11.5)).lineLimit(1) }
                    .width(min: 70, ideal: 110)
                TableColumn("In Schema") { row in
                    Text(row.schema.isEmpty ? "Every schema" : row.schema).font(row.schema.isEmpty ? .db(12) : .code(11.5))
                        .foregroundStyle(row.schema.isEmpty ? Theme.textSecondary : Theme.textPrimary).lineLimit(1)
                }
                .width(min: 70, ideal: 120)
                TableColumn("Objects") { row in Text(row.kind.title).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                    .width(min: 70, ideal: 110)
                TableColumn("Get") { row in Text(row.privilegeText).font(.code(11.5)).lineLimit(1).help(row.privilegeText) }
                    .width(min: 90, ideal: 200)
                TableColumn("For") { row in RedshiftAccessGranteeLabel(grantee: row.grantee) }
                    .width(min: 90, ideal: 150)
            }
            .font(.db(12))
            .contextMenu(forSelectionType: RedshiftAccessDefaultsModel.Row.ID.self) { ids in
                Button(ids.count > 1 ? "Remove \(ids.count) Defaults…" : "Remove…") { model.remove(ids) }.disabled(model.changeRefusal != nil || ids.isEmpty)
            }
            .overlay {
                RedshiftAccessLoadOverlay(isLoading: model.isLoading, isEmpty: model.shownRows.isEmpty, problem: model.problem, emptySymbol: "key.viewfinder",
                                          emptyTitle: "No Default Privileges",
                                          emptyMessage: model.search.isEmpty ? "Objects made in \(model.database) get only what their owner grants." : "Nothing matches the search.")
            }
            Divider()
            RelationalStatusBar {
                if model.isLoading { ProgressView().controlSize(.small) }
                Text(RedshiftAccessWords.plural(model.rows.count, "set") + " of default privileges in \(model.database)")
                Spacer()
                Text("They never change objects that exist").foregroundStyle(Theme.textTertiary).lineLimit(1)
            }
        }
        .background(Theme.surface)
        .task { if !model.hasLoaded { await model.load() } }
    }
}
