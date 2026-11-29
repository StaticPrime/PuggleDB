import PuggleDBKit
import SwiftUI

/// The editor for a JSON document: an outline (a big document loads a level at a time, its containers as they're
/// opened), editing a value at a path, adding a member or an item, deleting a path, copying paths and values, and the
/// whole document as text.
struct RedisJSONValueView: View {
    let context: RedisKeyContext

    var body: some View {
        RedisModuleHost(context: context, make: RedisJSONModel.init) { model in
            RedisJSONEditor(model: model)
        }
    }
}

private struct RedisJSONEditor: View {
    @Bindable var model: RedisJSONModel

    var body: some View {
        if model.phase != .ready {
            RedisModulePhaseView(phase: model.phase, noun: "JSON document") { Task { await model.reload() } }
        } else {
            VStack(spacing: 0) {
                RedisModuleBar {
                    Picker("Show", selection: Binding(get: { model.mode }, set: { mode in Task { await model.show(mode) } })) {
                        ForEach(RedisJSONModel.Mode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    Spacer(minLength: 8)
                    if model.mode == .tree { treeActions } else { textActions }
                    BarDivider()
                    BarButton(symbol: "arrow.clockwise", help: "Read the document again") { Task { await model.reload() } }
                }
                RedisModuleNoticeLine(notice: $model.notice)
                switch model.mode {
                case .tree: RedisJSONOutline(model: model)
                case .text: RedisJSONTextPane(model: model)
                }
                RedisModuleStatusBar {
                    Text(model.documentSummary)
                    Spacer()
                    if model.isLazy {
                        Button("Load Whole Document") { Task { await model.loadWhole() } }
                            .buttonStyle(.link)
                            .help("Read the whole document at once, however big it is")
                    }
                }
            }
            .background(Theme.surface)
        }
    }

    @ViewBuilder private var treeActions: some View {
        let target = model.selectedNode ?? model.root
        RedisModuleEditButton(title: target?.type == .array ? "Add Item…" : "Add Member…", symbol: "plus",
                              help: target?.type == .array ? "Add an item to the end of the selected array" : "Add a member to the selected object",
                              editor: model, isDisabled: target?.type.isContainer != true) {
            if let target { RedisJSONSheets.add(to: target, in: model) }
        }
        RedisModuleEditButton(title: "Edit…", symbol: "pencil", help: "Edit the selected value as JSON", editor: model,
                              isDisabled: model.selection == nil) {
            if let path = model.selection { Task { await RedisJSONSheets.edit(path, in: model) } }
        }
        RedisModuleEditButton(title: "Delete", symbol: "trash", help: "Delete the selected value (the root deletes the key)", editor: model,
                              isDisabled: model.selection == nil) {
            if let path = model.selection { Task { await model.delete(path) } }
        }
        BarDivider()
        BarButton(title: "Copy Path", symbol: "link", help: "Copy the selected value’s path", isDisabled: model.selection == nil) {
            if let path = model.selection { model.copyPath(path) }
        }
        BarButton(title: "Copy Value", symbol: "doc.on.doc", help: "Copy the selected value as JSON", isDisabled: model.selection == nil) {
            if let path = model.selection { Task { await model.copyValue(path) } }
        }
    }

    @ViewBuilder private var textActions: some View {
        BarButton(title: "Revert", help: "Discard the changes typed", isDisabled: !model.hasDraftChanges) { model.revertDraft() }
        RedisModuleEditButton(title: "Save Document", symbol: "square.and.arrow.down", help: "Write the text as the whole document", editor: model,
                              isDisabled: !model.hasDraftChanges || model.draftProblem != nil) {
            Task { await model.saveDraft() }
        }
        BarButton(title: "Copy", symbol: "doc.on.doc", help: "Copy the whole document") { model.copy(model.draftText, saying: "the document") }
    }
}

// MARK: The outline

private struct RedisJSONOutline: View {
    @Bindable var model: RedisJSONModel

    var body: some View {
        List(selection: $model.selection) {
            ForEach(model.rows) { row in
                rowView(row)
                    .listRowInsets(EdgeInsets(top: 1, leading: 6, bottom: 1, trailing: 6))
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Theme.surface)
        .font(.code(12))
        .contextMenu(forSelectionType: RedisJSONPath.self) { paths in
            if let path = paths.first, let node = model.nodes[path] {
                menu(for: node)
            }
        } primaryAction: { paths in
            guard let path = paths.first, let node = model.nodes[path] else { return }
            if node.type.isContainer {
                Task { await model.toggle(path) }
            } else if model.canEdit {
                Task { await RedisJSONSheets.edit(path, in: model) }
            }
        }
        .onDeleteCommand {
            if model.canEdit, let path = model.selection { Task { await model.delete(path) } }
        }
        .onKeyPress(.rightArrow) {
            guard let path = model.selection, model.nodes[path]?.type.isContainer == true, !model.expanded.contains(path) else { return .ignored }
            Task { await model.expand(path) }
            return .handled
        }
        .onKeyPress(.leftArrow) {
            guard let path = model.selection else { return .ignored }
            if model.expanded.contains(path), path != .root || model.nodes[path]?.type.isContainer == true {
                model.collapse(path)
            } else if let parent = path.parent {
                model.selection = parent
            }
            return .handled
        }
        .copyable(model.selection.flatMap { model.nodes[$0]?.value.map { [$0.type.isContainer ? $0.pretty(indent: 2) : $0.text] } } ?? [])
    }

    @ViewBuilder private func rowView(_ row: RedisJSONModel.Row) -> some View {
        switch row.kind {
        case .node(let node):
            RedisJSONOutlineRow(model: model, node: node, depth: row.depth)
                .tag(node.path)
        case .more(let path, let remaining):
            HStack(spacing: 6) {
                Color.clear.frame(width: CGFloat(row.depth) * 16 + 16)
                Button("Show \(min(remaining, RedisJSONModel.childPage).formatted()) more of \(remaining.formatted())…") {
                    Task { await model.loadMoreChildren(of: path) }
                }
                .buttonStyle(.link)
                .font(.db(11.5))
                Spacer()
            }
            .selectionDisabled()
        case .loading:
            HStack(spacing: 6) {
                Color.clear.frame(width: CGFloat(row.depth) * 16 + 16)
                ProgressView().controlSize(.mini)
                Text("Loading…").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                Spacer()
            }
            .selectionDisabled()
        }
    }

    @ViewBuilder private func menu(for node: RedisJSONModel.Node) -> some View {
        if node.type.isContainer {
            Button(model.expanded.contains(node.path) ? "Collapse" : "Expand") { Task { await model.toggle(node.path) } }
            Button(node.type == .array ? "Add Item…" : "Add Member…") { RedisJSONSheets.add(to: node, in: model) }
                .disabled(!model.canEdit)
        }
        Button("Edit Value…") { Task { await RedisJSONSheets.edit(node.path, in: model) } }
            .disabled(!model.canEdit)
        Divider()
        Button("Copy Path") { model.copyPath(node.path) }
        Button("Copy Value") { Task { await model.copyValue(node.path) } }
        Divider()
        Button(node.path.isRoot ? "Delete Document…" : "Delete…") { Task { await model.delete(node.path) } }
            .disabled(!model.canEdit)
    }
}

/// One value in the outline: its disclosure triangle, its name or index, and its value or size.
private struct RedisJSONOutlineRow: View {
    let model: RedisJSONModel
    let node: RedisJSONModel.Node
    let depth: Int

    var body: some View {
        HStack(spacing: 4) {
            Color.clear.frame(width: CGFloat(depth) * 16)
            if node.type.isContainer, (node.length ?? 1) > 0 {
                Button {
                    Task { await model.toggle(node.path) }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                        .rotationEffect(.degrees(model.expanded.contains(node.path) ? 90 : 0))
                        .frame(width: 14, height: 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(model.expanded.contains(node.path) ? "Collapse" : "Expand")
            } else {
                Color.clear.frame(width: 14)
            }
            label
            Text(model.summary(of: node))
                .foregroundStyle(color)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(help)
            Spacer(minLength: 0)
        }
        .font(.code(12))
        .frame(minHeight: 20)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var label: some View {
        switch node.path.last {
        case .member(let name)?:
            (Text(RedisJSONDocumentValue.string(name).text).foregroundStyle(Color(nsColor: Theme.keyNS))
                + Text(":").foregroundStyle(Color(nsColor: Theme.punctuationNS)))
                .lineLimit(1)
        case .index(let index)?:
            (Text("\(index)").foregroundStyle(Theme.textTertiary) + Text(":").foregroundStyle(Color(nsColor: Theme.punctuationNS)))
                .lineLimit(1)
        case nil:
            Text("$").foregroundStyle(Theme.textTertiary).help("The document’s root")
        }
    }

    private var color: Color {
        switch node.type {
        case .string: Color(nsColor: Theme.stringNS)
        case .integer, .number: Color(nsColor: Theme.numberNS)
        case .boolean: Color(nsColor: Theme.boolNS)
        case .null: Color(nsColor: Theme.nullNS)
        case .object, .array: Theme.textSecondary
        }
    }

    private var help: String {
        let path = model.pathText(node.path)
        switch node.type {
        case .object, .array: return "\(path) — \(node.type.rawValue)"
        default: return "\(path) — \(node.type.rawValue)" + (node.value.map { ": " + String($0.text.prefix(500)) } ?? "")
        }
    }
}

// MARK: Text

private struct RedisJSONTextPane: View {
    @Bindable var model: RedisJSONModel

    var body: some View {
        VStack(spacing: 0) {
            if model.isLoadingText, model.documentText.isEmpty {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                CodeEditor(text: $model.draftText, isEditable: model.canEdit, wraps: true, highlights: true)
                    .help(model.canEdit ? "" : RedisModuleText.readOnly)
            }
            if let problem = model.draftProblem {
                VStack(spacing: 0) {
                    Divider()
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.db(11.5))
                        .foregroundStyle(Theme.danger)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                }
            }
        }
    }
}
