import AppKit
import PuggleDBKit

/// The Value menu's commands, and Refresh Key, as a module type's editor answers them.
enum RedisModuleValueCommand: CaseIterable {
    /// Value ▸ Add Element… (⌘D): an entry, a member or item, a sample, items, an element, a value.
    case addElement
    /// Value ▸ Delete Element…: the selected entries, value, elements or slots.
    case deleteElement
    /// Value ▸ Edit Value (⌘E): the selected JSON value, element's attributes or array value.
    case editValue
    /// Edit ▸ Copy Value (⌥⌘C): the selected value as text.
    case copyValue
    /// Value ▸ Load Whole Value: a JSON document loaded a level at a time, loaded whole.
    case loadWholeValue
    /// Value ▸ Save Value to File…: the JSON document, or the selected element's vector.
    case saveValueToFile
    /// Key ▸ Refresh Key (⌥⌘R), and Auto-Refresh: the key read again.
    case refresh
}

/// What a module type's editor does with the Value menu's commands. The editors' models conform.
@MainActor
protocol RedisModuleValueCommands: AnyObject {
    /// Whether the command can run now (something selected, the connection not read-only…).
    func canPerform(_ command: RedisModuleValueCommand) -> Bool
    /// Runs the command.
    func perform(_ command: RedisModuleValueCommand)
    /// The menu item's title for this type, when it isn't the menu bar's own: “Add Entry…”, “Remove Elements…”; nil
    /// keeps the menu's title.
    func title(for command: RedisModuleValueCommand) -> String?
}

/// Where the Browser's command handlers find the module type editor showing a key. Each editor registers its model
/// when it shows (`RedisModuleHost`), keyed by its `RedisKeyContext`; the registry holds it weakly, so an editor that
/// went away is never found. The Browser's handlers for Add Element… (`insertDocument`), Delete Element…
/// (`deleteDocuments`), Edit Value (`editValue`), Copy Value (`copyValue`), Load Whole Value, Save Value to File… and
/// Refresh Key ask `editor(for:)` with the selected key's context, then `canPerform`, `perform` and `title(for:)`.
@MainActor
enum RedisModuleTypeCommands {
    private final class Entry {
        weak var editor: (any RedisModuleValueCommands)?
        weak var context: RedisKeyContext?

        init(editor: any RedisModuleValueCommands, context: RedisKeyContext) {
            self.editor = editor
            self.context = context
        }
    }

    private static var entries: [ObjectIdentifier: Entry] = [:]

    /// Offers an editor for a key's context, replacing any offered before for it.
    static func register(_ editor: any RedisModuleValueCommands, for context: RedisKeyContext) {
        entries = entries.filter { $0.value.editor != nil && $0.value.context != nil }
        entries[ObjectIdentifier(context)] = Entry(editor: editor, context: context)
    }

    /// The editor showing a key's context, if a module type's editor shows it.
    static func editor(for context: RedisKeyContext) -> (any RedisModuleValueCommands)? {
        guard let entry = entries[ObjectIdentifier(context)], entry.context === context else { return nil }
        return entry.editor
    }

    /// Whether a command can run on the editor showing a context: false when no module type's editor shows it.
    static func canPerform(_ command: RedisModuleValueCommand, for context: RedisKeyContext) -> Bool {
        editor(for: context)?.canPerform(command) ?? false
    }

    /// Runs a command on the editor showing a context; false when there's none, or it can't run now.
    @discardableResult
    static func perform(_ command: RedisModuleValueCommand, for context: RedisKeyContext) -> Bool {
        guard let editor = editor(for: context), editor.canPerform(command) else { return false }
        editor.perform(command)
        return true
    }
}
