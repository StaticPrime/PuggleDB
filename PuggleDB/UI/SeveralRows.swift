import Foundation

/// Words for several rows selected together in a sidebar (Shift-click, ⌘-click), for the menus and questions that act
/// on them all.
enum SeveralRows {
    /// "orders, customers and returns", with "and 4 more" past six.
    static func list(_ names: [String]) -> String {
        let shown = names.count > 6 ? Array(names.prefix(5)) + ["\(names.count - 5) more"] : names
        guard shown.count > 1 else { return shown.first ?? "" }
        return shown.dropLast().joined(separator: ", ") + " and " + (shown.last ?? "")
    }

    /// What went wrong with some of them, one line each, under a sentence that says how many were done.
    static func failures(_ failures: [String], done: Int, of count: Int, _ verb: String) -> (title: String, message: String) {
        ("\(done.formatted()) of \(count.formatted()) were \(verb).", failures.prefix(10).joined(separator: "\n")
            + (failures.count > 10 ? "\n…and \((failures.count - 10).formatted()) more." : ""))
    }
}
