import AppKit
import Observation
import PuggleDBKit
import SwiftUI

/// Show Dependencies: what an object uses, or what uses it, followed as far as it goes. Each row opens to what it uses
/// (or what uses it) in turn, read as it's opened (`RelationalScripting.dependencies`); an object met again higher up
/// isn't followed twice. Reveal in Sidebar (or Return, or a double-click) shows the selected object in the explorer.
/// The note says what the lists can't show: references made in dynamic SQL.
enum RelationalDependenciesSheet {
    static func present(for target: RelationalDefinitionTarget, named name: String, connection: RelationalOpenConnection, window: RelationalWindowController) {
        let model = RelationalDependenciesModel(root: target, name: name, connection: connection, window: window)
        RelationalDependenciesModel.shown = model
        RelationalSheet.present("Dependencies of \(name)", over: window.window, resizable: true) { closer in
            model.close = {
                closer.close()
                if RelationalDependenciesModel.shown === model { RelationalDependenciesModel.shown = nil }
            }
            return RelationalDependenciesView(model: model)
        }
        Task { await model.reload() }
    }
}

/// The Show Dependencies sheet's tree, as far as it's been opened.
@Observable
final class RelationalDependenciesModel {
    /// Which way the tree follows references.
    enum Direction: String, CaseIterable, Identifiable {
        case usedBy = "What Uses It"
        case uses = "What It Uses"
        var id: String { rawValue }
    }

    /// One row: an object at a depth in the tree.
    struct Row: Identifiable, Hashable {
        /// The path of objects down to it, which names the row.
        let id: String
        let target: RelationalDefinitionTarget
        let depth: Int
        var isExpanded = false
        var isLoading = false
        /// It's one of the objects above it: it isn't followed again.
        var isRepeated = false
        /// It was opened and holds nothing.
        var isEmpty = false
    }

    /// The sheet being shown, for the self-test.
    static weak var shown: RelationalDependenciesModel?

    let root: RelationalDefinitionTarget
    let rootName: String
    let connection: RelationalOpenConnection
    weak var window: RelationalWindowController?
    var direction: Direction = .usedBy
    private(set) var rows: [Row] = []
    private(set) var note: String?
    private(set) var problem: String?
    /// Reading the first level (from the moment the sheet opens).
    private(set) var isLoading = true
    var selection: Row.ID?
    @ObservationIgnored var close: () -> Void = {}
    @ObservationIgnored private var cache: [String: RelationalDependencies] = [:]

    init(root: RelationalDefinitionTarget, name: String, connection: RelationalOpenConnection, window: RelationalWindowController?) {
        self.root = root
        rootName = name
        self.connection = connection
        self.window = window
    }

    private static func key(_ target: RelationalDefinitionTarget) -> String { String(describing: target) }

    /// The objects one level from a target, the way the tree goes.
    private func children(of target: RelationalDefinitionTarget) async throws -> [RelationalDefinitionTarget] {
        let key = Self.key(target)
        let found: RelationalDependencies
        if let cached = cache[key] {
            found = cached
        } else {
            guard let session = connection.session, let scripting = session.dialect as? any RelationalScripting else {
                throw DatabaseError.connection(message: "“\(connection.name)” isn’t connected.")
            }
            found = try await scripting.dependencies(of: target, session: session)
            cache[key] = found
            if note == nil { note = found.note }
        }
        return direction == .usedBy ? found.usedBy : found.uses
    }

    /// Reads the first level again, the way the tree goes now.
    func reload() async {
        isLoading = true
        defer { isLoading = false }
        problem = nil
        do {
            let found = try await children(of: root)
            rows = found.map { Row(id: Self.key(root) + "\u{1F}" + Self.key($0), target: $0, depth: 0, isRepeated: $0 == root) }
            selection = rows.first?.id
        } catch {
            rows = []
            problem = OpenConnection.message(error)
        }
    }

    /// Opens a row to what it uses (or what uses it), or closes it.
    func toggle(_ id: Row.ID) async {
        guard let index = rows.firstIndex(where: { $0.id == id }), !rows[index].isRepeated else { return }
        if rows[index].isExpanded {
            let depth = rows[index].depth
            var end = index + 1
            while end < rows.count, rows[end].depth > depth { end += 1 }
            rows.removeSubrange((index + 1)..<end)
            rows[index].isExpanded = false
            return
        }
        rows[index].isLoading = true
        let row = rows[index]
        let ancestors = ancestors(of: index) + [row.target, root]
        do {
            let found = try await children(of: row.target)
            guard let at = rows.firstIndex(where: { $0.id == id }) else { return }
            rows[at].isLoading = false
            rows[at].isExpanded = true
            rows[at].isEmpty = found.isEmpty
            let added = found.map { Row(id: row.id + "\u{1F}" + Self.key($0), target: $0, depth: row.depth + 1, isRepeated: ancestors.contains($0)) }
            rows.insert(contentsOf: added, at: at + 1)
        } catch {
            if let at = rows.firstIndex(where: { $0.id == id }) { rows[at].isLoading = false }
            problem = OpenConnection.message(error)
        }
    }

    /// The objects above a row.
    private func ancestors(of index: Int) -> [RelationalDefinitionTarget] {
        var found: [RelationalDefinitionTarget] = []
        var depth = rows[index].depth
        var at = index - 1
        while at >= 0, depth > 0 {
            if rows[at].depth < depth {
                found.append(rows[at].target)
                depth = rows[at].depth
            }
            at -= 1
        }
        return found
    }

    /// Shows the selected object in the explorer, and closes the sheet.
    func revealSelected() {
        guard let id = selection, let row = rows.first(where: { $0.id == id }), let window else { return }
        let connection = connection
        close()
        Task { await window.revealTarget(row.target, in: connection) }
    }
}

private struct RelationalDependenciesView: View {
    @Bindable var model: RelationalDependenciesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Dependencies of “\(model.rootName)”").font(.db(15, .bold))
                Picker("Show", selection: $model.direction) {
                    ForEach(RelationalDependenciesModel.Direction.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: model.direction) { Task { await model.reload() } }
            }
            .padding(16)
            Divider()
            Group {
                if model.isLoading {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let problem = model.problem, model.rows.isEmpty {
                    Text(problem).font(.db(12)).foregroundStyle(Theme.danger).padding(16).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                } else if model.rows.isEmpty {
                    EmptyStateView(symbol: "arrow.triangle.branch", title: model.direction == .usedBy ? "Nothing Uses It" : "It Uses Nothing",
                                   message: "As far as the server records it.")
                } else {
                    List(selection: $model.selection) {
                        ForEach(model.rows) { row in
                            RelationalDependencyRow(row: row) { Task { await model.toggle(row.id) } }
                                .tag(row.id)
                        }
                    }
                    .listStyle(.inset(alternatesRowBackgrounds: false))
                    .contextMenu(forSelectionType: RelationalDependenciesModel.Row.ID.self) { _ in
                        Button("Reveal in Sidebar") { model.revealSelected() }
                    } primaryAction: { _ in
                        model.revealSelected()
                    }
                    .onKeyPress(.rightArrow) {
                        guard let id = model.selection, model.rows.first(where: { $0.id == id })?.isExpanded == false else { return .ignored }
                        Task { await model.toggle(id) }
                        return .handled
                    }
                    .onKeyPress(.leftArrow) {
                        guard let id = model.selection, model.rows.first(where: { $0.id == id })?.isExpanded == true else { return .ignored }
                        Task { await model.toggle(id) }
                        return .handled
                    }
                }
            }
            .frame(minHeight: 260)
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                if let note = model.note {
                    Label(note, systemImage: "info.circle").font(.db(11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Spacer()
                    Button("Reveal in Sidebar") { model.revealSelected() }
                        .disabled(model.selection == nil)
                    Button("Done") { model.close() }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(14)
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 420, idealHeight: 480)
    }
}

/// A row of the dependencies tree: its triangle (unless it's met again higher up), and the object.
private struct RelationalDependencyRow: View {
    let row: RelationalDependenciesModel.Row
    let toggle: () -> Void

    var body: some View {
        HStack(spacing: 5) {
            Color.clear.frame(width: CGFloat(row.depth) * 16, height: 1)
            if row.isRepeated {
                Image(systemName: "arrow.uturn.up").font(.system(size: 9)).foregroundStyle(Theme.textTertiary).frame(width: 14)
                    .help("It’s higher up in the tree already")
            } else if row.isLoading {
                ProgressView().controlSize(.mini).frame(width: 14)
            } else {
                Button(action: toggle) {
                    Image(systemName: row.isExpanded ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(row.isEmpty ? Theme.textTertiary : Theme.textSecondary)
                        .frame(width: 14)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(row.isExpanded ? "Close" : "Open")
            }
            Text(RelationalExplorerNames.describe(row.target)).font(.db(12.5)).lineLimit(1).truncationMode(.middle)
            if row.isRepeated {
                Text("again").font(.db(11)).foregroundStyle(Theme.textTertiary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
