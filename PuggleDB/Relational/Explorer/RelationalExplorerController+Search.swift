import AppKit
import Observation
import PuggleDBKit

/// The explorer's search across every database of the window's connections (`RelationalExplorerTree.search`): what the
/// search field finds, connection by connection. A new text replaces the last search after a short pause.
@Observable
final class RelationalExplorerSearch {
    /// Where one connection's search stands.
    nonisolated enum State: Sendable {
        case searching
        case found([RelationalExplorerNode])
        case failed(String)
    }

    /// The most results a connection gives.
    static let limit = 200

    /// The text searched for.
    private(set) var text = ""
    /// Each connection's results, by connection; a connection that isn't connected has none.
    private(set) var states: [ConnectionProfile.ID: State] = [:]
    /// Bumped whenever the results change, so the explorer shows them.
    private(set) var revision = 0
    @ObservationIgnored private var task: Task<Void, Never>?

    /// Whether the explorer shows results rather than the tree.
    var isActive: Bool { !text.trimmingCharacters(in: .whitespaces).isEmpty }

    /// Searches the connected connections for `text` after `delay` (the field's typing pause), replacing the last
    /// search; empty text ends the search.
    func search(_ text: String, in connections: [RelationalOpenConnection], delay: Duration = .milliseconds(250)) {
        task?.cancel()
        self.text = text
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            states = [:]
            revision &+= 1
            return
        }
        let targets = connections.compactMap { connection in connection.session.map { (connection.id, $0, connection.explorerTree(for: $0)) } }
        states = Dictionary(uniqueKeysWithValues: targets.map { ($0.0, State.searching) })
        revision &+= 1
        let limit = Self.limit
        task = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await withTaskGroup(of: (ConnectionProfile.ID, Result<[RelationalExplorerNode], any Error>).self) { group in
                for (id, session, tree) in targets {
                    group.addTask {
                        do {
                            return (id, .success(try await tree.search(trimmed, session: session, limit: limit)))
                        } catch {
                            return (id, .failure(error))
                        }
                    }
                }
                for await (id, result) in group {
                    guard !Task.isCancelled, let self else { return }
                    switch result {
                    case .success(let nodes): self.states[id] = .found(nodes)
                    case .failure(is CancellationError): continue
                    case .failure(let error): self.states[id] = .failed(OpenConnection.message(error))
                    }
                    self.revision &+= 1
                }
            }
        }
    }

    /// Ends the search.
    func clear() {
        task?.cancel()
        text = ""
        states = [:]
        revision &+= 1
    }

    /// Waits for every connection's search to end (for the self-test and debug runs).
    func waitUntilDone(timeout: Duration = .seconds(10)) async {
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: timeout)
        while clock.now < end {
            if !states.values.contains(where: { if case .searching = $0 { true } else { false } }) { return }
            try? await Task.sleep(for: .milliseconds(30))
        }
    }
}

// MARK: The search field and the filter bar

extension RelationalExplorerController: NSSearchFieldDelegate {
    /// The search field over the tree: it searches every database as its text changes, Return (or ↓) goes to the
    /// results, and Escape ends the search.
    func configureSearchField() {
        searchField.placeholderString = "Search All Databases"
        searchField.controlSize = .regular
        searchField.font = .systemFont(ofSize: NSFont.systemFontSize)
        searchField.sendsSearchStringImmediately = false
        searchField.sendsWholeSearchString = false
        searchField.target = self
        searchField.action = #selector(searchChanged(_:))
        searchField.delegate = self
        searchField.setAccessibilityLabel("Search all databases")
        searchField.toolTip = workspace.kind == .sqlite ? "Find tables, views, indexes, triggers and columns in every database, attached ones too (⌥⌘F)"
            : workspace.kind == .mySQL ? "Find databases, tables, views, routines, events, triggers and columns in every database (⌥⌘F)"
            : "Find tables, views, routines, columns, schemas and principals in every database (⌥⌘F)"
    }

    /// The bar under the tree with the selected connection's filter, kept for the connection.
    func makeFilterBar() -> NSView {
        let bar = NSView()
        let line = NSBox()
        line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        filterField.translatesAutoresizingMaskIntoConstraints = false
        filterField.controlSize = .small
        filterField.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        filterField.placeholderString = "Filter"
        filterField.sendsSearchStringImmediately = true
        filterField.target = self
        filterField.action = #selector(filterChanged(_:))
        filterField.delegate = self
        filterField.setAccessibilityLabel("Filter the selected connection")
        filterField.toolTip = "Show only the names that have this text in them, among what’s been read; kept for the connection"
        if let cell = filterField.cell as? NSSearchFieldCell {
            cell.searchButtonCell?.image = NSImage(systemSymbolName: "line.3.horizontal.decrease.circle", accessibilityDescription: "Filter")
        }
        bar.addSubview(line)
        bar.addSubview(filterField)
        NSLayoutConstraint.activate([
            bar.heightAnchor.constraint(equalToConstant: 34),
            line.topAnchor.constraint(equalTo: bar.topAnchor),
            line.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            filterField.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 8),
            filterField.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -8),
            filterField.centerYAnchor.constraint(equalTo: bar.centerYAnchor, constant: 0.5),
        ])
        return bar
    }

    /// The connection the filter field is for: the explorer's selection's, else the window's only one.
    var filteredConnection: RelationalOpenConnection? {
        if let id = workspace.treeSelection?.connectionID { return workspace.connection(id) }
        return workspace.connections.count == 1 ? workspace.connections.first : nil
    }

    /// The filter field shows the selected connection's filter, and names it.
    func updateFilterField() {
        guard let connection = filteredConnection else {
            filterField.isEnabled = false
            filterField.placeholderString = "Filter"
            if !filterField.stringValue.isEmpty { filterField.stringValue = "" }
            return
        }
        filterField.isEnabled = true
        filterField.placeholderString = "Filter \(connection.name)"
        let text = RelationalExplorerFilters.text(for: connection.id)
        // Leave the field alone while it's being typed in.
        if filterField.currentEditor() == nil, filterField.stringValue != text { filterField.stringValue = text }
    }

    @objc func searchChanged(_ sender: NSSearchField) {
        search.search(sender.stringValue, in: workspace.connections)
    }

    @objc func filterChanged(_ sender: NSSearchField) {
        guard let connection = filteredConnection else { return }
        setFilter(sender.stringValue, for: connection.id)
    }

    /// Edit ▸ Find in Explorer (⌥⌘F), and ⌘F with the explorer focused: the search field, its text selected.
    func focusSearch() {
        guard !searchField.isHidden else { return }
        view.window?.makeFirstResponder(searchField)
        searchField.currentEditor()?.selectAll(nil)
    }

    /// The filter field, its text selected.
    func focusFilter() {
        guard !filterBar.isHidden, filterField.isEnabled else { return }
        view.window?.makeFirstResponder(filterField)
        filterField.currentEditor()?.selectAll(nil)
    }

    /// Searches for text as if it were typed in the field, at once (for debug runs and the self-test).
    func searchFor(_ text: String) {
        searchField.stringValue = text
        search.search(text, in: workspace.connections, delay: .zero)
    }

    /// Ends the search: the tree shows again.
    func clearSearch() {
        searchField.stringValue = ""
        search.clear()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.cancelOperation(_:)):
            if control === searchField, search.isActive {
                clearSearch()
            } else if control === filterField, let connection = filteredConnection {
                filterField.stringValue = ""
                setFilter("", for: connection.id)
            }
            view.window?.makeFirstResponder(outline)
            return true
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.moveDown(_:)):
            // Return or ↓ goes to the tree (the results, while searching), on the first row that can be selected.
            if control === searchField {
                search.search(searchField.stringValue, in: workspace.connections, delay: .zero)
            }
            view.window?.makeFirstResponder(outline)
            if outline.selectedRow < 0, let first = (0..<outline.numberOfRows).first(where: { (outline.item(atRow: $0) as? RelationalExplorerItem)?.selection != nil }) {
                outline.selectRowIndexes(IndexSet(integer: first), byExtendingSelection: false)
            }
            return true
        default:
            return false
        }
    }
}
