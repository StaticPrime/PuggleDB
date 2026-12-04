import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Server Properties tab: the server's overview (product, platform, memory, processors, collation, features,
/// default folders), every setting in `sys.configurations` with its configured and running values, SQL Server's
/// default and badges for what waits for RECONFIGURE or a restart, and how the server lets people sign in. Edited
/// settings collect until Apply…, which shows the `sp_configure` statements first.
@Observable
final class SQLServerServerPropertiesModel: SQLServerAdminTool {
    enum Pane: String, CaseIterable, Identifiable {
        case general = "General"
        case settings = "Settings"
        case signIn = "Sign-In"
        var id: Self { self }
    }

    static let identity = "sqlserver.serverproperties"

    let connection: RelationalOpenConnection
    @ObservationIgnored weak var hostWindow: NSWindow?
    var pane: Pane = .general
    private(set) var overview: SQLServerServerOverview?
    private(set) var options: [SQLServerConfigurationOption] = []
    private(set) var security: SQLServerServerSecuritySettings?
    private(set) var isLoading = false
    private(set) var overviewProblem: String?
    private(set) var settingsProblem: String?
    var notice: (text: String, isError: Bool)?
    /// Typed values by setting name, before Apply.
    var edits: [String: String] = [:]
    /// The page shown; nil for every setting.
    var page: SQLServerServerPropertiesPage?
    var search = ""
    var onlyChanged = false
    var onlyWaiting = false
    var selectedOption: Int?
    /// The columns the settings are sorted by, the first first; none keeps the server's order.
    var optionOrder: [KeyPathComparator<SQLServerConfigurationOption>] = []
    var authenticationMode: SQLServerAuthenticationMode = .mixed
    var loginAuditing: SQLServerLoginAuditing = .failedOnly

    init(connection: RelationalOpenConnection) {
        self.connection = connection
    }

    var tabTitle: String { "Server Properties" }
    var tabSymbol: String { "server.rack" }
    var tabIdentity: String? { Self.identity }

    func makeView(app: AppModel) -> AnyView { AnyView(SQLServerServerPropertiesView(model: self)) }

    func refresh() { load() }

    func close() {}

    func load() {
        guard let session else {
            overviewProblem = sqlServerNotConnected
            return
        }
        isLoading = true
        Task {
            defer { isLoading = false }
            do {
                overview = try await SQLServerServerProperties.overview(session: session)
                overviewProblem = nil
            } catch {
                if connection.noteFailure(error) { return }
                overviewProblem = SQLServerAdminText.message(error)
            }
            do {
                options = try await SQLServerServerProperties.configurationOptions(session: session)
                settingsProblem = nil
            } catch {
                settingsProblem = SQLServerAdminText.message(error)
            }
            if let settings = try? await SQLServerServerProperties.securitySettings(session: session) {
                security = settings
                authenticationMode = settings.authenticationMode
                loginAuditing = settings.loginAuditing ?? .failedOnly
            }
            edits = edits.filter { name, _ in options.contains { $0.name == name } }
        }
    }

    // MARK: Settings

    var shownOptions: [SQLServerConfigurationOption] {
        let text = search.trimmingCharacters(in: .whitespaces)
        return options.filter { option in
            if let page, option.page != page { return false }
            if onlyChanged, option.isDefault { return false }
            if onlyWaiting, !option.needsRestart, !option.needsReconfigure { return false }
            guard !text.isEmpty else { return true }
            return option.name.localizedCaseInsensitiveContains(text) || option.description.localizedCaseInsensitiveContains(text)
                || (option.label?.localizedCaseInsensitiveContains(text) ?? false)
        }
        .sorted(using: optionOrder)
    }

    var waitingCount: Int { options.filter { $0.needsRestart || $0.needsReconfigure }.count }

    /// A setting's value as typed, else as configured.
    func text(of option: SQLServerConfigurationOption) -> String {
        edits[option.name] ?? String(option.value)
    }

    func setText(_ text: String, of option: SQLServerConfigurationOption) {
        if text == String(option.value) { edits[option.name] = nil } else { edits[option.name] = text }
    }

    /// The edited values that are numbers.
    var values: [String: Int64] {
        Dictionary(edits.compactMap { name, text in Int64(text.trimmingCharacters(in: .whitespaces)).map { (name, $0) } }, uniquingKeysWith: { first, _ in first })
    }

    var problems: [String] {
        guard let server else { return [] }
        var list = edits.filter { Int64($0.value.trimmingCharacters(in: .whitespaces)) == nil }.map { "Enter a whole number for “\($0.key)”." }
        list += SQLServerServerProperties.configurationProblems(values, options: options, server: server)
        return list
    }

    /// Apply…: `sp_configure` for each changed setting, then RECONFIGURE, shown first.
    func applySettings() {
        let values = values
        let options = options
        let problems = problems
        let review = SQLServerChangeReview(title: "Change \(SQLServerAdminText.plural(values.count, "server setting"))?",
                                           message: "Settings that wait for a restart take effect when SQL Server restarts; the rest at once.",
                                           actionTitle: "Apply", connection: connection,
                                           options: [RelationalChangeOption(id: "override", title: "Allow values SQL Server warns about (RECONFIGURE WITH OVERRIDE)",
                                                                            help: "Needed for a few values outside what SQL Server recommends.", isOn: false)],
                                           problems: { _ in problems }) { chosen in
            [SQLServerServerProperties.configure(values, options: options, override: chosen["override"] ?? false)]
        }
        review.onDone = { [weak self] messages in
            guard let self else { return }
            edits = [:]
            let text = messages.map(\.message).filter { !$0.isEmpty }.joined(separator: "\n")
            notice = (text.isEmpty ? "The settings were changed." : text, false)
            load()
        }
        review.present(over: hostWindow)
    }

    // MARK: Sign-in

    var signInUnavailableReason: String? {
        server.flatMap(SQLServerServerProperties.securitySettingsUnavailableReason(server:))
    }

    var signInChanges: [SQLServerAdminChange] {
        guard let security else { return [] }
        var list: [SQLServerAdminChange] = []
        if authenticationMode != security.authenticationMode { list.append(SQLServerServerProperties.setAuthenticationMode(authenticationMode)) }
        if let current = security.loginAuditing, current != loginAuditing { list.append(SQLServerServerProperties.setLoginAuditing(loginAuditing)) }
        return list
    }

    func applySignIn() {
        let review = SQLServerChangeReview(title: "Change how the server lets people sign in?",
                                           message: "SQL Server applies these when it restarts.", actionTitle: "Apply", risk: .bulk, connection: connection,
                                           changes: signInChanges)
        review.onDone = { [weak self] _ in
            self?.notice = ("The sign-in settings were written. They take effect when SQL Server restarts.", false)
            self?.load()
        }
        review.present(over: hostWindow)
    }
}

/// The Server Properties tab's view.
struct SQLServerServerPropertiesView: View {
    @Bindable var model: SQLServerServerPropertiesModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: SQLServerAdminConnectionDisplay(model.connection), tool: "Server Properties") {
                Picker("Show", selection: $model.pane) {
                    ForEach(SQLServerServerPropertiesModel.Pane.allCases) { pane in Text(pane.rawValue).tag(pane) }
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                .accessibilityLabel("Server Properties pane")
                BarButton(symbol: "arrow.clockwise", help: "Read the server’s properties again") { model.load() }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            switch model.pane {
            case .general: general
            case .settings: settings
            case .signIn: signIn
            }
        }
        .background(Theme.surface)
        .onAppear { if model.overview == nil && !model.isLoading { model.load() } }
    }

    // MARK: General

    @ViewBuilder private var general: some View {
        if let overview = model.overview {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    SQLServerSection(title: "Server") {
                        SQLServerFactRow(label: "Name", value: overview.name + (overview.instanceName.map { " (\($0))" } ?? ""))
                        SQLServerFactRow(label: "Product", value: overview.product)
                        SQLServerFactRow(label: "Edition", value: overview.edition)
                        SQLServerFactRow(label: "Version", value: [overview.version, overview.productLevel, overview.updateLevel].compactMap { $0 }.joined(separator: " · "))
                        SQLServerFactRow(label: "Platform", value: [overview.platform, overview.distribution, overview.release].compactMap { $0 }.joined(separator: " "))
                        SQLServerFactRow(label: "Started", value: SQLServerAdminText.full(overview.startTime))
                        SQLServerFactRow(label: "Language", value: overview.language ?? "")
                    }
                    SQLServerSection(title: "Hardware") {
                        SQLServerFactRow(label: "Memory", value: overview.memoryMB.map { SQLServerAdminText.megabytes(Double($0)) } ?? "")
                        SQLServerFactRow(label: "Processors", value: overview.processors.map(String.init) ?? "")
                    }
                    SQLServerSection(title: "Features") {
                        SQLServerFactRow(label: "Collation", value: overview.collation, isCode: true)
                        SQLServerFactRow(label: "Sign-in", value: overview.isIntegratedSecurityOnly ? "Windows only" : "SQL Server and Windows")
                        SQLServerFactRow(label: "Always On", value: overview.isHadrEnabled ? "On" : "Off")
                        SQLServerFactRow(label: "In-memory OLTP", value: overview.isXTPSupported ? "Supported" : "Not supported")
                        SQLServerFactRow(label: "PolyBase", value: overview.isPolyBaseInstalled ? "Installed" : "Not installed")
                        SQLServerFactRow(label: "Clustered", value: overview.isClustered ? "Yes" : "No")
                    }
                    SQLServerSection(title: "Default Folders") {
                        SQLServerFactRow(label: "Data", value: overview.defaultDataPath ?? "", isCode: true)
                        SQLServerFactRow(label: "Log", value: overview.defaultLogPath ?? "", isCode: true)
                        SQLServerFactRow(label: "Backups", value: overview.defaultBackupPath ?? "", isCode: true)
                        SQLServerFactRow(label: "Error log", value: overview.errorLogPath ?? "", isCode: true)
                    }
                }
                .padding(12)
            }
            .background(Theme.canvas)
        } else {
            SQLServerLoadOverlay(isLoading: model.isLoading, isEmpty: true, problem: model.overviewProblem, emptySymbol: "server.rack",
                                 emptyTitle: "No Properties", emptyMessage: "")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: Settings

    @ViewBuilder private var settings: some View {
        if let problem = model.settingsProblem, model.options.isEmpty {
            SQLServerUnavailableView(symbol: "slider.horizontal.3", title: "No Server Settings Here", reason: problem)
        } else {
            VStack(spacing: 0) {
                RelationalToolFilterBar {
                    Picker("Page", selection: $model.page) {
                        Text("Every setting").tag(SQLServerServerPropertiesPage?.none)
                        ForEach(SQLServerServerPropertiesPage.allCases, id: \.self) { page in Text(page.displayName).tag(SQLServerServerPropertiesPage?.some(page)) }
                    }
                    .fixedSize()
                    RelationalSearchField(text: $model.search, placeholder: "Search settings", width: 170)
                    Toggle("Changed", isOn: $model.onlyChanged).help("Only settings that don’t have SQL Server’s default")
                    Toggle("Waiting", isOn: $model.onlyWaiting).help("Only settings whose new value waits for RECONFIGURE or a restart")
                    Spacer()
                }
                Divider()
                Table(model.shownOptions, selection: $model.selectedOption, sortOrder: $model.optionOrder) {
                    TableColumn("Setting", value: \.shownName) { option in
                        HStack(spacing: 5) {
                            Text(option.label ?? option.name).font(.db(12, .medium)).lineLimit(1).help(option.name)
                            if option.needsRestart {
                                RelationalBadge(text: "Restart needed", color: Theme.warning, symbol: "arrow.clockwise")
                                    .help("Configured, but SQL Server uses the new value only after it restarts")
                            } else if option.needsReconfigure {
                                RelationalBadge(text: "RECONFIGURE needed", color: Theme.warning)
                                    .help("Configured, but not in use until RECONFIGURE runs")
                            }
                            if !option.isDynamic && !option.needsRestart {
                                Image(systemName: "arrow.clockwise.circle").foregroundStyle(Theme.textTertiary)
                                    .help("Changing it takes a restart").accessibilityLabel("Changing it takes a restart")
                            }
                        }
                    }
                    .width(min: 180, ideal: 260)
                    TableColumn("Configured", value: \.value) { option in
                        TextField("Value", text: Binding(get: { model.text(of: option) }, set: { model.setText($0, of: option) }))
                            .textFieldStyle(.roundedBorder).font(.code(11.5)).labelsHidden()
                            .foregroundStyle(model.edits[option.name] != nil ? Theme.accent : Theme.textPrimary)
                            .disabled(model.isReadOnly)
                            .accessibilityLabel("\(option.label ?? option.name), configured value")
                    }
                    .width(min: 80, ideal: 110)
                    TableColumn("Running", value: \.valueInUse) { option in
                        Text(String(option.valueInUse)).font(.code(11.5))
                            .foregroundStyle(option.value != option.valueInUse ? Theme.warning : Theme.textSecondary)
                    }
                    .width(min: 60, ideal: 90)
                    TableColumn("Default", value: \.defaultOrLeast) { option in
                        Text(option.defaultValue.map(String.init) ?? "").font(.code(11.5)).foregroundStyle(option.isDefault ? Theme.textTertiary : Theme.textSecondary)
                    }
                    .width(min: 50, ideal: 80)
                    TableColumn("Range", value: \.rangeText) { option in
                        Text(verbatim: "\(option.minimum) to \(option.maximum)").font(.code(11)).foregroundStyle(Theme.textTertiary).lineLimit(1)
                    }
                    .width(min: 70, ideal: 130)
                    TableColumn("What It Does", value: \.description) { option in
                        Text(option.description).foregroundStyle(Theme.textSecondary).lineLimit(1).help(option.description)
                    }
                }
                .font(.db(12))
                .overlay {
                    SQLServerLoadOverlay(isLoading: model.isLoading && model.options.isEmpty, isEmpty: model.shownOptions.isEmpty,
                                         problem: model.settingsProblem, emptySymbol: "slider.horizontal.3", emptyTitle: "No Matches",
                                         emptyMessage: "No setting matches the search and filters.")
                }
                Divider()
                RelationalStatusBar {
                    if model.isLoading { ProgressView().controlSize(.small) }
                    Text("\(model.shownOptions.count) of \(SQLServerAdminText.plural(model.options.count, "setting"))")
                    if model.waitingCount > 0 {
                        Button { model.onlyWaiting = true } label: {
                            Label("\(model.waitingCount) waiting", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(.link).foregroundStyle(Theme.warning)
                    }
                    Spacer()
                    if !model.edits.isEmpty {
                        Text(SQLServerAdminText.plural(model.edits.count, "change")).foregroundStyle(Theme.accentText)
                    }
                    Button("Revert") { model.edits = [:] }.disabled(model.edits.isEmpty)
                    Button("Apply…") { model.applySettings() }.disabled(model.edits.isEmpty || model.isReadOnly)
                }
            }
        }
    }

    // MARK: Sign-in

    private var signIn: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                SQLServerSection(title: "Server Authentication", subtitle: "takes effect when SQL Server restarts") {
                    Picker("Server authentication", selection: $model.authenticationMode) {
                        Text("Windows Authentication only").tag(SQLServerAuthenticationMode.windowsOnly)
                        Text("SQL Server and Windows Authentication").tag(SQLServerAuthenticationMode.mixed)
                    }
                    .labelsHidden().pickerStyle(.radioGroup)
                    .disabled(model.signInUnavailableReason != nil || model.isReadOnly)
                    if model.authenticationMode == .mixed, model.security?.authenticationMode == .windowsOnly {
                        Label("The sa login isn’t enabled by this: enable it on its own if it’s wanted.", systemImage: "info.circle")
                            .font(.db(11)).foregroundStyle(Theme.textSecondary)
                    }
                }
                SQLServerSection(title: "Login Auditing", subtitle: "which sign-ins the error log records") {
                    Picker("Login auditing", selection: $model.loginAuditing) {
                        ForEach(SQLServerLoginAuditing.allCases, id: \.self) { auditing in Text(auditing.displayName).tag(auditing) }
                    }
                    .labelsHidden().pickerStyle(.radioGroup)
                    .disabled(model.signInUnavailableReason != nil || model.security?.loginAuditing == nil || model.isReadOnly)
                    if model.security != nil, model.security?.loginAuditing == nil, model.signInUnavailableReason == nil {
                        Text("Only a sysadmin can read it.").font(.db(11)).foregroundStyle(Theme.textSecondary)
                    }
                }
                if let reason = model.signInUnavailableReason {
                    SQLServerProblemBox(text: reason, symbol: "info.circle.fill", color: Theme.accent)
                }
                if !model.signInChanges.isEmpty {
                    SQLServerScriptPreview(changes: model.signInChanges, connection: model.connection)
                    HStack {
                        Spacer()
                        Button("Revert") {
                            model.authenticationMode = model.security?.authenticationMode ?? .mixed
                            model.loginAuditing = model.security?.loginAuditing ?? .failedOnly
                        }
                        Button("Apply…") { model.applySignIn() }.disabled(model.isReadOnly)
                    }
                }
            }
            .padding(12)
        }
        .background(Theme.canvas)
    }
}

// MARK: What the columns sort by

/// What the settings' columns show, which a click on their header sorts by. Configured sorts by the server's value, not
/// one being typed, so that a setting doesn't move while it's changed.
fileprivate extension SQLServerConfigurationOption {
    var shownName: String { label ?? name }
    var defaultOrLeast: Int64 { defaultValue ?? .min }
    var rangeText: String { "\(minimum) to \(maximum)" }
}
