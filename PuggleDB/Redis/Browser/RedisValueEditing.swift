import AppKit
import PuggleDBKit
import SwiftUI

/// The checks around editing a value in the Format menu's format, shared by every editor: why a value can't be edited
/// (it was decompressed, or the format only shows values), the warning before editing one that saving would rewrite
/// or that has bytes the text can't hold (with “Edit as ASCII”, which keeps every byte), and turning the edited text
/// back into bytes (offering to save text the format can't read as plain text instead).
@MainActor
enum RedisValueEditing {
    /// Why the value can't be edited in the window's format, for a disabled control's tooltip; nil when it can.
    static func whyNotEditable(_ data: Data, role: RedisValueFormat.Role, context: RedisKeyContext) -> String? {
        if let reason = context.readOnlyReason { return reason }
        let value = context.formatted(data, role: role)
        if let compression = value.decompressedFrom {
            return "This value is shown decompressed from \(compression.displayName), and decompressed values can’t be edited: PuggleDB doesn’t compress values again."
        }
        guard context.format.isEditable, value.editText != nil else {
            return "Values can’t be edited as \(context.format.displayName). Choose Unicode, ASCII, JSON, Markdown, MessagePack, PHP Serialized or Timestamp to Date in Value ▸ Format."
        }
        return nil
    }

    /// The text to edit a value in, after asking when editing would change its bytes; nil when it can't be edited
    /// (the person is told why) or they cancelled. “Edit as ASCII” switches the window's format and edits in it.
    static func editText(for data: Data, role: RedisValueFormat.Role, context: RedisKeyContext) async -> String? {
        if let reason = whyNotEditable(data, role: role, context: context) {
            tell("This value can’t be edited.", reason, over: redisPresentingWindow(context.hostWindow))
            return nil
        }
        switch context.format.editCheck(for: data, role: role) {
        case .exact:
            break
        case .rewrites:
            let message = "Saving writes the value the way \(context.format.displayName) writes values, so its bytes may change even though it reads the same."
            guard await ask("Edit the value as \(context.format.displayName)?", message, action: "Edit Anyway", over: redisPresentingWindow(context.hostWindow)) else { return nil }
        case .losesBytes:
            let message = "Some of its bytes aren’t text, and editing it as \(context.format.displayName) would lose them. ASCII shows them as \\xHH escapes and keeps every byte."
            switch await choose("This value has bytes that aren’t text.", message, buttons: ["Edit as ASCII", "Edit Anyway", "Cancel"], over: redisPresentingWindow(context.hostWindow)) {
            case 0:
                context.chooseFormat(.ascii)
                return context.formatted(data, role: role).editText
            case 1:
                break
            default:
                return nil
            }
        case .notEditable:
            tell("This value can’t be edited.", "Values can’t be edited as \(context.format.displayName).", over: redisPresentingWindow(context.hostWindow))
            return nil
        }
        return context.formatted(data, role: role).editText
    }

    /// The bytes edited text stands for in the window's format; nil when the person cancelled or the format can't hold
    /// it (they're told why). Text the format can't read (JSON that doesn't parse) can be saved as plain text instead.
    static func bytes(for text: String, context: RedisKeyContext) async -> Data? {
        do {
            return try context.format.encode(text)
        } catch {
            switch error.kind {
            case .syntax:
                let message = (error.errorDescription ?? "") + " Save it as plain text instead?"
                guard await ask("The text isn’t valid \(context.format.displayName).", message, action: "Save as Text", over: redisPresentingWindow(context.hostWindow)) else {
                    return nil
                }
                return Data(text.utf8)
            case .unrepresentable:
                tell("The value can’t be saved.", error.errorDescription ?? "", over: redisPresentingWindow(context.hostWindow))
                return nil
            }
        }
    }

    /// Asks with several buttons; the index of the one clicked, or nil.
    static func choose(_ title: String, _ message: String, buttons: [String], over window: NSWindow?) async -> Int? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        for button in buttons { alert.addButton(withTitle: button) }
        let response: NSApplication.ModalResponse
        if let window {
            response = await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            }
        } else {
            response = alert.runModal()
        }
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return buttons.indices.contains(index) ? index : nil
    }
}

// MARK: The bigger editor

/// A sheet for editing a long value: a text editor in the code font with Save and Cancel. Save hands the text to the
/// editor's model, which says what went wrong (the sheet stays open) or nil (it closes).
@MainActor
enum RedisValueEditorSheet {
    static func show(title: String, subtitle: String, text: String, over window: NSWindow?, save: @escaping (String) async -> String?) {
        let closer = SheetCloser()
        let state = RedisValueEditorState(title: title, subtitle: subtitle, text: text, save: save, closer: closer)
        let host = NSHostingController(rootView: RedisValueEditorView(state: state))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = title
        sheet.styleMask = [.titled, .closable, .resizable]
        sheet.setContentSize(NSSize(width: 640, height: 460))
        sheet.minSize = NSSize(width: 420, height: 260)
        closer.window = sheet
        shownState = state
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }

    /// The sheet on screen, for the self-test.
    private(set) static weak var shownState: RedisValueEditorState?
}

@MainActor
@Observable
final class RedisValueEditorState {
    let title: String
    let subtitle: String
    var text: String
    var problem: String?
    private(set) var isSaving = false
    @ObservationIgnored let save: (String) async -> String?
    @ObservationIgnored let closer: SheetCloser

    init(title: String, subtitle: String, text: String, save: @escaping (String) async -> String?, closer: SheetCloser) {
        self.title = title
        self.subtitle = subtitle
        self.text = text
        self.save = save
        self.closer = closer
    }

    func commit() {
        isSaving = true
        Task {
            let problem = await save(text)
            isSaving = false
            if let problem {
                self.problem = problem
            } else {
                closer.close()
            }
        }
    }

    func cancel() { closer.close() }
}

private struct RedisValueEditorView: View {
    @Bindable var state: RedisValueEditorState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(state.title).font(.db(13, .semibold)).foregroundStyle(Theme.textPrimary)
                Text(state.subtitle).font(.db(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(2)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            Divider()
            RedisTextEditor(text: $state.text)
            Divider()
            HStack(spacing: 10) {
                if let problem = state.problem {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger).accessibilityHidden(true)
                    Text(problem).font(.db(11.5)).foregroundStyle(Theme.danger).lineLimit(3).textSelection(.enabled)
                }
                Spacer(minLength: 8)
                if state.isSaving { ProgressView().controlSize(.small) }
                Button("Cancel") { state.cancel() }
                    .keyboardShortcut(.cancelAction)
                // Return types a line break in the editor: Save is ⌘Return.
                Button("Save") { state.commit() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(state.isSaving)
                    .help("Save (⌘Return)")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .background(Theme.surface)
        .frame(minWidth: 420, minHeight: 260)
    }
}
