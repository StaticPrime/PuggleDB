import AppKit
import PuggleDBKit
import SwiftUI

/// The Index Manager tab: the collection's indexes in a table, the commands in the header, and the total size below.
struct IndexManagerView: View {
    @Bindable var model: IndexManagerModel

    var body: some View {
        VStack(spacing: 0) {
            ToolHeader(connection: model.connection, database: model.namespace.database, item: ("tablecells", model.namespace.collection), tool: "Indexes") {
                BarButton(title: "Add Index", symbol: "plus", help: "Add an index", isDisabled: model.isReadOnly) { model.add() }
                BarButton(symbol: "pencil", help: "Edit the selected index", isDisabled: editable == nil) {
                    if let index = editable { model.edit(index) }
                }
                BarButton(symbol: hideSymbol, help: hideHelp, isDisabled: hideTarget == nil || model.isReadOnly) {
                    if let index = hideTarget { model.setHidden(index, !isHidden(index)) }
                }
                BarButton(symbol: "trash", help: "Drop the selected indexes", isDisabled: !canDrop) { model.dropSelected() }
                BarDivider()
                BarButton(symbol: "doc.on.doc", help: "Copy the selected indexes, to paste on another collection",
                          isDisabled: model.selectedIndexes.filter({ $0.name != "_id_" }).isEmpty) { model.copySelected() }
                BarButton(symbol: "doc.on.clipboard", help: "Paste copied indexes onto this collection", isDisabled: !model.canPaste) { model.paste() }
                BarDivider()
                BarButton(symbol: "arrow.clockwise", help: "Refresh") { model.load() }
            }
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            table
            Divider()
            HStack {
                if model.isLoading { ProgressView().controlSize(.small) }
                Text("\(model.indexes.count) \(model.indexes.count == 1 ? "index" : "indexes")").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                Spacer()
                if let total = model.totalSize {
                    Text("Total size \(total.fileSize)").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(Theme.bar)
        }
        .background(Theme.surface)
        .sheet(item: $model.editor) { editor in
            IndexEditorView(state: editor) { model.editor = nil }
        }
        .onAppear { if model.indexes.isEmpty { model.load() } }
    }

    private var table: some View {
        Table(model.indexes, selection: $model.selection) {
            TableColumn("Name") { index in
                HStack(spacing: 6) {
                    Image(systemName: isHidden(index) ? "eye.slash" : "list.number")
                        .foregroundStyle(isHidden(index) ? Theme.textTertiary : Theme.accent)
                        .frame(width: 14)
                    Text(index.name).font(.code(12, .medium)).foregroundStyle(isHidden(index) ? Theme.textSecondary : Theme.textPrimary)
                }
            }
            .width(min: 120, ideal: 200)
            TableColumn("Fields") { index in
                Text(ShellSyntax.format(.document(index.keys))).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            .width(min: 120, ideal: 240)
            TableColumn("Type") { index in
                Text(model.definition(index).typeDescription).foregroundStyle(Theme.textSecondary)
            }
            .width(min: 70, ideal: 100)
            TableColumn("Size") { index in
                Text(model.statistics[index.name]?.size?.fileSize ?? "—").monospacedDigit().foregroundStyle(Theme.textSecondary)
            }
            .width(min: 60, ideal: 80)
            TableColumn("Usage") { index in
                Text(usage(index)).monospacedDigit().foregroundStyle(Theme.textSecondary)
                    .help(model.statistics[index.name]?.since.map { "Since \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "")
            }
            .width(min: 70, ideal: 110)
            TableColumn("Properties") { index in
                HStack(spacing: 4) {
                    ForEach(model.definition(index).properties, id: \.self) { property in
                        Text(property)
                            .font(.db(10.5, .medium))
                            .foregroundStyle(Theme.onSelection)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Theme.selection))
                    }
                }
            }
            .width(min: 120, ideal: 220)
        }
        .font(.db(12))
        .contextMenu(forSelectionType: String.self) { names in
            let chosen = model.indexes.filter { names.contains($0.name) }
            if chosen.count == 1, let index = chosen.first {
                Button("Edit Index…") { model.edit(index) }.disabled(model.isReadOnly || index.name == "_id_")
                Button(isHidden(index) ? "Unhide Index" : "Hide Index") { model.setHidden(index, !isHidden(index)) }
                    .disabled(model.isReadOnly || index.name == "_id_")
                Button("View Details") { model.showJSON(index) }
                Divider()
            }
            if !chosen.isEmpty {
                Button("Copy") { model.selection = names; model.copySelected() }
                Button("Drop…") { model.selection = names; model.dropSelected() }.disabled(model.isReadOnly)
            } else {
                Button("Add Index…") { model.add() }.disabled(model.isReadOnly)
                Button("Paste Indexes") { model.paste() }.disabled(!model.canPaste)
            }
        } primaryAction: { names in
            if names.count == 1, let index = model.indexes.first(where: { names.contains($0.name) }) {
                if index.name == "_id_" || model.isReadOnly { model.showJSON(index) } else { model.edit(index) }
            }
        }
    }

    private var editable: IndexInfo? {
        guard !model.isReadOnly, model.selectedIndexes.count == 1, let index = model.selectedIndexes.first, index.name != "_id_" else { return nil }
        return index
    }

    private var hideTarget: IndexInfo? { editable }

    private var canDrop: Bool {
        !model.isReadOnly && model.selectedIndexes.contains { $0.name != "_id_" }
    }

    private func isHidden(_ index: IndexInfo) -> Bool { index.document["hidden"] == .bool(true) }

    private var hideSymbol: String { hideTarget.map(isHidden) == true ? "eye" : "eye.slash" }
    private var hideHelp: String { hideTarget.map(isHidden) == true ? "Unhide the selected index" : "Hide the selected index from the query planner" }

    private func usage(_ index: IndexInfo) -> String {
        guard let statistics = model.statistics[index.name] else { return "—" }
        if statistics.isBuilding { return "Building…" }
        return statistics.operations.map { "\($0.formatted()) \($0 == 1 ? "use" : "uses")" } ?? "—"
    }
}

/// The Add Index and Edit Index sheet.
struct IndexEditorView: View {
    @Bindable var state: IndexEditorState
    let close: () -> Void
    @State private var showsCommand = false

    private static let locales = ["simple", "en", "en_US", "en_GB", "fr", "de", "es", "it", "pt", "nl", "sv", "da", "nb", "fi", "pl", "cs", "ru",
                                  "uk", "tr", "el", "he", "ar", "hi", "zh", "zh_Hant", "ja", "ko", "th", "vi", "id"]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(state.isEditing ? "Edit Index “\(state.original?.effectiveName ?? "")”" : "Add Index")
                .font(.db(15, .bold))
                .padding(.horizontal, 18)
                .padding(.top, 16)
                .padding(.bottom, 10)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    FieldRow("Name", width: 44) {
                        TextField(state.generatedName, text: $state.definition.name)
                            .textFieldStyle(.roundedBorder)
                    }
                    fieldsSection
                    optionsSection
                    if state.hasText { textSection }
                    if state.hasTwoD { twoDSection }
                    if state.hasWildcard { wildcardSection }
                    DisclosureGroup("Command", isExpanded: $showsCommand) {
                        Text(state.command)
                            .font(.code(11.5))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.bar))
                    }
                    .font(.db(12, .semibold))
                }
                .padding(18)
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                ForEach(state.problems, id: \.self) { problem in
                    Label(problem, systemImage: "exclamationmark.triangle.fill").font(.db(11.5)).foregroundStyle(Theme.warning)
                }
                if let problem = state.problem {
                    Label(problem, systemImage: "xmark.octagon.fill").font(.db(11.5)).foregroundStyle(Theme.danger)
                }
                if state.change == .rebuild {
                    Text("Saving drops the index and makes it again: queries that use it scan the collection until it’s built.")
                        .font(.db(11)).foregroundStyle(Theme.textSecondary)
                }
                HStack {
                    Spacer()
                    if state.isSaving { ProgressView().controlSize(.small) }
                    Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                    Button(state.isEditing ? "Save" : "Create Index") {
                        Task { if await state.save() { close() } }
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(state.isSaving || !state.problems.isEmpty || state.change == IndexDefinition.Change.none)
                }
            }
            .padding(14)
        }
        .frame(width: 600, height: 640)
    }

    private var fieldsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SectionTitle("Fields")
                Spacer()
                Button {
                    state.definition.fields.append(.init(path: ""))
                } label: {
                    Label("Add Field", systemImage: "plus")
                }
                .buttonStyle(.borderless)
            }
            List {
                ForEach($state.definition.fields) { $field in
                    HStack(spacing: 8) {
                        Image(systemName: "line.3.horizontal").foregroundStyle(Theme.textTertiary)
                        ComboField(text: $field.path, choices: state.model.fieldSuggestions, placeholder: "Field (address.city)")
                            .font(.code(12))
                        Picker("Kind", selection: $field.kind) {
                            ForEach(IndexDefinition.Kind.allCases, id: \.self) { kind in Text(kind.displayName).tag(kind) }
                        }
                        .labelsHidden()
                        .frame(width: 150)
                        IconButton(symbol: "minus.circle", help: "Remove this field", size: 22,
                                   isDisabled: state.definition.fields.count < 2) {
                            state.definition.fields.removeAll { $0.id == field.id }
                        }
                    }
                }
                .onMove { state.definition.fields.move(fromOffsets: $0, toOffset: $1) }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: false))
            .frame(height: CGFloat(min(max(state.definition.fields.count, 1), 5)) * 34 + 8)
            Text("The order matters: drag fields to reorder them.").font(.db(10.5)).foregroundStyle(Theme.textTertiary)
        }
    }

    private var optionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Options")
            HStack(spacing: 18) {
                Toggle("Unique", isOn: $state.definition.isUnique)
                Toggle("Sparse", isOn: $state.definition.isSparse)
                Toggle("Hidden from the query planner", isOn: $state.definition.isHidden)
            }
            HStack {
                Toggle("Delete documents", isOn: $state.usesTTL)
                TextField("3600", text: $state.ttlSeconds).textFieldStyle(.roundedBorder).frame(width: 90).disabled(!state.usesTTL)
                Text("seconds after the date in the field (TTL)").foregroundStyle(state.usesTTL ? Theme.textPrimary : Theme.textTertiary)
            }
            Toggle("Only index documents that match a filter (partial)", isOn: $state.usesPartialFilter)
            if state.usesPartialFilter {
                CodeEditor(text: $state.partialFilterText)
                    .frame(height: 70)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
            }
            HStack {
                Toggle("Collation", isOn: $state.usesCollation)
                ComboField(text: $state.locale, choices: Self.locales, placeholder: "Locale").frame(width: 150).disabled(!state.usesCollation)
                Picker("Strength", selection: $state.strength) {
                    Text("1 · base letters").tag(1)
                    Text("2 · ignores case").tag(2)
                    Text("3 · case-sensitive").tag(3)
                    Text("4").tag(4)
                    Text("5 · identical").tag(5)
                }
                .frame(width: 210)
                .disabled(!state.usesCollation)
            }
        }
        .font(.db(12))
        .toggleStyle(.checkbox)
    }

    private var textSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Text")
            FieldRow("Default language", width: 120) {
                TextField("english", text: Binding(get: { state.definition.defaultLanguage ?? "" },
                                                   set: { state.definition.defaultLanguage = $0.isEmpty ? nil : $0 }))
                    .textFieldStyle(.roundedBorder)
            }
            FieldRow("Language field", width: 120) {
                TextField("language", text: Binding(get: { state.definition.languageOverride ?? "" },
                                                    set: { state.definition.languageOverride = $0.isEmpty ? nil : $0 }))
                    .textFieldStyle(.roundedBorder)
            }
            ForEach(state.definition.fields.filter { $0.kind == .text }) { field in
                FieldRow("Weight of \(field.path.isEmpty ? "the field" : field.path)", width: 120) {
                    Stepper(value: weight(field.path), in: 1...100) { Text("\(weight(field.path).wrappedValue)").monospacedDigit() }
                }
            }
        }
        .font(.db(12))
    }

    private func weight(_ path: String) -> Binding<Int> {
        Binding(get: { state.definition.weights?[path]?.exactInteger ?? 1 }, set: { value in
            var weights = state.definition.weights ?? [:]
            weights[path] = .int32(Int32(value))
            state.definition.weights = weights
        })
    }

    private var twoDSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("2d")
            HStack {
                LabeledContent("Lowest") { TextField("-180", value: $state.definition.min, format: .number).textFieldStyle(.roundedBorder).frame(width: 80) }
                LabeledContent("Highest") { TextField("180", value: $state.definition.max, format: .number).textFieldStyle(.roundedBorder).frame(width: 80) }
                LabeledContent("Bits") { TextField("26", value: $state.definition.bits, format: .number).textFieldStyle(.roundedBorder).frame(width: 60) }
            }
        }
        .font(.db(12))
    }

    private var wildcardSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle("Wildcard Projection")
            Text("Fields to include or leave out, as { \"address\": 1 }; empty for every field.").font(.db(11)).foregroundStyle(Theme.textSecondary)
            CodeEditor(text: $state.wildcardProjectionText)
                .frame(height: 60)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
        }
    }
}

extension Result {
    /// The success value, or nil.
    var value: Success? {
        if case .success(let value) = self { value } else { nil }
    }
}
