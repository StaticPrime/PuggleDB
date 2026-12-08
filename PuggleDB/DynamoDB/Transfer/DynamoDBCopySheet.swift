import AppKit
import PuggleDBKit
import SwiftUI

/// Tables copied with Table ▸ Copy Table, to paste into a DynamoDB connection (Paste Tables…): the connection they're
/// on and their names. Other apps see the names as text.
nonisolated struct DynamoDBTableClipboard: Codable, Equatable {
    static let type = NSPasteboard.PasteboardType("com.pugglesoft.puggledb.dynamodb-tables")

    var connectionID: ConnectionProfile.ID
    var connectionName: String
    var tables: [String]

    /// "“orders”", "3 tables".
    var summary: String {
        tables.count == 1 ? "“\(tables[0])”" : "\(tables.count.formatted()) tables"
    }

    @MainActor
    func write(to pasteboard: NSPasteboard = .general) {
        let item = NSPasteboardItem()
        if let data = try? JSONEncoder().encode(self) { item.setData(data, forType: Self.type) }
        item.setString(tables.joined(separator: "\n"), forType: .string)
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
    }

    @MainActor
    static func read(from pasteboard: NSPasteboard = .general) -> DynamoDBTableClipboard? {
        guard let data = pasteboard.data(forType: type) else { return nil }
        return try? JSONDecoder().decode(DynamoDBTableClipboard.self, from: data)
    }
}

/// Copy Table To…, Paste Tables… and Duplicate Table… (Table menu, in a DynamoDB window): tables copied to another
/// connection, another region of the same one, or other tables of the same one, each under the name chosen. A target
/// table that isn't there is made first like the source (its keys, indexes, billing or on demand, stream and class),
/// and the copy waits until it and its indexes are ACTIVE; one that's there must have the same keys, and is copied into only when asked if it
/// already has items. Items go with Scan and BatchWriteItem, what DynamoDB doesn't get to sent again after a growing
/// wait, keeping to a share of provisioned capacity. The copy runs in Operations, a part for each table, and can be
/// saved as a task.
@MainActor
enum DynamoDBCopySheet {
    /// The sheet opened last, while it's there: for the self-test.
    static weak var shown: DynamoDBCopyState?

    /// Opens the sheet for `tables` of `source`, to `target` (the source itself when nil), each under its own name, or
    /// under `names` given.
    @discardableResult
    static func show(source: DynamoDBOpenConnection, tables: [String], target: ConnectionProfile.ID? = nil, names: [String: String] = [:],
                     title: String = "Copy Tables", over window: NSWindow?) -> DynamoDBCopyState? {
        guard source.session != nil, let app = source.workspace?.app, !tables.isEmpty else { return nil }
        let closer = SheetCloser()
        let state = DynamoDBCopyState(source: source, tables: tables, target: target ?? source.id, names: names, title: title, app: app, closer: closer)
        DynamoDBSheets.show(DynamoDBCopyView(state: state), title: title, size: NSSize(width: 640, height: 600), closer: closer, over: window)
        shown = state
        return state
    }

    /// Duplicate Table…: one table to a new table of the same connection, "orders-copy" to begin with.
    @discardableResult
    static func duplicate(_ table: String, in connection: DynamoDBOpenConnection, over window: NSWindow?) -> DynamoDBCopyState? {
        let taken = Set(connection.tables ?? [])
        var name = table + "-copy"
        var number = 2
        while taken.contains(name) {
            name = table + "-copy-\(number)"
            number += 1
        }
        return show(source: connection, tables: [table], names: [table: name], title: "Duplicate Table", over: window)
    }
}

@MainActor
@Observable
final class DynamoDBCopyState {
    let app: AppModel
    let closer: SheetCloser
    let title: String
    let source: DynamoDBOpenConnection
    let tables: [String]
    /// Every DynamoDB connection in the library, any of which can be the target.
    let connections: [DynamoDBConnectionChoice]
    var targetID: ConnectionProfile.ID {
        didSet { if oldValue != targetID { targetRegion = "" } }
    }
    /// Another region of the target connection; empty for its own.
    var targetRegion = ""
    /// Each table's name in the target.
    var names: [String: String]
    var createsMissingTables = true
    /// New tables are on-demand rather than the source's billing.
    var makesOnDemand = false
    var copiesIntoTablesWithItems = false
    var capacityShare = 0.5
    private(set) var problem: String?

    init(source: DynamoDBOpenConnection, tables: [String], target: ConnectionProfile.ID, names: [String: String], title: String, app: AppModel,
         closer: SheetCloser) {
        self.source = source
        self.tables = tables
        self.title = title
        self.app = app
        self.closer = closer
        connections = DynamoDBConnectionChoice.all(in: app)
        targetID = target
        var named: [String: String] = [:]
        for table in tables { named[table] = names[table] ?? table }
        self.names = named
    }

    var target: DynamoDBConnectionChoice? { connections.first { $0.id == targetID } }

    /// The tables to copy and their names in the target.
    var copyTables: [DynamoDBCopyJob.Table] {
        tables.map { DynamoDBCopyJob.Table(source: $0, target: (names[$0] ?? $0).trimmingCharacters(in: .whitespaces)) }
    }

    /// The region copied into, when it isn't the target's own.
    var region: String? {
        let typed = targetRegion.trimmingCharacters(in: .whitespaces)
        return typed.isEmpty || typed == target?.region ? nil : typed
    }

    var regions: [AWSRegion] { AWSRegion.commercial }

    var summary: String {
        let what = tables.count == 1 ? tables[0] : "\(tables.count) tables"
        let into = target.map { $0.id == source.id && region == nil ? "" : " into " + $0.name + (region.map { " (\($0))" } ?? "") } ?? ""
        return "Copy \(what) from \(source.name)\(into)"
    }

    var job: DynamoDBCopyJob {
        DynamoDBCopyJob(tables: copyTables, targetRegion: region, createsMissingTables: createsMissingTables,
                        newTableBillingMode: makesOnDemand ? "PAY_PER_REQUEST" : nil, copiesIntoTablesWithItems: copiesIntoTablesWithItems,
                        capacityShare: capacityShare)
    }

    func check() -> Bool {
        problem = nil
        guard let target else {
            problem = "Choose the connection to copy into."
            return false
        }
        if source.session == nil {
            problem = "“\(source.name)” isn’t connected."
        } else if target.isReadOnly {
            problem = "“\(target.name)” is read-only: PuggleDB never writes to it."
        } else if let empty = copyTables.first(where: { $0.target.isEmpty }) {
            problem = "Name the table “\(empty.source)” is copied into."
        } else if let invalid = copyTables.lazy.compactMap({ Self.nameProblem($0.target) }).first {
            problem = invalid
        } else if target.id == source.id, region == nil, let same = copyTables.first(where: { $0.source == $0.target }) {
            problem = "“\(same.source)” can’t be copied into itself: give the copy another name, or choose another connection or region."
        } else if Set(copyTables.map(\.target)).count < copyTables.count {
            problem = "Two tables are copied into the same table."
        }
        return problem == nil
    }

    /// Why a table name isn't one DynamoDB takes: 3 to 255 letters, digits, "_", "-" and ".".
    static func nameProblem(_ name: String) -> String? {
        guard (3...255).contains(name.count) else { return "A table’s name is 3 to 255 characters: “\(name)” isn’t." }
        guard name.allSatisfy({ ($0.isASCII && ($0.isLetter || $0.isNumber)) || "_-.".contains($0) }) else {
            return "A table’s name has only letters, digits, “_”, “-” and “.”: “\(name)” doesn’t."
        }
        return nil
    }

    /// Starts the copy in Operations and closes the sheet. Nil when it can't run as chosen.
    @discardableResult
    func start() -> OperationsModel.Operation? {
        guard check(), let sourceSession = source.session else { return nil }
        let job = job
        let targetID = targetID
        let lender = SessionLender(app: app)
        let title = summary
        let app = app
        let operation = app.operations.start(title, detail: target.map { "into \($0.title)" }, symbol: "doc.on.doc", connections: [source.id, targetID],
                                             unit: .dynamoDBItems, partsTitle: "Tables") { stop, progress in
            let targetSession = targetID == sourceSession.profile.id ? sourceSession : try await lender.dynamoDBSession(for: targetID)
            do {
                let report = try await job.run(from: sourceSession, to: targetSession, stop: stop, progress: progress)
                await lender.closeOpened()
                return report
            } catch {
                await lender.closeOpened()
                throw error
            }
        } finished: { report in
            DynamoDBTransferResults.refreshTables(of: targetID, app: app)
            DynamoDBTransferResults.show(report, title: title, partsTitle: "Tables")
        }
        closer.close()
        return operation
    }

    /// The task the copy would be.
    var task: DynamoDBCopyTask {
        var renamed: [String: String] = [:]
        for table in copyTables where table.target != table.source { renamed[table.source] = table.target }
        return DynamoDBCopyTask(sourceConnectionID: source.id, targetConnectionID: targetID, tableNames: tables, targetNames: renamed, targetRegion: region,
                                createsMissingTables: createsMissingTables, newTableBillingMode: makesOnDemand ? "PAY_PER_REQUEST" : nil,
                                copiesIntoTablesWithItems: copiesIntoTablesWithItems, capacityShare: capacityShare)
    }

    /// Saves the copy as a task; `taskName` saves it without asking for a name.
    func saveAsTask(named taskName: String? = nil) {
        guard check() else { return }
        let parent = closer.window?.sheetParent
        closer.close()
        if let taskName {
            app.tasks.save(TaskDefinition(name: taskName, job: .dynamoDBCopy(task)))
        } else {
            app.tasks.saveNew(.dynamoDBCopy(task), suggestedName: summary, over: parent)
        }
    }
}

private struct DynamoDBCopyView: View {
    @Bindable var state: DynamoDBCopyState

    var body: some View {
        VStack(spacing: 0) {
            DynamoDBSheetHeader(title: state.title, subtitle: "from \(state.source.name) · \(state.source.place)", color: state.source.color)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    targetSection
                    tablesSection
                    optionsSection
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                DynamoDBSheetProblem(text: state.problem)
                Spacer()
                Button("Save as Task…") { state.saveAsTask() }.help("Save this copy to run again from Tasks, now or on a schedule")
                Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                Button("Copy") { state.start() }.keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(minWidth: 560, minHeight: 480)
    }

    private var targetSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Into")
            Picker("Connection", selection: $state.targetID) {
                ForEach(state.connections) { choice in Text(choice.title).tag(choice.id) }
            }
            .fixedSize()
            if state.target?.reachesRegions == true {
                HStack(spacing: 6) {
                    Picker("Region", selection: $state.targetRegion) {
                        Text("Its own region (\(state.target?.region ?? ""))").tag("")
                        ForEach(state.regions.filter { $0.code != state.target?.region }) { region in Text(region.title).tag(region.code) }
                    }
                    .fixedSize()
                }
                DynamoDBSheetNote("Another region copies into that region’s tables, signed in with the same connection.")
            }
            if state.target?.isOpen == false {
                DynamoDBSheetNote("“\(state.target?.name ?? "")” isn’t open: it’s connected for the copy, and disconnected after.")
            }
        }
        .font(.db(12))
    }

    private var tablesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle(state.tables.count == 1 ? "Table" : "Tables")
            ForEach(state.tables, id: \.self) { table in
                HStack(spacing: 8) {
                    Text(table).font(.code(12)).lineLimit(1).frame(width: 170, alignment: .leading)
                    Image(systemName: "arrow.right").font(.system(size: 10)).foregroundStyle(Theme.textTertiary).accessibilityHidden(true)
                    TextField(table, text: Binding(get: { state.names[table] ?? table }, set: { state.names[table] = $0 }))
                        .textFieldStyle(.roundedBorder)
                        .font(.code(12))
                        .accessibilityLabel("Name of \(table) in the target")
                }
            }
        }
        .font(.db(12))
    }

    private var optionsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Options")
            Toggle("Make a table that isn’t there, with the source’s keys and indexes", isOn: $state.createsMissingTables)
            Toggle("Make new tables on-demand rather than with the source’s capacity", isOn: $state.makesOnDemand)
                .disabled(!state.createsMissingTables)
                .padding(.leading, 20)
            Toggle("Copy into a table that already has items, replacing those with the same keys", isOn: $state.copiesIntoTablesWithItems)
            HStack(spacing: 6) {
                Text("Capacity to use on a provisioned table:").foregroundStyle(Theme.textSecondary)
                DynamoDBCapacitySharePicker(share: $state.capacityShare)
            }
            DynamoDBSheetNote("A table that’s there must have the same keys. A new table is made like the source, with its keys, indexes, "
                + "capacity, stream and table class; time to live, tags, auto scaling and policies stay to be set, and deletion protection "
                + "starts off. The copy runs in the background, a table at a time.")
        }
        .toggleStyle(.checkbox)
        .font(.db(12))
    }
}
