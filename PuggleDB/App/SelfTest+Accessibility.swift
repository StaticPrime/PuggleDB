#if DEBUG
import AppKit

/// Reading what VoiceOver reads, for the self-test's checks: one of an element's accessibility attributes, by the
/// NSAccessibility getter's name ("accessibilityLabel"), taken as the element gives it.
///
/// The protocol's typed getters can't be used for this. SwiftUI's own elements answer them without telling Swift they
/// conform to the protocol, and some elements name themselves with attributed text where the protocol declares a string
/// (a menu with an icon for its label, a menu with a title): bridging that as a string raises an Objective-C exception,
/// which AppKit catches and only logs, leaving the self-test's task, and later the app, broken; `as? String` on it gives
/// nil.
extension SelfTest {
    /// The attribute `getter` reads ("accessibilityChildren", "accessibilityFrame"…), with attributed text read as its
    /// string; nil for an element that doesn't answer it.
    static func accessibilityAttribute(_ getter: String, of element: Any) -> Any? {
        guard let element = element as? NSObject, element.responds(to: NSSelectorFromString(getter)) else { return nil }
        let value = element.value(forKey: getter)
        return (value as? NSAttributedString)?.string ?? value
    }

    /// A text attribute `getter` reads ("accessibilityRole", "accessibilityLabel", "accessibilityTitle"…), attributed
    /// text read as its string; nil for an element that doesn't answer it with text.
    static func accessibilityText(_ getter: String, of element: Any) -> String? {
        accessibilityAttribute(getter, of: element) as? String
    }

    /// What's wrong with a menu button's names: an icon menu's label is what its icon shows ("tag"), unless the icon is
    /// described with the menu's name, while its title is the name it's given; nil for another element, and for a menu
    /// whose label and title agree or that has only one of them.
    static func menuNameProblem(_ element: Any) -> String? {
        guard accessibilityText("accessibilityRole", of: element) == "AXMenuButton", let label = accessibilityText("accessibilityLabel", of: element),
              let title = accessibilityText("accessibilityTitle", of: element), !label.isEmpty, !title.isEmpty, label != title else { return nil }
        return "the menu \(title) labeled \(label)"
    }
}
#endif
