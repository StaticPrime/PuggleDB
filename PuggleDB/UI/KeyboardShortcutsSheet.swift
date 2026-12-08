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
        ("SQL Server windows", [
            ("New console on the selected database", "⌥⌘N"), ("Open a script file in a new console", "⇧⌘O"),
            ("Open the selected table", "Return or ⌘T"), ("Show or hide the inspector", "⌃⌘I"), ("Server Status", "⌥⌘S"),
            ("Import / Export", "⇧⌘I / ⇧⌘X"), ("Disconnect", "⌃⌥D"), ("Find in every database (the explorer’s search)", "⌥⌘F"),
            ("Reveal the tab’s table, or a search result, in the sidebar", "⇧⌘J"), ("Copy the selected tables, or other objects’ names / paste tables (in the sidebar)", "⌘C / ⌘V"),
            ("Zoom a diagram in / out (with the diagram in front)", "⌘+ / ⌘−"), ("Pick a diagram’s next table / move it", "Tab or arrow keys / ⌥ and an arrow key"),
            ("Open a diagram’s table’s structure", "Return or double-click"),
        ]),
        ("SQL Server consoles", [
            ("Run the selection, or the statement at the cursor", "⌘↩"), ("Run the batch at the cursor", "⌃⌘↩"),
            ("Run All, batch by batch", "⇧⌘↩"), ("Stop", "⌘."), ("Show Estimated Plan / Show Actual Plan", "⇧⌘E / ⌥⇧⌘E"),
            ("Check Syntax", "⌥⌘K"), ("Specify a template’s values", "⇧⌘M"), ("Format SQL", "⌥⇧⌘F"), ("Comment or uncomment lines", "⌥⌘/"),
            ("Commit / roll back the transaction", "⌥⌘↩ / ⌥⌘."), ("Results as a grid / as text", "⌃⌘1 / ⌃⌘2"),
            ("Show or hide the results", "⇧⌘R"), ("Completions", "⌃Space or Esc"),
        ]),
        ("SQL Server tables", [
            ("Run the query", "⌘↩, or Return in the filter bar"), ("Add Row / Duplicate Row", "⌘D / ⇧⌘D"), ("Submit Changes", "⇧⌘S"),
            ("Table View / Record View", "⌥⌘2 / ⌥⌘4"), ("Show or hide the Visual Query Builder", "⌘B"),
            ("Edit a cell", "Return, double-click, or start typing"), ("Open a value in the value editor", "⌥↩"),
            ("Move between cells / back to whole rows", "← → / Esc"), ("Delete Rows", "Delete"), ("Next page / previous page", "⌘] / ⌘["),
        ]),
        ("MySQL windows", [
            ("New console on the selected database", "⌥⌘N"), ("Open a script file in a new console", "⇧⌘O"),
            ("Open the selected table", "Return or ⌘T"), ("Show or hide the inspector", "⌃⌘I"), ("Server Status", "⌥⌘S"),
            ("Import / Export", "⇧⌘I / ⇧⌘X"), ("Disconnect", "⌃⌥D"), ("Find in every database (the explorer’s search)", "⌥⌘F"),
            ("Reveal the tab’s table, or a search result, in the sidebar", "⇧⌘J"), ("Copy the selected tables, or other objects’ names / paste tables (in the sidebar)", "⌘C / ⌘V"),
            ("Zoom a diagram in / out (with the diagram in front)", "⌘+ / ⌘−"), ("Pick a diagram’s next table / move it", "Tab or arrow keys / ⌥ and an arrow key"),
            ("Open a diagram’s table’s structure", "Return or double-click"),
        ]),
        ("MySQL consoles", [
            ("Run the selection, or the statement at the cursor", "⌘↩"), ("Run All", "⇧⌘↩"), ("Stop", "⌘."),
            ("Explain / Explain Analyze", "⇧⌘E / ⌥⇧⌘E"), ("Specify a template’s values", "⇧⌘M"), ("Format SQL", "⌥⇧⌘F"),
            ("Comment or uncomment lines", "⌥⌘/"), ("Commit / roll back the transaction", "⌥⌘↩ / ⌥⌘."), ("Results as a grid / as text", "⌃⌘1 / ⌃⌘2"),
            ("Show or hide the results", "⇧⌘R"), ("Completions", "⌃Space or Esc"),
        ]),
        ("MySQL tables", [
            ("Run the query", "⌘↩, or Return in the filter bar"), ("Add Row / Duplicate Row", "⌘D / ⇧⌘D"), ("Submit Changes", "⇧⌘S"),
            ("Table View / Record View", "⌥⌘2 / ⌥⌘4"), ("Show or hide the Visual Query Builder", "⌘B"),
            ("Edit a cell", "Return, double-click, or start typing"), ("Open a value in the value editor", "⌥↩"),
            ("Move between cells / back to whole rows", "← → / Esc"), ("Delete Rows", "Delete"), ("Next page / previous page", "⌘] / ⌘["),
        ]),
        ("SQLite windows", [
            ("New console on the selected database", "⌥⌘N"), ("Open a script file in a new console", "⇧⌘O"),
            ("Open the selected table", "Return or ⌘T"), ("Show or hide the inspector", "⌃⌘I"), ("Import / Export", "⇧⌘I / ⇧⌘X"),
            ("Close the database (Disconnect)", "⌃⌥D"), ("Find in every database (the explorer’s search)", "⌥⌘F"),
            ("Reveal the tab’s table, or a search result, in the sidebar", "⇧⌘J"), ("Copy the selected tables, or other objects’ names / paste tables (in the sidebar)", "⌘C / ⌘V"),
            ("Zoom a diagram in / out (with the diagram in front)", "⌘+ / ⌘−"), ("Pick a diagram’s next table / move it", "Tab or arrow keys / ⌥ and an arrow key"),
            ("Open a diagram’s table’s structure", "Return or double-click"),
        ]),
        ("SQLite consoles", [
            ("Run the selection, or the statement at the cursor", "⌘↩"), ("Run All", "⇧⌘↩"), ("Stop", "⌘."), ("Show Estimated Plan / Show Actual Plan", "⇧⌘E / ⌥⇧⌘E"),
            ("Specify a template’s values", "⇧⌘M"), ("Format SQL", "⌥⇧⌘F"), ("Comment or uncomment lines", "⌥⌘/"),
            ("Commit / roll back the transaction", "⌥⌘↩ / ⌥⌘."), ("Results as a grid / as text", "⌃⌘1 / ⌃⌘2"), ("Show or hide the results", "⇧⌘R"),
            ("Completions", "⌃Space or Esc"),
        ]),
        ("SQLite tables", [
            ("Run the query", "⌘↩, or Return in the filter bar"), ("Add Row / Duplicate Row", "⌘D / ⇧⌘D"), ("Submit Changes", "⇧⌘S"),
            ("Table View / Record View", "⌥⌘2 / ⌥⌘4"), ("Show or hide the Visual Query Builder", "⌘B"),
            ("Edit a cell", "Return, double-click, or start typing"), ("Open a value in the value editor", "⌥↩"),
            ("Move between cells / back to whole rows", "← → / Esc"), ("Delete Rows", "Delete"), ("Next page / previous page", "⌘] / ⌘["),
        ]),
        ("Redis windows", [
            ("Open the Browser on the selected database", "⌥⌘B"), ("New Workbench", "⌥⌘N"), ("Search Indexes", "⇧⌘F"),
            ("Open the selected database or index (in the sidebar)", "Return or double-click"), ("Show or hide the CLI", "⌥⌘L"),
            ("Show or hide Tips", "⌥⌘0"), ("Import Keys / Export Keys", "⇧⌘I / ⇧⌘X"), ("Disconnect", "⌃⌥D"),
        ]),
        ("Redis Browser", [
            ("New Key", "⇧⌘K"), ("Add Element", "⌘D"), ("Edit Value", "⌘E"), ("Copy Value", "⌥⌘C"), ("Refresh the keys / the selected key", "⌘R / ⌥⌘R"),
            ("Show keys as a tree / as a list", "⌥⌘1 / ⌥⌘2"),
        ]),
        ("Redis Workbench and Search", [
            ("Run (the selection, when there is one)", "⌘↩"), ("Run All", "⇧⌘↩"), ("Stop", "⌘."), ("Explain / Profile", "⇧⌘E / ⌥⇧⌘E"),
            ("Show or hide the Visual Query Builder", "⌘B"), ("Save Query / Query History", "⌘S / ⌘Y"),
            ("Completions in the Workbench", "⌃Space or Esc"), ("Comment or uncomment lines", "⌥⌘/"),
        ]),
        ("Redis CLI", [
            ("Run the line", "Return"), ("Walk back and forward through what you typed", "↑ / ↓"), ("Complete a command’s name", "Tab / ⇧Tab"),
            ("Clear the output", "⌘K, or type clear"), ("Stop a running command", "⌃C"),
        ]),
        ("Amazon DynamoDB windows", [
            ("Open the selected table, index or row (in the sidebar)", "Return or double-click"),
            ("New PartiQL console on the selected connection", "⌥⌘N"), ("Reveal the tab’s table in the sidebar", "⇧⌘J"),
            ("Refresh the tab, or what the sidebar has selected", "⌘R"), ("Clear the table filter (in its field)", "Esc"),
            ("Disconnect", "⌃⌥D"),
        ]),
        ("Connection editors", [
            ("Save & Connect", "Return"), ("Cancel", "Esc"), ("Add the tag (or Redis key delimiter) typed", "Return in its field"),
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
