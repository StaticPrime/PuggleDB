import AppKit
import PuggleDBKit
import SwiftUI
import UniformTypeIdentifiers

// What every connection editor is made of, whatever the kind of database: the header (with the connection's tags) and
// the footer, the form's rows and notes, From URI / To URI, the SSH and Proxy tabs, and Test Connection's sheet.

// MARK: - Header and footer

/// The top of a connection editor: its title, the connection's name and color, the folder it's in, and its tags.
struct ConnectionEditorHeader: View {
    let title: String
    @Binding var name: String
    @Binding var color: ConnectionColor
    @Binding var folderID: UUID?
    let folders: [ConnectionFolder]
    /// The connection's tags, when the editor shows them.
    var tags: Binding<[ConnectionTag]>?
    /// Tags the library's other connections have, offered to add.
    var tagSuggestions: [ConnectionTag] = []
    /// Shown in the name field while it's empty: the name a connection saved without one gets, in an editor that names it.
    var namePlaceholder = "Connection name"

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.db(15, .bold))
            HStack(spacing: 10) {
                Text("Name:").font(.db(12.5)).frame(width: 60, alignment: .trailing)
                TextField(namePlaceholder, text: $name)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Connection name")
                ColorSwatches(color: $color)
            }
            HStack(spacing: 10) {
                Text("Folder:").font(.db(12.5)).frame(width: 60, alignment: .trailing)
                Picker("Folder", selection: $folderID) {
                    Text("Top Level").tag(UUID?.none)
                    ForEach(folders) { folder in
                        Text(folder.name).tag(UUID?.some(folder.id))
                    }
                }
                .labelsHidden()
                .fixedSize()
                Spacer()
            }
            if let tags {
                HStack(alignment: .top, spacing: 10) {
                    Text("Tags:").font(.db(12.5)).frame(width: 60, alignment: .trailing).padding(.top, 3)
                    TagsEditor(tags: tags, suggestions: tagSuggestions)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }
}

// MARK: - Tags

/// Reads a tag typed as “key: value” by the rules every connection's tags follow: a key of at most 64 characters and a
/// value of at most 128, both of letters, digits, spaces and `- _ . + @ :` (the key without the colon), in lower case,
/// and at most one tag with each key on a connection.
enum ConnectionTagInput {
    /// Why typed text isn't a tag, in a sentence.
    struct Problem: Error, Equatable {
        let message: String
    }

    /// What a key and a value may hold besides letters and digits.
    static let punctuation: Set<Character> = [" ", "-", "_", ".", "+", "@", ":"]

    /// Keys the tags editor offers to start a tag with.
    static let commonKeys = ["env", "team", "owner", "app", "region"]

    /// The tag `text` makes (“Env: Production ” is env: production), or why it can't be one, given the connection's
    /// other tags.
    static func tag(from text: String, besides tags: [ConnectionTag]) -> Result<ConnectionTag, Problem> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(Problem(message: "Type a tag as a key and a value, like env: production.")) }
        guard let colon = trimmed.firstIndex(of: ":") else {
            return .failure(Problem(message: "Type a tag as a key and a value with a colon between them, like env: production."))
        }
        let key = trimmed[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        let value = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces).lowercased()
        guard !key.isEmpty else { return .failure(Problem(message: "A tag needs a key before its colon: env, in env: production.")) }
        guard !value.isEmpty else { return .failure(Problem(message: "A tag needs a value after its colon: production, in env: production.")) }
        guard key.count <= ConnectionTag.maxKeyLength else {
            return .failure(Problem(message: "A tag’s key is at most \(ConnectionTag.maxKeyLength) characters; this one has \(key.count)."))
        }
        guard value.count <= ConnectionTag.maxValueLength else {
            return .failure(Problem(message: "A tag’s value is at most \(ConnectionTag.maxValueLength) characters; this one has \(value.count)."))
        }
        if let character = (key + value).first(where: { !($0.isLetter || $0.isNumber || punctuation.contains($0)) }) {
            return .failure(Problem(message: "A tag can’t hold “\(character)”: use letters, digits, spaces and - _ . + @ :."))
        }
        if let existing = tags.first(where: { $0.key == key }) {
            return .failure(Problem(message: "This connection is tagged \(existing) already. Remove that tag to give \(key) another value."))
        }
        return .success(ConnectionTag(key: key, value: value))
    }

    /// The tags the library's other connections have and this one doesn't, each once, in order.
    static func suggestions(from connections: [SavedConnection], excluding id: ConnectionProfile.ID) -> [ConnectionTag] {
        Array(Set(connections.filter { $0.id != id }.flatMap(\.tags))).sorted()
    }
}

/// A connection's tags as capsules, each with a button that removes it, and a field to add one: “env: production”, then
/// Return. Text is lower-cased as it's typed. The tag button offers the tags other connections have, and keys to start
/// one with.
struct TagsEditor: View {
    @Binding var tags: [ConnectionTag]
    /// Tags the library's other connections have.
    let suggestions: [ConnectionTag]
    @State private var text = ""
    @State private var problem: String?
    /// Changed to put the keyboard in the field.
    @State private var focusRequest = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            FlowLayout(spacing: 5, lineSpacing: 5) {
                ForEach(tags, id: \.self) { tag in
                    TagCapsule(tag: tag) { remove(tag) }
                }
                InlineEntryField(text: $text, placeholder: tags.isEmpty ? "Add a tag, like env: production" : "Add a tag", focusRequest: focusRequest, submit: add)
                    .frame(width: tags.isEmpty ? 200 : 120)
                    .onChange(of: text) { _, _ in problem = nil }
                if !offeredTags.isEmpty || !offeredKeys.isEmpty {
                    suggestionMenu
                }
            }
            if let problem {
                Text(problem).font(.db(11)).foregroundStyle(Theme.danger).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Other connections' tags this one could have: none whose key it has already.
    private var offeredTags: [ConnectionTag] {
        suggestions.filter { suggestion in !tags.contains { $0.key == suggestion.key } }
    }

    /// Common keys this connection has no tag for, and no other connection's tags offer.
    private var offeredKeys: [String] {
        ConnectionTagInput.commonKeys.filter { key in !tags.contains { $0.key == key } && !offeredTags.contains { $0.key == key } }
    }

    private var suggestionMenu: some View {
        Menu {
            if !offeredTags.isEmpty {
                Section("On Other Connections") {
                    ForEach(offeredTags, id: \.self) { tag in
                        Button(tag.description) { insert(tag) }
                    }
                }
            }
            if !offeredKeys.isEmpty {
                Section("Start a Tag") {
                    ForEach(offeredKeys, id: \.self) { key in
                        Button("\(key): …") {
                            text = key + ": "
                            focusRequest += 1
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "tag", describedAs: "Suggested tags")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Add a tag another connection has, or start one")
        .accessibilityLabel("Suggested tags")
    }

    /// Adds the typed tag, or says why it can't be one.
    private func add() {
        switch ConnectionTagInput.tag(from: text, besides: tags) {
        case .success(let tag):
            insert(tag)
            text = ""
        case .failure(let failure):
            // Return in an empty field does nothing.
            problem = text.trimmingCharacters(in: .whitespaces).isEmpty ? nil : failure.message
        }
    }

    private func insert(_ tag: ConnectionTag) {
        guard !tags.contains(where: { $0.key == tag.key }) else { return }
        tags.append(tag)
        problem = nil
    }

    private func remove(_ tag: ConnectionTag) {
        tags.removeAll { $0 == tag }
    }
}

extension Image {
    /// An SF Symbol that VoiceOver calls `name`, for an icon menu's label. SwiftUI labels an icon menu with what its icon
    /// shows ("tag") and gives the name `.accessibilityLabel` gives it to its title; with this icon both are the name.
    init(systemName: String, describedAs name: String) {
        if let image = NSImage(systemSymbolName: systemName, accessibilityDescription: name) {
            self.init(nsImage: image)
        } else {
            self.init(systemName: systemName)
        }
    }
}

/// A tag as a small capsule, “env: production”, with a button that removes it when `remove` is given.
struct TagCapsule: View {
    let tag: ConnectionTag
    var fontSize: CGFloat = 11
    var remove: (() -> Void)?

    var body: some View {
        HStack(spacing: 4) {
            (Text(tag.key + ": ").foregroundStyle(Theme.onFieldChip.opacity(0.75)) + Text(tag.value).foregroundStyle(Theme.onFieldChip))
                .font(.db(fontSize))
                .lineLimit(1)
            if let remove {
                Button(action: remove) {
                    Image(systemName: "xmark")
                        .font(.system(size: fontSize - 4, weight: .bold))
                        .foregroundStyle(Theme.onFieldChip.opacity(0.8))
                        .frame(width: 12, height: 12)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Remove this tag")
                .accessibilityLabel("Remove the tag \(tag.description)")
            }
        }
        .padding(.leading, 7)
        .padding(.trailing, remove == nil ? 7 : 4)
        .padding(.vertical, 2)
        .background(Capsule().fill(Theme.fieldChip))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Tag \(tag.description)")
    }
}

/// Lays its views out in rows, left to right, starting a new row when one is full, each view centered in its row:
/// tags, say.
struct FlowLayout: Layout {
    var spacing: CGFloat = 5
    var lineSpacing: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let lines = lines(for: proposal.width ?? .infinity, subviews: subviews)
        let width = lines.map { line in line.reduce(0) { $0 + $1.size.width } + spacing * CGFloat(max(line.count - 1, 0)) }.max() ?? 0
        let height = lines.reduce(0) { $0 + ($1.map(\.size.height).max() ?? 0) } + lineSpacing * CGFloat(max(lines.count - 1, 0))
        return CGSize(width: proposal.width.map { min($0, width) } ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for line in lines(for: bounds.width, subviews: subviews) {
            let height = line.map(\.size.height).max() ?? 0
            var x = bounds.minX
            for item in line {
                subviews[item.index].place(at: CGPoint(x: x, y: y + (height - item.size.height) / 2), proposal: ProposedViewSize(item.size))
                x += item.size.width + spacing
            }
            y += height + lineSpacing
        }
    }

    /// The views in rows no wider than `width` (a view wider than that has a row of its own).
    private func lines(for width: CGFloat, subviews: Subviews) -> [[(index: Int, size: CGSize)]] {
        var lines: [[(index: Int, size: CGSize)]] = [[]]
        var x: CGFloat = 0
        for (index, view) in subviews.enumerated() {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                lines.append([])
                x = 0
            }
            lines[lines.count - 1].append((index, size))
            x += size.width + spacing
        }
        return lines.filter { !$0.isEmpty }
    }
}

/// A small text field whose Return adds what's typed (a tag, a key delimiter) rather than pressing the sheet's default
/// button, with what's typed lower-cased as it's typed when `lowercases` is set.
struct InlineEntryField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    /// What VoiceOver calls the field.
    var accessibilityName = "Add a tag"
    var lowercases = true
    /// Changed to put the keyboard in the field.
    var focusRequest = 0
    let submit: () -> Void

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.placeholderString = placeholder
        field.font = .systemFont(ofSize: 12)
        field.controlSize = .small
        field.bezelStyle = .roundedBezel
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.delegate = context.coordinator
        field.setAccessibilityLabel(accessibilityName)
        // The cell is the element VoiceOver finds in a SwiftUI view.
        field.cell?.setAccessibilityLabel(accessibilityName)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        field.placeholderString = placeholder
        if context.coordinator.focusRequest != focusRequest {
            context.coordinator.focusRequest = focusRequest
            DispatchQueue.main.async {
                guard let window = field.window else { return }
                window.makeFirstResponder(field)
                field.currentEditor()?.selectedRange = NSRange(location: field.stringValue.utf16.count, length: 0)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: InlineEntryField
        var focusRequest: Int

        init(_ parent: InlineEntryField) {
            self.parent = parent
            focusRequest = parent.focusRequest
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            let typed = parent.lowercases ? field.stringValue.lowercased() : field.stringValue
            if typed != field.stringValue {
                let selection = field.currentEditor()?.selectedRange
                field.stringValue = typed
                if let selection { field.currentEditor()?.selectedRange = selection }
            }
            parent.text = typed
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
            parent.text = parent.lowercases ? textView.string.lowercased() : textView.string
            parent.submit()
            return true
        }
    }
}

/// What's missing or wrong with the settings, in red, above the editor's footer.
struct ConnectionEditorProblem: View {
    let text: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger)
            Text(text).font(.db(12)).foregroundStyle(Theme.danger)
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 6)
    }
}

/// Why a saved connection's passwords and keys couldn't be read from the keychain, and what saving does then, above the
/// editor's footer, with Try Again.
struct ConnectionEditorSecretsProblem: View {
    let text: String
    let tryAgain: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "key.slash").foregroundStyle(Theme.warning)
                .accessibilityHidden(true)
            Text(text).font(.db(12)).foregroundStyle(Theme.textPrimary).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Try Again", action: tryAgain)
                .controlSize(.small)
                .help("Read the saved passwords and keys from your keychain again")
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 6)
    }

    /// What it says when reading them failed.
    static func text(for error: any Error) -> String {
        OpenConnection.message(error) + " Saving keeps the passwords and keys stored there, except any typed here."
    }
}

/// The bottom of a connection editor: Test Connection, then Cancel, Save and Save & Connect.
struct ConnectionEditorFooter: View {
    let canSave: Bool
    let test: () -> Void
    let cancel: () -> Void
    /// Saves the settings, then connects when `connect` is set.
    let save: (_ connect: Bool) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: test) {
                Label("Test Connection", systemImage: "bolt.horizontal")
            }
            Spacer()
            Button("Cancel", action: cancel)
                .keyboardShortcut(.cancelAction)
            Button("Save") { save(false) }
                .disabled(!canSave)
            Button("Save & Connect") { save(true) }
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
        }
        .padding(.horizontal, 16)
        .frame(height: 50)
    }
}

/// The connection's color: a row of swatches, the chosen one ringed.
struct ColorSwatches: View {
    @Binding var color: ConnectionColor

    var body: some View {
        HStack(spacing: 5) {
            ForEach(ConnectionColor.allCases) { option in
                Button {
                    color = option
                } label: {
                    Circle()
                        .fill(Theme.connectionColor(option) ?? .gray)
                        .frame(width: 14, height: 14)
                        .overlay(Circle().strokeBorder(Theme.textPrimary, lineWidth: option == color ? 2 : 0).padding(-3))
                        .padding(3)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(option.displayName)
                .accessibilityLabel(option.displayName)
                .accessibilityAddTraits(option == color ? .isSelected : [])
            }
        }
        .help("The connection’s color, shown beside it in the tree and on its tabs: red for production, say")
    }
}

// MARK: - Fitting the window

extension EnvironmentValues {
    /// The tallest a sheet over a database window may be: the window's content under its toolbar, less a margin
    /// (`ConnectionManagerState.heightLimit`); nil where nothing limits it. The Connection Manager's pages and the sheets
    /// that open over them keep to it, their scrolling parts shorter, so their buttons stay in the window.
    nonisolated var sheetHeightLimit: CGFloat? {
        get { self[SheetHeightLimitKey.self] }
        set { self[SheetHeightLimitKey.self] = newValue }
    }
}

private nonisolated struct SheetHeightLimitKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

/// The height of a sheet's scrolling part. With room, it's the part's own height, kept between `minimum` and `maximum`
/// (taller, up to `maximum`, when `grows` and the sheet is made taller). On a window too short for the whole sheet, it's
/// what's left above what's under it, down to 80 points, and scrolls: the sheet's buttons and its bottom margin stay in
/// the window.
struct SheetScrollHeight: Layout {
    var minimum: CGFloat = 0
    var maximum: CGFloat = .infinity
    var grows = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let part = subviews.first else { return .zero }
        let own = part.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        let asked = min(max(own.height, minimum), maximum)
        let height = proposal.height.map { min(max($0, 80), grows ? maximum : asked) } ?? asked
        return CGSize(width: proposal.width ?? own.width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

extension View {
    /// A connection editor's tabs, which scroll: as tall as the tab, from 330 to 460 points (so no editor's sheet is
    /// taller than 704), and less on a window too short for that.
    func editorTabsHeight() -> some View {
        SheetScrollHeight(minimum: 330, maximum: 460, grows: true) { self }
    }

    /// A part of a sheet that scrolls only on a window too short for the whole sheet. The scrolling reaches 4 points past
    /// the part, into the space around it, so a focus ring at the part's edge isn't cut off.
    func scrollsWhenShort() -> some View {
        SheetScrollHeight { ScrollView { self.frame(maxWidth: .infinity, alignment: .leading).padding(4) }.padding(-4) }
    }

    /// A sheet that opens over the Connection Manager, or one AppKit shows with the limit given it, no taller than its
    /// window allows (`sheetHeightLimit`).
    func fitsSheetHeightLimit() -> some View {
        modifier(SheetHeightLimitFrame())
    }
}

private struct SheetHeightLimitFrame: ViewModifier {
    @Environment(\.sheetHeightLimit) private var limit

    func body(content: Content) -> some View {
        content.frame(maxHeight: limit, alignment: .top)
    }
}

extension NSWindow {
    /// The `sheetHeightLimit` of a titled sheet AppKit shows over this window, or over the sheets on it, which doesn't
    /// take it from the Connection Manager: the content, under its toolbar, of the window they all hang from, less
    /// `ConnectionManager.marginBelow` and a titled window's frame.
    var sheetHeightLimit: CGFloat {
        var window = self
        while let parent = window.sheetParent { window = parent }
        let frame = NSWindow.frameRect(forContentRect: .zero, styleMask: .titled).height
        return max(0, window.contentLayoutRect.height - ConnectionManager.marginBelow - frame)
    }
}

/// The `sheetHeightLimit` of a titled sheet AppKit shows over a window, kept as the window the sheets hang from is
/// resized while it's up: `limiting(_:)` gives the sheet's view the limit, and `stop()` ends it once the sheet has
/// closed.
@Observable
final class SheetHeightLimitFollower {
    /// The limit now; nil over no window.
    private(set) var limit: CGFloat?
    @ObservationIgnored private var resizes: (any NSObjectProtocol)?

    init(over window: NSWindow?) {
        guard let window else { return }
        limit = window.sheetHeightLimit
        var top = window
        while let parent = top.sheetParent { top = parent }
        resizes = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: top, queue: .main) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, let window else { return }
                self.limit = window.sheetHeightLimit
            }
        }
    }

    /// Stops following the window: the sheet has closed.
    func stop() {
        if let resizes { NotificationCenter.default.removeObserver(resizes) }
        resizes = nil
    }

    /// `view`, given the limit as it changes.
    func limiting(_ view: some View) -> some View {
        SheetHeightLimited(follower: self, content: view)
    }
}

/// A sheet's view, given the limit a `SheetHeightLimitFollower` follows.
private struct SheetHeightLimited<Content: View>: View {
    let follower: SheetHeightLimitFollower
    let content: Content

    var body: some View {
        content.environment(\.sheetHeightLimit, follower.limit)
    }
}

// MARK: - The tabs' rows

/// A host and port row in the editor.
struct HostRow: Identifiable, Equatable {
    let id = UUID()
    var host: String
    var port: String
}

/// A label and its control, lined up in the editor's tabs.
struct FormRow<Content: View>: View {
    let label: String
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label).font(.db(12.5)).frame(width: 160, alignment: .trailing)
            content
            Spacer(minLength: 0)
        }
    }
}

/// A sentence under a row, lined up with the controls.
struct Note: View {
    let text: String
    var color: Color = Theme.textSecondary

    var body: some View {
        Text(text)
            .font(.db(11))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 170)
    }
}

// MARK: - From URI / To URI

/// The connection string the settings make (never with the password), to copy, and a string pasted over it to fill in
/// the settings.
struct ConnectionStringSheet: View {
    /// Shown in the field when it's empty: the string's scheme.
    let placeholder: String
    let explanation: String
    /// The string the settings make now.
    let current: () -> String
    /// Fills in the settings from a string, or throws why it can't.
    let use: (String) throws -> Void
    let close: () -> Void
    @State private var text = ""
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connection String").font(.db(14, .bold))
            Text(explanation)
                .font(.db(12)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            TextField(placeholder, text: $text, axis: .vertical)
                .font(.code(12))
                .lineLimit(3...8)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Connection string")
            if let problem { Text(problem).font(.db(11.5)).foregroundStyle(Theme.danger) }
            HStack {
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                Spacer()
                Button("Cancel", action: close)
                    .keyboardShortcut(.cancelAction)
                Button("Use This String") {
                    do {
                        try use(text)
                        close()
                    } catch {
                        problem = (error as? LocalizedError)?.errorDescription ?? "That isn’t a connection string PuggleDB can read."
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
        .onAppear {
            text = current()
            problem = nil
        }
    }
}

// MARK: - Certificates

/// The open panels for a connection's certificates, as the TLS tabs choose them.
enum CertificateChooser {
    /// A certificate authority's certificate (PEM), copied into the settings so the file is never needed again. `refuse`
    /// gets a sentence about a chosen file that isn't one, where the kind's editor shows it.
    static func certificateAuthority(refuse: ((String) -> Void)? = nil) -> CACertificate? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "pem"), UTType(filenameExtension: "crt"), UTType(filenameExtension: "cer"), .x509Certificate]
            .compactMap { $0 }
        panel.message = "Choose the certificate authority’s certificate (PEM)."
        guard let url = chosenFile(in: panel) else { return nil }
        let certificate = certificateAuthority(at: url)
        if certificate == nil { refuse?(notACertificateAuthority(url)) }
        return certificate
    }

    #if DEBUG
    /// The file the self-test chooses, in place of the open panel.
    static var selfTestFile: URL?
    #endif

    /// The file chosen in `panel`; in a self-test, the one it chose without showing the panel.
    private static func chosenFile(in panel: NSOpenPanel) -> URL? {
        #if DEBUG
        if let selfTestFile { return selfTestFile }
        #endif
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// The certificate authority's certificate in a file; nil when it isn't one (PEM).
    static func certificateAuthority(at url: URL) -> CACertificate? {
        guard let text = try? String(contentsOf: url, encoding: .utf8), text.contains("-----BEGIN CERTIFICATE-----") else { return nil }
        return CACertificate(fileName: url.lastPathComponent, pem: text)
    }

    /// Why a chosen file can't be trusted as a certificate authority's, in a sentence.
    static func notACertificateAuthority(_ url: URL) -> String {
        "“\(url.lastPathComponent)” isn’t a PEM certificate, so nothing was chosen. A certificate authority’s PEM file is text with a BEGIN CERTIFICATE line."
    }

    /// A client certificate and its private key: a .p12 file's bytes (a secret, for the keychain) and its name.
    static func clientCertificate() -> (data: Data, fileName: String)? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "p12"), UTType(filenameExtension: "pfx"), .pkcs12].compactMap { $0 }
        panel.message = "Choose your client certificate (.p12)."
        guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else { return nil }
        return (data, url.lastPathComponent)
    }
}

// MARK: - SSH

/// The SSH tab: whether the connection goes through an SSH tunnel, the SSH server, and how to sign in to it. The
/// password, the private key and its passphrase are secrets, kept in the keychain.
struct SSHTunnelForm: View {
    @Binding var transport: Transport
    @Binding var settings: SSHSettings?
    @Binding var password: String
    @Binding var privateKey: Data?
    @Binding var passphrase: String
    /// The editor's tab with the servers' names and ports.
    var hostTab = "Server"
    /// What the chosen key file is, or what's wrong with it, checked off the main thread (a passphrase's key
    /// derivation can take a moment).
    @State private var keyStatus: KeyStatus?

    struct KeyStatus: Equatable {
        /// nil when the file isn't a private key PuggleDB reads.
        var needsPassphrase: Bool?
        var text: String
        var isError: Bool
    }

    private struct KeyCheck: Equatable {
        var key: Data?
        var passphrase: String
    }

    private var ssh: Binding<SSHSettings> {
        Binding(get: { settings ?? SSHSettings() }, set: { settings = $0 })
    }

    private var usesSSH: Binding<Bool> {
        Binding(get: { transport == .ssh }, set: { on in
            transport = on ? .ssh : .direct
            if on, settings == nil { settings = SSHSettings() }
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "") {
                Toggle("Connect through an SSH tunnel", isOn: usesSSH).toggleStyle(.checkbox)
            }
            if transport == .ssh {
                FormRow(label: "SSH server:") {
                    TextField("bastion.example.com", text: ssh.host).textFieldStyle(.roundedBorder).frame(width: 240)
                        .accessibilityLabel("SSH server")
                    Text("Port:")
                    TextField("22", value: ssh.port, format: .number.grouping(.never)).textFieldStyle(.roundedBorder).frame(width: 60)
                        .accessibilityLabel("SSH server’s port")
                }
                FormRow(label: "User name:") {
                    TextField("", text: ssh.username).textFieldStyle(.roundedBorder).frame(width: 240)
                        .accessibilityLabel("SSH user name")
                }
                FormRow(label: "Sign in with:") {
                    Picker("Sign in with", selection: ssh.authMethod) {
                        Text("A password").tag(SSHSettings.AuthMethod.password)
                        Text("A private key").tag(SSHSettings.AuthMethod.privateKey)
                    }
                    .labelsHidden()
                    .pickerStyle(.radioGroup)
                    .horizontalRadioGroupLayout()
                }
                if settings?.authMethod == .privateKey {
                    FormRow(label: "Private key:") {
                        if privateKey != nil {
                            Text(settings?.privateKeyFileName ?? "Saved key").font(.code(12))
                            Button("Remove") {
                                privateKey = nil
                                settings?.privateKeyFileName = nil
                                passphrase = ""
                            }
                            .accessibilityLabel("Remove the SSH private key")
                        }
                        Button("Choose…", action: chooseKey)
                            .accessibilityLabel("Choose your SSH private key")
                    }
                    if privateKey != nil, keyStatus?.needsPassphrase != false {
                        FormRow(label: "Passphrase:") {
                            SecureField("The key’s passphrase", text: $passphrase).textFieldStyle(.roundedBorder).frame(width: 240)
                                .accessibilityLabel("Private key’s passphrase")
                        }
                    }
                    if let keyStatus, privateKey != nil {
                        Note(text: keyStatus.text, color: keyStatus.isError ? Theme.danger : Theme.textSecondary)
                    }
                    Note(text: "Ed25519, ECDSA and RSA keys, in the OpenSSH format, PEM or PKCS #8. PuggleDB keeps a copy of the key and its passphrase in your keychain.")
                } else {
                    FormRow(label: "Password:") {
                        SecureField("", text: $password).textFieldStyle(.roundedBorder).frame(width: 240)
                            .accessibilityLabel("SSH password")
                    }
                    Note(text: "The password is kept in your keychain, never in PuggleDB’s files.")
                }
                Note(text: "The servers are reached from the SSH server, by the names and ports on the \(hostTab) tab. The first time PuggleDB connects to an SSH server, it shows the server’s key to check, and remembers it.")
            } else {
                Note(text: "Use an SSH tunnel to reach servers that are only open to a bastion or jump host.")
            }
        }
        .padding(.top, 4)
        .task(id: KeyCheck(key: privateKey, passphrase: passphrase)) {
            guard let key = privateKey else {
                keyStatus = nil
                return
            }
            // Waits for typing to pause before deriving a key from the passphrase.
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let typed = passphrase
            let status = await Task.detached { Self.check(key, passphrase: typed) }.value
            if !Task.isCancelled { keyStatus = status }
        }
    }

    /// The key's type and fingerprint, or why it can't be used.
    nonisolated static func check(_ key: Data, passphrase: String) -> KeyStatus {
        let needsPassphrase = SSHPrivateKeyInfo.needsPassphrase(key)
        do {
            let info = try SSHPrivateKeyInfo(keyFile: key, passphrase: passphrase.isEmpty ? nil : passphrase)
            return KeyStatus(needsPassphrase: needsPassphrase, text: "\(info.typeDescription) key, \(info.fingerprint)", isError: false)
        } catch {
            // A key waiting for its passphrase isn't a mistake yet.
            let waiting = needsPassphrase == true && passphrase.isEmpty
            return KeyStatus(needsPassphrase: needsPassphrase, text: waiting ? "Enter the key’s passphrase." : (error.errorDescription ?? "PuggleDB can’t read this key."),
                             isError: !waiting)
        }
    }

    private func chooseKey() {
        let panel = NSOpenPanel()
        panel.message = "Choose your SSH private key."
        panel.showsHiddenFiles = true
        guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else { return }
        privateKey = data
        settings?.privateKeyFileName = url.lastPathComponent
    }
}

// MARK: - Proxy

/// The Proxy tab: connect directly, or through a SOCKS5 or HTTP proxy (its password is a secret, kept in the keychain).
struct ProxyForm: View {
    @Binding var settings: ProxySettings?
    @Binding var password: String
    /// Whether the connection goes through an SSH tunnel: the proxy then carries the connection to the SSH server.
    let throughSSH: Bool

    private enum Choice: String, CaseIterable, Identifiable {
        case none = "Connect directly"
        case socks5 = "SOCKS5 proxy"
        case httpConnect = "HTTP proxy (CONNECT)"
        var id: Self { self }
    }

    private var choice: Binding<Choice> {
        Binding(get: {
            switch settings?.kind {
            case nil: .none
            case .socks5?: .socks5
            case .httpConnect?: .httpConnect
            }
        }, set: { choice in
            switch choice {
            case .none: settings = nil
            case .socks5:
                var proxy = settings ?? ProxySettings(kind: .socks5, port: Self.socksPort)
                if proxy.kind == .httpConnect, proxy.port == Self.httpPort { proxy.port = Self.socksPort }
                proxy.kind = .socks5
                settings = proxy
            case .httpConnect:
                var proxy = settings ?? ProxySettings(kind: .httpConnect, port: Self.httpPort)
                if proxy.kind == .socks5, proxy.port == Self.socksPort { proxy.port = Self.httpPort }
                proxy.kind = .httpConnect
                settings = proxy
            }
        })
    }

    /// The ports the two kinds of proxy usually listen on.
    private static let socksPort = 1080
    private static let httpPort = 3128

    private var proxy: Binding<ProxySettings> {
        Binding(get: { settings ?? ProxySettings() }, set: { settings = $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            FormRow(label: "Connect:") {
                Picker("Connect", selection: choice) {
                    ForEach(Choice.allCases) { choice in Text(choice.rawValue).tag(choice) }
                }
                .labelsHidden()
                .pickerStyle(.radioGroup)
            }
            if settings != nil {
                FormRow(label: "Proxy server:") {
                    TextField("proxy.example.com", text: proxy.host).textFieldStyle(.roundedBorder).frame(width: 240)
                        .accessibilityLabel("Proxy server")
                    Text("Port:")
                    TextField(String(settings?.kind == .httpConnect ? Self.httpPort : Self.socksPort), value: proxy.port,
                              format: .number.grouping(.never)).textFieldStyle(.roundedBorder).frame(width: 60)
                        .accessibilityLabel("Proxy server’s port")
                }
                FormRow(label: "User name:") {
                    TextField("If the proxy asks", text: proxy.username).textFieldStyle(.roundedBorder).frame(width: 240)
                        .accessibilityLabel("Proxy user name")
                }
                FormRow(label: "Password:") {
                    SecureField("", text: $password).textFieldStyle(.roundedBorder).frame(width: 240)
                        .accessibilityLabel("Proxy password")
                }
                Note(text: throughSSH
                     ? "The connection to the SSH server goes through the proxy."
                     : "Every connection to the servers goes through the proxy. Its password is kept in your keychain.")
            }
        }
        .padding(.top, 4)
    }
}

// MARK: - Test Connection

/// Test Connection's sheet: each step as it happens, then Connected (with what the server is) or what failed.
struct ConnectionTestSheet: View {
    /// The connection's name as typed (may be empty).
    let connectionName: String
    let color: ConnectionColor
    let isTesting: Bool
    let steps: [ConnectionTestStep]
    /// What the test found once connected ("MongoDB 8.0.4, standalone server"), nil until then or when it failed.
    let connected: String?
    let failure: String?
    let stop: () -> Void
    let done: () -> Void
    /// What the editor adds under the steps (a Redis test that found a sentinel offers to switch to Sentinel).
    var accessory: AnyView?
    /// A kind's own name for a step, where the shared one doesn't fit it; nil keeps the shared name (`title(_:)`).
    var stepTitle: ((ConnectionTestStep.Kind) -> String?)?
    /// The failed step leaves its sentence to the failure under the steps, so it's said once.
    var saysFailureOnce = false
    /// What to check, under a failure whose own sentence doesn't say.
    var advice: String?
    @State private var showsDetails = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                ColorDot(color: Theme.connectionColor(color), size: 10)
                Text(isTesting ? "Testing connection to \(name)…" : (connected != nil ? "Connected to \(name)" : "Couldn’t connect to \(name)"))
                    .font(.db(14, .semibold))
            }
            if isTesting {
                ProgressView().progressViewStyle(.linear)
            }
            if showsDetails {
                VStack(spacing: 0) {
                    HStack {
                        Text("Step").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                        Spacer()
                        Text("Status").font(.db(11, .semibold)).foregroundStyle(Theme.textSecondary)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 22)
                    Divider()
                    ForEach(steps) { step in
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(stepTitle?(step.kind) ?? Self.title(step.kind)).font(.db(12.5))
                                if !step.detail.isEmpty, !(saysFailureOnce && step.outcome == .failed && step.detail == failure) {
                                    Text(step.detail).font(.db(11)).foregroundStyle(Theme.textSecondary).textSelection(.enabled)
                                }
                            }
                            Spacer()
                            status(step.outcome)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        Divider()
                    }
                    if let connected {
                        HStack {
                            Text("Connected: \(connected)").font(.db(12.5, .semibold))
                            Spacer()
                            Text("OK").font(.db(12, .bold)).foregroundStyle(Theme.success)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Theme.selection.opacity(0.6))
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8).fill(Theme.surface))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.divider))
                .scrollsWhenShort()
            }
            if let failure {
                Text(failure).font(.db(12)).foregroundStyle(Theme.danger).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if let advice {
                    Text(advice).font(.db(12)).foregroundStyle(Theme.textSecondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let accessory {
                accessory.scrollsWhenShort()
            }
            HStack {
                Button(showsDetails ? "Hide Details" : "Show Details") { showsDetails.toggle() }
                Spacer()
                if isTesting {
                    Button("Stop", action: stop)
                        .keyboardShortcut(".", modifiers: .command)
                }
                Button("OK", action: done)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isTesting)
            }
        }
        .padding(20)
        .frame(width: 520)
        .fitsSheetHeightLimit()
    }

    private var name: String {
        let name = connectionName.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "the server" : "“\(name)”"
    }

    @ViewBuilder private func status(_ outcome: ConnectionTestStep.Outcome) -> some View {
        switch outcome {
        case .running: ProgressView().controlSize(.mini)
        case .succeeded: Text("OK").font(.db(12, .bold)).foregroundStyle(Theme.success)
        case .failed: Text("FAILED").font(.db(12, .bold)).foregroundStyle(Theme.danger)
        case .skipped: Text("N/A").font(.db(12)).foregroundStyle(Theme.textTertiary)
        }
    }

    static func title(_ kind: ConnectionTestStep.Kind) -> String {
        switch kind {
        case .tunneling: "Opening the SSH tunnel"
        case .resolving: "Looking up the cluster’s DNS records"
        case .connecting: "Connecting to the server"
        case .authenticating: "Signing in"
        case .discovering: "Finding the servers"
        case .serverVersion: "Reading the server’s version"
        case .listingDatabases: "Listing the databases you can use"
        case .awsCredentials: "Finding the AWS keys"
        case .awsSecret: "Reading the secret from AWS Secrets Manager"
        case .iamToken: "Making the IAM sign-in token"
        }
    }
}
