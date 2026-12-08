import AppKit
import PuggleDBKit
import SwiftUI

// What the DynamoDB window's transfer and backup sheets share: their units in Operations, the connections they can go
// to, how they open as sheets, their reports, and the small views they're made of.

nonisolated extension OperationUnit {
    /// A DynamoDB export's, import's or copy's items.
    static let dynamoDBItems = OperationUnit(singular: "item", plural: "items")
    /// A DynamoDB backup task's tables.
    static let dynamoDBTables = OperationUnit(singular: "table", plural: "tables")
}

/// An Amazon DynamoDB connection in the library a transfer can go to or come from, as the Copy sheet and the task
/// editor list them.
struct DynamoDBConnectionChoice: Identifiable, Hashable {
    let id: ConnectionProfile.ID
    let name: String
    let isReadOnly: Bool
    /// Where it reaches: "us-west-2", "localhost:8000".
    let place: String
    /// Its region, for copies into another region of it.
    let region: String
    /// Whether it reaches AWS's regions (rather than DynamoDB local or a custom endpoint), so another region can be chosen.
    let reachesRegions: Bool
    /// Whether it's open (and connected) in a window.
    let isOpen: Bool

    /// Every DynamoDB connection in the library, in its order.
    @MainActor
    static func all(in app: AppModel) -> [DynamoDBConnectionChoice] {
        app.library.connections.compactMap { saved in
            guard let profile = saved.dynamoDB else { return nil }
            return DynamoDBConnectionChoice(id: saved.id, name: saved.displayName, isReadOnly: saved.isReadOnly, place: DynamoDBConnectionPlace.short(profile),
                                            region: profile.effectiveRegion, reachesRegions: profile.deployment == .aws || profile.deployment == .dax,
                                            isOpen: app.openDynamoDBConnection(saved.id)?.session != nil)
        }
    }

    /// "Pug Shop · us-west-2", "Pug Shop · us-west-2 (read-only)".
    var title: String {
        name + " · " + place + (isReadOnly ? " (read-only)" : "")
    }
}

/// Opening the transfer and backup sheets: a SwiftUI view in a sheet over the window (or a window of its own when
/// there's none), closed through its `SheetCloser`.
@MainActor
enum DynamoDBSheets {
    /// Shows `view` as a sheet titled `title`, `size` to begin with.
    static func show<Content: View>(_ view: Content, title: String, size: NSSize, closer: SheetCloser, over window: NSWindow?) {
        let host = NSHostingController(rootView: view)
        let sheet = NSWindow(contentViewController: host)
        sheet.title = title
        sheet.styleMask = [.titled, .closable, .resizable]
        sheet.setContentSize(size)
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }

    /// Asks where to save a file (a save panel over the sheet); nil when cancelled.
    static func saveFile(named name: String, message: String? = nil, over window: NSWindow?) async -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.canCreateDirectories = true
        panel.allowsOtherFileTypes = true
        panel.prompt = "Export"
        if let message { panel.message = message }
        return await run(panel, over: window)
    }

    /// Asks for a folder; nil when cancelled.
    static func chooseFolder(prompt: String, message: String, over window: NSWindow?) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = prompt
        panel.message = message
        return await run(panel, over: window)
    }

    /// Asks for a file to read; nil when cancelled.
    static func chooseFile(message: String, over window: NSWindow?) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = message
        return await run(panel, over: window)
    }

    private static func run(_ panel: NSSavePanel, over window: NSWindow?) async -> URL? {
        guard let window else { return panel.runModal() == .OK ? panel.url : nil }
        return await withCheckedContinuation { continuation in
            panel.beginSheetModal(for: window) { response in continuation.resume(returning: response == .OK ? panel.url : nil) }
        }
    }

    /// The date and time a dated name ends with: "2026-11-28 14.05", as the tasks' dated files end.
    static func stamp(_ date: Date = Date()) -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents(in: .current, from: date)
        return String(format: "%04d-%02d-%02d %02d.%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0, parts.hour ?? 0, parts.minute ?? 0)
    }

    /// A name safe in the Finder: "orders", "Pug Shop orders".
    static func fileName(_ name: String) -> String {
        name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
    }
}

@MainActor
enum DynamoDBTransferResults {
    /// Shows a finished transfer's report when there's something in it to read: items that failed or were skipped,
    /// issues, or tables that couldn't be copied.
    static func show(_ report: TransferReport, title: String, unit: OperationUnit = .dynamoDBItems, partsTitle: String? = nil) {
        guard report.failed > 0 || report.skipped > 0 || !report.issues.isEmpty || report.parts.contains(where: { $0.problem != nil }) else { return }
        TransferReportSheet.show(report, title: title, unit: unit, partsTitle: partsTitle)
    }

    /// The tables listed again (and described again) on every open connection to `id`, after a transfer made or filled
    /// tables there.
    static func refreshTables(of id: ConnectionProfile.ID, app: AppModel?) {
        guard let app else { return }
        for window in app.dynamoDBWindows {
            if let connection = window.workspace.connection(id) {
                Task { await connection.listTables() }
            }
        }
    }
}

/// A wait for DynamoDB (a restore, an export, an import) as an operation runs it: Cancel in Operations ends the wait,
/// though DynamoDB carries on with what it's doing.
enum DynamoDBWaiting {
    /// Runs `wait` until it ends, or until `stop` is stopped (then cancelled, and nil).
    nonisolated static func until<T: Sendable>(_ stop: TransferStopSignal, _ wait: @escaping @Sendable () async throws -> T) async throws -> T? {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask { try await wait() }
            group.addTask {
                while !stop.isStopped { try await Task.sleep(for: .milliseconds(250)) }
                return nil
            }
            let first = try await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}

/// A sheet's error line, beside its buttons.
struct DynamoDBSheetProblem: View {
    let text: String?

    var body: some View {
        if let text {
            Label(text, systemImage: "exclamationmark.triangle.fill")
                .font(.db(11.5))
                .foregroundStyle(Theme.danger)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }
}

/// A small explanation under a choice.
struct DynamoDBSheetNote: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text).font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
    }
}

/// A sheet's title line: what it does, and on which connection.
struct DynamoDBSheetHeader: View {
    let title: String
    let subtitle: String
    var color: ConnectionColor?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.db(16, .bold))
            if let color { ColorDot(color: Theme.connectionColor(color), size: 8) }
            Text(subtitle).font(.db(12)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.top, 16)
        .padding(.bottom, 10)
    }
}

/// A preview of a file's text, or what stands in for it.
struct DynamoDBPreviewPane: View {
    let title: String
    let text: String
    let note: String?
    var caption = ""
    var isLoading = false
    var wraps = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(title).font(.db(11.5, .semibold)).foregroundStyle(Theme.textSecondary)
                if isLoading { ProgressView().controlSize(.mini) }
                Spacer()
                Text(caption).font(.db(10.5)).foregroundStyle(Theme.textTertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()
            if text.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "doc.text.magnifyingglass").font(.system(size: 26, weight: .light)).foregroundStyle(Theme.textTertiary)
                        .accessibilityHidden(true)
                    Text(note ?? (isLoading ? "Reading…" : "Nothing to show."))
                        .font(.db(12)).foregroundStyle(Theme.textSecondary).multilineTextAlignment(.center)
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                CodeEditor(text: .constant(text), isEditable: false, wraps: wraps, highlights: false)
                if let note {
                    Divider()
                    Text(note).font(.db(11)).foregroundStyle(Theme.textTertiary).padding(.horizontal, 12).padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .background(Theme.surface)
    }
}

/// The capacity a provisioned table's transfer may use, as a choice: a quarter, half, three quarters or all of it.
struct DynamoDBCapacitySharePicker: View {
    @Binding var share: Double
    var label = "Capacity"

    static let shares: [(Double, String)] = [(0.25, "A quarter"), (0.5, "Half"), (0.75, "Three quarters"), (1, "All")]

    var body: some View {
        Picker(label, selection: $share) {
            ForEach(Self.shares, id: \.0) { share in Text(share.1).tag(share.0) }
        }
        .fixedSize()
        .accessibilityLabel(label)
    }
}
