import AppKit
import PuggleDBKit
import SwiftUI

/// A Search tab: a logical database's search indexes, a query on one of them, and its results (Search area). The
/// header says where it is and holds the page's commands; under it, the index list (or a welcome, with no indexes
/// yet) or one index's query page. A server without search, and databases other than 0, say why there's nothing.
struct RedisSearchView: View {
    let model: RedisSearchModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            if let busy = model.busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(busy).font(.db(12)).foregroundStyle(Theme.textSecondary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Theme.bar)
                Divider()
            }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.surface)
        .task(id: TaskKey(available: model.availability == .available, session: model.connection.session != nil)) {
            model.listIfNeeded()
        }
    }

    private struct TaskKey: Hashable {
        let available: Bool
        let session: Bool
    }

    private var header: some View {
        let item: (symbol: String, name: String)? = model.page == .query ? model.selectedIndex.map { ("text.magnifyingglass", $0) } : nil
        return RedisToolHeader(connection: model.connection, database: model.database, item: item, tool: "Search") {
            ViewThatFits(in: .horizontal) {
                commands(labels: true)
                commands(labels: false)
            }
        }
    }

    @ViewBuilder private func commands(labels: Bool) -> some View {
        if model.availability == .available {
            switch model.page {
            case .indexes: RedisSearchListCommands(model: model, app: app, labels: labels)
            case .query: RedisSearchQueryCommands(model: model, labels: labels)
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch model.availability {
        case .connecting:
            VStack(spacing: 10) {
                ProgressView()
                Text("Connecting to “\(model.connection.name)”…").font(.db(12.5)).foregroundStyle(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            EmptyStateView(symbol: "bolt.horizontal.circle", title: "Not Connected", message: message, buttonTitle: "Reconnect") {
                model.connection.start()
            }
        case .noSearch:
            EmptyStateView(symbol: "text.magnifyingglass", title: "Search Isn’t Available",
                           message: "This server doesn’t include search, so it has no indexes to list or query. Redis 8 has search built in; older servers need the search module loaded.")
        case .otherDatabase:
            EmptyStateView(symbol: "cylinder", title: "Search Indexes Live in Database 0",
                           message: "Redis keeps search indexes in database 0, and they read only its keys. This tab is on db\(model.database).",
                           buttonTitle: "Show Database 0") {
                if let workspace = model.connection.workspace, let tab = workspace.tab(of: model) {
                    workspace.switchDatabase(of: tab, to: RedisIndexes.database)
                }
            }
        case .available:
            switch model.page {
            case .indexes: indexes
            case .query: RedisSearchQueryPage(model: model, app: app)
            }
        }
    }

    @ViewBuilder private var indexes: some View {
        if !model.hasListed {
            VStack(spacing: 10) {
                ProgressView()
                Text("Listing the search indexes…").font(.db(12.5)).foregroundStyle(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = model.listError {
            EmptyStateView(symbol: "exclamationmark.triangle", title: "The Indexes Couldn’t Be Listed", message: error, buttonTitle: "Try Again") {
                model.listIndexes()
            }
        } else if model.allNames.isEmpty {
            RedisSearchWelcome(model: model, app: app)
        } else {
            RedisSearchIndexList(model: model, app: app)
        }
    }
}

/// The index list's commands: the filter, New Index ▾, Refresh and the details' switch.
private struct RedisSearchListCommands: View {
    @Bindable var model: RedisSearchModel
    let app: AppModel
    let labels: Bool

    var body: some View {
        HStack(spacing: 6) {
            if !model.allNames.isEmpty {
                PostgresSearchField(text: $model.filter, placeholder: "Filter Indexes", width: labels ? 170 : 120)
            }
            RedisSearchNewIndexMenu(model: model, app: app, labels: labels)
            IconButton(symbol: "arrow.clockwise", help: "Refresh the List (⌘R)", size: 24, iconSize: 12) { model.listIndexes() }
            Toggle(isOn: $model.showsListDetails) {
                Label("Details", systemImage: "sidebar.right")
            }
            .labelStyle(RedisSearchLabelStyle(showsTitle: labels))
            .toggleStyle(.button)
            .controlSize(.small)
            .disabled(model.allNames.isEmpty)
            .help("Show or Hide the Selected Index’s Details")
        }
        .fixedSize()
    }
}

/// New Index ▾: From Existing Keys…, Empty…, Sample Data….
struct RedisSearchNewIndexMenu: View {
    let model: RedisSearchModel
    let app: AppModel
    var labels = true

    var body: some View {
        Menu {
            Button("From Existing Keys…") { RedisSearchWizard.show(.fromKeys, for: model, app: app) }
            Button("Empty…") { RedisSearchWizard.show(.empty, for: model, app: app) }
            Divider()
            Button("Sample Data…") { RedisSearchSampleSheet.show(for: model) }
        } label: {
            Label("New Index", systemImage: "plus")
        }
        .labelStyle(RedisSearchLabelStyle(showsTitle: labels))
        .menuStyle(.borderedButton)
        .controlSize(.small)
        .fixedSize()
        .disabled(!model.canChange)
        .help(model.connection.isReadOnly ? "The connection is read-only, so no index can be made." : "Make a search index from keys, by hand, or with sample data")
    }
}

/// The query page's commands: back to the indexes, the index picker, and the details' and the builder's switches.
private struct RedisSearchQueryCommands: View {
    let model: RedisSearchModel
    let labels: Bool

    var body: some View {
        HStack(spacing: 6) {
            Button {
                model.showIndexList()
            } label: {
                Label("Indexes", systemImage: "chevron.left")
            }
            .labelStyle(RedisSearchLabelStyle(showsTitle: labels))
            .controlSize(.small)
            .help("Back to Every Index")
            Menu {
                ForEach(model.allNames, id: \.self) { name in
                    Button {
                        model.show(index: name)
                    } label: {
                        if name == model.selectedIndex { Label(name.isEmpty ? "(empty name)" : name, systemImage: "checkmark") } else { Text(name.isEmpty ? "(empty name)" : name) }
                    }
                }
            } label: {
                Text(model.selectedIndex ?? "Index").font(.code(11.5))
            }
            .menuStyle(.borderedButton)
            .controlSize(.small)
            .fixedSize()
            .help("Query Another Index")
            Toggle(isOn: Binding(get: { model.sidePanel == .details }, set: { _ in model.toggleDetails() })) {
                Label("Details", systemImage: "info.circle")
            }
            .labelStyle(RedisSearchLabelStyle(showsTitle: labels))
            .toggleStyle(.button)
            .controlSize(.small)
            .help("Show or Hide the Index’s Details")
            Toggle(isOn: Binding(get: { model.sidePanel == .builder }, set: { _ in model.toggleBuilder() })) {
                Label("Visual Query Builder", systemImage: "rectangle.righthalf.inset.filled")
            }
            .labelStyle(RedisSearchLabelStyle(showsTitle: labels))
            .toggleStyle(.button)
            .controlSize(.small)
            .help("Show or Hide the Visual Query Builder (⌘B)")
        }
        .fixedSize()
    }
}

/// What a database with no indexes shows: what search does, and the ways to start.
private struct RedisSearchWelcome: View {
    let model: RedisSearchModel
    let app: AppModel

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: "text.magnifyingglass")
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)
                VStack(spacing: 6) {
                    Text("Search Your Keys")
                        .font(.db(20, .bold))
                        .foregroundStyle(Theme.textPrimary)
                    Text("A search index reads hashes or JSON documents with a prefix and keeps them searchable as they change: by words, exact values, ranges, places and similar vectors.")
                        .font(.db(13))
                        .foregroundStyle(Theme.textSecondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 520)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 190, maximum: 260), spacing: 12)], spacing: 12) {
                    tile("textformat", "Full-text search", "Words, phrases, prefixes and fuzzy matches, ranked by relevance.")
                    tile("tag", "Exact matches", "Tags, numbers and ranges, for filters as precise as you need.")
                    tile("point.3.connected.trianglepath.dotted", "Vector search", "Nearest neighbors of an embedding, alone or with filters.")
                    tile("mappin.and.ellipse", "Places", "Everything within a radius of a point, or inside a shape.")
                }
                .frame(maxWidth: 560)
                HStack(spacing: 10) {
                    Button("Try Sample Data…") { RedisSearchSampleSheet.show(for: model) }
                        .controlSize(.large)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                    Button("New Index from Keys…") { RedisSearchWizard.show(.fromKeys, for: model, app: app) }
                        .controlSize(.large)
                    Button("Empty Index…") { RedisSearchWizard.show(.empty, for: model, app: app) }
                        .controlSize(.large)
                }
                .disabled(!model.canChange)
                if model.connection.isReadOnly {
                    Text("The connection is read-only, so no index can be made here.")
                        .font(.db(11.5))
                        .foregroundStyle(Theme.textTertiary)
                }
            }
            .padding(32)
            .frame(maxWidth: .infinity)
        }
    }

    private func tile(_ symbol: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 16))
                .foregroundStyle(Theme.accent)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.db(12.5, .semibold)).foregroundStyle(Theme.textPrimary)
                Text(text).font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.canvas))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.divider))
    }
}
