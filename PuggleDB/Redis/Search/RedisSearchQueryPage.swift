import AppKit
import PuggleDBKit
import SwiftUI

/// One index's query page: the editor (or the index's Query Library) over the results, with the visual query
/// builder, or the index's details, docked on the right.
struct RedisSearchQueryPage: View {
    let model: RedisSearchModel
    let app: AppModel

    var body: some View {
        HSplitView {
            VSplitView {
                VStack(spacing: 0) {
                    RedisSearchEditorBar(model: model, app: app)
                    Divider()
                    switch model.queryPane {
                    case .editor: RedisCommandEditor(model: model.query)
                    case .library: RedisSearchLibrary(model: model, app: app)
                    }
                }
                .frame(minHeight: 110, idealHeight: 170, maxHeight: .infinity)
                RedisSearchResults(model: model)
                    .frame(minHeight: 160, idealHeight: 480, maxHeight: .infinity)
            }
            .frame(minWidth: 360, maxWidth: .infinity)
            switch model.sidePanel {
            case .builder?:
                RedisSearchBuilderPanel(model: model.builder)
                    .frame(minWidth: 330, idealWidth: 440, maxWidth: 640)
            case .details?:
                RedisSearchDetailsPanel(model: model, app: app, index: model.selectedIndex ?? "")
                    .frame(minWidth: 280, idealWidth: 360, maxWidth: 520)
            case nil:
                EmptyView()
            }
        }
    }
}

/// Over the editor: Editor or Library, then Explain, Profile, Save…, History and Run (or Stop).
private struct RedisSearchEditorBar: View {
    @Bindable var model: RedisSearchModel
    let app: AppModel
    @State private var showsHistory = false

    private var query: RedisSearchQueryModel { model.query }

    var body: some View {
        HStack(spacing: 8) {
            SegmentedPicker("Show", selection: $model.queryPane, options: [
                (value: RedisSearchModel.QueryPane.editor, label: "Editor"),
                (value: RedisSearchModel.QueryPane.library, label: libraryTitle),
            ])
            .labelsHidden()
            .layoutPriority(1)
            .help("The editor, or the index’s saved searches")
            Spacer(minLength: 8)
            ViewThatFits(in: .horizontal) {
                commands(labels: true)
                commands(labels: false)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 36)
        .background(Theme.bar)
    }

    private var libraryTitle: String {
        guard let index = model.selectedIndex else { return "Library" }
        let count = model.savedSearches(on: index, in: app.queries.library).count
        return count == 0 ? "Library" : "Library (\(count))"
    }

    private func commands(labels: Bool) -> some View {
        HStack(spacing: 6) {
            let explainable = query.explainableCommand != nil && !query.isRunning
            Button {
                query.explain()
            } label: {
                Label("Explain", systemImage: "list.bullet.indent")
            }
            .labelStyle(RedisSearchLabelStyle(showsTitle: labels))
            .controlSize(.small)
            .disabled(!explainable)
            .help(explainable ? "The server’s plan for the search at the cursor, without running it (⇧⌘E)" : "Explain needs an FT.SEARCH or FT.AGGREGATE in the editor")
            Button {
                query.profile()
            } label: {
                Label("Profile", systemImage: "stopwatch")
            }
            .labelStyle(RedisSearchLabelStyle(showsTitle: labels))
            .controlSize(.small)
            .disabled(!explainable)
            .help(explainable ? "Runs the search at the cursor and shows where the server spent its time (⌥⇧⌘E)" : "Profile needs an FT.SEARCH or FT.AGGREGATE in the editor")
            Button {
                (model.hostWindow?.windowController as? RedisWindowController)?.saveSearch(of: model)
            } label: {
                Label("Save", systemImage: "square.and.arrow.down")
            }
            .labelStyle(RedisSearchLabelStyle(showsTitle: labels))
            .controlSize(.small)
            .disabled(!model.canPerform(#selector(RedisWindowController.saveQuery(_:))))
            .help("Save the search in the Query Library (⌘S)")
            IconButton(symbol: "clock.arrow.circlepath", help: "Query History (⌘Y)", size: 24, iconSize: 12) { showsHistory = true }
                .popover(isPresented: $showsHistory, arrowEdge: .bottom) {
                    QueryHistoryList(queries: app.queries, kind: .redisSearch, database: String(RedisIndexes.database), collection: model.selectedIndex,
                                     hostWindow: model.hostWindow) { entry in
                        model.openHistoryEntry(entry)
                        showsHistory = false
                    }
                }
            if query.isRunning {
                Button {
                    query.stop()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .labelStyle(RedisSearchLabelStyle(showsTitle: labels))
                .controlSize(.small)
                .help("Stop (⌘.)")
            } else {
                Button {
                    query.runSelection()
                } label: {
                    Label("Run", systemImage: "play.fill")
                }
                .labelStyle(RedisSearchLabelStyle(showsTitle: labels))
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!query.hasCommands)
                .help("Run the command at the cursor, or the selected ones (⌘↩); Run All runs every one (⇧⌘↩)")
            }
        }
        .fixedSize()
    }
}

extension RedisSearchModel {
    /// Puts a history entry back: its command in the editor, and its builder state in the builder.
    func openHistoryEntry(_ entry: QueryHistory.Entry) {
        guard case .redisSearch(let search) = entry.body else { return }
        if search.index != selectedIndex, allNames.contains(search.index) { show(index: search.index) }
        queryPane = .editor
        query.replaceText(search.command)
        if let data = search.builder, let decoded = try? RedisQueryBuilder.decode(data) {
            builder.replace(with: decoded)
            sidePanel = .builder
        }
    }
}
