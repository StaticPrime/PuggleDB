import AppKit
import PuggleDBKit
import SwiftUI

/// A Server Configuration tab (Tools area): the server's settings with a search (a cluster's nodes one at a time),
/// Edit Value… for the selected one, and Rewrite Configuration File…. Passwords show as dots.
struct RedisServerConfigView: View {
    @Bindable var model: RedisServerConfigModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            RedisToolHeader(connection: model.connection, tool: "Server Configuration") {
                HStack(spacing: 6) {
                    BarButton(title: "Edit Value…", symbol: "pencil", help: "Change the selected setting",
                              isDisabled: !model.canChange || model.selectedEntry == nil) {
                        if let entry = model.selectedEntry { RedisServerSettingSheet.show(model: model, entry: entry) }
                    }
                    BarButton(title: "Rewrite File…", symbol: "doc.badge.gearshape",
                              help: "Write the settings as they are now into the server’s configuration file, so they outlast a restart",
                              isDisabled: !model.canChange) {
                        model.rewrite()
                    }
                }
                .fixedSize()
            }
            Divider()
            PostgresToolFilterBar {
                PostgresSearchField(text: $model.search, placeholder: "Search settings", width: 220)
                if model.isCluster, model.snapshots.count > 1 {
                    Picker("Node", selection: Binding(get: { model.snapshot?.node.address ?? "" }, set: { model.nodeAddress = $0; model.selection = [] })) {
                        ForEach(model.snapshots) { snapshot in
                            Text(snapshot.node.address + (snapshot.node.role == .replica ? " (replica)" : "")).tag(snapshot.node.address)
                        }
                    }
                    .fixedSize()
                    .help("Each node of a cluster has settings of its own")
                }
                Spacer()
                BarButton(symbol: "arrow.clockwise", help: "Read the settings again (⌘R)") { model.load() }
            }
            Divider()
            if let problem = model.problem {
                NoticeBar(text: problem) { model.problem = nil }
                Divider()
            } else if let notice = model.notice {
                NoticeBar(text: notice, isError: false) { model.notice = nil }
                Divider()
            }
            content
            Divider()
            PostgresStatusBar {
                if model.isLoading { ProgressView().controlSize(.small) }
                Text("\(model.entries.count) of \(model.snapshot?.entries.count ?? 0) settings").monospacedDigit()
                Spacer()
                Text(model.connection.isReadOnly ? "Read-only: settings can’t be changed from here."
                     : "Changes last until the server restarts, unless the file is rewritten.")
                    .foregroundStyle(Theme.textTertiary)
            }
        }
        .background(Theme.surface)
        .onAppear { if !model.hasLoaded { model.load() } }
    }

    @ViewBuilder private var content: some View {
        let entries = model.entries
        if entries.isEmpty {
            if model.hasLoaded {
                EmptyStateView(symbol: "slider.horizontal.3", title: model.search.isEmpty ? "No Settings" : "No Matches",
                               message: model.search.isEmpty ? "The server didn’t list its settings." : "No setting matches “\(model.search)”.")
            } else {
                ProgressView("Reading the settings…").controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            RedisRowTable(rows: entries, columns: columns, revision: model.revision, copyText: { "\($0.name) \($0.isSensitive ? "" : $0.value)" },
                             rowHeight: 20, sticksToBottom: false, accessibilityLabel: "Server settings", actions: actions,
                             doubleClick: { entry in if model.canChange { RedisServerSettingSheet.show(model: model, entry: entry) } },
                             onSelect: { model.selection = Set($0) })
        }
    }

    private var columns: [RedisRowTableColumn<RedisServerConfigEntry>] {
        [
            RedisRowTableColumn(id: "name", title: "Name", width: 260, minWidth: 120, isMonospaced: true, text: { $0.name },
                              ascending: { $0.name < $1.name }),
            RedisRowTableColumn(id: "value", title: "Value", width: 420, minWidth: 100, isMonospaced: true,
                              text: { $0.isSensitive ? ($0.value.isEmpty ? "" : "••••••••") : $0.value },
                              color: { $0.value.isEmpty ? Theme.textTertiaryNS : Theme.textPrimaryNS },
                              tooltip: { $0.isSensitive ? "A password: PuggleDB doesn’t show it" : $0.value },
                              ascending: { $0.value < $1.value }),
        ]
    }

    private var actions: [RedisRowTableAction<RedisServerConfigEntry>] {
        [
            RedisRowTableAction(title: "Edit Value…", isEnabled: { $0.count == 1 && model.canChange }) { entries in
                if let entry = entries.first { RedisServerSettingSheet.show(model: model, entry: entry) }
            },
            RedisRowTableAction(title: "Copy Name") { entries in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entries.map(\.name).joined(separator: "\n"), forType: .string)
            },
        ]
    }
}

// MARK: Editing a setting

/// The sheet that changes one setting: its value now, the new one, and in a cluster where it goes.
@Observable
final class RedisServerSettingState {
    let model: RedisServerConfigModel
    let entry: RedisServerConfigEntry
    let closer: SheetCloser
    var value: String
    var scope = RedisServerConfigModel.Scope.node
    var problem: String?
    private(set) var isSaving = false

    init(model: RedisServerConfigModel, entry: RedisServerConfigEntry, closer: SheetCloser) {
        self.model = model
        self.entry = entry
        self.closer = closer
        value = entry.isSensitive ? "" : entry.value
    }

    var canSave: Bool { model.canChange && !isSaving && (entry.isSensitive || value != entry.value) }

    func save() {
        guard canSave else { return }
        isSaving = true
        problem = nil
        Task {
            defer { isSaving = false }
            do {
                if try await model.set(entry.name, to: value, scope: model.isCluster ? scope : .node) { closer.close() }
            } catch is CancellationError {
            } catch {
                problem = OpenConnection.message(error)
            }
        }
    }
}

struct RedisServerSettingSheet: View {
    @Bindable var state: RedisServerSettingState

    /// Opens the sheet over the tab's window.
    static func show(model: RedisServerConfigModel, entry: RedisServerConfigEntry) {
        guard model.canChange else { return }
        let closer = SheetCloser()
        let state = RedisServerSettingState(model: model, entry: entry, closer: closer)
        let host = NSHostingController(rootView: RedisServerSettingSheet(state: state))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "Edit Setting"
        sheet.styleMask = [.titled, .closable]
        closer.window = sheet
        if let window = model.hostWindow { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(state.entry.name).font(.code(14, .semibold))
            if !state.entry.isSensitive {
                FieldRow("Now", width: 70) {
                    Text(state.entry.value.isEmpty ? "(empty)" : state.entry.value)
                        .font(.code(12))
                        .foregroundStyle(Theme.textSecondary)
                        .textSelection(.enabled)
                        .lineLimit(3)
                }
            }
            FieldRow("New value", width: 70) {
                Group {
                    if state.entry.isSensitive {
                        SecureField("New password", text: $state.value)
                    } else {
                        TextField("Value", text: $state.value)
                    }
                }
                .textFieldStyle(.roundedBorder)
                .font(.code(12))
                .onSubmit { state.save() }
            }
            if state.model.isCluster {
                FieldRow("Change on", width: 70) {
                    Picker("Change on", selection: $state.scope) {
                        Text(state.model.snapshot?.node.address ?? "This node").tag(RedisServerConfigModel.Scope.node)
                        Text("Every primary").tag(RedisServerConfigModel.Scope.everyPrimary)
                    }
                    .labelsHidden()
                    .pickerStyle(.radioGroup)
                }
            }
            Text("The change takes effect at once, for every client, and lasts until the server restarts, unless the configuration file is rewritten.")
                .font(.db(11.5))
                .foregroundStyle(Theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            if let problem = state.problem {
                Label(problem, systemImage: "xmark.octagon.fill")
                    .font(.db(12))
                    .foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { state.closer.close() }
                    .keyboardShortcut(.cancelAction)
                Button("Change") { state.save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!state.canSave)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}
