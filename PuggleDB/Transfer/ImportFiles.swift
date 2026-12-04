import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// One file of an import of several, as an Import sheet lists it.
struct ImportFileRow: Identifiable, Hashable {
    let id: UUID
    var name: String
    var size: Int64?
    /// Where it goes: "orders", "public.orders", "db 0".
    var target: String
    /// What stops it being imported as set up, when something does.
    var problem: String?
}

/// Choosing and dropping files for the Import sheets, one or several at a time.
@MainActor
enum ImportFilePicking {
    /// An open panel for one file or several (and a folder when `foldersToo`), as a sheet over `window`; `finish` gets
    /// what was chosen, and isn't called when nothing was.
    static func choose(message: String, prompt: String = "Choose", foldersToo: Bool = false, over window: NSWindow?, finish: @escaping ([URL]) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = foldersToo
        panel.allowsMultipleSelection = true
        panel.prompt = prompt
        panel.message = message
        let done: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, !panel.urls.isEmpty else { return }
            finish(panel.urls)
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: done) } else { done(panel.runModal()) }
    }

    /// The files of a drop on a sheet, handed to `finish` on the main actor once they've all been read, in the order
    /// they were dragged. False when the drop holds no files.
    static func takeDrop(_ providers: [NSItemProvider], finish: @escaping @MainActor ([URL]) -> Void) -> Bool {
        let files = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !files.isEmpty else { return false }
        let collected = DropCollector(count: files.count)
        for (index, provider) in files.enumerated() {
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let urls = collected.add(url, at: index) else { return }
                DispatchQueue.main.async { finish(urls) }
            }
        }
        return true
    }

    /// The file URLs of a drop's pasteboard (from the Finder), in order.
    static func urls(in pasteboard: NSPasteboard) -> [URL] {
        pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    /// Gathers a drop's URLs as they load, whatever order they come in.
    private nonisolated final class DropCollector: @unchecked Sendable {
        // Unchecked: only touched under `lock`.
        private let lock = NSLock()
        private var urls: [URL?]
        private var waiting: Int

        init(count: Int) {
            urls = Array(repeating: nil, count: count)
            waiting = count
        }

        /// Keeps one; the files, in order, once the last has come.
        func add(_ url: URL?, at index: Int) -> [URL]? {
            lock.withLock {
                urls[index] = url
                waiting -= 1
                return waiting == 0 ? urls.compactMap { $0 } : nil
            }
        }
    }
}

/// What an Import sheet says about how several files are imported: how many, how large, and how many at a time.
enum ImportPlanText {
    /// "12 files, 1.4 GB: 4 at a time, the largest first."
    static func summary(_ items: [ParallelImport.Item], concurrency: ImportConcurrency) -> String {
        let total = items.reduce(Int64(0)) { $0 + $1.bytes }
        let together = concurrency.startingTogether(items)
        let pace = together <= 1 ? "one at a time" : "\(together) at a time, the largest first"
        return "\(items.count) files, \(total.fileSize): \(pace)."
    }

    /// Why that many: for the summary's help.
    static func explanation(_ concurrency: ImportConcurrency, connections: String) -> String {
        "PuggleDB imports up to \(concurrency.maxRunning) files at once: \(connections), and the Mac’s cores to read them. "
            + "Small files mostly wait on the round trips every file makes, so many run together; large ones keep the server busy, "
            + "so the files running together hold at most \(concurrency.byteBudget.fileSize) between them. A larger file runs alone. "
            + "Files going into the same place wait for the first of them when it empties or makes it."
    }
}

/// The files of an import of several in an Import sheet: each one's name, size and where it goes. The one selected
/// is the one the sheet's other settings and preview show.
struct ImportFilesSection: View {
    let rows: [ImportFileRow]
    @Binding var selection: UUID?
    /// `ImportPlanText.summary`.
    let summary: String
    let explanation: String
    /// What's set for each file, and what for all of them.
    let hint: String
    let add: () -> Void
    let remove: (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Files")
            List(selection: $selection) {
                ForEach(rows) { row in
                    HStack(spacing: 6) {
                        Image(systemName: row.problem == nil ? "doc.text" : "exclamationmark.triangle.fill")
                            .foregroundStyle(row.problem == nil ? Theme.accent : Theme.warning)
                            .frame(width: 14)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(row.name).font(.db(12)).lineLimit(1).truncationMode(.middle)
                            Text("→ " + (row.target.isEmpty ? "?" : row.target))
                                .font(.db(10.5)).foregroundStyle(Theme.textTertiary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength: 2)
                        if let size = row.size { Text(size.fileSize).font(.db(10.5)).foregroundStyle(Theme.textTertiary) }
                    }
                    .help(row.problem ?? row.name)
                    .tag(row.id)
                }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            .frame(height: min(CGFloat(rows.count) * 34 + 8, 190))
            HStack(spacing: 6) {
                Button("Add Files…", action: add)
                Button("Remove") { if let selection { remove(selection) } }
                    .disabled(selection == nil)
                Spacer()
            }
            .controlSize(.small)
            Text(summary)
                .font(.db(11)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                .help(explanation)
            Text(hint)
                .font(.db(10.5)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Where a file's columns go in a new table that another file of the import makes first.
nonisolated enum ImportFollowerMapping {
    /// The file's columns (by position) to the new table's: by name, to the column the first file's column of that
    /// name became (nil when it was left out); by position when no name matches at all, as for a file without a
    /// header. `first` is the first file's columns: each one's name in its file, and its name in the table (nil when
    /// left out). Names match scalar by scalar, so two whose names differ only in how an accent is written stay two; a
    /// name written the other way finds a column only when one alone matches.
    static func mapping(_ columns: [String], first: [(name: String, newName: String?)]) -> [String?] {
        var byName: [ScalarName: String?] = [:]
        for column in first where byName[ScalarName(column.name)] == nil { byName[ScalarName(column.name)] = column.newName }
        func found(_ name: String) -> String?? {
            if let exact = byName[ScalarName(name)] { return exact }
            let loose = first.filter { $0.name == name }
            return loose.count == 1 ? loose[0].newName : nil
        }
        if columns.contains(where: { found($0) != nil }) {
            return columns.map { found($0) ?? nil }
        }
        return columns.indices.map { first.indices.contains($0) ? first[$0].newName : nil }
    }
}
