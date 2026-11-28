import AppKit
import PuggleDBKit
import SwiftUI

/// Collection Statistics and Database Statistics: the main numbers in a grid, each index's size, and the whole reply
/// a click away.
@MainActor
enum StatisticsSheet {
    static func show(_ statistics: CollectionStatistics, over window: NSWindow?) {
        var rows: [(String, String)] = [
            ("Documents", statistics.count.formatted()),
            ("Data size", statistics.size.fileSize),
        ]
        if let average = statistics.averageObjectSize { rows.append(("Average document", average.fileSize)) }
        if let storage = statistics.storageSize { rows.append(("Storage size", storage.fileSize)) }
        if let free = statistics.freeStorageSize { rows.append(("Free for reuse", free.fileSize)) }
        rows.append(("Indexes", statistics.indexSizes.count.formatted()))
        if let indexSize = statistics.totalIndexSize { rows.append(("Index size", indexSize.fileSize)) }
        if statistics.isCapped {
            let limits = [statistics.maxSize.map { "\($0.fileSize)" }, statistics.maxDocuments.map { "\($0.formatted()) documents" }].compactMap { $0 }
            rows.append(("Capped", limits.isEmpty ? "Yes" : "At " + limits.joined(separator: " or ")))
        }
        let indexes = statistics.indexSizes.map { ($0.name, $0.bytes.fileSize) }
        present(title: "Statistics for \(statistics.namespace)", rows: rows, indexes: indexes, document: statistics.document, over: window)
    }

    static func show(_ statistics: DatabaseStatistics, over window: NSWindow?) {
        var rows: [(String, String)] = [
            ("Collections", statistics.collections.formatted()),
            ("Views", statistics.views.formatted()),
            ("Documents", statistics.objects.formatted()),
            ("Data size", statistics.dataSize.fileSize),
        ]
        if let average = statistics.averageObjectSize { rows.append(("Average document", Int64(average).fileSize)) }
        if let storage = statistics.storageSize { rows.append(("Storage size", storage.fileSize)) }
        rows.append(("Indexes", statistics.indexes.formatted()))
        if let indexSize = statistics.indexSize { rows.append(("Index size", indexSize.fileSize)) }
        if let total = statistics.totalSize { rows.append(("Total on disk", total.fileSize)) }
        if let used = statistics.fsUsedSize, let total = statistics.fsTotalSize, total > 0 {
            rows.append(("Disk", "\(used.fileSize) of \(total.fileSize) used"))
        }
        present(title: "Statistics for \(statistics.database)", rows: rows, indexes: [], document: statistics.document, over: window)
    }

    private static func present(title: String, rows: [(String, String)], indexes: [(String, String)], document: BSONDocument, over window: NSWindow?) {
        let closer = SheetCloser()
        let host = NSHostingController(rootView: StatisticsView(title: title, rows: rows, indexes: indexes, document: document, closer: closer))
        let sheet = NSWindow(contentViewController: host)
        sheet.title = title
        sheet.styleMask = [.titled, .closable, .resizable]
        closer.window = sheet
        if let window { window.beginSheet(sheet) } else { sheet.center(); sheet.makeKeyAndOrderFront(nil) }
    }
}

private struct StatisticsView: View {
    let title: String
    let rows: [(String, String)]
    let indexes: [(String, String)]
    let document: BSONDocument
    let closer: SheetCloser
    @State private var showsAll = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.db(15, .bold)).padding(16)
            Divider()
            if showsAll {
                CodeEditor(text: .constant(ShellSyntax.formatPretty(document)), isEditable: false, wraps: false)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                            ForEach(rows, id: \.0) { row in
                                GridRow {
                                    Text(row.0).font(.db(12)).foregroundStyle(Theme.textSecondary)
                                    Text(row.1).font(.db(13, .medium)).monospacedDigit()
                                }
                            }
                        }
                        if !indexes.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                SectionTitle("Index Sizes")
                                ForEach(indexes, id: \.0) { index in
                                    HStack {
                                        Text(index.0).font(.code(12))
                                        Spacer()
                                        Text(index.1).font(.db(12)).foregroundStyle(Theme.textSecondary).monospacedDigit()
                                    }
                                }
                            }
                        }
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Divider()
            HStack {
                Toggle("Show the Whole Reply", isOn: $showsAll).toggleStyle(.checkbox)
                Spacer()
                Button("Done") { closer.close() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(minWidth: 460, idealWidth: 500, minHeight: 380, idealHeight: 460)
    }
}
