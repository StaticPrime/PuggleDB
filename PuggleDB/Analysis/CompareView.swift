import AppKit
import PuggleDBKit
import SwiftUI

/// The Compare tab: the two collections and how they're compared along the top, then the differences: a list, and
/// the selected one side by side with the buttons that bring the two in line.
struct CompareView: View {
    @Bindable var model: CompareModel
    let connection: OpenConnection

    var body: some View {
        VStack(spacing: 0) {
            ToolHeader(connection: connection, tool: "Compare") {
                if model.isRunning {
                    BarButton(title: "Stop", symbol: "stop.fill", help: "Stop comparing") { model.stop() }
                } else {
                    BarButton(title: "Compare", symbol: "play.fill", help: "Compare the two collections", isProminent: true, isDisabled: !model.canRun) { model.run() }
                }
                BarButton(symbol: "square.and.arrow.up", help: "Export the differences as CSV", isDisabled: model.result == nil) { model.exportCSV() }
                BarButton(symbol: "checklist", help: "Save this comparison as a task", isDisabled: model.source == nil || model.target == nil) {
                    model.saveAsTask()
                }
            }
            Divider()
            setup
            Divider()
            if let problem = model.problem {
                NoticeBar(text: problem) { model.problem = nil }
                Divider()
            }
            if let result = model.result {
                summary(result)
                Divider()
                HSplitView {
                    DifferenceList(model: model)
                        .frame(minWidth: 240, idealWidth: 300, maxWidth: 440)
                    DifferenceDetail(model: model)
                        .frame(minWidth: 420, maxWidth: .infinity)
                }
            } else if model.isRunning {
                VStack(spacing: 10) {
                    if let fraction = model.progress.fraction { ProgressView(value: fraction).frame(width: 260) } else { ProgressView() }
                    Text("\(model.progress.documents.formatted()) documents compared").font(.db(12)).foregroundStyle(Theme.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                EmptyStateView(symbol: "arrow.left.arrow.right", title: "Compare Two Collections",
                               message: "Choose the source and the target (or drag collections onto them from the connection tree), then Compare.")
            }
        }
        .background(Theme.surface)
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                SideBox(model: model, title: "Source", side: $model.source)
                IconButton(symbol: "arrow.left.arrow.right", help: "Swap the source and the target", size: 26) { model.swapSides() }
                SideBox(model: model, title: "Target", side: $model.target)
            }
            HStack(spacing: 10) {
                Text("Match on").foregroundStyle(Theme.textSecondary)
                TextField("_id", text: $model.matchFieldsText).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 140)
                Text("Ignore").foregroundStyle(Theme.textSecondary)
                TextField("Fields, separated by commas", text: $model.ignoredFieldsText).textFieldStyle(.roundedBorder).font(.code(12)).frame(width: 200)
                Text("Query").foregroundStyle(Theme.textSecondary)
                TextField("{ }", text: $model.filterText).textFieldStyle(.roundedBorder).font(.code(12))
                Toggle("Numbers of any type are equal", isOn: $model.numbersAsEqual).toggleStyle(.checkbox)
                    .help("Int32 1, Int64 1, 1.0 and Decimal128 1 count as the same")
            }
            .font(.db(12))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.bar)
    }

    private func summary(_ result: CompareResult) -> some View {
        HStack(spacing: 14) {
            stat("\(result.sourceCount.formatted())", "in the source")
            stat("\(result.targetCount.formatted())", "in the target")
            stat("\(result.identical.formatted())", "identical", Theme.success)
            stat("\(result.different.formatted())", "different", Theme.warning)
            stat("\(result.onlyInSource.formatted())", "only in the source", Theme.accentText)
            stat("\(result.onlyInTarget.formatted())", "only in the target", Theme.danger)
            if result.multipleMatchCount > 0 {
                stat("\(result.multipleMatchCount.formatted())", "keys matched more than once (not compared)", Theme.warning)
                    .help(result.multipleMatches.prefix(10).map { ShellSyntax.format(.document($0.key)) }.joined(separator: "\n"))
            }
            Spacer()
            Picker("Show", selection: $model.shown) {
                ForEach(CompareModel.Filter.allCases) { filter in Text(filter.rawValue).tag(filter) }
            }
            .labelsHidden()
            .fixedSize()
        }
        .font(.db(12))
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private func stat(_ value: String, _ label: String, _ color: Color = Theme.textPrimary) -> some View {
        HStack(spacing: 4) {
            Text(value).font(.db(13, .semibold)).foregroundStyle(color).monospacedDigit()
            Text(label).foregroundStyle(Theme.textSecondary)
        }
    }
}

/// One side's collection: chosen from menus, or dropped from the connection tree.
private struct SideBox: View {
    let model: CompareModel
    let title: String
    @Binding var side: CompareModel.Side?
    @State private var isTargeted = false
    @State private var choosing = false

    var body: some View {
        HStack(spacing: 6) {
            Text(title).font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
            Text(model.describe(side)).font(.db(12, .medium)).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            Button("Choose…") { choosing = true }
                .controlSize(.small)
                .popover(isPresented: $choosing, arrowEdge: .bottom) {
                    CollectionChooser(app: model.app, side: $side) { choosing = false }
                }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 8).strokeBorder(isTargeted ? Theme.accent : Theme.divider, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])))
        .background(RoundedRectangle(cornerRadius: 8).fill(isTargeted ? Theme.dropTarget : Theme.surface))
        .onDrop(of: [CollectionClipboard.type.rawValue], isTargeted: $isTargeted) { providers in
            guard let provider = providers.first else { return false }
            provider.loadDataRepresentation(forTypeIdentifier: CollectionClipboard.type.rawValue) { data, _ in
                guard let data, let clipboard = try? JSONDecoder().decode(CollectionClipboard.self, from: data),
                      let namespace = clipboard.namespaces.first else { return }
                DispatchQueue.main.async { side = CompareModel.Side(connectionID: clipboard.connectionID, namespace: namespace) }
            }
            return true
        }
    }
}

/// Picks a connected connection, one of its databases and a collection.
struct CollectionChooser: View {
    let app: AppModel
    @Binding var side: CompareModel.Side?
    let done: () -> Void
    @State private var connectionID: ConnectionProfile.ID?
    /// The database chosen, by its name's scalars: of two names that differ only in how an accent is written, each is a
    /// choice, and choosing the other lists its collections.
    @State private var database = ScalarName("")
    @State private var collection = ""

    /// A chooser that starts at `side` and sets it when Choose is clicked; `done` closes it.
    init(app: AppModel, side: Binding<CompareModel.Side?>, done: @escaping () -> Void) {
        self.app = app
        _side = side
        self.done = done
    }

    private var connection: OpenConnection? { connectionID.flatMap { app.openConnection($0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Connection", selection: $connectionID) {
                ForEach(app.mongoConnections.filter { $0.session != nil }) { connection in
                    Text(connection.name).tag(Optional(connection.id))
                }
            }
            Picker("Database", selection: $database) {
                ForEach((connection?.databases ?? []).map(\.name), id: \.scalarName) { name in Text(name).tag(name.scalarName) }
            }
            .onChange(of: database) { _, name in
                if let node = connection?.database(name.text), node.collections == nil { Task { await node.loadCollections() } }
            }
            Picker("Collection", selection: $collection) {
                ForEach((connection?.database(database.text)?.collections ?? []).filter { !$0.isSystem && $0.kind != .view }.map(\.name), id: \.self) { name in
                    Text(name).tag(name)
                }
            }
            HStack {
                Spacer()
                Button("Cancel", action: done)
                Button("Choose") {
                    if let connectionID, !database.text.isEmpty, !collection.isEmpty {
                        side = CompareModel.Side(connectionID: connectionID, namespace: CollectionNamespace(database: database.text, collection: collection))
                    }
                    done()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(connectionID == nil || collection.isEmpty)
            }
        }
        .padding(14)
        .frame(width: 340)
        .onAppear {
            connectionID = side?.connectionID ?? app.mongoConnections.first { $0.session != nil }?.id
            database = ScalarName(side?.namespace.database ?? "")
            collection = side?.namespace.collection ?? ""
        }
    }
}

private struct DifferenceList: View {
    @Bindable var model: CompareModel

    var body: some View {
        List(model.differences, selection: $model.selection) { difference in
            HStack(spacing: 6) {
                Circle().fill(Self.color(difference.kind)).frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 1) {
                    Text(Self.keyText(difference.key)).font(.code(11.5)).lineLimit(1)
                    Text(Self.kindText(difference)).font(.db(10.5)).foregroundStyle(Theme.textSecondary)
                }
            }
            .tag(difference.key)
        }
        .listStyle(.inset)
    }

    static func keyText(_ key: BSONDocument) -> String {
        key.count == 1 ? (CopyText.rawValue(key[0].value) ?? ShellSyntax.format(key[0].value)) : ShellSyntax.format(.document(key))
    }

    static func kindText(_ difference: DocumentDifference) -> String {
        switch difference.kind {
        case .different: "\(difference.fields.count) \(difference.fields.count == 1 ? "field differs" : "fields differ")"
        case .onlyInSource: "Only in the source"
        case .onlyInTarget: "Only in the target"
        }
    }

    static func color(_ kind: DocumentDifference.Kind) -> Color {
        switch kind {
        case .different: Theme.warning
        case .onlyInSource: Theme.accent
        case .onlyInTarget: Theme.danger
        }
    }
}

private struct DifferenceDetail: View {
    let model: CompareModel

    var body: some View {
        if let difference = model.selected {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text(DifferenceList.keyText(difference.key)).font(.code(12.5, .semibold)).lineLimit(1)
                        .truncationMode(.middle)
                        .help(DifferenceList.keyText(difference.key))
                        .layoutPriority(-1)
                    Spacer(minLength: 0)
                    if model.isSyncing { ProgressView().controlSize(.small) }
                    let readOnlyTarget = model.connection(model.target)?.isReadOnly == true
                    let readOnlySource = model.connection(model.source)?.isReadOnly == true
                    if difference.source != nil {
                        Button("Copy →") { model.copy(difference, .toTarget) }
                            .help(difference.target == nil ? "Copy this document to the target" : "Copy this document to the target, replacing it there")
                            .disabled(readOnlyTarget)
                            .fixedSize()
                    }
                    if difference.target != nil {
                        Button("← Copy") { model.copy(difference, .toSource) }
                            .help(difference.source == nil ? "Copy this document to the source" : "Copy this document to the source, replacing it there")
                            .disabled(readOnlySource)
                            .fixedSize()
                    }
                    Menu("Delete") {
                        if difference.source != nil { Button("Delete from the Source…") { model.delete(difference, from: .toSource) }.disabled(readOnlySource) }
                        if difference.target != nil { Button("Delete from the Target…") { model.delete(difference, from: .toTarget) }.disabled(readOnlyTarget) }
                    }
                    .fixedSize()
                }
                .font(.db(12))
                .padding(10)
                Divider()
                if difference.kind == .different {
                    Table(difference.fields) {
                        TableColumn("Field") { field in Text(field.path).font(.code(11.5)) }
                            .width(min: 100, ideal: 160)
                        TableColumn("Source") { field in Self.value(field.source) }
                        TableColumn("Target") { field in Self.value(field.target) }
                        TableColumn("") { field in
                            HStack(spacing: 2) {
                                IconButton(symbol: "arrow.right", help: "Copy this field to the target", size: 20) { model.copy(field, of: difference, .toTarget) }
                                IconButton(symbol: "arrow.left", help: "Copy this field to the source", size: 20) { model.copy(field, of: difference, .toSource) }
                            }
                        }
                        .width(50)
                    }
                    .frame(minHeight: 120, idealHeight: 180)
                    Divider()
                }
                HSplitView {
                    pane("Source", difference.source)
                    pane("Target", difference.target)
                }
            }
        } else {
            EmptyStateView(symbol: "checkmark.circle", title: model.result?.differences.isEmpty == true ? "No Differences" : "Select a Difference",
                           message: model.result?.differences.isEmpty == true ? "Every document matched is the same on both sides." : nil)
        }
    }

    @ViewBuilder private static func value(_ value: BSONValue?) -> some View {
        if let value {
            Text(ShellSyntax.format(value)).font(.code(11.5)).foregroundStyle(Theme.valueColor(value.type)).lineLimit(2)
        } else {
            Text("missing").font(.db(11)).italic().foregroundStyle(Theme.textTertiary)
        }
    }

    private func pane(_ title: String, _ document: BSONDocument?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary).padding(8)
            Divider()
            if let document {
                CodeEditor(text: .constant(ShellSyntax.formatPretty(document)), isEditable: false, wraps: false)
            } else {
                EmptyStateView(symbol: "minus.circle", title: "Not Here", message: "No document with this key.")
            }
        }
        .frame(minWidth: 200)
    }
}
