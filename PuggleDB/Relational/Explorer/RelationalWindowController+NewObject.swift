import AppKit
import PuggleDBKit

/// New Table…, New View… and New Object ▸ (Table ▸ New Object ▸ Stored Procedure…, Function…), which make an object of
/// a kind in the selected database or schema. They're the Structure area's to build (each a sheet showing its SQL, or a
/// template for code objects); the explorer's menus already send them, and they're disabled until the Structure area
/// claims them in `canPerformStructureCommand` and fills these in.
extension RelationalWindowController {
    /// The kinds of object New Object ▸ makes, in its order: each item's `representedObject` is the kind's ID, which
    /// `newObject` reads.
    static let newObjectKinds: [(id: String, title: String)] = [
        ("procedure", "Stored Procedure…"), ("function", "Function…"), ("trigger", "Trigger…"), ("sequence", "Sequence…"),
        ("synonym", "Synonym…"), ("type", "Type…"),
    ]

    /// Table ▸ New Table….
    @objc func newTable(_ sender: Any?) {}

    /// Table ▸ New View….
    @objc func addView(_ sender: Any?) {}

    /// Table ▸ New Object ▸ Stored Procedure…, Function…: a new object of the kind in the item's `representedObject`
    /// (see `newObjectKinds`), in the selected schema.
    @objc func newObject(_ sender: Any?) {}
}
