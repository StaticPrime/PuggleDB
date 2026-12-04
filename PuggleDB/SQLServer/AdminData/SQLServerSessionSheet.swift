import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// An Extended Events session's sheet (New Session… or Edit Session…): its name and a template to start from (General);
/// the events it collects, from the server's event library, each with the global fields it adds, a filter and the fields
/// it sets (Events); where it keeps them (Data Storage); and its options (Advanced). The CREATE or ALTER EVENT SESSION
/// statements show under it; a running session is stopped and started again when an option needs it.
@MainActor
@Observable
final class SQLServerSessionSheetModel {
    enum Page: String, CaseIterable, Identifiable {
        case general = "General"
        case events = "Events"
        case storage = "Data Storage"
        case advanced = "Advanced"
        var id: Self { self }
    }

    /// The sheet being shown, for the self-tests.
    static weak var shown: SQLServerSessionSheetModel?

    let connection: RelationalOpenConnection
    let scope: SQLServerXEScope
    /// The database whose session this is (Azure SQL Database), where the sheet reads the event library and makes or
    /// changes the session; nil for the server's sessions.
    let database: String?
    /// The session as it is on the server; nil for a new one.
    let old: SQLServerXESessionDefinition?
    let wasRunning: Bool
    var definition: SQLServerXESessionDefinition
    var page: Page = .general
    /// The template a new session starts from.
    var template: SQLServerXETemplate? {
        didSet { applyTemplate() }
    }
    /// A new session starts once it's made.
    var startsNow = true
    /// A new session's events show in a live data tab once it's made.
    var watchesNow = false
    private(set) var library: SQLServerXELibrary?
    private(set) var libraryProblem: String?
    var librarySearch = ""
    var selectedLibraryEvent: String?
    var selectedEventID: String?
    /// The editable filters of the session's events, by event.
    var predicates: [String: SQLServerXEPredicateDraft] = [:]
    private(set) var eventColumns: [String: [SQLServerXEColumn]] = [:]
    var selectedTarget: Int?
    private(set) var isSaving = false
    private(set) var failure: String?
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored private let onSaved: (String, Bool) -> Void
    @ObservationIgnored var close: () -> Void = {}

    init(connection: RelationalOpenConnection, scope: SQLServerXEScope, database: String? = nil, old: SQLServerXESessionDefinition?, isRunning: Bool,
         onSaved: @escaping (String, Bool) -> Void) {
        self.connection = connection
        self.scope = scope
        self.database = scope == .database ? database : nil
        self.old = old
        wasRunning = isRunning
        self.onSaved = onSaved
        definition = old ?? SQLServerXESessionDefinition(name: "", scope: scope, options: SQLServerXESessionOptions(maxDispatchLatencySeconds: 5))
        for event in definition.events { predicates[event.id] = SQLServerXEPredicateDraft(event.predicate) }
        selectedEventID = definition.events.first?.id
    }

    @discardableResult
    static func present(connection: RelationalOpenConnection, scope: SQLServerXEScope, database: String? = nil, old: SQLServerXESessionDefinition?,
                        isRunning: Bool, over window: NSWindow?, onSaved: @escaping (String, Bool) -> Void) -> SQLServerSessionSheetModel {
        let model = SQLServerSessionSheetModel(connection: connection, scope: scope, database: database, old: old, isRunning: isRunning, onSaved: onSaved)
        shown = model
        RelationalSheet.present(old == nil ? "New Event Session" : "Event Session", over: window, resizable: true) { closer in
            model.close = { [weak model] in
                closer.close()
                if SQLServerSessionSheetModel.shown === model { SQLServerSessionSheetModel.shown = nil }
            }
            DispatchQueue.main.async { model.window = closer.window }
            return SQLServerSessionSheet(model: model)
        }
        Task { await model.loadLibrary() }
        return model
    }

    var isNew: Bool { old == nil }
    var server: SQLServerServerInfo? { connection.sqlServerInfo }

    /// Reads the event library.
    func loadLibrary() async {
        guard let session = connection.sqlServerSession else { return }
        do {
            library = try await SQLServerXESessions.library(database: database, session: session)
            libraryProblem = nil
        } catch {
            if connection.noteFailure(error) { return }
            libraryProblem = SQLServerDataText.message(error)
        }
        if let id = selectedEventID { await loadColumns(of: id) }
    }

    /// Starts the session over from a template, keeping its name.
    private func applyTemplate() {
        guard isNew, let template else { return }
        let name = definition.name.isEmpty ? "puggledb_" + template.rawValue.lowercased() : definition.name
        let folder = scope == .database || server?.engineEdition.isCloud == true ? "" : (connection.adminData.folders?.errorLog ?? connection.adminData.folders?.log ?? "")
        definition = template.definition(name: name, scope: scope, fileFolder: folder)
        predicates = [:]
        for event in definition.events { predicates[event.id] = SQLServerXEPredicateDraft(event.predicate) }
        selectedEventID = definition.events.first?.id
        selectedTarget = definition.targets.isEmpty ? nil : 0
    }

    // MARK: What it runs

    var statements: [String] {
        if let old { return SQLServerXESessions.alterSQL(from: old, to: definition, isRunning: wasRunning) }
        return [SQLServerXESessions.createSQL(definition)] + (startsNow ? [SQLServerXESessions.stateSQL(definition.name, scope: scope, start: true)] : [])
    }

    var sql: String {
        let list = statements
        return list.isEmpty ? "-- Nothing has changed." : list.joined(separator: "\n")
    }

    var problems: [String] {
        guard let server else { return ["The connection isn’t connected."] }
        return definition.problems(server: server)
    }

    /// Makes or changes the session, then tells the tab (and whether to watch it).
    func save() async {
        guard problems.isEmpty, !statements.isEmpty, !isSaving, let session = connection.sqlServerSession else { return }
        if connection.isProduction, let controller = connection.dataWindowController {
            guard await controller.confirm(.edit, on: connection, title: (isNew ? "Make" : "Change") + " the session “\(definition.name)”?",
                                           message: "This connection is a production server.", action: isNew ? "Make Session" : "Save") else { return }
        }
        isSaving = true
        failure = nil
        defer { isSaving = false }
        do {
            if let old {
                try await SQLServerXESessions.save(definition, over: old, isRunning: wasRunning, database: database, session: session)
            } else {
                try await SQLServerXESessions.create(definition, starting: startsNow, database: database, session: session)
            }
            close()
            onSaved(definition.name, isNew && startsNow && watchesNow)
        } catch {
            if connection.noteFailure(error) { return }
            failure = SQLServerDataText.message(error)
        }
    }

    // MARK: Events

    var shownLibraryEvents: [SQLServerXEEventInfo] {
        let events = library?.events ?? []
        let text = librarySearch.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return events }
        return events.filter { $0.name.localizedCaseInsensitiveContains(text) || ($0.category ?? "").localizedCaseInsensitiveContains(text) }
    }

    /// The global fields most sessions want, added with a new event.
    static let usualActions = ["sqlserver.client_app_name", "sqlserver.client_hostname", "sqlserver.database_name", "sqlserver.username",
                               "sqlserver.session_id", "package0.event_sequence"]

    /// More global fields the sheet offers beside the usual ones.
    static let moreActions = ["sqlserver.sql_text", "sqlserver.query_hash", "sqlserver.plan_handle", "sqlserver.server_principal_name",
                              "sqlserver.nt_username", "sqlserver.client_pid"]

    /// Adds an event from the library, with the usual global fields.
    func addEvent(_ id: String) {
        guard let info = library?.events.first(where: { $0.id == id }), !definition.events.contains(where: { $0.id == info.id }) else { return }
        let available = Set((library?.actions ?? []).map(\.id))
        let actions = Self.usualActions.filter { available.isEmpty || available.contains($0) }
        definition.events.append(SQLServerXEEventSpec(package: info.package, name: info.name, actions: actions))
        predicates[info.id] = SQLServerXEPredicateDraft(nil)
        selectedEventID = info.id
        Task { await loadColumns(of: info.id) }
    }

    func removeEvent() {
        guard let id = selectedEventID else { return }
        definition.events.removeAll { $0.id == id }
        predicates[id] = nil
        selectedEventID = definition.events.first?.id
    }

    var selectedEvent: SQLServerXEEventSpec? { definition.events.first { $0.id == selectedEventID } }

    func updateSelectedEvent(_ change: (inout SQLServerXEEventSpec) -> Void) {
        guard let index = definition.events.firstIndex(where: { $0.id == selectedEventID }) else { return }
        change(&definition.events[index])
    }

    /// Reads an event's fields (what it carries and what a session may set).
    func loadColumns(of id: String) async {
        guard eventColumns[id] == nil, let session = connection.sqlServerSession else { return }
        let parts = id.split(separator: ".", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        let info = library?.events.first { $0.id == id } ?? SQLServerXEEventInfo(package: parts[0], name: parts[1])
        eventColumns[id] = (try? await SQLServerXESessions.columns(of: info, database: database, session: session)) ?? []
    }

    /// The selected event's filter changed: it's written into the definition.
    func setPredicate(_ draft: SQLServerXEPredicateDraft) {
        guard let id = selectedEventID else { return }
        predicates[id] = draft
        updateSelectedEvent { $0.predicate = draft.predicate }
    }

    /// Global fields and predicate sources, for a filter's field menu: the event's own fields first.
    var fieldChoices: [String] {
        let own = (eventColumns[selectedEventID ?? ""] ?? []).filter { $0.kind == .data }.map(\.name)
        let sources = (library?.predicateSources ?? []).map(\.id)
        return own + sources
    }

    // MARK: Targets

    /// Adds a target of a kind (once each).
    func addTarget(_ name: String) {
        guard !definition.targets.contains(where: { $0.name == name }) else { return }
        let target: SQLServerXETarget
        switch name {
        case "event_file":
            let fileName = SQLServerServerPath.safeFileName(definition.name.isEmpty ? "session" : definition.name) + ".xel"
            if scope == .database || server?.engineEdition.isCloud == true {
                target = .eventFile(path: "https://account.blob.core.windows.net/container/" + fileName, maxFileSizeMB: 100, maxRolloverFiles: 5)
            } else {
                let folder = connection.adminData.folders?.errorLog ?? connection.adminData.folders?.log ?? "/var/opt/mssql/log"
                target = .eventFile(path: SQLServerServerPath.join(folder, fileName, style: connection.adminData.folders?.style ?? .posix), maxFileSizeMB: 100,
                                    maxRolloverFiles: 5)
            }
        case "histogram":
            target = .histogram(source: "sqlserver.database_name", sourceIsAction: true, filteringEvent: definition.events.first?.id, slots: 256)
        case "event_counter":
            target = .eventCounter
        default:
            target = .ringBuffer(maxMemoryKB: 4096, maxEvents: 5000)
        }
        definition.targets.append(target)
        selectedTarget = definition.targets.count - 1
    }

    func removeTarget() {
        guard let index = selectedTarget, definition.targets.indices.contains(index) else { return }
        definition.targets.remove(at: index)
        selectedTarget = definition.targets.isEmpty ? nil : 0
    }

    /// Chooses an event file's path on the server, in the folder browser.
    func chooseEventFile(at index: Int) {
        guard definition.targets.indices.contains(index), case .eventFile(let path, let size, let files) = definition.targets[index] else { return }
        SQLServerFolderBrowserModel.present(connection: connection, purpose: .events, mode: .save(suggestedName: SQLServerServerPath.lastComponent(path)),
                                            title: "Event File", startingAt: path, over: window) { [weak self] paths in
            guard let self, let chosen = paths.first, definition.targets.indices.contains(index) else { return }
            definition.targets[index] = .eventFile(path: chosen, maxFileSizeMB: size, maxRolloverFiles: files)
        }
    }

    var targetRows: [SQLServerSessionTargetRow] {
        definition.targets.enumerated().map { SQLServerSessionTargetRow(id: $0.offset, target: $0.element) }
    }
}

/// A target in the session sheet's list, by its place.
struct SQLServerSessionTargetRow: Identifiable {
    let id: Int
    let target: SQLServerXETarget
}

/// An event's filter as the sheet edits it: conditions all (or any) of which must hold, or, for a filter read from the
/// server, its T-SQL as it is.
struct SQLServerXEPredicateDraft: Equatable {
    /// How a condition compares.
    enum Test: Hashable {
        case compare(SQLServerXEPredicate.Comparison)
        /// Text that holds the value, without regard to case (`like_i_sql_unicode_string`).
        case contains
    }

    struct Condition: Identifiable, Equatable {
        let id = UUID()
        var field: String
        var test: Test
        var value: String
    }

    var matchesAll = true
    var conditions: [Condition] = []
    /// A filter kept as the server wrote it.
    var raw: String?

    init(_ predicate: SQLServerXEPredicate?) {
        guard let predicate else { return }
        switch predicate {
        case .raw(let text): raw = text
        case .and(let parts), .or(let parts):
            if case .or = predicate { matchesAll = false }
            let read = parts.compactMap(Self.condition)
            if read.count == parts.count { conditions = read } else { raw = predicate.sql }
        default:
            if let condition = Self.condition(predicate) { conditions = [condition] } else { raw = predicate.sql }
        }
    }

    private static func condition(_ predicate: SQLServerXEPredicate) -> Condition? {
        switch predicate {
        case .compare(let field, let comparison, let value):
            return Condition(field: field, test: .compare(comparison), value: text(value))
        case .function(let name, let field, let value) where name.hasSuffix("like_i_sql_unicode_string"):
            var pattern = text(value).unicodeScalars
            if pattern.first == "%" { pattern.removeFirst() }
            if pattern.last == "%" { pattern.removeLast() }
            return Condition(field: field, test: .contains, value: String(pattern))
        default:
            return nil
        }
    }

    private static func text(_ value: SQLServerXEPredicate.Value) -> String {
        switch value {
        case .number(let text), .text(let text): text
        case .bool(let flag): flag ? "true" : "false"
        }
    }

    /// The filter as the definition keeps it; nil without conditions.
    var predicate: SQLServerXEPredicate? {
        if let raw { return raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : .raw(raw) }
        let parts: [SQLServerXEPredicate] = conditions.compactMap { condition in
            let field = condition.field.trimmingCharacters(in: .whitespaces)
            guard !field.isEmpty else { return nil }
            switch condition.test {
            case .contains:
                return .function("sqlserver.like_i_sql_unicode_string", field: field, .text("%" + condition.value + "%"))
            case .compare(let comparison):
                return .compare(field: field, comparison, Self.value(condition.value))
            }
        }
        guard !parts.isEmpty else { return nil }
        if parts.count == 1 { return parts[0] }
        return matchesAll ? .and(parts) : .or(parts)
    }

    /// A value typed: a number, true or false, else text.
    static func value(_ text: String) -> SQLServerXEPredicate.Value {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.lowercased() == "true" { return .bool(true) }
        if trimmed.lowercased() == "false" { return .bool(false) }
        if !trimmed.isEmpty, Int64(trimmed) != nil { return .number(trimmed) }
        return .text(text)
    }
}

// MARK: The sheet

struct SQLServerSessionSheet: View {
    @Bindable var model: SQLServerSessionSheetModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(model.isNew ? "New Event Session" : "“\(model.old?.name ?? "")”").font(.db(15, .bold))
                Text(model.scope == .database ? "A session of the database, on Azure SQL Database." : "A session of the server, “\(model.connection.name)”.")
                    .font(.db(12)).foregroundStyle(Theme.textSecondary)
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 10)
            Picker("Page", selection: $model.page) {
                ForEach(SQLServerSessionSheetModel.Page.allCases) { page in Text(page.rawValue).tag(page) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 18)
            .padding(.bottom, 10)
            Divider()
            Group {
                switch model.page {
                case .general: general
                case .events: SQLServerSessionEventsPage(model: model)
                case .storage: SQLServerSessionStoragePage(model: model)
                case .advanced: advanced
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .disabled(model.isSaving)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                SQLServerDataSQLBox(sql: model.sql, syntax: model.connection.dataSyntax,
                                    note: model.wasRunning && model.statements.contains { $0.contains("STATE = STOP") }
                                        ? "The session runs: it’s stopped for the change and started again after, as the server needs." : nil,
                                    width: 784, maximumHeight: 150)
                SQLServerDataProblems(problems: model.problems)
                if let failure = model.failure { SQLServerDataFailure(text: failure) }
            }
            .padding(18)
            Divider()
            HStack {
                if model.isNew {
                    Toggle("Start it once it’s made", isOn: $model.startsNow).toggleStyle(.checkbox)
                    Toggle("Watch its events live", isOn: $model.watchesNow).toggleStyle(.checkbox).disabled(!model.startsNow)
                }
                Spacer()
                if model.isSaving { ProgressView().controlSize(.small) }
                Button("Cancel") { model.close() }.keyboardShortcut(.cancelAction).disabled(model.isSaving)
                Button(model.isNew ? "Make Session" : "Save") { Task { await model.save() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.problems.isEmpty || model.statements.isEmpty || model.isSaving || model.connection.isReadOnly)
            }
            .font(.db(12))
            .padding(14)
        }
        .frame(minWidth: 820, idealWidth: 840, minHeight: 700, idealHeight: 740)
    }

    private var general: some View {
        VStack(alignment: .leading, spacing: 12) {
            FieldRow("Name") { TextField("slow_queries", text: $model.definition.name).textFieldStyle(.roundedBorder).disabled(!model.isNew) }
            if !model.isNew {
                FieldRow("") {
                    Text("A session can’t be renamed: make a new one instead.").font(.db(11)).foregroundStyle(Theme.textTertiary)
                }
            }
            if model.isNew {
                FieldRow("Template") {
                    Picker("Template", selection: $model.template) {
                        Text("None: start empty").tag(SQLServerXETemplate?.none)
                        ForEach(SQLServerXETemplate.allCases, id: \.self) { template in Text(template.title).tag(Optional(template)) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                if let template = model.template {
                    FieldRow("") { Text(template.summary).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true) }
                }
            }
            FieldRow("") {
                Toggle("Start with the server", isOn: $model.definition.options.startsWithServer).toggleStyle(.checkbox)
            }
            FieldRow("") {
                Toggle("Relate events to each other (track causality)", isOn: $model.definition.options.tracksCausality).toggleStyle(.checkbox)
            }
        }
        .font(.db(12))
        .padding(18)
    }

    private var advanced: some View {
        VStack(alignment: .leading, spacing: 12) {
            FieldRow("Event loss", width: 130) {
                Picker("Event loss", selection: $model.definition.options.retention) {
                    Text("Lose single events under load").tag(SQLServerXESessionOptions.Retention.singleEventLoss)
                    Text("Lose whole buffers under load").tag(SQLServerXESessionOptions.Retention.multipleEventLoss)
                    Text("Lose nothing (can slow the server)").tag(SQLServerXESessionOptions.Retention.noEventLoss)
                }
                .labelsHidden()
                .fixedSize()
            }
            FieldRow("Dispatch latency", width: 130) {
                Toggle("Every", isOn: Binding(get: { model.definition.options.maxDispatchLatencySeconds != nil },
                                              set: { model.definition.options.maxDispatchLatencySeconds = $0 ? 30 : nil }))
                    .toggleStyle(.checkbox)
                if model.definition.options.maxDispatchLatencySeconds != nil {
                    TextField("30", value: Binding(get: { model.definition.options.maxDispatchLatencySeconds ?? 30 },
                                                   set: { model.definition.options.maxDispatchLatencySeconds = $0 }), format: .number)
                        .textFieldStyle(.roundedBorder).frame(width: 60).accessibilityLabel("Seconds")
                    Text("seconds")
                } else {
                    Text("only when the buffers fill").foregroundStyle(Theme.textSecondary)
                }
            }
            FieldRow("Memory", width: 130) {
                TextField("4096", value: $model.definition.options.maxMemoryKB, format: .number).textFieldStyle(.roundedBorder).frame(width: 80)
                    .accessibilityLabel("Memory in kilobytes")
                Text("KB for its buffers")
            }
            FieldRow("Largest event", width: 130) {
                TextField("0", value: $model.definition.options.maxEventSizeKB, format: .number).textFieldStyle(.roundedBorder).frame(width: 80)
                    .accessibilityLabel("Largest event in kilobytes")
                Text("KB (0 lets the server decide)")
            }
            FieldRow("Buffers", width: 130) {
                Picker("Buffers", selection: $model.definition.options.partitioning) {
                    Text("Shared").tag(SQLServerXESessionOptions.Partitioning.none)
                    Text("One per NUMA node").tag(SQLServerXESessionOptions.Partitioning.perNode)
                    Text("One per CPU").tag(SQLServerXESessionOptions.Partitioning.perCPU)
                }
                .labelsHidden()
                .fixedSize()
            }
            FieldRow("Stops after", width: 130) {
                Toggle("A time", isOn: Binding(get: { model.definition.options.maxDurationSeconds != nil },
                                               set: { model.definition.options.maxDurationSeconds = $0 ? 3600 : nil }))
                    .toggleStyle(.checkbox)
                if model.definition.options.maxDurationSeconds != nil {
                    TextField("3600", value: Binding(get: { model.definition.options.maxDurationSeconds ?? 3600 },
                                                     set: { model.definition.options.maxDurationSeconds = $0 }), format: .number)
                        .textFieldStyle(.roundedBorder).frame(width: 80).accessibilityLabel("Seconds")
                    Text("seconds (SQL Server 2025, Azure)")
                }
            }
        }
        .font(.db(12))
        .padding(18)
    }
}

/// The events the session collects (from the library on the left), and the selected one's global fields, filter and
/// fields.
private struct SQLServerSessionEventsPage: View {
    @Bindable var model: SQLServerSessionSheetModel

    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 6) {
                RelationalSearchField(text: $model.librarySearch, placeholder: "Search the event library", width: 240)
                List(model.shownLibraryEvents, selection: $model.selectedLibraryEvent) { event in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(event.name).font(.db(12, .medium))
                        Text([event.package, event.category, event.channel].compactMap { $0 }.joined(separator: " · "))
                            .font(.db(10.5)).foregroundStyle(Theme.textSecondary)
                    }
                    .help(event.description)
                    .tag(event.id)
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                .overlay {
                    if model.library == nil {
                        Text(model.libraryProblem ?? "Reading the event library…").font(.db(11.5)).foregroundStyle(Theme.textSecondary).padding()
                    }
                }
                Button("Add Event") { if let id = model.selectedLibraryEvent { model.addEvent(id) } }
                    .disabled(model.selectedLibraryEvent == nil)
            }
            .frame(minWidth: 230, idealWidth: 260, maxWidth: 320)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Collected").font(.db(12, .semibold)).foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Button("Remove") { model.removeEvent() }.disabled(model.selectedEventID == nil)
                }
                Picker("Event", selection: $model.selectedEventID) {
                    ForEach(model.definition.events) { event in Text(event.id).tag(Optional(event.id)) }
                }
                .labelsHidden()
                .fixedSize()
                .onChange(of: model.selectedEventID) { _, id in if let id { Task { await model.loadColumns(of: id) } } }
                if let event = model.selectedEvent {
                    SQLServerSessionEventEditor(model: model, event: event).id(event.id)
                } else {
                    EmptyStateView(symbol: "list.bullet.rectangle", title: "No Events Yet", message: "Add the events to collect from the library.")
                }
            }
            .frame(minWidth: 460)
            .padding(.leading, 10)
        }
        .font(.db(12))
        .padding(12)
    }
}

/// One event's global fields, filter and fields.
private struct SQLServerSessionEventEditor: View {
    let model: SQLServerSessionSheetModel
    let event: SQLServerXEEventSpec

    /// The global fields offered: the event's own, the usual ones, and a few more worth having.
    private var shownActions: [SQLServerXEObject] {
        let library = model.library?.actions ?? []
        let offered = Set(event.actions + SQLServerSessionSheetModel.usualActions + SQLServerSessionSheetModel.moreActions)
        if library.isEmpty {
            return event.actions.map { id in
                let parts = id.split(separator: ".", maxSplits: 1).map(String.init)
                return SQLServerXEObject(package: parts.first ?? "", name: parts.last ?? id)
            }
        }
        return library.filter { offered.contains($0.id) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                SQLServerDataSection("Global Fields Added") {
                    LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], alignment: .leading, spacing: 3) {
                        ForEach(shownActions) { action in
                            Toggle(action.name, isOn: Binding(get: { (model.selectedEvent ?? event).actions.contains(action.id) }, set: { on in
                                model.updateSelectedEvent { spec in
                                    if on { if !spec.actions.contains(action.id) { spec.actions.append(action.id) } } else { spec.actions.removeAll { $0 == action.id } }
                                }
                            }))
                            .toggleStyle(.checkbox)
                            .help(action.description)
                        }
                    }
                }
                SQLServerXEPredicateEditor(model: model, draft: model.predicates[event.id] ?? SQLServerXEPredicateDraft(event.predicate))
                let settable = (model.eventColumns[event.id] ?? []).filter { $0.kind == .customizable }
                if !settable.isEmpty {
                    SQLServerDataSection("Fields It Collects When Asked") {
                        ForEach(settable) { column in
                            Toggle(column.name, isOn: Binding(get: { ((model.selectedEvent ?? event).fields[column.name] ?? column.defaultValue ?? "0") != "0" }, set: { on in
                                model.updateSelectedEvent { $0.fields[column.name] = on ? "1" : "0" }
                            }))
                            .toggleStyle(.checkbox)
                            .help(column.description)
                        }
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }
}

/// An event's filter: conditions (all or any), or its T-SQL as the server keeps it.
private struct SQLServerXEPredicateEditor: View {
    let model: SQLServerSessionSheetModel
    @State var draft: SQLServerXEPredicateDraft

    var body: some View {
        SQLServerDataSection("Filter") {
            if let raw = draft.raw {
                TextField("Filter, as T-SQL", text: Binding(get: { raw }, set: { draft.raw = $0; model.setPredicate(draft) }), axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .font(.code(11.5))
                    .lineLimit(2...5)
                    .accessibilityLabel("Filter as T-SQL")
                Button("Replace with Conditions") {
                    draft.raw = nil
                    draft.conditions = []
                    model.setPredicate(draft)
                }
            } else {
                if draft.conditions.count > 1 {
                    Picker("Match", selection: Binding(get: { draft.matchesAll }, set: { draft.matchesAll = $0; model.setPredicate(draft) })) {
                        Text("Every condition").tag(true)
                        Text("Any condition").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                ForEach(draft.conditions) { condition in
                    HStack(spacing: 6) {
                        TextField("Field", text: binding(condition.id, \.field)).textFieldStyle(.roundedBorder).font(.code(11.5)).frame(minWidth: 160)
                            .accessibilityLabel("Field")
                        Menu {
                            ForEach(model.fieldChoices, id: \.self) { field in Button(field) { update(condition.id) { $0.field = field } } }
                        } label: {
                            Image(systemName: "chevron.down")
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        .accessibilityLabel("Choose a field")
                        Picker("Test", selection: binding(condition.id, \.test)) {
                            ForEach(SQLServerXEPredicate.Comparison.allCases, id: \.self) { comparison in
                                Text(comparison.rawValue).tag(SQLServerXEPredicateDraft.Test.compare(comparison))
                            }
                            Text("contains").tag(SQLServerXEPredicateDraft.Test.contains)
                        }
                        .labelsHidden()
                        .fixedSize()
                        TextField("Value", text: binding(condition.id, \.value)).textFieldStyle(.roundedBorder).font(.code(11.5)).accessibilityLabel("Value")
                        IconButton(symbol: "minus.circle", help: "Remove the condition", size: 22, iconSize: 12) {
                            draft.conditions.removeAll { $0.id == condition.id }
                            model.setPredicate(draft)
                        }
                    }
                }
                Button("Add Condition") {
                    draft.conditions.append(.init(field: "sqlserver.database_name", test: .compare(.equal), value: ""))
                    model.setPredicate(draft)
                }
                Text("Durations are in microseconds; text that holds a value is matched without regard to case.")
                    .font(.db(11)).foregroundStyle(Theme.textTertiary)
            }
        }
    }

    private func update(_ id: UUID, _ change: (inout SQLServerXEPredicateDraft.Condition) -> Void) {
        guard let index = draft.conditions.firstIndex(where: { $0.id == id }) else { return }
        change(&draft.conditions[index])
        model.setPredicate(draft)
    }

    private func binding<Value>(_ id: UUID, _ keyPath: WritableKeyPath<SQLServerXEPredicateDraft.Condition, Value>) -> Binding<Value> {
        Binding(get: { (draft.conditions.first { $0.id == id } ?? SQLServerXEPredicateDraft.Condition(field: "", test: .compare(.equal), value: ""))[keyPath: keyPath] },
                set: { value in update(id) { $0[keyPath: keyPath] = value } })
    }
}

/// Where the session keeps its events: its targets and their settings.
private struct SQLServerSessionStoragePage: View {
    @Bindable var model: SQLServerSessionSheetModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Table(model.targetRows, selection: $model.selectedTarget) {
                TableColumn("Target") { row in Text(Self.title(row.target.name)) }.width(min: 120, ideal: 160)
                TableColumn("Settings") { row in
                    Text(row.target.fields.sorted { $0.key < $1.key }.map { "\($0.key) = \($0.value)" }.joined(separator: ", "))
                        .font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                }
                .width(min: 200, ideal: 500)
            }
            .font(.db(12))
            .frame(height: 120)
            .overlay {
                if model.definition.targets.isEmpty {
                    Text("Without a target, a session’s events can’t be read back: add a ring buffer (in memory) or event files.")
                        .font(.db(12)).foregroundStyle(Theme.textSecondary).multilineTextAlignment(.center).padding()
                }
            }
            HStack {
                Menu("Add Target") {
                    Button("Ring Buffer (newest events, in memory)") { model.addTarget("ring_buffer") }
                    Button("Event Files (on the server)") { model.addTarget("event_file") }
                    Button("Histogram (counts per value)") { model.addTarget("histogram") }
                    Button("Event Counter (counts per event)") { model.addTarget("event_counter") }
                }
                .fixedSize()
                Button("Remove") { model.removeTarget() }.disabled(model.selectedTarget == nil)
            }
            if let index = model.selectedTarget, model.definition.targets.indices.contains(index) {
                Divider()
                editor(index)
            }
            Spacer()
        }
        .font(.db(12))
        .padding(18)
    }

    @ViewBuilder
    private func editor(_ index: Int) -> some View {
        switch model.definition.targets[index] {
        case .ringBuffer(let memory, let events):
            FieldRow("Memory", width: 110) {
                TextField("4096", value: Binding(get: { memory ?? 4096 }, set: { model.definition.targets[index] = .ringBuffer(maxMemoryKB: $0, maxEvents: events) }),
                          format: .number).textFieldStyle(.roundedBorder).frame(width: 80).accessibilityLabel("Memory in kilobytes")
                Text("KB")
            }
            FieldRow("Events kept", width: 110) {
                TextField("5000", value: Binding(get: { events ?? 5000 }, set: { model.definition.targets[index] = .ringBuffer(maxMemoryKB: memory, maxEvents: $0) }),
                          format: .number).textFieldStyle(.roundedBorder).frame(width: 80).accessibilityLabel("Events kept")
                Text("at most; the oldest go first")
            }
        case .eventFile(let path, let size, let files):
            FieldRow("File", width: 110) {
                TextField("Path on the server", text: Binding(get: { path }, set: { model.definition.targets[index] = .eventFile(path: $0, maxFileSizeMB: size, maxRolloverFiles: files) }))
                    .textFieldStyle(.roundedBorder).font(.code(11.5)).accessibilityLabel("Event file path")
                if model.scope == .server, model.server?.engineEdition.isCloud == false {
                    Button("Choose…") { model.chooseEventFile(at: index) }
                }
            }
            FieldRow("Each file", width: 110) {
                TextField("100", value: Binding(get: { size ?? 1024 }, set: { model.definition.targets[index] = .eventFile(path: path, maxFileSizeMB: $0, maxRolloverFiles: files) }),
                          format: .number).textFieldStyle(.roundedBorder).frame(width: 80).accessibilityLabel("File size in megabytes")
                Text("MB at most, then")
                TextField("5", value: Binding(get: { files ?? 5 }, set: { model.definition.targets[index] = .eventFile(path: path, maxFileSizeMB: size, maxRolloverFiles: $0) }),
                          format: .number).textFieldStyle(.roundedBorder).frame(width: 50).accessibilityLabel("Files kept")
                Text("files kept")
            }
            if model.scope == .database || model.server?.engineEdition.isCloud == true {
                Text("In Azure, event files go to Azure Blob Storage: give the blob’s URL, with a credential for its container on the server.")
                    .font(.db(11)).foregroundStyle(Theme.textTertiary)
            }
        case .histogram(let source, let isAction, let event, let slots):
            FieldRow("Counts", width: 110) {
                TextField("Field or global field", text: Binding(get: { source }, set: {
                    model.definition.targets[index] = .histogram(source: $0, sourceIsAction: isAction, filteringEvent: event, slots: slots)
                }))
                .textFieldStyle(.roundedBorder).font(.code(11.5)).accessibilityLabel("What it counts")
                Toggle("It’s a global field", isOn: Binding(get: { isAction }, set: {
                    model.definition.targets[index] = .histogram(source: source, sourceIsAction: $0, filteringEvent: event, slots: slots)
                }))
                .toggleStyle(.checkbox)
            }
            FieldRow("Of event", width: 110) {
                Picker("Of event", selection: Binding(get: { event }, set: {
                    model.definition.targets[index] = .histogram(source: source, sourceIsAction: isAction, filteringEvent: $0, slots: slots)
                })) {
                    Text("Every event").tag(String?.none)
                    ForEach(model.definition.events) { spec in Text(spec.id).tag(Optional(spec.id)) }
                }
                .labelsHidden()
                .fixedSize()
            }
            FieldRow("Buckets", width: 110) {
                TextField("256", value: Binding(get: { slots ?? 256 }, set: {
                    model.definition.targets[index] = .histogram(source: source, sourceIsAction: isAction, filteringEvent: event, slots: $0)
                }), format: .number).textFieldStyle(.roundedBorder).frame(width: 80).accessibilityLabel("Buckets")
            }
        case .eventCounter:
            Text("It counts how many times each event fires.").foregroundStyle(Theme.textSecondary)
        case .other(let package, let name, _):
            Text("\(package).\(name): kept as it is.").foregroundStyle(Theme.textSecondary)
        }
    }

    static func title(_ name: String) -> String {
        switch name {
        case "ring_buffer": "Ring buffer"
        case "event_file": "Event files"
        case "histogram": "Histogram"
        case "event_counter": "Event counter"
        case "pair_matching": "Pair matching"
        default: name
        }
    }
}
