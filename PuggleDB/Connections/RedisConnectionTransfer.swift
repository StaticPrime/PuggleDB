import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// Importing and exporting Redis connections (File ▸ Import Redis Connections… and Export Redis Connections…, in a
/// Redis window and in the Connection Manager). An import reads a file PuggleDB exported, or one other Redis apps
/// export, without connecting, and saves each connection it can read with its secrets in the keychain; an export
/// writes the chosen connections, without their passwords unless the person asks for them.
@MainActor
enum RedisConnectionTransfer {
    /// What an import did, connection by connection.
    struct ImportReport {
        /// One connection from the file.
        struct Item: Identifiable {
            /// Its place in the file.
            let id: Int
            /// Its name as saved (or as the file has it, when it couldn't be saved).
            let name: String
            /// "cache.example.com:6379", or "" when the file gives no host.
            let address: String
            let outcome: RedisConnectionImportItem.Outcome
            /// The saved connection's ID; nil when it couldn't be imported.
            let savedID: ConnectionProfile.ID?
        }

        let fileName: String
        let format: RedisConnectionImportFormat
        let items: [Item]

        var imported: [Item] { items.filter { $0.outcome == .imported } }
        var partlyImported: [Item] { items.filter { if case .partlyImported = $0.outcome { true } else { false } } }
        var failed: [Item] { items.filter { if case .failed = $0.outcome { true } else { false } } }
        /// The connections saved, whole or in part.
        var savedIDs: [ConnectionProfile.ID] { items.compactMap(\.savedID) }

        /// "Imported 3 of 4 connections", "Imported the connection", "No connections were imported".
        var title: String {
            let saved = savedIDs.count
            if saved == 0 { return items.count == 1 ? "The Connection Wasn’t Imported" : "No Connections Were Imported" }
            if items.count == 1 { return "Imported the Connection" }
            return saved == items.count ? "Imported \(saved) Connections" : "Imported \(saved) of \(items.count) Connections"
        }

        /// How the file was written, for the sheet's subtitle.
        var formatDescription: String {
            switch format {
            case .json: "a JSON list of connections"
            case .base64JSON: "a JSON list of connections in base64"
            case .flatJSON: "a JSON list of connection settings"
            }
        }
    }

    // MARK: Importing

    /// Reads a file of Redis connections (off the main thread) and saves each one it can read at the top of the
    /// library, with its secrets in the keychain. A connection gets a name no other connection has ("Cache 2" when
    /// there's a "Cache"). Throws, with a sentence, when the file can't be read at all.
    static func importConnections(from url: URL, into library: LibraryModel) async throws -> ImportReport {
        let result = try await Task.detached(priority: .userInitiated) { try RedisConnectionImport.read(contentsOf: url) }.value
        var items: [ImportReport.Item] = []
        for item in result.items {
            guard var connection = item.connection else {
                items.append(ImportReport.Item(id: item.index, name: item.name, address: item.address, outcome: item.outcome, savedID: nil))
                continue
            }
            let name = connection.name.trimmingCharacters(in: .whitespaces).isEmpty ? item.name : connection.name
            connection.redis?.name = library.library.unusedName(name.isEmpty ? "Redis" : name)
            do {
                try await library.save(connection, secrets: item.secrets)
                items.append(ImportReport.Item(id: item.index, name: connection.name, address: item.address, outcome: item.outcome, savedID: connection.id))
            } catch {
                items.append(ImportReport.Item(id: item.index, name: item.name, address: item.address,
                                               outcome: .failed("It couldn’t be saved: \(OpenConnection.message(error))"), savedID: nil))
            }
        }
        return ImportReport(fileName: url.lastPathComponent, format: result.format, items: items)
    }

    /// Asks for a file of Redis connections, imports it, and shows what happened (`finished` gets the report, to
    /// select what was imported, say). A file that can't be read at all says why.
    static func chooseAndImport(app: AppModel, over window: NSWindow?, showConnections: (() -> Void)? = nil,
                                finished: ((ImportReport) -> Void)? = nil) {
        let panel = NSOpenPanel()
        panel.title = "Import Redis Connections"
        panel.message = "Choose a file of Redis connections: one PuggleDB exported, or one other Redis apps export (JSON, or JSON in base64)."
        panel.prompt = "Import"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                do {
                    let report = try await importConnections(from: url, into: app.library)
                    finished?(report)
                    RedisImportResultsSheet.show(report, over: window, showConnections: showConnections)
                } catch {
                    tell("“\(url.lastPathComponent)” couldn’t be imported", OpenConnection.message(error), over: window)
                }
            }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: handle) } else { handle(panel.runModal()) }
    }

    // MARK: Exporting

    /// The connections as the file Export writes (others than Redis's are passed over). With `includingSecrets`, their
    /// passwords, SSH keys and client certificates are read from the keychain and written too, in plain text, each
    /// connection's with the settings they were saved with: a save under way, or made while a slow keychain is read, is
    /// waited for, so the file never pairs a connection's old host with its new password.
    static func exportData(_ ids: [ConnectionProfile.ID], includingSecrets: Bool, library: LibraryModel) async throws -> Data {
        guard includingSecrets else {
            return try RedisConnectionExport.json(ids.compactMap { library[$0] }.filter { $0.kind == .redis })
        }
        var connections: [SavedConnection] = []
        var secrets: [ConnectionProfile.ID: ConnectionSecrets] = [:]
        for id in ids where library[id]?.kind == .redis {
            let now = try await library.settingsAndSecrets(for: id)
            guard let saved = now.saved, saved.kind == .redis else { continue }
            connections.append(saved)
            secrets[id] = now.secrets
        }
        return try RedisConnectionExport.json(connections, secrets: secrets)
    }
}

// MARK: - The import's results

/// What an import did: each connection imported, partly imported (with what was left out and what to do), or not
/// imported (and why), grouped by how it went.
enum RedisImportResultsSheet {
    @MainActor
    static func show(_ report: RedisConnectionTransfer.ImportReport, over window: NSWindow?, showConnections: (() -> Void)? = nil) {
        let closer = SheetCloser()
        let view = RedisImportResultsView(report: report, close: { closer.close() },
                                          showConnections: showConnections.map { show in { closer.close(); show() } })
        let host = NSHostingController(rootView: view)
        host.sizingOptions = .preferredContentSize
        let sheet = NSWindow(contentViewController: host)
        sheet.title = report.title
        sheet.styleMask = [.titled]
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }
}

struct RedisImportResultsView: View {
    let report: RedisConnectionTransfer.ImportReport
    let close: () -> Void
    var showConnections: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: report.savedIDs.isEmpty ? "exclamationmark.triangle.fill" : "square.and.arrow.down.on.square.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(report.savedIDs.isEmpty ? Theme.warning : Theme.accent)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(report.title).font(.db(15, .bold))
                    Text("From “\(report.fileName)”, \(report.formatDescription). Passwords and keys went to your keychain.")
                        .font(.db(11.5))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    group("Imported", symbol: "checkmark.circle.fill", color: Theme.success, items: report.imported)
                    group("Partly imported", symbol: "exclamationmark.circle.fill", color: Theme.warning, items: report.partlyImported)
                    group("Not imported", symbol: "xmark.circle.fill", color: Theme.danger, items: report.failed)
                }
                .padding(.vertical, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 120, maxHeight: 360)
            HStack {
                if let showConnections, !report.savedIDs.isEmpty {
                    Button("Show in Connection Manager", action: showConnections)
                }
                Spacer()
                Button("OK", action: close)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 540)
    }

    @ViewBuilder
    private func group(_ title: String, symbol: String, color: Color, items: [RedisConnectionTransfer.ImportReport.Item]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Label("\(title) (\(items.count))", systemImage: symbol)
                    .font(.db(12, .semibold))
                    .foregroundStyle(color)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        if index > 0 { Divider() }
                        row(item)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.surface))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
            }
        }
    }

    private func row(_ item: RedisConnectionTransfer.ImportReport.Item) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(item.name.isEmpty ? "Connection \(item.id + 1)" : item.name).font(.db(12.5, .medium)).lineLimit(1)
                if !item.address.isEmpty, item.address != item.name {
                    Text(item.address).font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            ForEach(Array(Self.notes(item.outcome).enumerated()), id: \.offset) { _, note in
                Text(note)
                    .font(.db(11))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    /// What was left out, or why it failed.
    static func notes(_ outcome: RedisConnectionImportItem.Outcome) -> [String] {
        switch outcome {
        case .imported: []
        case .partlyImported(let notes): notes
        case .failed(let reason): [reason]
        }
    }
}

// MARK: - Exporting

/// Export Redis Connections…: the saved Redis connections to choose from (the ones asked for checked, else all), and
/// whether the file holds their passwords, which it doesn't unless asked; then where to save it.
enum RedisConnectionExportSheet {
    /// Shows the sheet over a window (on its own when there's none), and gives its choices.
    @MainActor @discardableResult
    static func show(app: AppModel, preselecting ids: [ConnectionProfile.ID], over window: NSWindow?) -> RedisConnectionExportState {
        let state = RedisConnectionExportState(app: app, preselecting: ids)
        let closer = SheetCloser()
        state.close = { closer.close() }
        let host = NSHostingController(rootView: RedisConnectionExportView(state: state))
        host.sizingOptions = .preferredContentSize
        let sheet = NSWindow(contentViewController: host)
        sheet.title = "Export Redis Connections"
        sheet.styleMask = [.titled]
        closer.window = sheet
        state.sheet = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
        return state
    }
}

/// The export sheet's choices.
@MainActor
@Observable
final class RedisConnectionExportState {
    let app: AppModel
    /// The connections checked for the file.
    var chosen: Set<ConnectionProfile.ID>
    /// Whether the file holds passwords, SSH keys and client certificates.
    var includesSecrets = false
    var problem: String?
    var isExporting = false
    @ObservationIgnored weak var sheet: NSWindow?
    @ObservationIgnored var close: () -> Void = {}

    init(app: AppModel, preselecting ids: [ConnectionProfile.ID]) {
        self.app = app
        let redis = app.library.connections.filter { $0.kind == .redis }.map(\.id)
        let asked = Set(ids).intersection(redis)
        chosen = asked.isEmpty ? Set(redis) : asked
    }

    /// The saved Redis connections, in name order.
    var connections: [SavedConnection] {
        app.library.connections.filter { $0.kind == .redis }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    /// Asks where to save the file, then writes it.
    func export() {
        let ids = connections.map(\.id).filter(chosen.contains)
        guard !ids.isEmpty else { return }
        let panel = NSSavePanel()
        panel.title = "Export Redis Connections"
        panel.nameFieldStringValue = ids.count == 1 ? "\(app.library[ids[0]]?.displayName ?? "Redis Connection").json" : "Redis Connections.json"
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in await self?.write(ids, to: url) }
        }
        if let sheet { panel.beginSheetModal(for: sheet, completionHandler: handle) } else { handle(panel.runModal()) }
    }

    /// Writes the file; closes the sheet once it's written, or says why it couldn't be.
    func write(_ ids: [ConnectionProfile.ID], to url: URL) async {
        isExporting = true
        defer { isExporting = false }
        do {
            let data = try await RedisConnectionTransfer.exportData(ids, includingSecrets: includesSecrets, library: app.library)
            try data.write(to: url, options: .atomic)
            problem = nil
            close()
        } catch {
            problem = "The connections couldn’t be exported: \(OpenConnection.message(error))"
        }
    }
}

private struct RedisConnectionExportView: View {
    @Bindable var state: RedisConnectionExportState

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Export Redis Connections").font(.db(15, .bold))
            Text("Choose the connections to export. PuggleDB reads the file back exactly, and other Redis apps can import it too.")
                .font(.db(12))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(state.connections) { connection in
                            Toggle(isOn: binding(connection.id)) {
                                HStack(spacing: 7) {
                                    ColorDot(color: Theme.connectionColor(connection.color), size: 9)
                                    Text(connection.displayName).font(.db(12.5)).lineLimit(1)
                                    Text(connection.serverDescription).font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                                }
                            }
                            .toggleStyle(.checkbox)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 80, maxHeight: 220)
                Divider()
                HStack(spacing: 12) {
                    Button("Select All") { state.chosen = Set(state.connections.map(\.id)) }
                    Button("Select None") { state.chosen = [] }
                    Spacer()
                    Text("\(state.chosen.count) of \(state.connections.count) chosen").font(.db(11)).foregroundStyle(Theme.textSecondary)
                }
                .buttonStyle(.link)
                .controlSize(.small)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
            }
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.surface))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
            Toggle("Include passwords, SSH keys and client certificates", isOn: $state.includesSecrets)
                .toggleStyle(.checkbox)
            if state.includesSecrets {
                Label {
                    Text("The file holds them as plain text: anyone who gets it can sign in to these servers. Keep it somewhere safe, and delete it once it’s been imported.")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .font(.db(11.5))
                .foregroundStyle(Theme.danger)
            } else {
                Text("Without them, the file holds no secrets: whoever imports it types the passwords. Certificate authorities’ certificates, which are public, are always included.")
                    .font(.db(11.5))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let problem = state.problem {
                Text(problem).font(.db(11.5)).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { state.close() }
                    .keyboardShortcut(.cancelAction)
                Button("Export…") { state.export() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(state.chosen.isEmpty || state.isExporting)
            }
        }
        .padding(20)
        .frame(width: 500)
    }

    private func binding(_ id: ConnectionProfile.ID) -> Binding<Bool> {
        Binding(get: { state.chosen.contains(id) }, set: { on in
            if on { state.chosen.insert(id) } else { state.chosen.remove(id) }
        })
    }
}
