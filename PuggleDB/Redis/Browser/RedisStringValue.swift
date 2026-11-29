import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

/// A string key's value: its first 5,000 bytes (or all of it, after Load Whole Value) in the window's format, saved
/// to a file in chunks, and edited in the format's text with the key's time to live kept (`RedisStringKey.set`).
@Observable
final class RedisStringValueModel: RedisCoreValueModel {
    let context: RedisKeyContext
    /// The bytes read: the start of a long value, or all of it.
    private(set) var bytes = Data()
    /// The value's whole length in bytes.
    private(set) var length = 0
    private(set) var isLoading = false
    /// What went wrong reading or saving.
    var problem: String?
    /// The value as shown: in the window's format when it's whole, else its start as Unicode text.
    private(set) var formatted: RedisFormattedValue?
    /// Whether the value is being edited, and its text.
    private(set) var isEditing = false
    var editText = ""
    private(set) var isSaving = false
    /// How far Save Value to File… has got, from 0 to 1, while it runs.
    private(set) var fileProgress: Double?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var fileTask: Task<Void, Never>?

    init(context: RedisKeyContext) {
        self.context = context
        load()
    }

    var isComplete: Bool { bytes.count >= length }
    private var service: RedisStringKey? {
        context.session.map { RedisStringKey(session: $0, database: context.database, key: context.key) }
    }

    // MARK: Reading

    /// Reads the start of the value (or all of it, when it was loaded whole before).
    func load() {
        guard let service else { return }
        let whole = !bytes.isEmpty && isComplete && length > RedisStringKey.previewLength
        isLoading = true
        task?.cancel()
        task = Task { [weak self] in
            do {
                if whole {
                    let data = try await service.value()
                    self?.loaded(data, length: data.count)
                } else {
                    let preview = try await service.preview()
                    self?.loaded(preview.bytes, length: preview.length)
                }
            } catch {
                self?.failed(error)
            }
        }
    }

    /// Load Whole Value: all of a long value, however long.
    func loadWhole() {
        guard let service, !isComplete else { return }
        isLoading = true
        task?.cancel()
        task = Task { [weak self] in
            do {
                let data = try await service.value()
                self?.loaded(data, length: data.count)
            } catch {
                self?.failed(error)
            }
        }
    }

    private func loaded(_ data: Data, length: Int) {
        bytes = data
        self.length = length
        isLoading = false
        problem = nil
        reformat()
        context.connection.workspace?.inspector.tips.noteKey(.stringLoaded(key: context.key.bytes, value: data), on: context.connection)
    }

    private func failed(_ error: any Error) {
        isLoading = false
        if case RedisKeyError.keyNotFound = error {
            context.changed(.deleted)
            return
        }
        problem = context.message(for: error)
    }

    /// Shows the value in the window's format: a value that isn't whole shows its start as Unicode text, and a big one
    /// is formatted off the main thread.
    private func reformat() {
        let format = isComplete ? context.format : .unicode
        let compression = context.compression
        let data = bytes
        if data.count < 256 * 1024 {
            formatted = format.decode(data, role: .value, compression: compression)
            return
        }
        Task { [weak self] in
            let value = await Self.decodeOffMain(data, format: format, compression: compression)
            guard let self, self.bytes == data else { return }
            formatted = value
        }
    }

    @concurrent
    nonisolated private static func decodeOffMain(_ data: Data, format: RedisValueFormat, compression: RedisCompression) async -> RedisFormattedValue {
        format.decode(data, role: .value, compression: compression)
    }

    func reload() { load() }

    func formatChanged() {
        // While the value is being read, the read formats it when it comes, in the format chosen by then: formatting
        // now would show the bytes not read yet as an empty value that can't be read.
        guard !isEditing, !isLoading else { return }
        reformat()
    }

    func close() {
        task?.cancel()
        fileTask?.cancel()
    }

    // MARK: Editing

    /// Why the value can't be edited now, for the Edit button's tooltip; nil when it can.
    var whyNotEditable: String? {
        if !isComplete { return "Load the whole value to edit it: only its first 5,000 bytes are shown." }
        return RedisValueEditing.whyNotEditable(bytes, role: .value, context: context)
    }

    /// Edit Value (⌘E): the value's text in the window's format, after its checks.
    func beginEditing() {
        guard !isEditing, whyNotEditable == nil else {
            if let reason = whyNotEditable { tell("This value can’t be edited.", reason, over: redisPresentingWindow(context.hostWindow)) }
            return
        }
        Task {
            guard let text = await RedisValueEditing.editText(for: bytes, role: .value, context: context) else { return }
            editText = text
            isEditing = true
        }
    }

    func cancelEditing() {
        isEditing = false
        problem = nil
        reformat()
    }

    /// Saves the edited text as the format writes it, keeping the key's time to live.
    func save() {
        guard isEditing, let service else { return }
        let text = editText
        Task {
            guard let data = await RedisValueEditing.bytes(for: text, context: context) else { return }
            guard await context.confirm(.edit, "Save the value of “\(context.key.quotedForMessage)”?",
                                        "Its new value will replace the old one.", "Save") else { return }
            isSaving = true
            defer { isSaving = false }
            do {
                try await service.set(data)
                isEditing = false
                problem = nil
                loaded(data, length: data.count)
                context.changed(.valueChanged)
            } catch {
                problem = context.message(for: error)
            }
        }
    }

    // MARK: Saving to a file

    /// Save Value to File…: the value's bytes written to a file a chunk at a time, so a big value never sits in memory.
    func saveToFile() {
        guard let service, fileTask == nil else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = Self.fileName(for: context.key)
        panel.canCreateDirectories = true
        panel.message = "The value’s bytes are written as they are stored."
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.write(service: service, to: url)
        }
        if let window = context.hostWindow { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
    }

    private func write(service: RedisStringKey, to url: URL) {
        fileProgress = 0
        let total = max(length, 1)
        fileTask = Task { [weak self] in
            do {
                guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                    throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: url.path])
                }
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                let written = Counter()
                try await service.read { chunk in
                    try handle.write(contentsOf: chunk)
                    let done = written.add(chunk.count)
                    await MainActor.run { self?.fileProgress = min(Double(done) / Double(total), 1) }
                }
                self?.fileFinished(nil)
            } catch {
                self?.fileFinished(error)
            }
        }
    }

    private func fileFinished(_ error: (any Error)?) {
        fileProgress = nil
        fileTask = nil
        if let error, let message = context.message(for: error) { problem = "The value couldn’t be saved to the file: " + message }
    }

    /// A file name for a key's value: its name with what can't be in a file name replaced.
    static func fileName(for key: RedisKey) -> String {
        let name = key.text.map { "/:\\".contains($0) ? "_" : $0 }
        return String(name.prefix(120)).isEmpty ? "value" : String(name.prefix(120))
    }

    // MARK: The Value menu

    func canPerform(_ command: RedisValueCommand) -> Bool {
        switch command {
        case .editValue: !isEditing && !isLoading && whyNotEditable == nil
        case .copyValue: formatted != nil
        case .loadWholeValue: !isComplete && !isLoading
        case .saveValueToFile: context.session != nil && fileTask == nil
        case .addElement, .deleteElements: false
        }
    }

    func perform(_ command: RedisValueCommand) {
        switch command {
        case .editValue: beginEditing()
        case .copyValue: copyValue()
        case .loadWholeValue: loadWhole()
        case .saveValueToFile: saveToFile()
        case .addElement, .deleteElements: break
        }
    }

    /// Copy Value: the value as it's shown (a tree as pretty JSON, a date as the app writes it).
    func copyValue() {
        guard let formatted else { return }
        if case .date(let timestamp) = formatted.content, let settings = context.connection.workspace?.app.settings {
            copyToPasteboard(settings.redisTimestamp(timestamp.date))
        } else {
            copyToPasteboard(formatted.copyText)
        }
    }
}

/// Bytes counted across chunks handed over on another thread.
nonisolated private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0

    func add(_ count: Int) -> Int {
        lock.withLock {
            total += count
            return total
        }
    }
}

/// A string's value, with Edit, Copy, Load Whole Value and Save Value to File… above it.
struct RedisStringValueView: View {
    let model: RedisStringValueModel
    let app: AppModel

    var body: some View {
        VStack(spacing: 0) {
            bar
            Divider()
            if let problem = model.problem {
                NoticeBar(text: problem) { model.problem = nil }
            }
            if model.isEditing {
                RedisTextEditor(text: Binding(get: { model.editText }, set: { model.editText = $0 }), accessibilityLabel: "Value")
                Divider()
                HStack {
                    Text("Editing as \(model.context.format.displayName). The key’s time to live is kept.")
                        .font(.db(11.5)).foregroundStyle(Theme.textSecondary)
                    Spacer()
                    if model.isSaving { ProgressView().controlSize(.small) }
                    Button("Cancel") { model.cancelEditing() }
                        .keyboardShortcut(.cancelAction)
                    Button("Save") { model.save() }
                        .keyboardShortcut(.return, modifiers: .command)
                        .buttonStyle(.borderedProminent)
                        .help("Save (⌘Return)")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            } else if let formatted = model.formatted {
                if !model.isComplete {
                    RedisValueNote(symbol: "text.append",
                                   text: "Showing the first \(RedisStringKey.previewLength.formatted()) bytes of \(Int64(model.length).fileSize), as Unicode text. "
                                       + "Load the whole value to see it in another format or to edit it.")
                }
                if model.bytes.isEmpty, model.isComplete {
                    EmptyStateView(symbol: "text.quote", title: "Empty", message: "This string holds no bytes.")
                } else {
                    RedisFormattedValueView(value: formatted, settings: app.settings)
                }
            } else if model.isLoading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Spacer()
            }
        }
    }

    private var bar: some View {
        HStack(spacing: 6) {
            Text(model.context.format.displayName)
                .font(.db(11.5))
                .foregroundStyle(Theme.textSecondary)
                .help("Change the format in Value ▸ Format.")
            if let progress = model.fileProgress {
                ProgressView(value: progress).frame(width: 90).controlSize(.small)
                Text("Saving to file…").font(.db(11.5)).foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            if !model.isComplete {
                BarButton(title: "Load Whole Value", symbol: "arrow.down.circle", help: "Read all \(Int64(model.length).fileSize) of the value") {
                    model.loadWhole()
                }
            }
            BarButton(symbol: "square.and.arrow.down", help: "Save Value to File…", isDisabled: !model.canPerform(.saveValueToFile)) {
                model.saveToFile()
            }
            BarButton(symbol: "doc.on.doc", help: "Copy Value (⌥⌘C)", isDisabled: model.formatted == nil) { model.copyValue() }
            BarButton(title: "Edit", symbol: "pencil", help: model.whyNotEditable ?? "Edit Value (⌘E)",
                      isDisabled: model.isEditing || model.whyNotEditable != nil) {
                model.beginEditing()
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(Theme.bar)
    }
}
