import AppKit
import PuggleDBKit
import SwiftUI

// MARK: Which keys

/// Which keys an export or a copy takes: every key of the database, those a pattern and types take (the Browser's
/// filter), or keys chosen one by one (the Browser's selection).
@MainActor
@Observable
final class RedisKeysChoice {
    enum Scope: Hashable {
        /// Every key of the database.
        case all
        /// The keys `pattern` and `types` take.
        case matching
        /// The keys in `selectedKeys`.
        case selected
    }

    var scope: Scope
    /// The pattern as it's typed, `\xHH` standing for a byte that isn't UTF-8 (`RedisPattern(text:)`).
    var pattern: String
    /// The types taken; empty takes every type.
    var types: Set<RedisKeyType>
    /// The keys chosen in the Browser, in its order.
    let selectedKeys: [RedisKey]

    /// A choice that starts from a filter (its pattern and types) or, when keys are given, from them.
    init(filter: RedisTransferFilter? = nil, selectedKeys: [RedisKey] = []) {
        self.selectedKeys = selectedKeys
        let filter = filter ?? RedisTransferFilter()
        pattern = filter.matchesEveryName ? "" : RedisPattern(filter.pattern).text
        types = Set(filter.types)
        if !selectedKeys.isEmpty {
            scope = .selected
        } else {
            scope = filter.matchesEveryName && filter.types.isEmpty ? .all : .matching
        }
    }

    /// The pattern as the server reads it: `*` when none is typed.
    var patternBytes: Data {
        let typed = pattern.trimmingCharacters(in: .whitespaces)
        return typed.isEmpty ? Data("*".utf8) : RedisPattern(text: typed).bytes
    }

    /// The types in the key list's order.
    var orderedTypes: [RedisKeyType] {
        RedisKeyType.filterable.filter(types.contains) + types.filter { !RedisKeyType.filterable.contains($0) }.sorted { $0.rawValue < $1.rawValue }
    }

    /// The Kit's filter for the choice, in a database.
    func filter(database: Int) -> RedisTransferFilter {
        switch scope {
        case .all: RedisTransferFilter(database: database)
        case .matching: RedisTransferFilter(database: database, patternBytes: patternBytes, types: orderedTypes)
        case .selected: RedisTransferFilter(database: database, keys: selectedKeys)
        }
    }

    /// The keys in a few words, for titles and operations: “every key”, “keys matching user:*”, “3 keys”.
    var summary: String {
        switch scope {
        case .all: return "every key"
        case .matching:
            let typed = pattern.trimmingCharacters(in: .whitespaces)
            let typesText = types.isEmpty ? "" : " (" + orderedTypes.map(\.displayName).joined(separator: ", ") + ")"
            return (typed.isEmpty || typed == "*" ? "every key" : "keys matching \(typed)") + typesText
        case .selected: return selectedKeys.count == 1 ? "“\(selectedKeys[0].text)”" : "\(selectedKeys.count.formatted()) keys"
        }
    }
}

/// The Keys section of the Export and Copy sheets: every key of the database (with how many there are), the keys a
/// pattern and types take, or the keys selected in the Browser.
struct RedisKeysChoiceSection: View {
    @Bindable var choice: RedisKeysChoice
    /// How many keys the database holds (the databases, when several are exported or copied together), when the
    /// keyspace says.
    let keyCount: Int?
    let database: Int
    /// The databases exported or copied together, when several are; empty for one.
    var databases: [Int] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionTitle("Keys")
            Picker("Keys", selection: $choice.scope) {
                Text(allTitle).tag(RedisKeysChoice.Scope.all)
                Text("The keys matching a pattern").tag(RedisKeysChoice.Scope.matching)
                if !choice.selectedKeys.isEmpty {
                    Text(choice.selectedKeys.count == 1 ? "The key selected in the Browser" : "The \(choice.selectedKeys.count.formatted()) keys selected in the Browser")
                        .tag(RedisKeysChoice.Scope.selected)
                }
            }
            .labelsHidden()
            .pickerStyle(.radioGroup)
            if choice.scope == .matching {
                HStack(spacing: 6) {
                    TextField("user:*", text: $choice.pattern)
                        .textFieldStyle(.roundedBorder)
                        .font(.code(12))
                        .accessibilityLabel("Pattern")
                    RedisTypesMenu(types: $choice.types)
                }
                .padding(.leading, 20)
                Text("* matches any run of characters, ? one character, [ab] one of them. Write a byte that isn’t UTF-8 as \\xHH.")
                    .font(.db(10.5)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 20)
            }
        }
    }

    private var allTitle: String {
        let count = keyCount.map { $0 == 1 ? " (1 key)" : " (\($0.formatted()) keys)" } ?? ""
        let place = databases.count > 1 ? SeveralRows.list(databases.map { "db\($0)" }) : "db\(database)"
        return "Every key in \(place)\(count)"
    }
}

/// A menu of the key types to take, any number of them: “All Types”, or the ones chosen (“Hash, Set”).
struct RedisTypesMenu: View {
    @Binding var types: Set<RedisKeyType>

    var body: some View {
        Menu {
            Button("All Types") { types = [] }
            Divider()
            ForEach(RedisKeyType.filterable, id: \.self) { type in
                Toggle(type.displayName, isOn: Binding(get: { types.contains(type) }, set: { on in
                    if on { types.insert(type) } else { types.remove(type) }
                }))
            }
        } label: {
            Text(title).font(.db(12))
        }
        .fixedSize()
        .help("The types of key to take")
        .accessibilityLabel("Key types: \(title)")
    }

    private var title: String {
        guard !types.isEmpty else { return "All Types" }
        let names = RedisKeyType.filterable.filter(types.contains).map(\.displayName)
        return names.count > 2 ? "\(names.count) Types" : names.joined(separator: ", ")
    }
}

// MARK: Databases and connections

/// A logical database picker for a connection: each database with how many keys it holds when the connection is open
/// (“db3 — 1,204 keys”), else db0…db15.
struct RedisDatabasePicker: View {
    /// The connection when it's open in a window; nil for a saved one that isn't.
    let connection: RedisOpenConnection?
    @Binding var database: Int
    var label = "Database"

    var body: some View {
        Picker(label, selection: $database) {
            ForEach(choices, id: \.self) { number in
                Text(title(number)).tag(number)
            }
        }
        .labelsHidden()
        .fixedSize()
        .accessibilityLabel(label)
    }

    private var choices: [Int] {
        guard let connection, connection.session != nil else {
            return Array(Set(Array(0..<16) + [database])).sorted()
        }
        var choices = RedisWindowController.databaseChoices(for: connection, including: database)
        if !choices.contains(database) { choices.append(database) }
        return choices.sorted()
    }

    private func title(_ number: Int) -> String {
        guard let connection, connection.session != nil else { return "db\(number)" }
        return RedisWindowController.databaseTitle(number, in: connection)
    }
}

/// A Redis connection in the library a transfer can go to, as the Copy sheet and the task editor list them.
struct RedisConnectionChoice: Identifiable, Hashable {
    let id: ConnectionProfile.ID
    let name: String
    let isReadOnly: Bool
    let isProduction: Bool
    /// Its own logical database, chosen first.
    let database: Int
    /// Whether it's open (and connected) in a window.
    let isOpen: Bool

    /// Every Redis connection in the library, in its order.
    @MainActor
    static func all(in app: AppModel) -> [RedisConnectionChoice] {
        app.library.connections.compactMap { saved in
            guard let profile = saved.redis else { return nil }
            return RedisConnectionChoice(id: saved.id, name: saved.displayName, isReadOnly: saved.isReadOnly, isProduction: profile.environment == .production,
                                         database: profile.database, isOpen: app.openRedisConnection(saved.id)?.session != nil)
        }
    }

    /// “Pug Cache”, “Pug Cache (read-only)”.
    var title: String {
        name + (isReadOnly ? " (read-only)" : "") + (isProduction && !isReadOnly ? " (production)" : "")
    }
}

// MARK: Keys already there, names and times to live

/// What happens to a key that's already in the target, as a radio group.
struct RedisExistingKeysPicker: View {
    @Binding var existing: RedisTransferExistingKeys

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle("When a Key Is Already There")
            Picker("Existing keys", selection: $existing) {
                Text("Replace it").tag(RedisTransferExistingKeys.replace)
                Text("Skip it, leaving it as it is").tag(RedisTransferExistingKeys.skip)
                Text("Stop there, keeping what came before").tag(RedisTransferExistingKeys.stop)
            }
            .labelsHidden()
            .pickerStyle(.radioGroup)
        }
    }
}

/// A prefix taken off each key's name and one put on, with what a key becomes.
struct RedisRenameFields: View {
    @Binding var removing: String
    @Binding var adding: String
    /// A key to show the rename on.
    var example: RedisKey?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionTitle("Names")
            FieldRow("Take off", width: 64) {
                TextField("no prefix", text: $removing).textFieldStyle(.roundedBorder).font(.code(12)).frame(maxWidth: 220)
                    .accessibilityLabel("Prefix to take off")
            }
            FieldRow("Put on", width: 64) {
                TextField("no prefix", text: $adding).textFieldStyle(.roundedBorder).font(.code(12)).frame(maxWidth: 220)
                    .accessibilityLabel("Prefix to put on")
            }
            Text(exampleText)
                .font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var exampleText: String {
        let rename = RedisTransferBytes.rename(removing: removing, adding: adding)
        guard !rename.keepsNames else { return "Keys keep their names." }
        let key = example ?? RedisKey("user:1001")
        return "“\(key.text)” becomes “\(rename.apply(key).text)”."
    }
}

/// Byte strings typed in a field: UTF-8 text in which `\xHH` stands for a byte that isn't.
enum RedisTransferBytes {
    static func parse(_ text: String) -> Data {
        let input = Array(text.utf8)
        var output: [UInt8] = []
        var index = 0
        func hex(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 0x30...0x39: byte - 0x30
            case 0x41...0x46: byte - 0x41 + 10
            case 0x61...0x66: byte - 0x61 + 10
            default: nil
            }
        }
        while index < input.count {
            if input[index] == 0x5C, index + 3 < input.count, input[index + 1] == 0x78, let high = hex(input[index + 2]), let low = hex(input[index + 3]) {
                output.append(high << 4 | low)
                index += 4
            } else {
                output.append(input[index])
                index += 1
            }
        }
        return Data(output)
    }

    /// A rename from the two prefixes as typed.
    static func rename(removing: String, adding: String) -> RedisTransferKeyRename {
        RedisTransferKeyRename(removingBytes: parse(removing), addingBytes: parse(adding))
    }

    /// A prefix as a field shows it.
    static func text(_ bytes: Data) -> String {
        bytes.isEmpty ? "" : RedisKey(bytes).text
    }
}

// MARK: Confirming

/// The question a transfer asks before it writes, as the window asks about changes (`RedisWindowController.confirm`),
/// but over the transfer's own sheet: production connections have it confirmed by typing the connection's name.
struct RedisTransferQuestion: Equatable {
    var title: String
    var message: String
    var action: String
    /// Whether the connection's name must be typed (a production connection).
    var typesName: Bool
    var connectionName: String

    /// What's asked before saving a task that writes to a production connection: each run writes without asking, so the
    /// connection's name is typed once, now.
    static func savingTask(writingTo name: String) -> RedisTransferQuestion {
        RedisTransferQuestion(title: "Save a task that writes to “\(name)”?",
                              message: "“\(name)” is a production connection, and each run of the task writes to it without asking.",
                              action: "Save as Task", typesName: true, connectionName: name)
    }

    /// Asks it over `window` (a sheet, which an alert can sit on); true to go ahead.
    @MainActor
    func ask(over window: NSWindow?) async -> Bool {
        guard typesName else { return await PuggleDB.ask(title, message, action: action, destructive: true, over: window) }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message + " To go ahead, type the connection’s name, “\(connectionName)”."
        alert.alertStyle = .critical
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = connectionName
        alert.accessoryView = field
        let button = alert.addButton(withTitle: action)
        button.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard await CollectionTabModel.confirm(alert, over: window) else { return false }
        guard field.stringValue == connectionName else {
            let wrong = NSAlert()
            wrong.messageText = "Nothing was changed."
            wrong.informativeText = "The name typed wasn’t “\(connectionName)”."
            wrong.alertStyle = .informational
            _ = await CollectionTabModel.confirm(wrong, over: window)
            return false
        }
        return true
    }
}

// MARK: Reports and refreshing

@MainActor
enum RedisTransferResults {
    /// Shows a finished transfer's report when there's something in it to read: keys that failed or were skipped, issues,
    /// or (for a copy) the ways the keys went.
    static func show(_ report: TransferReport, title: String, unit: OperationUnit = .keys, always: Bool = false, partsTitle: String? = nil) {
        guard always || report.failed > 0 || report.skipped > 0 || !report.issues.isEmpty || report.parts.contains(where: { $0.problem != nil }) else { return }
        TransferReportSheet.show(report, title: title, unit: unit, partsTitle: partsTitle)
    }

    /// The keyspace counts read again on every open connection to a server whose keys a transfer changed.
    static func refreshKeyspace(of id: ConnectionProfile.ID, app: AppModel?) {
        guard let app else { return }
        for window in app.redisWindows {
            if let connection = window.workspace.connection(id) {
                Task { await connection.refreshKeyspace() }
            }
        }
    }
}

/// A sheet's error line, beside its buttons.
struct RedisTransferProblem: View {
    let text: String?

    var body: some View {
        if let text {
            Label(text, systemImage: "exclamationmark.triangle.fill")
                .font(.db(11.5))
                .foregroundStyle(Theme.danger)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A small explanation under a choice.
struct RedisTransferNote: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text).font(.db(11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
    }
}
