import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// The visual query builder for Redis search, docked on the right of the query page (or of a Workbench): the index's
/// fields in a palette grouped by type, the query's clauses on a canvas (dragged in from the palette, each with its
/// type's editor, in All and Any groups, each one excluded or optional), a vector search the clauses filter, the
/// search's options or, for FT.AGGREGATE, its pipeline of steps, what the checks say as it's edited, and the command it
/// writes, live, with Copy, Use in Editor, Check with Server and Run.
///
/// Every drag has a menu or keyboard equivalent: Add Clause ▾ (and double-clicking a field), the clauses' context menus
/// (Group, Ungroup, Move Up, Move Down, Duplicate, Delete), and the selection's buttons: Group (⌥⌘G), Move Up (⌥⌘↑),
/// Move Down (⌥⌘↓) and Delete.
struct RedisSearchBuilderPanel: View {
    let model: RedisSearchBuilderModel

    var body: some View {
        VStack(spacing: 0) {
            RedisSearchBuilderHeader(model: model)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let note = model.note {
                        RedisSearchBuilderNote(text: note) { model.note = nil }
                    }
                    if let error = model.fieldsError {
                        RedisSearchBuilderNote(text: error) { model.reloadInfo(for: model.builder.index) }
                    }
                    RedisSearchSection(title: "Fields", symbol: "square.grid.2x2", trailing: {
                        if model.isLoadingFields { ProgressView().controlSize(.mini) }
                    }, content: {
                        RedisSearchBuilderPalette(model: model)
                    })
                    RedisSearchSection(title: "Query", symbol: "line.3.horizontal.decrease.circle", trailing: {
                        RedisSearchAddClauseMenu(model: model)
                    }, content: {
                        VStack(alignment: .leading, spacing: 8) {
                            RedisSearchSelectionBar(model: model)
                            if let search = model.builder.vectorSearch {
                                RedisSearchVectorSearchCard(search: search, model: model)
                            }
                            RedisSearchBuilderRoot(model: model)
                        }
                    })
                    switch model.builder.mode {
                    case .search:
                        RedisSearchSection(title: "Options", symbol: "slider.horizontal.3") {
                            RedisSearchBuilderSearchOptions(model: model)
                        }
                    case .aggregate:
                        RedisSearchSection(title: "Pipeline", symbol: "arrow.down.forward.and.arrow.up.backward") {
                            RedisSearchBuilderPipeline(model: model)
                        }
                        RedisSearchSection(title: "Options", symbol: "slider.horizontal.3") {
                            RedisSearchBuilderAggregateOptions(model: model)
                        }
                    }
                    let general = model.problems.filter { $0.itemID == nil && !$0.message.contains("vector search") }
                    if !general.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(general.enumerated()), id: \.offset) { _, problem in RedisSearchProblemLine(problem: problem) }
                        }
                    }
                }
                .padding(12)
            }
            .onDeleteCommand { model.deleteSelection() }
            Divider()
            RedisSearchBuilderCommand(model: model)
        }
        .background(Theme.surface)
    }
}

/// The panel's header: its title, Search or Aggregate, Clear, Run and the close button; in a Workbench, the index too.
private struct RedisSearchBuilderHeader: View {
    let model: RedisSearchBuilderModel

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "rectangle.righthalf.inset.filled")
                    .foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)
                Text("Visual Query Builder")
                    .font(.db(13, .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let read = model.onReadEditor {
                    Button("Read Editor") {
                        if let text = read(), !text.isEmpty { model.read(text) } else { model.note = "The editor has no FT.SEARCH or FT.AGGREGATE to read." }
                    }
                    .controlSize(.small)
                    .help("Show the editor’s search here, when the builder can")
                }
                Button("Clear") { model.clear() }
                    .controlSize(.small)
                    .disabled(model.builder.isEmpty)
                    .help("Remove every clause, the vector search and every step")
                Button {
                    model.onRun?(model.builder)
                } label: {
                    Label("Run", systemImage: "play.fill")
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .disabled(model.builder.index.isEmpty || model.problems.contains { $0.severity == .error })
                .help("Run the built search")
                IconButton(symbol: "xmark", help: "Hide the Visual Query Builder (⌘B)", size: 22, iconSize: 10) { model.onClose?() }
            }
            HStack(spacing: 8) {
                Picker("Command", selection: Binding(get: { model.builder.mode }, set: { mode in model.edit("Change Command") { $0.mode = mode } })) {
                    Text("Search").tag(RedisQueryBuilder.Mode.search)
                    Text("Aggregate").tag(RedisQueryBuilder.Mode.aggregate)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help("FT.SEARCH finds documents; FT.AGGREGATE groups, counts and transforms them in a pipeline")
                if model.allowsIndexChoice {
                    Picker("Index", selection: Binding(get: { model.builder.index }, set: { name in model.setIndex(name) })) {
                        if model.builder.index.isEmpty { Text("Choose an index").tag("") }
                        ForEach(model.indexNames, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .help("The index the search runs on")
                } else {
                    Text(model.builder.index)
                        .font(.code(11.5))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Theme.bar)
    }
}

/// Why something couldn't be shown or read, over the builder's sections, with a way to dismiss it.
private struct RedisSearchBuilderNote: View {
    let text: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning).accessibilityHidden(true)
            Text(text)
                .font(.db(11.5))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            IconButton(symbol: "xmark", help: "Dismiss", size: 18, iconSize: 8, action: dismiss)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.warning.opacity(0.1)))
    }
}

// MARK: The palette

/// The index's fields, grouped by type: drag one onto the canvas (or double-click it) to add a clause on it.
private struct RedisSearchBuilderPalette: View {
    let model: RedisSearchBuilderModel

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if model.fields.isEmpty {
                Text(model.isLoadingFields ? "Reading the index’s fields…" : "The index’s fields appear here once it’s chosen.")
                    .font(.db(11.5))
                    .foregroundStyle(Theme.textTertiary)
            }
            if model.palette.contains(where: { $0.type == .text }) {
                RedisSearchFlow(spacing: 4) {
                    chip(nil, label: "any text")
                }
            }
            ForEach(model.palette) { section in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    RedisFieldTypeBadge(type: section.type, compact: true)
                        .frame(width: 62, alignment: .leading)
                    RedisSearchFlow(spacing: 4) {
                        ForEach(section.fields) { field in chip(field, label: "@" + field.name) }
                    }
                }
            }
            if !model.fields.isEmpty {
                Text("Drag a field into the query, or double-click it.")
                    .font(.db(10.5))
                    .foregroundStyle(Theme.textTertiary)
            }
        }
    }

    private func chip(_ field: RedisQueryBuilderField?, label: String) -> some View {
        let color = field.map { RedisSearchStyle.color($0.type) } ?? RedisSearchStyle.color(.text)
        return Text(label)
            .font(.code(11.5, .medium))
            .foregroundStyle(color)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.12)))
            .overlay(Capsule().strokeBorder(color.opacity(0.3)))
            .contentShape(Capsule())
            .onDrag { QueryPartDrag(kind: .field, field: field?.name ?? "").itemProvider() }
            .onTapGesture(count: 2) { model.add(field) }
            .contextMenu {
                Button(field?.type == .vector && model.builder.vectorSearch == nil ? "Search Nearest Neighbors" : "Add Clause") { model.add(field) }
                if let field, model.builder.mode == .search, field.type != .vector {
                    Button("Return This Field") {
                        model.edit("Return Field") { builder in
                            if !builder.options.returnFields.contains(where: { $0.field == field.name }) {
                                builder.options.returnFields.append(RedisQueryBuilderReturnField(field: field.name))
                            }
                        }
                    }
                    if field.isSortable {
                        Button("Sort by This Field") { model.edit("Change Sort") { $0.options.sortBy = RedisQueryBuilderSort(field: field.name) } }
                    }
                }
                if let field, model.builder.mode == .aggregate {
                    Button("Group by This Field") {
                        model.edit("Add Step") {
                            $0.addStep(.groupBy(RedisAggregateGroupBy(properties: [field.name], reducers: [RedisAggregateReducer(function: .count, alias: "count")])))
                        }
                    }
                    Button("Load This Field") {
                        model.edit("Add Step") { $0.addStep(.load(RedisAggregateLoad(fields: [RedisAggregateLoadField(property: field.name)])), at: 0) }
                    }
                }
            }
            .help(field.map { "\(RedisSearchStyle.purpose($0.type)) Reads \($0.identifier)." } ?? "Words in every TEXT field")
            .accessibilityLabel(field.map { "\($0.name), \($0.type.displayName) field" } ?? "Any text field")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { model.add(field) }
    }
}

// MARK: Adding and the selection

/// Add Clause ▾: a clause on any field, words in every TEXT field, a vector search, or an empty group.
private struct RedisSearchAddClauseMenu: View {
    let model: RedisSearchBuilderModel

    var body: some View {
        Menu {
            if model.palette.contains(where: { $0.type == .text }) {
                Button("Words in Any TEXT Field") { model.add(nil) }
                Divider()
            }
            ForEach(model.palette) { section in
                Section(section.type.displayName) {
                    ForEach(section.fields) { field in
                        Button("@" + field.name) { model.add(field) }
                    }
                }
            }
            Divider()
            Button("Group (All)") {
                var group: UUID?
                model.edit("Add Group") { group = $0.addGroup(.all) }
                if let group { model.selection = [group] }
            }
            Button("Group (Any)") {
                var group: UUID?
                model.edit("Add Group") { group = $0.addGroup(.any) }
                if let group { model.selection = [group] }
            }
        } label: {
            Label("Add Clause", systemImage: "plus")
                .font(.db(11))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Add a clause on a field, or a group")
    }
}

/// The selection's commands: Group (⌥⌘G), Move Up (⌥⌘↑), Move Down (⌥⌘↓) and Delete, with Undo and Redo.
private struct RedisSearchSelectionBar: View {
    let model: RedisSearchBuilderModel

    var body: some View {
        HStack(spacing: 2) {
            button("rectangle.stack.badge.plus", "Group Selected (⌥⌘G)", enabled: model.canGroupSelection) { model.groupSelection() }
                .keyboardShortcut("g", modifiers: [.command, .option])
            button("arrow.up", "Move Up (⌥⌘↑)", enabled: model.canMoveSelectionUp) { model.moveSelectionUp() }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            button("arrow.down", "Move Down (⌥⌘↓)", enabled: model.canMoveSelectionDown) { model.moveSelectionDown() }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            button("trash", "Delete Selected (Delete)", enabled: !model.selectedItems.isEmpty) { model.deleteSelection() }
            Divider().frame(height: 14).padding(.horizontal, 3)
            button("arrow.uturn.backward", "Undo", enabled: model.undoManager.canUndo) { model.undoManager.undo() }
            button("arrow.uturn.forward", "Redo", enabled: model.undoManager.canRedo) { model.undoManager.redo() }
            Spacer(minLength: 4)
            if !model.selection.isEmpty {
                Text(model.selection.count == 1 ? "1 selected" : "\(model.selection.count) selected")
                    .font(.db(10.5))
                    .foregroundStyle(Theme.textTertiary)
                Button("Deselect") { model.selection = [] }
                    .buttonStyle(.link)
                    .font(.db(10.5))
            } else if !model.builder.root.items.isEmpty {
                Text("Click clauses to select them (⌘-click for more).")
                    .font(.db(10.5))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
            }
        }
        .id(model.builder)
    }

    private func button(_ symbol: String, _ help: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11))
                .frame(width: 22, height: 20)
        }
        .buttonStyle(.borderless)
        .disabled(!enabled)
        .help(help)
        .accessibilityLabel(help)
    }
}

// MARK: The command

/// The command the builder writes, live (vectors shown collapsed), with Copy, Use in Editor, Check with Server and
/// Run.
private struct RedisSearchBuilderCommand: View {
    let model: RedisSearchBuilderModel

    var body: some View {
        let lines = model.builder.formattedLines()
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(model.builder.mode == .search ? "FT.SEARCH" : "FT.AGGREGATE")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(Theme.textSecondary)
                check
                Spacer(minLength: 4)
                Button("Check") { model.checkWithServer() }
                    .controlSize(.small)
                    .disabled(model.builder.index.isEmpty || model.serverCheck == .checking || model.connection.session == nil)
                    .help("Ask the server whether it reads the query (FT.EXPLAIN, which runs nothing)")
                Button("Copy") { RedisSearchStyle.copy(model.builder.line) }
                    .controlSize(.small)
                    .help("Copy the command as one line, vectors and all")
                Button("Use in Editor") { model.onUseInEditor?(model.builder.line) }
                    .controlSize(.small)
                    .disabled(model.onUseInEditor == nil || model.builder.index.isEmpty)
                    .help("Put the command in the editor")
            }
            RedisSearchCommandText(text: lines.joined(separator: "\n"), wraps: true, fontSize: 11)
                .frame(height: min(CGFloat(lines.count) * 15 + 14, 110))
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.canvas))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
            if case .failed(let message) = model.serverCheck {
                Text(message)
                    .font(.db(11))
                    .foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .padding(10)
        .background(Theme.bar)
    }

    @ViewBuilder private var check: some View {
        switch model.serverCheck {
        case .none:
            EmptyView()
        case .checking:
            ProgressView().controlSize(.mini)
        case .fine:
            Label("The server reads it", systemImage: "checkmark.circle.fill")
                .font(.db(10.5))
                .foregroundStyle(Theme.success)
        case .failed(let message):
            Label("The server refused it", systemImage: "xmark.octagon.fill")
                .font(.db(10.5))
                .foregroundStyle(Theme.danger)
                .help(message)
        }
    }
}
