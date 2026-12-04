import AppKit
import PuggleDBKit
import SwiftUI

/// The index's Query Library: its saved searches (PuggleDB saved queries on the index), and for a sample dataset's
/// index, the searches worth trying on it. Each can be loaded into the editor (a search built in the builder reopens
/// in the builder), run as it is, renamed or deleted; clicking one shows its command.
struct RedisSearchLibrary: View {
    let model: RedisSearchModel
    let app: AppModel
    @State private var filter = ""
    @State private var expanded: String?

    private var index: String { model.selectedIndex ?? "" }

    private var saved: [SavedQuery] {
        model.savedSearches(on: index, in: app.queries.library).filter(matches)
    }

    private var samples: [RedisSearchSampleSearch] {
        RedisSearchLibrary.sampleSearches(for: index, info: model.info(named: index)).filter { search in
            filter.isEmpty || [search.title, search.summary, search.builder.line].contains { $0.range(of: filter, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }

    private func matches(_ query: SavedQuery) -> Bool {
        filter.isEmpty || [query.name, query.body.text].contains { $0.range(of: filter, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                PostgresSearchField(text: $filter, placeholder: "Filter Searches", width: 200)
                Spacer()
                Text("Save the editor’s search, or the builder’s, with Save (⌘S).")
                    .font(.db(11))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            Divider()
            if saved.isEmpty && samples.isEmpty {
                EmptyStateView(symbol: "books.vertical", title: filter.isEmpty ? "No Saved Searches Yet" : "No Search Matches",
                               message: filter.isEmpty ? "Searches you save on “\(index)” are kept here, ready to load or run again." : nil)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        if !saved.isEmpty {
                            sectionTitle("Saved Searches")
                            ForEach(saved) { query in
                                if case .redisSearch(let search) = query.body {
                                    row(id: query.id.uuidString, title: query.name, subtitle: query.modified.formatted(date: .abbreviated, time: .shortened),
                                        command: search.command, badge: search.builder == nil ? "Saved" : "Built", isSample: false,
                                        load: { load(search, savedQueryID: query.id) },
                                        run: { run(search) },
                                        rename: { rename(query) },
                                        delete: { delete(query) })
                                }
                            }
                        }
                        if !samples.isEmpty {
                            sectionTitle("Sample Searches")
                            ForEach(samples) { sample in
                                row(id: "sample:" + sample.id, title: sample.title, subtitle: sample.summary, command: sample.builder.formattedLines().joined(separator: "\n"),
                                    badge: "Sample", isSample: true,
                                    load: { loadSample(sample) },
                                    run: { model.query.run(sample.builder) },
                                    rename: nil, delete: nil)
                            }
                        }
                    }
                    .padding(10)
                }
            }
        }
        .background(Theme.surface)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.db(11, .semibold))
            .foregroundStyle(Theme.textSecondary)
            .padding(.top, 4)
    }

    private func row(id: String, title: String, subtitle: String, command: String, badge: String, isSample: Bool, load: @escaping () -> Void,
                     run: @escaping () -> Void, rename: (() -> Void)?, delete: (() -> Void)?) -> some View {
        let isExpanded = expanded == id
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Theme.textTertiary)
                    .frame(width: 12)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(title).font(.db(12.5, .semibold)).foregroundStyle(Theme.textPrimary).lineLimit(1)
                        PostgresBadge(text: badge, color: isSample ? Theme.success : Theme.accentText)
                    }
                    Text(subtitle).font(.db(11)).foregroundStyle(Theme.textTertiary).lineLimit(1)
                }
                Spacer(minLength: 6)
                Button("Load", action: load)
                    .controlSize(.small)
                    .help("Put the search in the editor (a built one opens in the builder too)")
                Button {
                    run()
                } label: {
                    Image(systemName: "play.fill")
                }
                .controlSize(.small)
                .disabled(model.query.isRunning)
                .help("Run it as it is, without changing the editor")
                .accessibilityLabel("Run \(title)")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .onTapGesture { expanded = isExpanded ? nil : id }
            .contextMenu {
                Button("Load", action: load)
                Button("Run", action: run)
                Button("Copy Command") { RedisSearchStyle.copy(command) }
                if let rename {
                    Divider()
                    Button("Rename…", action: rename)
                }
                if let delete {
                    Button("Delete…", role: .destructive, action: delete)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(title)
            .accessibilityAction(named: isExpanded ? "Hide the command" : "Show the command") { expanded = isExpanded ? nil : id }
            if isExpanded {
                Divider()
                RedisSearchCommandText(text: command)
                    .frame(height: min(CGFloat(command.components(separatedBy: "\n").count) * 16 + 18, 160))
                    .padding(.horizontal, 6)
            }
        }
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.canvas))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.divider))
    }

    // MARK: Actions

    private func load(_ search: RedisSavedSearch, savedQueryID: UUID) {
        model.load(search, savedQueryID: savedQueryID)
        if let tab = model.connection.workspace?.tab(of: model) { tab.savedQueryID = savedQueryID }
    }

    private func loadSample(_ sample: RedisSearchSampleSearch) {
        model.builder.replace(with: sample.builder)
        model.useInEditor(sample.builder.line)
        model.sidePanel = .builder
    }

    private func run(_ search: RedisSavedSearch) {
        let built = search.builder.flatMap { try? RedisQueryBuilder.decode($0) }
        model.query.run(text: search.command, builder: built)
    }

    private func rename(_ query: SavedQuery) {
        Task {
            guard let name = await askForText("Rename “\(query.name)”", "The saved search keeps its command.", value: query.name, action: "Rename",
                                              over: model.hostWindow)?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return }
            var renamed = query
            renamed.name = name
            app.queries.save(renamed)
        }
    }

    private func delete(_ query: SavedQuery) {
        Task {
            guard await ask("Delete the saved search “\(query.name)”?", "The index and its documents aren’t touched.", action: "Delete", destructive: true,
                            over: model.hostWindow) else { return }
            app.queries.edit { $0.remove([query.id]) }
            if model.savedQueryID == query.id { model.savedQueryID = nil }
        }
    }

    // MARK: Samples

    /// The sample searches for an index made from a sample dataset (perhaps under a namespace), when its fields are the
    /// dataset's.
    static func sampleSearches(for index: String, info: RedisIndexInfo?) -> [RedisSearchSampleSearch] {
        for dataset in RedisSearchSampleData.datasets where index.hasSuffix(dataset.index.name) {
            let namespace = String(index.dropLast(dataset.index.name.count))
            let names = Set((info?.fields ?? []).map(\.name))
            guard dataset.index.fields.allSatisfy({ names.contains($0.name) }) else { continue }
            return dataset.namespaced(namespace).sampleSearches
        }
        return []
    }
}
