import AppKit
import PuggleDBKit
import SwiftUI

/// The selected key: its header (type, name to rename, time to live to change or remove, length, memory, when it was
/// read, with refresh, auto-refresh, Copy Key Name and Delete Key…), then its value's editor: the Browser's own for
/// strings, hashes, lists, sets and sorted sets, the module types' editor for the rest (`RedisModuleTypeEditor`), and
/// for a type PuggleDB doesn't know, what can be done to any key.
struct RedisKeyDetailsView: View {
    @Bindable var details: RedisKeyDetailsModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            RedisKeyHeader(details: details)
            Divider()
            if let problem = details.problem {
                EmptyStateView(symbol: details.isGone ? "key.slash" : "exclamationmark.triangle",
                               title: details.isGone ? "The key is gone" : "The key couldn’t be read", message: problem,
                               buttonTitle: details.isGone ? nil : "Try Again") { details.refresh() }
            } else if let context = details.context {
                valueBody(context)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder private func valueBody(_ context: RedisKeyContext) -> some View {
        switch details.value {
        case .string(let model)?:
            RedisStringValueView(model: model, app: app)
        case .hash(let model)?:
            RedisHashValueView(model: model, app: app)
        case .list(let model)?:
            RedisListValueView(model: model, app: app)
        case .set(let model)?:
            RedisSetValueView(model: model, app: app)
        case .sortedSet(let model)?:
            RedisSortedSetValueView(model: model, app: app)
        case nil:
            moduleBody(context)
        }
    }

    @ViewBuilder private func moduleBody(_ context: RedisKeyContext) -> some View {
        if RedisModuleTypeEditor.handles(context.type) {
            RedisModuleTypeEditor(context: context)
        } else {
            EmptyStateView(symbol: "questionmark.square.dashed", title: "PuggleDB can’t show this type",
                           message: "TYPE says this key holds “\(context.type.rawValue)”, a type PuggleDB doesn’t know. Its time to live and memory are "
                               + "above; it can be renamed, given a time to live and deleted from the Key menu.")
        }
    }
}

/// The key's header: what it is and what can be done to it.
private struct RedisKeyHeader: View {
    @Bindable var details: RedisKeyDetailsModel
    @State private var showsRefreshOptions = false
    @FocusState private var nameFocused: Bool
    @FocusState private var ttlFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                RedisKeyTypeCapsule(type: details.type)
                nameField
                Spacer(minLength: 6)
                IconButton(symbol: "doc.on.doc", help: "Copy Key Name", size: 24, iconSize: 12) { details.copyName() }
                IconButton(symbol: "arrow.clockwise", help: "Refresh Key (⌥⌘R)", size: 24, iconSize: 12, isDisabled: details.isGone) { details.refresh() }
                Button {
                    showsRefreshOptions.toggle()
                } label: {
                    Image(systemName: details.isAutoRefreshing ? "clock.arrow.2.circlepath" : "clock")
                        .font(.system(size: 12))
                        .foregroundStyle(details.isAutoRefreshing ? Theme.accent : Theme.icon)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(details.isAutoRefreshing ? "Auto-Refresh is on: every \(RedisBrowserFooterText.seconds(details.autoRefreshInterval))" : "Auto-Refresh")
                .accessibilityLabel("Auto-Refresh")
                .popover(isPresented: $showsRefreshOptions, arrowEdge: .bottom) {
                    RedisRefreshOptions(isOn: details.isAutoRefreshing, interval: details.autoRefreshInterval, title: "Refresh this key automatically",
                                        note: "The key and its value are read again while the window shows, and never while something is being edited.",
                                        setOn: { details.setAutoRefresh($0) }, setInterval: { details.setAutoRefreshInterval($0) })
                }
                IconButton(symbol: "trash", help: details.connection.isReadOnly ? "The connection is read-only." : "Delete Key…", size: 24, iconSize: 12,
                           tint: Theme.danger, isDisabled: !details.canChange || details.isGone) { details.delete() }
                IconButton(symbol: details.isListCollapsed ? "sidebar.left" : "arrow.left.to.line.compact",
                           help: details.isListCollapsed ? "Show the Key List" : "Hide the Key List, for a Wide Value", size: 24, iconSize: 12) {
                    details.toggleList()
                }
            }
            HStack(spacing: 14) {
                ttlField
                fact("Length", RedisBrowserText.lengthDetail(details.info?.length, type: details.type))
                if !details.connection.isProduction {
                    fact("Memory", details.info.map { RedisBrowserText.memory($0.memoryUsage) } ?? "–",
                         help: RedisBrowserText.memoryHelp(details.info?.memoryUsage))
                }
                Spacer(minLength: 0)
                TimelineView(.periodic(from: .now, by: 30)) { _ in
                    Text(refreshedText)
                        .font(.db(11))
                        .foregroundStyle(Theme.textTertiary)
                }
            }
            if let problem = details.headerProblem {
                Text(problem).font(.db(11.5)).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.bar)
    }

    // MARK: Name

    @ViewBuilder private var nameField: some View {
        if details.isEditingName {
            TextField("Name", text: $details.nameText)
                .textFieldStyle(.roundedBorder)
                .font(.code(13))
                .focused($nameFocused)
                .onSubmit { details.commitRename() }
                .onExitCommand { details.cancelRename() }
                .onAppear { nameFocused = true }
                .help("Return renames the key (it’s refused when the name is taken); Esc cancels. Write a byte as \\xHH and a backslash as \\\\.")
                .accessibilityLabel("Key name")
            Button("Cancel") { details.cancelRename() }.controlSize(.small)
        } else {
            Text(details.key.shown(in: details.connection))
                .font(.code(13, .semibold))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .help(details.key.text)
                .onTapGesture(count: 2) { details.beginRename() }
            if details.canChange, !details.isGone {
                IconButton(symbol: "pencil", help: "Rename Key…", size: 22, iconSize: 11) { details.beginRename() }
            }
        }
    }

    // MARK: Time to live

    @ViewBuilder private var ttlField: some View {
        HStack(spacing: 4) {
            Text("TTL").font(.db(11, .semibold)).foregroundStyle(Theme.textTertiary)
            if details.isEditingTTL {
                TextField("No limit", text: $details.ttlText)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(width: 110)
                    .focused($ttlFocused)
                    .onSubmit { details.commitTTL() }
                    .onExitCommand { details.cancelTTLEdit() }
                    .onAppear { ttlFocused = true }
                    .help("Seconds until the key expires (1 to 2,147,483,647); empty for no limit. Return sets it, Esc cancels.")
                    .accessibilityLabel("Time to live in seconds")
                Text("s").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
            } else {
                Text(RedisBrowserText.ttlDetail(details.info?.ttl))
                    .font(.db(12))
                    .foregroundStyle(Theme.textPrimary)
                    .onTapGesture(count: 2) { details.beginTTLEdit() }
                if details.canChange, !details.isGone {
                    IconButton(symbol: "timer", help: "Set Time to Live…", size: 20, iconSize: 10) { details.beginTTLEdit() }
                    if case .expires? = details.info?.ttl {
                        IconButton(symbol: "infinity", help: "Remove Time to Live", size: 20, iconSize: 10) { details.removeTTL() }
                    }
                }
            }
        }
    }

    private func fact(_ label: String, _ value: String, help: String = "") -> some View {
        HStack(spacing: 4) {
            Text(label).font(.db(11, .semibold)).foregroundStyle(Theme.textTertiary)
            Text(value).font(.db(12)).foregroundStyle(Theme.textPrimary)
        }
        .help(help)
    }

    private var refreshedText: String {
        guard let date = details.lastRefreshed else { return details.isLoading ? "Reading…" : "" }
        let seconds = Date().timeIntervalSince(date)
        if seconds < 10 { return "Read just now" }
        if seconds < 60 { return "Read less than a minute ago" }
        return "Read " + RedisBrowserText.duration(seconds: Int64(seconds), short: true) + " ago"
    }
}
