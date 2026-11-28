import AppKit
import PuggleDBKit
import SwiftUI

/// Help ▸ Keyboard Shortcuts: every shortcut, by where it works.
@MainActor
enum KeyboardShortcutsSheet {
    static let groups: [(String, [(String, String)])] = [
        ("Connections", [
            ("Connection Manager", "⌘N"), ("New Connection", "⇧⌘N"), ("Disconnect", "⌃⌥D"), ("Open the selected collection", "Return or ⌘T"),
            ("Open the aggregation editor", "⇧⌘A"), ("Open a shell", "⌘L"), ("Open SQL", "⇧⌘L"), ("New SQL console (PostgreSQL)", "⌥⌘N"),
            ("Copy the selected collection or database (in the tree)", "⌘C"), ("Paste collections into the selected database", "⌘V"),
        ]),
        ("Moving data", [
            ("Import", "⇧⌘I"), ("Export", "⇧⌘X"), ("Operations", "⌥⌘O"), ("Tasks", "⌥⌘T"),
        ]),
        ("Looking after a server", [
            ("Server Status", "⌥⌘S"), ("Index Manager", "⌥⌘I"), ("Quick Look a GridFS file", "Space"),
        ]),
        ("Saved queries", [
            ("Save the tab’s query, aggregation or script", "⌘S"), ("Saved Queries", "⌘O"), ("Query History", "⌘Y"),
        ]),
        ("Shell and aggregation editor", [
            ("Run the statement at the cursor, or the selection / Run the pipeline", "⌘↩"), ("Run the whole script", "⇧⌘↩"),
            ("Completions in the shell", "⌃Space or Esc"), ("Stop", "⌘."),
        ]),
        ("PostgreSQL console", [
            ("Run the statement at the cursor, or the selection", "⌘↩"), ("Run All, stopping at the first error", "⇧⌘↩"), ("Stop", "⌘."),
            ("Explain / Explain Analyze", "⇧⌘E / ⌥⇧⌘E"), ("Format SQL", "⌥⇧⌘F"), ("Comment or uncomment lines", "⌥⌘/"),
            ("Commit / roll back the transaction", "⌥⌘↩ / ⌥⌘."), ("Completions", "⌃Space or Esc"),
        ]),
        ("PostgreSQL tables", [
            ("Run the query", "⌘↩, or Return in the filter bar"), ("Edit a cell", "Return, double-click, or start typing"),
            ("Open a value in the value editor", "⌥↩"), ("Move between cells / back to whole rows", "← → / Esc"),
            ("Add Row / Duplicate Row", "⌘D / ⇧⌘D"), ("Delete Rows", "Delete"), ("Submit Changes", "⇧⌘S"),
            ("Table View / Record View", "⌥⌘2 / ⌥⌘4"),
        ]),
        ("Queries", [
            ("Run Query", "⌘↩, or Return in the query bar"), ("Refresh", "⌘R"), ("Stop", "⌘."), ("Explain", "⇧⌘E"),
            ("Show or hide the Visual Query Builder", "⌘B"), ("Next page / previous page", "⌘] / ⌘["),
            ("First page / last page", "⌥⌘[ / ⌥⌘]"), ("New line in a query field", "⇧↩"),
        ]),
        ("Results", [
            ("Tree View, Table View, JSON View", "⌥⌘1, ⌥⌘2, ⌥⌘3"), ("Copy (value as text)", "⌘C"), ("Copy Value", "⌥⌘C"),
            ("Copy Field Path", "⌥⇧⌘C"), ("Copy Document", "⇧⌘C"), ("Edit a value", "Double-click, or Return in the tree"),
            ("Step into a field (Table View)", "Return or double-click"), ("Step into one document's field", "⇧Return"),
            ("Step out (Table View)", "Delete"), ("Remove a field", "⌦, or Delete in the Tree View"), ("Find (JSON View)", "⌘F, ⌘G, ⇧⌘G"),
            ("Paste documents", "⌘V"),
        ]),
        ("Documents", [
            ("Insert Document", "⌘D"), ("Edit Document (JSON)", "⌘J"), ("Edit Value / Type", "⌘E"), ("Add Field / Value", "⌘K"),
            ("Update Documents", "⌘U"), ("Add, Update, Run or Delete in a document editor or dialog", "⌘↩"),
        ]),
        ("Tabs and windows", [
            ("Close Tab", "⌘W"), ("Close Window", "⇧⌘W"), ("Next tab / previous tab", "⇧⌘] / ⇧⌘["), ("Show or hide the sidebar", "⌃⌘S"),
            ("The main window", "⌘0"), ("Full screen", "⌃⌘F"), ("Settings", "⌘,"), ("Keyboard Shortcuts", "⌘/"),
        ]),
    ]

    static func show(over window: NSWindow?) {
        let closer = SheetCloser()
        let host = NSHostingController(rootView: ShortcutsView(closer: closer))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "Keyboard Shortcuts"
        sheet.styleMask = [.titled, .closable]
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }
}

private struct ShortcutsView: View {
    let closer: SheetCloser

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Keyboard Shortcuts").font(.db(16, .bold)).padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(KeyboardShortcutsSheet.groups, id: \.0) { group in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(group.0).font(.db(12, .semibold)).foregroundStyle(Theme.textSecondary)
                            ForEach(group.1, id: \.0) { item in
                                HStack {
                                    Text(item.0).font(.db(12.5))
                                    Spacer()
                                    Text(item.1).font(.db(12.5, .medium)).foregroundStyle(Theme.textSecondary)
                                }
                            }
                        }
                    }
                }
                .padding(16)
            }
            Divider()
            HStack {
                Spacer()
                Button("Done") { closer.close() }
                .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 520, height: 560)
    }
}
