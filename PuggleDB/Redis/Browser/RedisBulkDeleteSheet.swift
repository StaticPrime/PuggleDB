import AppKit
import PuggleDBKit
import SwiftUI

/// Delete Keys Matching…: every key that matches a pattern (and a type), however many: an estimate from the key list's
/// own scan, a count by scanning without deleting (with Stop), then the delete itself, asked about first (by typing the
/// connection's name on a production connection), with its progress and Stop, and a summary at the end. Keys deleted
/// leave the key list as each batch goes.
@MainActor
enum RedisBulkDeleteSheet {
    static func show(browser: RedisBrowserModel, filter: RedisKeyFilter, folderKeys: Int? = nil) {
        guard browser.canChange else { return }
        let closer = SheetCloser()
        let state = RedisBulkDeleteState(browser: browser, filter: filter, folderKeys: folderKeys, closer: closer)
        let host = NSHostingController(rootView: RedisBulkDeleteView(state: state))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "Delete Keys Matching"
        sheet.styleMask = [.titled, .closable]
        sheet.setContentSize(NSSize(width: 520, height: 330))
        closer.window = sheet
        shownState = state
        if let window = browser.hostWindow { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }

    /// The sheet on screen, for the self-test and screenshots.
    private(set) static weak var shownState: RedisBulkDeleteState?
}

@MainActor
@Observable
final class RedisBulkDeleteState {
    enum Phase: Equatable {
        case ready
        case counting
        case deleting
        case done
    }

    let browser: RedisBrowserModel
    var patternText: String
    var type: RedisKeyType?
    /// How many of a folder's keys the tree holds, for the estimate; nil for the key list's filter.
    let folderKeys: Int?
    private(set) var phase = Phase.ready
    /// What counting found.
    private(set) var preview: RedisBulkDeletePreview?
    /// How far counting or deleting has got.
    private(set) var progress: RedisBulkDeleteProgress?
    private(set) var summary: RedisBulkDeleteSummary?
    var problem: String?
    @ObservationIgnored private var stop: TransferStopSignal?
    @ObservationIgnored let closer: SheetCloser

    init(browser: RedisBrowserModel, filter: RedisKeyFilter, folderKeys: Int?, closer: SheetCloser) {
        self.browser = browser
        patternText = filter.pattern.text
        type = filter.type
        self.folderKeys = folderKeys
        self.closer = closer
    }

    var filter: RedisKeyFilter {
        let text = patternText.trimmingCharacters(in: .whitespaces)
        return RedisKeyFilter(pattern: text.isEmpty ? .all : RedisPattern(text: text), type: type)
    }

    var database: Int { browser.database }

    /// Whether every key in the database would go.
    var deletesEveryKey: Bool { RedisBulkDelete(filter: filter).deletesEveryKey }

    /// The estimate from the key list's own scan, when its filter is this one (or a folder of it).
    var estimate: RedisBulkDeleteEstimate? {
        guard let state = browser.scanState, browser.searchMode == .keyName else { return nil }
        if let folderKeys { return RedisBulkDelete.estimate(matching: folderKeys, in: state) }
        guard state.filter == filter else { return nil }
        return RedisBulkDelete.estimate(from: state)
    }

    /// What the sheet says it will delete.
    var description: String {
        let typeText = type.map { " of type \($0.displayName)" } ?? ""
        return "Keys\(typeText) matching “\(filter.pattern.text)” in db\(database) of “\(browser.connection.name)”"
    }

    // MARK: Counting

    /// Counts the keys by scanning every primary without deleting anything.
    func count() {
        guard let session = browser.session, phase == .ready || phase == .done else { return }
        phase = .counting
        problem = nil
        preview = nil
        summary = nil
        let stop = TransferStopSignal()
        self.stop = stop
        let delete = RedisBulkDelete(filter: filter)
        let database = database
        Task {
            do {
                let result = try await delete.preview(session: session, database: database, stop: stop) { progress in
                    Task { @MainActor in self.progress = progress }
                }
                preview = result
            } catch {
                problem = browser.failureMessage(error)
            }
            phase = .ready
            progress = nil
        }
    }

    // MARK: Deleting

    /// Asks (by typing on production), then deletes every matching key, batch by batch.
    func delete() {
        guard let session = browser.session, phase == .ready else { return }
        let filter = filter
        let count = preview.map { "\($0.matched.formatted())\($0.isComplete ? "" : " or more") keys" }
            ?? estimate.map { "\($0.isApproximate ? "About " : "")\($0.keys.formatted()) keys" } ?? "Every matching key"
        Task {
            let everything = deletesEveryKey ? " That’s every key in the database." : ""
            guard await browser.confirm(.bulk, title: "Delete the keys matching “\(filter.pattern.text)”?",
                                        message: "\(count) in db\(database) will be deleted.\(everything) This can’t be undone.",
                                        action: "Delete Keys") else { return }
            phase = .deleting
            problem = nil
            let stop = TransferStopSignal()
            self.stop = stop
            let browser = browser
            do {
                let result = try await RedisBulkDelete(filter: filter).run(session: session, database: database, stop: stop, progress: { progress in
                    Task { @MainActor in self.progress = progress }
                }, batch: { batch in
                    let gone = batch.deleted + batch.missing
                    Task { @MainActor in browser.removeKeys(gone, deleted: false) }
                })
                summary = result
            } catch {
                problem = browser.failureMessage(error)
            }
            phase = .done
            await browser.connection.refreshKeyspace()
            if let summary, summary.deleted > 0 {
                browser.showNotice("Deleted \(RedisBrowserText.keys(summary.deleted)) matching “\(filter.pattern.text)”.", isError: false)
            }
        }
    }

    /// Stops counting or deleting; the batch in flight finishes, so the summary says exactly what was deleted.
    func stopNow() {
        stop?.stop()
    }

    func close() {
        stop?.stop()
        closer.close()
    }
}

private struct RedisBulkDeleteView: View {
    @Bindable var state: RedisBulkDeleteState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "trash.square.fill").font(.system(size: 22)).foregroundStyle(Theme.danger).accessibilityHidden(true)
                Text("Delete Keys Matching").font(.db(15, .semibold)).foregroundStyle(Theme.textPrimary)
                if state.browser.connection.isProduction { RedisProductionCapsule() }
            }
            if state.phase == .done, let summary = state.summary {
                summaryView(summary)
            } else {
                form
            }
            if let problem = state.problem {
                Text(problem).font(.db(11.5)).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            Spacer(minLength: 0)
            footer
        }
        .padding(20)
        .frame(width: 520)
        .frame(minHeight: 300)
        .background(Theme.surface)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 10) {
            FieldRow("Pattern", width: 70) {
                TextField("user:*", text: $state.patternText)
                    .textFieldStyle(.roundedBorder)
                    .font(.code(12))
                    .disabled(state.phase != .ready)
                    .accessibilityLabel("Pattern")
            }
            FieldRow("Type", width: 70) {
                Picker("Type", selection: Binding(get: { state.type?.rawValue ?? "" },
                                                  set: { state.type = $0.isEmpty ? nil : RedisKeyType(rawValue: $0) })) {
                    Text("All Types").tag("")
                    Divider()
                    ForEach(RedisTypeStyle.filterTypes(for: state.browser.connection.capabilities, hasArrays: state.browser.hasArrays), id: \.rawValue) { type in
                        Text(type.displayName).tag(type.rawValue)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(state.phase != .ready)
            }
            Text(state.description + ".").font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            if state.deletesEveryKey {
                RedisValueNote(symbol: "exclamationmark.triangle", text: "Every key in db\(state.database) matches: this empties the database.", isWarning: true)
            }
            countLine
            if let progress = state.progress, state.phase != .ready {
                progressLine(progress)
            }
        }
    }

    @ViewBuilder private var countLine: some View {
        if let preview = state.preview {
            Text("\(RedisBrowserText.keys(preview.matched))\(preview.isComplete ? "" : " or more") match, of \(preview.scanned.formatted()) scanned"
                 + (preview.isComplete ? " (the whole database)." : " (counting was stopped)."))
                .font(.db(12, .medium)).foregroundStyle(Theme.textPrimary)
        } else if let estimate = state.estimate {
            Text("\(estimate.isApproximate ? "About " : "")\(RedisBrowserText.keys(estimate.keys)) match, \(estimate.isApproximate ? "estimated from" : "as found by") the key list’s scan. Count Keys counts them exactly.")
                .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        } else {
            Text("Count Keys scans the database to count the keys that match, without deleting anything.")
                .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func progressLine(_ progress: RedisBulkDeleteProgress) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let fraction = progress.fraction {
                ProgressView(value: fraction)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            Text(state.phase == .deleting
                 ? "Deleted \(progress.deleted.formatted()) of \(progress.matched.formatted()) found, \(progress.scanned.formatted()) keys scanned…"
                 : "Found \(progress.matched.formatted()), \(progress.scanned.formatted()) keys scanned…")
                .font(.db(11.5)).foregroundStyle(Theme.textSecondary)
        }
    }

    private func summaryView(_ summary: RedisBulkDeleteSummary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            switch summary.outcome {
            case .completed:
                Label("Done: every primary was scanned to its end.", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.success)
            case .stopped:
                Label("Stopped. What it says was deleted was.", systemImage: "stop.circle.fill").foregroundStyle(Theme.warning)
            case .failed(let reason):
                Label("A server’s part ended early: \(reason)", systemImage: "xmark.octagon.fill").foregroundStyle(Theme.danger)
            }
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                GridRow { Text("Deleted").foregroundStyle(Theme.textSecondary); Text(summary.deleted.formatted()) }
                GridRow { Text("Gone already").foregroundStyle(Theme.textSecondary); Text(summary.missing.formatted()) }
                GridRow { Text("Refused").foregroundStyle(Theme.textSecondary); Text(summary.failed.formatted()) }
                GridRow { Text("Keys scanned").foregroundStyle(Theme.textSecondary); Text(summary.scanned.formatted()) }
                GridRow {
                    Text("Time taken").foregroundStyle(Theme.textSecondary)
                    Text(summary.duration.formatted(.units(allowed: [.minutes, .seconds, .milliseconds], width: .abbreviated)))
                }
            }
            .font(.db(12))
            if let failure = summary.failures.first {
                Text("“\(failure.key.quotedForMessage)” was refused: \(failure.message)").font(.db(11.5)).foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var footer: some View {
        HStack {
            Spacer()
            switch state.phase {
            case .counting, .deleting:
                Button("Stop") { state.stopNow() }
            case .done:
                Button("Done") { state.close() }
                    .keyboardShortcut(.defaultAction)
            case .ready:
                Button("Cancel") { state.close() }
                    .keyboardShortcut(.cancelAction)
                Button("Count Keys") { state.count() }
                Button("Delete Keys…", role: .destructive) { state.delete() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.danger)
            }
        }
    }
}

// MARK: Flush Database

/// Connection ▸ Flush Database…: every key in a logical database deleted (FLUSHDB, on each primary of a cluster), after
/// asking (by typing the connection's name on a production connection); several databases selected in the explorer are
/// flushed together, after asking once. On a server with search, it says first that flushing any database drops every
/// search index on the server, as Redis 8 does.
@MainActor
enum RedisFlushDatabase {
    static func run(in controller: RedisWindowController, connection: RedisOpenConnection, database: Int) {
        run(in: controller, connection: connection, databases: [database])
    }

    static func run(in controller: RedisWindowController, connection: RedisOpenConnection, databases: [Int]) {
        guard let session = connection.session, !connection.isReadOnly, let first = databases.first else { return }
        let one = databases.count == 1
        let names = one ? "db\(first)" : SeveralRows.list(databases.map { "db\($0)" })
        Task {
            var message = "Every key in \(names) of “\(connection.name)” will be deleted"
            let counts = databases.compactMap { connection.keys(in: $0) }
            if counts.count == databases.count {
                let keys = counts.reduce(0, +)
                message += keys == 0 ? (one ? " (it has none now)" : " (they have none now)") : " (\(RedisBrowserText.keys(keys)) now)"
            }
            message += ". This can’t be undone."
            if connection.capabilities.search {
                let names = (try? await RedisIndexes.names(session: session)) ?? []
                message += names.isEmpty
                    ? " Flushing any database also drops every search index on the server, as Redis 8 does."
                    : " Flushing any database also drops every search index on the server, as Redis 8 does: its "
                        + (names.count == 1 ? "index “\(names[0])” will be dropped too." : "\(names.count) indexes will be dropped too.")
            }
            let title = one ? "Flush db\(first)?" : "Flush \(databases.count) databases?"
            guard await controller.confirm(.bulk, on: connection, title: title, message: message,
                                           action: one ? "Flush Database" : "Flush \(databases.count) Databases") else { return }
            var flushed: [Int] = []
            var failures: [String] = []
            for database in databases {
                do {
                    if connection.isCluster {
                        for node in await session.primaries {
                            _ = try await session.send(RedisCommand("FLUSHDB"), database: 0, on: node)
                        }
                    } else {
                        _ = try await session.send(RedisCommand("FLUSHDB"), database: database)
                    }
                    flushed.append(database)
                } catch {
                    if error is CancellationError || connection.noteFailure(error) { return }
                    if one {
                        controller.alert("The database wasn’t flushed.", OpenConnection.message(error))
                        return
                    }
                    failures.append("db\(database): \(OpenConnection.message(error))")
                }
            }
            await connection.refreshKeyspace()
            if connection.capabilities.search, connection.searchIndexes[0] != nil { await connection.loadSearchIndexes(in: 0) }
            // A database the explorer no longer lists (it has no keys now) leaves the selection: its connection is selected.
            let gone = flushed.filter { !connection.listedDatabases.contains($0) }
            if controller.workspace.selectedTreeRows.contains(where: { $0.connectionID == connection.id && $0.database.map(gone.contains) == true }) {
                controller.workspace.treeSelection = .connection(connection.id)
            }
            for database in flushed {
                guard let browser = controller.workspace.tab(.browser, in: connection, database: database)?.browser else { continue }
                browser.refresh()
                browser.showNotice("Flushed db\(database).", isError: false)
            }
            if !failures.isEmpty {
                let report = SeveralRows.failures(failures, done: flushed.count, of: databases.count, "flushed")
                controller.alert(report.title, report.message)
            }
        }
    }
}
