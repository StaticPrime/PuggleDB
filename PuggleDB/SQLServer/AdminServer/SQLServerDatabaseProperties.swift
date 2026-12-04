import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The Database Properties tab of a database: its General facts (state, owner, size, space free, users, last
/// backups), every option by group with the values this server takes (compatibility level and recovery model among
/// them), its files and filegroups, change tracking and its scoped configurations. Edits collect until Apply…, which
/// shows the ALTER DATABASE statements first, each a step of its own; options that need the database to themselves
/// say how others are treated.
@Observable
final class SQLServerDatabasePropertiesModel: SQLServerAdminTool {
    enum Pane: String, CaseIterable, Identifiable {
        case general = "General"
        case options = "Options"
        case files = "Files"
        case changeTracking = "Change Tracking"
        case configurations = "Scoped Configurations"
        var id: Self { self }
    }

    /// How a change that needs the database to itself treats others, as the Options pane offers it.
    enum Others: String, CaseIterable, Identifiable {
        case wait = "Wait until everyone else leaves"
        case rollbackImmediate = "Disconnect them now, rolling back their work"
        case rollbackAfter = "Give them 10 seconds, then disconnect them"
        case noWait = "Fail if anyone else is connected"
        var id: Self { self }

        var termination: SQLServerTermination? {
            switch self {
            case .wait: nil
            case .rollbackImmediate: .rollbackImmediate
            case .rollbackAfter: .rollbackAfter(seconds: 10)
            case .noWait: .noWait
            }
        }
    }

    let connection: RelationalOpenConnection
    let database: String
    @ObservationIgnored weak var hostWindow: NSWindow?
    var pane: Pane = .general { didSet { loadPane() } }
    private(set) var properties: SQLServerDatabaseProperties?
    private(set) var storage: SQLServerDatabaseStorage?
    private(set) var changeTracking: SQLServerChangeTracking?
    var editedTracking = SQLServerChangeTracking()
    private(set) var configurations: [SQLServerScopedConfiguration] = []
    private(set) var isLoading = false
    private(set) var problem: String?
    var paneProblem: String?
    var notice: (text: String, isError: Bool)?
    /// Option values as edited, before Apply.
    var edits: [SQLServerDatabaseOption: String] = [:]
    var others: Others = .wait
    var optionSearch = ""
    var selectedFile: Int?
    var selectedFilegroup: Int?
    var selectedConfiguration: Int?
    /// The columns the lists are sorted by, the first first; none keeps the server's order.
    var fileOrder: [KeyPathComparator<SQLServerFileProperties>] = []
    var filegroupOrder: [KeyPathComparator<SQLServerFilegroupProperties>] = []
    var configurationOrder: [KeyPathComparator<SQLServerScopedConfiguration>] = []

    init(connection: RelationalOpenConnection, database: String) {
        self.connection = connection
        self.database = database
    }

    static func identity(_ database: String) -> String { "sqlserver.databaseproperties:" + database }

    var tabTitle: String { "Database Properties" }
    var tabSymbol: String { "cylinder.split.1x2" }
    var tabIdentity: String? { Self.identity(database) }

    func makeView(app: AppModel) -> AnyView { AnyView(SQLServerDatabasePropertiesView(model: self)) }

    func refresh() {
        properties = nil
        load()
    }

    func close() {}

    func load() {
        guard let session else {
            problem = sqlServerNotConnected
            return
        }
        isLoading = true
        let database = database
        Task {
            defer { isLoading = false }
            do {
                properties = try await SQLServerDatabaseSettings.properties(of: database, session: session)
                problem = nil
                edits = [:]
            } catch {
                if !connection.noteFailure(error) { problem = SQLServerAdminText.message(error) }
            }
            loadPane()
        }
    }

    /// Reads what the pane in front shows, when it hasn't yet.
    func loadPane() {
        guard let session, properties?.state == "ONLINE" else { return }
        let database = database
        Task {
            do {
                switch pane {
                case .general, .options: break
                case .files:
                    if storage == nil, fileUnavailableReason == nil { storage = try await SQLServerDatabaseSettings.storage(of: database, session: session) }
                case .changeTracking:
                    if changeTracking == nil {
                        let tracking = try await SQLServerDatabaseSettings.changeTracking(of: database, session: session)
                        changeTracking = tracking
                        editedTracking = tracking
                    }
                case .configurations:
                    if configurations.isEmpty { configurations = try await SQLServerDatabaseSettings.scopedConfigurations(in: database, session: session) }
                }
                paneProblem = nil
            } catch {
                paneProblem = SQLServerAdminText.message(error)
            }
        }
    }

    /// Reads everything again after a change.
    private func reload(_ text: String) {
        notice = (text, false)
        storage = nil
        changeTracking = nil
        configurations = []
        load()
        noteCatalogChange(database: database)
    }

    // MARK: Options

    var fileUnavailableReason: String? { server.flatMap(SQLServerDatabaseSettings.fileManagementUnavailableReason(server:)) }

    /// The options of a group the search lets through.
    func options(in group: SQLServerDatabaseOptionGroup) -> [SQLServerDatabaseOptionValue] {
        let text = optionSearch.trimmingCharacters(in: .whitespaces)
        return (properties?.options ?? []).filter { value in
            value.option.group == group && (text.isEmpty || value.option.displayName.localizedCaseInsensitiveContains(text)
                                            || value.value.localizedCaseInsensitiveContains(text))
        }
    }

    /// What an option's picker offers: the compatibility levels this server takes, else the option's own values.
    func choices(for value: SQLServerDatabaseOptionValue) -> [String] {
        if value.option == .compatibilityLevel, let server { return SQLServerDatabaseSettings.compatibilityLevels(server: server).map(String.init) }
        return value.choices
    }

    func text(of value: SQLServerDatabaseOptionValue) -> String { edits[value.option] ?? value.value }

    func setText(_ text: String, of value: SQLServerDatabaseOptionValue) {
        edits[value.option] = text == value.value ? nil : text
    }

    /// Whether an edited option needs the database to itself, so the Others choice matters.
    var needsExclusiveAccess: Bool { edits.keys.contains { $0.needsExclusiveAccess } }

    var optionProblems: [String] {
        guard let server, let properties else { return [] }
        let containment = edits[.containment] ?? properties.value(of: .containment) ?? "NONE"
        return SQLServerDatabaseSettings.optionProblems(edits, containment: containment, server: server)
    }

    var optionChange: SQLServerAdminChange {
        guard let server, !edits.isEmpty else { return SQLServerAdminChange() }
        return SQLServerDatabaseSettings.alterOptions(of: database, from: properties, changes: edits, termination: others.termination, server: server)
    }

    func applyOptions() {
        let review = SQLServerChangeReview(title: "Change \(SQLServerAdminText.plural(edits.count, "option")) of \(database)?",
                                           message: "Each option is a step of its own: if one fails, those before it stay changed.", actionTitle: "Apply",
                                           risk: needsExclusiveAccess && others.termination != nil ? .bulk : .edit, connection: connection,
                                           changes: [optionChange], problems: optionProblems)
        review.onDone = { [weak self] _ in self?.reload("The options were changed.") }
        review.present(over: hostWindow)
    }

    /// Change Owner…: gives the database to another login.
    func changeOwner() {
        guard let server else { return }
        let database = database
        Task { [weak self] in
            guard let self else { return }
            guard let login = await askForText("Give \(database) to another login", "The login that will own the database:",
                                               value: properties?.owner ?? "", action: "Show T-SQL", over: hostWindow),
                  !login.trimmingCharacters(in: .whitespaces).isEmpty else { return }
            let review = SQLServerChangeReview(title: "Give \(database) to \(login)?",
                                               message: "The owner is dbo in the database, and may do anything there.", actionTitle: "Change Owner",
                                               connection: connection,
                                               changes: [SQLServerDatabaseSettings.setOwner(of: database, to: login.trimmingCharacters(in: .whitespaces), server: server)])
            review.onDone = { [weak self] _ in self?.reload("The database has a new owner.") }
            review.present(over: hostWindow)
        }
    }

    // MARK: Files and filegroups

    var selectedFileItem: SQLServerFileProperties? { storage?.files.first { $0.fileID == selectedFile } }
    var selectedFilegroupItem: SQLServerFilegroupProperties? { storage?.filegroups.first { $0.filegroupID == selectedFilegroup } }

    func editFile(_ file: SQLServerFileProperties?) {
        SQLServerSheets.present(file == nil ? "Add File" : "Edit File", over: hostWindow) { close in
            SQLServerFileSheet(model: self, existing: file, close: close) { [weak self] in
                self?.reload(file == nil ? "The file was added." : "The file was changed.")
            }
        }
    }

    func removeFile(_ file: SQLServerFileProperties) {
        let review = SQLServerChangeReview(title: "Remove the file “\(file.logicalName)” from \(database)?", message: "The file must be empty first.",
                                           actionTitle: "Remove File", isDestructive: true, risk: .delete, connection: connection,
                                           changes: [SQLServerDatabaseSettings.removeFile(file, from: database)])
        review.onDone = { [weak self] _ in self?.reload("The file was removed.") }
        review.present(over: hostWindow)
    }

    func addFilegroup() {
        let database = database
        Task { [weak self] in
            guard let self else { return }
            guard let name = await askForText("Add a Filegroup to \(database)", "The new filegroup’s name:", action: "Show T-SQL", over: hostWindow),
                  !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
            let review = SQLServerChangeReview(title: "Add the filegroup “\(name)”?", message: "Add a file to it before putting anything in it.",
                                               actionTitle: "Add Filegroup", connection: connection,
                                               changes: [SQLServerDatabaseSettings.addFilegroup(named: name.trimmingCharacters(in: .whitespaces), to: database)])
            review.onDone = { [weak self] _ in self?.reload("The filegroup was added.") }
            review.present(over: hostWindow)
        }
    }

    func modifyFilegroup(_ filegroup: SQLServerFilegroupProperties, _ change: SQLServerFilegroupChange, title: String) {
        let review = SQLServerChangeReview(title: title, message: "", actionTitle: "Apply", connection: connection,
                                           changes: [SQLServerDatabaseSettings.modifyFilegroup(named: filegroup.name, in: database, change: change)])
        review.onDone = { [weak self] _ in self?.reload("The filegroup was changed.") }
        review.present(over: hostWindow)
    }

    func renameFilegroup(_ filegroup: SQLServerFilegroupProperties) {
        Task { [weak self] in
            guard let self else { return }
            guard let name = await askForText("Rename “\(filegroup.name)”", "The filegroup’s new name:", value: filegroup.name, action: "Show T-SQL",
                                              over: hostWindow),
                  !name.trimmingCharacters(in: .whitespaces).isEmpty, name != filegroup.name else { return }
            modifyFilegroup(filegroup, .rename(name.trimmingCharacters(in: .whitespaces)), title: "Rename the filegroup “\(filegroup.name)” to “\(name)”?")
        }
    }

    func removeFilegroup(_ filegroup: SQLServerFilegroupProperties) {
        let review = SQLServerChangeReview(title: "Remove the filegroup “\(filegroup.name)”?", message: "It must have no files left.",
                                           actionTitle: "Remove Filegroup", isDestructive: true, risk: .delete, connection: connection,
                                           changes: [SQLServerDatabaseSettings.removeFilegroup(named: filegroup.name, from: database)])
        review.onDone = { [weak self] _ in self?.reload("The filegroup was removed.") }
        review.present(over: hostWindow)
    }

    // MARK: Change tracking

    var trackingChange: SQLServerAdminChange {
        guard let server, let changeTracking, editedTracking != changeTracking else { return SQLServerAdminChange() }
        return SQLServerDatabaseSettings.changeTrackingChange(of: database, from: changeTracking, to: editedTracking, server: server)
    }

    func applyTracking() {
        let review = SQLServerChangeReview(title: editedTracking.isEnabled ? "Change tracking for \(database)?" : "Turn change tracking off for \(database)?",
                                           message: "", actionTitle: "Apply", connection: connection, changes: [trackingChange])
        review.onDone = { [weak self] _ in self?.reload("Change tracking was changed.") }
        review.present(over: hostWindow)
    }

    // MARK: Scoped configurations

    func editConfiguration(_ configuration: SQLServerScopedConfiguration) {
        SQLServerSheets.present("Scoped Configuration", over: hostWindow) { close in
            SQLServerScopedConfigurationSheet(model: self, configuration: configuration, close: close) { [weak self] in
                self?.reload("The scoped configuration was changed.")
            }
        }
    }
}

/// The Database Properties tab's view.
struct SQLServerDatabasePropertiesView: View {
    @Bindable var model: SQLServerDatabasePropertiesModel

    var body: some View {
        VStack(spacing: 0) {
            RelationalToolHeader(connection: SQLServerAdminConnectionDisplay(model.connection), database: model.database, tool: "Database Properties") {
                Picker("Show", selection: $model.pane) {
                    ForEach(SQLServerDatabasePropertiesModel.Pane.allCases) { pane in Text(pane.rawValue).tag(pane) }
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                .accessibilityLabel("Database Properties pane")
                BarButton(symbol: "arrow.clockwise", help: "Read the database’s properties again") { model.refresh() }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            if let paneProblem = model.paneProblem {
                SQLServerRetryBar(text: paneProblem, retry: { model.loadPane() }, dismiss: { model.paneProblem = nil })
                Divider()
            }
            if let properties = model.properties {
                switch model.pane {
                case .general: general(properties)
                case .options: options
                case .files: files
                case .changeTracking: changeTracking
                case .configurations: configurations
                }
            } else {
                SQLServerLoadOverlay(isLoading: model.isLoading, isEmpty: true, problem: model.problem, emptySymbol: "cylinder", emptyTitle: "No Properties",
                                     emptyMessage: "")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Theme.surface)
        .onAppear { if model.properties == nil && !model.isLoading { model.load() } }
    }

    private var readOnly: Bool { model.isReadOnly }

    // MARK: General

    private func general(_ properties: SQLServerDatabaseProperties) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                SQLServerSection(title: properties.name) {
                    SQLServerFactRow(label: "State", value: properties.state.capitalized)
                    HStack {
                        SQLServerFactRow(label: "Owner", value: properties.owner ?? "")
                        Button("Change Owner…") { model.changeOwner() }.disabled(readOnly)
                    }
                    SQLServerFactRow(label: "Created", value: SQLServerAdminText.full(properties.created))
                    SQLServerFactRow(label: "Collation", value: properties.collation ?? "", isCode: true)
                    SQLServerFactRow(label: "Compatibility level", value: properties.value(of: .compatibilityLevel) ?? "")
                    SQLServerFactRow(label: "Recovery model", value: properties.value(of: .recoveryModel)?.capitalized ?? "")
                }
                SQLServerSection(title: "Space") {
                    SQLServerFactRow(label: "Size", value: properties.sizeMB.map(SQLServerAdminText.megabytes) ?? "")
                    SQLServerFactRow(label: "Space available", value: properties.spaceAvailableMB.map(SQLServerAdminText.megabytes) ?? "")
                    SQLServerFactRow(label: "Users", value: properties.userCount.map(String.init) ?? "")
                }
                SQLServerSection(title: "Backups") {
                    SQLServerFactRow(label: "Last full backup", value: properties.lastFullBackup.map(SQLServerAdminText.full) ?? "Never")
                    SQLServerFactRow(label: "Last log backup", value: properties.lastLogBackup.map(SQLServerAdminText.full) ?? "Never")
                }
            }
            .padding(12)
        }
        .background(Theme.canvas)
    }

    // MARK: Options

    private var options: some View {
        VStack(spacing: 0) {
            RelationalToolFilterBar {
                RelationalSearchField(text: $model.optionSearch, placeholder: "Search options", width: 190)
                Spacer()
                if !model.edits.isEmpty { Text(SQLServerAdminText.plural(model.edits.count, "change")).foregroundStyle(Theme.accentText) }
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(SQLServerDatabaseOptionGroup.allCases, id: \.self) { group in
                        let values = model.options(in: group)
                        if !values.isEmpty {
                            SQLServerSection(title: group.displayName) {
                                ForEach(values) { value in optionRow(value) }
                            }
                        }
                    }
                    if model.needsExclusiveAccess {
                        SQLServerSection(title: "Others Connected to \(model.database)", subtitle: "some changes need the database to themselves") {
                            Picker("Others", selection: $model.others) {
                                ForEach(SQLServerDatabasePropertiesModel.Others.allCases) { Text($0.rawValue).tag($0) }
                            }
                            .labelsHidden().pickerStyle(.radioGroup)
                        }
                    }
                }
                .padding(12)
            }
            .background(Theme.canvas)
            Divider()
            RelationalStatusBar {
                Spacer()
                Button("Revert") { model.edits = [:] }.disabled(model.edits.isEmpty)
                Button("Apply…") { model.applyOptions() }.disabled(model.edits.isEmpty || readOnly)
            }
        }
    }

    private func optionRow(_ value: SQLServerDatabaseOptionValue) -> some View {
        HStack(spacing: 10) {
            Text(value.option.displayName).font(.db(12)).foregroundStyle(Theme.textSecondary).frame(width: 260, alignment: .trailing)
            let choices = model.choices(for: value)
            let binding = Binding(get: { model.text(of: value) }, set: { model.setText($0, of: value) })
            if choices.isEmpty {
                TextField(value.option.displayName, text: binding)
                    .textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 240).labelsHidden()
            } else {
                Picker(value.option.displayName, selection: binding) {
                    ForEach(choices.contains(value.value) ? choices : [value.value] + choices, id: \.self) { choice in Text(choice).tag(choice) }
                }
                .labelsHidden().fixedSize()
            }
            if model.edits[value.option] != nil {
                Image(systemName: "pencil.circle.fill").foregroundStyle(Theme.accent).accessibilityLabel("Changed")
            }
            if value.option.needsExclusiveAccess {
                Image(systemName: "person.crop.circle.badge.xmark").foregroundStyle(Theme.textTertiary)
                    .help("Changing it needs the database to itself").accessibilityLabel("Needs the database to itself")
            }
            if let reason = value.unavailableReason {
                Text(reason).font(.db(11)).foregroundStyle(Theme.textTertiary).lineLimit(1).help(reason)
            }
            Spacer(minLength: 0)
        }
        .disabled(value.unavailableReason != nil || readOnly)
    }

    // MARK: Files

    @ViewBuilder private var files: some View {
        if let reason = model.fileUnavailableReason {
            SQLServerUnavailableView(symbol: "internaldrive", title: "Files Are Managed for You", reason: reason)
        } else if let storage = model.storage {
            VStack(spacing: 0) {
                RelationalToolFilterBar {
                    Text("Files").font(.db(12, .semibold))
                    Spacer()
                    BarButton(title: "Add File…", symbol: "plus", help: "Add a data or log file", isDisabled: readOnly) { model.editFile(nil) }
                    BarButton(title: "Edit…", symbol: "pencil", help: "Change the selected file’s size, growth or name",
                              isDisabled: model.selectedFileItem == nil || readOnly) { model.editFile(model.selectedFileItem) }
                    BarButton(title: "Remove…", symbol: "trash", help: "Remove the selected file", isDisabled: model.selectedFileItem == nil || readOnly) {
                        if let file = model.selectedFileItem { model.removeFile(file) }
                    }
                }
                Divider()
                Table(storage.files.sorted(using: model.fileOrder), selection: $model.selectedFile, sortOrder: $model.fileOrder) {
                    TableColumn("File", value: \.logicalName) { file in Text(file.logicalName).font(.db(12, .medium)) }.width(min: 90, ideal: 130)
                    TableColumn("Kind", value: \.kindText) { file in Text(file.isLog ? "Log" : "Data").foregroundStyle(Theme.textSecondary) }.width(min: 35, ideal: 50)
                    TableColumn("Filegroup", value: \.filegroupText) { file in Text(file.filegroup ?? "").foregroundStyle(Theme.textSecondary) }.width(min: 60, ideal: 90)
                    TableColumn("Size", value: \.sizeMB) { file in Text(SQLServerAdminText.megabytes(file.sizeMB)).monospacedDigit() }.width(min: 50, ideal: 80)
                    TableColumn("Used", value: \.usedOrNone) { file in Text(file.usedMB.map(SQLServerAdminText.megabytes) ?? "").monospacedDigit().foregroundStyle(Theme.textSecondary) }
                        .width(min: 50, ideal: 80)
                    TableColumn("Grows By", value: \.growth.shownText) { file in Text(file.growth.shownText).foregroundStyle(Theme.textSecondary) }.width(min: 60, ideal: 90)
                    TableColumn("Up To", value: \.maxSize.shownText) { file in Text(file.maxSize.shownText).foregroundStyle(Theme.textSecondary) }.width(min: 60, ideal: 90)
                    TableColumn("Path", value: \.path) { file in
                        Text(file.path).font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle).help(file.path)
                    }
                }
                .font(.db(12))
                .contextMenu(forSelectionType: Int.self) { ids in
                    if let file = storage.files.first(where: { ids.contains($0.fileID) }) {
                        Button("Edit…") { model.editFile(file) }.disabled(readOnly)
                        Button("Remove…") { model.removeFile(file) }.disabled(readOnly)
                    }
                }
                Divider()
                RelationalToolFilterBar {
                    Text("Filegroups").font(.db(12, .semibold))
                    Spacer()
                    BarButton(title: "Add Filegroup…", symbol: "plus", help: "Add a filegroup", isDisabled: readOnly) { model.addFilegroup() }
                }
                Divider()
                Table(storage.filegroups.sorted(using: model.filegroupOrder), selection: $model.selectedFilegroup, sortOrder: $model.filegroupOrder) {
                    TableColumn("Filegroup", value: \.name) { group in
                        HStack(spacing: 5) {
                            Text(group.name).font(.db(12, .medium))
                            if group.isDefault { RelationalBadge(text: "Default") }
                            if group.isReadOnly { RelationalBadge(text: "Read-only", color: Theme.warning) }
                        }
                    }
                    .width(min: 120, ideal: 180)
                    TableColumn("Holds", value: \.kind.shownText) { group in Text(group.kind.shownText).foregroundStyle(Theme.textSecondary) }.width(min: 80, ideal: 140)
                    TableColumn("Files", value: \.fileCount) { group in Text(String(group.fileCount)).monospacedDigit() }.width(min: 40, ideal: 50)
                    TableColumn("Growth", value: \.growthText) { group in
                        Text(group.growthText).foregroundStyle(Theme.textSecondary)
                    }
                }
                .font(.db(12))
                .frame(maxHeight: 180)
                .contextMenu(forSelectionType: Int.self) { ids in
                    if let group = storage.filegroups.first(where: { ids.contains($0.filegroupID) }) {
                        Button("Make Default") { model.modifyFilegroup(group, .makeDefault, title: "Make “\(group.name)” the default filegroup?") }
                            .disabled(group.isDefault || readOnly)
                        Button(group.isReadOnly ? "Make Writable" : "Make Read-Only") {
                            model.modifyFilegroup(group, group.isReadOnly ? .readWrite : .readOnly,
                                                  title: group.isReadOnly ? "Make “\(group.name)” writable?" : "Make “\(group.name)” read-only?")
                        }
                        .disabled(readOnly)
                        Button(group.autogrowsAllFiles ? "Grow Each File on Its Own" : "Grow All Files Together") {
                            model.modifyFilegroup(group, group.autogrowsAllFiles ? .autogrowSingleFile : .autogrowAllFiles, title: "Change how “\(group.name)” grows?")
                        }
                        .disabled(readOnly)
                        Button("Rename…") { model.renameFilegroup(group) }.disabled(readOnly)
                        Divider()
                        Button("Remove…") { model.removeFilegroup(group) }.disabled(group.isDefault || readOnly)
                    }
                }
            }
        } else {
            ProgressView("Reading the files…").controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: Change tracking

    @ViewBuilder private var changeTracking: some View {
        if model.changeTracking != nil {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    SQLServerSection(title: "Change Tracking", subtitle: "which rows changed, for syncing") {
                        Toggle("Track changes in \(model.database)", isOn: $model.editedTracking.isEnabled).toggleStyle(.checkbox)
                        SQLServerFormRow(label: "Keep changes for") {
                            TextField("2", value: $model.editedTracking.retention, format: .number).textFieldStyle(.roundedBorder).frame(width: 70)
                            Picker("Unit", selection: $model.editedTracking.retentionUnit) {
                                Text("Days").tag(SQLServerChangeTracking.RetentionUnit.days)
                                Text("Hours").tag(SQLServerChangeTracking.RetentionUnit.hours)
                                Text("Minutes").tag(SQLServerChangeTracking.RetentionUnit.minutes)
                            }
                            .labelsHidden().fixedSize()
                        }
                        .disabled(!model.editedTracking.isEnabled)
                        Toggle("Clean up older changes by itself", isOn: $model.editedTracking.autoCleanup).toggleStyle(.checkbox)
                            .disabled(!model.editedTracking.isEnabled)
                    }
                    .disabled(readOnly)
                    if !model.trackingChange.isEmpty {
                        SQLServerScriptPreview(changes: [model.trackingChange], connection: model.connection)
                        HStack {
                            Spacer()
                            Button("Revert") { if let tracking = model.changeTracking { model.editedTracking = tracking } }
                            Button("Apply…") { model.applyTracking() }.disabled(readOnly)
                        }
                    }
                }
                .padding(12)
            }
            .background(Theme.canvas)
        } else {
            ProgressView("Reading change tracking…").controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: Scoped configurations

    private var configurations: some View {
        Table(model.configurations.sorted(using: model.configurationOrder), selection: $model.selectedConfiguration, sortOrder: $model.configurationOrder) {
            TableColumn("Configuration", value: \.name) { configuration in Text(configuration.name).font(.code(11.5, .medium)) }
                .width(min: 180, ideal: 300)
            TableColumn("Value", value: \.valueText) { configuration in
                Text(configuration.value ?? "").font(.code(11.5)).foregroundStyle(configuration.isDefault == false ? Theme.accent : Theme.textPrimary)
            }
            .width(min: 60, ideal: 120)
            TableColumn("For Secondaries", value: \.secondaryText) { configuration in
                Text(configuration.valueForSecondary ?? "").font(.code(11.5)).foregroundStyle(Theme.textSecondary)
            }
            .width(min: 60, ideal: 120)
            TableColumn("") { configuration in
                Text(configuration.isDefault == false ? "Changed" : "").foregroundStyle(Theme.textTertiary)
            }
        }
        .font(.db(12))
        .contextMenu(forSelectionType: Int.self) { ids in
            if let configuration = model.configurations.first(where: { ids.contains($0.configurationID) }) {
                Button("Change…") { model.editConfiguration(configuration) }.disabled(readOnly)
            }
        } primaryAction: { ids in
            if let configuration = model.configurations.first(where: { ids.contains($0.configurationID) }), !readOnly { model.editConfiguration(configuration) }
        }
        .overlay {
            if model.configurations.isEmpty { ProgressView("Reading the scoped configurations…").controlSize(.small) }
        }
    }
}

// MARK: Sheets

/// Add File… and a file's Edit…: its name, size, growth and largest size (a new one's filegroup and path too).
struct SQLServerFileSheet: View {
    enum Growth: String, CaseIterable, Identifiable {
        case megabytes = "By megabytes"
        case percent = "By percent"
        case none = "Doesn’t grow"
        var id: Self { self }
    }

    let model: SQLServerDatabasePropertiesModel
    let existing: SQLServerFileProperties?
    let close: () -> Void
    let onDone: () -> Void
    @State private var name = ""
    @State private var isLog = false
    @State private var filegroup = "PRIMARY"
    @State private var path = ""
    @State private var size = "8"
    @State private var growth: Growth = .megabytes
    @State private var growthAmount = "64"
    @State private var unlimited = true
    @State private var maxSize = "10240"
    @State private var started = false

    var body: some View {
        SQLServerFormSheet(title: existing.map { "File “\($0.logicalName)” of \(model.database)" } ?? "Add a File to \(model.database)",
                           actionTitle: existing == nil ? "Add File" : "Apply", connection: model.connection, changes: changes, problems: problems,
                           window: model.hostWindow, close: close, onDone: { _ in onDone() }) {
            SQLServerFormRow(label: "Logical name") { TextField("Name", text: $name).textFieldStyle(.roundedBorder) }
            if existing == nil {
                SQLServerFormRow(label: "Kind") {
                    Picker("Kind", selection: $isLog) { Text("Data").tag(false); Text("Log").tag(true) }.labelsHidden().pickerStyle(.segmented).fixedSize()
                }
                if !isLog {
                    SQLServerFormRow(label: "Filegroup") {
                        Picker("Filegroup", selection: $filegroup) {
                            ForEach(model.storage?.filegroups.filter { $0.kind == .rows }.map(\.name) ?? ["PRIMARY"], id: \.self) { Text($0).tag($0) }
                        }
                        .labelsHidden().fixedSize()
                    }
                }
                if model.server?.isManagedInstance != true {
                    SQLServerFormRow(label: "Path on the server") {
                        TextField("/var/opt/mssql/data/\(name.isEmpty ? "file" : name).\(isLog ? "ldf" : "ndf")", text: $path)
                            .textFieldStyle(.roundedBorder).font(.code(12))
                    }
                }
            }
            SQLServerFormRow(label: "Size") {
                TextField("8", text: $size).textFieldStyle(.roundedBorder).frame(width: 90)
                Text("MB").foregroundStyle(Theme.textSecondary)
            }
            SQLServerFormRow(label: "Grows") {
                Picker("Grows", selection: $growth) { ForEach(Growth.allCases) { Text($0.rawValue).tag($0) } }.labelsHidden().fixedSize()
                if growth != .none {
                    TextField("64", text: $growthAmount).textFieldStyle(.roundedBorder).frame(width: 70)
                    Text(growth == .percent ? "%" : "MB").foregroundStyle(Theme.textSecondary)
                }
            }
            SQLServerFormRow(label: "Up to") {
                Toggle("Unlimited", isOn: $unlimited).toggleStyle(.checkbox)
                if !unlimited {
                    TextField("10240", text: $maxSize).textFieldStyle(.roundedBorder).frame(width: 90)
                    Text("MB").foregroundStyle(Theme.textSecondary)
                }
            }
        }
        .onAppear(perform: start)
    }

    private func start() {
        guard !started else { return }
        started = true
        guard let existing else { return }
        name = existing.logicalName
        isLog = existing.isLog
        filegroup = existing.filegroup ?? "PRIMARY"
        size = SQLServerAdminText.number(existing.sizeMB).replacingOccurrences(of: ",", with: "")
        switch existing.growth {
        case .none: growth = .none
        case .megabytes(let value):
            growth = .megabytes
            growthAmount = SQLServerAdminText.number(value).replacingOccurrences(of: ",", with: "")
        case .percent(let value):
            growth = .percent
            growthAmount = String(value)
        }
        switch existing.maxSize {
        case .unlimited: unlimited = true
        case .megabytes(let value):
            unlimited = false
            maxSize = SQLServerAdminText.number(value).replacingOccurrences(of: ",", with: "")
        }
    }

    private var growthValue: SQLServerFileGrowth {
        switch growth {
        case .none: .none
        case .megabytes: .megabytes(Double(growthAmount) ?? 64)
        case .percent: .percent(Int(growthAmount) ?? 10)
        }
    }

    private var maxValue: SQLServerFileMaxSize { unlimited ? .unlimited : .megabytes(Double(maxSize) ?? 10_240) }

    private var problems: [String] {
        var list: [String] = []
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { list.append("Enter the file’s logical name.") }
        if Double(size) == nil { list.append("Enter the size in megabytes.") }
        if growth != .none, Double(growthAmount) == nil { list.append("Enter how much it grows by.") }
        if !unlimited, Double(maxSize) == nil { list.append("Enter its largest size in megabytes.") }
        if let existing, let server = model.server {
            list += SQLServerDatabaseSettings.fileProblems(existing, sizeMB: Double(size), newName: trimmed == existing.logicalName ? nil : trimmed, server: server)
        } else if !trimmed.isEmpty {
            list += SQLServerDatabaseSettings.newFileProblems(logicalName: trimmed, path: path.trimmingCharacters(in: .whitespaces).isEmpty ? nil : path)
        }
        return list
    }

    private var changes: [SQLServerAdminChange] {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let sizeMB = Double(size), let server = model.server else { return [] }
        if let existing {
            return [SQLServerDatabaseSettings.modifyFile(existing, in: model.database, sizeMB: sizeMB == existing.sizeMB ? nil : sizeMB,
                                                         growth: growthValue == existing.growth ? nil : growthValue,
                                                         maxSize: maxValue == existing.maxSize ? nil : maxValue,
                                                         newName: trimmed == existing.logicalName ? nil : trimmed)]
        }
        let draft = SQLServerFileDraft(logicalName: trimmed, path: path.trimmingCharacters(in: .whitespaces).isEmpty ? nil : path, sizeMB: sizeMB,
                                       growth: growthValue, maxSize: maxValue, filegroup: isLog ? nil : filegroup, isLog: isLog)
        return [SQLServerDatabaseSettings.addFile(draft, to: model.database, server: server)]
    }
}

/// A scoped configuration's Change…: its value, for the primary or the secondaries.
struct SQLServerScopedConfigurationSheet: View {
    let model: SQLServerDatabasePropertiesModel
    let configuration: SQLServerScopedConfiguration
    let close: () -> Void
    let onDone: () -> Void
    @State private var value = ""
    @State private var forSecondary = false
    @State private var started = false

    var body: some View {
        SQLServerFormSheet(title: "\(configuration.name) in \(model.database)", actionTitle: "Apply", connection: model.connection, changes: changes,
                           problems: problems, window: model.hostWindow, close: close, onDone: { _ in onDone() }) {
            SQLServerFormRow(label: "Value") {
                TextField("ON, OFF, PRIMARY or a number", text: $value).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 220)
            }
            SQLServerFormRow(label: "") {
                Toggle("For readable secondaries", isOn: $forSecondary).toggleStyle(.checkbox)
            }
        }
        .onAppear {
            guard !started else { return }
            started = true
            value = configuration.value ?? ""
        }
    }

    private var problems: [String] {
        SQLServerDatabaseSettings.scopedConfigurationProblem(name: configuration.name, value: value.trimmingCharacters(in: .whitespaces)).map { [$0] } ?? []
    }

    private var changes: [SQLServerAdminChange] {
        guard problems.isEmpty else { return [] }
        return [SQLServerDatabaseSettings.setScopedConfiguration(named: configuration.name, to: value.trimmingCharacters(in: .whitespaces),
                                                                 forSecondary: forSecondary, in: model.database)]
    }
}

// MARK: What the columns sort by

/// What the lists' columns show, which a click on their header sorts by.
fileprivate extension SQLServerFileProperties {
    var kindText: String { isLog ? "Log" : "Data" }
    var filegroupText: String { filegroup ?? "" }
    /// The space used; a file that doesn't say goes first.
    var usedOrNone: Double { usedMB ?? -1 }
}

fileprivate extension SQLServerFileGrowth {
    var shownText: String {
        switch self {
        case .none: "Doesn’t grow"
        case .megabytes(let value): SQLServerAdminText.megabytes(value)
        case .percent(let value): "\(value)%"
        }
    }
}

fileprivate extension SQLServerFileMaxSize {
    var shownText: String {
        switch self {
        case .unlimited: "Unlimited"
        case .megabytes(let value): SQLServerAdminText.megabytes(value)
        }
    }
}

fileprivate extension SQLServerFilegroupProperties {
    var growthText: String { autogrowsAllFiles ? "All files together" : "Each file on its own" }
}

fileprivate extension SQLServerFilegroupProperties.Kind {
    var shownText: String {
        switch self {
        case .rows: "Rows"
        case .fileStream: "FILESTREAM data"
        case .memoryOptimized: "Memory-optimized data"
        }
    }
}

fileprivate extension SQLServerScopedConfiguration {
    var valueText: String { value ?? "" }
    var secondaryText: String { valueForSecondary ?? "" }
}
