import AppKit
import PuggleDBKit
import SwiftUI

/// Text typed for a new field, element or member, as bytes: with ASCII chosen in Value ▸ Format, `\xHH` and the other
/// escapes ASCII shows are read back as the bytes they stand for; otherwise the text is saved as typed (UTF-8).
@MainActor
enum RedisElementInput {
    static func bytes(_ text: String, context: RedisKeyContext) -> Data? {
        if context.format == .ascii { return try? RedisTextEscaping.asciiUnescape(text) }
        return Data(text.utf8)
    }

    /// How typed elements are read, for the sheets' notes.
    static func note(for context: RedisKeyContext) -> String {
        context.format == .ascii
            ? "Values are read as ASCII: \\xHH is a byte, and \\n, \\t, \\\\ and \\\" are what they stand for."
            : "Values are saved as typed. To type bytes as \\xHH, choose ASCII in Value ▸ Format."
    }
}

/// The bar above a collection's elements: a filter (for hashes, sets and sorted sets), how many are shown of how many,
/// and the editor's buttons.
struct RedisCollectionBar<Buttons: View>: View {
    var filterPlaceholder: String?
    var filterText: Binding<String>?
    var applyFilter: () -> Void = {}
    let count: String
    var isLoading = false
    @ViewBuilder var buttons: () -> Buttons

    var body: some View {
        HStack(spacing: 8) {
            if let filterText, let filterPlaceholder {
                TextField(filterPlaceholder, text: filterText)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .font(.code(11.5))
                    .frame(minWidth: 120, maxWidth: 220)
                    .onSubmit(applyFilter)
                    .onExitCommand {
                        filterText.wrappedValue = ""
                        applyFilter()
                    }
                    .help("A pattern: * matches anything, ? one character, [abc] one of them. Return applies it, Esc clears it.")
                    .accessibilityLabel(filterPlaceholder)
            }
            Text(count)
                .font(.db(11.5))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
                .layoutPriority(-1)
            if isLoading { ProgressView().controlSize(.small) }
            Spacer(minLength: 4)
            buttons()
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(Theme.bar)
    }
}

/// Under a collection's elements: Load More when there are more to read.
struct RedisLoadMoreBar: View {
    let text: String
    var isLoading = false
    let action: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Spacer()
            if isLoading { ProgressView().controlSize(.small) }
            Button(text, action: action)
                .controlSize(.small)
                .disabled(isLoading)
            Spacer()
        }
        .padding(.vertical, 5)
        .background(Theme.bar)
    }
}

/// Below a collection's elements: the selected one's value whole, in the window's format.
struct RedisElementDetail: View {
    /// The selected element's value, formatted; nil when none or several are selected.
    let value: RedisFormattedValue?
    let selectedCount: Int
    let noun: String
    let settings: AppSettings

    var body: some View {
        Group {
            if let value {
                RedisFormattedValueView(value: value, settings: settings)
            } else {
                Text(selectedCount > 1 ? "\(selectedCount.formatted()) \(noun)s selected."
                     : "Select \("aeiou".contains(noun.prefix(1)) ? "an" : "a") \(noun) to see its value whole.")
                    .font(.db(12))
                    .foregroundStyle(Theme.textTertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minHeight: 70, idealHeight: 130)
        .background(Theme.surface)
    }
}

/// A table cell that shows text, or while it's being edited, a field: Return saves, Esc cancels.
struct RedisInlineEditCell: View {
    let text: String
    let isEditing: Bool
    @Binding var editText: String
    var alignment: Alignment = .leading
    var font: Font = .code(12)
    var color: Color = Theme.textPrimary
    let commit: () -> Void
    let cancel: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        if isEditing {
            TextField("", text: $editText)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .font(font)
                .focused($focused)
                .onSubmit(commit)
                .onExitCommand(perform: cancel)
                .onAppear { focused = true }
                .accessibilityLabel("Edit")
        } else {
            Text(text)
                .font(font)
                .foregroundStyle(color)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: alignment)
                .help(text.count > 60 ? String(text.prefix(500)) : "")
        }
    }
}

/// What every collection editor needs to say about deleting elements: the question, and what removing the last one
/// does.
@MainActor
enum RedisCollectionText {
    /// “Delete the field “name”?” or “Delete 3 fields?”, with a warning when they're all the key holds.
    static func deleteQuestion(noun: String, names: [String], removesAll: Bool, key: RedisKey) -> (String, String) {
        let title = names.count == 1 ? "Delete the \(noun) “\(names[0].prefix(68))”?" : "Delete \(names.count.formatted()) \(noun)s?"
        var message = names.count == 1 ? "It will be removed from “\(key.quotedForMessage)”." : "They will be removed from “\(key.quotedForMessage)”."
        if removesAll { message += " They’re all the key holds, so Redis deletes the key too." }
        return (title, message)
    }

    /// “Showing 500 of 1,204 fields”.
    static func count(shown: Int, total: Int, noun: String, filtered: Bool) -> String {
        let plural = total == 1 ? noun : noun + "s"
        if filtered { return "\(shown.formatted()) found of \(total.formatted()) \(plural)" }
        if shown >= total { return "\(total.formatted()) \(plural)" }
        return "Showing \(shown.formatted()) of \(total.formatted()) \(plural)"
    }
}
