import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Privileges tab of one database: who may do what to it, at its own level (grants on the database, and on
/// database patterns that match its name) and on its tables, columns and routines. Edit Privileges… opens the
/// selected account's Privileges sheet on that level; Grant on This Database… picks an account and opens its sheet on
/// the database (matched exactly). Both show their GRANT and REVOKE statements first.
@Observable
final class MySQLDatabasePrivilegesModel: MySQLServerTool, RelationalDatabaseTabModel {
    let connection: RelationalOpenConnection
    let database: String
    @ObservationIgnored weak var hostWindow: NSWindow?
    private(set) var grants: [MySQLGrant] = []
    private(set) var accounts: [MySQLAccount] = []
    private(set) var partialRevokes = false
    private(set) var hasLoaded = false
    private(set) var isLoading = false
    private(set) var problem: String?
    var notice: (text: String, isError: Bool)?
    var search = ""
    var selection: MySQLGrant.ID?

    init(connection: RelationalOpenConnection, database: String) {
        self.connection = connection
        self.database = database
    }

    var tabTitle: String { MySQLToolKind.privileges.title }
    var tabSymbol: String { MySQLToolKind.privileges.symbol }
    var tabIdentity: String? { MySQLToolKind.privileges.identity(database: database) }

    func makeView(app: AppModel) -> AnyView { AnyView(MySQLDatabasePrivilegesView(model: self)) }

    func close() {}

    func refresh() {
        Task { await load() }
    }

    func load() async {
        guard let session else {
            problem = mySQLServerNotConnected
            return
        }
        isLoading = true
        defer {
            isLoading = false
            hasLoaded = true
        }
        do {
            let all = try await MySQLAccounts.allGrants(session: session)
            let database = database
            grants = all.filter { grant in
                guard let name = grant.level.database else { return false }
                if grant.level.kind == .database, grant.level.isPattern, case .database(let pattern) = grant.level {
                    return Self.like(database, pattern: pattern)
                }
                return name == database
            }
            accounts = (try? await MySQLAccounts.accounts(session: session)) ?? accounts
            partialRevokes = (try? await MySQLAccounts.settings(session: session))?.partialRevokes ?? partialRevokes
            problem = nil
        } catch {
            if error is CancellationError { return }
            if connection.noteFailure(error) { return }
            problem = MySQLServerText.message(error)
        }
    }

    /// Whether a name matches a database pattern as GRANT reads it: `_` one character, `%` any run, `\` escaping.
    nonisolated static func like(_ name: String, pattern: String) -> Bool {
        let name = Array(name), pattern = Array(pattern)
        func match(_ n: Int, _ p: Int) -> Bool {
            if p == pattern.count { return n == name.count }
            switch pattern[p] {
            case "%": return (n...name.count).contains { match($0, p + 1) }
            case "_": return n < name.count && match(n + 1, p + 1)
            case "\\" where p + 1 < pattern.count: return n < name.count && name[n] == pattern[p + 1] && match(n + 1, p + 2)
            default: return n < name.count && name[n] == pattern[p] && match(n + 1, p + 1)
            }
        }
        return match(0, 0)
    }

    var shown: [MySQLGrant] {
        grants.filter { MySQLServerText.matches(search, $0.grantee.description, $0.level.displayName, $0.privileges.joined(separator: " ")) }
            .sorted { ($0.grantee, $0.level.displayName) < ($1.grantee, $1.level.displayName) }
    }

    var selected: MySQLGrant? { grants.first { $0.id == selection } }

    /// Why privileges can't be changed here; nil when they can.
    var tabRefusal: String? { editRefusal(.accounts) }

    /// The accounts Grant on This Database… offers: those the server doesn't keep for itself.
    var grantable: [MySQLAccount] { accounts.filter { !$0.isReserved }.sorted { $0.name < $1.name } }

    func reservation(of name: MySQLAccountName) -> String? {
        accounts.first { $0.name == name }?.reservation?.explanation(for: name)
    }

    /// Edit Privileges…: the selected grant's account, on its level.
    func editSelected() {
        guard let grant = selected, tabRefusal == nil, reservation(of: grant.grantee) == nil else { return }
        let isRole = accounts.first { $0.name == grant.grantee }?.isRole ?? false
        MySQLGrantEditorState.open(for: grant.grantee, isRole: isRole, focus: grant.level, connection: connection, over: hostWindow) { [weak self] in
            self?.changed("\(grant.grantee)’s privileges were changed.")
        }
    }

    /// Grant on This Database…: an account's Privileges sheet, on this database.
    func grant(to account: MySQLAccount) {
        guard tabRefusal == nil else { return }
        let level = MySQLPrivilegeLevel.database(exactly: database, partialRevokes: partialRevokes)
        MySQLGrantEditorState.open(for: account.name, isRole: account.isRole, focus: level, connection: connection, over: hostWindow) { [weak self] in
            self?.changed("\(account.name)’s privileges were changed.")
        }
    }

    private func changed(_ text: String) {
        notice = (text, false)
        refresh()
    }
}

// MARK: The view

/// The Privileges tab: the grants on the database and what's in it.
struct MySQLDatabasePrivilegesView: View {
    @Bindable var model: MySQLDatabasePrivilegesModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: MySQLServerConnectionDisplay(model.connection), database: model.database, tool: "Privileges") { EmptyView() }
            Divider()
            RelationalToolFilterBar {
                RelationalSearchField(text: $model.search, placeholder: "Search accounts and privileges", width: 220)
                Spacer()
                BarButton(symbol: "arrow.clockwise", help: "Read the privileges again") { model.refresh() }
                BarDivider()
                let editRefusal = model.tabRefusal ?? (model.selected == nil ? "Select a grant." : model.selected.flatMap { model.reservation(of: $0.grantee) })
                BarButton(title: "Edit Privileges…", symbol: "pencil", help: editRefusal ?? "Change the selected account’s privileges here",
                          isDisabled: editRefusal != nil) { model.editSelected() }
                Menu {
                    ForEach(model.grantable) { account in
                        Button(account.name.description) { model.grant(to: account) }
                    }
                } label: {
                    Label("Grant on This Database…", systemImage: "plus")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(model.tabRefusal != nil || model.grantable.isEmpty)
                .help(model.tabRefusal ?? "Give an account privileges on \(model.database)")
            }
            Divider()
            if let refusal = model.tabRefusal {
                MySQLServerReadOnlyBar(text: refusal)
                Divider()
            }
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            Table(model.shown, selection: $model.selection) {
                TableColumn("Account") { grant in
                    Text(grant.grantee.description).lineLimit(1)
                        .foregroundStyle(model.reservation(of: grant.grantee) == nil ? Theme.textPrimary : Theme.textSecondary)
                }
                .width(min: 100, ideal: 160)
                TableColumn("On") { grant in
                    HStack(spacing: 4) {
                        Text(grant.level.kind == .database ? "The database" : grant.level.displayName).lineLimit(1)
                        if grant.level.isPattern {
                            RelationalBadge(text: grant.level.displayName, color: Theme.textSecondary).help("A pattern that matches \(model.database)")
                        }
                    }
                }
                .width(min: 90, ideal: 170)
                TableColumn("Privileges") { grant in
                    Text(grant.privileges.isEmpty ? "Only the grant option" : grant.privileges.joined(separator: ", ")).lineLimit(2)
                        .help(grant.privileges.joined(separator: ", "))
                }
                .width(min: 160, ideal: 360)
                TableColumn("Can Grant") { grant in
                    Text(grant.withGrantOption ? "Yes" : "").foregroundStyle(Theme.accent)
                }
                .width(min: 50, ideal: 70)
            }
            .font(.db(12))
            .contextMenu(forSelectionType: MySQLGrant.ID.self) { ids in
                if let id = ids.first {
                    Button("Edit Privileges…") { model.selection = id; model.editSelected() }
                        .disabled(model.tabRefusal != nil)
                }
            } primaryAction: { ids in
                if let id = ids.first { model.selection = id; model.editSelected() }
            }
            .overlay {
                MySQLServerLoadOverlay(isLoading: !model.hasLoaded, isEmpty: model.shown.isEmpty, problem: model.problem, emptySymbol: "key",
                                       emptyTitle: "No Privileges Here",
                                       emptyMessage: "No account has privileges on \(model.database) or what’s in it beyond those it has on the whole server.")
            }
            Divider()
            RelationalStatusBar {
                if model.isLoading { ProgressView().controlSize(.small) }
                Text(MySQLServerText.plural(model.grants.count, "grant"))
                Spacer()
                Text("Privileges on the whole server apply here too: see Accounts and Roles.").foregroundStyle(Theme.textTertiary).lineLimit(1)
            }
        }
        .background(Theme.surface)
        .task { if !model.hasLoaded { await model.load() } }
    }
}
