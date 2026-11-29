import AppKit
import PuggleDBKit
import SwiftUI

// MARK: Hosting an editor

/// Keeps a module type's editor model for as long as the Browser shows the same key (a new `RedisKeyContext` starts a
/// new one), reads the key when it first shows, and offers the model to the Value menu's commands
/// (`RedisModuleTypeCommands`).
struct RedisModuleHost<Model: RedisModuleEditor & RedisModuleValueCommands, Content: View>: View {
    let context: RedisKeyContext
    let make: (RedisKeyContext) -> Model
    @ViewBuilder let content: (Model) -> Content

    var body: some View {
        Holder(context: context, make: make, content: content)
            .id(ObjectIdentifier(context))
    }

    private struct Holder: View {
        let context: RedisKeyContext
        let make: (RedisKeyContext) -> Model
        let content: (Model) -> Content
        @State private var model: Model?

        var body: some View {
            Group {
                if let model {
                    content(model)
                } else {
                    Theme.surface
                }
            }
            .onAppear {
                guard model == nil else { return }
                let made = make(context)
                model = made
                RedisModuleTypeCommands.register(made, for: context)
                Task { await made.reload() }
            }
        }
    }
}

// MARK: Phases

/// What an editor shows instead of its value while it reads the key, or when it can't show it: the server lacks the
/// type, the read failed (with Try Again), the key vanished or changed type.
struct RedisModulePhaseView: View {
    let phase: RedisModulePhase
    /// The type's name as people know it, for the sentences: “stream”, “JSON document”.
    let noun: String
    let retry: () -> Void

    var body: some View {
        Group {
            switch phase {
            case .loading, .ready:
                VStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Reading the \(noun)…").font(.db(12)).foregroundStyle(Theme.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .unavailable(let text):
                EmptyStateView(symbol: "puzzlepiece.extension", title: "Not Available on This Server", message: text)
            case .failed(let text):
                EmptyStateView(symbol: "exclamationmark.triangle", title: "Couldn’t Read the Key", message: text, buttonTitle: "Try Again", action: retry)
            case .missing:
                EmptyStateView(symbol: "questionmark.square.dashed", title: "The Key Is Gone",
                               message: "It expired, or something deleted or renamed it. The key list no longer shows it.")
            case .retyped(let type):
                EmptyStateView(symbol: "arrow.triangle.2.circlepath", title: "The Key Changed Type",
                               message: "It holds \(RedisModuleViewText.article(type.displayName)) \(type.displayName) now, not \(RedisModuleViewText.article(noun)) \(noun). Select it again in the key list to see it.")
            }
        }
        .background(Theme.surface)
    }
}

/// Small helpers for sentences in views.
enum RedisModuleViewText {
    /// “a” or “an” before a word.
    static func article(_ word: String) -> String {
        guard let first = word.lowercased().first else { return "a" }
        return "aeiou".contains(first) ? "an" : "a"
    }
}

// MARK: Bars

/// A strip along the top of an editor (or a pane): its mode switch and actions.
struct RedisModuleBar<Content: View>: View {
    var height: CGFloat = 36
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) { content() }
                .padding(.horizontal, 10)
                .frame(height: height)
                .frame(maxWidth: .infinity)
                .background(Theme.bar)
            Divider()
        }
    }
}

/// A strip along the bottom of a pane: what's shown, and paging.
struct RedisModuleStatusBar<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) { content() }
                .font(.db(11.5))
                .foregroundStyle(Theme.textSecondary)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .frame(maxWidth: .infinity)
                .background(Theme.bar)
        }
    }
}

/// The notice under an editor's bar, dismissed with its ×.
struct RedisModuleNoticeLine: View {
    @Binding var notice: RedisModuleNotice?

    var body: some View {
        if let current = notice {
            VStack(spacing: 0) {
                NoticeBar(text: current.text, isError: current.isError) { notice = nil }
                Divider()
            }
        }
    }
}

/// An edit button: disabled on a read-only connection (its tooltip says why), or while a change is sent.
struct RedisModuleEditButton: View {
    let title: String
    var symbol: String?
    let help: String
    let editor: any RedisModuleEditor
    var isDisabled = false
    let action: () -> Void

    var body: some View {
        BarButton(title: title, symbol: symbol, help: editor.readOnlyHelp ?? help,
                  isDisabled: !editor.canEdit || editor.isWorking || isDisabled, action: action)
    }
}

// MARK: Summaries

/// One fact in an editor's summary: a label, its value and, when it needs one, a tooltip.
struct RedisModuleFact: Identifiable {
    let label: String
    let value: String
    var help: String?
    var id: String { label }

    init(_ label: String, _ value: String, help: String? = nil) {
        self.label = label
        self.value = value
        self.help = help
    }
}

/// A key's facts in a card: labels over values, as many to a row as fit.
struct RedisModuleSummary: View {
    let facts: [RedisModuleFact]
    var minimumWidth: CGFloat = 130

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: minimumWidth), spacing: 14, alignment: .topLeading)], alignment: .leading, spacing: 10) {
            ForEach(facts) { fact in
                VStack(alignment: .leading, spacing: 2) {
                    Text(fact.label)
                        .font(.db(10.5, .medium))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                    Text(fact.value)
                        .font(.db(12.5, .medium))
                        .foregroundStyle(Theme.textPrimary)
                        .monospacedDigit()
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(fact.help ?? fact.value)
                .accessibilityElement(children: .combine)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Theme.divider))
    }
}

// MARK: Inputs

/// A multi-line field for items, values or JSON: monospaced, with a placeholder while it's empty.
struct RedisModuleTextArea: View {
    @Binding var text: String
    let placeholder: String
    var minHeight: CGFloat = 80

    var body: some View {
        TextEditor(text: $text)
            .font(.code(12))
            .scrollContentBackground(.hidden)
            .padding(4)
            .frame(minHeight: minHeight)
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.field))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.fieldBorder))
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(placeholder)
                        .font(.code(12))
                        .foregroundStyle(Theme.textTertiary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityLabel(placeholder)
    }
}

/// A short note in a form or pane: secondary text with an icon.
struct RedisModuleNote: View {
    let text: String
    var symbol = "info.circle"
    var color: Color = Theme.textSecondary

    var body: some View {
        Label {
            Text(text).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol)
        }
        .font(.db(11.5))
        .foregroundStyle(color)
    }
}

// MARK: Sheets

/// Shows a SwiftUI form as a sheet over the window (or as a window of its own when there's none). The content gets the
/// closer that ends the sheet.
@MainActor
enum RedisModuleSheet {
    @discardableResult
    static func show<Content: View>(_ title: String, over window: NSWindow?, @ViewBuilder content: (SheetCloser) -> Content) -> NSWindow {
        let closer = SheetCloser()
        let host = NSHostingController(rootView: content(closer))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = title
        sheet.styleMask = [.titled, .closable, .resizable]
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
        return sheet
    }
}

/// A form in a sheet: a title, the fields, a problem or note, and Cancel and the action button (Return), which waits
/// while the change is sent.
struct RedisModuleForm<Fields: View>: View {
    let title: String
    var message: String?
    var problem: String?
    let action: String
    var isDestructive = false
    var canSave = true
    var isWorking = false
    var width: CGFloat = 480
    let cancel: () -> Void
    let save: () -> Void
    @ViewBuilder let fields: () -> Fields

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.db(15, .bold))
            if let message {
                Text(message).font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            }
            fields()
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.db(11.5))
                    .foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if isWorking { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button(action, role: isDestructive ? .destructive : nil, action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave || isWorking)
            }
        }
        .padding(20)
        .frame(width: width)
    }
}
