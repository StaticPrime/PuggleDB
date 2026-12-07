import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Privileges tab of a Snowflake object (Connection ▸ Privileges): who may do what to it, from SHOW GRANTS ON (its
/// owner among them), and for a database or schema its future grants too (SHOW FUTURE GRANTS IN), what objects made in
/// it later get. Grant…, Revoke…, Transfer Ownership… and Grant on Future Objects… show their SQL before it runs; the
/// privileges offered are those Snowflake's documentation lists for the object's kind. Reading needs no warehouse.
@Observable
final class SnowflakeGrantsModel: RelationalTabModel {
    enum Pane: String, CaseIterable, Identifiable {
        case granted = "Granted"
        case future = "Future Grants"
        var id: Self { self }
    }

    static func identity(of object: SnowflakeGrantObject) -> String {
        RelationalTabIdentity.make("snowflake:privileges", object.type.id, object.sqlName)
    }

    let connection: RelationalOpenConnection
    let object: SnowflakeGrantObject
    @ObservationIgnored weak var hostWindow: NSWindow?
    @ObservationIgnored weak var controller: SnowflakeWindowController?
    var pane: Pane = .granted { didSet { if pane == .future, !hasLoadedFuture { Task { await loadFuture() } } } }
    var search = ""
    var notice: (text: String, isError: Bool)?
    var selection = Set<SnowflakeGrant.ID>()
    var futureSelection = Set<SnowflakeFutureGrant.ID>()

    private(set) var grants: [SnowflakeGrant] = []
    private(set) var futureGrants: [SnowflakeFutureGrant] = []
    private(set) var problem: String?
    private(set) var futureProblem: String?
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    private(set) var isLoadingFuture = false
    private(set) var hasLoadedFuture = false
    /// The account's roles and the object's database's roles, for the sheets' choices.
    private(set) var roleNames: [String] = []
    private(set) var databaseRoleNames: [String] = []

    init(connection: RelationalOpenConnection, object: SnowflakeGrantObject) {
        self.connection = connection
        self.object = object
    }

    var tabArea: RelationalTabArea { .tool }
    var tabTitle: String { object.type == .account ? "Account Privileges" : "Privileges: " + object.displayName }
    var tabSymbol: String { "key" }
    var tabIdentity: String? { Self.identity(of: object) }

    func makeView(app: AppModel) -> AnyView { AnyView(SnowflakeGrantsView(model: self)) }

    func close() {}

    func refresh() {
        Task {
            await load()
            if pane == .future { await loadFuture() }
        }
    }

    /// Where future grants apply: the database or schema the tab is of; nil for any other object.
    var scope: SnowflakeGrantScope? {
        switch object.type {
        case .database: object.database.map { .database($0) }
        case .schema: object.database.flatMap { database in object.schema.map { .schema(database: database, name: $0) } }
        default: nil
        }
    }

    // MARK: Reading

    func load() async {
        guard let session = connection.session else {
            problem = "“\(connection.name)” isn’t connected."
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            grants = try await SnowflakeGrantCatalog.grants(on: object, session: session)
            problem = nil
        } catch {
            if connection.noteFailure(error) { return }
            problem = SnowflakeUsersAndRolesModel.message(error)
        }
        hasLoaded = true
        selection = selection.filter { id in grants.contains { $0.id == id } }
    }

    func loadFuture() async {
        guard let session = connection.session, let scope else { return }
        isLoadingFuture = true
        defer { isLoadingFuture = false }
        do {
            futureGrants = try await SnowflakeGrantCatalog.futureGrants(in: scope, session: session)
            futureProblem = nil
        } catch {
            if connection.noteFailure(error) { return }
            futureProblem = SnowflakeUsersAndRolesModel.message(error)
        }
        hasLoadedFuture = true
        futureSelection = futureSelection.filter { id in futureGrants.contains { $0.id == id } }
    }

    /// Reads the roles the sheets offer, once.
    func loadGrantees() async {
        guard roleNames.isEmpty, let session = connection.session else { return }
        roleNames = (try? await SnowflakeRoleCatalog.roles(session: session).map(\.name)) ?? []
        if let database = object.database {
            databaseRoleNames = (try? await SnowflakeRoleCatalog.databaseRoles(in: database, session: session).map(\.name)) ?? []
        }
    }

    // MARK: What's shown

    var shownGrants: [SnowflakeGrant] {
        grants.filter { SnowflakeGrantWords.matches(search, $0.privilege, $0.grantee.displayName, $0.grantedBy) }
    }

    var shownFutureGrants: [SnowflakeFutureGrant] {
        futureGrants.filter { SnowflakeGrantWords.matches(search, $0.privilege, $0.objectKindTitle, $0.grantee.displayName) }
    }

    /// The role that owns the object, from its OWNERSHIP grant.
    var owner: SnowflakeGrantee? { grants.first(where: \.isOwnership)?.grantee }

    var selectedGrants: [SnowflakeGrant] { grants.filter { selection.contains($0.id) } }
    var selectedFutureGrants: [SnowflakeFutureGrant] { futureGrants.filter { futureSelection.contains($0.id) } }

    // MARK: Changing

    var changeRefusal: String? {
        connection.isReadOnly ? "“\(connection.name)” is read-only, so its privileges are shown but can’t be changed here." : nil
    }

    /// Why Grant… can't open: a read-only connection, or a kind with no privileges to grant beside ownership (a role is
    /// granted in Users and Roles).
    var grantRefusal: String? {
        if let changeRefusal { return changeRefusal }
        if object.type.privileges.isEmpty {
            return object.type == .role ? "A role is granted to users and roles in Users and Roles." : "A \(object.type.title.lowercased()) has only its ownership."
        }
        return nil
    }

    /// Why the selected grants can't be revoked: none selected, or only ownership.
    var revokeRefusal: String? {
        if let changeRefusal { return changeRefusal }
        if selectedGrants.isEmpty { return "Select the privileges to revoke." }
        if selectedGrants.allSatisfy(\.isOwnership) { return "Ownership is transferred, never revoked: use Transfer Ownership…." }
        return nil
    }

    var ownershipRefusal: String? {
        if let changeRefusal { return changeRefusal }
        return object.type.hasOwner ? nil : "The account has no owner."
    }

    func runner() -> SnowflakeGrantRunner? {
        let runner = SnowflakeGrantRunner(connection)
        if runner == nil { notice = ("“\(connection.name)” isn’t connected.", true) }
        return runner
    }

    func grant() {
        guard grantRefusal == nil else { return }
        Task {
            await loadGrantees()
            SnowflakeGrantFormState.present(model: self)
        }
    }

    func revokeSelected() {
        revoke(selectedGrants)
    }

    func revoke(_ grants: [SnowflakeGrant]) {
        let revocable = grants.filter { !$0.isOwnership && $0.object != nil }
        guard changeRefusal == nil, !revocable.isEmpty, let runner = runner() else { return }
        let state = SnowflakeGrantRevoking.review(revocable, connection: runner)
        state.onDone = { [weak self] in self?.changed(notice: revocable.count == 1 ? "\(revocable[0].privilege) was revoked." : "The privileges were revoked.") }
        state.onPartlyApplied = { [weak self] in self?.changed(notice: nil) }
        state.present(over: hostWindow)
    }

    func transferOwnership() {
        guard ownershipRefusal == nil else { return }
        Task {
            await loadGrantees()
            SnowflakeOwnershipFormState.present(model: self)
        }
    }

    func grantFuture() {
        guard changeRefusal == nil, scope != nil else { return }
        Task {
            await loadGrantees()
            SnowflakeFutureGrantFormState.present(model: self)
        }
    }

    func revokeFuture(_ grants: [SnowflakeFutureGrant]) {
        guard changeRefusal == nil, !grants.isEmpty, let runner = runner() else { return }
        let statements = SnowflakeGrantSQL.revokesFuture(grants)
        guard !statements.isEmpty else {
            notice = ("PuggleDB can’t name where those future grants apply, so it can’t revoke them.", true)
            return
        }
        let state = RelationalChangeState(
            title: grants.count == 1 ? "Revoke the future grant of \(grants[0].privilege) on \(grants[0].objectKindTitle.lowercased())?" : "Revoke \(grants.count) future grants?",
            message: "Objects made from now on don’t get these privileges; objects made before keep the ones they got.", actionTitle: "Revoke",
            isDestructive: true, connection: runner, change: RelationalChange(statements: statements, mode: .eachOnItsOwn, database: ""))
        state.onDone = { [weak self] in self?.changed(notice: "The future grants were revoked.") }
        state.onPartlyApplied = { [weak self] in self?.changed(notice: nil) }
        state.present(over: hostWindow)
    }

    /// Opens Users and Roles at a grantee role.
    func showGrantee(_ grantee: SnowflakeGrantee) {
        guard let controller else { return }
        switch grantee.kind {
        case .role:
            controller.openUsersAndRoles(on: connection).select(role: grantee.name)
        case .databaseRole:
            let model = controller.openUsersAndRoles(on: connection, pane: .databaseRoles)
            model.database = grantee.database ?? model.database
            model.select(.databaseRoles, grantee.name)
        case .user:
            controller.openUsersAndRoles(on: connection).select(user: grantee.name)
        default:
            break
        }
    }

    /// After a change: reads the grants again.
    func changed(notice text: String?) {
        if let text { notice = (text, false) }
        Task {
            await load()
            if hasLoadedFuture || pane == .future { await loadFuture() }
        }
    }
}

// MARK: The view

struct SnowflakeGrantsView: View {
    @Bindable var model: SnowflakeGrantsModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: RelationalStructureDisplay(model.connection), database: model.object.database,
                                 item: model.object.type == .account || model.object.type == .database ? nil : (symbol(model.object.type), model.object.displayName),
                                 tool: "Privileges") { EmptyView() }
            Divider()
            filterBar
            Divider()
            if let refusal = model.changeRefusal {
                SnowflakeGrantProblemBox(text: refusal, symbol: "lock.fill").padding(.horizontal, 8).padding(.vertical, 4)
                Divider()
            }
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            switch model.pane {
            case .granted: SnowflakeGrantedTable(model: model)
            case .future: SnowflakeFutureGrantTable(model: model)
            }
            Divider()
            RelationalStatusBar {
                if model.isLoading || model.isLoadingFuture { ProgressView().controlSize(.small) }
                Text(statusText)
                Spacer()
                if let owner = model.owner { Text("Owner: \(owner.displayName)").foregroundStyle(Theme.textTertiary).lineLimit(1) }
            }
        }
        .background(Theme.surface)
        .task { if !model.hasLoaded { await model.load() } }
    }

    private var statusText: String {
        let what = model.object.type == .account ? "the account" : "\(model.object.type.title.lowercased()) \(model.object.displayName)"
        return switch model.pane {
        case .granted: "\(SnowflakeGrantWords.plural(model.grants.count, "grant")) on \(what)"
        case .future: "\(SnowflakeGrantWords.plural(model.futureGrants.count, "future grant")) in \(what)"
        }
    }

    private var filterBar: some View {
        RelationalToolFilterBar {
            if model.scope != nil {
                Picker("Show", selection: $model.pane) {
                    ForEach(SnowflakeGrantsModel.Pane.allCases) { pane in Text(pane.rawValue).tag(pane) }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                .accessibilityLabel("Which grants")
            }
            RelationalSearchField(text: $model.search, placeholder: "Search privileges and grantees", width: 200)
            Spacer()
            BarButton(symbol: "arrow.clockwise", help: "Read the grants again") { model.refresh() }
            BarDivider()
            switch model.pane {
            case .granted:
                BarButton(title: "Grant…", symbol: "plus.circle", help: model.grantRefusal ?? "Grant privileges on it to a role", isDisabled: model.grantRefusal != nil) {
                    model.grant()
                }
                BarButton(title: "Revoke…", symbol: "minus.circle", help: model.revokeRefusal ?? "Revoke the selected privileges",
                          isDisabled: model.revokeRefusal != nil) { model.revokeSelected() }
                if model.object.type.hasOwner {
                    BarButton(title: "Transfer Ownership…", symbol: "arrow.left.arrow.right", help: model.ownershipRefusal ?? "Give it to another role",
                              isDisabled: model.ownershipRefusal != nil) { model.transferOwnership() }
                }
            case .future:
                BarButton(title: "Grant on Future Objects…", symbol: "plus.circle", help: model.changeRefusal ?? "Privileges objects made later get",
                          isDisabled: model.changeRefusal != nil) { model.grantFuture() }
                BarButton(title: "Revoke…", symbol: "minus.circle", help: model.changeRefusal ?? "Revoke the selected future grants",
                          isDisabled: model.changeRefusal != nil || model.futureSelection.isEmpty) { model.revokeFuture(model.selectedFutureGrants) }
            }
        }
    }

    private func symbol(_ type: SnowflakeGrantObjectType) -> String {
        switch type.level {
        case .account: "building.columns"
        case .accountObject: type == .warehouse ? "cpu" : type == .user ? "person" : type == .role ? "person.badge.key" : "cylinder"
        case .database: "square.stack.3d.up"
        case .schema: type == .view || type == .materializedView ? "eye" : type == .function || type == .procedure ? "function" : "tablecells"
        }
    }
}

private struct SnowflakeGrantedTable: View {
    @Bindable var model: SnowflakeGrantsModel

    var body: some View {
        Table(model.shownGrants, selection: $model.selection) {
            TableColumn("Privilege") { grant in
                HStack(spacing: 4) {
                    Text(grant.privilege).font(.code(11.5)).lineLimit(1)
                    if grant.isOwnership { RelationalBadge(text: "Owner", color: Theme.accentText) }
                    if grant.grantOption { RelationalBadge(text: "Can grant", color: Theme.accentText).help("WITH GRANT OPTION") }
                }
            }
            .width(min: 90, ideal: 170)
            TableColumn("Grantee") { grant in SnowflakeGranteeLabel(grantee: grant.grantee) }
                .width(min: 90, ideal: 180)
            TableColumn("Granted By") { grant in Text(grant.grantedBy).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 50, ideal: 100)
            TableColumn("Granted") { grant in Text(SnowflakeGrantWords.when(grant.createdOn)).foregroundStyle(Theme.textSecondary).lineLimit(1).help(grant.createdOn) }
                .width(min: 60, ideal: 120)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: SnowflakeGrant.ID.self) { ids in
            let grants = model.grants.filter { ids.contains($0.id) }
            Button(grants.count > 1 ? "Revoke \(grants.count) Privileges…" : "Revoke…") { model.revoke(grants) }
                .disabled(model.changeRefusal != nil || grants.allSatisfy(\.isOwnership))
            if grants.count == 1, let grant = grants.first {
                if grant.isOwnership, model.object.type.hasOwner {
                    Button("Transfer Ownership…") { model.transferOwnership() }.disabled(model.changeRefusal != nil)
                }
                Divider()
                Button("Copy GRANT Statement") {
                    SnowflakeGrantWords.copy(grant.isOwnership ? SnowflakeGrantSQL.transferOwnership(of: model.object, to: grant.grantee, currentGrants: .copy) + ";"
                                             : SnowflakeGrantSQL.grant([grant.privilege], on: model.object, to: grant.grantee, withGrantOption: grant.grantOption) + ";")
                }
                if [.role, .databaseRole, .user].contains(grant.grantee.kind) {
                    Button("Show \(grant.grantee.displayName)") { model.showGrantee(grant.grantee) }
                }
            }
        }
        .overlay {
            SnowflakeGrantLoadOverlay(isLoading: model.isLoading, isEmpty: model.shownGrants.isEmpty, problem: model.problem, emptySymbol: "key",
                                      emptyTitle: "No Grants", emptyMessage: model.search.isEmpty ? "No role has a privilege on it that the session’s role can see."
                                          : "No grant matches the search.")
        }
    }
}

private struct SnowflakeFutureGrantTable: View {
    @Bindable var model: SnowflakeGrantsModel

    var body: some View {
        Table(model.shownFutureGrants, selection: $model.futureSelection) {
            TableColumn("Privilege") { grant in
                HStack(spacing: 4) {
                    Text(grant.privilege).font(.code(11.5)).lineLimit(1)
                    if grant.grantOption { RelationalBadge(text: "Can grant", color: Theme.accentText).help("WITH GRANT OPTION") }
                }
            }
            .width(min: 90, ideal: 150)
            TableColumn("On Future") { grant in Text(grant.objectKindTitle).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 70, ideal: 130)
            TableColumn("In") { grant in Text(grant.scope?.displayName ?? grant.name).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1) }
                .width(min: 60, ideal: 130)
            TableColumn("Grantee") { grant in SnowflakeGranteeLabel(grantee: grant.grantee) }
                .width(min: 90, ideal: 170)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: SnowflakeFutureGrant.ID.self) { ids in
            let grants = model.futureGrants.filter { ids.contains($0.id) }
            Button(grants.count > 1 ? "Revoke \(grants.count) Future Grants…" : "Revoke…") { model.revokeFuture(grants) }.disabled(model.changeRefusal != nil)
        }
        .overlay {
            SnowflakeGrantLoadOverlay(isLoading: model.isLoadingFuture, isEmpty: model.shownFutureGrants.isEmpty, problem: model.futureProblem,
                                      emptySymbol: "clock.arrow.circlepath", emptyTitle: "No Future Grants",
                                      emptyMessage: "Objects made here later get only what their owner gives them.")
        }
    }
}
