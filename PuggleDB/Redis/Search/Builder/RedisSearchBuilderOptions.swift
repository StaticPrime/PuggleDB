import AppKit
import PuggleDBKit
import SwiftUI

/// FT.SEARCH's options: the fields to return, the sort (sortable fields only, or the vector search's distance), the
/// page, the flags (WITHSCORES, NOCONTENT, VERBATIM, NOSTOPWORDS, INORDER), and under More Options SLOP, LANGUAGE,
/// SCORER, HIGHLIGHT, SUMMARIZE, TIMEOUT and DIALECT.
struct RedisSearchBuilderSearchOptions: View {
    let model: RedisSearchBuilderModel
    @State private var showsMore = false
    @State private var offset = ""
    @State private var limit = ""
    @State private var slop = ""
    @State private var timeout = ""

    private var options: RedisQueryBuilderOptions { model.builder.options }

    private func change(_ name: String = "Change Option", _ change: @escaping (inout RedisQueryBuilderOptions) -> Void) {
        model.edit(name) { change(&$0.options) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            row("Return") {
                VStack(alignment: .leading, spacing: 4) {
                    RedisSearchFlow(spacing: 4) {
                        if options.returnFields.isEmpty {
                            Text(options.noContent ? "Keys only (NOCONTENT)" : "Every field").font(.db(11.5)).foregroundStyle(Theme.textTertiary)
                        }
                        ForEach(Array(options.returnFields.enumerated()), id: \.offset) { index, item in
                            RedisSearchChip(text: item.alias.map { "\(item.field) as \($0)" } ?? item.field) {
                                change("Remove Field") { $0.returnFields.remove(at: index) }
                            }
                        }
                        Menu {
                            ForEach(returnChoices, id: \.self) { name in
                                Button(name) { change("Return Field") { $0.returnFields.append(RedisQueryBuilderReturnField(field: name)) } }
                            }
                        } label: {
                            Image(systemName: "plus")
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .disabled(returnChoices.isEmpty)
                        .help("Return only some fields (RETURN)")
                        .accessibilityLabel("Add a field to return")
                    }
                }
            }
            row("Sort by") {
                HStack(spacing: 6) {
                    Picker("Sort by", selection: Binding(get: { options.sortBy?.field ?? "" }, set: { name in
                        change("Change Sort") { $0.sortBy = name.isEmpty ? nil : RedisQueryBuilderSort(field: name, ascending: $0.sortBy?.ascending ?? true) }
                    })) {
                        Text("Relevance").tag("")
                        ForEach(model.builder.sortChoices(fields: model.fields), id: \.self) { Text($0).tag($0) }
                        if let current = options.sortBy?.field, !current.isEmpty, !model.builder.sortChoices(fields: model.fields).contains(current) {
                            Text(current).tag(current)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .help("Only SORTABLE fields (and the vector search’s distance) are offered")
                    if options.sortBy != nil {
                        Picker("Order", selection: Binding(get: { options.sortBy?.ascending ?? true }, set: { ascending in
                            change("Change Sort") { $0.sortBy?.ascending = ascending }
                        })) {
                            Text("Ascending").tag(true)
                            Text("Descending").tag(false)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                        .fixedSize()
                    }
                }
            }
            row("Page") {
                HStack(spacing: 5) {
                    Text("from").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    RedisSearchNumberField(placeholder: "0", text: $offset, width: 56) { commitPage() }
                    Text("show").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    RedisSearchNumberField(placeholder: "10", text: $limit, width: 56) { commitPage() }
                }
                .help("LIMIT offset count")
            }
            RedisSearchFlow(spacing: 10) {
                flag("With scores", "Each document’s score (WITHSCORES)", \.withScores)
                flag("Keys only", "Only the keys, no fields (NOCONTENT)", \.noContent)
                flag("Verbatim", "Don’t stem words (VERBATIM)", \.verbatim)
                flag("Keep stop words", "Don’t ignore words like “the” (NOSTOPWORDS)", \.noStopwords)
                flag("In order", "A phrase’s words must be in order (INORDER)", \.inOrder)
            }
            DisclosureGroup(isExpanded: $showsMore) {
                VStack(alignment: .leading, spacing: 8) {
                    row("Slop") {
                        RedisSearchNumberField(placeholder: "0", text: $slop, width: 56) { commitMore() }
                            .help("How many words may come between a phrase’s words (SLOP)")
                    }
                    row("Language") {
                        Picker("Language", selection: Binding(get: { options.language ?? "" }, set: { value in change { $0.language = value.isEmpty ? nil : value } })) {
                            Text("The index’s").tag("")
                            ForEach(RedisQueryBuilderOptions.languages, id: \.self) { Text($0.capitalized).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    row("Scorer") {
                        Picker("Scorer", selection: Binding(get: { options.scorer ?? "" }, set: { value in change { $0.scorer = value.isEmpty ? nil : value } })) {
                            Text("The server’s").tag("")
                            ForEach(RedisQueryBuilderOptions.scorers, id: \.self) { Text($0).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    row("Highlight") { highlight }
                    row("Summarize") { summarize }
                    row("Time limit") {
                        HStack(spacing: 4) {
                            RedisSearchNumberField(placeholder: "server’s", text: $timeout, width: 70) { commitMore() }
                            Text("ms").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                        }
                    }
                    row("Dialect") {
                        HStack(spacing: 6) {
                            Picker("Dialect", selection: Binding(get: { options.dialect }, set: { value in change { $0.dialect = value } })) {
                                ForEach(1...4, id: \.self) { Text("\($0)").tag($0) }
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .controlSize(.small)
                            .fixedSize()
                            if model.builder.effectiveDialect != options.dialect {
                                Text("written as \(model.builder.effectiveDialect)").font(.db(10.5)).foregroundStyle(Theme.textTertiary)
                            }
                        }
                    }
                }
                .padding(.top, 6)
            } label: {
                Text("More Options").font(.db(11.5, .medium))
            }
        }
        .onAppear(perform: load)
        .onChange(of: options) { _, _ in load() }
        .onChange(of: offset) { _, _ in commitPage() }
        .onChange(of: limit) { _, _ in commitPage() }
        .onChange(of: slop) { _, _ in commitMore() }
        .onChange(of: timeout) { _, _ in commitMore() }
    }

    /// The fields RETURN can add: the index's fields not yet returned, and the vector search's distance.
    private var returnChoices: [String] {
        var names = model.fields.filter { $0.type != .vector }.map(\.name)
        if let search = model.builder.vectorSearch, search.isEnabled { names.append(search.scoreName) }
        let returned = Set(options.returnFields.map(\.field))
        return names.filter { !returned.contains($0) }
    }

    private var textFields: [String] { model.fields.filter { $0.type == .text }.map(\.name) }

    private var highlight: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Mark matched words", isOn: Binding(get: { options.highlight != nil }, set: { on in
                change("Change Highlight") { $0.highlight = on ? RedisQueryBuilderHighlight() : nil }
            }))
            .toggleStyle(.checkbox)
            .font(.db(11.5))
            if let highlight = options.highlight {
                fieldChips(highlight.fields, all: "in every TEXT field") { fields in change("Change Highlight") { $0.highlight?.fields = fields } }
                HStack(spacing: 4) {
                    tagField("<b>", highlight.openTag) { value in change("Change Highlight") { $0.highlight?.openTag = value } }
                    Text("…").foregroundStyle(Theme.textTertiary)
                    tagField("</b>", highlight.closeTag) { value in change("Change Highlight") { $0.highlight?.closeTag = value } }
                }
            }
        }
    }

    private var summarize: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Fragments instead of whole fields", isOn: Binding(get: { options.summarize != nil }, set: { on in
                change("Change Summarize") { $0.summarize = on ? RedisQueryBuilderSummarize() : nil }
            }))
            .toggleStyle(.checkbox)
            .font(.db(11.5))
            if let summarize = options.summarize {
                fieldChips(summarize.fields, all: "of every TEXT field") { fields in change("Change Summarize") { $0.summarize?.fields = fields } }
                HStack(spacing: 6) {
                    integerField("frags", summarize.fragments) { value in change("Change Summarize") { $0.summarize?.fragments = value } }
                    integerField("words", summarize.length) { value in change("Change Summarize") { $0.summarize?.length = value } }
                    tagField("separator", summarize.separator) { value in change("Change Summarize") { $0.summarize?.separator = value } }
                }
            }
        }
    }

    private func fieldChips(_ fields: [String], all: String, set: @escaping ([String]) -> Void) -> some View {
        RedisSearchFlow(spacing: 4) {
            if fields.isEmpty { Text(all).font(.db(11)).foregroundStyle(Theme.textTertiary) }
            ForEach(fields, id: \.self) { name in
                RedisSearchChip(text: name) { set(fields.filter { $0 != name }) }
            }
            Menu {
                ForEach(textFields.filter { !fields.contains($0) }, id: \.self) { name in
                    Button(name) { set(fields + [name]) }
                }
            } label: {
                Image(systemName: "plus")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(textFields.allSatisfy { fields.contains($0) })
            .accessibilityLabel("Add a TEXT field")
        }
    }

    private func tagField(_ placeholder: String, _ value: String?, set: @escaping (String?) -> Void) -> some View {
        TextField(placeholder, text: Binding(get: { value ?? "" }, set: { set($0.isEmpty ? nil : $0) }))
            .textFieldStyle(.roundedBorder)
            .font(.code(11))
            .frame(width: 70)
    }

    private func integerField(_ placeholder: String, _ value: Int?, set: @escaping (Int?) -> Void) -> some View {
        TextField(placeholder, text: Binding(get: { value.map(String.init) ?? "" }, set: { set(Int($0)) }))
            .textFieldStyle(.roundedBorder)
            .font(.code(11))
            .frame(width: 54)
    }

    private func flag(_ title: String, _ help: String, _ keyPath: WritableKeyPath<RedisQueryBuilderOptions, Bool>) -> some View {
        Toggle(title, isOn: Binding(get: { options[keyPath: keyPath] }, set: { on in change { $0[keyPath: keyPath] = on } }))
            .toggleStyle(.checkbox)
            .font(.db(11.5))
            .help(help)
    }

    private func row<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.db(11.5))
                .foregroundStyle(Theme.textSecondary)
                .frame(width: 66, alignment: .trailing)
            content()
            Spacer(minLength: 0)
        }
    }

    private func load() {
        if Int(offset) != options.offset { offset = String(options.offset) }
        if Int(limit) != options.limit { limit = String(options.limit) }
        if Int(slop) != options.slop { slop = options.slop.map(String.init) ?? "" }
        if Int(timeout) != options.timeout { timeout = options.timeout.map(String.init) ?? "" }
    }

    private func commitPage() {
        guard let newOffset = Int(offset.isEmpty ? "0" : offset), let newLimit = Int(limit.isEmpty ? "10" : limit) else { return }
        guard newOffset != options.offset || newLimit != options.limit else { return }
        change("Change Page") {
            $0.offset = newOffset
            $0.limit = newLimit
        }
    }

    private func commitMore() {
        let newSlop = Int(slop)
        let newTimeout = Int(timeout)
        guard newSlop != options.slop || newTimeout != options.timeout else { return }
        change {
            $0.slop = newSlop
            $0.timeout = newTimeout
        }
    }
}

/// FT.AGGREGATE's options: VERBATIM, ADDSCORES, SCORER, TIMEOUT, WITHCURSOR (rows per batch, idle time) and DIALECT.
struct RedisSearchBuilderAggregateOptions: View {
    let model: RedisSearchBuilderModel

    private var options: RedisAggregateOptions { model.builder.aggregateOptions }

    private func change(_ change: @escaping (inout RedisAggregateOptions) -> Void) {
        model.edit("Change Option") { change(&$0.aggregateOptions) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            RedisSearchFlow(spacing: 10) {
                Toggle("Verbatim", isOn: Binding(get: { options.verbatim }, set: { on in change { $0.verbatim = on } }))
                    .help("Don’t stem words (VERBATIM)")
                Toggle("Add scores", isOn: Binding(get: { options.addScores }, set: { on in change { $0.addScores = on } }))
                    .help("Each document’s score as __score (ADDSCORES)")
                Toggle("Read in batches", isOn: Binding(get: { options.cursor != nil }, set: { on in
                    change { $0.cursor = on ? RedisAggregateCursorOptions(count: 100) : nil }
                }))
                .help("Read the rows with a cursor, a batch at a time (WITHCURSOR)")
            }
            .toggleStyle(.checkbox)
            .font(.db(11.5))
            if let cursor = options.cursor {
                HStack(spacing: 6) {
                    Text("Rows per batch").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    TextField("100", text: Binding(get: { cursor.count.map(String.init) ?? "" }, set: { value in change { $0.cursor?.count = Int(value) } }))
                        .textFieldStyle(.roundedBorder).font(.code(11)).frame(width: 60)
                    Text("idle up to").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    TextField("server’s", text: Binding(get: { cursor.maxIdle.map(String.init) ?? "" }, set: { value in change { $0.cursor?.maxIdle = Int(value) } }))
                        .textFieldStyle(.roundedBorder).font(.code(11)).frame(width: 70)
                    Text("ms").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                }
            }
            HStack(spacing: 8) {
                Picker("Scorer", selection: Binding(get: { options.scorer ?? "" }, set: { value in change { $0.scorer = value.isEmpty ? nil : value } })) {
                    Text("Server’s scorer").tag("")
                    ForEach(RedisQueryBuilderOptions.scorers, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                TextField("time limit (ms)", text: Binding(get: { options.timeout.map(String.init) ?? "" }, set: { value in change { $0.timeout = Int(value) } }))
                    .textFieldStyle(.roundedBorder).font(.code(11)).frame(width: 110)
                Picker("Dialect", selection: Binding(get: { options.dialect }, set: { value in change { $0.dialect = value } })) {
                    ForEach(1...4, id: \.self) { Text("Dialect \($0)").tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
    }
}
