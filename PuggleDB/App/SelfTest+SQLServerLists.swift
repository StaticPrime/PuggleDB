#if DEBUG
import AppKit
import PuggleDBKit

/// SQL Server's server and data tools' lists sort by a click on a column's header, as PostgreSQL's do. The checks look at
/// the lists as SwiftUI draws them in the window (an NSTableView, whose columns that sort carry a sort descriptor), on the
/// made-up `SampleSQLServer`, as the sample checks show each list.
extension SelfTest {
    /// The columns of the tools' lists found not to sort, as the sample checks show each list.
    static var unsortedSQLServerColumns: [String] = []

    /// The list in `window` whose header starts with `titles`, once it shows (up to 3 seconds).
    static func sqlServerList(_ titles: [String], in window: NSWindow?) async -> NSTableView? {
        func lists(in view: NSView) -> [NSTableView] { ((view as? NSTableView).map { [$0] } ?? []) + view.subviews.flatMap(lists) }
        var found: NSTableView?
        _ = await waitFor(3) {
            found = window?.contentView.flatMap { content in
                lists(in: content).first { $0.headerView != nil && Array($0.tableColumns.map(\.title).prefix(titles.count)) == titles }
            }
            return found != nil
        }
        return found
    }

    /// Notes the columns with a title of the list headed `titles` that a click on the header doesn't sort by (but those
    /// left out on purpose, `except`).
    static func noteSortable(_ tool: String, _ titles: [String], except: Set<String> = [], in window: NSWindow?) async {
        guard let list = await sqlServerList(titles, in: window) else {
            unsortedSQLServerColumns.append("\(tool): no list headed “\(titles.joined(separator: ", "))”")
            return
        }
        unsortedSQLServerColumns += list.tableColumns.filter { !$0.title.isEmpty && !except.contains($0.title) && $0.sortDescriptorPrototype == nil }
            .map { "\(tool) ▸ \($0.title)" }
    }

    /// Says which of the lists the sample checks showed don't sort by every column, and starts the count again.
    static func checkSQLServerListsSort(_ area: String) {
        check("sqlserver \(area): every list sorts by a click on any column’s header", unsortedSQLServerColumns.isEmpty,
              unsortedSQLServerColumns.joined(separator: ", "))
        unsortedSQLServerColumns = []
    }

    /// Processes sorts by a click on a column's header, then the other way by a second click, keeping the session chosen.
    static func checkProcessesSort(_ model: SQLServerServerStatusModel, window: NSWindow?) async {
        await noteSortable("Processes", ["Session", "Status", "Login"], in: window)
        let list = await sqlServerList(["Session", "Status", "Login"], in: window)
        let login = list?.tableColumns.first { $0.title == "Login" }?.sortDescriptorPrototype
        func inOrder(_ order: ComparisonResult) -> Bool {
            let logins = model.shownProcesses.map(\.login)
            return Set(logins).count > 1 && zip(logins, logins.dropFirst()).allSatisfy { $0.localizedStandardCompare($1) != order }
        }
        let chosen = model.selectedProcessIDs
        var ascending = false, descending = false
        if let list, let login, let reversed = login.reversedSortDescriptor as? NSSortDescriptor {
            list.sortDescriptors = [login]
            ascending = await waitFor(2) { inOrder(.orderedDescending) }
            list.sortDescriptors = [reversed]
            descending = await waitFor(2) { inOrder(.orderedAscending) }
            if let session = list.tableColumns.first?.sortDescriptorPrototype { list.sortDescriptors = [session] }
        }
        check("sqlserver admin server: Processes sorts by a click on a column’s header, and the other way by a second, keeping the session chosen",
              ascending && descending && model.selectedProcessIDs == chosen && !chosen.isEmpty,
              "by login: \(ascending), the other way: \(descending); \(model.shownProcesses.map(\.login).joined(separator: ", "))")
    }
}
#endif
