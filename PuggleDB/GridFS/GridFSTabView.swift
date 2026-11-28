import AppKit
import PuggleDBKit
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// A GridFS bucket's tab: its files in a table, with search and sort above and the file commands in the header. Files
/// dragged in from the Finder are added; files dragged out are saved where they're dropped.
struct GridFSTabView: View {
    @Bindable var model: GridFSTabModel
    @State private var isDropTarget = false
    @State private var editingMetadata: GridFSFile?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            searchBar
            Divider()
            if let notice = model.notice {
                NoticeBar(text: notice.text, isError: notice.isError) { model.notice = nil }
                Divider()
            }
            ZStack {
                table
                if model.files.isEmpty && !model.isLoading {
                    EmptyStateView(symbol: "doc.on.doc", title: model.appliedFilter.isEmpty ? "No Files" : "No Match",
                                   message: model.appliedFilter.isEmpty
                                       ? (model.isReadOnly ? "This bucket holds no files." : "Drag files here from the Finder, or click Add Files, to store them in this bucket.")
                                       : "No file matches the search.",
                                   buttonTitle: model.appliedFilter.isEmpty && !model.isReadOnly ? "Add Files…" : nil) { model.chooseFilesToUpload() }
                        .allowsHitTesting(true)
                }
            }
            .overlay {
                if isDropTarget {
                    RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.accent, lineWidth: 2).background(Theme.dropTarget).padding(4)
                        .allowsHitTesting(false)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $isDropTarget) { providers in
                guard !model.isReadOnly else { return false }
                let group = DispatchGroup()
                let urls = LockedURLs()
                for provider in providers {
                    group.enter()
                    _ = provider.loadObject(ofClass: URL.self) { url, _ in
                        if let url { urls.append(url) }
                        group.leave()
                    }
                }
                group.notify(queue: .main) { model.upload(urls.all) }
                return true
            }
            Divider()
            footer
        }
        .background(Theme.surface)
        .quickLookPreview($model.quickLookURL)
        .sheet(item: $editingMetadata) { file in
            MetadataEditor(model: model, file: file) { editingMetadata = nil }
        }
        .onAppear { if model.files.isEmpty { model.load() } }
    }

    private var header: some View {
        ToolHeader(connection: model.connection, database: model.bucket.database, item: ("doc.on.doc", model.bucket.name), tool: "GridFS") {
            BarButton(title: "Add Files", symbol: "plus", help: "Add files to the bucket", isDisabled: model.isReadOnly) { model.chooseFilesToUpload() }
            BarButton(symbol: "square.and.arrow.down", help: "Save the selected files to disk", isDisabled: model.selection.isEmpty) { model.saveSelected() }
            BarButton(symbol: "eye", help: "Quick Look (Space)", isDisabled: model.selectedFiles.count != 1) {
                if let file = model.selectedFiles.first { model.quickLook(file) }
            }
            BarButton(symbol: "pencil", help: "Rename the selected file", isDisabled: model.selectedFiles.count != 1 || model.isReadOnly) {
                if let file = model.selectedFiles.first { model.rename(file) }
            }
            BarButton(symbol: "curlybraces", help: "Edit the selected file’s metadata", isDisabled: model.selectedFiles.count != 1 || model.isReadOnly) {
                editingMetadata = model.selectedFiles.first
            }
            BarButton(symbol: "trash", help: "Delete the selected files", isDisabled: model.selection.isEmpty || model.isReadOnly) { model.deleteSelected() }
            BarDivider()
            BarButton(symbol: "arrow.clockwise", help: "Refresh") { model.load() }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Picker("Search", selection: $model.search.field) {
                ForEach(GridFSSearch.Field.allCases, id: \.self) { field in Text(field.displayName).tag(field) }
            }
            .labelsHidden()
            .fixedSize()
            TextField(placeholder, text: $model.search.text)
                .textFieldStyle(.roundedBorder)
                .onSubmit { model.applySearch() }
            Button("Search") { model.applySearch() }
            if !model.appliedFilter.isEmpty {
                Button("Show All") { model.clearSearch() }
            }
            Divider().frame(height: 16)
            Picker("Sort by", selection: $model.sort) {
                ForEach(GridFSTabModel.SortField.allCases) { field in Text(field.rawValue).tag(field) }
            }
            .fixedSize()
            .onChange(of: model.sort) { _, _ in model.sortChanged() }
            IconButton(symbol: model.ascending ? "arrow.up" : "arrow.down", help: model.ascending ? "Ascending" : "Descending", size: 24) {
                model.ascending.toggle()
                model.sortChanged()
            }
        }
        .font(.db(12))
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Theme.bar)
    }

    private var placeholder: String {
        switch model.search.field {
        case .filename: "Part of a name"
        case .id: "An ObjectId's hex, or a value"
        case .contentType: "image/png, pdf…"
        case .uploadedBefore, .uploadedAfter: "2024-03-01"
        case .smallerThan, .largerThan: "200 KB, 1.5 MB…"
        case .md5: "The MD5 in hex"
        }
    }

    private var table: some View {
        Table(of: GridFSFile.self, selection: $model.selection) {
            TableColumn("Name") { file in
                HStack(spacing: 6) {
                    Image(nsImage: Self.icon(for: file)).resizable().frame(width: 16, height: 16)
                    Text(file.filename).lineLimit(1).truncationMode(.middle)
                }
            }
            .width(min: 160, ideal: 240)
            TableColumn("Size") { file in
                Text(file.length.fileSize).monospacedDigit().foregroundStyle(Theme.textSecondary)
            }
            .width(min: 60, ideal: 80)
            TableColumn("Type") { file in
                Text(file.contentType ?? "—").foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            .width(min: 80, ideal: 130)
            TableColumn("Uploaded") { file in
                Text(file.uploadDate.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "—").foregroundStyle(Theme.textSecondary)
            }
            .width(min: 110, ideal: 150)
            TableColumn("Metadata") { file in
                Text(metadataSummary(file)).font(.code(11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            .width(min: 80, ideal: 120)
            TableColumn("ID") { file in
                Text(CopyText.rawValue(file.id) ?? ShellSyntax.format(file.id)).font(.code(11)).foregroundStyle(Theme.textTertiary).lineLimit(1)
            }
            .width(min: 80, ideal: 150)
        } rows: {
            ForEach(model.files) { file in
                TableRow(file)
                    .itemProvider { itemProvider(for: file) }
            }
        }
        .font(.db(12))
        .contextMenu(forSelectionType: BSONValue.self) { ids in
            let files = model.files.filter { ids.contains($0.id) }
            if files.count == 1, let file = files.first {
                Button("Quick Look") { model.quickLook(file) }
                Button("Save to Disk…") { model.selection = ids; model.saveSelected() }
                Divider()
                Button("Rename…") { model.rename(file) }.disabled(model.isReadOnly)
                Button("Edit Metadata…") { editingMetadata = file }.disabled(model.isReadOnly)
                Button("Copy ID") { model.copyID(file) }
                Divider()
                Button("Delete…") { model.selection = ids; model.deleteSelected() }.disabled(model.isReadOnly)
            } else if !files.isEmpty {
                Button("Save \(files.count) Files to Disk…") { model.selection = ids; model.saveSelected() }
                Button("Delete \(files.count) Files…") { model.selection = ids; model.deleteSelected() }.disabled(model.isReadOnly)
            } else {
                Button("Add Files…") { model.chooseFilesToUpload() }.disabled(model.isReadOnly)
                Button("Refresh") { model.load() }
            }
        } primaryAction: { ids in
            if ids.count == 1, let file = model.files.first(where: { ids.contains($0.id) }) { model.quickLook(file) }
        }
        .onKeyPress(.space) {
            guard model.selectedFiles.count == 1, let file = model.selectedFiles.first else { return .ignored }
            if model.quickLookURL != nil { model.quickLookURL = nil } else { model.quickLook(file) }
            return .handled
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if model.isLoading || model.isPreparingQuickLook { ProgressView().controlSize(.small) }
            Text(model.selection.isEmpty ? model.pageText : "\(model.selection.count) of \(model.pageText) selected")
                .font(.db(11.5)).foregroundStyle(Theme.textSecondary)
            Spacer()
            IconButton(symbol: "chevron.left", help: "Previous Page", size: 24, isDisabled: model.pagination.pageIndex == 0) { model.previousPage() }
            IconButton(symbol: "chevron.right", help: "Next Page", size: 24, isDisabled: !model.canGoForward) { model.nextPage() }
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(Theme.bar)
    }

    private func metadataSummary(_ file: GridFSFile) -> String {
        guard let metadata = file.metadata, !metadata.isEmpty else { return "" }
        return ShellSyntax.format(.document(metadata))
    }

    /// The Finder's icon for the file's kind.
    static func icon(for file: GridFSFile) -> NSImage {
        let type = UTType(filenameExtension: (file.filename as NSString).pathExtension)
            ?? file.contentType.flatMap { UTType(mimeType: $0) } ?? .data
        return NSWorkspace.shared.icon(for: type)
    }

    /// Dragging a file out promises its contents: it's downloaded when it's dropped.
    private func itemProvider(for file: GridFSFile) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = GridFSTabModel.safeName(file.filename)
        let type = UTType(filenameExtension: (file.filename as NSString).pathExtension) ?? .data
        let bucket = model.bucket
        provider.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { completion in
            let completion = UncheckedSendable(completion)
            Task {
                do {
                    let url = try await GridFSTabModel.temporaryCopy(of: file, from: bucket)
                    completion.value(url, false, nil)
                } catch {
                    completion.value(nil, false, error)
                }
            }
            return nil
        }
        return provider
    }
}

/// Collects the URLs dropped files resolve to, from the item providers' threads.
nonisolated private final class LockedURLs: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []

    func append(_ url: URL) {
        lock.lock()
        urls.append(url)
        lock.unlock()
    }

    var all: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return urls
    }
}

/// A value carried across a concurrency boundary the compiler can't see is safe: a completion handler called once.
nonisolated struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value

    init(_ value: Value) {
        self.value = value
    }
}

/// Edits a GridFS file's metadata as shell syntax.
private struct MetadataEditor: View {
    let model: GridFSTabModel
    let file: GridFSFile
    let close: () -> Void
    @State private var text = ""
    @State private var problem: String?
    @State private var isSaving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Metadata of “\(file.filename)”").font(.db(14, .semibold))
            Text("A document in shell syntax. Leave it empty to remove the metadata.").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
            CodeEditor(text: $text)
                .frame(minHeight: 220)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.divider))
            if let problem {
                Text(problem).font(.db(11.5)).foregroundStyle(Theme.danger)
            }
            HStack {
                Spacer()
                if isSaving { ProgressView().controlSize(.small) }
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button("Save") { save() }.keyboardShortcut(.return, modifiers: .command).disabled(isSaving)
            }
        }
        .padding(18)
        .frame(width: 520, height: 400)
        .onAppear { text = file.metadata.map(ShellSyntax.formatPretty) ?? "{\n  \n}" }
    }

    private func save() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let metadata: BSONDocument?
        if trimmed.isEmpty {
            metadata = nil
        } else {
            do {
                metadata = try ShellSyntax.parseDocument(trimmed)
            } catch {
                problem = "The metadata isn’t a document in shell syntax: \(error.localizedDescription)"
                return
            }
        }
        isSaving = true
        Task {
            defer { isSaving = false }
            if let failure = await model.setMetadata(metadata, of: file) { problem = failure } else { close() }
        }
    }
}
