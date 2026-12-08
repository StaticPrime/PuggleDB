import AppKit
import PuggleDBKit
import SwiftUI

/// A table's tab: where it is (connection › region › table), the request (Query or Scan, the table or an index, the key
/// condition, the filter, the projection, their names and values, how to read), and below it the items a page at a
/// time, with the query builder docked on the right and the pending changes along the bottom.
struct DynamoDBTableTabView: View {
    let model: DynamoDBTableTabModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            DynamoDBTableHeader(model: model, app: app)
            Divider()
            DynamoDBRequestBar(model: model)
            Divider()
            HSplitView {
                VStack(spacing: 0) {
                    DynamoDBResultToolbar(model: model)
                    Divider()
                    if let notice = model.notice {
                        NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                        Divider()
                    }
                    DynamoDBResultsContent(model: model)
                    if !model.changes.isEmpty {
                        Divider()
                        DynamoDBChangesBar(model: model)
                    }
                }
                .frame(minWidth: 480, maxWidth: .infinity)
                if model.showsBuilder {
                    DynamoDBBuilderPanel(model: model)
                        .frame(minWidth: 340, idealWidth: 410, maxWidth: 540)
                }
            }
        }
        .background(Theme.surface)
    }
}

// MARK: - The header

/// Where the tab is, Run (or Stop), the builder's switch, Save Query… and Query History.
private struct DynamoDBTableHeader: View {
    let model: DynamoDBTableTabModel
    let app: AppModel

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 6) {
            ColorDot(color: Theme.connectionColor(model.connection.profile.color), size: 8)
            Text(model.connection.name).font(.db(12)).foregroundStyle(Theme.textSecondary)
            if model.isReadOnly {
                Image(systemName: "lock.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.textTertiary)
                    .help("This connection is read-only")
                    .accessibilityLabel("read-only")
            }
            Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary)
            Image(systemName: "globe").font(.system(size: 11)).foregroundStyle(Theme.accent)
            Text(model.connection.place).font(.db(12)).foregroundStyle(Theme.textSecondary)
            Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary)
            Image(systemName: "tablecells").font(.system(size: 11)).foregroundStyle(Theme.accent)
            Text(model.table).font(.code(12, .semibold)).foregroundStyle(Theme.textPrimary).textSelection(.enabled)
            if let index = model.request.indexName {
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary)
                Image(systemName: "list.bullet.rectangle").font(.system(size: 11)).foregroundStyle(Theme.accent)
                Text(index).font(.code(12)).foregroundStyle(Theme.textPrimary)
            }
            Spacer()
            if model.isRunning {
                Button {
                    model.stop()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .controlSize(.small)
                .help("Stop (⌘.)")
            } else {
                Button {
                    model.run()
                } label: {
                    Label("Run " + model.request.operation.displayName, systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!model.canRun)
                .help("Run (⌘↩)")
            }
            Toggle(isOn: $model.showsBuilder) {
                Label("Query Builder", systemImage: "rectangle.righthalf.inset.filled")
            }
            .toggleStyle(.button)
            .controlSize(.small)
            .help("Show or Hide the Query Builder (⌘B)")
            IconButton(symbol: "square.and.arrow.down", help: "Save Query… (⌘S)", size: 24, iconSize: 12, isDisabled: model.description == nil) {
                model.save()
            }
            IconButton(symbol: "clock.arrow.circlepath", help: "Query History (⌘Y)", size: 24, iconSize: 12) { model.showsHistory = true }
                .popover(isPresented: $model.showsHistory, arrowEdge: .bottom) {
                    QueryHistoryList(queries: app.queries, kind: .dynamoDBRequest, database: model.queryTarget.database,
                                     collection: model.table, hostWindow: model.hostWindow) { entry in
                        if case .dynamoDBRequest(let request) = entry.body { model.load(request) }
                        model.showsHistory = false
                    }
                }
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(Theme.bar)
    }
}

// MARK: - The request

/// Query or Scan, the table or an index, how to read, then the expressions as text: what runs. Typing in them changes the
/// builder; the builder writes them.
private struct DynamoDBRequestBar: View {
    let model: DynamoDBTableTabModel
    @State private var showsMore = true

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Picker("Operation", selection: Binding(get: { model.request.operation }, set: { model.setOperation($0) })) {
                    Text("Query").tag(DynamoDBSavedRequest.Operation.query)
                    Text("Scan").tag(DynamoDBSavedRequest.Operation.scan)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help("Query reads one partition by its key; Scan reads everything")
                Picker("Read", selection: Binding(get: { model.request.indexName ?? "" }, set: { model.setIndex($0.isEmpty ? nil : $0) })) {
                    Text("Table").tag("")
                    if !model.indexes.isEmpty {
                        Divider()
                        ForEach(model.indexes, id: \.indexName) { index in
                            Text(indexTitle(index)).tag(index.indexName)
                        }
                    }
                }
                .labelsHidden()
                .fixedSize()
                .help("Read the table, or one of its indexes")
                Toggle("Consistent read", isOn: Binding(get: { model.request.consistentRead }, set: { model.setConsistentRead($0) }))
                    .toggleStyle(.checkbox)
                    .disabled(!model.target.allowsConsistentRead)
                    .help(model.target.allowsConsistentRead
                          ? "A strongly consistent read: it sees every write that succeeded before it, for twice the read capacity"
                          : "Global secondary indexes don’t support consistent read.")
                if model.request.operation == .query {
                    Picker("Order", selection: Binding(get: { model.request.scanIndexForward }, set: { model.setDescending(!$0) })) {
                        Text("Ascending").tag(true)
                        Text("Descending").tag(false)
                    }
                    .labelsHidden()
                    .fixedSize()
                    .help("The order of the sort key")
                } else {
                    Picker("Segments", selection: Binding(get: { model.segments }, set: { model.segments = $0 })) {
                        ForEach(DynamoDBTableTabModel.segmentChoices, id: \.self) { count in
                            Text(count == 1 ? "One segment" : "\(count) segments in parallel").tag(count)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .help("A parallel scan reads the table in segments at once: faster, using more read capacity at a time")
                }
                Spacer()
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { showsMore.toggle() }
                } label: {
                    HStack(spacing: 3) {
                        Text("Names and Values").font(.db(11.5))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                            .rotationEffect(.degrees(showsMore ? 0 : -90))
                    }
                    .foregroundStyle(Theme.textSecondary)
                }
                .buttonStyle(.plain)
                .help(showsMore ? "Hide the expressions’ names and values" : "Show the expressions’ names and values")
                IconButton(symbol: "eraser", help: "Clear Query: empties the key condition, the filter and the projection", size: 24, iconSize: 12) {
                    model.clearRequest()
                }
            }
            if model.request.operation == .query {
                row("Key") {
                    field(\.keyConditionExpression, placeholder: "#customerId = :customerId AND begins_with(#orderDate, :orderDate)",
                          label: "Key condition expression")
                }
            }
            row("Filter") {
                field(\.filterExpression, placeholder: "#status = :status", label: "Filter expression")
            }
            row("Projection") {
                field(\.projectionExpression, placeholder: "#customerId, #total, #items[0]", label: "Projection expression")
            }
            if showsMore {
                row("Names") {
                    DynamoDBNamesField(model: model)
                }
                row("Values") {
                    field(\.values, placeholder: "{\":status\": {\"S\": \"shipped\"}}", label: "Expression attribute values")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.bar)
    }

    private func indexTitle(_ index: DynamoDBIndexDescription) -> String {
        let isGlobal = model.description?.globalSecondaryIndexes.contains { $0.indexName == index.indexName } ?? false
        return index.indexName + (isGlobal ? " (global index)" : " (local index)")
    }

    private func row<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(title)
                .font(.db(11.5, .semibold))
                .foregroundStyle(Theme.textSecondary)
                .frame(width: 74, alignment: .trailing)
                .padding(.top, 5)
            content()
        }
    }

    private func field(_ keyPath: WritableKeyPath<DynamoDBSavedRequest, String>, placeholder: String, label: String) -> some View {
        CodeField(text: Binding(get: { model.request[keyPath: keyPath] }, set: { text in
                      guard text != model.request[keyPath: keyPath] else { return }
                      model.request[keyPath: keyPath] = text
                      model.textChanged()
                  }),
                  placeholder: placeholder,
                  accessibilityLabel: label,
                  onSubmit: { model.run() })
            .frame(minHeight: 24)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// `ExpressionAttributeNames` as a JSON object, `{"#status": "status"}`: kept as typed until it reads.
private struct DynamoDBNamesField: View {
    let model: DynamoDBTableTabModel
    @State private var text = ""
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            CodeField(text: $text, placeholder: "{\"#status\": \"status\"}", hasError: problem != nil,
                      accessibilityLabel: "Expression attribute names", onSubmit: { model.run() })
                .frame(minHeight: 24)
                .fixedSize(horizontal: false, vertical: true)
            if let problem {
                Text(problem).font(.db(11)).foregroundStyle(Theme.danger)
            }
        }
        .onAppear { text = Self.text(model.request.names) }
        .onChange(of: model.request.names) { _, names in
            if Self.names(text) != names { text = Self.text(names) }
        }
        .onChange(of: text) { _, newText in
            if let names = Self.names(newText) {
                problem = nil
                if names != model.request.names {
                    model.request.names = names
                    model.textChanged()
                }
            } else {
                problem = "Names are a JSON object of strings: {\"#status\": \"status\"}."
            }
        }
    }

    static func text(_ names: [String: String]) -> String {
        guard !names.isEmpty, let data = try? JSONSerialization.data(withJSONObject: names, options: [.sortedKeys, .withoutEscapingSlashes]) else { return "" }
        return String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\",\"", with: "\", \"").replacingOccurrences(of: "\":\"", with: "\": \"")
    }

    static func names(_ text: String) -> [String: String]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [:] }
        guard let object = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [String: Any] else { return nil }
        var names: [String: String] = [:]
        for (key, value) in object {
            guard let name = value as? String else { return nil }
            names[key] = name
        }
        return names
    }
}

// MARK: - The results' toolbar

/// Refresh, paging, the page size, "Items 1–50", Count Items, the capacity used, the item commands and the view.
private struct DynamoDBResultToolbar: View {
    let model: DynamoDBTableTabModel
    @State private var showsCapacity = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            bar(compact: false)
            bar(compact: true)
        }
        .frame(height: 34)
        .background(Theme.surface)
    }

    private func bar(compact: Bool) -> some View {
        HStack(spacing: 4) {
            IconButton(symbol: "arrow.clockwise", help: "Refresh (⌘R)", size: 24, iconSize: 12, isDisabled: !model.canRun) {
                model.refresh()
            }
            BarDivider().padding(.horizontal, 2)
            IconButton(symbol: "arrow.left.to.line", help: "First Page (⌥⌘[)", size: 24, iconSize: 11, isDisabled: !model.canGoToPrevious) {
                model.firstPage()
            }
            IconButton(symbol: "chevron.left", help: "Previous Page (⌘[)", size: 24, iconSize: 11, isDisabled: !model.canGoToPrevious) {
                model.previousPage()
            }
            IconButton(symbol: "chevron.right", help: "Next Page (⌘])", size: 24, iconSize: 11, isDisabled: !model.canGoToNext) {
                model.nextPage()
            }
            DynamoDBPageSizeMenu(model: model)
            Text(model.itemsReadout)
                .font(.db(12))
                .monospacedDigit()
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
                .fixedSize()
                .padding(.leading, 4)
            countView(compact: compact)
            Spacer(minLength: 8)
            if model.isRunning {
                ProgressView().controlSize(.small)
            }
            if let capacity = model.lastCapacity {
                Button {
                    showsCapacity = true
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "gauge.with.dots.needle.33percent").font(.system(size: 10))
                        Text(compact ? capacity.components(separatedBy: ": ").last ?? capacity : capacity).font(.code(11))
                    }
                    .foregroundStyle(Theme.textTertiary)
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("The capacity the last request used. Click for every request’s.")
                .popover(isPresented: $showsCapacity, arrowEdge: .bottom) {
                    DynamoDBCapacityLog(model: model)
                }
            }
            BarDivider().padding(.horizontal, 2)
            DynamoDBItemButtons(model: model, compact: compact)
            BarDivider().padding(.horizontal, 2)
            Picker("View", selection: Binding(get: { model.view }, set: { model.view = $0 })) {
                ForEach(ResultView.allCases) { view in
                    Image(systemName: view.symbol).tag(view).help("\(view.title) View")
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("Tree View (⌥⌘1), Table View (⌥⌘2) or JSON View (⌥⌘3)")
        }
        .padding(.horizontal, 8)
    }

    @ViewBuilder private func countView(compact: Bool) -> some View {
        switch model.count {
        case nil:
            Button(compact ? "Count" : "Count Items") { model.countItems() }
                .buttonStyle(.link)
                .font(.db(12))
                .fixedSize()
                .disabled(!model.canRun)
                .help("Reads every page with Select COUNT and adds up what matched")
        case .counting(let found, let scanned)?:
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text("\(found) of \(scanned) read").font(.db(12)).monospacedDigit().foregroundStyle(Theme.textSecondary).fixedSize()
                Button("Stop") { model.stop() }.buttonStyle(.link).font(.db(12))
            }
        case .counted(let found, let scanned)?:
            Text(found == scanned ? "\(found) items" : "\(found) of \(scanned) items match")
                .font(.db(12))
                .monospacedDigit()
                .foregroundStyle(Theme.textSecondary)
                .fixedSize()
                .help("Counted with Select COUNT")
        case .failed(let message)?:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.warning)
                .help("Count Items failed: \(message)")
        }
    }
}

/// Items per page: the request's `Limit`, or DynamoDB's own 1 MB pages.
private struct DynamoDBPageSizeMenu: View {
    let model: DynamoDBTableTabModel

    static let sizes = [10, 25, 50, 100, 250, 500, 1000]

    var body: some View {
        Menu {
            ForEach(Self.sizes, id: \.self) { size in
                Button {
                    model.setPageSize(size)
                } label: {
                    if size == model.pageSize { Label("\(size)", systemImage: "checkmark") } else { Text("\(size)") }
                }
            }
            Divider()
            Button {
                model.setPageSize(nil)
            } label: {
                if model.pageSize == nil { Label("No Limit (1 MB pages)", systemImage: "checkmark") } else { Text("No Limit (1 MB pages)") }
            }
        } label: {
            Text(model.pageSize.map(String.init) ?? "1 MB").font(.db(12)).monospacedDigit()
        }
        .menuStyle(.button)
        .controlSize(.small)
        .fixedSize()
        .help("Items read per page (the request’s Limit). A filter keeps fewer.")
    }
}

/// Add, view, edit, duplicate and delete items.
private struct DynamoDBItemButtons: View {
    let model: DynamoDBTableTabModel
    let compact: Bool

    var body: some View {
        let selected = model.selectedRows
        let writable = !model.isReadOnly && model.description != nil
        HStack(spacing: 2) {
            IconButton(symbol: "plus.rectangle", help: "Add Item… (⌘D)", size: 24, iconSize: 12, isDisabled: !writable) {
                model.requestAdd()
            }
            if !compact {
                IconButton(symbol: "doc.text.magnifyingglass", help: "View Item (JSON)", size: 24, iconSize: 12, isDisabled: selected.isEmpty) {
                    model.requestView()
                }
                IconButton(symbol: "plus.square.on.square", help: "Duplicate Item", size: 24, iconSize: 12, isDisabled: selected.count != 1 || !writable) {
                    model.requestDuplicate()
                }
            }
            IconButton(symbol: "square.and.pencil", help: "Edit Item (JSON) (⌘J)", size: 24, iconSize: 12, isDisabled: selected.count != 1) {
                model.requestEdit()
            }
            IconButton(symbol: "trash", help: "Delete Item…", size: 24, iconSize: 12,
                       isDisabled: selected.isEmpty || !writable || selected.allSatisfy { $0.state == .deleted }) {
                model.deleteRows(selected)
            }
        }
    }
}

/// Every request's capacity, newest first.
private struct DynamoDBCapacityLog: View {
    let model: DynamoDBTableTabModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Consumed Capacity").font(.db(12.5, .semibold)).padding(10)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(model.capacityLog.reversed()) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(entry.summary).font(.code(11.5, .medium))
                                Spacer()
                                Text(entry.date, style: .time).font(.db(11)).foregroundStyle(Theme.textTertiary)
                            }
                            ForEach(Array(details(entry).enumerated()), id: \.offset) { _, line in
                                Text(line).font(.code(11)).foregroundStyle(Theme.textSecondary)
                            }
                        }
                    }
                }
                .padding(10)
            }
        }
        .frame(width: 340, height: 280)
    }

    /// "orders: 1.5 (table 0.5, byStatus 1)".
    private func details(_ entry: DynamoDBTableTabModel.CapacityEntry) -> [String] {
        entry.capacity.map { used in
            var parts: [String] = []
            if let table = used.table?.capacityUnits { parts.append("table " + DynamoDBTableTabModel.unitsText(table)) }
            for (name, capacity) in (used.globalSecondaryIndexes.merging(used.localSecondaryIndexes) { first, _ in first }).sorted(by: { $0.key < $1.key }) {
                if let units = capacity.capacityUnits { parts.append(name + " " + DynamoDBTableTabModel.unitsText(units)) }
            }
            let total = used.total.capacityUnits.map(DynamoDBTableTabModel.unitsText) ?? "?"
            return used.tableName + ": " + total + (parts.isEmpty ? "" : " (" + parts.joined(separator: ", ") + ")")
        }
    }
}

// MARK: - The items

/// The items in the chosen view, or what to say instead: reading, failed, an empty page with more to read, or none.
private struct DynamoDBResultsContent: View {
    let model: DynamoDBTableTabModel
    @State private var plainJSON = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            switch model.view {
            case .tree: DynamoDBItemsTreeView(source: model)
            case .table: DynamoDBItemsTableView(source: model)
            case .json:
                DynamoDBItemsJSONView(source: model, plain: plainJSON)
                    .overlay(alignment: .topTrailing) {
                        Picker("JSON", selection: $plainJSON) {
                            Text("DynamoDB JSON").tag(false)
                            Text("Plain JSON").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                        .controlSize(.small)
                        .padding(8)
                        .help("Plain JSON leaves out the types: sets show as lists, numbers as numbers, binary as base64")
                    }
            }
            overlay
        }
    }

    @ViewBuilder private var overlay: some View {
        if let notReady = model.notReady {
            message(symbol: "hourglass", title: "Not Ready Yet", text: notReady, isError: false) {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Button("Try Again") { model.retryNow() }
                        .help("Describe the table now, and read it if it’s ready")
                }
            }
        } else if let error = model.runError {
            message(symbol: "xmark.octagon", title: model.description == nil ? "Couldn’t Open the Table" : "Request Failed", text: error, isError: true) {
                EmptyView()
            }
        } else if model.description == nil || (model.page == nil && model.isRunning) {
            ProgressView(model.description == nil ? "Reading the table…" : "Reading…")
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.surface)
        } else if let page = model.page, model.rows.isEmpty, !model.isRunning {
            if page.hasMore {
                message(symbol: "doc.text.magnifyingglass", title: "No Items on This Page",
                        text: "DynamoDB read \(page.scannedCount == 1 ? "1 item" : "\(page.scannedCount) items") for this page and none matched, "
                            + "but there are more to read.", isError: false) {
                    HStack {
                        Button("Read On") { model.readOnPastEmptyPages() }
                            .help("Reads page after page until items match or the table ends")
                        Button("Next Page") { model.nextPage() }
                    }
                }
            } else {
                let filtered = !model.request.filterExpression.isEmpty || model.request.operation == .query
                message(symbol: "tray", title: "No Items",
                        text: filtered ? "Nothing in \(model.table) matches this request." : "\(model.table) has no items.", isError: false) {
                    if !model.isReadOnly {
                        Button("Add Item…") { model.requestAdd() }
                    }
                }
            }
        }
    }

    private func message<Buttons: View>(symbol: String, title: String, text: String, isError: Bool,
                                        @ViewBuilder buttons: () -> Buttons) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 22)).foregroundStyle(isError ? Theme.danger : Theme.textTertiary)
            Text(title).font(.db(14, .bold)).foregroundStyle(isError ? Theme.danger : Theme.textPrimary)
            Text(text)
                .font(isError ? .code(11.5) : .db(12.5))
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .frame(maxWidth: 480)
            buttons().padding(.top, 4)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.surface)
    }
}

// MARK: - Pending changes

/// The pending changes: how many, how they go (a transaction, or batches), Preview Requests…, Revert and Submit.
private struct DynamoDBChangesBar: View {
    let model: DynamoDBTableTabModel

    var body: some View {
        let problems = model.problems.count
        HStack(spacing: 10) {
            Image(systemName: "pencil.circle.fill").foregroundStyle(Theme.warning)
            Text(model.changes.count == 1 ? "1 pending change" : "\(model.changes.count) pending changes")
                .font(.db(12, .medium))
                .foregroundStyle(Theme.textPrimary)
            if problems > 0 {
                Text(problems == 1 ? "1 can’t be sent" : "\(problems) can’t be sent")
                    .font(.db(12))
                    .foregroundStyle(Theme.danger)
                    .help("Each marked item says why")
            }
            Spacer()
            Picker("Submit as", selection: Binding(get: { model.submitMode }, set: { model.submitMode = $0 })) {
                Text("Transaction").tag(DynamoDBSubmitMode.transaction)
                Text("Batches").tag(DynamoDBSubmitMode.batch)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("A transaction writes every change or none (at most 100). Batches write 25 at a time, without conditions.")
            if model.submitMode == .transaction {
                Toggle("Only if unchanged", isOn: Binding(get: { model.onlyIfUnchanged }, set: { model.onlyIfUnchanged = $0 }))
                    .toggleStyle(.checkbox)
                    .help("Edits and deletes go through only if the attributes still hold what was read")
            }
            Button("Preview Requests…") {
                DynamoDBPreviewSheet.show(title: "Requests Submit Sends", text: model.previewText, over: model.hostWindow)
            }
            .controlSize(.small)
            Button("Revert") { model.revertAll() }
                .controlSize(.small)
                .help("Throw away every pending change")
            Button("Submit") { submit() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!model.canSubmit)
                .help("Write the pending changes (⇧⌘S)")
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(Theme.bar)
    }

    private func submit() {
        let model = model
        Task { await model.submitAsking() }
    }
}
