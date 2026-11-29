import AppKit
import PuggleDBKit
import SwiftUI

/// The index list: each index with its prefixes, field types, documents, records, terms, fields, indexing progress
/// and failures, sortable by any number; double-click (or Return) queries it, and its context menu has Query, Show
/// Info, Browse Keys, Add Fields… and Delete Index…. The selected index's details sit on the right.
struct RedisSearchIndexList: View {
    @Bindable var model: RedisSearchModel
    let app: AppModel
    @State private var sortOrder = [KeyPathComparator(\RedisSearchIndexRow.sortName)]
    /// Which columns show (the header's context menu hides and shows them) and how wide they are.
    @State private var columns = TableColumnCustomization<RedisSearchIndexRow>()

    private var rows: [RedisSearchIndexRow] { model.rows.sorted(using: sortOrder) }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                table
                Divider()
                footer
            }
            .frame(minWidth: 420, maxWidth: .infinity)
            if model.showsListDetails, let name = model.listSelection {
                Divider()
                RedisSearchDetailsPanel(model: model, app: app, index: name)
                    .frame(width: 320)
            }
        }
    }

    private var table: some View {
        Table(rows, selection: $model.listSelection, sortOrder: $sortOrder, columnCustomization: $columns) {
            TableColumn("Index", value: \.sortName) { row in
                HStack(spacing: 5) {
                    if row.failure != nil {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.warning)
                            .help(row.failure ?? "")
                            .accessibilityLabel("Its details couldn’t be read")
                    }
                    Text(row.name.isEmpty ? "(empty name)" : row.name)
                        .font(.code(12, .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(row.failure ?? row.name)
                    if let info = row.info {
                        Text(info.definition.keyType.displayName)
                            .font(.db(9.5, .medium))
                            .foregroundStyle(Theme.textTertiary)
                            .padding(.horizontal, 4)
                            .background(RoundedRectangle(cornerRadius: 3).strokeBorder(Theme.divider))
                    }
                }
            }
            .width(min: 110, ideal: 140)
            .customizationID("index")
            .disabledCustomizationBehavior(.visibility)
            TableColumn("Prefixes") { row in
                Text(row.failure ?? row.prefixes)
                    .font(.db(11.5))
                    .foregroundStyle(row.failure == nil ? Theme.textSecondary : Theme.warning)
                    .lineLimit(1)
                    .help(row.failure ?? row.prefixes)
            }
            .width(min: 60, ideal: 72)
            .customizationID("prefixes")
            TableColumn("Types") { row in
                HStack(spacing: 2) {
                    ForEach(row.info?.fieldTypes ?? [], id: \.self) { RedisFieldTypeBadge(type: $0, compact: true, short: true) }
                }
            }
            .width(min: 80, ideal: 132)
            .customizationID("types")
            TableColumn("Documents", value: \.documents) { row in number(row.info?.documentCount) }
                .width(min: 56, ideal: 68)
                .customizationID("documents")
            TableColumn("Records", value: \.records) { row in number(row.info?.recordCount) }
                .width(min: 50, ideal: 58)
                .customizationID("records")
            TableColumn("Terms", value: \.terms) { row in number(row.info?.termCount) }
                .width(min: 44, ideal: 50)
                .customizationID("terms")
            TableColumn("Fields", value: \.fieldCount) { row in number(row.info.map { Int64($0.fields.count) }) }
                .width(min: 40, ideal: 42)
                .customizationID("fields")
            TableColumn("Indexing", value: \.progress) { row in progress(row.info) }
                .width(min: 64, ideal: 74)
                .customizationID("indexing")
            TableColumn("Failures", value: \.indexingFailures) { row in
                if let failures = row.info?.indexingFailures {
                    Text(failures.formatted())
                        .font(.db(12).monospacedDigit())
                        .foregroundStyle(failures > 0 ? Theme.danger : Theme.textTertiary)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .help(failures > 0 ? "\(failures.formatted()) documents couldn’t be indexed: see the index’s details." : "Every document was indexed.")
                }
            }
            .width(min: 50, ideal: 54)
            .customizationID("failures")
        }
        .contextMenu(forSelectionType: String.self) { names in
            if let name = names.first {
                RedisSearchIndexMenu(model: model, app: app, name: name)
            }
        } primaryAction: { names in
            if let name = names.first { model.show(index: name) }
        }
        .accessibilityLabel("Search indexes")
    }

    private var footer: some View {
        HStack(spacing: 8) {
            let total = model.allNames.count
            let shown = model.rows.count
            Text(shown == total ? (total == 1 ? "1 index" : "\(total) indexes") : "\(shown) of \(total) indexes")
            if model.isListing { ProgressView().controlSize(.mini) }
            if model.indexes.contains(where: \.isIndexing) {
                Text("· indexing…").foregroundStyle(Theme.textTertiary)
            }
            Spacer()
            if model.connection.server.map({ $0.version < RedisVersion(7, 2) }) == true {
                Label("Redis 7.2 or later searches faster and offers more of search’s options.", systemImage: "info.circle")
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
            }
        }
        .font(.db(11.5))
        .foregroundStyle(Theme.textSecondary)
        .padding(.horizontal, 12)
        .frame(height: 28)
        .background(Theme.bar)
    }

    private func number(_ value: Int64?) -> some View {
        Text(value.map { $0.formatted() } ?? "—")
            .font(.db(12).monospacedDigit())
            .foregroundStyle(value == nil ? Theme.textTertiary : Theme.textPrimary)
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    @ViewBuilder private func progress(_ info: RedisIndexInfo?) -> some View {
        if let info {
            if info.isIndexing {
                HStack(spacing: 5) {
                    ProgressView(value: min(max(info.percentIndexed, 0), 1))
                        .frame(width: 44)
                    Text(info.percentIndexed.formatted(.percent.precision(.fractionLength(0))))
                        .font(.db(11).monospacedDigit())
                        .foregroundStyle(Theme.textSecondary)
                }
                .help("Still indexing the keys that existed when it was made.")
                .accessibilityLabel("Indexing, \(Int(info.percentIndexed * 100)) percent")
            } else {
                Label("Done", systemImage: "checkmark.circle.fill")
                    .labelStyle(.titleAndIcon)
                    .font(.db(11.5))
                    .foregroundStyle(Theme.success)
            }
        }
    }
}

/// An index's commands, for its context menu and the details' menu: Query, Show Info, Browse Keys, Add Fields…, Copy
/// Name and Delete Index….
struct RedisSearchIndexMenu: View {
    let model: RedisSearchModel
    let app: AppModel
    let name: String

    var body: some View {
        let info = model.info(named: name)
        Button("Query") { model.show(index: name) }
        Button("Show Info") {
            model.listSelection = name
            if model.page == .query { model.sidePanel = .details } else { model.showsListDetails = true }
        }
        let prefixes = info?.definition.prefixes.filter { !$0.isEmpty } ?? []
        if prefixes.count > 1 {
            Menu("Browse Keys") {
                ForEach(prefixes, id: \.self) { prefix in
                    Button("Keys Starting with “\(prefix)”") { model.browseKeys(of: name, prefix: prefix) }
                }
            }
        } else {
            Button("Browse Keys") { model.browseKeys(of: name) }
                .disabled(info == nil)
        }
        Divider()
        Button("Add Fields…") {
            if let info { RedisSearchWizard.show(.addFields(info), for: model, app: app) }
        }
        .disabled(info == nil || !model.canChange)
        Button("Copy Name") { RedisSearchStyle.copy(name) }
        if let info {
            Button("Copy FT.CREATE") { RedisSearchStyle.copy(info.definition.command.description) }
        }
        Divider()
        Button("Delete Index…", role: .destructive) {
            Task { await model.deleteIndex(name, app: app) }
        }
        .disabled(!model.canChange)
    }
}
