import AppKit
import PuggleDBKit
import SwiftUI

/// A Clients tab (Tools area): who's connected to the server (to each node, in a cluster), what each last ran, how long
/// it's been connected and idle, and the memory it holds; a filter; Kill Client…; and Refresh with Auto-Refresh.
/// PuggleDB's own connections are marked.
struct RedisClientsView: View {
    @Bindable var model: RedisClientsModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            RedisToolHeader(connection: model.connection, tool: "Clients") {
                BarButton(title: "Kill Client…", symbol: "xmark.octagon", help: "Close the selected clients’ connections",
                          isDisabled: !model.canKill || model.selection.isEmpty) {
                    model.killSelected()
                }
                .fixedSize()
            }
            Divider()
            PostgresToolFilterBar {
                PostgresSearchField(text: $model.filter, placeholder: "Filter clients", width: 220)
                Spacer()
                Toggle("Refresh every", isOn: $model.autoRefresh)
                Picker("Every", selection: $model.interval) {
                    ForEach(RedisRefreshInterval.choices, id: \.self) { seconds in Text(RedisRefreshInterval.short(seconds)).tag(seconds) }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(!model.autoRefresh)
                BarButton(symbol: "arrow.clockwise", help: "Read the client list again (⌘R)") { model.load() }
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
                Text(statusText).monospacedDigit()
                ForEach(model.problems) { problem in
                    Label("\(problem.node.address): \(problem.message)", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.warning)
                        .lineLimit(1)
                }
                Spacer()
                if model.connection.isReadOnly {
                    Text("Read-only: PuggleDB doesn’t kill clients from here.").foregroundStyle(Theme.textTertiary)
                }
            }
        }
        .background(Theme.surface)
        .onAppear { model.appear() }
        .onDisappear { model.disappear() }
    }

    @ViewBuilder private var content: some View {
        let rows = model.shownRows
        if rows.isEmpty {
            if model.hasLoaded {
                EmptyStateView(symbol: "person.2", title: model.filter.isEmpty ? "No Clients" : "No Matches",
                               message: model.filter.isEmpty ? "The server listed no connections." : "No client matches “\(model.filter)”.")
            } else {
                ProgressView("Reading the client list…").controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            RedisRowTable(rows: rows, columns: columns, revision: model.revision, copyText: { $0.client.fields.map { "\($0.name)=\($0.value)" }.joined(separator: " ") },
                             rowHeight: 20, sticksToBottom: false, accessibilityLabel: "Clients", actions: actions,
                             onSelect: { model.selection = Set($0) })
        }
    }

    private var statusText: String {
        let count = model.rows.count
        var text = "\(RedisToolFormat.count(count)) \(count == 1 ? "client" : "clients")"
        let own = model.rows.filter(\.isOwn).count
        if own > 0 { text += ", \(own) of them PuggleDB’s" }
        if !model.filter.isEmpty { text += " · \(model.shownRows.count) shown" }
        return text
    }

    private var columns: [RedisRowTableColumn<RedisClientRow>] {
        var columns: [RedisRowTableColumn<RedisClientRow>] = [
            RedisRowTableColumn(id: "id", title: "ID", width: 54, minWidth: 34, isNumeric: true, text: { String($0.client.id) },
                              color: { _ in Theme.textSecondaryNS }, ascending: { $0.client.id < $1.client.id }),
            RedisRowTableColumn(id: "address", title: "Address", width: 140, minWidth: 70, isMonospaced: true, text: { $0.client.address },
                              ascending: { $0.client.address < $1.client.address }),
            RedisRowTableColumn(id: "name", title: "Name", width: 130, minWidth: 50,
                              text: { $0.client.name },
                              color: { $0.isOwn ? Theme.accentTextNS : Theme.textPrimaryNS },
                              tooltip: { $0.isOwn ? "One of PuggleDB’s own connections" : $0.client.name },
                              ascending: { $0.client.name < $1.client.name }),
            RedisRowTableColumn(id: "user", title: "User", width: 70, minWidth: 40, text: { $0.client.user ?? "" },
                              ascending: { ($0.client.user ?? "") < ($1.client.user ?? "") }),
            RedisRowTableColumn(id: "db", title: "DB", width: 34, minWidth: 26, isNumeric: true, text: { $0.client.database.map(String.init) ?? "" },
                              ascending: { ($0.client.database ?? -1) < ($1.client.database ?? -1) }),
            RedisRowTableColumn(id: "age", title: "Connected", width: 76, minWidth: 50, isNumeric: true,
                              text: { $0.client.age.map(RedisToolFormat.duration(seconds:)) ?? "" },
                              ascending: { ($0.client.age ?? 0) < ($1.client.age ?? 0) }),
            RedisRowTableColumn(id: "idle", title: "Idle", width: 64, minWidth: 40, isNumeric: true,
                              text: { $0.client.idle.map(RedisToolFormat.duration(seconds:)) ?? "" },
                              color: { ($0.client.idle ?? 0) >= 3600 ? Theme.textTertiaryNS : Theme.textPrimaryNS },
                              ascending: { ($0.client.idle ?? 0) < ($1.client.idle ?? 0) }),
            RedisRowTableColumn(id: "flags", title: "Flags", width: 54, minWidth: 34, isMonospaced: true, text: { $0.client.rawFlags },
                              tooltip: { row in
                                  let names = row.client.flags.map(\.displayName).sorted()
                                  return names.isEmpty ? "No flags" : names.joined(separator: ", ")
                              },
                              ascending: { $0.client.rawFlags < $1.client.rawFlags }),
            RedisRowTableColumn(id: "command", title: "Last Command", width: 110, minWidth: 50, isMonospaced: true,
                              text: { $0.client.lastCommand ?? "" }, ascending: { ($0.client.lastCommand ?? "") < ($1.client.lastCommand ?? "") }),
            RedisRowTableColumn(id: "resp", title: "Protocol", width: 60, minWidth: 40, text: { $0.client.protocolVersion.map { "RESP\($0)" } ?? "" },
                              color: { _ in Theme.textSecondaryNS }, ascending: { ($0.client.protocolVersion ?? 0) < ($1.client.protocolVersion ?? 0) }),
            RedisRowTableColumn(id: "library", title: "Library", width: 110, minWidth: 50,
                              text: { row in [row.client.libraryName, row.client.libraryVersion].compactMap { $0 }.joined(separator: " ") },
                              color: { _ in Theme.textSecondaryNS }, ascending: { ($0.client.libraryName ?? "") < ($1.client.libraryName ?? "") }),
            RedisRowTableColumn(id: "memory", title: "Memory", width: 80, minWidth: 50, isNumeric: true,
                              text: { $0.client.totalMemory.map(RedisToolFormat.bytes) ?? "" },
                              ascending: { ($0.client.totalMemory ?? 0) < ($1.client.totalMemory ?? 0) }),
        ]
        if model.isCluster {
            columns.insert(RedisRowTableColumn(id: "node", title: "Node", width: 130, minWidth: 60, isMonospaced: true,
                                             text: { $0.client.node?.address ?? "" }, color: { _ in Theme.textSecondaryNS },
                                             ascending: { ($0.client.node?.address ?? "") < ($1.client.node?.address ?? "") }), at: 1)
        }
        return columns
    }

    private var actions: [RedisRowTableAction<RedisClientRow>] {
        [
            RedisRowTableAction(title: "Copy Address") { rows in
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(rows.map(\.client.address).joined(separator: "\n"), forType: .string)
            },
            RedisRowTableAction(title: "Kill Client…", isEnabled: { !$0.isEmpty && model.canKill }) { rows in
                model.kill(rows)
            },
        ]
    }
}
