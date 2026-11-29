import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// The new index's sheet: from existing keys (a prefix's hashes or JSON documents on the left, the schema their values
/// suggest on the right), empty (fields added by hand), or Add Fields… on an existing index (FT.ALTER). The schema is a
/// table with include checkboxes, type badges and an Edit popover per field with every option an index field takes;
/// the index can read several prefixes and have a filter, a language and a default score; Table and Command switch
/// between the fields and the exact command; problems are sentences, checked against the server's search version.
@MainActor
enum RedisSearchWizard {
    enum Mode {
        case fromKeys
        case empty
        case addFields(RedisIndexInfo)
    }

    /// The sheet that's open, for debug runs and the self-test.
    private(set) static weak var shown: RedisSearchWizardModel?

    @discardableResult
    static func show(_ mode: Mode, for search: RedisSearchModel, app: AppModel) -> RedisSearchWizardModel {
        let model = RedisSearchWizardModel(mode: mode, search: search)
        let closer = SheetCloser()
        model.close = { closer.close() }
        let host = NSHostingController(rootView: RedisSearchWizardView(model: model))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = model.title
        sheet.styleMask = [.titled, .closable, .resizable]
        sheet.setContentSize(NSSize(width: model.isFromKeys ? 1000 : 780, height: 640))
        sheet.contentMinSize = NSSize(width: model.isFromKeys ? 860 : 640, height: 520)
        closer.window = sheet
        model.window = sheet
        shown = model
        if let window = search.hostWindow { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
        model.start()
        return model
    }
}

/// The new index's (or the new fields') state.
@Observable
final class RedisSearchWizardModel {
    /// One field of the schema, chosen or not, with the values it was guessed from.
    struct Row: Identifiable, Hashable {
        let id = UUID()
        var field: RedisIndexField
        var samples: [String] = []
        var isIncluded = true
        var note: String?
    }

    let mode: RedisSearchWizard.Mode
    let connection: RedisOpenConnection
    private(set) weak var search: RedisSearchModel?
    @ObservationIgnored var close: () -> Void = {}
    /// The sheet, for the questions it asks.
    @ObservationIgnored weak var window: NSWindow?

    var name = ""
    /// Whether the name was typed rather than suggested (a chosen key then doesn't change it).
    var nameWasEdited = false
    var keyType: RedisIndexKeyType = .hash
    var prefixes: [String] = []
    var newPrefix = ""
    var filter = ""
    var language = ""
    var score = ""
    var skipInitialScan = false
    var rows: [Row] = []
    /// Whether rows were added, edited or unticked since the data last suggested them.
    var rowsWereEdited = false
    /// Fields the data has that can't be indexed as they are.
    private(set) var skipped: [RedisIndexSkippedField] = []
    var showsCommand = false
    /// The row whose Edit popover is open.
    var editingRow: UUID?

    // The keys on the left.
    var keyPrefix = ""
    private(set) var keys: [RedisKey] = []
    private(set) var scanState: RedisScanState?
    private(set) var isScanning = false
    private(set) var scanError: String?
    var selectedKey: RedisKey?
    private(set) var isInferring = false
    private(set) var inferError: String?
    private(set) var sampledCount = 0

    private(set) var isCreating = false
    var createError: String?
    private let existingNames: Set<String>
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var inferTask: Task<Void, Never>?

    init(mode: RedisSearchWizard.Mode, search: RedisSearchModel) {
        self.mode = mode
        connection = search.connection
        self.search = search
        existingNames = Set(search.allNames)
        switch mode {
        case .fromKeys, .empty:
            name = RedisIndexes.uniqueName("idx:myindex", avoiding: existingNames)
        case .addFields(let info):
            name = info.name
            keyType = info.definition.keyType
            prefixes = info.definition.prefixes
        }
    }

    var isFromKeys: Bool { if case .fromKeys = mode { true } else { false } }
    var isAddingFields: Bool { if case .addFields = mode { true } else { false } }
    var existing: RedisIndexInfo? { if case .addFields(let info) = mode { info } else { nil } }

    var title: String {
        switch mode {
        case .fromKeys, .empty: "New Search Index"
        case .addFields(let info): "Add Fields to “\(info.name)”"
        }
    }

    func start() {
        if isFromKeys { scan() }
    }

    // MARK: The index

    /// The index as FT.CREATE makes it, with the fields ticked.
    var definition: RedisIndexDefinition {
        RedisIndexDefinition(name: name, keyType: keyType, prefixes: prefixes.filter { !$0.isEmpty },
                             filter: filter.trimmingCharacters(in: .whitespaces).isEmpty ? nil : filter,
                             language: language.isEmpty ? nil : language, score: Double(score.trimmingCharacters(in: .whitespaces)),
                             skipInitialScan: skipInitialScan, fields: rows.filter(\.isIncluded).map(\.field))
    }

    /// The command Create sends: FT.CREATE, or FT.ALTER for new fields.
    var command: RedisCommand {
        if isAddingFields {
            return RedisIndexDefinition.alterCommand(index: name, adding: rows.filter(\.isIncluded).map(\.field), skipInitialScan: skipInitialScan)
        }
        return definition.command
    }

    /// The command on several lines, as people read it.
    var preview: String {
        guard isAddingFields else { return definition.preview }
        let fields = rows.filter(\.isIncluded).map(\.field)
        var lines = ["FT.ALTER " + RedisCommandLine.quote(Data(name.utf8)) + (skipInitialScan ? " SKIPINITIALSCAN" : ""), "  SCHEMA ADD"]
        lines += fields.map { "    " + $0.arguments.map { RedisCommandLine.quote(Data($0.utf8)) }.joined(separator: " ") }
        return lines.joined(separator: "\n")
    }

    /// What's wrong, as sentences: the definition's own problems (for the server's search version), a name another index
    /// has, and for new fields, names the index has already.
    var problems: [RedisIndexProblem] {
        let version = connection.capabilities.searchVersion
        var problems: [RedisIndexProblem] = []
        if let existing {
            var combined = existing.definition
            combined.fields += rows.filter(\.isIncluded).map(\.field)
            problems = combined.problems(searchVersion: version).filter { problem in
                problem.field.map { name in rows.contains { $0.isIncluded && $0.field.name == name } } ?? false
            }
            if !rows.contains(where: \.isIncluded) {
                problems.insert(RedisIndexProblem(severity: .error, message: "Add at least one field."), at: 0)
            }
        } else {
            problems = definition.problems(searchVersion: version)
            if existingNames.contains(name) {
                problems.insert(RedisIndexProblem(severity: .error, message: "There’s already an index named “\(name)”. Give this one another name."), at: 0)
            }
        }
        return problems
    }

    var canCreate: Bool { !isCreating && !problems.contains { $0.severity == .error } && connection.session != nil }

    /// Adds a prefix typed in the field.
    func addPrefix() {
        let prefix = newPrefix
        guard !prefix.isEmpty, !prefixes.contains(prefix) else { return }
        prefixes.append(prefix)
        newPrefix = ""
    }

    // MARK: Fields

    /// Adds a field by hand and opens its editor.
    func addField() {
        let identifier = keyType == .json ? "$.field" : "field"
        var number = 1
        var candidate = identifier
        while rows.contains(where: { $0.field.identifier == candidate }) {
            number += 1
            candidate = identifier + "\(number)"
        }
        let alias = keyType == .json ? String(candidate.dropFirst(2)) : nil
        let row = Row(field: RedisIndexField(identifier: candidate, alias: alias, type: .text))
        rows.append(row)
        rowsWereEdited = true
        editingRow = row.id
    }

    func binding(for id: UUID) -> Binding<RedisIndexField>? {
        guard rows.contains(where: { $0.id == id }) else { return nil }
        return Binding(get: { [weak self] in self?.rows.first { $0.id == id }?.field ?? RedisIndexField(identifier: "", type: .text) },
                       set: { [weak self] field in
            guard let self, let index = rows.firstIndex(where: { $0.id == id }) else { return }
            rows[index].field = field
            rowsWereEdited = true
        })
    }

    func setIncluded(_ id: UUID, _ included: Bool) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[index].isIncluded = included
        rowsWereEdited = true
    }

    func setAllIncluded(_ included: Bool) {
        for index in rows.indices { rows[index].isIncluded = included }
        rowsWereEdited = true
    }

    func removeRow(_ id: UUID) {
        rows.removeAll { $0.id == id }
        rowsWereEdited = true
    }

    // MARK: Keys

    /// Lists the hashes (or JSON documents) whose names start with the prefix typed, in database 0.
    func scan(more: Bool = false) {
        guard let session = connection.session else { return }
        scanTask?.cancel()
        if !more {
            keys = []
            scanState = nil
        }
        isScanning = true
        scanError = nil
        let scanner = RedisKeyScanner(session: session, database: RedisIndexes.database)
        let filter = RedisKeyFilter(pattern: keyPrefix.isEmpty ? .all : .prefix(Data(keyPrefix.utf8)), type: keyType.keyType)
        let state = more ? scanState : nil
        scanTask = Task { [weak self] in
            do {
                let page = if let state {
                    try await scanner.nextPage(after: state, size: 200)
                } else {
                    try await scanner.firstPage(filter, size: 200)
                }
                guard let self, !Task.isCancelled else { return }
                var seen = Set(keys)
                keys += page.keys.filter { seen.insert($0).inserted }
                keys.sort { $0.text.localizedStandardCompare($1.text) == .orderedAscending }
                scanState = page.state
                isScanning = false
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                isScanning = false
                if connection.noteFailure(error) { return }
                scanError = error.localizedDescription
            }
        }
    }

    /// Chooses a key as the template: the index reads every key with its prefix (its name up to its last `:`), is named
    /// after it, and its fields are guessed from up to 20 such keys. Fields edited by hand are asked about first.
    func choose(_ key: RedisKey) async {
        if rowsWereEdited, !rows.isEmpty {
            let replace = await ask("Replace the fields?", "The fields you changed are replaced by what the keys starting with “\(RedisIndexes.suggestedPrefix(for: key))” suggest.",
                                    action: "Replace Fields", over: window)
            guard replace else { return }
        }
        selectedKey = key
        let prefix = RedisIndexes.suggestedPrefix(for: key)
        prefixes = prefix.isEmpty ? [] : [prefix]
        if !nameWasEdited {
            name = RedisIndexes.uniqueName(RedisIndexes.suggestedName(forPrefix: prefix, keyType: keyType), avoiding: existingNames)
        }
        infer(prefix: prefix, including: key)
    }

    /// Guesses the fields from keys with a prefix.
    func infer(prefix: String, including key: RedisKey? = nil) {
        guard let session = connection.session else { return }
        inferTask?.cancel()
        isInferring = true
        inferError = nil
        let keyType = keyType
        inferTask = Task { [weak self] in
            do {
                var inference = try await RedisIndexes.inferFields(prefix: prefix, keyType: keyType, sampleSize: 20, session: session)
                if inference.suggestions.isEmpty, let key {
                    inference = try await RedisIndexes.inferFields(keys: [key], prefix: prefix, keyType: keyType, session: session)
                }
                guard let self, !Task.isCancelled else { return }
                isInferring = false
                rows = inference.suggestions.map { Row(field: $0.field, samples: $0.samples, isIncluded: $0.isSelected, note: $0.note) }
                skipped = inference.skipped
                sampledCount = inference.sampledKeys.count
                rowsWereEdited = false
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                isInferring = false
                if connection.noteFailure(error) { return }
                inferError = error.localizedDescription
            }
        }
    }

    /// The key type changed (Hash or JSON): the keys are listed again, and suggested fields go.
    func keyTypeChanged() {
        if isFromKeys {
            selectedKey = nil
            if !rowsWereEdited {
                rows = []
                skipped = []
            }
            scan()
        }
    }

    // MARK: Creating

    /// Create (or Add Fields): asked about first on a production connection; the index's list and its query page
    /// follow once it's made.
    func create() async {
        guard canCreate, let session = connection.session else { return }
        if connection.isProduction {
            let controller = search?.hostWindow?.windowController as? RedisWindowController
            let what = isAddingFields ? "Add the fields to “\(name)”?" : "Make the index “\(name)”?"
            guard await controller?.confirm(.edit, on: connection, title: what, message: "This is a production connection.",
                                            action: isAddingFields ? "Add Fields" : "Create Index") ?? false else { return }
        }
        isCreating = true
        createError = nil
        defer { isCreating = false }
        do {
            let change: RedisIndexChange
            if isAddingFields {
                change = try await RedisIndexes.addFields(rows.filter(\.isIncluded).map(\.field), to: name, skipInitialScan: skipInitialScan, session: session)
            } else {
                change = try await RedisIndexes.create(definition, session: session)
            }
            search?.indexCreated(name, change: change, added: isAddingFields)
            close()
        } catch is CancellationError {
            return
        } catch {
            if connection.noteFailure(error) { return }
            createError = error.localizedDescription
        }
    }

    func cancel() {
        scanTask?.cancel()
        inferTask?.cancel()
        close()
    }
}

// MARK: - The sheet

/// The new index's sheet: its title, the keys (from keys), the index, and Cancel and Create.
private struct RedisSearchWizardView: View {
    @Bindable var model: RedisSearchWizardModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: model.isAddingFields ? "plus.rectangle.on.rectangle" : "text.magnifyingglass")
                    .font(.system(size: 18))
                    .foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.title).font(.db(15, .bold))
                    Text(subtitle).font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                }
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            Divider()
            HStack(spacing: 0) {
                if model.isFromKeys {
                    RedisSearchWizardKeys(model: model)
                        .frame(width: 270)
                    Divider()
                }
                RedisSearchWizardSchema(model: model)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack(spacing: 10) {
                if let error = model.createError {
                    Label(error, systemImage: "xmark.octagon.fill")
                        .font(.db(11.5))
                        .foregroundStyle(Theme.danger)
                        .lineLimit(3)
                        .textSelection(.enabled)
                } else if let blocking = model.problems.first(where: { $0.severity == .error }) {
                    Text(blocking.message).font(.db(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(2)
                }
                Spacer()
                if model.isCreating { ProgressView().controlSize(.small) }
                Button("Cancel") { model.cancel() }
                    .keyboardShortcut(.cancelAction)
                Button(model.isAddingFields ? "Add Fields" : "Create Index") {
                    Task { await model.create() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canCreate)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .background(Theme.surface)
    }

    private var subtitle: String {
        switch model.mode {
        case .fromKeys: "Choose a key: every key with its prefix is indexed, with the fields its values suggest."
        case .empty: "Choose what the index reads, and add its fields by hand."
        case .addFields: "New fields are indexed in every document the index reads; existing fields can’t be changed."
        }
    }
}

/// The keys on the left: Hash or JSON, a prefix to narrow them, and the keys found (Scan More for more).
private struct RedisSearchWizardKeys: View {
    @Bindable var model: RedisSearchWizardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Choose a Key").font(.db(12.5, .semibold))
                Picker("Key type", selection: $model.keyType) {
                    Text("Hashes").tag(RedisIndexKeyType.hash)
                    Text("JSON").tag(RedisIndexKeyType.json)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(model.keyType == .hash && !model.connection.capabilities.json)
                .help("Only hashes and JSON documents can be indexed")
                .onChange(of: model.keyType) { _, _ in model.keyTypeChanged() }
                HStack(spacing: 4) {
                    PostgresSearchField(text: $model.keyPrefix, placeholder: "Names starting with…", width: 190)
                        .onSubmit { model.scan() }
                    IconButton(symbol: "arrow.clockwise", help: "List the keys again", size: 22, iconSize: 11) { model.scan() }
                }
                .onChange(of: model.keyPrefix) { _, _ in model.scan() }
            }
            .padding(12)
            Divider()
            if let error = model.scanError {
                Text(error).font(.db(11.5)).foregroundStyle(Theme.danger).padding(12)
            }
            List(model.keys, id: \.self, selection: Binding(get: { model.selectedKey }, set: { key in
                if let key, key != model.selectedKey { Task { await model.choose(key) } }
            })) { key in
                Text(key.text)
                    .font(.code(11.5))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .tag(key)
            }
            .listStyle(.inset)
            .overlay {
                if model.keys.isEmpty, !model.isScanning, model.scanError == nil {
                    Text(model.keyPrefix.isEmpty ? "No \(model.keyType == .json ? "JSON documents" : "hashes") in database 0." : "No key starts with “\(model.keyPrefix)”.")
                        .font(.db(11.5))
                        .foregroundStyle(Theme.textTertiary)
                        .multilineTextAlignment(.center)
                        .padding()
                }
            }
            Divider()
            HStack(spacing: 6) {
                if model.isScanning { ProgressView().controlSize(.mini) }
                Text(model.keys.count == 1 ? "1 key" : "\(model.keys.count.formatted()) keys")
                if let state = model.scanState, let total = state.total {
                    Text("· \(state.scanned.formatted()) of \(total.formatted()) looked at").foregroundStyle(Theme.textTertiary)
                }
                Spacer()
                Button("Scan More") { model.scan(more: true) }
                    .controlSize(.small)
                    .disabled(model.isScanning || model.scanState?.isFinished ?? true)
            }
            .font(.db(11))
            .foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 10)
            .frame(height: 30)
        }
        .background(Theme.canvas)
    }
}

/// The index on the right: its name, what it reads, its options, and its fields as a table or as the command.
private struct RedisSearchWizardSchema: View {
    @Bindable var model: RedisSearchWizardModel
    @State private var showsOptions = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Name").font(.db(12)).foregroundStyle(Theme.textSecondary).gridColumnAlignment(.trailing)
                    if model.isAddingFields {
                        Text(model.name).font(.code(12.5, .semibold))
                    } else {
                        TextField("idx:dogs", text: Binding(get: { model.name }, set: { name in
                            guard name != model.name else { return }
                            model.name = name
                            model.nameWasEdited = true
                        }))
                            .textFieldStyle(.roundedBorder)
                            .font(.code(12.5))
                            .frame(maxWidth: 320)
                    }
                }
                GridRow {
                    Text("Reads").font(.db(12)).foregroundStyle(Theme.textSecondary)
                    HStack(spacing: 8) {
                        if model.isAddingFields || model.isFromKeys {
                            Text(model.keyType == .json ? "JSON documents" : "Hashes").font(.db(12, .medium))
                        } else {
                            Picker("Key type", selection: $model.keyType) {
                                Text("Hashes").tag(RedisIndexKeyType.hash)
                                Text("JSON documents").tag(RedisIndexKeyType.json)
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                        Text(model.prefixes.filter { !$0.isEmpty }.isEmpty ? "with any name" : "whose names start with")
                            .font(.db(12))
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                GridRow {
                    Text("Prefixes").font(.db(12)).foregroundStyle(Theme.textSecondary)
                    RedisSearchFlow(spacing: 4) {
                        ForEach(model.prefixes, id: \.self) { prefix in
                            RedisSearchChip(text: prefix, remove: model.isAddingFields ? nil : { model.prefixes.removeAll { $0 == prefix } })
                        }
                        if !model.isAddingFields {
                            TextField("add a prefix, such as dog:", text: $model.newPrefix)
                                .textFieldStyle(.roundedBorder)
                                .font(.code(11.5))
                                .frame(width: 180)
                                .onSubmit { model.addPrefix() }
                        }
                    }
                }
            }
            if !model.isAddingFields {
                DisclosureGroup(isExpanded: $showsOptions) {
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 6) {
                        GridRow {
                            Text("Filter").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                            TextField("@age > 0", text: $model.filter).textFieldStyle(.roundedBorder).font(.code(11.5)).frame(maxWidth: 260)
                                .help("Only keys this expression is true for are indexed (FILTER)")
                        }
                        GridRow {
                            Text("Language").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                            Picker("Language", selection: $model.language) {
                                Text("English (the default)").tag("")
                                ForEach(RedisQueryBuilderOptions.languages.filter { $0 != "english" }, id: \.self) { Text($0.capitalized).tag($0) }
                            }
                            .labelsHidden()
                            .fixedSize()
                            .help("The language words are stemmed in (LANGUAGE)")
                        }
                        GridRow {
                            Text("Score").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                            TextField("1", text: $model.score).textFieldStyle(.roundedBorder).font(.code(11.5)).frame(width: 70)
                                .help("Each document's score, 0 to 1 (SCORE)")
                        }
                    }
                    .padding(.top, 4)
                } label: {
                    Text("Filter, Language and Score").font(.db(11.5, .medium))
                }
            }
            HStack(spacing: 8) {
                Picker("Show", selection: $model.showsCommand) {
                    Text("Table").tag(false)
                    Text("Command").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                if model.isInferring {
                    ProgressView().controlSize(.small)
                    Text("Reading the keys…").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                } else if model.sampledCount > 0 {
                    Text("Suggested from \(model.sampledCount == 1 ? "1 key" : "\(model.sampledCount) keys").").font(.db(11.5)).foregroundStyle(Theme.textTertiary)
                }
                Spacer()
                Toggle(model.isAddingFields ? "Don’t index existing documents" : "Skip existing keys", isOn: $model.skipInitialScan)
                    .toggleStyle(.checkbox)
                    .font(.db(11.5))
                    .help("Index only keys written from now on (SKIPINITIALSCAN)")
                Button {
                    model.addField()
                } label: {
                    Label("Add Field", systemImage: "plus")
                }
                .controlSize(.small)
            }
            if model.showsCommand {
                VStack(alignment: .trailing, spacing: 6) {
                    RedisSearchCommandText(text: model.preview, wraps: false, fontSize: 12)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.canvas))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
                    Button("Copy Command") { RedisSearchStyle.copy(model.command.description) }
                        .controlSize(.small)
                        .help("Copy the command as one line")
                }
                .frame(maxHeight: .infinity)
            } else {
                RedisSearchWizardFields(model: model)
                    .frame(maxHeight: .infinity)
            }
            if let error = model.inferError {
                Label(error, systemImage: "xmark.octagon.fill").font(.db(11.5)).foregroundStyle(Theme.danger)
            }
            if !model.skipped.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.skipped.count == 1 ? "1 field can’t be indexed as it is:" : "\(model.skipped.count) fields can’t be indexed as they are:")
                        .font(.db(11, .semibold))
                        .foregroundStyle(Theme.textSecondary)
                    ForEach(model.skipped.prefix(4)) { item in
                        Text("\(item.identifier): \(item.reason)").font(.db(11)).foregroundStyle(Theme.textTertiary).lineLimit(1)
                    }
                }
            }
            let problems = model.problems
            if !problems.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(problems.prefix(5).enumerated()), id: \.offset) { _, problem in
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Image(systemName: problem.severity == .error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(problem.severity == .error ? Theme.danger : Theme.warning)
                            Text(problem.message).font(.db(11.5)).foregroundStyle(Theme.textPrimary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .padding(14)
    }
}

/// The schema as a table: include, the field, its name in queries, its type, values seen, and Edit.
private struct RedisSearchWizardFields: View {
    @Bindable var model: RedisSearchWizardModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Toggle(isOn: Binding(get: { !model.rows.isEmpty && model.rows.allSatisfy(\.isIncluded) }, set: { model.setAllIncluded($0) })) { EmptyView() }
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .frame(width: 18)
                    .help("Include every field, or none")
                    .accessibilityLabel("Include every field")
                Text("Field").frame(width: 160, alignment: .leading)
                Text("Name in queries").frame(width: 120, alignment: .leading)
                Text("Type").frame(width: 76, alignment: .leading)
                Text("Values seen").frame(maxWidth: .infinity, alignment: .leading)
                Spacer().frame(width: 60)
            }
            .font(.db(11, .semibold))
            .foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(Theme.bar)
            Divider()
            if model.rows.isEmpty {
                VStack(spacing: 6) {
                    Text(model.isFromKeys ? "Choose a key on the left, or add fields by hand." : "Add the fields the index searches.")
                        .font(.db(12))
                        .foregroundStyle(Theme.textTertiary)
                    Button("Add Field") { model.addField() }.controlSize(.small)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if let existing = model.existing {
                            ForEach(existing.fields) { field in
                                existingRow(field)
                                Divider()
                            }
                        }
                        ForEach(model.rows) { row in
                            RedisSearchWizardRow(row: row, model: model)
                            Divider()
                        }
                    }
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private func existingRow(_ field: RedisIndexField) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.fill").font(.system(size: 9)).foregroundStyle(Theme.textTertiary).frame(width: 18)
                .help("The index has this field already")
            Text(field.identifier).font(.code(11.5)).foregroundStyle(Theme.textTertiary).lineLimit(1).frame(width: 160, alignment: .leading)
            Text(field.name).font(.code(11.5)).foregroundStyle(Theme.textTertiary).lineLimit(1).frame(width: 120, alignment: .leading)
            RedisFieldTypeBadge(type: field.type, compact: true).frame(width: 76, alignment: .leading)
            Text(RedisSearchAttributeRow.flags(field).joined(separator: " ")).font(.code(10.5)).foregroundStyle(Theme.textTertiary)
                .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            Spacer().frame(width: 60)
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
    }
}

/// One field of the schema: include it, what it reads, its name in queries, its type, values seen, and Edit.
private struct RedisSearchWizardRow: View {
    let row: RedisSearchWizardModel.Row
    @Bindable var model: RedisSearchWizardModel

    var body: some View {
        HStack(spacing: 8) {
            Toggle(isOn: Binding(get: { row.isIncluded }, set: { model.setIncluded(row.id, $0) })) { EmptyView() }
                .toggleStyle(.checkbox)
                .labelsHidden()
                .frame(width: 18)
                .accessibilityLabel("Include \(row.field.name)")
            Text(row.field.identifier.isEmpty ? "(no field)" : row.field.identifier)
                .font(.code(11.5, .medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 160, alignment: .leading)
                .help(row.field.identifier)
            Text(row.field.name)
                .font(.code(11.5))
                .foregroundStyle(row.field.alias == nil ? Theme.textTertiary : Theme.textPrimary)
                .lineLimit(1)
                .frame(width: 120, alignment: .leading)
            HStack(spacing: 3) {
                RedisFieldTypeBadge(type: row.field.type, compact: true)
                if row.field.isSortable { Image(systemName: "arrow.up.arrow.down").font(.system(size: 8)).foregroundStyle(Theme.textTertiary).help("Sortable") }
            }
            .frame(width: 76, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.samples.joined(separator: " · "))
                    .font(.code(10.5))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                if let note = row.note {
                    Text(note).font(.db(10)).foregroundStyle(Theme.textTertiary).lineLimit(1).help(note)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(row.samples.joined(separator: "\n"))
            Button("Edit") { model.editingRow = row.id }
                .controlSize(.small)
                .popover(isPresented: Binding(get: { model.editingRow == row.id }, set: { if !$0, model.editingRow == row.id { model.editingRow = nil } }),
                         arrowEdge: .leading) {
                    if let binding = model.binding(for: row.id) {
                        RedisSearchFieldEditor(field: binding, keyType: model.keyType, searchVersion: model.connection.capabilities.searchVersion) {
                            model.removeRow(row.id)
                            model.editingRow = nil
                        }
                    }
                }
                .frame(width: 52)
        }
        .padding(.horizontal, 8)
        .frame(minHeight: 28)
        .opacity(row.isIncluded ? 1 : 0.5)
    }
}

// MARK: - The field editor

/// A field's every option: what it reads and its name in queries, its type, and the type's options (TEXT's weight,
/// phonetic matching, stemming and suffix trie; TAG's separator and case; GEOSHAPE's coordinates; VECTOR's algorithm,
/// number type, dimensions, distance and parameters), plus sortable, unnormalized, not indexed, and empty or missing
/// values.
struct RedisSearchFieldEditor: View {
    @Binding var field: RedisIndexField
    let keyType: RedisIndexKeyType
    let searchVersion: RedisVersion?
    var remove: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Field").font(.db(13, .bold))
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 7) {
                GridRow {
                    label(keyType == .json ? "JSON path" : "Hash field")
                    TextField(keyType == .json ? "$.name" : "name", text: $field.identifier).textFieldStyle(.roundedBorder).font(.code(12))
                }
                GridRow {
                    label("Name in queries")
                    TextField(field.identifier, text: Binding(get: { field.alias ?? "" }, set: { field.alias = $0.isEmpty ? nil : $0 }))
                        .textFieldStyle(.roundedBorder)
                        .font(.code(12))
                        .help("The name searches use (AS); the field's own when blank")
                }
                GridRow {
                    label("Type")
                    Picker("Type", selection: Binding(get: { field.type }, set: { type in
                        field.type = type
                        if type == .vector, field.vector == nil { field.vector = RedisIndexVectorOptions() }
                    })) {
                        ForEach(RedisIndexFieldType.allCases, id: \.self) { type in
                            Text(type.rawValue + " — " + type.displayName).tag(type)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            Text(RedisSearchStyle.purpose(field.type)).font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            typeOptions
            Divider()
            commonOptions
            let problems = field.problems(keyType: keyType, searchVersion: searchVersion)
            if !problems.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(problems.enumerated()), id: \.offset) { _, problem in
                        Label(problem.message, systemImage: problem.severity == .error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                            .font(.db(11))
                            .foregroundStyle(problem.severity == .error ? Theme.danger : Theme.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            HStack {
                Text(field.arguments.map { RedisCommandLine.quote(Data($0.utf8)) }.joined(separator: " "))
                    .font(.code(10.5))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(2)
                    .textSelection(.enabled)
                Spacer()
                if let remove {
                    Button("Remove Field", role: .destructive, action: remove).controlSize(.small)
                }
            }
        }
        .padding(16)
        .frame(width: 420)
    }

    private func label(_ text: String) -> some View {
        Text(text).font(.db(11.5)).foregroundStyle(Theme.textSecondary).gridColumnAlignment(.trailing)
    }

    @ViewBuilder private var typeOptions: some View {
        switch field.type {
        case .text:
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 6) {
                GridRow {
                    label("Weight")
                    TextField("1", text: Binding(get: { field.weight.map { RedisArgument.text($0) } ?? "" }, set: { field.weight = Double($0) }))
                        .textFieldStyle(.roundedBorder).font(.code(11.5)).frame(width: 70)
                        .help("How much a match counts toward the score (WEIGHT)")
                }
                GridRow {
                    label("Phonetic")
                    Picker("Phonetic", selection: Binding(get: { field.phonetic }, set: { field.phonetic = $0 })) {
                        Text("None").tag(RedisIndexPhonetic?.none)
                        ForEach(RedisIndexPhonetic.allCases, id: \.self) { Text($0.displayName).tag(Optional($0)) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .help("Words that sound alike match (PHONETIC)")
                }
            }
            toggle("Don’t stem words", "Words aren’t reduced to their stems (NOSTEM)", $field.noStemming)
            toggle("Fast suffix and contains searches", "Keeps a suffix trie (WITHSUFFIXTRIE)", $field.withSuffixTrie)
        case .tag:
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 6) {
                GridRow {
                    label("Separator")
                    TextField(",", text: Binding(get: { field.separator ?? "" }, set: { field.separator = $0.isEmpty ? nil : String($0.prefix(1)) }))
                        .textFieldStyle(.roundedBorder).font(.code(11.5)).frame(width: 40)
                        .help("The character between values in a hash field (SEPARATOR); JSON arrays need none")
                }
            }
            toggle("Case-sensitive", "Values keep their case (CASESENSITIVE)", $field.isCaseSensitive)
            toggle("Fast suffix and contains searches", "Keeps a suffix trie (WITHSUFFIXTRIE)", $field.withSuffixTrie)
        case .numeric, .geo:
            EmptyView()
        case .geoShape:
            Picker("Coordinates", selection: Binding(get: { field.geoShapeSystem ?? .spherical }, set: { field.geoShapeSystem = $0 == .spherical ? nil : $0 })) {
                Text("Longitude and latitude (spherical)").tag(RedisIndexGeoShapeSystem.spherical)
                Text("Plain x and y (flat)").tag(RedisIndexGeoShapeSystem.flat)
            }
            .fixedSize()
        case .vector:
            RedisSearchVectorOptionsEditor(vector: Binding(get: { field.vector ?? RedisIndexVectorOptions() }, set: { field.vector = $0 }))
        }
    }

    @ViewBuilder private var commonOptions: some View {
        if field.type != .vector && field.type != .geoShape {
            toggle("Sortable", "Kept for sorting, and returned without loading the document (SORTABLE)", $field.isSortable)
            if field.isSortable {
                toggle("Sort as written", "Not lowercased or normalized for sorting (UNF)", $field.isUnnormalized).padding(.leading, 18)
            }
            toggle("Not searchable", "Kept for sorting only (NOINDEX)", $field.isNotIndexed)
        }
        if field.type == .text || field.type == .tag {
            toggle("Find empty values", "Empty values can be searched for (INDEXEMPTY)", $field.indexesEmpty)
        }
        toggle("Find documents without it", "Documents without the field can be found with ismissing() (INDEXMISSING)", $field.indexesMissing)
    }

    private func toggle(_ title: String, _ help: String, _ binding: Binding<Bool>) -> some View {
        Toggle(title, isOn: binding).toggleStyle(.checkbox).font(.db(11.5)).help(help)
    }
}

/// A vector field's algorithm and parameters.
private struct RedisSearchVectorOptionsEditor: View {
    @Binding var vector: RedisIndexVectorOptions

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 6) {
            GridRow {
                label("Algorithm")
                Picker("Algorithm", selection: $vector.algorithm) {
                    ForEach(RedisIndexVectorAlgorithm.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
            GridRow {
                label("Numbers")
                Picker("Type", selection: $vector.dataType) {
                    ForEach(RedisIndexVectorType.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
            GridRow {
                label("Dimensions")
                integer("384", \.dimensions)
            }
            GridRow {
                label("Distance")
                Picker("Distance", selection: $vector.distanceMetric) {
                    ForEach(RedisIndexDistanceMetric.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
            switch vector.algorithm {
            case .flat:
                GridRow { label("Initial capacity"); integer("server’s", \.initialCapacity) }
                GridRow { label("Block size"); integer("1024", \.blockSize) }
            case .hnsw:
                GridRow { label("Initial capacity"); integer("server’s", \.initialCapacity) }
                GridRow { label("Max edges (M)"); integer("16", \.maxEdges) }
                GridRow { label("EF_CONSTRUCTION"); integer("200", \.efConstruction) }
                GridRow { label("EF_RUNTIME"); integer("10", \.efRuntime) }
                GridRow { label("Epsilon"); decimal("0.01", \.epsilon) }
            case .svsVamana:
                GridRow {
                    label("Compression")
                    Picker("Compression", selection: $vector.compression) {
                        Text("None").tag(RedisIndexVectorCompression?.none)
                        ForEach(RedisIndexVectorCompression.allCases, id: \.self) { Text($0.rawValue).tag(Optional($0)) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                GridRow { label("Construction window"); integer("200", \.constructionWindowSize) }
                GridRow { label("Graph max degree"); integer("32", \.graphMaxDegree) }
                GridRow { label("Search window"); integer("10", \.searchWindowSize) }
                GridRow { label("Epsilon"); decimal("0.01", \.epsilon) }
                GridRow { label("Training threshold"); integer("10240", \.trainingThreshold) }
                if vector.compression?.isLeanVec == true {
                    GridRow { label("Reduce to"); integer("dimensions", \.reducedDimensions) }
                }
            }
        }
    }

    private func label(_ text: String) -> some View {
        Text(text).font(.db(11.5)).foregroundStyle(Theme.textSecondary).gridColumnAlignment(.trailing)
    }

    private func integer(_ placeholder: String, _ keyPath: WritableKeyPath<RedisIndexVectorOptions, Int?>) -> some View {
        TextField(placeholder, text: Binding(get: { vector[keyPath: keyPath].map(String.init) ?? "" }, set: { vector[keyPath: keyPath] = Int($0) }))
            .textFieldStyle(.roundedBorder)
            .font(.code(11.5))
            .frame(width: 90)
    }

    private func decimal(_ placeholder: String, _ keyPath: WritableKeyPath<RedisIndexVectorOptions, Double?>) -> some View {
        TextField(placeholder, text: Binding(get: { vector[keyPath: keyPath].map { RedisArgument.text($0) } ?? "" }, set: { vector[keyPath: keyPath] = Double($0) }))
            .textFieldStyle(.roundedBorder)
            .font(.code(11.5))
            .frame(width: 90)
    }
}
