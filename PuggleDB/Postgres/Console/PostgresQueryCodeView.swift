import AppKit
import PuggleDBKit
import SwiftUI

/// Query Code: the statement at the cursor as a program in the language chosen, to copy into an application. It
/// connects with the connection's settings (never its password), sends the statement's parameters as values (the
/// ones last given), and prints each row.
struct PostgresQueryCodeView: View {
    let model: PostgresConsoleModel
    let settings: AppSettings

    private var code: String? {
        guard let statement = model.queryCodeStatement else { return nil }
        return PGQueryCode.generate(sql: statement.sql, parameters: statement.parameters, profile: model.connection.profile,
                                    database: model.database, language: settings.postgresQueryCodeLanguage)
    }

    var body: some View {
        let code = code
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("Language", selection: Binding(get: { settings.postgresQueryCodeLanguage }, set: { settings.postgresQueryCodeLanguage = $0 })) {
                    ForEach(PGQueryCode.Language.allCases) { language in
                        Text(language.displayName).tag(language)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .help("The language to write the statement in")
                Text("The statement at the cursor")
                    .font(.db(11.5))
                    .foregroundStyle(Theme.textTertiary)
                Spacer()
                BarButton(title: "Copy Code", symbol: "doc.on.doc", help: "Copy the code", isDisabled: code == nil) {
                    guard let code else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(Theme.surface)
            Divider()
            if let code {
                PostgresCodeText(text: code)
            } else {
                EmptyStateView(symbol: "chevron.left.forwardslash.chevron.right", title: "No Statement",
                               message: "Query Code writes out the statement at the cursor, or the first one selected.")
            }
        }
    }
}

/// Code to read and copy: monospaced, with line numbers, not wrapped. Unlike the editors it never takes the keyboard,
/// so the SQL editor's caret, which the code follows, stays where it is.
struct PostgresCodeText: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let textView = scroll.documentView as? NSTextView else { return scroll }
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.font = Theme.codeFont(12.5)
        textView.textColor = Theme.textPrimaryNS
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.backgroundColor = Theme.surfaceNS
        textView.usesFindBar = true
        textView.isHorizontallyResizable = true
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.setAccessibilityLabel("Query Code")
        scroll.hasHorizontalScroller = true
        scroll.borderType = .noBorder
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        scroll.verticalRulerView = LineNumberRuler(textView: textView)
        textView.string = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let textView = scroll.documentView as? NSTextView, textView.string != text else { return }
        textView.string = text
        scroll.verticalRulerView?.needsDisplay = true
    }
}
