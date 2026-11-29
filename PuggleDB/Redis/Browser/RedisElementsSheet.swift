import AppKit
import PuggleDBKit
import SwiftUI

/// Rows of text fields, one row per field, element or member to add: the Add Element… sheets and the New Key sheet use
/// them. + adds a row; a row's − removes it (or empties it when it's the only one).
@MainActor
@Observable
final class RedisRowsState {
    struct Column: Identifiable {
        let title: String
        var placeholder = ""
        /// A fixed width, for short columns (a score, a time to live); nil grows.
        var width: CGFloat?
        var id: String { title }
    }

    struct Row: Identifiable {
        let id = UUID()
        var values: [String]
    }

    let columns: [Column]
    var rows: [Row]

    init(columns: [Column], rows: Int = 1) {
        self.columns = columns
        self.rows = (0..<max(rows, 1)).map { _ in Row(values: Array(repeating: "", count: columns.count)) }
    }

    func addRow() {
        rows.append(Row(values: Array(repeating: "", count: columns.count)))
    }

    func removeRow(_ id: UUID) {
        if rows.count == 1 {
            rows[0].values = Array(repeating: "", count: columns.count)
        } else {
            rows.removeAll { $0.id == id }
        }
    }

    /// The rows someone typed something in.
    var filledRows: [[String]] {
        rows.map(\.values).filter { $0.contains { !$0.isEmpty } }
    }
}

/// The rows' editor: a header with the columns' titles, then a row of fields each.
struct RedisRowsEditor: View {
    @Bindable var state: RedisRowsState
    var addTitle = "Add Row"

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                ForEach(state.columns) { column in
                    Text(column.title)
                        .font(.db(11, .semibold))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: column.width, alignment: .leading)
                        .frame(maxWidth: column.width == nil ? .infinity : nil, alignment: .leading)
                }
                Color.clear.frame(width: 22, height: 1)
            }
            ForEach($state.rows) { $row in
                HStack(spacing: 6) {
                    ForEach(Array(state.columns.enumerated()), id: \.offset) { index, column in
                        TextField(column.placeholder, text: $row.values[index])
                            .textFieldStyle(.roundedBorder)
                            .font(.code(12))
                            .frame(width: column.width)
                            .frame(maxWidth: column.width == nil ? .infinity : nil)
                            .accessibilityLabel(column.title)
                    }
                    IconButton(symbol: "minus.circle", help: "Remove This Row", size: 22, iconSize: 12) { state.removeRow(row.id) }
                }
            }
            Button {
                state.addRow()
            } label: {
                Label(addTitle, systemImage: "plus")
            }
            .controlSize(.small)
        }
    }
}

/// An Add Element… sheet: the rows, the editor's own options above them, and Add. The editor's `add` gets the filled
/// rows and says what went wrong (the sheet stays open) or nil (it closes).
@MainActor
enum RedisElementsSheet {
    static func show<Options: View>(title: String, message: String, columns: [RedisRowsState.Column], addTitle: String, over window: NSWindow?,
                                    @ViewBuilder options: () -> Options, add: @escaping ([[String]]) async -> String?) {
        let closer = SheetCloser()
        let rows = RedisRowsState(columns: columns)
        let state = RedisElementsSheetState(title: title, message: message, rows: rows, addTitle: addTitle, add: add, closer: closer)
        let host = NSHostingController(rootView: RedisElementsSheetView(state: state, options: options()))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = title
        sheet.styleMask = [.titled, .closable, .resizable]
        sheet.setContentSize(NSSize(width: 560, height: 360))
        closer.window = sheet
        shownState = state
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }

    /// The sheet on screen, for the self-test.
    private(set) static weak var shownState: RedisElementsSheetState?
}

@MainActor
@Observable
final class RedisElementsSheetState {
    let title: String
    let message: String
    let rows: RedisRowsState
    let addTitle: String
    var problem: String?
    private(set) var isAdding = false
    @ObservationIgnored let add: ([[String]]) async -> String?
    @ObservationIgnored let closer: SheetCloser

    init(title: String, message: String, rows: RedisRowsState, addTitle: String, add: @escaping ([[String]]) async -> String?, closer: SheetCloser) {
        self.title = title
        self.message = message
        self.rows = rows
        self.addTitle = addTitle
        self.add = add
        self.closer = closer
    }

    func commit() {
        let filled = rows.filledRows
        guard !filled.isEmpty else {
            problem = "Fill in at least one row."
            return
        }
        isAdding = true
        Task {
            let problem = await add(filled)
            isAdding = false
            if let problem { self.problem = problem } else { closer.close() }
        }
    }

    func cancel() { closer.close() }
}

private struct RedisElementsSheetView<Options: View>: View {
    @Bindable var state: RedisElementsSheetState
    let options: Options

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(state.title).font(.db(15, .semibold)).foregroundStyle(Theme.textPrimary)
            Text(state.message).font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            options
            ScrollView {
                RedisRowsEditor(state: state.rows)
                    .padding(.trailing, 4)
            }
            .frame(minHeight: 120)
            if let problem = state.problem {
                Text(problem).font(.db(11.5)).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                if state.isAdding { ProgressView().controlSize(.small) }
                Button("Cancel") { state.cancel() }
                    .keyboardShortcut(.cancelAction)
                Button(state.addTitle) { state.commit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(state.isAdding)
            }
        }
        .padding(20)
        .frame(minWidth: 460, minHeight: 300)
        .background(Theme.surface)
    }
}
