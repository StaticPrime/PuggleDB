import PuggleDBKit
import SwiftUI

/// The editor for a vector set: its summary, its elements in pages (a random sample on servers without `VRANGE`, which
/// it says), an element's vector and editable attributes, similarity searches by an element or a pasted vector, adding
/// and removing elements.
struct RedisVectorSetValueView: View {
    let context: RedisKeyContext

    var body: some View {
        RedisModuleHost(context: context, make: RedisVectorSetModel.init) { model in
            RedisVectorSetEditor(model: model)
        }
    }
}

private struct RedisVectorSetEditor: View {
    @Bindable var model: RedisVectorSetModel

    var body: some View {
        if model.phase != .ready {
            RedisModulePhaseView(phase: model.phase, noun: "vector set") { Task { await model.reload() } }
        } else {
            VStack(spacing: 0) {
                RedisModuleBar {
                    Picker("Show", selection: $model.pane) {
                        ForEach(RedisVectorSetModel.Pane.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    Spacer(minLength: 8)
                    RedisModuleEditButton(title: "Add Element…", symbol: "plus", help: "Add an element to the set", editor: model) {
                        RedisVectorSetSheets.addElement(model)
                    }
                    RedisModuleEditButton(title: "Remove", symbol: "trash", help: "Remove the selected elements (the last one deletes the key)",
                                          editor: model, isDisabled: model.selection.isEmpty || model.pane != .elements) {
                        Task { await model.remove(model.elements.filter { model.selection.contains($0.name) }.map(\.name)) }
                    }
                    BarDivider()
                    BarButton(symbol: "arrow.clockwise", help: "Read the set again") { Task { await model.reload() } }
                }
                RedisModuleNoticeLine(notice: $model.notice)
                RedisModuleSummary(facts: model.facts)
                    .padding(10)
                Divider()
                switch model.pane {
                case .elements: RedisVectorSetElements(model: model)
                case .search: RedisVectorSetSearch(model: model)
                }
            }
            .background(Theme.canvas)
        }
    }
}

// MARK: Elements

private struct RedisVectorSetElements: View {
    @Bindable var model: RedisVectorSetModel

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                if model.isSample {
                    RedisModuleNote(text: "This server can’t list a set’s elements in order (that needs Redis 8.4 or later), so these are picked at random.",
                                    symbol: "shuffle", color: Theme.warning)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.surface)
                    Divider()
                }
                if model.elements.isEmpty {
                    EmptyStateView(symbol: "circle.grid.3x3", title: "No Elements", message: "The set has no elements to list.")
                        .background(Theme.surface)
                } else {
                    Table(model.elements, selection: $model.selection) {
                        TableColumn("Element") { element in
                            Text(model.shownName(element.name)).font(.code(12, .medium)).lineLimit(1)
                        }
                        .width(min: 100, ideal: 180)
                        TableColumn("Attributes") { element in
                            Text(RedisVectorSetModel.attributesSummary(element.attributes)).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                        }
                        .width(min: 100, ideal: 240)
                    }
                    .font(.db(12))
                    .onChange(of: model.selection) { Task { await model.selectionChanged() } }
                    .contextMenu(forSelectionType: Data.self) { names in
                        if let name = names.first {
                            Button("Find Similar Elements") { Task { await model.findSimilar(to: name) } }
                            Button("Copy Element Name") { model.copy(model.shownName(name), saying: "the element’s name") }
                            Divider()
                            Button(names.count == 1 ? "Remove Element…" : "Remove \(names.count.formatted()) Elements…") {
                                Task { await model.remove(Array(names)) }
                            }
                            .disabled(!model.canEdit)
                        }
                    }
                    .onDeleteCommand {
                        if model.canEdit, !model.selection.isEmpty { Task { await model.remove(Array(model.selection)) } }
                    }
                }
                RedisModuleStatusBar {
                    Text(model.elementsSummary).monospacedDigit()
                    Spacer()
                    if model.nextCursor != nil {
                        Button("Load \(RedisVectorSetModel.pageSize.formatted()) More") { Task { await model.loadMore() } }.buttonStyle(.link)
                    }
                }
            }
            .frame(minWidth: 240, idealWidth: 340)
            RedisVectorSetDetail(model: model)
                .frame(minWidth: 240, idealWidth: 320)
        }
    }
}

/// The selected element's vector and attributes.
private struct RedisVectorSetDetail: View {
    @Bindable var model: RedisVectorSetModel

    var body: some View {
        Group {
            if let name = model.detailName {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(model.shownName(name)).font(.code(13, .semibold)).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        if model.isLoadingDetail { ProgressView().controlSize(.mini) }
                        Spacer()
                        BarButton(title: "Find Similar", symbol: "sparkle.magnifyingglass", help: "Find the elements most similar to this one") {
                            Task { await model.findSimilar(to: name) }
                        }
                    }
                    HStack {
                        Text("Vector" + (model.vector.map { " · \($0.count.formatted()) numbers" } ?? "")).font(.db(12, .semibold))
                        Spacer()
                        BarButton(symbol: "doc.on.doc", help: "Copy the vector", isDisabled: model.vector == nil) { model.copy(model.vectorText, saying: "the vector") }
                        BarButton(symbol: "square.and.arrow.down", help: "Save the vector to a file", isDisabled: model.vector == nil) {
                            Task { await model.saveVector() }
                        }
                    }
                    ScrollView {
                        Text(model.vectorText)
                            .font(.code(11.5))
                            .foregroundStyle(Color(nsColor: Theme.numberNS))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .frame(minHeight: 60, maxHeight: 160)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.surface))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
                    HStack {
                        Text("Attributes").font(.db(12, .semibold))
                        Spacer()
                        BarButton(title: "Revert", help: "Discard the changes typed", isDisabled: !model.hasAttributeChanges) { model.revertAttributes() }
                        RedisModuleEditButton(title: "Save", symbol: "square.and.arrow.down", help: "Save the attributes (empty removes them)", editor: model,
                                              isDisabled: !model.hasAttributeChanges || model.attributesProblem != nil) {
                            Task { await model.saveAttributes() }
                        }
                    }
                    RedisModuleTextArea(text: $model.attributesDraft, placeholder: "No attributes. Type a JSON object to add some.", minHeight: 90)
                        .disabled(!model.canEdit)
                        .help(model.readOnlyHelp ?? "")
                    if let problem = model.attributesProblem {
                        Label(problem, systemImage: "exclamationmark.triangle.fill").font(.db(11.5)).foregroundStyle(Theme.danger)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("Filters in similarity searches read these, as .name.").font(.db(11)).foregroundStyle(Theme.textTertiary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(10)
            } else {
                EmptyStateView(symbol: "point.3.connected.trianglepath.dotted", title: "No Element Selected",
                               message: "Select an element to see its vector and attributes.")
            }
        }
        .background(Theme.canvas)
    }
}

// MARK: Similarity search

private struct RedisVectorSetSearch: View {
    @Bindable var model: RedisVectorSetModel

    private struct Row: Identifiable {
        let rank: Int
        let match: RedisVectorSetMatch
        var id: Int { rank }
    }

    var body: some View {
        VStack(spacing: 0) {
            form
            Divider()
            results
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Picker("Search", selection: $model.searchMode) {
                    ForEach(RedisVectorSetModel.SearchMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                switch model.searchMode {
                case .element:
                    TextField("Element", text: $model.searchElement, prompt: Text("The element’s name"))
                        .font(.code(12))
                        .onSubmit { Task { await model.search() } }
                        .accessibilityLabel("Element to find similar elements to")
                case .vector:
                    Spacer()
                }
            }
            if model.searchMode == .vector {
                RedisModuleTextArea(text: $model.searchVector, placeholder: "The vector’s numbers, separated by commas or spaces", minHeight: 50)
                    .frame(maxHeight: 90)
            }
            HStack(spacing: 8) {
                Text("Results:").foregroundStyle(Theme.textSecondary)
                TextField("Count", text: $model.searchCountText).frame(width: 60).accessibilityLabel("Number of results")
                Text("Filter:").foregroundStyle(Theme.textSecondary)
                TextField("Filter", text: $model.searchFilter, prompt: Text(".age > 2 and .breed == \"pug\""))
                    .font(.code(12))
                    .onSubmit { Task { await model.search() } }
                    .accessibilityLabel("Filter expression")
                Button("Find Similar") { Task { await model.search() } }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(model.searchProblem != nil)
                    .help(model.searchProblem ?? "Find the most similar elements")
                if model.matches != nil {
                    Button("Clear") { model.clearSearch() }
                }
            }
        }
        .font(.db(12))
        .controlSize(.small)
        .padding(10)
        .background(Theme.surface)
    }

    @ViewBuilder private var results: some View {
        if let matches = model.matches {
            if matches.isEmpty {
                EmptyStateView(symbol: "sparkle.magnifyingglass", title: "Nothing Similar Found",
                               message: model.searchFilter.isEmpty ? "The set has no elements to compare." : "No element passes the filter.")
                    .background(Theme.surface)
            } else {
                Table(matches.enumerated().map { Row(rank: $0.offset + 1, match: $0.element) }) {
                    TableColumn("#") { row in Text("\(row.rank)").monospacedDigit().foregroundStyle(Theme.textTertiary) }
                        .width(min: 24, ideal: 34, max: 50)
                    TableColumn("Element") { row in Text(model.shownName(row.match.element)).font(.code(12, .medium)).lineLimit(1) }
                        .width(min: 100, ideal: 180)
                    TableColumn("Similarity") { row in
                        Text(row.match.score.map { $0.formatted(.number.precision(.fractionLength(4))) } ?? "—").monospacedDigit()
                            .help("From 0 to 1: 1 is the same direction")
                    }
                    .width(min: 70, ideal: 90)
                    TableColumn("Attributes") { row in
                        Text(RedisVectorSetModel.attributesSummary(row.match.attributes)).font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    }
                    .width(min: 100, ideal: 260)
                }
                .font(.db(12))
                .contextMenu(forSelectionType: Int.self) { ranks in
                    if let rank = ranks.first, matches.indices.contains(rank - 1) {
                        let name = matches[rank - 1].element
                        Button("Show Element") {
                            model.pane = .elements
                            model.selection = [name]
                            Task { await model.showDetail(of: name) }
                        }
                        Button("Find Elements Similar to This One") { Task { await model.findSimilar(to: name) } }
                        Button("Copy Element Name") { model.copy(model.shownName(name), saying: "the element’s name") }
                    }
                }
            }
        } else {
            EmptyStateView(symbol: "sparkle.magnifyingglass", title: "Find Similar Elements",
                           message: "Search by one of the set’s elements or by a vector. A filter narrows the results by attributes.")
                .background(Theme.surface)
        }
    }
}
