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
    let reading = MySQLServerReading()
    var notice: (text: String, isError: Bool)?
    var search = ""
    /// The columns the list is sorted by, from clicks on their headers; empty for by account, then level.
    var sortOrder: [KeyPathComparator<MySQLGrant>] = []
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

    var hasLoaded: Bool { reading.hasFinished }
    var isLoading: Bool { reading.isReading }
    var problem: String? { reading.problem }

    func load() async {
        guard let (all, accounts, settings) = await reading.read(on: connection, { session in
            (try await MySQLAccounts.allGrants(session: session), try? await MySQLAccounts.accounts(session: session),
             try? await MySQLAccounts.settings(session: session))
        }) else { return }
        let database = database
        grants = all.filter { grant in
            guard let name = grant.level.database else { return false }
            if grant.level.kind == .database, grant.level.isPattern, case .database(let pattern) = grant.level {
                return Self.like(database, pattern: pattern)
            }
            return name == database
        }
        self.accounts = accounts ?? self.accounts
        partialRevokes = settings?.partialRevokes ?? partialRevokes
    }

    /// Whether a name matches a database pattern as the server compares them, byte by byte: `_` is one byte of the name,
    /// `%` any run, `\` escapes.
    nonisolated static func like(_ name: String, pattern: String) -> Bool {
        let name = Array(name.utf8), pattern = Array(pattern.utf8)
        func match(_ n: Int, _ p: Int) -> Bool {
            if p == pattern.count { return n == name.count }
            switch pattern[p] {
            case UInt8(ascii: "%"): return (n...name.count).contains { match($0, p + 1) }
            case UInt8(ascii: "_"): return n < name.count && match(n + 1, p + 1)
            case UInt8(ascii: "\\") where p + 1 < pattern.count: return n < name.count && name[n] == pattern[p + 1] && match(n + 1, p + 2)
            default: return n < name.count && name[n] == pattern[p] && match(n + 1, p + 1)
            }
        }
        return match(0, 0)
    }

    var shown: [MySQLGrant] {
        let shown = grants.filter { MySQLServerText.matches(search, $0.grantee.description, $0.level.displayName, $0.privileges.joined(separator: " ")) }
        guard sortOrder.isEmpty else { return shown.sorted(using: sortOrder) }
        return shown.sorted { ($0.grantee, $0.level.displayName) < ($1.grantee, $1.level.displayName) }
    }

    var selected: MySQLGrant? { grants.first { $0.id == selection } }

    /// Why privileges can't be changed here; nil when they can.
    var tabRefusal: String? { editRefusal(.accounts) }

    /// The partial revokes in this database: privileges accounts have on the whole server, but not here.
    var revokedHere: [MySQLPartialRevoke] { accounts.flatMap(\.partialRevokes).filter { $0.database == database } }

    /// What the status bar says of privileges on the whole server, which aren't in the list: they apply here too, but for
    /// what partial revokes take back.
    var wholeServerNote: String {
        let revoked = revokedHere
        guard !revoked.isEmpty else { return "Privileges on the whole server apply here too: see Accounts and Roles." }
        return "Privileges on the whole server apply here too, but for the partial revokes of \(MySQLServerText.list(revoked.map(\.account.description))): "
            + "see Accounts and Roles."
    }

    /// The accounts Grant on This Database… offers: those the server doesn't keep for itself.
    var grantable: [MySQLAccount] { accounts.filter { !$0.isReserved }.sorted { $0.name < $1.name } }

    func reservation(of name: MySQLAccountName) -> String? {
        accounts.first { $0.name == name }?.reservation?.explanation(for: name)
    }

    /// Why a grant can't be changed here (the tab's refusal, or an account the server keeps for itself); nil when it can.
    func changeRefusal(for grant: MySQLGrant) -> String? { tabRefusal ?? reservation(of: grant.grantee) }

    /// Edit Privileges…: the selected grant's account, on its level.
    func editSelected() {
        guard let grant = selected, changeRefusal(for: grant) == nil else { return }
        let isRole = accounts.first { $0.name == grant.grantee }?.isRole ?? false
        MySQLGrantEditorState.open(for: grant.grantee, isRole: isRole, focus: grant.level, connection: connection, over: hostWindow,
                                   partlyApplied: { [weak self] in self?.refresh() }, done: { [weak self] in
            self?.changed("\(grant.grantee)’s privileges were changed.")
        })
    }

    /// Grant on This Database…: an account's Privileges sheet, on this database.
    func grant(to account: MySQLAccount) {
        guard tabRefusal == nil else { return }
        let level = MySQLPrivilegeLevel.database(exactly: database, partialRevokes: partialRevokes)
        MySQLGrantEditorState.open(for: account.name, isRole: account.isRole, focus: level, connection: connection, over: hostWindow,
                                   partlyApplied: { [weak self] in self?.refresh() }, done: { [weak self] in
            self?.changed("\(account.name.shown(on: self?.server))’s privileges were changed.")
        })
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
                RelationalSearchField(text: $model.search, placeholder: "Search accounts and privileges", width: 180)
                Spacer(minLength: 0)
                BarButton(symbol: "arrow.clockwise", help: "Read the privileges again") { model.refresh() }
                BarDivider()
                let editRefusal = model.selected.map { model.changeRefusal(for: $0) } ?? model.tabRefusal ?? "Select a grant."
                BarButton(title: "Edit Privileges…", symbol: "pencil", help: editRefusal ?? "Change the selected account’s privileges here",
                          isDisabled: editRefusal != nil) { model.editSelected() }
                Menu {
                    ForEach(model.grantable) { account in
                        Button(account.name.shown(on: model.server)) { model.grant(to: account) }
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
            if let problem = model.problem, !model.grants.isEmpty {
                MySQLServerRetryBar(text: problem) { model.refresh() }
                Divider()
            }
            Table(model.shown, selection: $model.selection, sortOrder: $model.sortOrder) {
                TableColumn("Account", value: \.grantee) { grant in
                    Text(grant.grantee.shown(on: model.server)).lineLimit(1)
                        .foregroundStyle(model.reservation(of: grant.grantee) == nil ? Theme.textPrimary : Theme.textSecondary)
                }
                .width(min: 80, ideal: 110, max: 220)
                TableColumn("On", value: \.level.displayName) { grant in
                    HStack(spacing: 4) {
                        Text(grant.level.kind == .database ? "The database" : grant.level.displayName).lineLimit(1)
                        if grant.level.isPattern {
                            RelationalBadge(text: grant.level.displayName, color: Theme.textSecondary).help("A pattern that matches \(model.database)")
                        }
                    }
                }
                .width(min: 80, ideal: 110, max: 260)
                TableColumn("Privileges", value: \.privilegesText) { grant in
                    Text(grant.privileges.isEmpty ? "Only the grant option" : grant.privileges.joined(separator: ", ")).lineLimit(2)
                        .help(grant.privileges.joined(separator: ", "))
                }
                .width(min: 140, ideal: 200)
                TableColumn("Can Grant", value: \.canGrantFirst) { grant in
                    Text(grant.withGrantOption ? "Yes" : "").foregroundStyle(Theme.accentText)
                }
                .width(min: 50, ideal: 62, max: 80)
            }
            .font(.db(12))
            .contextMenu(forSelectionType: MySQLGrant.ID.self) { ids in
                if let id = ids.first, let grant = model.grants.first(where: { $0.id == id }) {
                    Button("Edit Privileges…") { model.selection = id; model.editSelected() }
                        .disabled(model.changeRefusal(for: grant) != nil)
                }
            } primaryAction: { ids in
                if let id = ids.first { model.selection = id; model.editSelected() }
            }
            .overlay {
                MySQLServerLoadOverlay(isLoading: model.reading.isPending, isEmpty: model.shown.isEmpty, problem: model.problem, emptySymbol: "key",
                                       emptyTitle: "No Privileges Here",
                                       emptyMessage: "No account has privileges on \(model.database) or what’s in it beyond those it has on the whole server.")
            }
            Divider()
            RelationalStatusBar {
                if model.isLoading { ProgressView().controlSize(.small) }
                Text(MySQLServerText.plural(model.grants.count, "grant"))
                Spacer()
                Text(model.wholeServerNote).foregroundStyle(Theme.textTertiary).lineLimit(1)
                    .help(model.revokedHere.map { "\($0.account.description): without \($0.privileges.joined(separator: ", "))" }.joined(separator: "\n"))
            }
        }
        .background(Theme.surface)
        .task { if !model.hasLoaded { await model.load() } }
    }
}

/// What the Privileges list's columns sort by.
extension MySQLGrant {
    var privilegesText: String { privileges.joined(separator: ", ") }
    var canGrantFirst: Int { withGrantOption ? 0 : 1 }
}
