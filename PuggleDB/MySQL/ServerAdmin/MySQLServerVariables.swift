import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Server Variables tab of a MySQL connection: every system variable's global value (and the session's, where it
/// differs), where the value came from (a default, an option file, the command line, SET PERSIST, a change at run
/// time), who set it and when, and its range; with search, and Edit Value… (SET GLOBAL, SET PERSIST or SET
/// PERSIST_ONLY, shown first) and Reset Persisted… where the server allows them.
///
/// Amazon Aurora sets its global settings only in parameter groups, so on Aurora the tab is read-only and says, for the
/// selected setting, which parameter group to change it in. Elsewhere, once the server refuses a change for want of a
/// privilege, the tab turns read-only and says what's needed, or on Amazon RDS for MySQL, where nobody has it, the
/// parameter group. MariaDB has no SET PERSIST: there Edit Value… sets the global value only, and Reset Persisted… isn't
/// shown.
@Observable
final class MySQLServerVariablesModel: MySQLServerTool {
    static let identity = MySQLToolKind.variables.identity()

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    private(set) var variables: [MySQLVariable] = []
    let reading = MySQLServerReading()
    var notice: (text: String, isError: Bool)?
    var search = ""
    var onlyChanged = false
    var onlyDiffering = false
    /// The columns the list is sorted by, from clicks on their headers; empty for the server's order.
    var sortOrder: [KeyPathComparator<MySQLVariable>] = []
    var selection: MySQLVariable.ID?

    init(connection: RelationalOpenConnection) {
        self.connection = connection
    }

    var tabTitle: String { MySQLToolKind.variables.title }
    var tabSymbol: String { MySQLToolKind.variables.symbol }
    var tabIdentity: String? { Self.identity }

    func makeView(app: AppModel) -> AnyView { AnyView(MySQLServerVariablesView(model: self)) }

    func close() {}

    func refresh() {
        Task { await load() }
    }

    var hasLoaded: Bool { reading.hasFinished }
    var isLoading: Bool { reading.isReading }
    var problem: String? { reading.problem }

    /// Reads every variable again; whether it did.
    @discardableResult
    func load() async -> Bool {
        guard let read = await reading.read(on: connection, { session in
            access.findAmazonRDS(with: session)
            return try await MySQLVariables.variables(session: session)
        }) else { return false }
        variables = read
        return true
    }

    /// The variables the search and the filters let through.
    var shown: [MySQLVariable] {
        let shown = variables.filter { variable in
            (!onlyChanged || (variable.source != nil && variable.source != .compiled)) && (!onlyDiffering || variable.differsInSession)
                && MySQLServerText.matches(search, variable.name, variable.globalValue, variable.sessionValue)
        }
        return sortOrder.isEmpty ? shown : shown.sorted(using: sortOrder)
    }

    var selected: MySQLVariable? { variables.first { $0.id == selection } }

    /// Why global settings can't be changed here: a read-only connection, Amazon Aurora (where they live in parameter
    /// groups), or a privilege the server said the account lacks; nil when they can.
    var tabRefusal: String? {
        if isAurora {
            return "Amazon Aurora doesn’t let its master user change global settings with SET GLOBAL or SET PERSIST: change them in the DB cluster parameter group or the instance’s DB parameter group in Amazon RDS. Select a setting to see which."
        }
        return editRefusal(.variables)
    }

    /// Why the selected variable can't be changed here; nil when it can.
    var selectedRefusal: String? {
        guard let variable = selected else { return "Select a setting to change." }
        return changeRefusal(for: variable)
    }

    /// Why a variable can't be changed here, naming its parameter group on Amazon Aurora; nil when it can.
    func changeRefusal(for variable: MySQLVariable) -> String? {
        if let server, let refusal = MySQLVariables.editRefusal(for: variable.name, server: server) { return refusal }
        if variable.globalValue == nil { return "\(variable.name) is a session setting; it can’t be set for the whole server." }
        return editRefusal(.variables)
    }

    // MARK: Changing

    /// Edit Value…: the selected variable's sheet.
    func editSelected() {
        guard let variable = selected, selectedRefusal == nil else { return }
        let state = MySQLVariableEditState(variable: variable, connection: connection)
        state.onDone = { [weak self] in self?.applied(variable.name, done: "The server took the change to \(variable.name).") }
        state.present(over: hostWindow)
    }

    /// Reset Persisted…: forgets the selected variable's saved value (RESET PERSIST IF EXISTS).
    func resetSelected() {
        guard let variable = selected, let server else { return }
        let review = MySQLServerChangeReview(
            title: "Forget \(variable.name)’s saved value?",
            message: "SET PERSIST saved \(variable.name) = \(variable.persistedValue ?? variable.globalValue ?? "") for the server’s next start.",
            actionTitle: "Reset Persisted", risk: .edit, connection: connection, area: .variables,
            change: MySQLVariables.resetPersist(variable.name, server: server, isAmazonRDS: access.isAmazonRDS))
        review.onDone = { [weak self] _ in self?.applied(variable.name, done: "The server forgot \(variable.name)’s saved value.") }
        review.present(over: hostWindow)
    }

    /// After a change: reads the variables again and says what the server has now; when they can't be read (the bar says
    /// why), only `done`, that the change was made.
    private func applied(_ name: String, done: String) {
        Task {
            let isRead = await load()
            selection = name
            guard isRead, let variable = variables.first(where: { $0.name == name }) else {
                notice = (done, false)
                return
            }
            let value = variable.globalValue.map { $0.isEmpty ? "empty" : $0 } ?? "not set"
            let saved = variable.persistedValue.map { " Saved for the next start: \($0.isEmpty ? "empty" : $0)." } ?? ""
            notice = ("The server now has \(name) = \(value).\(saved)", false)
        }
    }
}

// MARK: Editing one variable

/// The Edit Value sheet's contents: the new value, how it's set (now only, now and at the next start, or only at the
/// next start), and the SQL that makes it.
@MainActor
@Observable
final class MySQLVariableEditState {
    /// How the new value is set.
    enum Mode: String, CaseIterable, Identifiable {
        case global = "Now (SET GLOBAL)"
        case persist = "Now and after a restart (SET PERSIST)"
        case persistOnly = "Only after a restart (SET PERSIST_ONLY)"
        var id: Self { self }
    }

    /// The ways the server can take a new value: MariaDB has no SET PERSIST, so only SET GLOBAL there.
    var modes: [Mode] { connection.isMariaDB ? [.global] : Mode.allCases }

    /// The sheet being shown, for the self-tests.
    static weak var shown: MySQLVariableEditState?

    let variable: MySQLVariable
    let connection: RelationalOpenConnection
    var value: String
    var mode: Mode = .global
    let runner = MySQLServerChangeRunner()
    @ObservationIgnored var onDone: (() -> Void)?
    @ObservationIgnored var close: () -> Void = {}
    @ObservationIgnored weak var window: NSWindow?

    init(variable: MySQLVariable, connection: RelationalOpenConnection) {
        self.variable = variable
        self.connection = connection
        value = variable.globalValue ?? ""
    }

    var change: MySQLServerAdminChange {
        guard let server = connection.mySQLServerInfo else { return MySQLServerAdminChange() }
        let isAmazonRDS = MySQLServerAccess.of(connection).isAmazonRDS
        switch mode {
        case .global: return MySQLVariables.setGlobal(variable.name, to: value, server: server, isAmazonRDS: isAmazonRDS)
        case .persist: return MySQLVariables.setPersist(variable.name, to: value, server: server, isAmazonRDS: isAmazonRDS)
        case .persistOnly: return MySQLVariables.setPersistOnly(variable.name, to: value, server: server, isAmazonRDS: isAmazonRDS)
        }
    }

    var problems: [String] {
        value == (variable.globalValue ?? "") && mode == .global ? ["Type the new value."] : []
    }

    var areaRefusal: String? { MySQLServerAccess.of(connection).refusal(.variables) }

    var canApply: Bool {
        !runner.isRunning && problems.isEmpty && change.refusal == nil && areaRefusal == nil && connection.mySQLSession != nil && !connection.isReadOnly
    }

    func apply() async -> Bool {
        guard canApply else { return false }
        guard await runner.run(change, on: connection, area: .variables, risk: .edit, title: "Change \(variable.name)?", action: "Apply",
                               window: window) else { return false }
        close()
        onDone?()
        return true
    }

    func present(over window: NSWindow?) {
        self.window = window
        Self.shown = self
        RelationalSheet.present("Edit \(variable.name)", over: window) { closer in
            self.close = { [weak self] in
                closer.close()
                if Self.shown === self { Self.shown = nil }
            }
            return MySQLVariableEditSheet(state: self)
        }
    }
}

/// The Edit Value sheet.
struct MySQLVariableEditSheet: View {
    @Bindable var state: MySQLVariableEditState

    var body: some View {
        let change = state.change
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "slider.horizontal.3").foregroundStyle(Theme.accent)
                    Text(state.variable.name).font(.code(15, .bold))
                }
                if let documentation = state.variable.documentation, !documentation.isEmpty {
                    Text(documentation).font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                    GridRow {
                        Text("Now").font(.db(12)).foregroundStyle(Theme.textSecondary).gridColumnAlignment(.trailing)
                        Text(state.variable.globalValue ?? "—").font(.code(12)).textSelection(.enabled)
                    }
                    if let minimum = state.variable.minimum, let maximum = state.variable.maximum {
                        GridRow {
                            Text("Range").font(.db(12)).foregroundStyle(Theme.textSecondary)
                            Text("\(minimum) to \(maximum)").font(.code(12))
                        }
                    }
                    GridRow {
                        Text("New value").font(.db(12)).foregroundStyle(Theme.textSecondary)
                        TextField("Value, or DEFAULT", text: $state.value)
                            .textFieldStyle(.roundedBorder)
                            .font(.code(12))
                            .accessibilityLabel("New value")
                    }
                    GridRow {
                        Text("Applies").font(.db(12)).foregroundStyle(Theme.textSecondary)
                        if state.modes.count > 1 {
                            Picker("Applies", selection: $state.mode) {
                                ForEach(state.modes) { mode in Text(mode.rawValue).tag(mode) }
                            }
                            .labelsHidden()
                            .pickerStyle(.radioGroup)
                        } else {
                            Text("Now, until the server restarts (SET GLOBAL)").font(.db(12))
                        }
                    }
                }
                MySQLServerScriptPreview(change: change, connection: state.connection)
                MySQLServerChangeStatus(change: change, problems: state.problems, runner: state.runner, areaRefusal: state.areaRefusal)
            }
            .padding(18)
            Divider()
            MySQLServerChangeButtons(change: change, problems: state.problems, runner: state.runner, connection: state.connection, actionTitle: "Apply", canApply: state.canApply,
                                     cancel: { state.close() }, apply: { Task { await state.apply() } })
                .padding(14)
        }
        .frame(width: 560)
    }
}

// MARK: The view

/// The Server Variables tab: the filters, the list, and the selected variable's facts under it.
struct MySQLServerVariablesView: View {
    @Bindable var model: MySQLServerVariablesModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: MySQLServerConnectionDisplay(model.connection), tool: "Server Variables") { EmptyView() }
            Divider()
            RelationalToolFilterBar {
                RelationalSearchField(text: $model.search, placeholder: "Search variables", width: 160).help("Search names and values")
                MySQLServerFilterToggles(title: "Show") {
                    Toggle("Not the default", isOn: $model.onlyChanged)
                        .help(model.connection.isMariaDB
                              ? "Show only variables set by an option file, the command line or while the server runs, rather than by MariaDB’s own default"
                              : "Show only variables set by an option file, the command line, SET PERSIST or while the server runs, rather than by MySQL’s own default")
                    Toggle("Differs in this session", isOn: $model.onlyDiffering).help("Show only variables whose session value differs from the global one")
                }
                Spacer(minLength: 0)
                BarButton(symbol: "arrow.clockwise", help: "Read the variables again") { model.refresh() }
                BarDivider()
                BarButton(title: "Edit Value…", symbol: "pencil", help: model.selectedRefusal ?? "Change the selected variable’s global value",
                          isDisabled: model.selectedRefusal != nil) { model.editSelected() }
                if !model.connection.isMariaDB {
                    BarButton(title: "Reset Persisted…", symbol: "arrow.uturn.backward",
                              help: model.selected?.source == .persisted || model.selected?.persistedValue != nil
                                ? (model.selectedRefusal ?? "Forget the value SET PERSIST saved") : "The selected variable has no saved value",
                              isDisabled: model.selectedRefusal != nil || (model.selected?.source != .persisted && model.selected?.persistedValue == nil)) {
                        model.resetSelected()
                    }
                }
            }
            Divider()
            if let refusal = model.tabRefusal {
                MySQLServerReadOnlyBar(text: refusal, symbol: model.isAurora ? "server.rack" : "lock.fill")
                Divider()
            }
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            if let problem = model.problem, !model.variables.isEmpty {
                MySQLServerRetryBar(text: problem) { model.refresh() }
                Divider()
            }
            MySQLServerDetailSplit(placeholder: model.selected == nil ? ("Select a Variable", "Its values, where they came from and what it takes show here.") : nil,
                                   detailHeight: 130) {
                table
            } detail: {
                MySQLVariableDetailView(model: model)
            }
            Divider()
            RelationalStatusBar {
                if model.isLoading { ProgressView().controlSize(.small) }
                Text("\(model.shown.count.formatted()) of \(MySQLServerText.plural(model.variables.count, "variable"))")
                Spacer()
            }
        }
        .background(Theme.surface)
        .task { if !model.hasLoaded { await model.load() } }
    }

    private var table: some View {
        Table(model.shown, selection: $model.selection, sortOrder: $model.sortOrder) {
            TableColumn("Name", value: \.name) { variable in Text(variable.name).font(.code(11.5)).lineLimit(1) }
                .width(min: 110, ideal: 140, max: 340)
            TableColumn("Value", value: \.valueText, comparator: .localizedStandard) { variable in
                Text(variable.globalValue ?? "session only").font(.code(11.5)).lineLimit(1)
                    .foregroundStyle(variable.globalValue == nil ? Theme.textTertiary : Theme.textPrimary).help(variable.globalValue ?? "")
            }
            .width(min: 70, ideal: 95)
            TableColumn("This Session", value: \.sessionText) { variable in
                Text(variable.differsInSession ? variable.sessionValue ?? "" : "").font(.code(11.5)).foregroundStyle(Theme.accentText).lineLimit(1)
                    .help(variable.sessionValue ?? "")
            }
            .width(min: 55, ideal: 65, max: 170)
            TableColumn("Source", value: \.sourceText) { variable in
                Text(variable.source?.displayName ?? "").foregroundStyle(variable.source == .compiled ? Theme.textTertiary : Theme.textPrimary)
                    .lineLimit(1).help(variable.path ?? "")
            }
            .width(min: 65, ideal: 72, max: 130)
            TableColumn("Last Set", value: \.lastSet) { variable in
                Text(changedText(variable)).foregroundStyle(Theme.textSecondary).lineLimit(1).help(MySQLServerText.full(variable.setTime))
            }
            .width(min: 55, ideal: 62, max: 190)
            TableColumn("Range") { variable in
                Text(rangeText(variable)).font(.code(11)).foregroundStyle(Theme.textTertiary).lineLimit(1)
            }
            .width(min: 50, ideal: 60, max: 150)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: MySQLVariable.ID.self) { ids in
            if let id = ids.first, let variable = model.variables.first(where: { $0.id == id }) {
                Button("Edit Value…") { model.selection = id; model.editSelected() }
                    .disabled(model.changeRefusal(for: variable) != nil)
                Divider()
                Button("Copy Name") { MySQLServerText.copy(variable.name) }
                Button("Copy Value") { MySQLServerText.copy(variable.globalValue ?? variable.sessionValue ?? "") }
            }
        } primaryAction: { ids in
            if let id = ids.first { model.selection = id; model.editSelected() }
        }
        .overlay {
            MySQLServerLoadOverlay(isLoading: model.reading.isPending, isEmpty: model.shown.isEmpty, problem: model.problem, emptySymbol: "slider.horizontal.3",
                                   emptyTitle: "No Variables", emptyMessage: "No variable matches the search and filters.")
        }
    }

    private func changedText(_ variable: MySQLVariable) -> String {
        guard let time = variable.setTime, variable.source == .dynamic || variable.source == .persisted else { return "" }
        let who = variable.setUser.map { " by \($0)" } ?? ""
        return MySQLServerText.when(time) + who
    }

    private func rangeText(_ variable: MySQLVariable) -> String {
        guard let minimum = variable.minimum, let maximum = variable.maximum, minimum != maximum, maximum != "0" else { return "" }
        return "\(minimum) to \(maximum)"
    }
}

/// The selected variable's facts: its values, where they came from, and on Amazon Aurora where to change it.
private struct MySQLVariableDetailView: View {
    let model: MySQLServerVariablesModel

    var body: some View {
        Group {
            if let variable = model.selected {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(variable.name).font(.code(13, .semibold)).textSelection(.enabled)
                            if let source = variable.source { RelationalBadge(text: source.displayName, color: Theme.textSecondary) }
                            if let scope = variable.scope { RelationalBadge(text: scope.capitalized, color: Theme.accentText) }
                            if let type = variable.dataType { Text(type).font(.db(11)).foregroundStyle(Theme.textTertiary) }
                        }
                        if let documentation = variable.documentation, !documentation.isEmpty {
                            Text(documentation).font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                        }
                        if let server = model.server, let refusal = MySQLVariables.editRefusal(for: variable.name, server: server) {
                            MySQLServerProblemBox(text: refusal, symbol: "server.rack", color: Theme.warning)
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 12, alignment: .leading)], alignment: .leading, spacing: 4) {
                            MySQLServerFactRow(label: "Global value", value: variable.globalValue ?? "", isCode: true, labelWidth: 120)
                            MySQLServerFactRow(label: "This session", value: variable.sessionValue ?? "", isCode: true, labelWidth: 120)
                            if let persisted = variable.persistedValue {
                                MySQLServerFactRow(label: "Saved for restart", value: persisted, isCode: true, labelWidth: 120)
                            }
                            if let path = variable.path, !path.isEmpty {
                                MySQLServerFactRow(label: "Option file", value: path, isCode: true, labelWidth: 120)
                            }
                            if let time = variable.setTime {
                                MySQLServerFactRow(label: "Set", value: MySQLServerText.when(time)
                                                   + [variable.setUser, variable.setHost].compactMap { $0 }.joined(separator: "@").prefixed(" by "), labelWidth: 120)
                            }
                        }
                    }
                    .padding(12)
                }
            }
        }
        .background(Theme.canvas)
    }
}

private extension String {
    /// The text with a prefix before it, or nothing when it's empty.
    func prefixed(_ prefix: String) -> String { isEmpty ? "" : prefix + self }
}

/// What Server Variables' columns sort by where a setting may have no value.
extension MySQLVariable {
    var valueText: String { globalValue ?? "" }
    var sessionText: String { differsInSession ? sessionValue ?? "" : "" }
    var sourceText: String { source?.displayName ?? "" }
    var lastSet: Date { setTime ?? .distantPast }
}
