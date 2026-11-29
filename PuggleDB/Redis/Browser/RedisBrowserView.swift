import AppKit
import PuggleDBKit
import SwiftUI

/// A Browser tab: the keys on one side and the selected key's value on the other (Browser area).
///
/// The header says where it is, with the list's view (a list or a tree) and New Key; the filter bar filters names or
/// searches values; the key list sits beside the selected key's details in a split the person can resize, and the
/// list can be hidden for a wide value. Under the list, how much of the database has been scanned, Scan More and Scan
/// to the End, and the list's own refresh.
struct RedisBrowserView: View {
    let model: RedisBrowserModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            RedisToolHeader(connection: model.connection, database: model.database, tool: "Browser") {
                RedisBrowserHeaderButtons(model: model)
            }
            Divider()
            RedisFilterBar(model: model)
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            HSplitView {
                if !model.isListCollapsed {
                    VStack(spacing: 0) {
                        ZStack {
                            RedisKeyListView(model: model)
                            RedisKeyListOverlay(model: model)
                        }
                        Divider()
                        RedisKeyListFooter(model: model)
                    }
                    .frame(minWidth: 260, idealWidth: 420, maxWidth: .infinity)
                }
                RedisDetailsArea(model: model, app: app)
                    .frame(minWidth: 360, idealWidth: 520, maxWidth: .infinity)
            }
        }
        .background(Theme.surface)
    }
}

/// The header's buttons: the list's view, New Key and Delete Keys Matching….
private struct RedisBrowserHeaderButtons: View {
    let model: RedisBrowserModel

    var body: some View {
        HStack(spacing: 6) {
            Picker("Show keys as", selection: Binding(get: { model.viewMode }, set: { model.setViewMode($0) })) {
                Image(systemName: "list.bullet.indent").help("Show Keys as Tree (⌥⌘1)").tag(RedisBrowserViewMode.tree)
                    .accessibilityLabel("Tree")
                Image(systemName: "list.bullet").help("Show Keys as List (⌥⌘2)").tag(RedisBrowserViewMode.list)
                    .accessibilityLabel("List")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            BarDivider()
            BarButton(title: "New Key", symbol: "plus", help: model.readOnlyReason ?? "New Key… (⇧⌘K)", isDisabled: !model.canChange) {
                RedisNewKeySheet.show(browser: model)
            }
            BarButton(symbol: "trash.square", help: model.readOnlyReason ?? "Delete Keys Matching…", isDisabled: !model.canChange) {
                model.deleteKeysMatching()
            }
        }
    }
}

/// Over the key list: scanning, nothing found (with what to try), or why the keys couldn't be read.
private struct RedisKeyListOverlay: View {
    let model: RedisBrowserModel

    var body: some View {
        if model.keyCount == 0 {
            Group {
                if let error = model.scanError {
                    EmptyStateView(symbol: "exclamationmark.triangle", title: "The keys couldn’t be read", message: error, buttonTitle: "Try Again") {
                        model.refresh()
                    }
                } else if model.session == nil {
                    EmptyStateView(symbol: "bolt.horizontal.circle", title: "Not connected",
                                   message: "The keys show once the connection connects.")
                } else if model.isScanning {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text(model.searchMode == .values ? "Searching…" : "Scanning…").font(.db(12)).foregroundStyle(Theme.textSecondary)
                    }
                } else if model.searchMode == .values {
                    valuesEmpty
                } else {
                    keysEmpty
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.surface)
        }
    }

    @ViewBuilder private var keysEmpty: some View {
        if model.wasExactLookup, let name = model.filter.exactName {
            EmptyStateView(symbol: "key.slash", title: "No key named “\(name.quotedForMessage)”",
                           message: "A name without wildcards is looked up exactly. To find names that start with it, add *.")
        } else if model.filter.isFiltering {
            if let state = model.scanState, !state.isFinished {
                EmptyStateView(symbol: "magnifyingglass", title: "Nothing found yet",
                               message: "\(state.scanned.formatted()) keys were scanned without a match. Scan More looks further.",
                               buttonTitle: "Scan More") { model.scanMore() }
            } else {
                EmptyStateView(symbol: "magnifyingglass", title: "No keys match",
                               message: "The whole database was scanned. Check the pattern’s spelling and case, or use * to match more.")
            }
        } else if model.scanState != nil {
            EmptyStateView(symbol: "tray", title: "No keys in db\(model.database)", message: "This logical database is empty.",
                           buttonTitle: model.canChange ? "New Key…" : nil) { RedisNewKeySheet.show(browser: model) }
        }
    }

    @ViewBuilder private var valuesEmpty: some View {
        if model.searchUnavailableReason != nil {
            EmptyStateView(symbol: "text.magnifyingglass", title: "Search by values", message: model.searchUnavailableReason)
        } else if model.selectedIndex == nil {
            EmptyStateView(symbol: "text.magnifyingglass", title: "Choose an index",
                           message: "Pick a search index above, then type a query and press Return. An empty query finds every key the index holds.")
        } else if model.searchPage != nil {
            EmptyStateView(symbol: "magnifyingglass", title: "No keys match",
                           message: "Nothing in the index matches the query. Check its spelling, or search for * to see every key it holds.")
        }
    }
}

/// Under the key list: how much has been scanned and found, Scan More and Scan to the End (or its progress and Stop),
/// and the list's refresh with its automatic refresh.
private struct RedisKeyListFooter: View {
    let model: RedisBrowserModel
    @State private var showsRefreshOptions = false

    var body: some View {
        HStack(spacing: 6) {
            if model.isScanningToEnd {
                if let fraction = model.scanState?.fractionScanned {
                    ProgressView(value: fraction).frame(width: 70).controlSize(.small)
                } else {
                    ProgressView().controlSize(.small)
                }
            } else if model.isScanning, model.keyCount > 0 {
                ProgressView().controlSize(.small)
            }
            Text(RedisBrowserFooterText.status(model))
                .font(.db(11.5))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(RedisBrowserFooterText.status(model))
            Spacer(minLength: 4)
            if model.isScanningToEnd {
                Button("Stop") { model.stopScanning() }
                    .controlSize(.small)
            } else if model.canScanMore || (model.isScanning && model.keyCount > 0) {
                Button("Scan More") { model.scanMore() }
                    .controlSize(.small)
                    .disabled(!model.canScanMore)
                    .help("Scans the next \(model.viewMode == .tree ? "10,000" : "500") keys. Scanning more of a big database takes time and memory.")
                Button("Scan to the End") { model.scanToEnd() }
                    .controlSize(.small)
                    .disabled(!model.canScanMore)
                    .help("Keeps scanning until every key has been looked at; Stop keeps what was found")
            }
            BarDivider()
            IconButton(symbol: "arrow.clockwise", help: "Refresh the Key List (⌘R)", size: 22, iconSize: 11, isDisabled: model.session == nil) {
                model.refresh()
            }
            Button {
                showsRefreshOptions.toggle()
            } label: {
                Text(model.isAutoRefreshing ? "Every \(RedisBrowserFooterText.seconds(model.refreshInterval))" : "Auto")
                    .font(.db(11))
                    .foregroundStyle(model.isAutoRefreshing ? Theme.accent : Theme.textSecondary)
            }
            .buttonStyle(.plain)
            .help("Refresh the key list automatically")
            .accessibilityLabel("Automatic refresh")
            .popover(isPresented: $showsRefreshOptions, arrowEdge: .top) {
                RedisRefreshOptions(isOn: model.isAutoRefreshing, interval: model.refreshInterval,
                                    title: "Refresh the key list automatically",
                                    note: "Each refresh reads the keys again from the start. It waits while the window is hidden.",
                                    setOn: { model.setAutoRefresh($0) }, setInterval: { model.setRefreshInterval($0) })
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 30)
        .background(Theme.bar)
    }
}

/// The footer's words.
@MainActor
enum RedisBrowserFooterText {
    /// “1,204 of 52,881 keys scanned”, “All 52,881 keys”, “318 found · 10,000 of 52,881 keys scanned”…
    static func status(_ model: RedisBrowserModel) -> String {
        let loaded = model.keyCount
        if model.searchMode == .values {
            guard let page = model.searchPage else { return model.selectedIndex == nil ? "No index chosen" : "" }
            var text = "\(loaded.formatted()) of \(page.total.formatted()) matching keys"
            if page.isCapped, let maximum = page.maxResults { text += " (the server returns at most \(maximum.formatted()))" }
            return text
        }
        guard let state = model.scanState else { return model.isScanning ? "Scanning…" : "" }
        if model.wasExactLookup {
            return loaded == 0 ? "No key has that name" : "Found the key with that name"
        }
        let total = state.total.map { (state.isApproximate ? "~" : "") + $0.formatted() } ?? "an unknown number of"
        if state.isFinished {
            if model.filter.isFiltering { return "\(RedisBrowserText.keys(loaded)) found · all \(state.total?.formatted() ?? "") scanned" }
            return "All \(RedisBrowserText.keys(loaded))"
        }
        let scanned = "\(state.scanned.formatted()) of \(total) keys scanned"
        return model.filter.isFiltering ? "\(loaded.formatted()) found · \(scanned)" : scanned
    }

    /// “5 s”, “2.5 s”, “2 min”.
    static func seconds(_ value: Double) -> String {
        if value >= 60, value.truncatingRemainder(dividingBy: 60) == 0 { return "\(Int(value / 60)) min" }
        return (value.rounded() == value ? String(Int(value)) : String(format: "%.1f", value)) + " s"
    }
}

/// An automatic refresh's switch and how often it runs (1 to 999.9 seconds).
struct RedisRefreshOptions: View {
    let isOn: Bool
    let interval: Double
    let title: String
    let note: String
    let setOn: (Bool) -> Void
    let setInterval: (Double) -> Void
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(title, isOn: Binding(get: { isOn }, set: { setOn($0) }))
            HStack(spacing: 6) {
                Text("Every").font(.db(12))
                TextField("10", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 64)
                    .onSubmit(apply)
                    .accessibilityLabel("Seconds between refreshes")
                Text("seconds (1 to 999.9)").font(.db(12)).foregroundStyle(Theme.textSecondary)
            }
            Text(note).font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 290)
        .onAppear { text = RedisBrowserFooterText.seconds(interval).replacingOccurrences(of: " s", with: "") }
        .onDisappear(perform: apply)
    }

    private func apply() {
        if let value = Double(text.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces)), value > 0 { setInterval(value) }
    }
}

/// Beside the key list: the selected key's details, or what several selected keys (or a folder) can have done to
/// them, or a hint to select a key.
private struct RedisDetailsArea: View {
    let model: RedisBrowserModel
    let app: AppModel

    var body: some View {
        Group {
            if let details = model.details {
                RedisKeyDetailsView(details: details, app: app)
                    .id(details.key)
            } else if model.selectedKeys.count > 1 {
                RedisSeveralKeysPane(model: model)
            } else if let folder = model.selectedFolder {
                RedisFolderPane(model: model, folder: folder)
            } else {
                VStack(spacing: 12) {
                    if model.isListCollapsed {
                        Button("Show the Key List") { model.isListCollapsed = false }
                    }
                    EmptyStateView(symbol: "key.horizontal", title: "No key selected",
                                   message: "Select a key to see its value. Keys can be renamed, given a time to live, duplicated and deleted from the Key menu.")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.surface)
    }
}

/// Several keys selected: what can be done to them all.
private struct RedisSeveralKeysPane: View {
    let model: RedisBrowserModel

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "square.stack.3d.up").font(.system(size: 34, weight: .light)).foregroundStyle(Theme.textTertiary)
            Text("\(model.selectedKeys.count.formatted()) keys selected").font(.db(15, .semibold)).foregroundStyle(Theme.textPrimary)
            HStack {
                Button("Copy Names") { model.copyNames(model.selectedKeys) }
                Button("Delete \(model.selectedKeys.count.formatted()) Keys…") { model.deleteKeys(model.selectedKeys) }
                    .disabled(!model.canChange)
                    .help(model.readOnlyReason ?? "")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A folder selected in the tree: its pattern, its keys, and what can be done to them.
private struct RedisFolderPane: View {
    let model: RedisBrowserModel
    let folder: RedisKeyTree.Folder

    var body: some View {
        let pattern = model.pattern(for: folder.id)
        VStack(spacing: 12) {
            Image(systemName: "folder").font(.system(size: 34, weight: .light)).foregroundStyle(Theme.accent)
            Text(pattern?.text ?? folder.id.description).font(.code(14, .semibold)).foregroundStyle(Theme.textPrimary).textSelection(.enabled)
            Text("\(RedisBrowserText.keys(folder.keyCount)) of those loaded (\(RedisBrowserText.share(folder.fraction))). Scan More finds more.")
                .font(.db(12)).foregroundStyle(Theme.textSecondary)
            HStack {
                Button("Show Only These Keys") { model.filter(on: folder.id) }
                    .disabled(pattern == nil)
                Button("Delete Keys Matching…") {
                    if let pattern {
                        model.deleteKeysMatching(filter: RedisKeyFilter(pattern: pattern, type: model.filter.type), folderKeys: folder.keyCount)
                    }
                }
                .disabled(pattern == nil || !model.canChange)
                .help(model.readOnlyReason ?? "")
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
