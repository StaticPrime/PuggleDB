import AppKit
import PuggleDBKit
import SwiftUI

/// Query Code: a query as a program in the language chosen, to copy into an application, or (in the MongoDB Shell's
/// language) to open in a shell tab. The connection string in the code never has the password.
struct QueryCodeView: View {
    let input: QueryCodeInput?
    let connection: OpenConnection
    let settings: AppSettings
    /// Opens the shell's code in a shell tab, when there's one to open it in.
    var openInShell: ((String) -> Void)?

    private var code: String {
        guard let input else { return "" }
        return QueryCode.generate(input, language: settings.queryCodeLanguage, connectionString: ConnectionString.format(connection.profile))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("Language", selection: Binding(get: { settings.queryCodeLanguage }, set: { settings.queryCodeLanguage = $0 })) {
                    ForEach(QueryCodeLanguage.allCases) { language in
                        Text(language.displayName).tag(language)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .help("The language to write the query in")
                Spacer()
                if settings.queryCodeLanguage == .shell, let openInShell {
                    BarButton(title: "Open in Shell", symbol: "terminal", help: "Open this code in a new shell tab") { openInShell(code) }
                }
                BarButton(title: "Copy Code", symbol: "doc.on.doc", help: "Copy the code", isDisabled: input == nil) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(Theme.surface)
            Divider()
            if input == nil {
                EmptyStateView(symbol: "chevron.left.forwardslash.chevron.right", title: "No Query",
                               message: "Query Code writes out a find or an aggregation.")
            } else {
                CodeEditor(text: .constant(code), isEditable: false, wraps: false, highlights: settings.queryCodeLanguage == .shell)
                    .id(settings.queryCodeLanguage)
            }
        }
    }
}
