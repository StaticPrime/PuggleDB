import AppKit
import PuggleDBKit
import SwiftUI

/// The Amazon DynamoDB connection editor's sheet: the header, the tabs, the problems, and Test, Cancel, Save and
/// Connect; with Test Connection, Choose Cluster… and the connection string's sheets.
struct DynamoDBConnectionEditorView: View {
    @Bindable var editor: DynamoDBConnectionEditorState
    /// Called with the saved connection and whether to connect, or nil when cancelled.
    let finish: (SavedConnection?, Bool) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ConnectionEditorHeader(title: editor.isNew ? "New Amazon DynamoDB Connection" : "Edit Amazon DynamoDB Connection",
                                   name: $editor.draft.profile.name, color: $editor.draft.profile.color, folderID: $editor.draft.folderID,
                                   folders: editor.app.library.folders, tags: $editor.draft.tags,
                                   tagSuggestions: ConnectionTagInput.suggestions(from: editor.app.library.connections, excluding: editor.draft.profile.id),
                                   namePlaceholder: editor.suggestedName ?? "Connection name")
            Divider()
            Picker("Settings", selection: $editor.tab) {
                ForEach(DynamoDBConnectionEditorState.Tab.allCases) { tab in Text(tab.rawValue).tag(tab) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.vertical, 10)
            ScrollView {
                Group {
                    switch editor.tab {
                    case .connection: DynamoDBConnectionTab(editor: editor)
                    case .aws: DynamoDBAWSTab(editor: editor)
                    case .tls: DynamoDBTLSTab(editor: editor)
                    case .ssh:
                        SSHTunnelForm(transport: $editor.draft.profile.transport, settings: $editor.draft.profile.ssh, password: $editor.draft.sshPassword,
                                      privateKey: $editor.draft.sshPrivateKey, passphrase: $editor.draft.sshPrivateKeyPassphrase,
                                      hostTab: DynamoDBConnectionEditorState.Tab.connection.rawValue)
                    case .proxy:
                        ProxyForm(settings: $editor.draft.profile.proxy, password: $editor.draft.proxyPassword,
                                  throughSSH: editor.draft.profile.transport == .ssh)
                    case .advanced: DynamoDBAdvancedTab(editor: editor)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            }
            // A long tab scrolls rather than making the sheet taller than its window, or than a small display.
            .editorTabsHeight()
            if let problem = editor.secretsProblem {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "key.slash").foregroundStyle(Theme.warning)
                        .accessibilityHidden(true)
                    Text(problem).font(.db(12)).foregroundStyle(Theme.textPrimary).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Try Again") { editor.readSecrets() }
                        .controlSize(.small)
                        .help("Read the saved keys, passwords and tokens from your keychain again")
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 6)
            }
            if let problem = editor.problem {
                ConnectionEditorProblem(text: problem)
            }
            Divider()
            ConnectionEditorFooter(canSave: editor.canSave, test: { editor.test() }, cancel: {
                editor.close()
                finish(nil, false)
            }) { connect in
                Task {
                    if let saved = await editor.save(connecting: connect) {
                        editor.close()
                        finish(saved, connect)
                    }
                }
            }
        }
        .frame(width: 700)
        .sheet(isPresented: $editor.showsTest) { DynamoDBTestConnectionView(editor: editor) }
        .sheet(item: $editor.clusterChooser) { chooser in
            DynamoDBDAXClusterChooserView(model: chooser) { cluster in editor.finishChoosingCluster(cluster) }
        }
        .sheet(isPresented: $editor.showsConnectionString) {
            ConnectionStringSheet(placeholder: "dynamodb://us-east-1",
                                  explanation: "Paste a connection string to fill in the settings: a dynamodb:// or dax:// link, an endpoint’s address, a "
                                      + "table’s ARN, or the export AWS_ACCESS_KEY_ID=… lines AWS’s tools print. Or copy the one these settings make, "
                                      + "which never holds a secret.",
                                  current: { editor.draft.connectionString },
                                  use: { try editor.draft.apply(connectionString: $0) },
                                  close: { editor.showsConnectionString = false })
        }
    }
}

// MARK: - Test Connection

struct DynamoDBTestConnectionView: View {
    @Bindable var editor: DynamoDBConnectionEditorState

    var body: some View {
        ConnectionTestSheet(connectionName: editor.draft.profile.name, color: editor.draft.profile.color, isTesting: editor.isTesting,
                            steps: editor.testSteps, connected: editor.testResult?.summary, failure: editor.testFailure,
                            stop: { editor.stopTest() }, done: { editor.showsTest = false }, accessory: accessory,
                            stepTitle: { editor.stepTitle($0) }, saysFailureOnce: true, advice: editor.testAdvice)
    }

    /// Whose keys AWS took, and the first tables, once connected.
    private var accessory: AnyView? {
        guard let result = editor.testResult else { return nil }
        let tables = result.tables.prefix(8).joined(separator: ", ") + (result.tables.count > 8 || result.hasMoreTables ? ", …" : "")
        return AnyView(VStack(alignment: .leading, spacing: 4) {
            Label("Signed in with \(result.keys).", systemImage: "person.badge.key")
            if !result.tables.isEmpty {
                Text("Tables: \(tables)").font(.code(11.5)).foregroundStyle(Theme.textSecondary).lineLimit(2)
            }
        }
        .font(.db(12))
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Theme.selection.opacity(0.45))))
    }
}
