import AppKit
import PuggleDBKit

/// New Table…, New View… and New Object ▸ (Table ▸ New Object ▸ Index…, Sequence…, Stored Procedure…), which make an
/// object of a kind in the selected database or schema, or on the selected table. The explorer's menus send them; the
/// Structure area builds them (`RelationalWindowController+Structure.swift`: each a sheet showing its SQL, or a template
/// in a console for code objects) and claims them in `canPerformStructureCommand`.
extension RelationalWindowController {
    /// The kinds of object New Object ▸ makes, in its order: each item's `representedObject` is the kind's ID, which
    /// `newObject` reads. (Tables and views have New Table… and New View… of their own.) A kind's window leaves out those
    /// its databases don't have (`unusedNewObjectKinds`), and makes some in sheets of its own (`ownNewObjectKinds`).
    static let newObjectKinds: [(id: String, title: String)] = [
        ("index", "Index…"), ("statistics", "Statistics…"), ("sequence", "Sequence…"), ("synonym", "Synonym…"), ("schema", "Schema…"), ("type", "Type…"),
        ("procedure", "Stored Procedure…"), ("function", "Function…"), ("trigger", "Trigger…"),
    ]

    /// Table ▸ New Table….
    @objc func newTable(_ sender: Any?) { structureNewTable(sender) }

    /// Table ▸ New View….
    @objc func addView(_ sender: Any?) { structureNewView(sender) }

    /// Table ▸ New Object ▸ Index…, Sequence…, Stored Procedure…: a new object of the kind in the item's
    /// `representedObject` (see `newObjectKinds`), in the selected schema, or on the selected table.
    @objc func newObject(_ sender: Any?) { structureNewObject(sender) }
}
