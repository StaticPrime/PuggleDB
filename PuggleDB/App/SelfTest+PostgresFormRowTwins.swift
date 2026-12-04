#if DEBUG
import AppKit
import PuggleDBKit
import SwiftUI

/// The main self-test's checks of Add Foreign Key's and Add Unique Constraint's column rows, on a made-up table (the
/// sample server reads no tables) with two columns whose names differ only in how an accent is written. Check names
/// start with "postgresql structure: ".
extension SelfTest {
    /// A row whose column is the one written with é as one scalar, changed to the one written with `e` and U+0301: the
    /// form sees the change, and the row's picker then shows the new choice. Were a row equal to its old self whenever
    /// its names are canonically equivalent, the form could take the change for none, and the picker keep showing the
    /// old choice.
    static func checkPostgresFormRowTwins(connection: PostgresOpenConnection) async {
        let column = writtenTwoWays("puggledb_t_col")
        let integer = PGType(oid: PGTypeOID.int4, name: "integer", category: .integer), text = PGType(oid: PGTypeOID.text, name: "text", category: .text)
        let relation = PGRelationRef(database: "pugshop", schema: "public", name: "orders")
        let details = PGTableDetails(
            relation: PGRelation(ref: relation, kind: .table),
            columns: [PGColumnInfo(name: "id", position: 1, type: integer, isNullable: false, isPrimaryKey: true),
                      PGColumnInfo(name: column.composed, position: 2, type: text), PGColumnInfo(name: column.decomposed, position: 3, type: text)],
            constraints: [PGConstraint(name: "orders_pkey", kind: .primaryKey, columns: ["id"], definition: "PRIMARY KEY (id)")])
        let foreignKey = PostgresForeignKeyForm(details: details, connection: connection, column: column.composed)
        let unique = PostgresConstraintForm(details: details, kind: .unique)
        unique.columns = [.init(name: column.composed)]
        let pair = await shownInFormPopUps(PostgresStructureActions.formView(foreignKey)) {
            var changed = foreignKey.pairs
            changed[0].column = column.decomposed
            return changed != foreignKey.pairs && isSeen({ _ = foreignKey.pairs }) { foreignKey.pairs = changed }
        }
        let constraint = await shownInFormPopUps(PostgresStructureActions.formView(unique)) {
            var changed = unique.columns
            changed[0].name = column.decomposed
            return changed != unique.columns && isSeen({ _ = unique.columns }) { unique.columns = changed }
        }
        /// Which of the two names the form's pop-ups show, told apart byte by byte: "é" for the one written with é as one
        /// scalar, "e+U+0301" for the other; with neither, what the pop-ups show.
        func chosen(_ shown: [String]) -> String {
            let names = [(said: "é", name: column.composed), (said: "e+U+0301", name: column.decomposed)].filter { twin in
                shown.contains { Data($0.utf8).range(of: Data(twin.name.utf8)) != nil }
            }
            return names.isEmpty ? "neither (\(shown.count) pop-ups: \(shown.joined(separator: " | ")))" : names.map { $0.said }.joined(separator: " and ")
        }
        func bytes(_ name: String?) -> [UInt8] { Array((name ?? "").utf8) }
        check("postgresql structure: changing a row of Add Foreign Key's or Add Unique Constraint's columns to the column whose name is written the other "
              + "way is a change the form sees, and the row's picker shows the new choice",
              pair.seen && chosen(pair.before) == "é" && chosen(pair.after) == "e+U+0301"
                  && constraint.seen && chosen(constraint.before) == "é" && chosen(constraint.after) == "e+U+0301"
                  && bytes(foreignKey.pairs.first?.column) == bytes(column.decomposed) && bytes(unique.columns.first?.name) == bytes(column.decomposed),
              "foreign key: seen \(pair.seen), chosen \(chosen(pair.before)) then \(chosen(pair.after)); "
                  + "unique: seen \(constraint.seen), chosen \(chosen(constraint.before)) then \(chosen(constraint.after))")
    }

    /// Lays a form out where nothing is on screen, makes a change, and gives what the form's pop-ups show before and after
    /// it, as VoiceOver reads them, and whether the form saw the change.
    private static func shownInFormPopUps(_ view: AnyView, change: () -> Bool) async -> (before: [String], after: [String], seen: Bool) {
        // SwiftUI makes its accessibility elements once an assistive app asks for them.
        func assistive(_ on: Bool) {
            _ = NSApp.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: NSNumber(value: on), with: "AXEnhancedUserInterface" as NSString)
        }
        assistive(true)
        defer { assistive(false) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 480), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: view)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(300))
        let before = autoreleasepool { formPopUpTexts(in: host) }
        let seen = change()
        try? await Task.sleep(for: .milliseconds(300))
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))
        let after = autoreleasepool { formPopUpTexts(in: host) }
        autoreleasepool { window.contentView = nil }
        return (before, after, seen)
    }

    /// What each pop-up under an element shows, as VoiceOver reads it: its role, its name and its chosen item. SwiftUI
    /// draws these pickers itself, with no AppKit pop-up button among the views to read.
    private static func formPopUpTexts(in element: Any) -> [String] {
        let role = accessibilityText("accessibilityRole", of: element) ?? ""
        let own = ["AXPopUpButton", "AXMenuButton"].contains(role)
            ? [([role] + ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"].compactMap { accessibilityText($0, of: element) }).joined(separator: " ")]
            : []
        return own + ((accessibilityAttribute("accessibilityChildren", of: element) as? [Any]) ?? []).flatMap { formPopUpTexts(in: $0) }
    }
}
#endif
