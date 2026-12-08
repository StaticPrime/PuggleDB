import AppKit
import Observation
import PuggleDBKit

/// What the Tree, Table and JSON views show, and where their commands go: a table's tab (`DynamoDBTableTabModel`), whose
/// items can be changed and written, or a `DynamoDBItemList`, whose items are only shown.
@MainActor
protocol DynamoDBItemsSource: AnyObject {
    /// The items as the views show them, each with its state.
    var rows: [DynamoDBItemRow] { get }
    /// Changes whenever `rows` do: the views reload on it.
    var revision: Int { get }
    /// The key attributes, partition key first: first in the Table View, marked in the tree, and not edited in place.
    var keyNames: [String] { get }
    /// The rows selected in the view showing them, in order.
    var selectedRowIDs: [String] { get set }
    /// The attribute selected, and its row.
    var selectedPath: (rowID: String, path: DynamoDBAttributePath)? { get set }
    /// The window item sheets go over.
    var hostWindow: NSWindow? { get }
    /// The table's tab, when these are its items: the commands that change items, the builder and Refresh go to it. Nil
    /// for a list, whose views only show its items.
    var itemsTab: DynamoDBTableTabModel? { get }
    /// Opens an item: in the item editor for a tab, read-only for a list.
    func requestEdit(_ row: DynamoDBItemRow?)
    /// Shows an item read-only.
    func requestView(_ row: DynamoDBItemRow?)
    func row(_ id: String) -> DynamoDBItemRow?
}

extension DynamoDBItemsSource {
    /// Whether the views may change items: a tab's on a connection that isn't read-only.
    var allowsChanges: Bool { itemsTab.map { !$0.isReadOnly } ?? false }
}

extension DynamoDBTableTabModel: DynamoDBItemsSource {
    var keyNames: [String] { changes.keyNames }
    var itemsTab: DynamoDBTableTabModel? { self }
}

/// Items shown in the Tree, Table and JSON views without a table's tab, and only read: a PartiQL result shown as items,
/// say. Give it the items and the table's key schema (the key attributes go first in the Table View and are marked in
/// the tree); `show(_:keyNames:)` replaces them and the views follow. Double-clicking an item, or View Item (JSON)…,
/// shows it read-only over `hostWindow`; the Copy commands work as in a table's tab; nothing can be changed.
@Observable
final class DynamoDBItemList: DynamoDBItemsSource {
    /// The items, in the order shown.
    private(set) var items: [DynamoDBItem] = []
    private(set) var keyNames: [String] = []
    private(set) var rows: [DynamoDBItemRow] = []
    private(set) var revision = 0
    var selectedRowIDs: [String] = []
    var selectedPath: (rowID: String, path: DynamoDBAttributePath)?
    @ObservationIgnored weak var hostWindow: NSWindow?
    /// Shows an item in place of the read-only sheet (the self-test sets it).
    @ObservationIgnored var presentViewer: ((DynamoDBItemEditorRequest) -> Void)?

    init(items: [DynamoDBItem] = [], keyNames: [String] = []) {
        show(items, keyNames: keyNames)
    }

    /// The items of a table or index with this key schema.
    convenience init(items: [DynamoDBItem], keySchema: [DynamoDBKeyElement]) {
        self.init(items: items, keyNames: Self.names(of: keySchema))
    }

    /// The key schema's attribute names, partition key first.
    static func names(of keySchema: [DynamoDBKeyElement]) -> [String] {
        keySchema.filter { $0.keyType == .hash }.map(\.attributeName) + keySchema.filter { $0.keyType != .hash }.map(\.attributeName)
    }

    var itemsTab: DynamoDBTableTabModel? { nil }

    /// The items of the rows selected.
    var selectedItems: [DynamoDBItem] { selectedRowIDs.compactMap { row($0)?.item } }

    /// Shows these items in place of the ones shown, with the key attributes given (or the ones before).
    func show(_ items: [DynamoDBItem], keyNames: [String]? = nil) {
        self.items = items
        if let keyNames { self.keyNames = keyNames }
        var seen: Set<String> = []
        rows = items.enumerated().map { offset, item in
            // An item's key when it has all of it; its place in the list when not, or when the key comes again.
            let key = item.only(self.keyNames)
            var id = !self.keyNames.isEmpty && key.count == self.keyNames.count ? DynamoDBJSON.text(key) : "#\(offset)"
            if !seen.insert(id).inserted { id += "#\(offset)" }
            return DynamoDBItemRow(id: id, item: item, original: item, state: .unchanged)
        }
        let shown = Set(rows.map(\.id))
        selectedRowIDs.removeAll { !shown.contains($0) }
        if let selectedPath, !shown.contains(selectedPath.rowID) { self.selectedPath = nil }
        revision += 1
    }

    func requestEdit(_ row: DynamoDBItemRow?) {
        requestView(row)
    }

    func requestView(_ row: DynamoDBItemRow?) {
        guard let row = row ?? selectedRowIDs.first.flatMap(self.row) else { return }
        let request = DynamoDBItemEditorRequest(kind: .view, item: row.item, row: row)
        if let presentViewer { return presentViewer(request) }
        DynamoDBItemEditorSheet.show(DynamoDBItemEditorState(request: request, table: nil), over: hostWindow)
    }

    func row(_ id: String) -> DynamoDBItemRow? {
        rows.first { $0.id == id }
    }
}
