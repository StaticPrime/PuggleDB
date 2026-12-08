import AppKit
import PuggleDBKit
import SwiftUI

/// Query Code: a DynamoDB request as a program in the language chosen (`DynamoDBQueryCode`), with the connection's
/// region and endpoint and never its secrets, to copy into an application. The language is kept in Settings for the
/// next time.
struct DynamoDBQueryCodePane: View {
    let request: DynamoDBQueryCode.Request?
    let profile: DynamoDBProfile
    let settings: AppSettings
    /// What the code is of: "The statement at the cursor, or the selection".
    let caption: String
    /// What's shown when there's no request.
    let emptyMessage: String

    var body: some View {
        let language = Self.language(in: settings)
        let code = request.map { DynamoDBQueryCode.generate($0, profile: profile, language: language) }
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("Language", selection: Binding(get: { language }, set: { settings.dynamoDB.queryCodeLanguage = $0.rawValue })) {
                    ForEach(DynamoDBQueryCode.Language.allCases) { language in Text(language.displayName).tag(language) }
                }
                .labelsHidden()
                .fixedSize()
                .help("The language to write the request in")
                Text(caption)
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
                DynamoDBCodeText(text: code)
            } else {
                EmptyStateView(symbol: "chevron.left.forwardslash.chevron.right", title: "No Statement", message: emptyMessage)
            }
        }
    }

    /// The language Query Code was last shown in, else the first.
    static func language(in settings: AppSettings) -> DynamoDBQueryCode.Language {
        DynamoDBQueryCode.Language(rawValue: settings.dynamoDB.queryCodeLanguage) ?? .python
    }
}

/// A console's Query Code pane: the statement at the cursor (or the selection's first), with the values last given for
/// its parameters, read as Run would read it.
struct DynamoDBConsoleQueryCodeView: View {
    let model: DynamoDBConsoleModel
    let app: AppModel

    var body: some View {
        DynamoDBQueryCodePane(request: model.queryCodeRequest, profile: model.connection.profile, settings: app.settings,
                              caption: "The statement at the cursor, or the selection",
                              emptyMessage: "Query Code writes out the statement at the cursor, or the selection’s first statement.")
    }
}

extension DynamoDBConsoleModel {
    /// What Query Code writes out: the statement at the cursor or the selection's statements (the program runs the
    /// first), the values last given for its `?` parameters (none given: NULL, said in the code), read with strongly
    /// consistent reads when Run would. Nil when there's no statement.
    var queryCodeRequest: DynamoDBQueryCode.Request? {
        let picked = editorSelection.length > 0 ? statements(in: editorSelection) : statementAtCursor.map { [$0] } ?? []
        guard let first = picked.first, !DynamoDBPartiQLSyntax.sentText(first.text).isEmpty else { return nil }
        let parsed = DynamoDBPartiQLStatement(DynamoDBPartiQLSyntax.sentText(first.text))
        let parameters: [DynamoDBValue?] = (0..<parsed.parameterCount).map { index in
            guard let typed = parameterValues["?\(index + 1)"] else { return nil }
            return DynamoDBPartiQLParameterValue.value(from: typed)
        }
        let consistent = parsed.kind == .select && settings.dynamoDB.readsConsistently && !readsGlobalIndex(parsed)
        let sent = picked.map { DynamoDBPartiQLSyntax.sentText($0.text) }.filter { !$0.isEmpty }
        return .partiQL(script: sent.joined(separator: ";\n"), parameters: parameters, consistentRead: consistent)
    }
}

/// Query Code for a table tab's Query or Scan, in a sheet over its window: `show(_:connection:settings:over:)`.
@MainActor
enum DynamoDBQueryCodeSheet {
    /// Shows `request` as a program, written for `connection`'s profile, until Done.
    static func show(_ request: DynamoDBSavedRequest, connection: DynamoDBOpenConnection, settings: AppSettings, over window: NSWindow?) {
        let closer = SheetCloser()
        let host = NSHostingController(rootView: VStack(spacing: 0) {
            DynamoDBQueryCodePane(request: .request(request), profile: connection.profile, settings: settings,
                                  caption: "The tab’s \(request.operation.displayName), every page", emptyMessage: "")
            Divider()
            HStack {
                Spacer()
                Button("Done") { closer.close() }.keyboardShortcut(.cancelAction)
            }
            .padding(10)
        }
        .frame(minWidth: 680, idealWidth: 760, minHeight: 440, idealHeight: 560))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "Query Code"
        sheet.styleMask = [.titled, .closable, .resizable]
        closer.window = sheet
        shown = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }

    /// The sheet last shown, for the self-test.
    private(set) static weak var shown: NSWindow?
}
