import AppKit
import PuggleDBKit
import SwiftUI

/// Copy Keys To… (File, in a Redis window): keys of a database (every one, those a pattern and types take, or the keys
/// selected in the Browser) copied into another database of the same connection, or of any Redis connection in the
/// library. A connection that isn't open is connected for the copy alone, with its saved settings and the keychain's
/// secrets, and closed afterwards. Keys already there are replaced, skipped or stopped at; names can lose or gain a
/// prefix; times to live can be kept. The copy runs in Operations; its report says how the keys went (with COPY, whole
/// with DUMP and RESTORE, or by type when the target refused the payload). It can be saved as a task. Several databases
/// selected in the explorer are copied together, each into the database of the same number on the target.
@MainActor
enum RedisCopyKeysSheet {
    /// Opens the sheet on a database of `source`, starting from a filter (the Browser's pattern and types) or from keys
    /// chosen one by one; with `databases` (several selected in the explorer), on each of them.
    @discardableResult
    static func show(source: RedisOpenConnection, database: Int, databases: [Int] = [], filter: RedisTransferFilter? = nil, keys: [RedisKey] = [],
                     over window: NSWindow?) -> RedisCopyKeysState? {
        guard source.session != nil, let app = source.workspace?.app else { return nil }
        let closer = SheetCloser()
        let state = RedisCopyKeysState(source: source, database: database, databases: databases, choice: RedisKeysChoice(filter: filter, selectedKeys: keys),
                                       app: app, closer: closer)
        let host = NSHostingController(rootView: RedisCopyKeysView(state: state))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "Copy Keys"
        sheet.styleMask = [.titled, .closable, .resizable]
        sheet.setContentSize(NSSize(width: 600, height: 780))
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
        return state
    }
}

@MainActor
@Observable
final class RedisCopyKeysState {
    let app: AppModel
    let closer: SheetCloser
    let source: RedisOpenConnection
    var sourceDatabase: Int
    /// The databases copied together when several are selected in the explorer, each into the database of the same
    /// number on the target; empty for one.
    let sourceDatabases: [Int]
    let choice: RedisKeysChoice
    /// Every Redis connection in the library, open or not.
    let targets: [RedisConnectionChoice]
    private(set) var targetID: ConnectionProfile.ID
    var targetDatabase: Int
    var existing: RedisTransferExistingKeys = .replace
    var keepsTTLs = true
    var removing = ""
    var adding = ""
    private(set) var problem: String?

    init(source: RedisOpenConnection, database: Int, databases: [Int] = [], choice: RedisKeysChoice, app: AppModel, closer: SheetCloser) {
        self.source = source
        sourceDatabase = database
        sourceDatabases = databases.count > 1 ? databases : []
        self.choice = choice
        self.app = app
        self.closer = closer
        targets = RedisConnectionChoice.all(in: app)
        targetID = source.id
        // Another database of the same server, to begin with.
        targetDatabase = database == 0 && source.databaseCount > 1 ? 1 : 0
    }

    var target: RedisConnectionChoice? { targets.first { $0.id == targetID } }

    /// Whether several databases are copied together.
    var isSeveral: Bool { sourceDatabases.count > 1 }

    /// The source databases in words: “db0”, or “db1, db2 and db5”.
    var databasesText: String { isSeveral ? SeveralRows.list(sourceDatabases.map { "db\($0)" }) : "db\(sourceDatabase)" }

    /// How many keys the source databases hold, when the keyspace says.
    var sourceKeys: Int? {
        guard isSeveral else { return source.keys(in: sourceDatabase) }
        let counts = sourceDatabases.compactMap { source.keys(in: $0) }
        return counts.count == sourceDatabases.count ? counts.reduce(0, +) : nil
    }

    /// The target when it's open in a window.
    var openTarget: RedisOpenConnection? { app.openRedisConnection(targetID) }

    var isSameConnection: Bool { targetID == source.id }

    var rename: RedisTransferKeyRename { RedisTransferBytes.rename(removing: removing, adding: adding) }

    var job: RedisCopyJob {
        RedisCopyJob(filter: choice.filter(database: sourceDatabase), targetDatabase: targetDatabase, rename: rename, existing: existing, keepsTTLs: keepsTTLs)
    }

    /// Each copy that runs, with its source database: the one, or with several databases each into the database of
    /// the same number.
    var jobs: [(database: Int, job: RedisCopyJob)] {
        guard isSeveral else { return [(sourceDatabase, job)] }
        return sourceDatabases.map { database in
            (database, RedisCopyJob(filter: choice.filter(database: database), targetDatabase: database, rename: rename, existing: existing, keepsTTLs: keepsTTLs))
        }
    }

    func chooseTarget(_ id: ConnectionProfile.ID) {
        guard let chosen = targets.first(where: { $0.id == id }), !chosen.isReadOnly, id != targetID else { return }
        targetID = id
        targetDatabase = id == source.id ? (sourceDatabase == 0 ? 1 : 0) : chosen.database
    }

    /// Why the copy can't run as set up, or nil.
    var setupProblem: String? {
        guard let target else { return "Choose the connection to copy to." }
        if target.isReadOnly { return "“\(target.name)” is read-only: PuggleDB never writes to a read-only connection." }
        if source.session == nil { return "“\(source.name)” isn’t connected." }
        if isSeveral {
            if isSameConnection, rename.keepsNames {
                return "Each database goes into the database of the same number, so the keys would be copied onto themselves. Choose another connection, or put a prefix on their names."
            }
            if let open = openTarget, open.isCluster { return "A cluster has only database 0." }
            return nil
        }
        if isSameConnection, sourceDatabase == targetDatabase, rename.keepsNames {
            return "The keys would be copied onto themselves. Choose another database, or put a prefix on their names."
        }
        if let open = openTarget, open.isCluster, targetDatabase != 0 { return "A cluster has only database 0." }
        if choice.scope == .selected, choice.selectedKeys.isEmpty { return "Choose the keys to copy." }
        return nil
    }

    /// What's asked before the copy runs, or nil: a production target asks every time, by typing its name; any other
    /// asks when keys already there are replaced.
    var question: RedisTransferQuestion? {
        guard let target, target.isProduction || existing == .replace else { return nil }
        let place = isSeveral ? "the database of the same number" : "db\(targetDatabase)"
        var message = switch existing {
        case .replace: "Keys already in \(place) with the same names are replaced."
        case .skip: "Keys already in \(place) with the same names are left as they are."
        case .stop: "The copy stops at the first key that’s already in \(place)."
        }
        if isSeveral { message = "Each database’s keys go into the database with its number. " + message }
        let title = isSeveral ? "Copy \(choice.summary) in \(databasesText) into \(target.name)?" : "Copy \(choice.summary) into \(target.name) · db\(targetDatabase)?"
        return RedisTransferQuestion(title: title, message: message, action: "Copy", typesName: target.isProduction, connectionName: target.name)
    }

    /// The operation's title: “Copy keys matching user:* to Pug Cache db1”.
    var title: String { title(into: targetDatabase) }

    private func title(into database: Int) -> String {
        "Copy \(choice.summary) to \(target?.name ?? "another connection") db\(database)"
    }

    // MARK: Copying

    func copy() {
        if let setupProblem {
            problem = setupProblem
            return
        }
        guard let question else {
            start()
            return
        }
        Task {
            guard await question.ask(over: closer.window) else { return }
            start()
        }
    }

    /// Starts the copy in Operations and closes the sheet, without asking: with several databases, an operation for
    /// each. A target that isn't open is connected for the copy alone, and closed after it. Returns the (last)
    /// operation, or nil when it can't run as set up.
    @discardableResult
    func start() -> OperationsModel.Operation? {
        if let setupProblem {
            problem = setupProblem
            return nil
        }
        guard let sourceSession = source.session else { return nil }
        var operation: OperationsModel.Operation?
        for (database, job) in jobs {
            operation = run(job, from: database, session: sourceSession)
        }
        closer.close()
        return operation
    }

    /// Starts one database's copy in Operations.
    private func run(_ job: RedisCopyJob, from sourceDatabase: Int, session sourceSession: any RedisSession) -> OperationsModel.Operation {
        let targetID = targetID
        let sameConnection = isSameConnection
        let lender = SessionLender(app: app)
        let title = title(into: job.targetDatabase)
        let app = app
        let detail = "from \(source.name) db\(sourceDatabase)"
        return app.operations.start(title, detail: detail, symbol: "doc.on.doc", connections: [source.id, targetID], unit: .keys) { stop, progress in
            if sameConnection { return try await job.run(from: sourceSession, to: sourceSession, stop: stop, progress: progress) }
            do {
                let target = try await lender.redisSession(for: targetID)
                let report = try await job.run(from: sourceSession, to: target, stop: stop, progress: progress)
                await lender.closeOpened()
                return report
            } catch {
                await lender.closeOpened()
                throw error
            }
        } finished: { report in
            RedisTransferResults.refreshKeyspace(of: targetID, app: app)
            let clean = report.parts.count <= 1 && !report.parts.contains { $0.name == "Copied by type" }
            RedisTransferResults.show(report, title: title, always: !clean)
        }
    }

    // MARK: Saving as a task

    func task() -> RedisCopyTask {
        RedisCopyTask(sourceConnectionID: source.id, targetConnectionID: targetID, filter: job.filter, targetDatabase: targetDatabase, rename: rename,
                      existing: existing, keepsTTLs: keepsTTLs)
    }

    /// Saves the copy as a task, once a production target's name is typed.
    func saveAsTask() {
        guard !isSeveral else {
            problem = "A task copies one database: select one database to save its copy as a task."
            return
        }
        if let setupProblem {
            problem = setupProblem
            return
        }
        let task = task()
        let target = target
        let name = "Copy \(choice.summary)"
        Task {
            if let target, target.isProduction, !(await RedisTransferQuestion.savingTask(writingTo: target.name).ask(over: closer.window)) { return }
            let parent = closer.window?.sheetParent
            closer.close()
            app.tasks.saveNew(.redisCopy(task), suggestedName: name, over: parent)
        }
    }
}

private struct RedisCopyKeysView: View {
    @Bindable var state: RedisCopyKeysState

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Copy Keys").font(.db(16, .bold))
                Text("from \(state.source.name)").font(.db(12)).foregroundStyle(Theme.textSecondary)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.top, 16)
            .padding(.bottom, 6)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    fromSection
                    RedisKeysChoiceSection(choice: state.choice, keyCount: state.sourceKeys, database: state.sourceDatabase, databases: state.sourceDatabases)
                    toSection
                    RedisExistingKeysPicker(existing: $state.existing)
                    RedisRenameFields(removing: $state.removing, adding: $state.adding, example: state.choice.selectedKeys.first)
                    VStack(alignment: .leading, spacing: 6) {
                        SectionTitle("Times to Live")
                        Toggle("The copies expire when the keys do", isOn: $state.keepsTTLs).toggleStyle(.checkbox)
                    }
                    RedisTransferNote("Within one server keys are copied with COPY. Between servers each key goes whole, with DUMP and RESTORE; when the target refuses a key’s payload (a newer Redis made it), it’s written by type instead. The copy runs in the background, in Operations.")
                }
                .font(.db(12))
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                RedisTransferProblem(text: state.problem ?? state.setupProblem)
                Spacer()
                Button("Save as Task…") { state.saveAsTask() }
                    .help(state.isSeveral ? "A task copies one database: select one database to save its copy as a task"
                        : "Save this copy to run again from Tasks, now or on a schedule")
                    .disabled(state.isSeveral)
                Button("Cancel") { state.closer.close() }.keyboardShortcut(.cancelAction)
                Button("Copy") { state.copy() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(state.setupProblem != nil)
            }
            .padding(14)
        }
        .frame(minWidth: 520, minHeight: 560)
    }

    private var fromSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("From")
            HStack(spacing: 6) {
                ColorDot(color: Theme.connectionColor(state.source.color), size: 8)
                Text(state.source.name).font(.db(12.5))
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary)
                    .accessibilityHidden(true)
                if state.isSeveral {
                    Text(state.databasesText).font(.db(12.5))
                } else {
                    RedisDatabasePicker(connection: state.source, database: $state.sourceDatabase, label: "Source database")
                }
            }
        }
    }

    private var toSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("To")
            HStack(spacing: 6) {
                Picker("Connection", selection: Binding(get: { state.targetID }, set: { state.chooseTarget($0) })) {
                    ForEach(state.targets) { target in
                        Text(target.title).tag(target.id).disabled(target.isReadOnly)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("Target connection")
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Theme.textTertiary)
                    .accessibilityHidden(true)
                if state.isSeveral {
                    Text("each into the database of the same number").font(.db(12)).foregroundStyle(Theme.textSecondary)
                } else {
                    RedisDatabasePicker(connection: state.openTarget, database: $state.targetDatabase, label: "Target database")
                }
            }
            if let target = state.target {
                if target.isProduction {
                    HStack(spacing: 6) {
                        RedisProductionCapsule()
                        Text("You’ll be asked to type its name.").font(.db(11)).foregroundStyle(Theme.textSecondary)
                    }
                }
                if !target.isOpen {
                    RedisTransferNote("“\(target.name)” isn’t open: it’s connected for the copy alone, with its saved settings, and closed afterwards.")
                }
            }
        }
    }
}
